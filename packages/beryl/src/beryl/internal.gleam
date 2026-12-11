//// Shared package-internal helpers for logger construction, callback crash
//// isolation, and binary-copied payload previews.
////
//// Kept separate from the root `beryl` module so internal modules (`runtime`,
//// `pubsub_membership`, `transport/server`) can share logging configuration
//// and crash boundaries without circular imports.

import beryl/log.{type Logger}
import gleam/int
import gleam/string

/// Package-internal alias for `beryl/log.Level`.
pub type LogLevel =
  log.Level

/// Internal logging configuration unpacked from `beryl.LoggingConfig`.
pub type LoggingConfig {
  LoggingConfig(
    /// Minimum severity emitted by loggers created from this config.
    level: LogLevel,
    /// When `True`, `preview_metadata` includes a truncated payload preview.
    include_payloads: Bool,
    /// Maximum grapheme count sliced by `preview_metadata` when enabled.
    payload_preview_bytes: Int,
  )
}

/// Creates a `Logger` named `name` with `config.level` as its minimum level.
pub fn configured_logger(name: String, config: LoggingConfig) -> Logger {
  log.new(name)
  |> log.with_level(config.level)
}

/// Wraps `error` in `Error(error)` for use as a `bool.guard` return value.
pub fn result_error(error: e) -> Result(a, e) {
  Error(error)
}

// nolint: stringly_typed_error -- the error is the formatted BEAM crash description; callers wrap or log it at use sites
/// Runs `callback` inside an Erlang `try ... catch` boundary
/// (`beryl_ffi:rescue/1`) that converts `error`, `exit`, and `throw` crashes
/// into `Error(description)`.
///
/// Formats `Class:Reason` into at most 256 Unicode code points and up to three
/// stack frames (`Module:Function/Arity` plus sanitized basename and line)
/// into at most 256 code points without formatting stack arguments, then
/// copies the resulting binary so crash reports do not retain caller binaries.
@external(erlang, "beryl_ffi", "rescue")
pub fn rescue(callback: fn() -> value) -> Result(value, String)

/// Creates a `Logger` named `name` with the default `Debug` minimum level.
pub fn logger(name: String) -> Logger {
  log.new(name)
}

@external(erlang, "binary", "copy")
fn copy_preview(text: String) -> String

/// Slices `text` to at most `max(max_length, 0)` graphemes and copies the
/// slice into an independent binary via `binary:copy/1`.
fn safe_preview(text: String, max_length: Int) -> String {
  let safe_length = int.max(max_length, 0)
  string.slice(text, 0, safe_length)
  // Copy the final slice so a raw OTP Logger report cannot retain the frame.
  // String concatenation and string.repeat do not guarantee a fresh copy.
  |> copy_preview
}

/// Returns `[#(key, preview)]` when `config.include_payloads` is `True`, or
/// `[]` when `False`.
///
/// Uses `safe_preview` so OTP Logger handlers cannot retain references to large
/// original WebSocket frame binaries.
pub fn preview_metadata(
  key: String,
  text: String,
  config: LoggingConfig,
) -> List(#(String, String)) {
  case config.include_payloads {
    True -> [#(key, safe_preview(text, config.payload_preview_bytes))]
    False -> []
  }
}
