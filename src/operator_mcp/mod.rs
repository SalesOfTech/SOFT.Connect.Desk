#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
mod frame;
#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
mod input;
mod lease;
#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
mod runtime;

#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
pub(crate) use frame::accept_response as accept_frame_response;
#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
pub(crate) use runtime::{
    blocks_operator_input, call, permits_wire, revoke_connection, revoke_window, WireCommand,
};
#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
mod credentials;
#[cfg(all(any(windows, target_os = "macos", target_os = "linux"), feature = "flutter", feature = "soft-connect-operator"))]
pub(crate) use credentials::app_call;
