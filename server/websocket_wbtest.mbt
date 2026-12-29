///|
test "N-22 RFC6455 handshake digest vector" {
  assert_eq(
    websocket_accept("dGhlIHNhbXBsZSBub25jZQ=="),
    "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
  )
}

///|
test "parse_target_url supports IPv6, schemes, ports, and rejects invalid URLs" {
  // IPv6 with explicit port and base path
  let ipv6 = parse_target_url("http://[::1]:8080/api").unwrap()
  assert_eq(ipv6.scheme(), "http")
  assert_eq(ipv6.host(), "::1")
  assert_eq(ipv6.port(), 8080)
  assert_eq(ipv6.base_path, "/api")
  assert_eq(format_host_header(ipv6), "[::1]:8080")

  // IPv6 with default HTTPS port and trailing slash normalized to ""
  let ipv6_https = parse_target_url("https://[::1]/").unwrap()
  assert_eq(ipv6_https.scheme(), "https")
  assert_eq(ipv6_https.host(), "::1")
  assert_eq(ipv6_https.port(), 443)
  assert_eq(ipv6_https.base_path, "")
  assert_eq(format_host_header(ipv6_https), "[::1]")

  // WebSocket schemes normalize to http/https with IPv6 support
  let ws_ipv6 = parse_target_url("ws://[2001:db8::1]:9000/ws").unwrap()
  assert_eq(ws_ipv6.scheme(), "http")
  assert_eq(ws_ipv6.host(), "2001:db8::1")
  assert_eq(ws_ipv6.port(), 9000)
  assert_eq(ws_ipv6.base_path, "/ws")
  assert_eq(format_host_header(ws_ipv6), "[2001:db8::1]:9000")

  let wss_ipv6 = parse_target_url("wss://[::1]").unwrap()
  assert_eq(wss_ipv6.scheme(), "https")
  assert_eq(wss_ipv6.host(), "::1")
  assert_eq(wss_ipv6.port(), 443)
  assert_eq(wss_ipv6.base_path, "")
  assert_eq(format_host_header(wss_ipv6), "[::1]")

  // IPv4 / hostname cases
  let v4 = parse_target_url("http://127.0.0.1:8080/").unwrap()
  assert_eq(v4.scheme(), "http")
  assert_eq(v4.host(), "127.0.0.1")
  assert_eq(v4.port(), 8080)
  assert_eq(v4.base_path, "")
  assert_eq(format_host_header(v4), "127.0.0.1:8080")

  let default_http = parse_target_url("http://example.com").unwrap()
  assert_eq(default_http.port(), 80)
  assert_eq(format_host_header(default_http), "example.com")

  // Rejections: port <= 0, port > 65535, missing host, bad scheme, malformed IPv6
  assert_eq(parse_target_url("http://localhost:0"), None)
  assert_eq(parse_target_url("http://localhost:65536"), None)
  assert_eq(parse_target_url("http://localhost:abc"), None)
  assert_eq(parse_target_url("http:///only-path"), None)
  assert_eq(parse_target_url("http://"), None)
  assert_eq(parse_target_url("ftp://example.com"), None)
  assert_eq(parse_target_url("http://[::1"), None)
}
