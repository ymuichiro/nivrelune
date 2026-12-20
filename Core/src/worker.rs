//! VoxLock v2 worker DSP. Shared by the ORT CPU and MLX graph backends.

use std::f64::consts::TAU;
use std::mem::size_of;
use std::slice;

const RATE: usize = 16_000;
const FFT: usize = 512;
const HOP: usize = 128;
const PAD: usize = FFT / 2;
const ENROLL_LENGTH: usize = 3 * RATE;
const MAX_ENROLL_LENGTH: usize = 30 * RATE;
const ENERGY_FRAME: usize = RATE / 100;
const ENERGY_WINDOW: usize = ENROLL_LENGTH / ENERGY_FRAME;
const ENERGY_FLOOR: f64 = 1.0e-7;

const OK: i32 = 0;
const INVALID: i32 = 2;
const INSUFFICIENT_VOICE: i32 = 3;

fn values_valid(values: &[f32]) -> bool {
    values
        .iter()
        .all(|value| value.is_finite() && value.abs() < 1.0e6)
}

fn compatible_len(count: usize) -> bool {
    count <= (isize::MAX as usize) / size_of::<f32>()
}

fn select_enrollment(pcm: &[f32]) -> Result<usize, i32> {
    if !(ENROLL_LENGTH..=MAX_ENROLL_LENGTH).contains(&pcm.len()) {
        return Err(INSUFFICIENT_VOICE);
    }
    if !values_valid(pcm) {
        return Err(INVALID);
    }

    // The enrollment window is chosen on the same 10 ms grid, using double
    // precision and the original strict comparison (the earlier tie wins).
    let mut energy = Vec::with_capacity(pcm.len() / ENERGY_FRAME);
    let mut sum = 0.0_f64;
    let mut best = -1.0_f64;
    let mut offset = 0;
    for (index, frame) in pcm.as_chunks::<ENERGY_FRAME>().0.iter().enumerate() {
        let mut mean = 0.0_f64;
        for &sample in frame {
            let value = f64::from(sample);
            mean += value * value / ENERGY_FRAME as f64;
        }
        energy.push(mean);
        sum += mean;
        if index >= ENERGY_WINDOW {
            sum -= energy[index - ENERGY_WINDOW];
        }
        if index + 1 >= ENERGY_WINDOW && sum > best {
            best = sum;
            offset = index + 1 - ENERGY_WINDOW;
        }
    }

    let usable = energy[offset..offset + ENERGY_WINDOW]
        .iter()
        .filter(|&&value| value >= ENERGY_FLOOR)
        .count();
    if usable < 60 || best / ENERGY_WINDOW as f64 <= ENERGY_FLOOR {
        return Err(INSUFFICIENT_VOICE);
    }
    Ok(offset * ENERGY_FRAME)
}

/// Zero-length input is valid, matching the original value checker.
///
/// # Safety
/// Nonempty `values` must reference `count` readable, aligned floats.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_values_valid(values: *const f32, count: usize) -> i32 {
    if count == 0 {
        return 1;
    }
    if values.is_null() || !values.is_aligned() || !compatible_len(count) {
        return 0;
    }
    i32::from(values_valid(unsafe {
        slice::from_raw_parts(values, count)
    }))
}

/// Select the start sample of the strongest usable three-second enrollment.
/// Return the worker's existing success/error codes; offset changes on success only.
///
/// # Safety
/// `pcm` must reference `count` readable floats; `offset` must be writable.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_select_enrollment(
    pcm: *const f32,
    count: usize,
    offset: *mut usize,
) -> i32 {
    if pcm.is_null() || offset.is_null() || !pcm.is_aligned() || !offset.is_aligned() {
        return INVALID;
    }
    if !(ENROLL_LENGTH..=MAX_ENROLL_LENGTH).contains(&count) {
        return INSUFFICIENT_VOICE;
    }
    match select_enrollment(unsafe { slice::from_raw_parts(pcm, count) }) {
        Ok(start) => {
            unsafe { offset.write(start) };
            OK
        }
        Err(code) => code,
    }
}

fn reflect_padding(buffer: &mut [f32]) {
    for i in 0..PAD {
        buffer[i] = buffer[2 * PAD - i];
    }
}

/// Mirror the three received hops into the two left-padding frames.
///
/// # Safety
/// `buffer` must reference `count` exclusively writable floats.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_reflect_padding(buffer: *mut f32, count: usize) -> i32 {
    if buffer.is_null() || !buffer.is_aligned() || count < PAD + 3 * HOP || !compatible_len(count) {
        return 0;
    }
    reflect_padding(unsafe { slice::from_raw_parts_mut(buffer, count) });
    1
}

