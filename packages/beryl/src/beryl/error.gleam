
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/otp/actor

pub type CallError {
  CallUnavailable
  CallDown(
    reason: process.ExitReason,
  )
  CallTimedOut
  CallInvalidTimeout(
    timeout_milliseconds: Int,
  )
}

pub type OperationFailure

@external(erlang, "beryl_error_ffi", "describe_operation_failure")
pub fn describe_operation_failure(failure: OperationFailure) -> String

pub fn describe_call_error(error: CallError) -> String {
  case error {
    CallUnavailable -> "actor unavailable"
    CallDown(reason) -> "actor exited: " <> exit_reason_to_string(reason)
    CallTimedOut -> "actor call timed out"
    CallInvalidTimeout(timeout) ->
      "invalid actor call timeout: " <> int.to_string(timeout) <> " ms"
  }
}

pub opaque type StartFailure {
  StartFailure(reason: StartFailureReason)
}

type StartFailureReason {
  StartTimedOut
  StartFailed(String)
  StartExited(process.ExitReason)
}

pub fn describe_start_failure(failure: StartFailure) -> String {
  case failure.reason {
    StartTimedOut -> "actor init timed out"
    StartFailed(reason) -> "actor init failed: " <> reason
    StartExited(reason) ->
      "actor init exited: " <> exit_reason_to_string(reason)
  }
}

pub fn actor_start_error_to_start_failure(
  error: actor.StartError,
) -> StartFailure {
  case error {
    actor.InitTimeout -> StartFailure(StartTimedOut)
    actor.InitFailed(reason) -> StartFailure(StartFailed(reason))
    actor.InitExited(reason) -> StartFailure(StartExited(reason))
  }
}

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
