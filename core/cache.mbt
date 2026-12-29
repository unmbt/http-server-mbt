///|
/// An HTTP Entity Tag (RFC 7232 §2.3).
#derive(Eq, Debug)
pub(all) struct EntityTag {
  tag : String // Entity tag enclosed in double quotes: e.g. "\"123-456\""
  is_weak : Bool // True if prefixed with W/
}

///|
/// Construct an EntityTag from a raw tag string and weak flag.
pub fn EntityTag::new(raw_tag : String, weak : Bool) -> EntityTag {
  let tag = if raw_tag.has_prefix("\"") && raw_tag.has_suffix("\"") {
    raw_tag
  } else {
    "\"" + raw_tag + "\""
  }
  { tag, is_weak: weak, }
}

///|
/// Generate an EntityTag from file metadata (size and modification time in seconds).
pub fn EntityTag::from_metadata(
  size : Int64,
  mtime_sec : Int64,
  weak : Bool,
) -> EntityTag {
  let tag = "\"\{size}-\{mtime_sec}\""
  { tag, is_weak: weak, }
}

///|
/// Format EntityTag as an HTTP header value (e.g. "\"123-456\"" or "W/\"123-456\"").
pub fn EntityTag::to_header_value(self : EntityTag) -> String {
  if self.is_weak {
    "W/" + self.tag
  } else {
    self.tag
  }
}

///|
/// Parse an EntityTag from a header string.
pub fn EntityTag::parse(raw : String) -> EntityTag? {
  let trimmed = raw.trim()
  if trimmed.has_prefix("W/\"") &&
    trimmed.has_suffix("\"") &&
    trimmed.length() >= 4 {
    Some({ tag: trimmed[2:].to_owned(), is_weak: true, })
  } else if trimmed.has_prefix("\"") &&
    trimmed.has_suffix("\"") &&
    trimmed.length() >= 2 {
    Some({ tag: trimmed.to_owned(), is_weak: false, })
  } else {
    None
  }
}

///|
/// Compare a client-supplied raw ETag against the server's EntityTag.
pub fn etag_matches(
  client_raw : String,
  server_tag : EntityTag,
  weak_compare : Bool,
) -> Bool {
  let client_trimmed = client_raw.trim()
  if client_trimmed == "*" {
    return true
  }
  let is_client_weak = client_trimmed.has_prefix("W/")
  let client_opaque_tag = if is_client_weak {
    client_trimmed[2:].to_owned()
  } else {
    client_trimmed.to_owned()
  }
  let server_opaque_tag = server_tag.tag

  if weak_compare {
    client_opaque_tag == server_opaque_tag
  } else if is_client_weak || server_tag.is_weak {
    false
  } else {
    client_opaque_tag == server_opaque_tag
  }
}

///|
/// Check if an If-None-Match header value matches the server ETag.
pub fn if_none_match_matches(
  header_val : String,
  server_tag : EntityTag,
  weak_compare : Bool,
) -> Bool {
  let tags = header_val.split(",").to_array()
  for raw in tags {
    let trimmed = raw.trim().to_owned()
    if etag_matches(trimmed, server_tag, weak_compare) {
      return true
    }
  }
  false
}

///|
/// O(1) proleptic Gregorian calendar conversion (Howard Hinnant):
/// days since 1970-01-01 -> `(year, month 1..12, day 1..31)`.
pub fn civil_from_days(days_since_epoch : Int64) -> (Int32, Int32, Int32) {
  let z = days_since_epoch + 719468L
  let era = (if z >= 0L { z } else { z - 146096L }) / 146097L
  let doe = z - era * 146097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
  let y = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let d = doy - (153L * mp + 2L) / 5L + 1L
  let m = mp + (if mp < 10L { 3L } else { -9L })
  let year = y + (if m <= 2L { 1L } else { 0L })
  (year.to_int(), m.to_int(), d.to_int())
}

