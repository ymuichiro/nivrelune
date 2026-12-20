use std::ffi::c_void;

const TAPS: usize = 64;
const PHASES: usize = 256;
const FRAMES: f64 = 384.0;

/// State belongs exclusively to the input callback after configuration. The
/// filter tables and mirrored history are allocated once, before audio starts.
pub struct Resampler {
    full: Vec<[f32; TAPS]>,
    voice: Vec<[f32; TAPS]>,
    history: [f32; 2 * TAPS],
    head: usize,
    until_next: f64,
    step: f64,
}

impl Resampler {
    pub(crate) fn new() -> Option<Self> {
        fn table() -> Option<Vec<[f32; TAPS]>> {
            let mut table = Vec::new();
            table.try_reserve_exact(PHASES).ok()?;
            table.resize(PHASES, [0.0; TAPS]);
            Some(table)
        }
        Some(Self {
            full: table()?,
            voice: table()?,
            history: [0.0; 2 * TAPS],
            head: 0,
            until_next: 0.0,
            step: 1.0,
        })
    }

    pub(crate) fn configure(&mut self, rate: f64) -> bool {
        if !rate.is_finite() || !(8_000.0..=192_000.0).contains(&rate) {
            return false;
        }
        self.step = rate / 48_000.0;
        let full_cut = if rate == 48_000.0 {
            1.0
        } else {
            (48_000.0 / rate).min(1.0) * 0.95
        };
        make_table(&mut self.full, full_cut);
        make_table(&mut self.voice, (16_000.0 / rate).min(1.0) * 0.88);
        true
    }

    pub(crate) fn feed(&mut self, input: &[f32], mut emit: impl FnMut(f32, &[f32; TAPS], &[f32])) {
        for &sample in input {
            self.head = (self.head + TAPS - 1) & (TAPS - 1);
            let sample = if sample.is_finite() {
                sample.clamp(-1.0, 1.0)
            } else {
                0.0
            };
            self.history[self.head] = sample;
            self.history[self.head + TAPS] = sample;
            self.until_next -= 1.0;
            while self.until_next < -1e-9 {
                // Both filters share the same centre and output sample clock.
                let phase = ((-self.until_next * PHASES as f64) as usize).min(PHASES - 1);
                let history = &self.history[self.head..self.head + TAPS];
                emit(dot(&self.full[phase], history), &self.voice[phase], history);
                self.until_next += self.step;
            }
        }
    }
}

fn make_table(table: &mut [[f32; TAPS]], cut: f64) {
    use std::f64::consts::PI;
    for (phase, row) in table.iter_mut().enumerate() {
        let mut sum = 0.0;
        for (tap, coefficient) in row.iter_mut().enumerate() {
            let t = tap as f64 - 31.0 - phase as f64 / PHASES as f64;
            let window = 0.08_f64.mul_add(
                (PI * t / 16.0).cos(),
                0.5_f64.mul_add((PI * t / 32.0).cos(), 0.42),
            );
            let sinc = if t.abs() < 1e-10 {
                cut
            } else {
                (PI * t * cut).sin() / (PI * t)
            };
            let v = window * sinc;
            *coefficient = v as f32;
            sum += v;
        }
        for coefficient in row {
            *coefficient /= sum as f32;
        }
    }
}

pub(crate) fn dot(coefficients: &[f32], history: &[f32]) -> f32 {
    // Keep the original order with separately rounded products. The compiler
    // may compute several products in parallel, but does not reorder the sum.
    coefficients
        .iter()
        .zip(history)
        .fold(0.0_f32, |value, (&coefficient, &sample)| {
            value + coefficient * sample
        })
}

type Emit = unsafe extern "C" fn(*mut c_void, f32, *const f32, *const f32);

#[no_mangle]
pub extern "C" fn nl_resampler_create() -> *mut Resampler {
    Resampler::new().map_or(std::ptr::null_mut(), |resampler| {
        Box::into_raw(Box::new(resampler))
    })
}

