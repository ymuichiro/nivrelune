use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

const CAPACITY: usize = 32_768;

#[derive(Default)]
struct Slot {
    publication: AtomicU64,
    frame: AtomicU64,
    payload: AtomicU64,
    host: AtomicU64,
}

/// The driver has one selected producer and potentially multiple readers.
/// The slots never move after construction and every shared field is atomic.
pub struct Loopback {
    slots: Vec<Slot>,
    next: AtomicU64,
    route: AtomicU64,
    writing: AtomicBool,
}

impl Loopback {
    fn new() -> Option<Self> {
        let mut slots = Vec::new();
        slots.try_reserve_exact(CAPACITY).ok()?;
        slots.resize_with(CAPACITY, Slot::default);
        Some(Self {
            slots,
            next: AtomicU64::new(0),
            route: AtomicU64::new(0),
            writing: AtomicBool::new(false),
        })
    }

    fn select(&self, client: u32) {
        // The driver serializes routing on the control path. Even selecting
        // the same client invalidates every previously published slot.
        let epoch = (self.route.load(Ordering::SeqCst) >> 32) + 1;
        self.route
            .store((epoch << 32) | u64::from(client), Ordering::SeqCst);
    }

    fn writer(&self) -> u32 {
        self.route.load(Ordering::SeqCst) as u32
    }

    fn write(&self, client: u32, first: i64, input: &[f32], now: u64) {
        let route = self.route.load(Ordering::SeqCst);
        if client == 0
            || route as u32 != client
            || input.len() > CAPACITY
            || self.writing.swap(true, Ordering::Acquire)
        {
            return;
        }
        let epoch = route & 0xffff_ffff_0000_0000;
        // Distinct publications prevent an ABA collision after a clock jump.
        let publication = self.next.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
        for (i, &sample) in input.iter().enumerate() {
            if first < -(i as i64) {
                continue;
            }
            let time = (first as u64).wrapping_add(i as u64);
            let slot = &self.slots[(time as usize) & (CAPACITY - 1)];
            let sample = if sample.is_finite() && sample.abs() <= 1.0 {
                sample
            } else {
                0.0
            };
            slot.publication.store(0, Ordering::Release);
            slot.frame.store(time, Ordering::Release);
            slot.host.store(now, Ordering::Release);
            slot.payload
                .store(epoch | u64::from(sample.to_bits()), Ordering::Release);
            slot.publication.store(publication, Ordering::Release);
        }
        self.writing.store(false, Ordering::Release);
    }

    fn read(&self, first: i64, output: &mut [f32], now: u64, max_age: u64) -> u32 {
        let route = self.route.load(Ordering::SeqCst);
        output.fill(0.0);
        if route as u32 == 0 {
            return 0;
        }
        let mut copied = 0;
        for (i, sample) in output.iter_mut().enumerate() {
            if first < -(i as i64) {
                continue;
            }
            let time = (first as u64).wrapping_add(i as u64);
            let slot = &self.slots[(time as usize) & (CAPACITY - 1)];
            let publication = slot.publication.load(Ordering::Acquire);
            if publication == 0 || slot.frame.load(Ordering::Acquire) != time {
                continue;
            }
            let payload = slot.payload.load(Ordering::Acquire);
            let host = slot.host.load(Ordering::Acquire);
            if payload >> 32 != route >> 32
                || now.wrapping_sub(host) > max_age
                || slot.publication.load(Ordering::Acquire) != publication
            {
                continue;
            }
            *sample = f32::from_bits(payload as u32);
            copied += 1;
        }
        if self.route.load(Ordering::SeqCst) != route {
            output.fill(0.0);
            return 0;
        }
        copied
    }
}

#[no_mangle]
pub extern "C" fn nl_loopback_create() -> *mut Loopback {
    Loopback::new().map_or(std::ptr::null_mut(), |loopback| {
        Box::into_raw(Box::new(loopback))
    })
}

/// # Safety
/// The pointer is returned by create and no callbacks may use it after this call.
#[no_mangle]
pub unsafe extern "C" fn nl_loopback_destroy(loopback: *mut Loopback) {
    if !loopback.is_null() {
        drop(Box::from_raw(loopback));
    }
}

/// # Safety
/// A non-null pointer must refer to a live loopback; routing calls are serialized.
#[no_mangle]
pub unsafe extern "C" fn nl_loopback_select(loopback: *mut Loopback, client: u32) {
    if let Some(loopback) = loopback.as_ref() {
        loopback.select(client);
    }
}

/// # Safety
/// A non-null pointer must refer to a live loopback.
#[no_mangle]
pub unsafe extern "C" fn nl_loopback_writer(loopback: *const Loopback) -> u32 {
    loopback.as_ref().map_or(0, Loopback::writer)
}

/// # Safety
/// The loopback and input buffer must remain live for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn nl_loopback_write(
    loopback: *mut Loopback,
    client: u32,
    first: i64,
    pcm: *const f32,
    count: u32,
    now: u64,
) {
    if pcm.is_null() || count as usize > CAPACITY {
        return;
    }
    if let Some(loopback) = loopback.as_ref() {
        loopback.write(
            client,
            first,
            std::slice::from_raw_parts(pcm, count as usize),
            now,
        );
    }
}

/// # Safety
/// The loopback must stay live and the output buffer must be writable and
/// exclusively available to this call for `count` samples.
#[no_mangle]
pub unsafe extern "C" fn nl_loopback_read(
    loopback: *const Loopback,
    first: i64,
    pcm: *mut f32,
    count: u32,
    now: u64,
    max_age: u64,
) -> u32 {
    if pcm.is_null() || count as usize > CAPACITY {
        return 0;
    }
    let output = std::slice::from_raw_parts_mut(pcm, count as usize);
    if let Some(loopback) = loopback.as_ref() {
        loopback.read(first, output, now, max_age)
    } else {
        output.fill(0.0);
        0
    }
}