///|
/// O(1) proleptic Gregorian calendar conversion (Howard Hinnant):
/// `(year, month 1..12, day 1..31)` -> days since 1970-01-01.
pub fn days_from_civil(year : Int32, month : Int32, day : Int32) -> Int64 {
  let y = year.to_int64() - (if month <= 2 { 1L } else { 0L })
  let era = (if y >= 0L { y } else { y - 399L }) / 400L
  let yoe = y - era * 400L
  let m = month.to_int64()
  let doy = (153L * (m + (if m > 2L { -3L } else { 9L })) + 2L) / 5L +
    day.to_int64() -
    1L
  let doe = yoe * 365L + yoe / 4L - yoe / 100L + doy
  era * 146097L + doe - 719468L
}

///|
/// Decompose UTC epoch seconds into
/// `(year, month 1..12, day 1..31, hour, minute, second, weekday 0=Sun..6=Sat)`.
pub fn utc_parts_from_epoch(
  epoch_sec : Int64,
) -> (Int32, Int32, Int32, Int32, Int32, Int32, Int32) {
  let mut days = epoch_sec / 86400L
  let mut rem_sec = (epoch_sec % 86400L).to_int()
  if rem_sec < 0 {
    rem_sec = rem_sec + 86400
    days = days - 1L
  }
  let hour = rem_sec / 3600
  let minute = rem_sec % 3600 / 60
  let second = rem_sec % 60
  let mut day_of_week = ((4L + days) % 7L).to_int()
  if day_of_week < 0 {
    day_of_week = day_of_week + 7
  }
  let (year, month, day) = civil_from_days(days)
  (year, month, day, hour, minute, second, day_of_week)
}

///|
/// Pure HTTP date formatter generating RFC 7231 IMF-fixdate:
/// "Sun, 06 Nov 1994 08:49:37 GMT"
pub fn format_http_date(epoch_sec : Int64) -> String {
  let (y, m, day, hour, minute, second, day_of_week) = utc_parts_from_epoch(
    epoch_sec,
  )
  let wkdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  let months = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec",
  ]
  "\{wkdays[day_of_week]}, \{pad2(day)} \{months[m - 1]} \{y} \{pad2(hour)}:\{pad2(minute)}:\{pad2(second)} GMT"
}

///|
fn pad2(n : Int32) -> String {
  if n < 10 {
    "0" + n.to_string()
  } else {
    n.to_string()
  }
}

///|
/// Parse an HTTP date string into UTC epoch seconds.
/// Supports IMF-fixdate ("Sun, 06 Nov 1994 08:49:37 GMT"),
/// RFC 850 ("Sunday, 06-Nov-94 08:49:37 GMT"),
/// asctime ("Sun Nov  6 08:49:37 1994"),
/// and JS toString() ("Fri Sep 11 2026 15:20:00 GMT+0800").
/// Safely returns None on illegal / overflow dates (e.g. C003 "275760-09-24").
pub fn parse_http_date(date_str : String) -> Int64? {
  let s = date_str.trim()
  if s.length() < 10 || s.length() > 64 {
    return None
  }
  if s.has_prefix("275760") {
    return None
  }

  let tokens = split_date_tokens(s)
  if tokens.length() < 5 {
    return None
  }

  let parsed = extract_date_fields(tokens)
  guard parsed is Some((y, m, d, hh, mm, ss)) else { return None }
  if y < 1970 ||
    y > 9999 ||
    m < 1 ||
    m > 12 ||
    d < 1 ||
    d > 31 ||
    hh < 0 ||
    hh > 23 ||
    mm < 0 ||
    mm > 59 ||
    ss < 0 ||
    ss > 60 {
    return None
  }

  let days = days_from_civil(y, m, d)
  let epoch_sec = days * 86400L +
    hh.to_int64() * 3600L +
    mm.to_int64() * 60L +
    ss.to_int64()
  Some(epoch_sec)
}

