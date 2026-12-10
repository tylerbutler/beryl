//// Origin policy tests for `beryl/transport/origin`.
////
//// The `SameAuthority` policy strips the scheme from the `Origin` header value
//// and compares the resulting authority (host + optional port) against the
//// request `Host` authority. These live here rather than in a transport
//// package because the policy is beryl-core logic that every transport
//// shares.

import beryl/transport/origin
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn same_authority(origin_value: String, host: String) -> Bool {
  origin.allowed(
    policy: origin.SameAuthority,
    origin: Some(origin_value),
    host: Some(host),
  )
}

pub fn same_authority_matches_host_ignoring_scheme_test() -> Nil {
  same_authority("http://app.example.com", "app.example.com") |> should.be_true

  same_authority("https://app.example.com", "app.example.com") |> should.be_true

  same_authority("HtTpS://APP.Example.COM", "app.example.com") |> should.be_true
}

pub fn same_authority_rejects_cross_origin_test() -> Nil {
  same_authority("https://evil.example.com", "app.example.com")
  |> should.be_false
}

pub fn same_authority_matches_non_default_port_test() -> Nil {
  same_authority("http://127.0.0.1:8080", "127.0.0.1:8080") |> should.be_true
}

pub fn same_authority_matches_explicit_default_ports_test() -> Nil {
  same_authority("http://app.example.com:80", "app.example.com:80")
  |> should.be_true
  same_authority("https://app.example.com:443", "app.example.com:443")
  |> should.be_true
}

pub fn same_authority_matches_ipv6_authority_test() -> Nil {
  same_authority("https://[2001:DB8::1]", "[2001:db8::1]") |> should.be_true
  same_authority("http://[::1]:8080", "[::1]:8080") |> should.be_true
  same_authority("http://[::1]:8080", "[::1]:9090") |> should.be_false
  same_authority("https://[::1]:443", "[::1]") |> should.be_false
}

pub fn same_authority_rejects_port_mismatch_test() -> Nil {
  same_authority("http://127.0.0.1:8080", "127.0.0.1:9090") |> should.be_false
}

pub fn same_authority_does_not_normalize_default_ports_test() -> Nil {
  same_authority("https://app.example.com:443", "app.example.com")
  |> should.be_false
  same_authority("https://app.example.com", "app.example.com:443")
  |> should.be_false
  same_authority("http://app.example.com:80", "app.example.com")
  |> should.be_false
  same_authority("http://app.example.com", "app.example.com:80")
  |> should.be_false
}

pub fn same_authority_is_case_insensitive_on_host_test() -> Nil {
  same_authority("https://APP.Example.COM", "app.example.com") |> should.be_true
}

pub fn same_authority_rejects_opaque_origin_test() -> Nil {
  // Sandboxed iframes / file:// documents send `Origin: null`.
  same_authority("null", "app.example.com") |> should.be_false
}

pub fn same_authority_rejects_malformed_origin_test() -> Nil {
  same_authority("garbage", "app.example.com") |> should.be_false

  // Scheme present but no host authority.
  same_authority("https://", "app.example.com") |> should.be_false
}

pub fn same_authority_rejects_non_http_schemes_test() -> Nil {
  ["", "javascript", "file", "ftp", "ws", "wss", "https:"]
  |> list.each(fn(scheme) {
    same_authority(scheme <> "://app.example.com", "app.example.com")
    |> should.be_false
  })
}

pub fn same_authority_rejects_paths_test() -> Nil {
  ["/", "/path", "//other.example.com", "/?query#fragment"]
  |> list.each(fn(path) {
    same_authority("https://app.example.com" <> path, "app.example.com")
    |> should.be_false
  })
}

pub fn same_authority_rejects_userinfo_query_and_fragment_test() -> Nil {
  [
    "user@app.example.com",
    "user:password@app.example.com",
    "app.example.com?",
    "app.example.com?query",
    "app.example.com#",
    "app.example.com#fragment",
  ]
  |> list.each(fn(authority) {
    // Invalid Origin syntax must fail even if Host has the same value.
    same_authority("https://" <> authority, authority) |> should.be_false
    same_authority("https://" <> authority, "app.example.com")
    |> should.be_false
  })
}

pub fn same_authority_matches_forwarded_host_authority_test() -> Nil {
  // Behind a reverse proxy that preserves the public Host header, the browser
  // Origin authority (host:port) must match the forwarded Host authority.
  same_authority("https://public.example.com:8443", "public.example.com:8443")
  |> should.be_true
}

pub fn same_authority_without_origin_header_is_admitted_test() -> Nil {
  // Non-browser clients omit `Origin`; they cannot be driven into a
  // cross-site upgrade, so they are admitted.
  origin.allowed(policy: origin.SameAuthority, origin: None, host: None)
  |> should.be_true
}

pub fn same_authority_without_host_header_fails_closed_test() -> Nil {
  origin.allowed(
    policy: origin.SameAuthority,
    origin: Some("https://app.example.com"),
    host: None,
  )
  |> should.be_false
}

pub fn allow_list_requires_exact_match_test() -> Nil {
  let policy = origin.AllowList(["https://app.example.com"])

  origin.allowed(
    policy: policy,
    origin: Some("https://app.example.com"),
    host: None,
  )
  |> should.be_true

  origin.allowed(
    policy: policy,
    origin: Some("https://evil.example.com"),
    host: None,
  )
  |> should.be_false

  origin.allowed(
    policy: policy,
    origin: Some("http://app.example.com"),
    host: None,
  )
  |> should.be_false

  origin.allowed(
    policy: policy,
    origin: Some("https://app.example.com:443"),
    host: None,
  )
  |> should.be_false

  // An allow-list requires an explicit match, so a missing header is refused.
  origin.allowed(policy: policy, origin: None, host: None) |> should.be_false
}

pub fn allow_all_admits_everything_test() -> Nil {
  origin.allowed(policy: origin.AllowAll, origin: None, host: None)
  |> should.be_true

  origin.allowed(
    policy: origin.AllowAll,
    origin: Some("https://evil.example.com"),
    host: Some("app.example.com"),
  )
  |> should.be_true
}

pub fn explicit_policies_do_not_apply_same_authority_validation_test() -> Nil {
  let origin_value = "javascript://app.example.com/path"
  [origin.AllowAll, origin.AllowList([origin_value])]
  |> list.each(fn(policy) {
    origin.allowed(policy: policy, origin: Some(origin_value), host: None)
    |> should.be_true
  })
}
