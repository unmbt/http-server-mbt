///|
/// Parsed target URL components.
#derive(Debug, Eq)
pub struct TargetUrl {
  scheme : String
  host : String
  port : Int32
  base_path : String
}

///|
pub fn TargetUrl::scheme(self : TargetUrl) -> String {
  self.scheme
}

///|
pub fn TargetUrl::host(self : TargetUrl) -> String {
  self.host
}

///|
pub fn TargetUrl::port(self : TargetUrl) -> Int32 {
  self.port
}

///|
/// Parse an upstream target URL (e.g. "http://127.0.0.1:8080",
/// "http://localhost:8082/api", or "http://[::1]:8080/api").
pub fn parse_target_url(url : String) -> TargetUrl? {
  let parsed = @url.parse(url) catch { _ => return None }
  let scheme = match parsed.scheme {
    Some("http") | Some("ws") => "http"
    Some("https") | Some("wss") => "https"
    _ => return None
  }
  let raw_host = match parsed.host {
    Some(h) if !h.is_empty() => h
    _ => return None
  }
  // Strip RFC 3986 brackets from IPv6 literals so Tcp::connect_to_host and
  // TLS SNI/IP validation receive a plain address; format_host_header re-adds them.
  let host = if raw_host.has_prefix("[") && raw_host.has_suffix("]") {
    let inner = raw_host[1:raw_host.length() - 1].to_owned()
    if inner.is_empty() {
      return None
    }
    inner
  } else {
    raw_host
  }
  let port = match parsed.port {
    Some(p) => {
      let port = p.to_int()
      if port <= 0 || port > 65535 {
        return None
      }
      port
    }
    None => if scheme == "https" { 443 } else { 80 }
  }
  let norm_base = if parsed.path == "/" { "" } else { parsed.path }
  Some({ scheme, host, port, base_path: norm_base, })
}

///|
/// Format the HTTP Host header value for an upstream target URL, bracketing
/// IPv6 literals per RFC 9110 §7.2 / RFC 3986 §3.2.2.
fn format_host_header(parsed : TargetUrl) -> String {
  let host = if parsed.host.contains(":") {
    "[\{parsed.host}]"
  } else {
    parsed.host
  }
  if (parsed.port == 80 && parsed.scheme == "http") ||
    (parsed.port == 443 && parsed.scheme == "https") {
    host
  } else {
    "\{host}:\{parsed.port}"
  }
}

///|
/// Parse proxy rules from a JSON string.
/// Format: {"/rewrite/**": {"target": "http://localhost:8082", "pathRewrite": {"^/rewrite": ""}}}
pub fn parse_proxy_rules(json_str : String) -> Array[@core.ProxyRule] {
  let rules : Array[@core.ProxyRule] = []
  let json = @json.parse(json_str) catch { _ => return rules }
  match json {
    Object(obj) =>
      for pattern, val in obj {
        match val {
          Object(rule_obj) => {
            let target = match rule_obj.get("target") {
              Some(String(t)) => t
              _ => continue
            }
            let rewrites : Array[(String, String)] = []
            match rule_obj.get("pathRewrite") {
              Some(Object(rw_obj)) =>
                for from_pat, to_val in rw_obj {
                  match to_val {
                    String(to_s) => rewrites.push((from_pat, to_s))
                    _ => ()
                  }
                }
              _ => ()
            }
            rules.push({ pattern, target, path_rewrite: rewrites, })
          }
          _ => ()
        }
      }
    _ => ()
  }
  rules
}

///|
/// Load proxy rules from a file or inline JSON string.
pub async fn load_proxy_rules(proxy_config : String?) -> Array[@core.ProxyRule] {
  match proxy_config {
    None => []
    Some(cfg) => {
      let is_file = @fs.exists(cfg) catch { _ => false }
      let content = if is_file {
        @fs.read_text(cfg) catch {
          _ => cfg
        }
      } else {
        cfg
      }
      parse_proxy_rules(content)
    }
  }
}

