//! Single-writer input and output state, connected by bounded SPSC queues.
//! Control and IPC paths share only atomics and completed queue entries.
use crate::resampler::{nl_mix_sample, nl_playout_filter, nl_playout_ratio, Resampler};
use std::cell::UnsafeCell;
use std::sync::atomic::{
    AtomicBool, AtomicI32, AtomicU32, AtomicU64,
    Ordering::SeqCst,
    Ordering::{Acquire, Relaxed, Release},
};
use std::time::Instant;

pub const HOP: usize = 128;
const FRAMES: usize = HOP * 3;
const RECORD: usize = 80_000;
const COMPARISON: usize = 240_000;
pub const OFF: i32 = 0;
pub const LOADING: i32 = 1;
pub const READY: i32 = 2;
pub const LIVE: i32 = 3;
pub const DIED: i32 = -1;
pub const LATE: i32 = -2;
pub const STARTUP: i32 = -3;
pub const CONGESTION: i32 = -4;
pub const INVALID: i32 = -5;
const BUCKETS: usize = 1001;

pub struct Queue<T: Copy + Send> {
    data: Box<[UnsafeCell<T>]>,
    write: AtomicU32,
    read: AtomicU32,
}
// Exactly one producer and one consumer. Neither accesses a slot while it is
// exclusively owned by the other; read and write indices publish ownership.
unsafe impl<T: Copy + Send> Sync for Queue<T> {}
impl<T: Copy + Send> Queue<T> {
    pub fn new(value: T) -> Self {
        Self {
            data: (0..64).map(|_| UnsafeCell::new(value)).collect(),
            write: AtomicU32::new(0),
            read: AtomicU32::new(0),
        }
    }
    pub fn push(&self, value: T) -> bool {
        let i = self.write.load(Relaxed);
        if i.wrapping_sub(self.read.load(Acquire)) >= 64 {
            return false;
        }
        unsafe {
            *self.data[i as usize & 63].get() = value;
        }
        self.write.store(i.wrapping_add(1), Release);
        true
    }
    pub fn front(&self) -> Option<T> {
        let i = self.read.load(Relaxed);
        if i == self.write.load(Acquire) {
            return None;
        }
        Some(unsafe { *self.data[i as usize & 63].get() })
    }
    pub fn pop(&self) {
        self.read
            .store(self.read.load(Relaxed).wrapping_add(1), Release);
    }
    pub fn count(&self) -> u32 {
        self.write
            .load(Acquire)
            .wrapping_sub(self.read.load(Relaxed))
    }
}

#[derive(Clone, Copy)]
struct Raw {
    seq: u64,
    x: [f32; FRAMES],
}
impl Default for Raw {
    fn default() -> Self {
        Self {
            seq: 0,
            x: [0.0; FRAMES],
        }
    }
}
#[derive(Clone, Copy)]
pub struct Packet {
    pub seq: u64,
    pub time: u64,
    pub generation: u32,
    pub x: [f32; HOP],
}
impl Default for Packet {
    fn default() -> Self {
        Self {
            seq: 0,
            time: 0,
            generation: 0,
            x: [0.0; HOP],
        }
    }
}

struct Input {
    convert: Resampler,
    staging: Raw,
    input: Packet,
    registration_hop: [f32; HOP],
    mask_frames: usize,
    fill: usize,
    seq: u64,
    local_epoch: u32,
    hop_epoch: u32,
    captured: usize,
}
struct Output {
    playing: Raw,
    current: Packet,
    next: Packet,
    started: bool,
    have: bool,
    have_next: bool,
    checked: bool,
    pos: f64,
    gain: f32,
    filtered: f64,
}
impl Default for Output {
    fn default() -> Self {
        Self {
            playing: Raw::default(),
            current: Packet::default(),
            next: Packet::default(),
            started: false,
            have: false,
            have_next: false,
            checked: false,
            pos: 0.0,
            gain: 0.0,
            filtered: 0.0,
        }
    }
}

