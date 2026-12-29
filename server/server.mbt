///|
/// A library-managed HTTP server for static files.
pub struct Server {
  inner : @socket.TcpServer
  engine : @root.StaticEngine
  config : @core.Config
  acceptor : &Acceptor
  upstream_connector : &UpstreamConnector
  proxy_rules : Array[@core.ProxyRule]
  stopped : Ref[Bool]
  mut task : @async.Task[Unit]?
  mut accept_task : @async.Task[Unit]?
  active_requests : Ref[Int32]
  priv loop_state : @http_loop.LoopState
}

///|
/// Return the server configuration.
pub fn Server::config(self : Server) -> @core.Config {
  self.config
}

///|
/// Return whether this server has WebSocket proxy upgrade capability (AD-06 / AD-07).
pub fn Server::has_upgrade_capability(self : Server) -> Bool {
  self.config.has_websocket_proxy()
}

///|
/// Return the server acceptor.
pub fn Server::acceptor(self : Server) -> &Acceptor {
  self.acceptor
}

///|
/// Return the configured upstream transport factory.
pub fn Server::upstream_connector(self : Server) -> &UpstreamConnector {
  self.upstream_connector
}

///|
/// Match a request path against the configured proxy rules.
pub fn Server::match_proxy_rule(
  self : Server,
  path : String,
) -> (String, String)? {
  for rule in self.proxy_rules {
    match @core.match_proxy_rule(rule, path) {
      Some(res) => return Some(res)
      None => ()
    }
  }
  None
}

///|
/// Start a server and run the handler until the scope exits.
pub async fn with_server(
  config : @core.Config,
  acceptor? : &Acceptor,
  action : async (Server) -> Unit,
) -> Unit {
  with_server_at(config, 8080, acceptor?, action)
}

///|
/// Start a server on an explicit TCP port.
///
/// Preflight validation contract:
/// - If acceptor is None:
///   - If config.has_tls() is true, immediately raises
///     @core.ConfigError::InvalidTls("TLS is not supported in thin build; use full build")
///     BEFORE binding or listening.
///   - If config.has_tls() is false, uses PlainAcceptor::new().
/// - If acceptor is Some(acc):
///   - If config.has_tls() is true and acc.is_tls() is false, raises
///     @core.ConfigError::InvalidTls("TLS is not supported with plain acceptor; use full build or inject a TlsAcceptor").
///   - Otherwise uses acc.
pub async fn with_server_at(
  config : @core.Config,
  port : Int32,
  acceptor? : &Acceptor,
  action : async (Server) -> Unit,
) -> Unit {
  with_server_at_with_connector(
    config,
    port,
    acceptor?,
    upstream_connector?=None,
    action,
  )
}

///|
/// Start a server with an optional upstream transport factory. The plain
/// server leaves this unset; Full injects a factory that can create TLS client
/// transports for HTTPS upstreams.
pub async fn with_server_at_with_connector(
  config : @core.Config,
  port : Int32,
  acceptor? : &Acceptor,
  upstream_connector? : &UpstreamConnector,
  action : async (Server) -> Unit,
) -> Unit {
  @core.validate_tls(config)
  let effective_acceptor : &Acceptor = match acceptor {
    Some(acc) => {
      if config.has_tls() && !acc.is_tls() {
        raise @core.ConfigError::InvalidTls(
          "TLS is not supported with plain acceptor; use full build or inject a TlsAcceptor",
        )
      }
      acc
    }
    None => {
      if config.has_tls() {
        raise @core.ConfigError::InvalidTls(
          "TLS is not supported in thin build; use full build",
        )
      }
      PlainAcceptor::new()
    }
  }
  defer effective_acceptor.close()
  let effective_connector : &UpstreamConnector = match upstream_connector {
    Some(connector) => connector
    None => PlainUpstreamConnector::new()
  }
  defer effective_connector.close()
  let engine = @root.StaticEngine::open(config)
  defer engine.close()
  // SO_REUSEADDR on Linux/macOS so an immediate re-bind after stop succeeds
  // through TIME_WAIT (Windows ignores this flag; libuv in the original
  // http-server enables it by default). See D-05 platform parity.
  let listener = @socket.TcpServer(
    @socket.Addr(@socket.IpAddr::v4(0U), port.to_uint16()),
    reuse_addr=true,
  )
  let proxy_rules = load_proxy_rules(config.proxy_config)
  let loop_state = @http_loop.LoopState::new(listener, engine, config)
  let server : Server = {
    inner: listener,
    engine,
    config,
    acceptor: effective_acceptor,
    upstream_connector: effective_connector,
    proxy_rules,
    stopped: loop_state.stopped,
    task: None,
    accept_task: None,
    active_requests: loop_state.active_requests,
    loop_state,
  }
  loop_state.run(
    async fn(tcp) { handle_connection(server, tcp) },
    async fn() { action(server) },
    on_server_task=fn(t) { server.task = Some(t) },
    on_accept_task=fn(t) { server.accept_task = Some(t) },
  )
}

