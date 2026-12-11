//// Structured logging facade over `palabres` with per-logger severity
//// filtering, OTP primary-level debug gating, and metadata sanitization.
////
//// Every emitted log includes `"logger"` set to the logger's component name.
//// All metadata values except `"frame_preview"` and `"crash"` pass through
//// `field`, which replaces ASCII and C1 control codepoints with `"?"` and
//// truncates strings over 256 UTF-8 bytes to at most 253 bytes plus `"..."`.

import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/string
import palabres

@external(erlang, "beryl_ffi", "logging_debug_enabled")
fn host_debug_enabled() -> Bool

/// Log severity ordered from lowest to highest: `Debug < Info < Warn < ErrorLevel`.
pub type Level {
  /// Verbose diagnostics and hot-path rejection traces.
  Debug
  /// Lifecycle milestones such as startup and normal state transitions.
  Info
  /// Recoverable anomalies and configuration warnings.
  Warn
  /// Callback crashes and unexpected operational failures.
  ErrorLevel
}

/// Named logger storing its component `name` and `minimum` emitted severity.
pub opaque type Logger {
  Logger(name: String, minimum: Level)
}

/// Creates a `Logger` named `name` with `Debug` as its minimum severity.
pub fn new(name: String) -> Logger {
  Logger(name, Debug)
}

/// Returns a copy of `logger` with its minimum severity set to `minimum`.
pub fn with_level(logger: Logger, minimum: Level) -> Logger {
  Logger(..logger, minimum:)
}

/// Structured key-value pairs attached to a log entry.
type Metadata =
  List(#(String, String))

/// Maps `level` to an integer rank for minimum-level comparison.
fn rank(level: Level) -> Int {
  case level {
    Debug -> 0
    Info -> 1
    Warn -> 2
    ErrorLevel -> 3
  }
}

/// Emits `message` and `metadata` through `palabres` when `level` meets or
/// exceeds `logger.minimum`.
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

/// Appends each metadata pair to `builder`, skipping `field` sanitization for
/// pre-formatted `"frame_preview"` and `"crash"` entries.
fn apply_metadata(builder: palabres.Log, metadata: Metadata) -> palabres.Log {
  use builder, #(key, value) <- list.fold(metadata, builder)
  let value = case key {
    "frame_preview" | "crash" -> value
    _ -> field(value)
  }
  palabres.string(builder, key, value)
}

/// Logs `message` at `Debug` severity when `logger.minimum` is `Debug` and
/// OTP's primary `:logger` level is `all` or `debug`.
pub fn debug(logger: Logger, message: String, metadata: Metadata) -> Nil {
  debug_lazy(logger, message, fn() { metadata })
}

/// Evaluates `metadata` and emits a `Debug` log only when `logger.minimum` is
/// `Debug` and OTP's primary `:logger` level is `all` or `debug`.
pub fn debug_lazy(
  logger: Logger,
  message: String,
  metadata: fn() -> Metadata,
) -> Nil {
  use <- bool.guard(when: logger.minimum != Debug, return: Nil)
  use <- bool.guard(when: !host_debug_enabled(), return: Nil)
  emit(logger, Debug, message, metadata())
}

/// Calls `debug_lazy` for hot rejection paths (rate limits, decode failures,
/// admission rejections) so metadata formatting is skipped when debug logging
/// is disabled.
pub fn rejection(
  logger: Logger,
  message: String,
  metadata: fn() -> Metadata,
) -> Nil {
  debug_lazy(logger, message, metadata)
}

/// Sanitizes an untrusted metadata value by replacing control codepoints
/// (`< 32` or `127..159`) with `"?"` and truncating inputs over 256 UTF-8
/// bytes to at most 253 valid UTF-8 bytes followed by `"..."`.
pub fn field(text: String) -> String {
  let limit = case string.byte_size(text) > 256 {
    True -> 253
    False -> 256
  }
  field_prefix(bit_array.from_string(text), limit, [])
}

/// Walks UTF-8 codepoints in `remaining`, replacing control characters and
/// stopping cleanly at `available` UTF-8 bytes without splitting a codepoint.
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

/// Logs `message` at `Info` severity when permitted by `logger.minimum`.
pub fn info(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, Info, message, metadata)
}

/// Logs `message` at `Warn` severity when permitted by `logger.minimum`.
pub fn warn(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, Warn, message, metadata)
}

/// Logs `message` at `ErrorLevel` severity when permitted by `logger.minimum`.
pub fn error(logger: Logger, message: String, metadata: Metadata) -> Nil {
  emit(logger, ErrorLevel, message, metadata)
}
