///|
/// CLI action resulting from command-line argument parsing.
#derive(Debug)
pub enum CliAction {
  Help(String)
  Version(String)
  Run(@core.Config, Int32)
}

///|
pub extend CliAction with Debug::{to_repr}

///|
pub extend CliAction with Show::{output}

///|
pub fn CliAction::to_string(self : CliAction) -> String {
  match self {
    Help(msg) => "Help(" + msg + ")"
    Version(msg) => "Version(" + msg + ")"
    Run(config, port) =>
      "Run(root=" + config.root + ", port=" + port.to_string() + ")"
  }
}

///|
pub impl Show for CliAction with fn output(self, logger) {
  logger.write_string(self.to_string())
}

///|
/// Build the declarative command specification using `@cac`.
pub fn build_command(thin~ : Bool = false) -> @cac.CAC {
  let cli = @cac.new(
    name=if thin { "http-server-mbt-thin" } else { "http-server-mbt" },
    coerce_numbers=false,
    allow_negative_numbers=true,
  )
  cli.command(
    "[root]",
    description=if thin {
      "Native static HTTP server (TLS/proxy require Full)"
    } else {
      "Native static HTTP server"
    },
  )
  |> ignore
  cli
  .option("--spa", "Fallback to root index.html")
  .option("-i, --autoIndex", "Display autoIndex", default=Json::boolean(true))
  .option(
    "-d, --showDir",
    "Show directory listings",
    default=Json::boolean(true),
  )
  .option("--cors", "Enable CORS headers")
  .option(
    "--insecure", "Explicitly disable upstream TLS certificate verification (Full)",
  )
  .option("--websocket", "Enable WebSocket proxy upgrades (Full)")
  .option("-g, --gzip", "Serve gzip files when possible")
  .option("-b, --brotli", "Serve brotli files when possible")
  .option("-l, --log-ip", "Log client IP address")
  .option("-s, --silent", "Suppress log messages")
  .option("--proxy-all", "Proxy all requests (bypasses local static files)")
  .option(
    "-p, --port <port>",
    "Listen TCP port [default: 8080]",
    option_type=String,
  )
  .option(
    "--io-backend <backend>",
    "I/O backend: platform, auto, epoll, kqueue, iocp, or io_uring [default: platform]",
    option_type=String,
  )
  .option(
    "--base-url <url>",
    "Mount URL prefix [default: /]",
    option_type=String,
  )
  .option("--base-dir <dir>", "Alias for base-url", option_type=String)
  .option(
    "--try-files <file>",
    "Custom fallback file relative to root",
    option_type=String,
  )
  .option(
    "-c, --cache <seconds>",
    "Cache duration in seconds or max-age [default: 3600]",
    option_type=String,
  )
  .option(
    "-a, --auth <credentials>",
    "Basic Auth credentials <username:password>",
    option_type=String,
  )
  .option(
    "--cert <file>",
    "TLS certificate chain file (PEM) — enables HTTPS",
    option_type=String,
  )
  .option("--key <file>", "TLS private key file (PEM)", option_type=String)
  .option(
    "--ca-file <file>",
    "Replace embedded upstream trust roots with this PEM file (Full)",
    option_type=String,
  )
  .option(
    "--key-passphrase <passphrase>",
    "Passphrase for encrypted TLS private keys",
    option_type=String,
  )
  .option(
    "-P, --proxy <url>",
    "Fallback proxy URL for unhandled requests",
    option_type=String,
  )
  .option(
    "--proxy-config <file>",
    "Proxy config file with route matching rules",
    option_type=String,
  )
  .help()
  .version("\{server_version}", custom_flags="-v, --version")
}

///|
fn fallback_env(
  cli_val : String?,
  get_env : (String) -> String?,
  name : String,
) -> String? {
  match cli_val {
    Some(_) => cli_val
    None =>
      match get_env(name) {
        Some(val) if !val.is_empty() => Some(val)
        _ => None
      }
  }
}

