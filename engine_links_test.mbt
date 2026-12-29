///|
async test "N-20 rooted links permit internal targets and reject escapes before fallback" {
  let dir = @fs.tmpdir(prefix="hs-links-")
  defer @fs.remove(dir, recursive=true)
  let root = dir + "/root"
  @fs.mkdir(root)
  @fs.mkdir(root + "/inside")
  @fs.mkdir(dir + "/outside")
  @fs.write_text(root + "/inside/file", "inside")
  @fs.write_text(dir + "/outside/file", "outside")
  @fs.write_text(root + "/index.html", "fallback")
  @fs.symlink(target=@fs.realpath(root + "/inside"), root + "/good")
  @fs.symlink(target=@fs.realpath(dir + "/outside"), root + "/bad")
  let config = { ..@core.Config::default(root), spa: true, }
  @http-server-mbt.with_engine(config, engine => {
    assert_eq(
      response_for(engine, "/good/file").to_bytes(max_bytes=64),
      b"inside",
    )
    assert_true(
      engine.handle({ meth: Get, target: "/bad/file", headers: Map([]), })
      is Error(@http-server-mbt.ServerError::Forbidden(_)),
    )
  })
}

///|
async test "N-20 batch directory listing validates symlinks against root and skips dangling links" {
  let dir = @fs.tmpdir(prefix="hs-list-links-")
  defer @fs.remove(dir, recursive=true)
  let root = dir + "/root"
  @fs.mkdir(root)
  @fs.mkdir(root + "/sub")
  @fs.mkdir(dir + "/outside")
  @fs.write_text(root + "/sub/real.txt", "real")
  @fs.write_text(dir + "/outside/secret.txt", "secret")
  @fs.symlink(target=@fs.realpath(root + "/sub/real.txt"), root + "/good_link")
  @fs.symlink(
    target=@fs.realpath(root) + "/does-not-exist",
    root + "/dangling_link",
  )
  let base_cfg : @core.Config = {
    ..@core.Config::default(root),
    auto_index: false,
    show_dir: true,
    dir_overrides_404: true,
  }
  @http-server-mbt.with_engine(base_cfg, engine => {
    let html = @utf8.decode_lossy(
      response_for(engine, "/").to_bytes(max_bytes=65536),
    )
    assert_true(html.contains("good_link"))
    assert_false(html.contains("dangling_link"))
  })
  // Adding a root-escaping symlink must cause directory listing to fail with Forbidden.
  @fs.symlink(target=@fs.realpath(dir + "/outside"), root + "/escape_link")
  @http-server-mbt.with_engine(base_cfg, engine => {
    assert_true(
      engine.handle({ meth: Get, target: "/", headers: Map([]), })
      is Error(@http-server-mbt.ServerError::Forbidden(_)),
    )
  })
}
