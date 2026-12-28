//! Universal C ABI exports usable directly from dart:ffi across Android, iOS,
//! Windows, macOS, Linux, and HarmonyOS (OHOS).

use crate::api;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn to_c_string(text: String) -> *mut c_char {
    CString::new(text)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"interior NUL\"}").unwrap())
        .into_raw()
}

fn json_ok<T: serde::Serialize>(value: T) -> *mut c_char {
    let payload = serde_json::json!({ "ok": true, "data": value }).to_string();
    to_c_string(payload)
}

fn json_err(message: impl Into<String>) -> *mut c_char {
    let payload = serde_json::json!({ "ok": false, "error": message.into() }).to_string();
    to_c_string(payload)
}

/// Returns a JSON envelope `{ "ok": true, "data": "<version>" }`.
#[no_mangle]
pub extern "C" fn ovp_ping() -> *mut c_char {
    json_ok(api::ping_rust())
}

/// Opens (or reuses) the persistent `AppHost` instance bound to `data_dir`.
///
/// # Safety
/// `data_dir` must be a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn ovp_host_open(data_dir: *const c_char) -> *mut c_char {
    if data_dir.is_null() {
        return json_err("data_dir pointer is null");
    }
    let dir = match CStr::from_ptr(data_dir).to_str() {
        Ok(s) => s,
        Err(_) => return json_err("data_dir is not valid UTF-8"),
    };
    match api::open_app_host(dir) {
        Ok(val) => json_ok(val),
        Err(err) => json_err(err),
    }
}

/// Dispatches a production host command (`plugins.*`, `media.*`, `library.*`, `proxy.*`, etc.).
///
/// # Safety
/// `action` and `params_json` must be valid NUL-terminated UTF-8 C strings (or null for empty params).
#[no_mangle]
pub unsafe extern "C" fn ovp_host_dispatch(
    action: *const c_char,
    params_json: *const c_char,
) -> *mut c_char {
    if action.is_null() {
        return json_err("action pointer is null");
    }
    let action_str = match CStr::from_ptr(action).to_str() {
        Ok(s) => s,
        Err(_) => return json_err("action is not valid UTF-8"),
    };
    let params = if params_json.is_null() {
        serde_json::Value::Object(Default::default())
    } else {
        let raw = match CStr::from_ptr(params_json).to_str() {
            Ok(s) => s,
            Err(_) => return json_err("params_json is not valid UTF-8"),
        };
        match serde_json::from_str::<serde_json::Value>(raw) {
            Ok(v) => v,
            Err(e) => return json_err(format!("params_json 无效: {e}")),
        }
    };
    match api::app_host_dispatch(action_str, params) {
        Ok(val) => json_ok(val),
        Err(err) => json_err(err),
    }
}

/// Frees a C string previously returned by `ovp_*`.
///
/// # Safety
/// `ptr` must have been allocated by an `ovp_*` function and freed at most once.
#[no_mangle]
pub unsafe extern "C" fn ovp_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}