///|
fn parse_cli_with_env(
  args : ArrayView[String],
  thin~ : Bool = false,
  get_env : (String) -> String?,
) -> Result[CliAction, String] {
  let cmd = build_command(thin~)
  let outcome = cmd.parse(argv=args.to_owned(), run=false) catch {
    err => return Err(err.to_string())
  }
  let ctx = match outcome {
    Help(text) => return Ok(CliAction::Help(text))
    Version(_) => return Ok(CliAction::Version("\{server_version}"))
    Matched(ctx) => ctx
  }

  let cli_cert = ctx.string("cert")
  let cli_key = ctx.string("key")
  let cli_key_passphrase = ctx.string("keyPassphrase")
  let cli_ca_file = ctx.string("caFile")
  let cli_insecure = ctx.bool("insecure")
  let cli_proxy = ctx.string("proxy")
  let cli_proxy_all = ctx.bool("proxyAll")
  let cli_proxy_config = ctx.string("proxyConfig")
  let cli_websocket = ctx.bool("websocket")

  if thin {
    if cli_cert is Some(_) ||
      cli_key is Some(_) ||
      cli_key_passphrase is Some(_) ||
      cli_ca_file is Some(_) ||
      cli_insecure {
      return Err(
        "TLS is not supported in thin build; use http-server-mbt (full build)",
      )
    }
    if cli_proxy is Some(_) ||
      cli_proxy_all ||
      cli_proxy_config is Some(_) ||
      cli_websocket {
      return Err(
        "Proxy is not supported in thin build; use http-server-mbt (full build)",
      )
    }
  }

  // 1. Port (CLI option takes precedence over PORT env var)
  let raw_port = fallback_env(ctx.string("port"), get_env, "PORT")
  let port = match raw_port {
    Some(val) =>
      match parse_port(val) {
        Some(p) => p
        None =>
          return Err(
            "invalid port '\{val}': port must be an integer between 1 and 65535",
          )
      }
    None => 8080
  }

  // 2. Root positional
  let root = ctx.arg("root").unwrap_or(".")

  // Native I/O backend. Capability and platform checks happen when the
  // engine opens, before the listener is created.
  let io_backend = ctx.string("ioBackend").unwrap_or("platform")

  // 3. Base URL / Base Dir
  let raw_base_url = ctx.string("baseUrl")
  let raw_base_dir = ctx.string("baseDir")
  let base_url = @core.resolve_base_url(raw_base_url, raw_base_dir) catch {
    err => return Err(err.to_string())
  }

  // 4. SPA & Try-Files
  let spa = ctx.bool("spa")
  let try_files = ctx.string("tryFiles")
  if spa && try_files is Some(_) {
    return Err(
      "cannot specify both --spa and --try-files (mutual exclusion violation)",
    )
  }

  // 5. autoIndex & showDir
  let auto_index = ctx.bool("autoIndex", default=true)
  let show_dir = ctx.bool("showDir", default=true)

  // 6. Cache
  let (cache_seconds, cache_control) = match ctx.string("cache") {
    Some(val) =>
      match parse_cache(val) {
        Ok(c) => c
        Err(err) => return Err(err)
      }
    None => (3600, None)
  }

  // 7. CORS & Compression
  let cors = ctx.bool("cors")
  let gzip = ctx.bool("gzip")
  let brotli = ctx.bool("brotli")

  // 8. Auth
  let basic_auth = match ctx.string("auth") {
    Some(val) =>
      match parse_auth(val) {
        Ok(a) => Some(a)
        Err(err) => return Err(err)
      }
    None => None
  }

  // 9. Logging
  let log_ip = ctx.bool("logIp")
  let silent = ctx.bool("silent")

  // 10. TLS (D-08): cert+key enable HTTPS serving; passphrase may come from
  // the TLS_KEY_PASSPHRASE environment variable or the CLI option.
  let cert_file = cli_cert
  let key_file = cli_key
  let key_passphrase = if thin {
    None
  } else {
    fallback_env(cli_key_passphrase, get_env, "TLS_KEY_PASSPHRASE")
  }

  // 11. Proxy arguments
  let proxy = cli_proxy
  if cli_proxy_all && proxy is None {
    return Err("--proxy-all requires --proxy to be configured")
  }
  let proxy_all = if cli_proxy_all { proxy } else { None }
  let proxy_config = cli_proxy_config

  // 12. Construct Config
  let mut config = @core.Config::default(root)
  config = {
    ..config,
    io_backend,
    port,
    base_url,
    spa,
    try_files,
    auto_index,
    show_dir,
    cache_seconds,
    cache_control,
    cors,
    gzip,
    brotli,
    basic_auth,
    log_ip,
    silent,
    cert_file,
    key_file,
    key_passphrase,
    ca_file: cli_ca_file,
    secure: !cli_insecure,
    websocket: cli_websocket,
    proxy,
    proxy_all,
    proxy_config,
  }

  // 13. Core Validation
  config.validate() catch {
    err => return Err(err.to_string())
  }

  Ok(CliAction::Run(config, port))
}

///|
/// Parse CLI arguments and validate configuration before server startup.
pub fn parse_cli(
  args : ArrayView[String],
  thin~ : Bool = false,
) -> Result[CliAction, String] {
  parse_cli_with_env(args, thin~, name => @env.get_env_var(name))
}
