///|
/// D-08: shared bounded HTTP framing, preserving bytes read past headers.
#derive(Debug)
pub suberror ProtocolError {
  Invalid
  Limit
}

///|
priv enum Body {
  Empty
  Fixed(Int64)
  Chunked(Int64)
}

///|
struct Connection {
  source : &@io.BinaryReader
  pending : FixedArray[Byte]
  mut start : Int32
  mut end : Int32
  ctrl : @io.BinaryReaderController
  mut body : Body
}

///|
pub struct Head {
  request : @core.Request
  http11 : Bool
  keep_alive : Bool
}

///|
pub fn Connection::new(source : &@io.BinaryReader) -> Connection {
  {
    source,
    pending: FixedArray::make(8192, b'\x00'),
    start: 0,
    end: 0,
    ctrl: @io.BinaryReaderController(),
    body: Empty,
  }
}

///|
pub impl @io.BinaryReader for Connection

///|
impl @io.BinaryReaderImpl for Connection with fn name(_self) {
  "framing.Connection"
}

///|
impl @io.BinaryReaderImpl for Connection with fn get_controller(self) {
  self.ctrl
}

///|
impl @io.BinaryReaderImpl for Connection with fn raw_read_impl(
  self,
  dst,
  offset~,
  max_len~,
) {
  if self.start < self.end {
    let n = Int32::min(max_len, self.end - self.start)
    self.pending.blit_to(dst, src_offset=self.start, dst_offset=offset, len=n)
    self.start += n
    n
  } else {
    self.source.read_into(dst.mut_view(start=offset, end=offset + max_len))
  }
}

///|
async fn Connection::byte(self : Connection) -> Byte {
  if self.start == self.end {
    self.end = self.source.read_into(self.pending.mut_view())
    self.start = 0
    if self.end == 0 {
      raise @io.ReaderError::UnexpectedEof
    }
  }
  let b = self.pending[self.start]
  self.start += 1
  b
}

///|
async fn Connection::read_line_raw(
  self : Connection,
  limit~ : Int32,
) -> (String, Int32) {
  if limit < 0 {
    raise Limit
  }
  let mut acc : Array[Byte]? = None
  let mut total_len = 0
  for ;; {
    if self.start == self.end {
      self.end = self.source.read_into(self.pending.mut_view())
      self.start = 0
      if self.end == 0 {
        raise @io.ReaderError::UnexpectedEof
      }
    }
    let mut i = self.start
    let max_scan = Int32::min(self.end, self.start + (limit - total_len) + 1)
    while i < max_scan {
      let b = self.pending[i]
      if b == b'\r' {
        let slice_start = self.start
        let chunk_len = i - slice_start
        let line_len = total_len + chunk_len
        self.start = i + 1
        let line_bytes : BytesView = match acc {
          None =>
            if self.start < self.end {
              if self.pending[self.start] != b'\n' {
                raise Invalid
              }
              self.start += 1
              self.pending.unsafe_reinterpret_as_bytes()[slice_start:i]
            } else {
              // '\r' sits at the end of pending: copy before refilling pending.
              let copied = Bytes::makei(chunk_len, k => {
                self.pending[slice_start + k]
              })
              if self.byte() != b'\n' {
                raise Invalid
              }
              copied[:]
            }
          Some(buf) => {
            for j in slice_start..<i {
              buf.push(self.pending[j])
            }
            if self.byte() != b'\n' {
              raise Invalid
            }
            Bytes::from_array(buf)[:]
          }
        }
        let text = @utf8.decode(line_bytes) catch { _ => raise Invalid }
        return (text, line_len + 2)
      }
      if b == b'\n' || b == b'\x00' {
        raise Invalid
      }
      i += 1
    }
    let chunk_len = max_scan - self.start
    if total_len + chunk_len > limit {
      self.start = max_scan
      raise Limit
    }
    let buf = match acc {
      Some(b) => b
      None => {
        let b = Array(capacity=chunk_len * 2)
        acc = Some(b)
        b
      }
    }
    for j in self.start..<max_scan {
      buf.push(self.pending[j])
    }
    total_len += chunk_len
    self.start = max_scan
  }
}

///|
pub async fn Connection::line(self : Connection, limit~ : Int32) -> String {
  self.read_line_raw(limit~).0
}

///|
fn token(text : String) -> Bool {
  @request_headers.token(text)
}

///|
pub fn has_token(value : String, wanted : String) -> Bool {
  value.to_lower().split(",").any(item => item.trim() == wanted)
}

