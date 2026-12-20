use std::sync::atomic::{compiler_fence, Ordering};

const PROFILE_BYTES: usize = 10_151_408;
const SIGNATURE: &[u8] = b"VoxLock-1.2.0-v2";

fn valid_sample(value: f32) -> bool {
    value.is_finite() && value.abs() < 1e6_f32
}

fn valid_profile(bytes: &[u8]) -> bool {
    if bytes.len() != PROFILE_BYTES || !bytes.starts_with(SIGNATURE) {
        return false;
    }
    let mut nonzero = false;
    for bytes in bytes[SIGNATURE.len()..].as_chunks::<4>().0 {
        let value = f32::from_le_bytes(*bytes);
        if !valid_sample(value) {
            return false;
        }
        nonzero |= value != 0.0;
    }
    nonzero
}

/// # Safety
/// A non-null pointer must refer to `length` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn nl_wire_valid_profile(bytes: *const u8, length: usize) -> i32 {
    if bytes.is_null() || length != PROFILE_BYTES {
        return 0;
    }
    i32::from(valid_profile(std::slice::from_raw_parts(bytes, length)))
}

/// # Safety
/// A non-null pointer must refer to `count` aligned and readable float samples.
#[no_mangle]
pub unsafe extern "C" fn nl_wire_valid_pcm(samples: *const f32, count: usize) -> i32 {
    if samples.is_null() || count > isize::MAX as usize / std::mem::size_of::<f32>() {
        return 0;
    }
    i32::from(
        std::slice::from_raw_parts(samples, count)
            .iter()
            .copied()
            .all(valid_sample),
    )
}

/// # Safety
/// A non-null pointer must refer to `count` writable bytes with exclusive access.
#[no_mangle]
pub unsafe extern "C" fn nl_wire_wipe(bytes: *mut u8, count: usize) {
    if bytes.is_null() || count > isize::MAX as usize {
        return;
    }
    for byte in std::slice::from_raw_parts_mut(bytes, count) {
        std::ptr::write_volatile(byte, 0);
    }
    compiler_fence(Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_and_valid_profiles() {
        let mut blob = vec![0; PROFILE_BYTES];
        blob[..SIGNATURE.len()].copy_from_slice(SIGNATURE);
        assert!(!valid_profile(&blob));
        blob[SIGNATURE.len()..SIGNATURE.len() + 4].copy_from_slice(&0.125_f32.to_le_bytes());
        assert!(valid_profile(&blob));
        blob[PROFILE_BYTES - 4..].copy_from_slice(&f32::NAN.to_le_bytes());
        assert!(!valid_profile(&blob));
        blob[PROFILE_BYTES - 4..].copy_from_slice(&1e6_f32.to_le_bytes());
        assert!(!valid_profile(&blob));
        assert!(!valid_profile(&blob[..blob.len() - 1]));
    }

    #[test]
    fn pcm_validation_and_wipe() {
        let pcm = [1.0, -1.0, f32::INFINITY];
        assert_eq!(unsafe { nl_wire_valid_pcm(pcm.as_ptr(), 2) }, 1);
        assert_eq!(unsafe { nl_wire_valid_pcm(pcm.as_ptr(), 3) }, 0);
        let mut bytes = [1, 2, 3, 4];
        unsafe { nl_wire_wipe(bytes.as_mut_ptr(), bytes.len()) };
        assert_eq!(bytes, [0; 4]);
    }
}
