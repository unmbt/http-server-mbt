///|
#external
type Pool

///|
pub extern "C" fn process_handles() -> UInt32 = "hs_io_process_handles"

///|
#external
priv type Job

///|
#external
type Handle

///|
extern "C" fn reserve(pool : Pool, directory : Bool, bytes : Int32) -> Bool = "hs_io_reserve"

///|
extern "C" fn release(pool : Pool, directory : Bool, bytes : Int32) = "hs_io_release"

///|
extern "C" fn connection_limit(pool : Pool, limit : Int32) = "hs_io_connection_limit"

///|
pub extern "C" fn try_acquire_connection() -> Bool = "hs_io_connection_acquire"

///|
pub extern "C" fn release_connection() = "hs_io_connection_release"

///|
pub fn connection_available() -> Bool {
  if !try_acquire_connection() {
    return false
  }
  release_connection()
  true
}

///|
pub extern "C" fn try_acquire_body(bytes : Int32) -> Bool = "hs_io_body_acquire"

///|
pub extern "C" fn release_body(bytes : Int32) = "hs_io_body_release"

///|
#borrow(socket)
pub extern "C" fn shutdown_write(socket : @types.Fd) -> Bool = "hs_io_shutdown_write"

///|
extern "C" fn pool_free(pool : Pool) = "hs_io_pool_free"

///|
extern "C" fn acknowledge(pool : Pool) = "hs_io_ack"

///|
extern "C" fn wake_pipe(pool : Pool) = "hs_io_wake"

///|
#borrow(path, socket)
extern "C" fn submit(
  pool : Pool,
  operation : Int32,
  file : Handle,
  path : Bytes,
  offset : Int64,
  length : Int32,
  socket : @types.Fd,
) -> Job = "hs_io_submit"

///|
extern "C" fn job_null(job : Job) -> Bool = "hs_io_null"

///|
extern "C" fn pool_null(pool : Pool) -> Bool = "hs_io_null"

///|
extern "C" fn done(job : Job) -> Bool = "hs_io_done"

///|
extern "C" fn cancel(job : Job) = "hs_io_cancel"

///|
extern "C" fn code(job : Job) -> Int32 = "hs_io_code"

///|
extern "C" fn value(job : Job) -> Int64 = "hs_io_value"

///|
extern "C" fn take_file(job : Job) -> Handle = "hs_io_take_file"

///|
extern "C" fn bytes(job : Job) -> Bytes = "hs_io_bytes"

///|
extern "C" fn names_count(job : Job) -> Int32 = "hs_io_names_count"

///|
extern "C" fn take_directory_charge(job : Job) -> Int32 = "hs_io_take_directory_charge"

///|
extern "C" fn name(job : Job, index : Int32) -> Bytes = "hs_io_name"

///|
extern "C" fn entry_kind(job : Job, index : Int32) -> Int32 = "hs_io_entry_kind"

///|
extern "C" fn entry_size(job : Job, index : Int32) -> Int64 = "hs_io_entry_size"

///|
extern "C" fn entry_time(job : Job, index : Int32) -> Int64 = "hs_io_entry_time"

///|
extern "C" fn job_free(job : Job) = "hs_io_job_free"

///|
extern "C" fn file_free(file : Handle) = "hs_io_file_free"

///|
extern "C" fn file_kind(file : Handle) -> Int32 = "hs_io_file_kind"

///|
extern "C" fn file_size(file : Handle) -> Int64 = "hs_io_file_size"

///|
extern "C" fn file_time(file : Handle) -> Int64 = "hs_io_file_time"

///|
extern "C" fn no_file() -> Handle = "hs_io_no_file"

///|
extern "C" fn pool_new_with_backend(
  workers : Int32,
  capacity : Int32,
  body : Int32,
  directory : Int32,
  backend : Int32,
) -> Pool = "hs_io_pool_new"

///|
extern "C" fn pool_read_fd(pool : Pool) -> @types.Fd = "hs_io_pool_read_fd"

///|
extern "C" fn backend_supported(backend : Int32) -> Bool = "hs_io_backend_supported"

///|
pub extern "C" fn io_uring_available() -> Bool = "hs_io_uring_available"

///|
pub extern "C" fn io_uring_capabilities() -> UInt32 = "hs_io_uring_capabilities"

///|
extern "C" fn no_socket() -> @types.Fd = "hs_io_no_socket"

///|
pub suberror NativeError {
  FileChanged
  Forbidden
  Missing
  Io
  Overloaded
  Closed
  Busy
  Unsupported
}