///|
pub async fn Connection::headers(self : Connection) -> Map[String, String] {
  let headers : Map[String, String] = Map([])
  let mut used = 0
  let mut count = 0
  for ;; {
    let (line, wire_len) = self.read_line_raw(limit=16384 - used)
    used += wire_len
    if used > 16384 {
      raise Limit
    }
    if line.is_empty() {
      return headers
    }
    count += 1
    if count > 100 {
      raise Limit
    }
    guard line.find(":") is Some(colon) else { raise Invalid }
    let key = line[:colon].to_owned().to_lower()
    @request_headers.add(headers, key, line[colon + 1:].to_owned()) catch {
      _ => raise Invalid
    }
  }
}

///|
pub async fn Connection::read_request(self : Connection) -> Head {
  guard self.body is Empty else { raise Invalid }
  let line = self.line(limit=8192)
  let parts = line.split(" ").to_array()
  guard parts.length() == 3 &&
    token(parts[0].to_owned()) &&
    !parts[1].is_empty() else {
    raise Invalid
  }
  let http11 = parts[2] == "HTTP/1.1"
  if !http11 && parts[2] != "HTTP/1.0" {
    raise Invalid
  }
  let headers = self.headers()
  if headers.contains("transfer-encoding") && headers.contains("content-length") {
    raise Invalid
  }
  if headers.get("transfer-encoding") is Some(value) {
    if !http11 || value.to_lower() != "chunked" {
      raise Invalid
    }
    self.body = Chunked(0L)
  } else if headers.get("content-length") is Some(value) {
    if value.is_empty() || value.iter().any(c => c < '0' || c > '9') {
      raise Invalid
    }
    let n = @string.parse_int64(value, radix=10) catch { _ => raise Invalid }
    if n < 0L {
      raise Invalid
    }
    self.body = if n == 0L { Empty } else { Fixed(n) }
  }
  let connection = headers.get("connection").unwrap_or("")
  let keep_alive = !has_token(connection, "close") &&
    (http11 || has_token(connection, "keep-alive"))
  let meth = match parts[0] {
    "GET" => @core.Method::Get
    "HEAD" => @core.Method::Head
    s => @core.Method::Other(s.to_owned())
  }
  {
    request: { meth, target: parts[1].to_owned(), headers, },
    http11,
    keep_alive,
  }
}

///|
pub fn Connection::has_body(self : Connection) -> Bool {
  !(self.body is Empty)
}

///|
pub async fn Connection::read_body(
  self : Connection,
  dst : FixedArray[Byte],
) -> Int32 {
  let remaining = match self.body {
    Empty => return 0
    Fixed(n) => n
    Chunked(n) if n > 0L => n
    Chunked(_) => {
      let line = self.line(limit=8192)
      let raw = line.split(";").next().unwrap().to_owned()
      if raw.is_empty() ||
        raw
        .iter()
        .any(c => {
          !((c >= '0' && c <= '9') ||
          (c >= 'a' && c <= 'f') ||
          (c >= 'A' && c <= 'F'))
        }) {
        raise Invalid
      }
      let n = @string.parse_int64(raw, radix=16) catch { _ => raise Invalid }
      if n < 0L {
        raise Invalid
      }
      if n == 0L {
        let trailers = self.headers()
        for key in trailers.keys() {
          if key == "content-length" ||
            key == "transfer-encoding" ||
            key == "host" {
            raise Invalid
          }
        }
        self.body = Empty
        return 0
      }
      self.body = Chunked(n)
      n
    }
  }
  let cap = dst.length().to_int64()
  let want = if remaining < cap { remaining.to_int() } else { dst.length() }
  let n = @io.BinaryReader::read_into(self, dst.mut_view(start=0, end=want))
  if n == 0 {
    raise @io.ReaderError::UnexpectedEof
  }
  let n64 = n.to_int64()
  self.body = match self.body {
    Fixed(_) => if n64 == remaining { Empty } else { Fixed(remaining - n64) }
    Chunked(_) => {
      if n64 == remaining && @io.BinaryReader::read_exactly(self, 2) != b"\r\n" {
        raise Invalid
      }
      Chunked(remaining - n64)
    }
    Empty => Empty
  }
  n
}

///|
pub async fn Connection::drain(self : Connection) -> Unit {
  let buffer = FixedArray::make(8192, b'\x00')
  while self.read_body(buffer) > 0 {
    ()
  }
}

///|
pub extend ProtocolError with Debug::{to_repr}

///|
pub extend Connection with @io.BinaryReader::{
  read_into,
  read,
  read_at_least,
  peek,
  peek_at_least,
  read_exactly,
  drop_exactly,
  peek_exactly,
  read_all,
  drop_all,
  read_until,
  peek_until,
}