// Callback owns the buffers while active; control owns them after completion
// or acknowledged cancellation. Cancellation cannot expose a partial take.
const IDLE: i32 = 0;
const REQUESTED: i32 = 1;
const ACTIVE: i32 = 2;
const COMPLETE: i32 = 3;
const CANCELLING: i32 = 4;
const CANCELLED: i32 = 5;
struct Comparison {
    tracks: UnsafeCell<(Vec<f32>, Vec<f32>)>,
    state: AtomicI32,
    published: AtomicU32,
    cursor: UnsafeCell<usize>,
    first: AtomicU64,
    peaks: AtomicU64,
}
impl Comparison {
    fn new() -> Self {
        Self {
            tracks: UnsafeCell::new((vec![0.0; COMPARISON], vec![0.0; COMPARISON])),
            state: AtomicI32::new(IDLE),
            published: AtomicU32::new(0),
            cursor: UnsafeCell::new(0),
            first: AtomicU64::new(0),
            peaks: AtomicU64::new(0),
        }
    }
    fn wipe(&self) {
        let (raw, wet) = unsafe { &mut *self.tracks.get() };
        for track in [raw, wet] {
            for sample in track {
                unsafe {
                    std::ptr::write_volatile(sample, 0.0);
                }
            }
        }
        self.published.store(0, Relaxed);
    }
    fn clean(&self) {
        if self.state.load(Acquire) == CANCELLED {
            self.wipe();
            self.state.store(IDLE, Release);
        }
    }
    fn start(&self, first: u64) -> bool {
        self.clean();
        if self.state.load(Acquire) != IDLE {
            return false;
        }
        self.first.store(first, Relaxed);
        self.state.store(REQUESTED, Release);
        true
    }
    fn cancel(&self) {
        let mut s = self.state.load(Acquire);
        loop {
            if s == IDLE || s == CANCELLING {
                return;
            }
            let next = if s == ACTIVE { CANCELLING } else { CANCELLED };
            match self.state.compare_exchange_weak(s, next, SeqCst, Acquire) {
                Ok(_) => {
                    if next == CANCELLED {
                        self.clean();
                    }
                    return;
                }
                Err(actual) => s = actual,
            }
        }
    }
    fn progress(&self) -> i32 {
        self.clean();
        match self.state.load(Acquire) {
            COMPLETE => COMPARISON as i32 + 1,
            REQUESTED | ACTIVE => self.published.load(Acquire) as i32 + 1,
            _ => 0,
        }
    }
    fn take(&self, raw: &mut [f32], wet: &mut [f32]) -> i32 {
        if raw.len() < COMPARISON || wet.len() < COMPARISON || self.state.load(Acquire) != COMPLETE
        {
            return 0;
        }
        let tracks = unsafe { &*self.tracks.get() };
        raw[..COMPARISON].copy_from_slice(&tracks.0);
        wet[..COMPARISON].copy_from_slice(&tracks.1);
        self.wipe();
        self.state.store(IDLE, Release);
        COMPARISON as i32
    }
    fn abort(&self) {
        let mut s = self.state.load(Acquire);
        while matches!(s, REQUESTED | ACTIVE | CANCELLING) {
            match self
                .state
                .compare_exchange_weak(s, CANCELLED, SeqCst, Acquire)
            {
                Ok(_) => return,
                Err(actual) => s = actual,
            }
        }
    }
    fn begin(&self, eligible: bool) -> bool {
        let s = self.state.load(Acquire);
        if !eligible || s == CANCELLING {
            self.abort();
            return false;
        }
        if s == REQUESTED {
            if self
                .state
                .compare_exchange(s, ACTIVE, SeqCst, Acquire)
                .is_err()
            {
                return false;
            }
            unsafe {
                *self.cursor.get() = 0;
            }
            self.published.store(0, Relaxed);
            return true;
        }
        s == ACTIVE
    }
    fn append(&self, raw: f32, wet: f32, sequence: u64) {
        let cursor = unsafe { &mut *self.cursor.get() };
        if sequence >= self.first.load(Relaxed) && *cursor < COMPARISON {
            let tracks = unsafe { &mut *self.tracks.get() };
            tracks.0[*cursor] = raw;
            tracks.1[*cursor] = wet;
            *cursor += 1;
        }
    }
    fn finish(&self, eligible: bool) {
        if !eligible {
            self.abort();
            return;
        }
        let cursor = unsafe { *self.cursor.get() };
        self.published.store(cursor as u32, Release);
        if cursor == COMPARISON
            && self
                .state
                .compare_exchange(ACTIVE, COMPLETE, SeqCst, Acquire)
                .is_ok()
        {
            return;
        }
        if self.state.load(Acquire) == CANCELLING {
            self.state.store(CANCELLED, Release);
        }
    }
    fn publish_peaks(&self, raw: f32, wet: f32) {
        let _ = self.peaks.try_update(Relaxed, Relaxed, |previous| {
            Some(
                (u64::from(raw.to_bits().max((previous >> 32) as u32)) << 32)
                    | u64::from(wet.to_bits().max(previous as u32)),
            )
        });
    }
    fn take_peaks(&self) -> (f32, f32) {
        let value = self.peaks.swap(0, Relaxed);
        (
            f32::from_bits((value >> 32) as u32),
            f32::from_bits(value as u32),
        )
    }
}
impl Drop for Comparison {
    fn drop(&mut self) {
        self.wipe();
    }
}

