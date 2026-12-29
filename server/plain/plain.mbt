///|
/// A deliberately small plaintext server. It owns only TCP, HTTP framing and
/// the static engine; proxy, WebSocket and TLS live in the full server package.
pub struct Server {
  listener : @socket.TcpServer
  engine : @root.StaticEngine
  config : @core.Config
  mut stopped : Bool
  mut task : @async.Task[Unit]?
  mut accept_task : @async.Task[Unit]?
  active_requests : Ref[Int32]
}

///|
let active_loops : Array[(Ref[Int32], @http_loop.LoopState)] = []

///|
fn find_loop(active_requests : Ref[Int32]) -> @http_loop.LoopState? {
  for pair in active_loops {
    if physical_equal(pair.0, active_requests) {
      return Some(pair.1)
    }
  }
  None
}

///|
fn remove_loop(active_requests : Ref[Int32]) -> Unit {
  let mut idx = -1
  for i = 0; i < active_loops.length(); i = i + 1 {
    if physical_equal(active_loops[i].0, active_requests) {
      idx = i
      break
    }
  }
  if idx >= 0 {
    ignore(active_loops.remove(idx))
  }
}

///|
pub fn Server::config(self : Server) -> @core.Config {
  self.config
}

///|
pub fn Server::port(self : Server) -> Int32 {
  self.listener.local_addr().port.to_int()
}

///|
pub fn Server::stop(self : Server) -> Unit {
  if !self.stopped {
    self.stopped = true
  }
  if find_loop(self.active_requests) is Some(loop_state) {
    loop_state.stop()
  }
}

///|
pub async fn Server::stop_and_drain(
  self : Server,
  timeout_ms~ : Int32 = 5000,
) -> Unit {
  self.stopped = true
  match find_loop(self.active_requests) {
    Some(loop_state) => loop_state.stop_and_drain(timeout_ms~)
    None =>
      @async.protect_from_cancel(() => {
        if self.task is Some(t) {
          t.cancel()
          ignore(t.wait() catch { _ => () })
        }
        self.engine.close()
      })
  }
}

///|
pub fn Server::active_request_count(self : Server) -> Int32 {
  self.active_requests.val
}

///|
pub fn Server::engine(self : Server) -> @root.StaticEngine {
  self.engine
}

///|
pub async fn with_server(
  config : @core.Config,
  action : async (Server) -> Unit,
) -> Unit {
  with_server_at(config, 8080, action)
}

///|
pub async fn with_server_at(
  config : @core.Config,
  port : Int32,
  action : async (Server) -> Unit,
) -> Unit {
  @core.validate_tls(config)
  if config.has_tls() {
    raise @core.ConfigError::InvalidTls(
      "TLS is not supported in thin build; use http-server-mbt (full build)",
    )
  }
  if config.has_proxy() {
    raise @core.ConfigError::InvalidProxy(
      "proxy is not supported in thin build; use http-server-mbt (full build)",
    )
  }
  @core.validate_config(config)
  let engine = @root.StaticEngine::open(config)
  defer engine.close()
  let listener = @socket.TcpServer(
    @socket.Addr(@socket.IpAddr::v4(0U), port.to_uint16()),
    reuse_addr=true,
  )
  let loop_state = @http_loop.LoopState::new(listener, engine, config)
  let server : Server = {
    listener,
    engine,
    config,
    stopped: false,
    task: None,
    accept_task: None,
    active_requests: loop_state.active_requests,
  }
  active_loops.push((server.active_requests, loop_state))
  defer remove_loop(server.active_requests)
  loop_state.run(
    async fn(tcp) { handle_connection(loop_state, tcp) },
    async fn() { action(server) },
    on_server_task=fn(t) { server.task = Some(t) },
    on_accept_task=fn(t) { server.accept_task = Some(t) },
  )
}

///|
async fn handle_connection(
  loop_state : @http_loop.LoopState,
  tcp : @socket.Tcp,
) -> Unit {
  if !@native.try_acquire_body(32768) {
    return
  }
  defer @native.release_body(32768)
  loop_state.serve_requests(tcp, tcp.fd(), async fn(_reader, head) {
    let req = head.request
    match loop_state.engine.handle(req) {
      @root.HandleResult::Handled(response) =>
        @http_loop.send_response(tcp, Some(tcp), response, head.http11)
      @root.HandleResult::Next => {
        ignore(@http_loop.send_fallback_status(tcp, 404, "Not Found"))
        false
      }
      @root.HandleResult::Error(@root.ServerError::Forbidden(_)) => {
        ignore(@http_loop.send_fallback_status(tcp, 403, "Forbidden"))
        false
      }
      @root.HandleResult::Error(@root.ServerError::Overloaded) => {
        ignore(@http_loop.send_fallback_status(tcp, 503, "Service Unavailable"))
        false
      }
      @root.HandleResult::Error(_) => {
        ignore(
          @http_loop.send_fallback_status(tcp, 500, "Internal Server Error"),
        )
        false
      }
    }
  })
}