fn advance_input(buffer: &mut [f32], frames: usize) {
    let start = frames * HOP;
    buffer.copy_within(start..start + FFT - HOP, 0);
}

/// Keep the overlapping samples for the next graph call. The trailing buffer
/// is intentionally retained, as the next pipe reads overwrite its input hops.
///
/// # Safety
/// `buffer` must reference `count` exclusively writable floats.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_advance_input(
    buffer: *mut f32,
    count: usize,
    frames: usize,
) -> i32 {
    if buffer.is_null()
        || !buffer.is_aligned()
        || !(1..=3).contains(&frames)
        || count < frames * HOP + FFT - HOP
        || !compatible_len(count)
    {
        return 0;
    }
    advance_input(unsafe { slice::from_raw_parts_mut(buffer, count) }, frames);
    1
}

/// Each worker has independent overlap and synthesis-window history.
pub struct NLWorkerOla {
    samples: [f32; FFT],
    weight: [f32; FFT],
    window: [f32; FFT],
}

impl NLWorkerOla {
    fn new() -> Self {
        let mut window = [0.0; FFT];
        for (index, weight) in window.iter_mut().enumerate() {
            let hann = (0.5 - 0.5 * (TAU * index as f64 / FFT as f64).cos()) as f32;
            *weight = hann * hann;
        }
        Self {
            samples: [0.0; FFT],
            weight: [0.0; FFT],
            window,
        }
    }

    fn push(&mut self, frame: &[f32], output: Option<&mut [f32]>) -> bool {
        for (index, &sample) in frame.iter().enumerate() {
            self.samples[index] += sample;
            self.weight[index] += self.window[index];
        }
        if let Some(output) = output {
            for (index, value) in output.iter_mut().enumerate() {
                // Graph frames already include the synthesis window. Preserve
                // the model gain, float arithmetic, and finite-output check.
                *value = -0.5 * self.samples[index] / self.weight[index].max(1.0e-11);
                if !value.is_finite() {
                    return false;
                }
            }
        }
        self.samples.copy_within(HOP..FFT, 0);
        self.samples[FFT - HOP..].fill(0.0);
        self.weight.copy_within(HOP..FFT, 0);
        self.weight[FFT - HOP..].fill(0.0);
        true
    }
}

#[no_mangle]
pub extern "C" fn nl_worker_ola_create() -> *mut NLWorkerOla {
    Box::into_raw(Box::new(NLWorkerOla::new()))
}

/// # Safety
/// The non-null pointer must come from `nl_worker_ola_create` and be owned
/// exclusively by the caller. Do not call again after destruction.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_ola_destroy(state: *mut NLWorkerOla) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) });
    }
}

