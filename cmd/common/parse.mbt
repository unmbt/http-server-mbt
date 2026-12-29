///|
/// Parse an integer string with an optional leading minus sign.
pub fn parse_integer(s : String) -> Int32? {
  let digits : StringView = if s.has_prefix("-") { s[1:] } else { s[:] }
  if digits.is_empty() {
    return None
  }
  for c in digits {
    if c < '0' || c > '9' {
      return None
    }
  }
  Some(@string.parse_int(s, radix=10)) catch {
    _ => None
  }
}

///|
/// Parse a CLI port, preserving the original decimal truncation behavior.
pub fn parse_port(value : String) -> Int32? {
  let s : StringView = match value.find(".") {
    Some(idx) => value[:idx]
    None => value[:]
  }
  if s.is_empty() {
    return None
  }
  for c in s {
    if c < '0' || c > '9' {
      return None
    }
  }
  let n = @string.parse_int(s, radix=10) catch { _ => return None }
  if n < 1 || n > 65535 {
    None
  } else {
    Some(n)
  }
}

///|
/// Parse a cache duration or an explicit max-age directive.
pub fn parse_cache(val : String) -> Result[(Int32, String?), String] {
  if val.has_prefix("max-age=") {
    let sec_str = val["max-age=".length():].to_owned()
    match parse_integer(sec_str) {
      Some(sec) =>
        if sec < 0 {
          Err("cache seconds in max-age cannot be negative")
        } else {
          Ok((sec, Some(val)))
        }
      None => Err("invalid cache value: '\{val}'")
    }
  } else {
    match parse_integer(val) {
      Some(sec) =>
        if sec < -1 {
          Err("cache duration cannot be less than -1")
        } else {
          Ok((sec, None))
        }
      None => Err("invalid cache value: '\{val}'")
    }
  }
}

///|
/// Parse Basic Auth credentials in `username:password` form.
pub fn parse_auth(val : String) -> Result[(String, String), String] {
  match val.find(":") {
    Some(idx) => {
      let username = val[:idx].to_owned()
      let password = val[idx + 1:].to_owned()
      if username.length() == 0 {
        return Err("auth username cannot be empty")
      }
      if username.contains("\u0000") || password.contains("\u0000") {
        return Err("auth credentials cannot contain null bytes")
      }
      Ok((username, password))
    }
    None => Err("invalid auth format: expected username:password")
  }
}
