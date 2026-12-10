//// Structured logging wrapper over `palabres` with level filtering, lazy
//// debug gating, and metadata sanitization.
////
//// Metadata values (except `"frame_preview"` and `"crash"`) pass through
//// `field`, which replaces C0/C1 control characters with `"?"` and truncates
//// values over 256 UTF-8 bytes to 253 bytes plus `"..."`.

import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/string
import palabres

@external(erlang, "beryl_ffi", "logging_debug_enabled")
fn host_debug_enabled() -> Bool

/// Internal log severity ordered `Debug < Info < Warn < ErrorLevel`.
pub type Level {
  Debug
  Info
  Warn
  ErrorLevel
}

/// Opaque named logger storing its component `name` and minimum `Level`.
pub opaque type Logger {
  Logger(name: String, minimum: Level)
}

/// Creates a `Logger` named `name` with `Debug` minimum level.
pub fn new(name: String) -> Logger {
  Logger(name, Debug)
}

/// Returns `logger` with its minimum emitted severity set to `minimum`.
pub fn with_level(logger: Logger, minimum: Level) -> Logger {
  Logger(..logger, minimum:)
}

type Metadata =
  List(#(String, String))

fn rank(level: Level) -> Int {
  case level {
    Debug -> 0
    Info -> 1
    Warn -> 2
    ErrorLevel -> 3
  }
}

fn emit(
  logger: Logger,
  level: Level,
  message: String,
  metadata: Metadata,
) -> Nil {
  use <- bool.guard(when: rank(level) < rank(logger.minimum), return: Nil)
  let builder = case level {
    Debug -> palabres.debug(message)
    Info -> palabres.info(message)
    Warn -> palabres.warning(message)
    ErrorLevel -> palabres.error(message)
  }
  builder
  |> palabres.string("logger", logger.name)
  |> apply_metadata(metadata)
  |> palabres.log
}

fn apply_metadata(builder: palabres.Log, metadata: Metadata) -> palabres.Log {
  use builder, #(key, value) <- list.fold(metadata, builder)
  let value = case key {
    "frame_preview" | "crash" -> value
    _ -> field(value)
  }
  palabres.string(builder, key, value)
}

/// Logs `message` at `Debug` level when both `logger`'s minimum level and the
/// host OTP `:logger` configuration enable debug logs.
pub fn debug(logger: Logger, message: String, metadata: Metadata) -> Nil {
  debug_lazy(logger, message, fn() { metadata })
}

/// Lazily builds `metadata` and logs at `Debug` level only when both
/// `logger.minimum == Debug` and OTP `:logger` allows debug events.
pub fn debug_lazy(
  logger: Logger,
  message: String,
  metadata: fn() -> Metadata,
) -> Nil {
  use <- bool.guard(when: logger.minimum != Debug, return: Nil)
  use <- bool.guard(when: !host_debug_enabled(), return: Nil)
  emit(logger, Debug, message, metadata())
}

/// Alias for `debug_lazy` used on hot rejection paths (rate limits, decode
/// errors) to avoid formatting metadata when debug logging is off.
pub fn rejection(
  logger: Logger,
  message: String,
  metadata: fn() -> Metadata,
) -> Nil {
  debug_lazy(logger, message, metadata)
}

/// Sanitizes an untrusted string for log metadata by replacing ASCII/C1
/// control codepoints (`< 32` or `127..159`) with `"?"` and truncating strings
/// exceeding 256 UTF-8 bytes to at most 253 valid UTF-8 bytes plus `"..."`.
pub fn field(text: String) -> String {
  let limit = case string.byte_size(text) > 256 {
    True -> 253
    False -> 256
  }
  field_prefix(bit_array.from_string(text), limit, [])
}

fn field_prefix(
  remaining: BitArray,
  available: Int,
  parts: List(String),
) -> String {
  case remaining {
    <<>> -> parts |> list.reverse |> string.concat
    <<codepoint:utf8_codepoint, rest:bits>> -> {
      let value = string.utf_codepoint_to_int(codepoint)
      let character = case value < 32 || value >= 127 && value <= 159 {
        True -> "?"
        False -> string.from_utf_codepoints([codepoint])
      }
      let bytes = string.byte_size(character)
      case bytes <= available {
        True -> field_prefix(rest, available - bytes, [character, ..parts])
        False -> ["...", ..parts] |> list.reverse |> string.concat
      }
    }
    _ -> parts |> list.reverse |> string.concat
  }
}

/// Logs `message` at `Info` level when permitted by `logger`'s minimum level.
pub fn info(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, Info, message, metadata)
}

/// Logs `message` at `Warn` level when permitted by `logger`'s minimum level.
pub fn warn(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, Warn, message, metadata)
}

/// Logs `message` at `ErrorLevel` when permitted by `logger`'s minimum level.
pub fn error(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, ErrorLevel, message, metadata)
}