/// Consume an entire synthesis frame and optionally emit a single hop.
/// An empty output is the two-frame priming path (which emits no PCM).
///
/// # Safety
/// `state` must be an exclusively owned live state. The frame and optional
/// output must be disjoint valid, aligned buffers of their given lengths.
#[no_mangle]
pub unsafe extern "C" fn nl_worker_ola_push(
    state: *mut NLWorkerOla,
    frame: *const f32,
    frame_count: usize,
    output: *mut f32,
    output_count: usize,
) -> i32 {
    if state.is_null()
        || !state.is_aligned()
        || frame.is_null()
        || !frame.is_aligned()
        || frame_count != FFT
        || (output_count != 0 && output_count != HOP)
        || (output_count != 0 && (output.is_null() || !output.is_aligned()))
    {
        return 0;
    }
    let state = unsafe { &mut *state };
    let frame = unsafe { slice::from_raw_parts(frame, frame_count) };
    let output =
        (output_count != 0).then(|| unsafe { slice::from_raw_parts_mut(output, output_count) });
    i32::from(state.push(frame, output))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enrollment_uses_strongest_window_and_rejects_unusable_pcm() {
        let mut pcm = vec![0.125; ENROLL_LENGTH * 2];
        pcm[ENROLL_LENGTH..].fill(0.5);
        assert_eq!(select_enrollment(&pcm), Ok(ENROLL_LENGTH));
        assert_eq!(select_enrollment(&pcm[..ENROLL_LENGTH]), Ok(0));
        assert_eq!(
            select_enrollment(&pcm[..ENROLL_LENGTH - 1]),
            Err(INSUFFICIENT_VOICE)
        );
        let mut silent = vec![0.0; ENROLL_LENGTH];
        assert_eq!(select_enrollment(&silent), Err(INSUFFICIENT_VOICE));
        silent[ENERGY_FRAME] = 0.5;
        assert_eq!(select_enrollment(&silent), Err(INSUFFICIENT_VOICE));
        pcm[0] = f32::NAN;
        assert_eq!(select_enrollment(&pcm), Err(INVALID));
        pcm[0] = 1.0e6;
        assert_eq!(select_enrollment(&pcm), Err(INVALID));
    }

    #[test]
    fn padding_and_input_hops_preserve_exact_order() {
        let mut buffer: Vec<f32> = (0..FFT + 2 * HOP).map(|i| i as f32).collect();
        reflect_padding(&mut buffer);
        for (i, &sample) in buffer.iter().take(PAD).enumerate() {
            assert_eq!(sample, (2 * PAD - i) as f32);
        }
        let prior = buffer.clone();
        for frames in 1..=3 {
            buffer.clone_from(&prior);
            advance_input(&mut buffer, frames);
            assert_eq!(
                &buffer[..FFT - HOP],
                &prior[frames * HOP..frames * HOP + FFT - HOP]
            );
            assert_eq!(&buffer[FFT - HOP..], &prior[FFT - HOP..]);
        }
    }

    #[test]
    fn overlap_add_matches_reference_with_priming_and_gain() {
        let mut ola = NLWorkerOla::new();
        let mut expected_samples = [0.0_f32; FFT];
        let mut expected_weight = [0.0_f32; FFT];
        let window: Vec<f32> = (0..FFT)
            .map(|i| {
                let hann = (0.5 - 0.5 * (TAU * i as f64 / FFT as f64).cos()) as f32;
                hann * hann
            })
            .collect();
        for frame_index in 0..16 {
            let mut frame = [0.0; FFT];
            for i in 0..FFT {
                frame[i] = (frame_index as f32 * 0.031 + i as f32 * 0.0003) * window[i];
                expected_samples[i] += frame[i];
                expected_weight[i] += window[i];
            }
            if frame_index < 2 {
                assert!(ola.push(&frame, None));
            } else {
                let mut output = [0.0; HOP];
                assert!(ola.push(&frame, Some(&mut output)));
                for i in 0..HOP {
                    assert_eq!(
                        output[i],
                        -0.5 * expected_samples[i] / expected_weight[i].max(1.0e-11)
                    );
                }
            }
            // Literal reference shift, independent of the Rust slice operation.
            for i in 0..FFT - HOP {
                expected_samples[i] = expected_samples[i + HOP];
                expected_weight[i] = expected_weight[i + HOP];
            }
            expected_samples[FFT - HOP..].fill(0.0);
            expected_weight[FFT - HOP..].fill(0.0);
        }
    }

    #[test]
    fn ffi_checks_lengths_and_preserves_output_on_rejected_selection() {
        use std::ptr::{null, null_mut};
        let pcm = vec![0.0_f32; ENROLL_LENGTH];
        let mut offset = usize::MAX;
        unsafe {
            assert_eq!(
                nl_worker_select_enrollment(pcm.as_ptr(), pcm.len(), &mut offset),
                INSUFFICIENT_VOICE
            );
            assert_eq!(offset, usize::MAX);
            assert_eq!(nl_worker_values_valid(null(), 0), 1);
            assert_eq!(nl_worker_values_valid(null(), 2), 0);
            assert_eq!(nl_worker_reflect_padding(null_mut(), 0), 0);
            assert_eq!(nl_worker_advance_input(null_mut(), 0, usize::MAX), 0);
            let state = nl_worker_ola_create();
            assert_eq!(
                nl_worker_ola_push(state, pcm.as_ptr(), FFT - 1, null_mut(), 0),
                0
            );
            assert_eq!(
                nl_worker_ola_push(state, pcm.as_ptr(), FFT, null_mut(), HOP),
                0
            );
            assert_eq!(
                nl_worker_ola_push(state, pcm.as_ptr(), FFT, null_mut(), 0),
                1
            );
            let mut output = [1.0; HOP];
            assert_eq!(
                nl_worker_ola_push(state, pcm.as_ptr(), FFT, output.as_mut_ptr(), HOP),
                1
            );
            assert!(output.iter().all(|&value| value == 0.0));
            nl_worker_ola_destroy(state);
        }
    }
}