///|
/// Forward an HTTP request to an upstream proxy target URL and stream
/// the upstream response back to the client transport.
async fn proxy_http_request(
  server : Server,
  transport : Transport,
  body : @framing.Connection,
  meth : @core.Method,
  headers : Map[String, String],
  target : String,
  upstream_url : String,
) -> Bool {
  let buffer_size = server.config.limits.body_block_bytes
  let charge = buffer_size * 2 + 163840
  if !@native.try_acquire_body(charge) {
    ignore(send_fallback_status(transport, 503, "Service Unavailable"))
    return false
  }
  defer @native.release_body(charge)
  let parsed = match parse_target_url(upstream_url) {
    Some(p) => p
    None => {
      let _ = send_fallback_status(transport, 502, "Bad Gateway")
      return false
    }
  }

  // Combine upstream base_path and target request path
  let upstream_path = if parsed.base_path == "" {
    target
  } else if target.has_prefix("/") {
    parsed.base_path + target
  } else {
    parsed.base_path + "/" + target
  }

  // The Full package injects MbedTLS for HTTPS. Thin's server package uses
  // the plaintext connector and rejects proxy configuration before listening.
  let upstream_conn = server.upstream_connector().connect(parsed) catch {
      _ => {
        let _ = send_fallback_status(transport, 502, "Bad Gateway")
        return false
      }
    }
  defer upstream_conn.close()

  // Construct HTTP/1.1 request to upstream
  let meth_str = match meth {
    Get => "GET"
    Head => "HEAD"
    Other(s) => s
  }
  let host_hdr = format_host_header(parsed)

  let req_buf = StringBuilder(capacity=256)
  req_buf.write_string("\{meth_str} \{upstream_path} HTTP/1.1\r\n")
  req_buf.write_string("Host: \{host_hdr}\r\n")
  req_buf.write_string("Connection: close\r\n")
  for k, v in headers {
    let lk = k.to_lower()
    if lk == "host" ||
      lk == "connection" ||
      lk == "expect" ||
      lk == "trailer" ||
      lk == "keep-alive" ||
      lk == "proxy-connection" ||
      lk == "upgrade" ||
      @framing.has_token(headers.get("connection").unwrap_or(""), lk) {
      continue
    }
    req_buf.write_string("\{k}: \{v}\r\n")
  }
  req_buf.write_string("\r\n")

  let write_ok = upstream_conn.send(@utf8.encode(req_buf.to_string())) catch {
    _ => false
  }
  if !write_ok {
    let _ = send_fallback_status(transport, 502, "Bad Gateway")
    return false
  }

  // Forward decoded framing in bounded chunks. Re-encode chunked bodies;
  // validated trailers are consumed locally (the Trailer header was stripped).
  let buf = FixedArray::make(buffer_size, b'\x00')
  if body.has_body() &&
    @framing.has_token(headers.get("expect").unwrap_or(""), "100-continue") {
    transport.writer.write(b"HTTP/1.1 100 Continue\r\n\r\n")
  }
  let chunked = headers.contains("transfer-encoding")
  for ;; {
    let n = body.read_body(buf)
    if n == 0 {
      break
    }
    if chunked {
      upstream_conn.writer.write(@utf8.encode(n.to_string(radix=16) + "\r\n"))
    }
    upstream_conn.writer.write(buf.unsafe_reinterpret_as_bytes()[:n])
    if chunked {
      upstream_conn.writer.write(b"\r\n")
    }
  }
  if chunked {
    upstream_conn.writer.write(b"0\r\n\r\n")
  }

  // Stream upstream response back to client transport
  let mut read_any = false
  for ;; {
    let n = upstream_conn.reader.read_into(
      buf.mut_view(start=0, end=buffer_size),
    ) catch {
      _ => break
    }
    if n <= 0 {
      break
    }
    read_any = true
    let bytes = buf.unsafe_reinterpret_as_bytes()
    let chunk = bytes[0:n]
    let sent = transport.send(chunk)
    if !sent {
      return false
    }
  }

  if !read_any {
    let _ = send_fallback_status(transport, 502, "Bad Gateway")
    return false
  }

  // Return whether keep-alive should continue on client transport
  false
}

///|
pub extend TargetUrl with Debug::{to_repr}

///|
pub extend TargetUrl with Eq::{not_equal, equal}