///|
pub struct DirEntry {
  name : String
  kind : Int32
  size : Int64
  mtime : Int64
}

///|
pub struct Runtime {
  pool : Pool
  reader : @raw_fd.RawFdStream
  notify : @async.Cond
  mut reading_pipe : Bool
  idle : @async.Cond
  mut active : Int32
  mut closing : Bool
  mut closed : Bool
  priv jobs : Map[Int32, Job]
  mut next_id : Int32
}

///|
pub async fn Runtime::new(
  workers~ : Int32,
  capacity~ : Int32,
  body_bytes~ : Int32 = 67108864,
  directory_bytes~ : Int32 = 67108864,
  connections~ : Int32 = 1024,
  backend~ : String = "platform",
) -> Runtime {
  let backend_code = match backend {
    "platform" => 0
    "auto" => if io_uring_available() { 1 } else { 0 }
    "epoll" => 2
    "kqueue" => 3
    "iocp" => 4
    "io_uring" => 1
    _ => 5
  }
  if backend_code == 5 || !backend_supported(backend_code) {
    raise Unsupported
  }
  let pool = pool_new_with_backend(
    workers, capacity, body_bytes, directory_bytes, backend_code,
  )
  if pool_null(pool) {
    raise Overloaded
  }
  errdefer pool_free(pool)
  let reader = @raw_fd.RawFdStream(pool_read_fd(pool))
  connection_limit(pool, connections)
  {
    pool,
    reader,
    notify: @async.Cond(),
    reading_pipe: false,
    idle: @async.Cond(),
    active: 0,
    closing: false,
    closed: false,
    jobs: Map([]),
    next_id: 0,
  }
}

///|
pub fn Runtime::reserve(
  self : Runtime,
  directory~ : Bool,
  bytes : Int32,
) -> Unit raise {
  if self.closing {
    raise Closed
  }
  if !reserve(self.pool, directory, bytes) {
    raise Overloaded
  }
}

///|
pub fn Runtime::release(
  self : Runtime,
  directory~ : Bool,
  bytes : Int32,
) -> Unit {
  if !self.closed {
    release(self.pool, directory, bytes)
  }
}

///|
async fn Runtime::wait(self : Runtime, job : Job) -> Unit {
  while !done(job) {
    if self.reading_pipe {
      self.notify.wait()
    } else {
      self.reading_pipe = true
      // A cancelled native read can interrupt the pipe wait. Keep the leader
      // flag balanced and broadcast so followers elect a new leader or observe
      // their completed jobs immediately without serializing on a mutex.
      defer {
        self.reading_pipe = false
        self.notify.broadcast()
      }
      if !done(job) {
        let mut acked = false
        defer (if !acked { wake_pipe(self.pool) })
        ignore(self.reader.read_exactly(1))
        acknowledge(self.pool)
        acked = true
      }
    }
  }
}

///|
async fn[T] Runtime::run(self : Runtime, job : Job, extract : (Job) -> T) -> T {
  if job_null(job) {
    raise Overloaded
  }
  let id = self.next_id
  self.next_id += 1
  self.jobs[id] = job
  self.active += 1
  defer {
    self.jobs.remove(id)
    job_free(job)
    self.active -= 1
    self.idle.broadcast()
  }
  // A completed job has already had its notification drained by wait.  Do
  // not wait for a second byte while translating FILE_CHANGED and other
  // completed-operation errors.
  errdefer (if !done(job) {
    cancel(job)
    @async.protect_from_cancel(() => self.wait(job))
  })
  self.wait(job)
  match code(job) {
    0 => extract(job)
    -3 => raise FileChanged
    -5 => raise Forbidden
    -6 => raise Missing
    -7 => raise Overloaded
    -9 => raise Closed
    -8 => raise Unsupported
    _ => raise Io
  }
}

///|
pub fn Runtime::stop(self : Runtime) -> Unit {
  self.closing = true
  for job in self.jobs.values() {
    cancel(job)
  }
}

///|
pub async fn Runtime::close(self : Runtime) -> Unit nocancel {
  if self.closed {
    return
  }
  self.closing = true
  for job in self.jobs.values() {
    cancel(job)
  }
  @async.protect_from_cancel(() => {
    while self.active > 0 {
      self.idle.wait()
    }
    if !self.closed {
      self.closed = true
      pool_free(self.pool)
      self.reader.close()
    }
  })
}