pub struct Timeline {
    input: UnsafeCell<Input>,
    output: UnsafeCell<Output>,
    dry: Queue<Raw>,
    pub requests: Queue<Packet>,
    pub results: Queue<Packet>,
    target: AtomicI32,
    capture: UnsafeCell<Vec<f32>>,
    rec: AtomicU64,
    last_mute: AtomicU64,
    mute_version: AtomicU64,
    published: AtomicU64,
    last_input: AtomicU64,
    clock: Instant,
    comparison: Comparison,
    pub mode: AtomicI32,
    pub generation: AtomicU32,
    pub muted: AtomicBool,
    pub input_failed: AtomicBool,
    pub missing: AtomicU64,
    pub overdue: AtomicU64,
    pub early_fades: AtomicU64,
    pub discarded: AtomicU64,
    pub inputs: AtomicU64,
    pub outputs: AtomicU64,
    pub input_errors: AtomicU64,
    histogram: Box<[AtomicU64]>,
    pub measured: AtomicU64,
    accumulated: AtomicU64,
}
// Input and output callbacks each own their state for the entire hardware
// session. Control configuration precedes callbacks; capture state changes
// use release/acquire publication. Control calls are serialized by the app.
unsafe impl Sync for Timeline {}
impl Timeline {
    pub fn new() -> Self {
        Self {
            input: UnsafeCell::new(Input {
                convert: Resampler::new().expect("resampler allocation"),
                staging: Raw::default(),
                input: Packet::default(),
                registration_hop: [0.0; HOP],
                mask_frames: 0,
                fill: 0,
                seq: 0,
                local_epoch: 0,
                hop_epoch: 0,
                captured: 0,
            }),
            output: UnsafeCell::new(Output::default()),
            dry: Queue::new(Raw::default()),
            requests: Queue::new(Packet::default()),
            results: Queue::new(Packet::default()),
            target: AtomicI32::new(6),
            capture: UnsafeCell::new(vec![0.0; RECORD]),
            rec: AtomicU64::new(0),
            last_mute: AtomicU64::new(0),
            mute_version: AtomicU64::new(0),
            published: AtomicU64::new(0),
            last_input: AtomicU64::new(0),
            clock: Instant::now(),
            comparison: Comparison::new(),
            mode: AtomicI32::new(OFF),
            generation: AtomicU32::new(0),
            muted: AtomicBool::new(false),
            input_failed: AtomicBool::new(false),
            missing: AtomicU64::new(0),
            overdue: AtomicU64::new(0),
            early_fades: AtomicU64::new(0),
            discarded: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            outputs: AtomicU64::new(0),
            input_errors: AtomicU64::new(0),
            histogram: (0..BUCKETS).map(|_| AtomicU64::new(0)).collect(),
            measured: AtomicU64::new(0),
            accumulated: AtomicU64::new(0),
        }
    }
    pub fn micros(&self) -> u64 {
        self.clock.elapsed().as_micros() as u64
    }
    /// # Safety
    /// Call before either hardware callback starts.
    pub unsafe fn configure(&self, rate: f64, blocks: i32) -> bool {
        self.target.store(blocks.clamp(6, 32), Relaxed);
        self.last_input.store(self.micros(), SeqCst);
        unsafe { &mut *self.input.get() }.convert.configure(rate)
    }
    pub fn fail(&self, generation: u32, code: i32) {
        let mut was = self.mode.load(SeqCst);
        while self.generation.load(SeqCst) == generation && was > OFF {
            match self.mode.compare_exchange_weak(was, code, SeqCst, SeqCst) {
                Ok(_) => {
                    if code == LATE {
                        self.overdue.fetch_add(1, Relaxed);
                    }
                    return;
                }
                Err(actual) => was = actual,
            }
        }
    }
    /// # Safety
    /// Control calls are serialized, and the output callback remains the sole renderer.
    pub unsafe fn mute(&self, value: bool) {
        if value {
            self.muted.store(true, SeqCst);
            self.comparison.cancel();
        }
        self.comparison.take_peaks();
        self.last_mute
            .store(self.published.load(SeqCst) + 1, SeqCst);
        if !value {
            self.muted.store(false, SeqCst);
        }
        self.mute_version.fetch_add(1, SeqCst);
    }
    pub fn capture_fault(&self) {
        self.input_failed.store(true, SeqCst);
    }
    pub fn check_timeout(&self, threshold: u64) {
        if self.micros().saturating_sub(self.last_input.load(SeqCst)) > threshold {
            self.capture_fault();
        }
    }
    pub fn measure(&self, dt: u64) {
        self.histogram[dt.div_ceil(1000).min((BUCKETS - 1) as u64) as usize].fetch_add(1, Relaxed);
        self.accumulated.fetch_add(dt, Relaxed);
        self.measured.fetch_add(1, SeqCst);
    }
    #[cfg(feature = "testing")]
    pub fn histogram(&self, index: i32) -> u64 {
        self.histogram
            .get(index as usize)
            .map_or(0, |bin| bin.load(SeqCst))
    }
    pub fn latency(&self, measured: u64) -> (u64, u64) {
        if measured == 0 {
            return (0, 0);
        }
        let mut sum = 0;
        let mut p95 = 0;
        for (index, bin) in self.histogram.iter().enumerate() {
            sum += bin.load(Relaxed);
            if sum * 100 >= 95 * measured {
                p95 = index as u64 * 1000;
                break;
            }
        }
        (self.accumulated.load(Relaxed) / measured, p95)
    }
    /// # Safety
    /// Exclusively called by the input callback during a hardware session.
    pub unsafe fn ingest(&self, pcm: &[f32]) {
        if self.input_failed.load(SeqCst) || pcm.is_empty() {
            return;
        }
        self.last_input.store(self.micros(), SeqCst);
        self.inputs.fetch_add(1, Relaxed);
        let state = unsafe { &mut *self.input.get() };
        // Destructure to keep the resampler's exclusive borrow disjoint from
        // the staging state it invokes per output sample.
        let Input {
            convert,
            staging,
            input,
            registration_hop,
            mask_frames,
            fill,
            seq,
            local_epoch,
            hop_epoch,
            captured,
        } = state;
        convert.feed(pcm, |raw, taps, history| {
            if *fill == 0 {
                *hop_epoch = (self.rec.load(Acquire) >> 32) as u32;
            }
            let mut mask = self.muted.load(Acquire);
            if mask {
                *mask_frames = FRAMES;
            } else if *mask_frames != 0 {
                mask = true;
                *mask_frames -= 1;
            }
            staging.x[*fill] = if mask { 0.0 } else { raw };
            if *fill % 3 == 0 {
                let down = if !mask || *hop_epoch & 1 != 0 {
                    crate::resampler::dot(taps, history)
                } else {
                    0.0
                };
                if *hop_epoch & 1 != 0 {
                    registration_hop[*fill / 3] = down;
                }
                input.x[*fill / 3] = if mask { 0.0 } else { down };
            }
            *fill += 1;
            if *fill != FRAMES {
                return;
            }
            *seq += 1;
            staging.seq = *seq;
            input.seq = *seq;
            self.published.store(*seq, Release);
            if self.muted.load(Acquire) {
                self.last_mute.store(*seq + 1, SeqCst);
            }
            if !self.dry.push(*staging) {
                self.missing.fetch_add(1, Relaxed);
                self.fail(self.generation.load(SeqCst), CONGESTION);
            }
            let rec = self.rec.load(Acquire);
            let epoch = (rec >> 32) as u32;
            if epoch != *local_epoch {
                (unsafe { &mut *self.capture.get() })[..*captured].fill(0.0);
                *local_epoch = epoch;
                *captured = 0;
            }
            if epoch & 1 != 0 && epoch == *hop_epoch && *captured < RECORD {
                (unsafe { &mut *self.capture.get() })[*captured..*captured + HOP]
                    .copy_from_slice(registration_hop);
                *captured += HOP;
                let _ = self.rec.compare_exchange(
                    rec,
                    (u64::from(epoch) << 32) | (*captured as u64 + 1),
                    SeqCst,
                    Acquire,
                );
            }
            registration_hop.fill(0.0);
            let generation = self.generation.load(SeqCst);
            if self.mode.load(SeqCst) >= READY {
                input.time = self.micros();
                input.generation = generation;
                if !self.requests.push(*input) {
                    self.fail(generation, CONGESTION);
                }
            }
            *fill = 0;
        });
    }
    fn take(&self, id: u64) -> Option<Packet> {
        let g = self.generation.load(SeqCst);
        while let Some(v) = self.results.front() {
            if v.generation != g || v.seq < id {
                self.results.pop();
                self.discarded.fetch_add(1, Relaxed);
                continue;
            }
            if v.seq != id {
                return None;
            }
            self.results.pop();
            return Some(v);
        }
        None
    }
    fn advance(&self, state: &mut Output) -> bool {
        let Some(raw) = self.dry.front() else {
            state.started = false;
            state.gain = 0.0;
            self.missing.fetch_add(1, Relaxed);
            return false;
        };
        let previous = state.playing.seq;
        state.playing = raw;
        self.dry.pop();
        if previous != 0 && raw.seq != previous + 1 {
            state.gain = 0.0;
            state.have_next = false;
            self.fail(self.generation.load(SeqCst), CONGESTION);
        }
        state.have = state.have_next
            && state.next.seq == raw.seq
            && state.next.generation == self.generation.load(SeqCst);
        if state.have {
            state.current = state.next;
        } else if self.mode.load(SeqCst) >= READY {
            if let Some(packet) = self.take(raw.seq) {
                state.current = packet;
                state.have = true;
            }
        }
        state.have_next = false;
        state.checked = false;
        if state.have {
            let _ = self.mode.compare_exchange(READY, LIVE, SeqCst, SeqCst);
        } else if self.mode.load(SeqCst) == LIVE {
            self.fail(self.generation.load(SeqCst), LATE);
        }
        true
    }
    fn sample(&self, state: &mut Output) -> (f32, f32) {
        let i = state.pos as usize;
        if !state.checked && i >= FRAMES - 96 {
            state.checked = true;
            if self.mode.load(SeqCst) >= READY {
                if let Some(packet) = self.take(state.playing.seq + 1) {
                    state.next = packet;
                    state.have_next = true;
                }
                if !state.have_next && self.mode.load(SeqCst) == LIVE {
                    self.early_fades.fetch_add(1, Relaxed);
                }
            }
        }
        let use_wet = state.have
            && (!state.checked || state.have_next)
            && self.mode.load(SeqCst) == LIVE
            && state.current.generation == self.generation.load(SeqCst);
        let raw = state.playing.x[i];
        let raw_next = if i + 1 < FRAMES {
            state.playing.x[i + 1]
        } else {
            self.dry.front().map_or(raw, |following| following.x[0])
        };
        let (wet, wet_next) = if state.have {
            let index = i / 3;
            let wet = state.current.x[index];
            (
                wet,
                if index + 1 < HOP {
                    state.current.x[index + 1]
                } else if state.have_next {
                    state.next.x[0]
                } else {
                    wet
                },
            )
        } else {
            (0.0, 0.0)
        };
        let sample = nl_mix_sample(
            raw,
            raw_next,
            wet,
            wet_next,
            i as i32,
            state.pos - i as f64,
            state.gain,
            use_wet as i32,
            state.have as i32,
        );
        state.gain = sample.gain;
        if self.muted.load(Acquire) || state.playing.seq <= self.last_mute.load(SeqCst) {
            return (0.0, 0.0);
        }
        (sample.raw, sample.rendered)
    }
    /// # Safety
    /// Exclusively called by the output callback during a hardware session.
    pub unsafe fn play(&self, pcm: &mut [f32]) {
        self.outputs.fetch_add(1, Relaxed);
        let state = unsafe { &mut *self.output.get() };
        let version = self.mute_version.load(SeqCst);
        let capturing = self.comparison.begin(self.eligible());
        let target = self.target.load(Relaxed) as u32;
        if self.input_failed.load(SeqCst) {
            pcm.fill(0.0);
            return;
        }
        if self.dry.count() > target + 12 {
            while self.dry.count() > target {
                self.dry.pop();
            }
            self.missing.fetch_add(1, Relaxed);
            state.started = false;
            state.have_next = false;
            if self.mode.load(SeqCst) == LIVE {
                self.fail(self.generation.load(SeqCst), LATE);
            }
        }
        if !state.started {
            if self.dry.count() < target {
                if capturing {
                    self.comparison.finish(false);
                }
                pcm.fill(0.0);
                return;
            }
            state.started = true;
            state.pos = 0.0;
            state.gain = 0.0;
            state.filtered = 0.0;
            if !self.advance(state) {
                if capturing {
                    self.comparison.finish(false);
                }
                pcm.fill(0.0);
                return;
            }
        }
        state.filtered = nl_playout_filter(
            state.filtered,
            state.pos,
            self.dry.count(),
            target as i32,
            pcm.len() as i32,
        );
        let ratio = nl_playout_ratio(state.filtered);
        let (mut raw_peak, mut wet_peak) = (0.0_f32, 0.0_f32);
        let mut rendered_all = true;
        for i in 0..pcm.len() {
            if state.pos >= FRAMES as f64 {
                state.pos -= FRAMES as f64;
                if !self.advance(state) {
                    pcm[i..].fill(0.0);
                    rendered_all = false;
                    break;
                }
            }
            let (raw, wet) = self.sample(state);
            pcm[i] = wet;
            raw_peak = raw_peak.max(raw.abs());
            wet_peak = wet_peak.max(wet.abs());
            if capturing {
                self.comparison.append(raw, wet, state.playing.seq);
            }
            state.pos += ratio;
        }
        let silenced = self.input_failed.load(SeqCst)
            || self.muted.load(SeqCst)
            || self.mute_version.load(SeqCst) != version;
        if silenced {
            pcm.fill(0.0);
        } else {
            self.comparison.publish_peaks(raw_peak, wet_peak);
        }
        if capturing {
            self.comparison
                .finish(rendered_all && self.eligible() && !silenced);
        }
    }
    fn eligible(&self) -> bool {
        self.mode.load(SeqCst) == LIVE
            && !self.muted.load(SeqCst)
            && !self.input_failed.load(SeqCst)
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn comparison_start(&self) -> bool {
        self.eligible() && self.comparison.start(self.published.load(Acquire) + 2)
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn comparison_cancel(&self) {
        self.comparison.cancel();
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn comparison_progress(&self) -> i32 {
        if !self.eligible() {
            self.comparison.cancel();
        }
        self.comparison.progress()
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn comparison_take(&self, raw: &mut [f32], wet: &mut [f32]) -> i32 {
        if !self.eligible() {
            self.comparison.cancel();
            return 0;
        }
        self.comparison.take(raw, wet)
    }
    pub fn levels(&self) -> (f32, f32) {
        let levels = self.comparison.take_peaks();
        if self.muted.load(SeqCst) || self.input_failed.load(SeqCst) {
            (0.0, 0.0)
        } else {
            levels
        }
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn record(&self) {
        let ep = (self.rec.load(SeqCst) >> 32) as u32;
        self.rec
            .store((u64::from(ep.wrapping_add(2) | 1) << 32) | 1, SeqCst);
    }
    /// # Safety
    /// The caller owns the serialized control path.
    pub unsafe fn cancel(&self) {
        self.rec.fetch_and(0xffff_fffe_0000_0000, SeqCst);
    }
    pub fn recording(&self) -> i32 {
        self.rec.load(SeqCst) as u32 as i32
    }
    /// # Safety
    /// The caller owns the serialized control path; the input callback publishes completion.
    pub unsafe fn take_recording(&self, dst: &mut [f32]) -> i32 {
        if dst.len() < RECORD || self.recording() != RECORD as i32 + 1 {
            return 0;
        }
        let capture = unsafe { &mut *self.capture.get() };
        dst[..RECORD].copy_from_slice(capture);
        capture.fill(0.0);
        self.cancel();
        RECORD as i32
    }
}
impl Drop for Timeline {
    fn drop(&mut self) {
        for sample in self.capture.get_mut() {
            unsafe {
                std::ptr::write_volatile(sample, 0.0);
            }
        }
    }
}
