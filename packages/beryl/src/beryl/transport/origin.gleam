//// Origin policies and protocol-version checks for WebSocket upgrade requests.
////
//// Pure string-level checks shared by beryl's WebSocket transports. They
//// operate on header and query values, not on server-specific request
//// types; `beryl/transport/server` applies them to `gleam/http` requests as
//// part of the shared upgrade pipeline.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Policy for validating the browser `Origin` header before a WebSocket
/// upgrade completes.
///
/// The `Origin` check is the primary defense against Cross-Site WebSocket
/// Hijacking (CSWSH): a browser attaches ambient cookies/session credentials
/// to a WebSocket handshake regardless of which site initiated it, so a socket
/// that authenticates from those credentials must reject upgrades that
/// originate from other sites.
///
/// Every policy allows a request with **no** `Origin` header, with one
/// exception described below. Browsers always send `Origin` on WebSocket
/// handshakes. An absent header therefore indicates a non-browser client,
/// such as a native app, server, or CLI. The browser same-origin model does
/// not apply to these clients. [`AllowList`](#originpolicy) is the exception.
/// It requires a matching `Origin` and rejects an absent header.
pub type OriginPolicy {
  /// Allow an upgrade only when the request `Origin` authority (host plus any
  /// port, with the scheme stripped) matches the request `Host` authority.
  /// This is the default. It checks authority, not the full browser origin:
  /// `http` and `https` origins with the same authority are both admitted.
  ///
  /// Only HTTP(S) origins without userinfo, paths, queries, or fragments are
  /// accepted. Malformed or opaque origins (e.g. `null` from a sandboxed
  /// iframe) are rejected. Comparison is over the full `host:port`
  /// authority, so an explicit port must match on both sides. Default ports
  /// are not normalized: `example.com:443` does not match `example.com`.
  ///
  /// Behind a reverse proxy, this compares against the `Host` header that the
  /// app receives. Configure the proxy to forward the public `Host` unchanged, or use
  /// [`AllowList`](#originpolicy) with the public origins instead. Forwarded
  /// headers such as `X-Forwarded-Host` are not trusted, because clients can
  /// spoof them.
  SameAuthority
  /// Allow an upgrade only when the request `Origin` header matches one of the
  /// listed values exactly (including scheme, host, and any port), such as
  /// `"https://app.example.com"`. Requests without an `Origin` header, or with
  /// a non-matching one, are rejected.
  AllowList(List(String))
  /// Allow every upgrade regardless of `Origin`. This disables CSWSH
  /// protection. Use it only for sockets that do not rely on ambient
  /// browser credentials (or that authenticate every message independently).
  AllowAll
}

/// Decide whether an upgrade is allowed under the configured origin policy.
///
/// `origin` and `host` are the request's `Origin` and `Host` header values.
/// Use `None` when a header is absent. `SameAuthority` and `AllowAll` admit a
/// request without an `Origin` header because non-browser clients omit it.
/// `AllowList` rejects the request because it requires an explicit match.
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

/// Compare an `Origin` header value against a `Host` header value under the
/// same-authority rule: strip the scheme from the origin and compare its
/// authority (host plus any port) to the host authority, case-insensitively.
///
/// A malformed or opaque origin (no `scheme://host`, e.g. `null`) never
/// matches. Comparison is over the full `host:port` authority, so a
/// non-default port must be present and equal on both sides.
fn same_authority(origin: String, host: String) -> Bool {
  case origin_authority(origin) {
    Ok(authority) -> authority == string.lowercase(host)
    Error(Nil) -> False
  }
}

/// Extract the lower-cased authority (`host[:port]`) from an HTTP(S) `Origin`
/// without userinfo, paths, queries, or fragments.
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

/// Check a client's requested wire protocol version (the `?vsn=` query
/// parameter sent by Phoenix clients) before upgrading.
///
/// Accept a missing `vsn` or a value beginning with `2.`. Custom-codec clients
/// must omit `vsn` unless they use that version form. Other values, such as
/// the V1 object framing's `vsn=1.0.0`, are rejected with `403 Forbidden`.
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
