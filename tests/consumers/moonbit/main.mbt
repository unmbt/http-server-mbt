///|
async fn verify_http(port : Int) -> Unit {
  let (resp, body) = @http.get("http://127.0.0.1:\{port}/hello.txt")
  assert_eq(resp.code, 200)
  assert_eq(body.binary(), b"hello consumer\n")
}

///|
async fn run() -> Unit {
  let config=@core.Config::default("public")
  @static.with_engine(config, async fn(engine) {
    match engine.handle({meth:Get,target:"/hello.txt",headers:Map([])}) {
      Handled(response) => {
        defer response.close()
        assert_eq(response.to_bytes(max_bytes=1024),b"hello consumer\n")
      }
      _ => fail("static request failed")
    }
  })
  @thin.with_server_at(config,0,async fn(server) { verify_http(server.port()) })
  @full.with_server_at(config,0,async fn(server) { verify_http(server.port()) })
  println("external MoonBit consumer passed: engine / Thin / Full")
}

///|
fn main { @async.run_async_main(run) }
