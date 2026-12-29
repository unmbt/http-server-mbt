///|
async test "N-22 framing preserves pipelined bytes with fixed and chunked bodies" {
  for
    body in [
      "Content-Length: 3\r\n\r\nabc", "Transfer-Encoding: chunked\r\n\r\n3;x=1\r\nabc\r\n0\r\nX-Trace: yes\r\n\r\n",
    ] {
    let source = @io.MemoryReader(writer => {
      writer.write(
        @utf8.encode(
          "POST / HTTP/1.1\r\nHost: local\r\n" +
          body +
          "GET /next HTTP/1.0\r\n\r\n",
        ),
      )
    })
    defer source.close()
    let conn = @framing.Connection::new(source)
    assert_eq(conn.read_request().request.target, "/")
    conn.drain()
    let head = conn.read_request()
    assert_eq(head.request.target, "/next")
    assert_false(head.keep_alive)
  }
}

///|
async test "N-22 framing rejects conflicting lengths and oversized headers" {
  for
    headers in [
      "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n",
      "Content-Length: 0\r\nContent-Length: 0\r\n",
      "Content-Length: -1\r\n",
      "Bad Header: x\r\n",
      "X-Large: " + String::make(16385, 'a') + "\r\n",
    ] {
    let source = @io.MemoryReader(writer => {
      writer.write(@utf8.encode("GET / HTTP/1.1\r\n" + headers + "\r\n"))
    })
    defer source.close()
    let conn = @framing.Connection::new(source)
    let rejected = try {
      ignore(conn.read_request())
      false
    } catch {
      @framing.ProtocolError::Invalid | @framing.ProtocolError::Limit => true
      _ => false
    }
    assert_true(rejected)
  }
}

///|
async test "framing supports 64-bit body lengths and split CRLF lines" {
  // Content-Length > 2 GiB (exceeds Int32 max)
  let source = @io.MemoryReader(writer => {
    writer.write(
      b"POST /upload HTTP/1.1\r\nHost: local\r\nContent-Length: 3000000000\r\n\r\nhello",
    )
  })
  defer source.close()
  let conn = @framing.Connection::new(source)
  let head = conn.read_request()
  assert_eq(head.request.target, "/upload")
  assert_true(conn.has_body())
  let dst = FixedArray::make(5, b'\x00')
  assert_eq(conn.read_body(dst), 5)
  assert_eq(dst.unsafe_reinterpret_as_bytes()[:5], b"hello"[:])

  // Chunked body with chunk size > 2 GiB (0xb2d05e00 = 3,000,000,000)
  let chunked_src = @io.MemoryReader(writer => {
    writer.write(
      b"POST /chunk HTTP/1.1\r\nHost: local\r\nTransfer-Encoding: chunked\r\n\r\nb2d05e00\r\nworld",
    )
  })
  defer chunked_src.close()
  let chunked_conn = @framing.Connection::new(chunked_src)
  ignore(chunked_conn.read_request())
  assert_true(chunked_conn.has_body())
  assert_eq(chunked_conn.read_body(dst), 5)
  assert_eq(dst.unsafe_reinterpret_as_bytes()[:5], b"world"[:])

  // Overflowing Int64 Content-Length is rejected
  let overflow_src = @io.MemoryReader(writer => {
    writer.write(
      b"POST / HTTP/1.1\r\nHost: local\r\nContent-Length: 99999999999999999999\r\n\r\n",
    )
  })
  defer overflow_src.close()
  let overflow_conn = @framing.Connection::new(overflow_src)
  let overflow_rejected = try {
    ignore(overflow_conn.read_request())
    false
  } catch {
    @framing.ProtocolError::Invalid => true
    _ => false
  }
  assert_true(overflow_rejected)

  // Split CRLF across reader writes (exercises '\r' at buffer edge)
  let split_src = @io.MemoryReader(writer => {
    writer.write(b"GET /split HTTP/1.1\r")
    @async.pause()
    writer.write(b"\nHost: local\r")
    @async.pause()
    writer.write(b"\n\r")
    @async.pause()
    writer.write(b"\n")
  })
  defer split_src.close()
  let split_conn = @framing.Connection::new(split_src)
  let split_head = split_conn.read_request()
  assert_eq(split_head.request.target, "/split")
  assert_eq(split_head.request.headers.get("host"), Some("local"))
}
