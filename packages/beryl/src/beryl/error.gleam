//// Shared beryl-owned error helpers.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/otp/actor

/// A synchronous actor call could not obtain a reply.
///
/// Exhaustive matches must include `CallInvalidTimeout`, even when the
/// configured timeout is known to be valid.
pub type CallError {
  /// The actor could not be reached for the call.
  CallUnavailable
  /// The actor exited before replying.
  CallDown(
    /// The exit reason reported by the actor monitor.
    reason: process.ExitReason,
  )
  /// The actor did not reply before the call deadline.
  CallTimedOut
  /// The timeout is outside the supported range of 1..4_294_967_295 ms.
  CallInvalidTimeout(
    /// The rejected timeout in milliseconds.
    timeout_milliseconds: Int,
  )
}

/// An underlying native operation failure, retained without lossy conversion.
///
/// Only native operation boundaries construct this value. Format it on demand
/// with `describe_operation_failure`; the original reason remains intact.
pub type OperationFailure

/// Describe a native failure with limited nesting and output length.
@external(erlang, "beryl_error_ffi", "describe_operation_failure")
pub fn describe_operation_failure(failure: OperationFailure) -> String

/// Describe an actor-call failure, including its original exit reason.
pub fn describe_call_error(error: CallError) -> String {
  case error {
    CallUnavailable -> "actor unavailable"
    CallDown(reason) -> "actor exited: " <> exit_reason_to_string(reason)
    CallTimedOut -> "actor call timed out"
    CallInvalidTimeout(timeout) ->
      "invalid actor call timeout: " <> int.to_string(timeout) <> " ms"
  }
}

/// A stable description of an internal beryl actor startup failure.
///
/// This type hides OTP's `actor.StartError` so public APIs do not expose
/// dependency-specific error constructors.
pub opaque type StartFailure {
  StartFailure(reason: StartFailureReason)
}

type StartFailureReason {
  StartTimedOut
  StartFailed(String)
  StartExited(process.ExitReason)
}

/// Return a human-readable description of a startup failure.
///
/// Abnormal exits retain their underlying reason internally. Their description
/// includes a depth- and length-limited rendering so large exit terms cannot
/// produce diagnostic output of any size.
pub fn describe_start_failure(failure: StartFailure) -> String {
  case failure.reason {
    StartTimedOut -> "actor init timed out"
    StartFailed(reason) -> "actor init failed: " <> reason
    StartExited(reason) ->
      "actor init exited: " <> exit_reason_to_string(reason)
  }
}

/// Convert a `gleam/otp/actor.StartError` to beryl's `StartFailure`.
pub fn actor_start_error_to_start_failure(
  error: actor.StartError,
) -> StartFailure {
  case error {
    actor.InitTimeout -> StartFailure(StartTimedOut)
    actor.InitFailed(reason) -> StartFailure(StartFailed(reason))
    actor.InitExited(reason) -> StartFailure(StartExited(reason))
  }
}

/// Compatibility alias for `actor_start_error_to_start_failure`.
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
