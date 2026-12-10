
import beryl/log.{type Logger}
import gleam/int
import gleam/string

pub type LogLevel =
  log.Level

pub type LoggingConfig {
  LoggingConfig(
    level: LogLevel,
    include_payloads: Bool,
    payload_preview_bytes: Int,
  )
}

pub fn configured_logger(name: String, config: LoggingConfig) -> Logger {
  log.new(name)
  |> log.with_level(config.level)
}

pub fn result_error(error: e) -> Result(a, e) {
  Error(error)
}

// nolint: stringly_typed_error -- the error is the formatted BEAM crash description; callers wrap or log it at use sites
@external(erlang, "beryl_ffi", "rescue")
pub fn rescue(callback: fn() -> value) -> Result(value, String)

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