///|
/// Stop accepting new connections.
pub fn Server::stop(self : Server) -> Unit {
  self.loop_state.stop()
}

///|
/// Stop accepting new connections and drain active in-flight requests.
pub async fn Server::stop_and_drain(
  self : Server,
  timeout_ms~ : Int32 = 5000,
) -> Unit {
  self.loop_state.stop_and_drain(timeout_ms~)
}

///|
/// Return the count of active in-flight requests.
pub fn Server::active_request_count(self : Server) -> Int32 {
  self.active_requests.val
}

///|
/// Return the configured static engine for embedded use.
pub fn Server::engine(self : Server) -> @root.StaticEngine {
  self.engine
}

///|
/// Return the actual bound TCP port.
pub fn Server::port(self : Server) -> Int32 {
  self.inner.local_addr().port.to_int()
}

///|
/// A bidirectional stream connection with optional raw socket handles
/// for platform zero-copy acceleration and protocol upgrade.
pub struct Transport {
  reader : &@io.BinaryReader
  writer : &@io.BinaryWriter
  raw_fd : @types.Fd?
  raw_tcp : @socket.Tcp?
  close_fn : () -> Unit
  shutdown_write_fn : (async () -> Bool)?
}

///|
/// Create a plain TCP transport with Win32 TransmitFile / sendfile zero-copy capability.
pub fn Transport::plain(tcp : @socket.Tcp) -> Transport {
  {
    reader: tcp,
    writer: tcp,
    raw_fd: Some(tcp.fd()),
    raw_tcp: Some(tcp),
    close_fn: fn() { tcp.close() },
    shutdown_write_fn: Some(fn() { @native.shutdown_write(tcp.fd()) }),
  }
}

///|
/// Create a custom or encrypted transport (TLS, proxy stream, memory buffer).
/// Zero-copy TransmitFile is automatically bypassed, taking the bounded-buffer path.
pub fn Transport::custom(
  reader : &@io.BinaryReader,
  writer : &@io.BinaryWriter,
  close_fn~ : () -> Unit,
  raw_fd? : @types.Fd,
  raw_tcp? : @socket.Tcp,
  shutdown_write_fn? : async () -> Bool,
) -> Transport {
  { reader, writer, raw_fd, raw_tcp, close_fn, shutdown_write_fn, }
}

///|
/// End this direction while permitting the peer to finish its response.
pub async fn Transport::shutdown_write(self : Transport) -> Bool {
  match self.shutdown_write_fn {
    Some(shutdown) => shutdown()
    None => false
  }
}

///|
/// Close the transport resources via its registered close callback.
pub fn Transport::close(self : Transport) -> Unit {
  (self.close_fn)()
}

///|
/// Write a data chunk to the transport writer. Returns false on failure so the
/// caller can tear the connection down.
pub async fn Transport::send(self : Transport, data : BytesView) -> Bool {
  try {
    self.writer.write(data)
    true
  } catch {
    _ => false
  }
}

///|
/// An acceptor upgrades an accepted TCP socket into an active Transport.
/// Plain TCP passes through directly; TLS performs handshake; Proxy intercepts.
pub(open) trait Acceptor {
  async fn accept(Self, @socket.Tcp) -> Transport raise Error
  fn close(Self) -> Unit
  fn is_tls(Self) -> Bool = _
}

