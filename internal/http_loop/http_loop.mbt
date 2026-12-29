///|
/// Shared HTTP server lifecycle state, connection loop, and response framing.
/// Intentionally free of TLS, proxy, and WebSocket imports so thin builds stay
/// minimal while sharing the hardened shutdown and framing logic with full builds.
pub struct LoopState {
  listener : @socket.TcpServer
  engine : @root.StaticEngine
  config : @core.Config
  stopped : Ref[Bool]
  mut drained : Bool
  mut task : @async.Task[Unit]?
  mut accept_task : @async.Task[Unit]?
  active_requests : Ref[Int32]
  connections : Ref[Map[@types.Fd, @socket.Tcp]]
  connection_active : Ref[Map[@types.Fd, Bool]]
  client_tasks : Ref[Map[@types.Fd, @async.Task[Unit]]]
}

///|
pub fn LoopState::new(
  listener : @socket.TcpServer,
  engine : @root.StaticEngine,
  config : @core.Config,
) -> LoopState {
  {
    listener,
    engine,
    config,
    stopped: { val: false, },
    drained: false,
    task: None,
    accept_task: None,
    active_requests: { val: 0, },
    connections: { val: Map([]), },
    connection_active: { val: Map([]), },
    client_tasks: { val: Map([]), },
  }
}

///|
/// Stop accepting new connections.
pub fn LoopState::stop(self : LoopState) -> Unit {
  if !self.stopped.val {
    self.stopped.val = true
  }
}

///|
/// Stop accepting new connections and drain active in-flight requests with
/// loopback accept wake-up and deterministic client task cancellation.
pub async fn LoopState::stop_and_drain(
  self : LoopState,
  timeout_ms~ : Int32 = 5000,
) -> Unit {
  self.stop()
  if self.drained {
    return
  }
  self.drained = true
  @async.protect_from_cancel(() => {
    let mut waited = 0
    let step = 10
    while self.active_requests.val > 0 && waited < timeout_ms {
      @async.sleep(step)
      waited += step
    }
  })
  @async.protect_from_cancel(() => {
    // Requests that did not finish before the drain deadline must be
    // interrupted so the client task group can terminate deterministically.
    // Wake a platform accept that is already suspended. Closing the listening
    // handle alone cannot resume every native backend, while a loopback
    // connection completes the pending accept and lets the stopped loop exit.
    try {
      let wake = @socket.Tcp::connect(
        @socket.Addr(
          @socket.IpAddr::v4(0x7F000001U),
          self.listener.local_addr().port,
        ),
      )
      wake.close()
    } catch {
      _ => ()
    }
    // Let the accept completion run before propagating cancellation. The
    // event loop schedules the AcceptEx/epoll completion on the next tick;
    // cancelling immediately can leave that task waiting forever.
    if self.accept_task is Some(task) {
      task.cancel()
    }
    if self.task is Some(t) {
      t.cancel()
    }
    for _, task in self.client_tasks.val {
      task.cancel()
    }
    @async.pause()
    self.listener.close()
    @async.pause()
    if self.task is Some(t) {
      ignore(t.wait() catch { _ => () })
    }
    self.engine.close()
  })
}

///|
/// Run the accept loop and execute the scoped user action until completion,
/// then drain and shut down deterministically.
pub async fn LoopState::run(
  self : LoopState,
  handle_connection : async (@socket.Tcp) -> Unit,
  action : async () -> Unit,
  on_server_task? : (@async.Task[Unit]) -> Unit,
  on_accept_task? : (@async.Task[Unit]) -> Unit,
) -> Unit {
  defer self.listener.close()
  @async.with_task_group() <| group => {
    let server_task = group.spawn(allow_failure=true, () => {
      @async.with_task_group() <| clients => {
        let accepting = clients.spawn(allow_failure=true, () => {
          defer self.listener.close()
          while !self.stopped.val {
            // Pause while the shared owner is full. Concurrent listeners may
            // already have an accept pending: recheck atomically before
            // allocating any protocol/TLS state and close excess sockets.
            if !@native.connection_available() {
              @async.sleep(10)
              continue
            }
            let tcp = self.listener.accept()
            if self.stopped.val {
              tcp.close()
              break
            }
            if !@native.try_acquire_connection() {
              tcp.close()
              continue
            }
            let fd = tcp.fd()
            self.connections.val[fd] = tcp
            self.connection_active.val[fd] = false
            let client_task = clients.spawn(allow_failure=true, () => {
              defer self.connections.val.remove(fd)
              defer self.connection_active.val.remove(fd)
              defer self.client_tasks.val.remove(fd)
              defer @native.release_connection()
              defer tcp.close()
              handle_connection(tcp)
            })
            self.client_tasks.val[fd] = client_task
          }
        })
        self.accept_task = Some(accepting)
        if on_accept_task is Some(cb) {
          cb(accepting)
        }
      }
    })
    self.task = Some(server_task)
    if on_server_task is Some(cb) {
      cb(server_task)
    }
    defer {
      self.stop()
      server_task.cancel()
    }
    let action_res = Ok(action()) catch { err => Err(err) }
    self.stop_and_drain()
    server_task.cancel()
    match action_res {
      Ok(_) => ()
      Err(err) => raise err
    }
  }
}