///|
pub struct File {
  runtime : Runtime
  handle : Handle
  kind : Int32
  size : Int64
  mtime : Int64
  mut closed : Bool
  mut closing : Bool
  mut active : Int32
  idle : @async.Cond
  priv jobs : Map[Int32, Job]
  mut next_id : Int32
}

///|
fn File::wrap(runtime : Runtime, handle : Handle) -> File {
  {
    runtime,
    handle,
    kind: file_kind(handle),
    size: file_size(handle),
    mtime: file_time(handle),
    closed: false,
    closing: false,
    active: 0,
    idle: @async.Cond(),
    jobs: Map([]),
    next_id: 0,
  }
}

///|
pub async fn Runtime::open_root(self : Runtime, path : String) -> File {
  if self.closing {
    raise Closed
  }
  if path.contains("\u0000") {
    raise Forbidden
  }
  let handle = self.run(
    submit(self.pool, 0, no_file(), @utf8.encode(path), 0L, 0, no_socket()),
    take_file,
  )
  File::wrap(self, handle)
}

///|
async fn[T] File::run(
  self : File,
  operation : Int32,
  path : String,
  offset : Int64,
  length : Int32,
  sock : @types.Fd,
  extract : (Job) -> T,
) -> T {
  if self.closing || self.runtime.closing {
    raise Closed
  }
  let job = submit(
    self.runtime.pool,
    operation,
    self.handle,
    @utf8.encode(path),
    offset,
    length,
    sock,
  )
  if job_null(job) {
    raise Overloaded
  }
  let id = self.next_id
  self.next_id += 1
  self.jobs[id] = job
  self.active += 1
  defer {
    self.jobs.remove(id)
    self.active -= 1
    self.idle.broadcast()
  }
  self.runtime.run(job, extract)
}

///|
pub async fn File::open(self : File, relative : String) -> File {
  if relative.contains("\u0000") ||
    relative.has_prefix("/") ||
    relative.has_prefix("\\") ||
    relative.contains(":") {
    raise Forbidden
  }
  for part in relative.split("/") {
    if part == ".." {
      raise Forbidden
    }
  }
  let handle = self.run(0, relative, 0L, 0, no_socket(), take_file)
  File::wrap(self.runtime, handle)
}

///|
pub async fn File::check(self : File) -> Unit {
  self.run(2, "", 0L, 0, no_socket(), _ => ())
}

///|
pub async fn File::read(self : File, offset : Int64, length : Int32) -> Bytes {
  self.run(1, "", offset, length, no_socket(), bytes)
}

///|
pub async fn File::names(self : File, budget : Int64) -> (Array[String], Int32) {
  if self.active > 0 {
    raise Busy
  }
  self.run(3, "", budget, 0, no_socket(), job => {
    let names = Array::makei(names_count(job), i => {
      @utf8.decode_lossy(name(job, i))
    })
    (names, take_directory_charge(job))
  })
}

///|
/// Enumerate a directory anchored under this root handle in a single worker job,
/// collecting entry metadata directly and validating symlinks/reparse points
/// against the root boundary.
pub async fn File::list_entries(
  self : File,
  relative : String,
  budget : Int64,
  show_dotfiles~ : Bool = true,
) -> (Array[DirEntry], Int32) {
  if relative.contains("\u0000") ||
    relative.has_prefix("/") ||
    relative.has_prefix("\\") ||
    relative.contains(":") {
    raise Forbidden
  }
  for part in relative.split("/") {
    if part == ".." {
      raise Forbidden
    }
  }
  self.run(
    5,
    relative,
    budget,
    if show_dotfiles {
      1
    } else {
      0
    },
    no_socket(),
    job => {
      let entries = Array::makei(names_count(job), i => {
        name: @utf8.decode_lossy(name(job, i)),
        kind: entry_kind(job, i),
        size: entry_size(job, i),
        mtime: entry_time(job, i),
      })
      (entries, take_directory_charge(job))
    },
  )
}

///|
/// None means the kernel path is unsupported before sending any of this chunk.
pub async fn File::send(
  self : File,
  socket : @types.Fd,
  offset : Int64,
  length : Int32,
) -> Int64? {
  Some(self.run(4, "", offset, length, socket, value)) catch {
    Unsupported => None
    e => raise e
  }
}

///|
pub async fn File::close(self : File) -> Unit nocancel {
  self.closing = true
  for job in self.jobs.values() {
    cancel(job)
  }
  @async.protect_from_cancel(() => {
    while self.active > 0 {
      self.idle.wait()
    }
    if !self.closed {
      self.closed = true
      file_free(self.handle)
    }
  })
}