/// # Safety
/// A non-null pointer must be returned by create and cease being used before destroy.
#[no_mangle]
pub unsafe extern "C" fn nl_resampler_destroy(resampler: *mut Resampler) {
    if !resampler.is_null() {
        drop(Box::from_raw(resampler));
    }
}

/// # Safety
/// The resampler must be exclusively available to this call.
#[no_mangle]
pub unsafe extern "C" fn nl_resampler_configure(resampler: *mut Resampler, rate: f64) -> i32 {
    resampler
        .as_mut()
        .map_or(0, |resampler| i32::from(resampler.configure(rate)))
}

/// # Safety
/// The resampler and input buffer must be live, with exclusive access to the
/// resampler. The callback may read the taps/history for the current frame
/// during its call, but must not retain their pointers or re-enter the resampler.
#[no_mangle]
pub unsafe extern "C" fn nl_resampler_feed(
    resampler: *mut Resampler,
    pcm: *const f32,
    count: usize,
    context: *mut c_void,
    emit: Option<Emit>,
) {
    if pcm.is_null() || count > isize::MAX as usize / std::mem::size_of::<f32>() {
        return;
    }
    if let (Some(resampler), Some(emit)) = (resampler.as_mut(), emit) {
        let input = std::slice::from_raw_parts(pcm, count);
        resampler.feed(input, |raw, taps, history| {
            emit(context, raw, taps.as_ptr(), history.as_ptr());
        });
    }
}

/// # Safety
/// Both buffers must have TAPS readable float elements and stay live for the call.
#[no_mangle]
pub unsafe extern "C" fn nl_resampler_voice_sample(taps: *const f32, history: *const f32) -> f32 {
    if taps.is_null() || history.is_null() {
        return 0.0;
    }
    dot(
        std::slice::from_raw_parts(taps, TAPS),
        std::slice::from_raw_parts(history, TAPS),
    )
}

#[repr(C)]
pub struct MixSample {
    pub raw: f32,
    pub rendered: f32,
    pub gain: f32,
}

#[no_mangle]
pub extern "C" fn nl_mix_sample(
    raw: f32,
    raw_next: f32,
    wet: f32,
    wet_next: f32,
    position: i32,
    fraction: f64,
    gain: f32,
    use_wet: i32,
    has_wet: i32,
) -> MixSample {
    let step = if use_wet != 0 {
        1.0 / 96.0
    } else {
        -1.0 / 96.0
    };
    let gain = (gain + step).clamp(0.0, 1.0);
    let fraction = fraction as f32;
    let raw = (raw_next - raw).mul_add(fraction, raw);
    let rendered = if has_wet != 0 && gain > 0.0 {
        let wet = wet + (wet_next - wet) * ((position % 3) as f32 + fraction) / 3.0;
        (wet - raw).mul_add(gain, raw)
    } else {
        raw
    };
    MixSample {
        raw: raw.clamp(-1.0, 1.0),
        rendered: rendered.clamp(-1.0, 1.0),
        gain,
    }
}

#[no_mangle]
pub extern "C" fn nl_playout_filter(
    filtered: f64,
    position: f64,
    depth: u32,
    target: i32,
    quantum: i32,
) -> f64 {
    let error = (f64::from(depth) + 1.0 - position / FRAMES) - f64::from(target);
    (f64::from(quantum) / 48_000.0)
        .min(1.0)
        .mul_add(error - filtered, filtered)
}

#[no_mangle]
pub extern "C" fn nl_playout_ratio(filtered: f64) -> f64 {
    1.0 + (filtered * 0.00065).clamp(-0.002, 0.002)
}

#[no_mangle]
pub extern "C" fn nl_target_blocks(
    rate: f64,
    input_size: u32,
    output_size: u32,
    batch: i32,
) -> i32 {
    let (minimum, budget) = if batch == 1 { (6, 0.038) } else { (10, 0.069) };
    if !rate.is_finite() || rate <= 0.0 {
        return minimum;
    }
    let quantum = f64::from(input_size) / rate + f64::from(output_size) / 48_000.0;
    (((budget + quantum) / 0.008).ceil() as i32).clamp(minimum, 32)
}