///|
impl Acceptor with fn is_tls(_self) -> Bool {
  false
}

///|
/// Creates a transport for an upstream proxy target and owns any shared
/// client-side TLS configuration for the server lifetime.
pub(open) trait UpstreamConnector {
  async fn connect(Self, TargetUrl) -> Transport raise Error
  fn close(Self) -> Unit
}

///|
pub struct PlainUpstreamConnector {}

///|
pub fn PlainUpstreamConnector::new() -> PlainUpstreamConnector {
  PlainUpstreamConnector::{ }
}

///|
pub impl UpstreamConnector for PlainUpstreamConnector with fn connect(
  _self,
  target,
) {
  if target.scheme() != "http" {
    raise @core.ConfigError::InvalidTls(
      "HTTPS upstream requires the Full connector",
    )
  }
  let tcp = @socket.Tcp::connect_to_host(
    target.host(),
    port=target.port().to_uint16(),
  )
  Transport::plain(tcp)
}

///|
pub impl UpstreamConnector for PlainUpstreamConnector with fn close(_self) {
  ()
}

///|
/// Built-in plaintext acceptor: wraps raw TCP sockets directly into Transport.
pub struct PlainAcceptor {}

///|
pub fn PlainAcceptor::new() -> PlainAcceptor {
  PlainAcceptor::{ }
}

///|
pub impl Acceptor for PlainAcceptor with fn accept(_self, tcp) {
  Transport::plain(tcp)
}

///|
pub impl Acceptor for PlainAcceptor with fn close(_self) {
  ()
}

///|
pub fn PlainAcceptor::plain() -> &Acceptor {
  PlainAcceptor::new()
}

///|
/// Decide whether the connection should accept another request.
fn should_keep_alive(server : Server, headers : Map[String, String]) -> Bool {
  let conn_val = match headers.get("connection") {
    Some(v) => v.to_lower()
    None => ""
  }
  !(conn_val == "close" || server.stopped.val)
}

///|
/// Dispatch a parsed request to the engine and send the response over the
/// transport. Returns false when the connection must close.
async fn dispatch_engine_request(
  server : Server,
  transport : Transport,
  body : @framing.Connection,
  meth : @core.Method,
  headers : Map[String, String],
  target : String,
  http11 : Bool,
) -> Bool {
  let request : @core.Request = { meth, target, headers, }
  match @core.evaluate_security_policies(server.config, request) {
    Proceed => ()
    decision => {
      ignore(send_security_decision(transport, meth, decision))
      return false
    }
  }
  // Proxy routes bypass the local mount prefix, never URL traversal checks.
  match @core.resolve_path(server.config.root, "/", target) {
    Err(@core.PathError::MalformedUri(_)) => {
      ignore(send_fallback_status(transport, 400, "Bad Request"))
      return false
    }
    Err(_) => {
      ignore(send_fallback_status(transport, 403, "Forbidden"))
      return false
    }
    Ok(_) => ()
  }
  // 1. Direct proxy-all (bypasses local static files)
  if server.config.proxy_all is Some(upstream) {
    return proxy_http_request(
      server, transport, body, meth, headers, target, upstream,
    )
  }

  // 2. Route-based proxy rules (proxy-config)
  if server.match_proxy_rule(target) is Some((rule_target, rewritten_path)) {
    return proxy_http_request(
      server, transport, body, meth, headers, rewritten_path, rule_target,
    )
  }

  // 3. Local static file engine
  let result = server.engine.handle(request)
  let ok = match result {
    @root.HandleResult::Handled(response) =>
      send_response(transport, response, http11)
    @root.HandleResult::Next => {
      // 4. Fallback proxy for unhandled requests
      if server.config.proxy is Some(upstream) {
        return proxy_http_request(
          server, transport, body, meth, headers, target, upstream,
        )
      }
      let _ = if meth is Other(_) {
        send_fallback_status(transport, 405, "Method Not Allowed")
      } else {
        send_fallback_status(transport, 404, "Not Found")
      }
      return false
    }
    @root.HandleResult::Error(@root.ServerError::Forbidden(_)) => {
      ignore(send_fallback_status(transport, 403, "Forbidden"))
      return false
    }
    @root.HandleResult::Error(@root.ServerError::Overloaded) => {
      ignore(send_fallback_status(transport, 503, "Service Unavailable"))
      return false
    }
    @root.HandleResult::Error(_) => {
      let _ = send_fallback_status(transport, 500, "Internal Server Error")
      return false
    }
  }
  ok && should_keep_alive(server, headers)
}

