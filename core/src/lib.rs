//! Local browser persistence exposed through a serialized, owned-buffer C ABI.
//! See `include/aer_core.h` for caller lifetime and pointer obligations.

mod storage;

use serde::Serialize;
use std::{
    ffi::c_void,
    panic::{catch_unwind, AssertUnwindSafe},
    ptr, slice, str,
};
use storage::{Command, Snapshot, Storage};

const MAX_INPUT_BYTES: usize = 1024 * 1024;

#[repr(C)]
pub struct AerBuffer {
    pub data: *mut u8,
    pub len: usize,
}

struct CoreHandle {
    storage: Result<Storage, String>,
}

#[derive(Serialize)]
struct Response {
    ok: bool,
    data: Option<Snapshot>,
    error: Option<String>,
}

impl Response {
    fn from_result(result: Result<Snapshot, String>) -> Self {
        match result {
            Ok(snapshot) => Self {
                ok: true,
                data: Some(snapshot),
                error: None,
            },
            Err(error) => Self {
                ok: false,
                data: None,
                error: Some(error),
            },
        }
    }

    fn into_buffer(self) -> AerBuffer {
        // Snapshot numbers are validated as finite before serialization.
        let bytes = serde_json::to_vec(&self).unwrap_or_else(|_| {
            b"{\"ok\":false,\"data\":null,\"error\":\"Could not encode storage response\"}".to_vec()
        });
        let mut bytes = bytes.into_boxed_slice();
        let buffer = AerBuffer {
            data: bytes.as_mut_ptr(),
            len: bytes.len(),
        };
        std::mem::forget(bytes);
        buffer
    }
}

fn contain_panic<F, T>(operation: F) -> Result<T, String>
where
    F: FnOnce() -> Result<T, String>,
{
    catch_unwind(AssertUnwindSafe(operation))
        .unwrap_or_else(|_| Err("Internal storage panic; operation could not be completed".into()))
}

// Bounds and null checks occur before constructing a foreign-memory slice.
unsafe fn input_utf8<'a>(bytes: *const u8, len: usize) -> Result<&'a str, String> {
    if len > MAX_INPUT_BYTES {
        return Err("Input exceeds the 1 MiB limit".into());
    }
    if len == 0 {
        return Ok("");
    }
    if bytes.is_null() {
        return Err("Input pointer is null".into());
    }
    str::from_utf8(slice::from_raw_parts(bytes, len))
        .map_err(|error| format!("Input is not valid UTF-8: {error}"))
}

/// Open a local database, retaining initialization failures for JSON reporting.
///
/// # Safety
/// `bytes` must point to `len` readable bytes when non-null. Serialize all use
/// of the returned handle and close it exactly once with `aer_core_close`.
#[no_mangle]
pub unsafe extern "C" fn aer_core_open(bytes: *const u8, len: usize) -> *mut c_void {
    catch_unwind(AssertUnwindSafe(|| {
        let storage = contain_panic(|| {
            let path = input_utf8(bytes, len)?;
            if path.is_empty() || path.contains('\0') {
                return Err("Database path must be nonempty UTF-8 without NUL bytes".into());
            }
            Storage::open(path)
        });
        Box::into_raw(Box::new(CoreHandle { storage })).cast()
    }))
    .unwrap_or(ptr::null_mut())
}

/// Execute a UTF-8 JSON command and return Rust-owned, non-NUL-terminated JSON.
///
/// # Safety
/// A non-null handle must be live and returned by `aer_core_open`. Input must
/// point to `len` readable bytes. Calls must not overlap on the same handle.
#[no_mangle]
pub unsafe extern "C" fn aer_core_call(
    handle: *mut c_void,
    bytes: *const u8,
    len: usize,
) -> AerBuffer {
    let response = contain_panic(|| {
        let result = contain_panic(|| {
            if handle.is_null() {
                return Err("Database handle is null; storage is unavailable".into());
            }
            let input = input_utf8(bytes, len)?;
            let command: Command = serde_json::from_str(input)
                .map_err(|error| format!("Invalid storage command: {error}"))?;
            let core = &mut *handle.cast::<CoreHandle>();
            match &mut core.storage {
                Ok(storage) => storage.execute(command),
                Err(error) => Err(error.clone()),
            }
        });
        Ok(Response::from_result(result).into_buffer())
    });
    response.unwrap_or_else(|error| Response::from_result(Err(error)).into_buffer())
}

/// Release an exact, unmodified buffer returned by `aer_core_call` once.
///
/// # Safety
/// The buffer must not have been freed or modified; foreign allocations cannot
/// be passed here. A zero-initialized buffer is accepted as a no-op.
#[no_mangle]
pub unsafe extern "C" fn aer_core_buffer_free(buffer: AerBuffer) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !buffer.data.is_null() {
            let raw = ptr::slice_from_raw_parts_mut(buffer.data, buffer.len);
            drop(Box::from_raw(raw));
        }
    }));
}

/// Close an owned handle; null is accepted as a no-op.
///
/// # Safety
/// Non-null handles must come from `aer_core_open` and have no concurrent use.
/// Calling this twice or reusing a closed handle is invalid.
#[no_mangle]
pub unsafe extern "C" fn aer_core_close(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            drop(Box::from_raw(handle.cast::<CoreHandle>()));
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::contain_panic;

    #[test]
    fn storage_panic_becomes_error_instead_of_unwinding() {
        let result: Result<(), String> = contain_panic(|| panic!("deliberate test panic"));
        assert!(result.unwrap_err().contains("panic"));
    }
}
