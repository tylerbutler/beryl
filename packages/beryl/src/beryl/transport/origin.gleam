//// Origin policies and protocol-version checks for WebSocket upgrade requests.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Policy controlling which HTTP `Origin` headers are admitted during a
/// WebSocket upgrade.
pub type OriginPolicy {
  /// Admits requests without an `Origin` header (non-browser clients) and
  /// browser requests whose `http` or `https` origin authority (`host[:port]`)
  /// matches the request's `Host` header case-insensitively. Fails closed when
  /// `Origin` is present and `Host` is missing.
  SameAuthority
  /// Admits only requests with an `Origin` header matching an exact entry in
  /// the list. Rejects requests with no `Origin` header.
  AllowList(List(String))
  /// Admits every request regardless of `Origin` or `Host` headers.
  AllowAll
}

/// Evaluates whether an upgrade request with `origin` and `host` headers is
/// admitted under `policy`.
///
/// Under `SameAuthority`, rejects origins with non-`http`/`https` schemes,
/// empty authorities, or authorities containing `@`, `/`, `?`, or `#`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/origin
/// import gleam/option.{None, Some}
///
/// origin.allowed(
///   policy: origin.SameAuthority,
///   origin: Some("https://chat.example.com"),
///   host: Some("chat.example.com"),
/// )
/// // -> True
///
/// origin.allowed(
///   policy: origin.AllowList(["https://app.example.com"]),
///   origin: None,
///   host: Some("app.example.com"),
/// )
/// // -> False
/// ```
pub fn allowed(
  policy policy: OriginPolicy,
  origin origin: Option(String),
  host host: Option(String),
) -> Bool {
  case policy {
    AllowAll -> True
    AllowList(origins) ->
      case origin {
        Some(origin_value) -> list.contains(origins, origin_value)
        None -> False
      }
    SameAuthority ->
      case origin {
        // Non-browser clients don't send Origin; they can't be driven into a
        // cross-site upgrade, so admit them.
        None -> True
        Some(origin_value) ->
          case host {
            Some(host_value) -> same_authority(origin_value, host_value)
            // Without a Host header we cannot establish the request's own
            // authority, so fail closed.
            None -> False
          }
      }
  }
}

fn same_authority(origin: String, host: String) -> Bool {
  case origin_authority(origin) {
    Ok(authority) -> authority == string.lowercase(host)
    Error(Nil) -> False
  }
}

fn origin_authority(origin: String) -> Result(String, Nil) {
  use #(scheme, authority) <- result.try(string.split_once(origin, "://"))
  case string.lowercase(scheme) {
    "http" | "https" ->
      case
        authority == ""
        || list.any(["@", "/", "?", "#"], string.contains(authority, _))
      {
        True -> Error(Nil)
        False -> Ok(string.lowercase(authority))
      }
    _ -> Error(Nil)
  }
}

/// Returns `True` when the Phoenix wire protocol `vsn` query parameter is
/// omitted (`None`) or starts with `"2."`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/origin
/// import gleam/option.{None, Some}
///
/// origin.version_supported(version: Some("2.0.0"))
/// // -> True
///
/// origin.version_supported(version: Some("1.0.0"))
/// // -> False
///
/// origin.version_supported(version: None)
/// // -> True
/// ```
pub fn version_supported(version version: Option(String)) -> Bool {
  case version {
    Some(version) -> string.starts_with(version, "2.")
    None -> True
  }
}
