//// Shared package-internal helpers for logger construction, crash rescue, and
//// binary-safe payload log previews.

import beryl/log.{type Logger}
import gleam/int
import gleam/string

/// Internal alias for `beryl/log.Level`.
pub type LogLevel =
  log.Level

/// Internal logging configuration mirrored from `beryl.LoggingConfig` so
/// internal modules do not depend on the root `beryl` module.
pub type LoggingConfig {
  LoggingConfig(
    level: LogLevel,
    include_payloads: Bool,
    payload_preview_bytes: Int,
  )
}

/// Creates a `Logger` named `name` with the minimum level from `config`.
pub fn configured_logger(name: String, config: LoggingConfig) -> Logger {
  log.new(name)
  |> log.with_level(config.level)
}

/// Typed `Error` constructor helper for use in `bool.guard` return clauses.
pub fn result_error(error: e) -> Result(a, e) {
  Error(error)
}

// nolint: stringly_typed_error -- the error is the formatted BEAM crash description; callers wrap or log it at use sites
/// Executes `callback` inside an Erlang crash boundary (`beryl_ffi:rescue/1`),
/// returning `Ok(value)` or `Error(formatted_crash_reason)` for callback
/// isolation.
@external(erlang, "beryl_ffi", "rescue")
pub fn rescue(callback: fn() -> value) -> Result(value, String)

/// Creates a `Logger` named `name` with default `Debug` minimum level.
pub fn logger(name: String) -> Logger {
  log.new(name)
}

@external(erlang, "binary", "copy")
fn copy_preview(text: String) -> String

fn safe_preview(text: String, max_length: Int) -> String {
  let safe_length = int.max(max_length, 0)
  string.slice(text, 0, safe_length)
  // Copy the final slice so a raw OTP Logger report cannot retain the frame.
  // String concatenation and string.repeat do not guarantee a fresh copy.
  |> copy_preview
}

/// Returns `[#(key, preview)]` when `config.include_payloads` is `True`, or
/// `[]` when disabled.
///
/// Slices `text` to `config.payload_preview_bytes` grapheme clusters and
/// copies the resulting binary via `binary:copy/1` so OTP Logger handlers do
/// not retain references to large original WebSocket frame binaries.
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