///|
async fn handle_connection(server : Server, tcp_conn : @socket.Tcp) -> Unit {
  let charge = 32768 + (if server.acceptor.is_tls() { 131072 } else { 0 })
  if !@native.try_acquire_body(charge) {
    tcp_conn.close()
    return
  }
  defer @native.release_body(charge)
  let transport = server.acceptor.accept(tcp_conn) catch {
    _ => {
      tcp_conn.close()
      return
    }
  }
  defer transport.close()
  handle_client(server, transport, tcp_conn.fd())
}

///|
async fn handle_client(
  server : Server,
  transport : Transport,
  fd : @types.Fd,
) -> Unit {
  server.loop_state.serve_requests(transport.reader, fd, async fn(
    reader,
    head,
  ) {
    let req = head.request
    if server.has_upgrade_capability() &&
      @framing.has_token(req.headers.get("upgrade").unwrap_or(""), "websocket") {
      if head.http11 {
        proxy_websocket(server, transport, reader, req)
      } else {
        ignore(send_fallback_status(transport, 400, "Bad Request"))
      }
      false
    } else {
      dispatch_engine_request(
        server,
        transport,
        reader,
        req.meth,
        req.headers,
        req.target,
        head.http11,
      )
    }
  })
}

///|
/// Send a security policy rejection or CORS preflight directly without
/// re-entering StaticEngine::handle.
async fn send_security_decision(
  transport : Transport,
  meth : @core.Method,
  decision : @core.SecurityDecision,
) -> Bool {
  let (status, headers, body) = match decision {
    Unauthorized(headers, bytes) => {
      if !headers.contains("Content-Type") {
        headers["Content-Type"] = "text/plain; charset=UTF-8"
      }
      if !headers.contains("Content-Length") {
        headers["Content-Length"] = bytes.length().to_string()
      }
      (401, headers, bytes)
    }
    Forbidden(headers, bytes) => {
      if !headers.contains("Content-Type") {
        headers["Content-Type"] = "text/plain; charset=UTF-8"
      }
      if !headers.contains("Content-Length") {
        headers["Content-Length"] = bytes.length().to_string()
      }
      (403, headers, bytes)
    }
    Preflight(headers) => {
      if !headers.contains("Content-Length") {
        headers["Content-Length"] = "0"
      }
      (204, headers, b"")
    }
    Proceed => return true
  }
  let header_buf = StringBuilder(capacity=256)
  header_buf.write_string(
    "HTTP/1.1 \{status} \{@http_loop.status_reason(status)}\r\n",
  )
  for key, value in headers {
    header_buf.write_string("\{key}: \{value}\r\n")
  }
  header_buf.write_string("\r\n")
  let ok = transport.send(@utf8.encode(header_buf.to_string()))
  if !ok {
    return false
  }
  if !(meth is Head) && body.length() > 0 {
    transport.send(body)
  } else {
    true
  }
}

///|
async fn send_response(
  transport : Transport,
  response : @root.Response,
  http11 : Bool,
) -> Bool {
  @http_loop.send_response(
    transport.writer,
    transport.raw_tcp,
    response,
    http11,
  )
}

///|
async fn send_fallback_status(
  transport : Transport,
  status : Int32,
  reason : String,
) -> Bool {
  @http_loop.send_fallback_status(transport.writer, status, reason)
}

///|
pub extend PlainUpstreamConnector with UpstreamConnector::{close, connect}

///|
pub extend PlainAcceptor with Acceptor::{accept, close, is_tls}