///|
/// Serve HTTP/1.x keep-alive requests on a single connection stream.
/// Uses a 1000 ms heartbeat poll when idle_timeout_ms == 0 so shutdown can
/// always wake suspended reads across all native backends.
pub async fn LoopState::serve_requests(
  self : LoopState,
  stream : &@io.BinaryReader,
  fd : @types.Fd,
  handle_request : async (@framing.Connection, @framing.Head) -> Bool,
) -> Unit {
  let reader = @framing.Connection::new(stream)
  while !self.stopped.val {
    // Keep a timer around even when the public idle timeout is disabled.
    // This gives shutdown a bounded wake-up path for sockets whose native
    // close does not resume a pending read on every platform. A disabled
    // timeout still preserves keep-alive semantics by polling and continuing.
    let read_timeout = if self.config.idle_timeout_ms > 0 {
      self.config.idle_timeout_ms
    } else {
      1000
    }
    let head = match
      @async.with_timeout_opt(read_timeout, () => reader.read_request()) {
      None if self.config.idle_timeout_ms == 0 && !self.stopped.val => continue
      None => break
      Some(head) => head
    }
    self.connection_active.val[fd] = true
    self.active_requests.val += 1
    let keep = {
      defer {
        self.active_requests.val -= 1
        self.connection_active.val[fd] = false
      }
      let keep = handle_request(reader, head)
      if keep && head.keep_alive && !self.stopped.val {
        reader.drain()
      }
      keep
    }
    if !keep || !head.keep_alive || self.stopped.val {
      break
    }
  }
}

///|
/// Standard HTTP status reason phrases shared by full and plain servers.
pub fn status_reason(status : Int32) -> String {
  match status {
    200 => "OK"
    204 => "No Content"
    206 => "Partial Content"
    301 => "Moved Permanently"
    302 => "Found"
    304 => "Not Modified"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    416 => "Range Not Satisfiable"
    500 => "Internal Server Error"
    502 => "Bad Gateway"
    503 => "Service Unavailable"
    _ => "OK"
  }
}

///|
/// Write an engine Response (headers + body via zero-copy or chunked/bounded writer).
pub async fn send_response(
  writer : &@io.BinaryWriter,
  raw_tcp : @socket.Tcp?,
  response : @root.Response,
  http11 : Bool,
) -> Bool {
  defer response.close()
  response.check()
  let streaming = response.content_length() is None
  let chunked = streaming && http11
  if streaming && !http11 {
    response.headers["Connection"] = "close"
  }
  if chunked {
    response.headers["Transfer-Encoding"] = "chunked"
  }
  let header_buf = StringBuilder(capacity=256)
  header_buf.write_string(
    "HTTP/1.1 \{response.status} \{status_reason(response.status)}\r\n",
  )
  for key, value in response.headers {
    header_buf.write_string("\{key}: \{value}\r\n")
  }
  header_buf.write_string("\r\n")
  let ok = try {
    writer.write(@utf8.encode(header_buf.to_string()))
    true
  } catch {
    _ => false
  }
  if !ok {
    return false
  }
  try {
    match raw_tcp {
      _ if chunked => response.write_to(writer, chunked=true)
      Some(tcp) => response.send_to(tcp)
      None => response.write_to(writer)
    }
    !(streaming && !http11)
  } catch {
    _ => false
  }
}

///|
/// Send a plain-text fallback HTTP status response with Connection: close.
pub async fn send_fallback_status(
  writer : &@io.BinaryWriter,
  status : Int32,
  reason : String,
) -> Bool {
  let body = reason
  let buf = StringBuilder(capacity=128)
  buf.write_string("HTTP/1.1 \{status} \{reason}\r\n")
  buf.write_string("Content-Length: \{body.length()}\r\n")
  buf.write_string("Content-Type: text/plain; charset=utf-8\r\n")
  buf.write_string("Connection: close\r\n\r\n")
  buf.write_string(body)
  try {
    writer.write(@utf8.encode(buf.to_string()))
    true
  } catch {
    _ => false
  }
}
