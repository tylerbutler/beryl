//// Shared error types and formatting helpers for actor calls, actor startup,
//// and Erlang operation failures.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/otp/actor

/// Errors returned by synchronous actor calls.
pub type CallError {
  /// The target actor process was not registered or no longer existed.
  CallUnavailable
  /// The target actor exited while handling the call.
  CallDown(
    /// Process exit reason reported by the BEAM monitor.
    reason: process.ExitReason,
  )
  /// The actor did not reply before the call timeout elapsed.
  CallTimedOut
  /// The caller passed a non-positive timeout value.
  CallInvalidTimeout(
    /// The rejected timeout duration in milliseconds.
    timeout_milliseconds: Int,
  )
}

/// Opaque Erlang term describing a lower-level runtime or FFI operation failure.
///
/// Format with `describe_operation_failure` for logging or diagnostics.
pub type OperationFailure

/// Formats an `OperationFailure` term into a printable string.
///
/// Uses Erlang's `~tP` formatter at print depth `10` with a 512-character
/// limit, truncated to at most 512 graphemes.
@external(erlang, "beryl_error_ffi", "describe_operation_failure")
pub fn describe_operation_failure(failure: OperationFailure) -> String

/// Formats a `CallError` as a human-readable string.
///
/// ## Examples
///
/// ```gleam
/// import beryl/error
///
/// error.describe_call_error(error.CallTimedOut)
/// // -> "actor call timed out"
/// ```
pub fn describe_call_error(error: CallError) -> String {
  case error {
    CallUnavailable -> "actor unavailable"
    CallDown(reason) -> "actor exited: " <> exit_reason_to_string(reason)
    CallTimedOut -> "actor call timed out"
    CallInvalidTimeout(timeout) ->
      "invalid actor call timeout: " <> int.to_string(timeout) <> " ms"
  }
}

/// Opaque error describing why an actor failed to start.
///
/// Construct from `gleam/otp/actor.StartError` with `from_actor_start_error`
/// and format with `describe_start_failure`.
pub opaque type StartFailure {
  StartFailure(reason: StartFailureReason)
}

type StartFailureReason {
  StartTimedOut
  StartFailed(String)
  StartExited(process.ExitReason)
}

/// Formats a `StartFailure` as a human-readable string.
///
/// ## Examples
///
/// ```gleam
/// import beryl/error
/// import gleam/otp/actor
///
/// error.from_actor_start_error(actor.InitTimeout)
/// |> error.describe_start_failure()
/// // -> "actor init timed out"
/// ```
pub fn describe_start_failure(failure: StartFailure) -> String {
  case failure.reason {
    StartTimedOut -> "actor init timed out"
    StartFailed(reason) -> "actor init failed: " <> reason
    StartExited(reason) ->
      "actor init exited: " <> exit_reason_to_string(reason)
  }
}

/// Converts a `gleam/otp/actor.StartError` into a `StartFailure`.
pub fn actor_start_error_to_start_failure(
  error: actor.StartError,
) -> StartFailure {
  case error {
    actor.InitTimeout -> StartFailure(StartTimedOut)
    actor.InitFailed(reason) -> StartFailure(StartFailed(reason))
    actor.InitExited(reason) -> StartFailure(StartExited(reason))
  }
}

/// Alias for `actor_start_error_to_start_failure`.
pub fn from_actor_start_error(error: actor.StartError) -> StartFailure {
  actor_start_error_to_start_failure(error)
}

fn exit_reason_to_string(reason: process.ExitReason) -> String {
  case reason {
    process.Normal -> "normal"
    process.Killed -> "killed"
    process.Abnormal(reason) -> "abnormal: " <> describe_abnormal_exit(reason)
  }
}

@external(erlang, "beryl_error_ffi", "describe_operation_failure")
fn describe_abnormal_exit(reason: Dynamic) -> String