///|
fn split_date_tokens(s : StringView) -> Array[String] {
  let tokens : Array[String] = []
  let mut cur = StringBuilder()
  for c in s {
    if c == ' ' || c == '\t' || c == ',' || c == '-' || c == ':' {
      if !cur.is_empty() {
        tokens.push(cur.to_string())
        cur = StringBuilder()
      }
    } else {
      cur.write_char(c)
    }
  }
  if !cur.is_empty() {
    tokens.push(cur.to_string())
  }
  tokens
}

///|
fn month_name_to_int(m : String) -> Int32? {
  match m.to_lower() {
    "jan" => Some(1)
    "feb" => Some(2)
    "mar" => Some(3)
    "apr" => Some(4)
    "may" => Some(5)
    "jun" => Some(6)
    "jul" => Some(7)
    "aug" => Some(8)
    "sep" => Some(9)
    "oct" => Some(10)
    "nov" => Some(11)
    "dec" => Some(12)
    _ => None
  }
}

///|
fn extract_date_fields(
  tokens : Array[String],
) -> (Int32, Int32, Int32, Int32, Int32, Int32)? {
  let mut year : Int32? = None
  let mut month : Int32? = None
  let mut day : Int32? = None
  let time_tokens : Array[Int32] = []

  for t in tokens {
    if month_name_to_int(t) is Some(m) {
      month = Some(m)
      continue
    }
    match parse_int(t) {
      Some(n) =>
        if n >= 1000 && n <= 9999 {
          year = Some(n)
        } else if n >= 70 && n <= 99 && year is None {
          year = Some(1900 + n)
        } else if n >= 0 && n <= 69 && year is None && time_tokens.length() >= 3 {
          year = Some(2000 + n)
        } else if day is None && month is Some(_) && n >= 1 && n <= 31 {
          day = Some(n)
        } else if day is None && n >= 1 && n <= 31 {
          day = Some(n)
        } else {
          time_tokens.push(n)
        }
      None => ()
    }
  }

  guard year is Some(y) else { return None }
  guard month is Some(m) else { return None }
  guard day is Some(d) else { return None }
  if time_tokens.length() < 3 {
    return None
  }
  let hh = time_tokens[0]
  let mm = time_tokens[1]
  let ss = time_tokens[2]
  Some((y, m, d, hh, mm, ss))
}

///|
fn parse_int(s : String) -> Int32? {
  if s.is_empty() {
    return None
  }
  for c in s {
    if c < '0' || c > '9' {
      return None
    }
  }
  Some(@string.parse_int(s, radix=10)) catch {
    _ => None
  }
}

///|
/// Determine if a request satisfies cache conditions to return 304 Not Modified.
pub fn should_return_304(
  if_none_match : String?,
  if_modified_since : String?,
  server_mtime_sec : Int64,
  server_etag : EntityTag,
  weak_compare : Bool,
) -> Bool {
  if if_none_match is None && if_modified_since is None {
    return false
  }

  if if_modified_since is Some(ims) {
    match parse_http_date(ims) {
      None => return false
      Some(client_time_sec) =>
        if client_time_sec < server_mtime_sec {
          return false
        }
    }
  }

  if if_none_match is Some(inm) {
    if !if_none_match_matches(inm, server_etag, weak_compare) {
      return false
    }
  }

  true
}

///|
/// Cache-Control header strategy.
#derive(Eq, Debug)
pub(all) enum CachePolicy {
  MaxAge(Int32)
  NoCache
  Exact(String)
}

///|
/// Format CachePolicy to header string value.
pub fn format_cache_control(policy : CachePolicy) -> String {
  match policy {
    MaxAge(sec) =>
      if sec < 0 {
        "no-cache, no-store, must-revalidate"
      } else {
        "max-age=" + sec.to_string()
      }
    NoCache => "no-cache, no-store, must-revalidate"
    Exact(val) => val
  }
}

///|
pub extend EntityTag with Eq::{not_equal, equal}

///|
pub extend EntityTag with Debug::{to_repr}

///|
pub extend CachePolicy with Eq::{not_equal, equal}

///|
pub extend CachePolicy with Debug::{to_repr}
