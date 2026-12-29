/* R-SAFE/R-N15: owned native jobs, rooted opens and stable file leases.
 * Workers never enter MoonBit, including reference counting. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <stdio.h>
#include <moonbit.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <mswsock.h>
#include <windows.h>
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "mswsock.lib")
typedef HANDLE hs_fd;
typedef SRWLOCK hs_mutex;
typedef CONDITION_VARIABLE hs_cond;
#define LOCK(m) AcquireSRWLockExclusive(m)
#define UNLOCK(m) ReleaseSRWLockExclusive(m)
#define WAKE(c) WakeConditionVariable(c)
#else
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <dirent.h>
#include <stdio.h>
#ifdef __linux__
#include <sys/syscall.h>
#include <linux/openat2.h>
#include <linux/io_uring.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#endif
typedef int hs_fd;
typedef pthread_mutex_t hs_mutex;
typedef pthread_cond_t hs_cond;
#define LOCK(m) pthread_mutex_lock(m)
#define UNLOCK(m) pthread_mutex_unlock(m)
#define WAKE(c) pthread_cond_signal(c)
#endif

typedef struct hs_file {
  hs_fd fd;
  int kind;
  int64_t size, seconds, nanos;
  uint64_t generation;
} hs_file;
typedef struct hs_job hs_job;
typedef struct hs_budget hs_budget;
typedef struct hs_pool {
  hs_mutex mutex;
  hs_cond cond;
  int stopping, count, capacity, worker_limit, active, connection_limit;
  uint64_t notifications;
  hs_fd notify;
  hs_fd notify_read;
  hs_budget *budget;
  struct hs_pool *budget_next;
  int64_t body_limit, directory_limit, body_owned, directory_owned;
  int backend;
} hs_pool;
struct hs_budget {
  hs_mutex mutex;
  hs_cond cond;
  int refs, stopping, queued, active, thread_count, connections;
  int64_t body, directory;
  uint64_t next_id, next_generation;
  hs_pool *pools;
  hs_job *head, *tail;
#ifdef _WIN32
  HANDLE threads[64];
#else
  pthread_t threads[64];
#endif
};
#ifdef _MSC_VER
__declspec(thread) static hs_budget *hs_owner_budget;
#else
static _Thread_local hs_budget *hs_owner_budget;
#endif
typedef struct hs_dir_entry {
  char *name;
  int kind;
  int64_t size;
  int64_t mtime;
} hs_dir_entry;
struct hs_job {
  hs_job *next;
  hs_pool *pool;
  hs_file *file, *result;
  char *path;
  unsigned char *data;
  hs_dir_entry *entries;
  int entries_count, entries_capacity, operation, done, cancelled, code, length;
  int64_t offset, value;
  hs_fd socket;
  int directory_charge;
  uint64_t id, generation;
#ifdef HS_IO_TESTING
  int test_delay_ms, test_error, test_short;
#endif
};
#ifdef HS_IO_TESTING
/* Test-only fault boundary in the real executor; copied into each accepted job
   on the owner before workers can observe it. Never compiled into products. */
static int hs_test_delay_ms, hs_test_error, hs_test_short;
#endif
MOONBIT_FFI_EXPORT int hs_io_reserve(hs_pool *p,int directory,int bytes);
MOONBIT_FFI_EXPORT void hs_io_release(hs_pool *p,int directory,int bytes);
MOONBIT_FFI_EXPORT void hs_io_pool_free(hs_pool *p);

static void hs_file_free(hs_file *f) {
  if (!f) return;
#ifdef _WIN32
  CloseHandle(f->fd);
#else
  close(f->fd);
#endif
  free(f);
}

/* The experimental Linux backend deliberately uses the stable io_uring
 * syscall ABI directly.  This keeps the default epoll/sendfile build free of
 * a liburing link dependency and lets capability probing fail cleanly under
 * older kernels or seccomp sandboxes. */
#ifdef __linux__
typedef struct hs_uring {
  int fd;
  void *sq_ring;
  void *cq_ring;
  struct io_uring_sqe *sqes;
  unsigned *sq_head, *sq_tail, *sq_mask, *sq_array;
  unsigned *cq_head, *cq_tail, *cq_mask;
  struct io_uring_cqe *cqes;
  size_t sq_ring_size, cq_ring_size, sqes_size;
} hs_uring;

static int hs_uring_open(hs_uring *u, unsigned entries) {
  memset(u, 0, sizeof(*u));
  u->fd = -1;
  struct io_uring_params p;
  memset(&p, 0, sizeof(p));
  int fd = (int)syscall(SYS_io_uring_setup, entries, &p);
  if (fd < 0) return -errno;
  /* The simple bridge uses the normal 64-byte SQE layout. */
  if (p.flags & IORING_SETUP_SQE128) { close(fd); return -ENOTSUP; }
  size_t sq_size = p.sq_off.array + p.sq_entries * sizeof(unsigned);
  size_t cq_size = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
  if (p.features & IORING_FEAT_SINGLE_MMAP && cq_size > sq_size) sq_size = cq_size;
  void *sq = mmap(NULL, sq_size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
                  fd, IORING_OFF_SQ_RING);
  if (sq == MAP_FAILED) { int e = errno; close(fd); return -e; }
  void *cq = (p.features & IORING_FEAT_SINGLE_MMAP)
    ? sq
    : mmap(NULL, cq_size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
           fd, IORING_OFF_CQ_RING);
  if (cq == MAP_FAILED) { int e = errno; munmap(sq, sq_size); close(fd); return -e; }
  size_t sqes_size = p.sq_entries * sizeof(struct io_uring_sqe);
  struct io_uring_sqe *sqes = mmap(NULL, sqes_size, PROT_READ | PROT_WRITE,
                                   MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQES);
  if (sqes == MAP_FAILED) {
    int e = errno;
    if (cq != sq) munmap(cq, cq_size);
    munmap(sq, sq_size);
    close(fd);
    return -e;
  }
  u->fd = fd; u->sq_ring = sq; u->cq_ring = cq; u->sqes = sqes;
  u->sq_ring_size = sq_size; u->cq_ring_size = cq_size; u->sqes_size = sqes_size;
  u->sq_head = (unsigned *)((char *)sq + p.sq_off.head);
  u->sq_tail = (unsigned *)((char *)sq + p.sq_off.tail);
  u->sq_mask = (unsigned *)((char *)sq + p.sq_off.ring_mask);
  u->sq_array = (unsigned *)((char *)sq + p.sq_off.array);
  u->cq_head = (unsigned *)((char *)cq + p.cq_off.head);
  u->cq_tail = (unsigned *)((char *)cq + p.cq_off.tail);
  u->cq_mask = (unsigned *)((char *)cq + p.cq_off.ring_mask);
  u->cqes = (struct io_uring_cqe *)((char *)cq + p.cq_off.cqes);
  return 0;
}

static void hs_uring_close(hs_uring *u) {
  if (u->fd < 0) return;
  munmap(u->sqes, u->sqes_size);
  if (u->cq_ring != u->sq_ring) munmap(u->cq_ring, u->cq_ring_size);
  munmap(u->sq_ring, u->sq_ring_size);
  close(u->fd);
  u->fd = -1;
}

static int hs_uring_io(hs_uring *u, uint8_t opcode, int fd, void *buffer,
                       unsigned length, uint64_t offset) {
  unsigned head = *u->sq_head;
  unsigned tail = *u->sq_tail;
  if (tail - head >= *u->sq_mask + 1) return -EBUSY;
  unsigned index = tail & *u->sq_mask;
  struct io_uring_sqe *sqe = &u->sqes[index];
  memset(sqe, 0, sizeof(*sqe));
  sqe->opcode = opcode;
  sqe->fd = fd;
  sqe->off = offset;
  sqe->addr = (uintptr_t)buffer;
  sqe->len = length;
  sqe->user_data = 1;
  u->sq_array[index] = index;
  __sync_synchronize();
  *u->sq_tail = tail + 1;
  int submitted;
  do {
    submitted = (int)syscall(SYS_io_uring_enter, u->fd, 1, 1, 0, NULL);
  } while (submitted < 0 && errno == EINTR);
  if (submitted < 0) return -errno;
  unsigned cq_head = *u->cq_head;
  unsigned cq_tail = *u->cq_tail;
  while (cq_head == cq_tail) {
    int ret = (int)syscall(SYS_io_uring_enter, u->fd, 0, 1, 0, NULL);
    if (ret < 0 && errno != EINTR) return -errno;
    cq_tail = *u->cq_tail;
  }
  __sync_synchronize();
  struct io_uring_cqe cqe = u->cqes[cq_head & *u->cq_mask];
  *u->cq_head = cq_head + 1;
  return cqe.res;
}

static int hs_uring_read(int fd, void *buffer, unsigned length, uint64_t offset) {
  hs_uring u;
  int code = hs_uring_open(&u, 2);
  if (code) return code;
  int result = hs_uring_io(&u, IORING_OP_READ, fd, buffer, length, offset);
  hs_uring_close(&u);
  return result;
}

static int hs_uring_probe_opcode(int ring, unsigned opcode) {
  const unsigned count = 256;
  size_t size = sizeof(struct io_uring_probe) + count * sizeof(struct io_uring_probe_op);
  struct io_uring_probe *probe = calloc(1, size);
  if (!probe) return 0;
  /* ops_len is an 8-bit field populated by REGISTER_PROBE.  Do not write
     the request count here: 256 would wrap to zero on older kernels. */
  int result = (int)syscall(SYS_io_uring_register, ring, IORING_REGISTER_PROBE,
                            probe, count);
  int supported = 0;
  if (result >= 0 && opcode < probe->ops_len)
    supported = (probe->ops[opcode].flags & IO_URING_OP_SUPPORTED) != 0;
  free(probe);
  return supported;
}
#endif

MOONBIT_FFI_EXPORT uint32_t hs_io_uring_capabilities(void);

MOONBIT_FFI_EXPORT int hs_io_uring_available(void) {
#ifdef __linux__
  return (hs_io_uring_capabilities() & 3u) == 3u;
#else
  return 0;
#endif
}

MOONBIT_FFI_EXPORT uint32_t hs_io_uring_capabilities(void) {
#ifdef __linux__
  hs_uring u;
  if (hs_uring_open(&u, 2)) return 0;
  uint32_t caps = 1u; /* setup */
  if (hs_uring_probe_opcode(u.fd, IORING_OP_READ)) caps |= 1u << 1;
  if (hs_uring_probe_opcode(u.fd, IORING_OP_SEND)) caps |= 1u << 2;
  if (hs_uring_probe_opcode(u.fd, IORING_OP_ASYNC_CANCEL)) caps |= 1u << 3;
  hs_uring_close(&u);
  return caps;
#else
  return 0;
#endif
}

MOONBIT_FFI_EXPORT int hs_io_backend_supported(int backend) {
  switch (backend) {
    case 0: return 1; /* platform */
    case 1: return hs_io_uring_available();
#ifdef __linux__
    case 2: return 1; /* epoll is the stable Linux selection */
#else
    case 2: return 0;
#endif
#ifdef __APPLE__
    case 3: return 1;
#else
    case 3: return 0;
#endif
#ifdef _WIN32
    case 4: return 1;
#else
    case 4: return 0;
#endif
    default: return 0;
  }
}

#ifdef _WIN32
static wchar_t *hs_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (!n) return NULL;
  wchar_t *w = calloc((size_t)n, sizeof(wchar_t));
  if (w) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n);
  return w;
}
static wchar_t *hs_final_path(HANDLE f) {
  DWORD n = GetFinalPathNameByHandleW(f, NULL, 0, FILE_NAME_NORMALIZED);
  if (!n) return NULL;
  wchar_t *p = calloc((size_t)n + 1, sizeof(wchar_t));
  if (!p) return NULL;
  if (!GetFinalPathNameByHandleW(f, p, n + 1, FILE_NAME_NORMALIZED)) { free(p); return NULL; }
  return p;
}
static int hs_beneath(hs_file *root, hs_file *f) {
  wchar_t *r = hs_final_path(root->fd), *p = hs_final_path(f->fd);
  int ok = 0;
  if (r && p) {
    size_t n = wcslen(r);
    while (n > 4 && (r[n-1] == L'\\' || r[n-1] == L'/')) n--;
    ok = _wcsnicmp(r, p, n) == 0 && (p[n] == 0 || p[n] == L'\\' || p[n] == L'/');
    if (ok) {
      /* A textual prefix alone is insufficient for case-sensitive directories
         and a root component exchanged concurrently with resolution. */
      wchar_t saved=p[n];p[n]=0;
      HANDLE parent=CreateFileW(p,FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,NULL,OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,NULL);
      p[n]=saved;
      BY_HANDLE_FILE_INFORMATION a,b;
      ok=parent!=INVALID_HANDLE_VALUE && GetFileInformationByHandle(parent,&a) &&
        GetFileInformationByHandle(root->fd,&b) && a.dwVolumeSerialNumber==b.dwVolumeSerialNumber &&
        a.nFileIndexHigh==b.nFileIndexHigh && a.nFileIndexLow==b.nFileIndexLow;
      if(parent!=INVALID_HANDLE_VALUE)CloseHandle(parent);
    }
  }
  free(r); free(p); return ok;
}
static int hs_stat(hs_file *f, int save) {
  BY_HANDLE_FILE_INFORMATION s;
  if (!GetFileInformationByHandle(f->fd, &s)) return -4;
  int64_t size = ((int64_t)s.nFileSizeHigh << 32) | s.nFileSizeLow;
  uint64_t ticks = ((uint64_t)s.ftLastWriteTime.dwHighDateTime << 32) | s.ftLastWriteTime.dwLowDateTime;
  int64_t sec = (int64_t)(ticks / 10000000) - 11644473600LL;
  int64_t ns = (int64_t)(ticks % 10000000) * 100;
  if (save) { f->size = size; f->seconds = sec; f->nanos = ns; f->kind = (s.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) ? 2 : 1; return 0; }
  return size == f->size && sec == f->seconds && ns == f->nanos ? 0 : -3;
}
#else
static int hs_fd_path(int fd, char *buf) {
#ifdef __APPLE__
  return fcntl(fd, F_GETPATH, buf) == 0;
#else
  char link[64]; snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
  ssize_t n = readlink(link, buf, PATH_MAX - 1);
  if (n < 0) return 0;
  buf[n] = 0; return 1;
#endif
}
static int hs_beneath(hs_file *root, hs_file *f) {
  char r[PATH_MAX], p[PATH_MAX];
  if (!hs_fd_path(root->fd, r) || !hs_fd_path(f->fd, p)) return 0;
  size_t n = strlen(r);
  while (n > 1 && r[n-1] == '/') n--;
  return strncmp(r,p,n) == 0 && (n == 1 || p[n] == 0 || p[n] == '/');
}
static int hs_stat(hs_file *f, int save) {
  struct stat s;
  if (fstat(f->fd, &s)) return -4;
#ifdef __APPLE__
  int64_t sec = s.st_mtimespec.tv_sec, ns = s.st_mtimespec.tv_nsec;
#else
  int64_t sec = s.st_mtim.tv_sec, ns = s.st_mtim.tv_nsec;
#endif
  if (save) { f->size = s.st_size; f->seconds = sec; f->nanos = ns; f->kind = S_ISDIR(s.st_mode) ? 2 : S_ISREG(s.st_mode) ? 1 : 0; return 0; }
  return s.st_size == f->size && sec == f->seconds && ns == f->nanos ? 0 : -3;
}
#endif

#ifndef _WIN32
/* Portable openat2 fallback: never follow an unchecked component. Symlinks
   expand back into the bounded component queue and cannot pop above root. */
static int hs_open_components(hs_file *root,const char *relative) {
  char todo[PATH_MAX], link[PATH_MAX], next[PATH_MAX], root_path[PATH_MAX];
  int dirs[256], depth=0, links=0, result=-1;
  if(strlen(relative)>=sizeof(todo)){errno=ENAMETOOLONG;return -1;}
  strcpy(todo,relative[0]?relative:".");dirs[0]=root->fd;
  while(todo[0]) {
    char *rest=strchr(todo,'/');
    if(rest){*rest++=0;while(*rest=='/')rest++;} else rest=todo+strlen(todo);
    if(!strcmp(todo,".")) {memmove(todo,rest,strlen(rest)+1);continue;}
    if(!strcmp(todo,"..")) {
      if(depth==0){errno=EPERM;goto done;}
      close(dirs[depth--]);memmove(todo,rest,strlen(rest)+1);continue;
    }
    struct stat s;
    if(fstatat(dirs[depth],todo,&s,AT_SYMLINK_NOFOLLOW))goto done;
    if(S_ISLNK(s.st_mode)) {
      if(++links>40){errno=ELOOP;goto done;}
      ssize_t n=readlinkat(dirs[depth],todo,link,sizeof(link)-1);
      if(n<0)goto done;
      if(n==(ssize_t)sizeof(link)-1){errno=ENAMETOOLONG;goto done;}
      link[n]=0;
      char *target=link;
      if(link[0]=='/') {
        if(!hs_fd_path(root->fd,root_path)){errno=EPERM;goto done;}
        size_t base=strlen(root_path);
        while(base>1 && root_path[base-1]=='/')base--;
        if(strncmp(link,root_path,base) || (base>1 && link[base] && link[base]!='/')){errno=EPERM;goto done;}
        target=link+base;while(*target=='/')target++;
        while(depth>0)close(dirs[depth--]);
      }
      int count=snprintf(next,sizeof(next),"%s%s%s",target,*rest?"/":"",rest);
      if(count<0 || count>=(int)sizeof(next)){errno=ENAMETOOLONG;goto done;}
      strcpy(todo,next);continue;
    }
    int fd=openat(dirs[depth],todo,O_RDONLY|O_CLOEXEC|O_NONBLOCK|O_NOFOLLOW|(*rest?O_DIRECTORY:0));
    if(fd<0)goto done;
    if(!*rest){result=fd;goto done;}
    if(depth==255){close(fd);errno=ELOOP;goto done;}
    dirs[++depth]=fd;memmove(todo,rest,strlen(rest)+1);
  }
  result=openat(dirs[depth],".",O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW);
done:;
  int error=errno;
  while(depth>0)close(dirs[depth--]);
  errno=error;return result;
}
#endif

static int hs_open_at(hs_file *root, const char *path, hs_file **out) {
  hs_file *f = calloc(1, sizeof(*f));
  if (!f) return -7;
#ifdef _WIN32
  wchar_t *name = hs_wide(path), *base = NULL, *joined = NULL;
  if (!name) { free(f); return -5; }
  /* Extended Windows paths do not normalize forward or repeated separators. */
  size_t dst = 0;
  for (size_t src = 0; name[src]; src++) {
    wchar_t c = name[src] == L'/' ? L'\\' : name[src];
    if (root && c == L'\\' && dst && name[dst-1] == L'\\') continue;
    name[dst++] = c;
  }
  name[dst] = 0;
  if (root) {
    base = hs_final_path(root->fd);
    if (base) {
      size_t n = wcslen(base) + wcslen(name) + 2;
      joined = calloc(n, sizeof(wchar_t));
      if (joined) {
        size_t base_len=wcslen(base), name_len=wcslen(name);
        memcpy(joined,base,base_len*sizeof(wchar_t));
        if(name_len) {joined[base_len++]=L'\\';memcpy(joined+base_len,name,(name_len+1)*sizeof(wchar_t));}
        size_t used=wcslen(joined);
        while(used>7 && (joined[used-1]==L'/' || joined[used-1]==L'\\')) joined[--used]=0;
      }
    }
    if (!joined) { free(name); free(base); free(f); return -5; }
  }
  f->fd = CreateFileW(joined ? joined : name, GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
      FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, NULL);
  DWORD err = GetLastError();
  free(name); free(base); free(joined);
  if (f->fd == INVALID_HANDLE_VALUE) {
    free(f);
    return err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND || err == ERROR_DIRECTORY ? -6 : err == ERROR_ACCESS_DENIED || err == ERROR_CANT_RESOLVE_FILENAME ? -5 : -4;
  }
#else
  f->fd = -1;
  if (root) {
#ifdef __linux__
    struct open_how how = {0};
    how.flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK;
    how.resolve = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS;
    f->fd = (int)syscall(SYS_openat2, root->fd, path[0] ? path : ".", &how, sizeof(how));
    /* Absolute in-root symlinks are supported by opening then validating the
       final handle. No data or metadata is exposed before that validation. */
    if (f->fd < 0 && (errno == ENOSYS || errno == EINVAL || errno == EXDEV))
#endif
      f->fd = hs_open_components(root, path);
  } else f->fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_DIRECTORY);
  if (f->fd < 0) {
    int e = errno; free(f);
    return e == ENOENT || e == ENOTDIR ? -6 : e == EACCES || e == EPERM || e == ELOOP || e == EXDEV ? -5 : -4;
  }
#endif
  if (root && !hs_beneath(root, f)) { hs_file_free(f); return -5; }
  int code = hs_stat(f, 1);
  if (code || !f->kind || (!root && f->kind != 2)) { hs_file_free(f); return code ? code : -5; }
  *out = f; return 0;
}

static int hs_open(hs_job *j) {
  return hs_open_at(j->file, j->path, &j->result);
}

static int hs_read(hs_job *j) {
  int code = hs_stat(j->file, 0);
  if (code) return code;
  if (j->offset < 0 || j->length < 0 || j->offset > j->file->size || j->length > j->file->size - j->offset) return -3;
  if (j->length == 0) {
    j->value = 0;
    return 0;
  }
  j->data = malloc((size_t)j->length + 1);
  if (!j->data) return -7;
  int n = 0;
  while (n < j->length) {
    LOCK(&j->pool->mutex);int cancelled=j->cancelled;UNLOCK(&j->pool->mutex);
    if(cancelled)return -9;
    int request=j->length-n;
#ifdef HS_IO_TESTING
    if(j->test_short>0 && request>j->test_short)request=j->test_short;
#endif
#ifdef _WIN32
    OVERLAPPED ov = {0};
    int64_t pos = j->offset + n;
    ov.Offset = (DWORD)pos; ov.OffsetHigh = (DWORD)((uint64_t)pos >> 32);
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return -4;
    DWORD got = 0;
    BOOL ok = ReadFile(j->file->fd, j->data+n, request, &got, &ov);
    if (!ok && GetLastError() == ERROR_IO_PENDING) {
      while(WaitForSingleObject(ov.hEvent,10)==WAIT_TIMEOUT) {
        LOCK(&j->pool->mutex);cancelled=j->cancelled;UNLOCK(&j->pool->mutex);
        if(cancelled)CancelIoEx(j->file->fd,&ov);
      }
      ok=GetOverlappedResult(j->file->fd,&ov,&got,TRUE);
    }
    CloseHandle(ov.hEvent);
    if (!ok) return -4;
    int count = (int)got;
#else
#ifdef __linux__
    if (j->pool->backend == 1) {
      int count = hs_uring_read(j->file->fd, j->data + n, (unsigned)request,
                                (uint64_t)(j->offset + n));
      if (count < 0) {
        if (count == -EINTR) continue;
        if (count == -ECANCELED) return -9;
        return -4;
      }
      if (!count) return -3;
      n += count;
      continue;
    }
#endif
    ssize_t count = pread(j->file->fd, j->data+n, (size_t)request, (off_t)(j->offset+n));
    if (count < 0 && errno == EINTR) continue;
    if (count < 0) return -4;
#endif
    if (!count) return -3;
    n += (int)count;
  }
  j->value = n;
  return hs_stat(j->file, 0);
}

static int hs_add_entry(hs_job *j, const char *name, int kind, int64_t size, int64_t mtime, int64_t *used) {
  if (!strcmp(name,".") || !strcmp(name,"..")) return 0;
  size_t n = strlen(name) + 1;
  *used += (int64_t)n + 64;
  if (*used > j->offset || j->entries_count == INT_MAX) return -7;
  /* Covers native names, UTF-16 decoding, entry/map/sort storage and row text. */
  /* UTF-16 names, sort/maps, escaped UTF-16 + UTF-8 HTML row coexist. */
  int64_t charge=(int64_t)n*32+2048;
  if(charge>INT_MAX-j->directory_charge || !hs_io_reserve(j->pool,1,(int)charge)) return -7;
  j->directory_charge+=(int)charge;
  if (j->entries_count == j->entries_capacity) {
    int capacity = j->entries_capacity ? j->entries_capacity * 2 : 64;
    if (capacity < j->entries_capacity) return -7;
    hs_dir_entry *entries = realloc(j->entries, (size_t)capacity*sizeof(hs_dir_entry));
    if (!entries) return -7;
    j->entries = entries; j->entries_capacity = capacity;
  }
  char *copy = malloc(n);
  if (!copy) return -7;
  memcpy(copy,name,n);
  hs_dir_entry *slot = &j->entries[j->entries_count++];
  slot->name = copy;
  slot->kind = kind;
  slot->size = size;
  slot->mtime = mtime;
  return 0;
}
static int hs_add_name(hs_job *j, const char *name, int64_t *used) {
  return hs_add_entry(j, name, 0, 0, 0, used);
}
static char *hs_join_rel(const char *base, const char *name) {
  size_t blen = strlen(base), nlen = strlen(name);
  while (blen > 0 && (base[blen - 1] == '/' || base[blen - 1] == '\\')) blen--;
  size_t total = (blen ? blen + 1 : 0) + nlen + 1;
  char *out = malloc(total);
  if (!out) return NULL;
  if (blen) {
    memcpy(out, base, blen);
    out[blen] = '/';
    memcpy(out + blen + 1, name, nlen + 1);
  } else {
    memcpy(out, name, nlen + 1);
  }
  return out;
}
static int hs_list_entries(hs_job *j) {
  hs_file *root = j->file;
  if (!root || root->kind != 2) return -6;
  hs_file *dir = NULL;
  int open_code = hs_open_at(root, j->path, &dir);
  if (open_code) return open_code;
  if (dir->kind != 2) { hs_file_free(dir); return -6; }
  if (!hs_io_reserve(j->pool, 1, 65536)) { hs_file_free(dir); return -7; }
  j->directory_charge += 65536;
  int show_dotfiles = j->length != 0;
  int64_t used = 0;
#ifdef _WIN32
  unsigned char *buffer = malloc(65536);
  if (!buffer) { hs_file_free(dir); return -7; }
  int first = 1, result = 0;
  for (;;) {
    LOCK(&j->pool->mutex); int cancelled = j->cancelled; UNLOCK(&j->pool->mutex);
    if (cancelled) { result = -9; break; }
    FILE_INFO_BY_HANDLE_CLASS cls = first ? FileIdBothDirectoryRestartInfo : FileIdBothDirectoryInfo;
    first = 0;
    if (!GetFileInformationByHandleEx(dir->fd, cls, buffer, 65536)) {
      result = GetLastError() == ERROR_NO_MORE_FILES ? 0 : -4;
      break;
    }
    FILE_ID_BOTH_DIR_INFO *entry = (FILE_ID_BOTH_DIR_INFO *)buffer;
    for (;;) {
      int wlen = (int)(entry->FileNameLength / sizeof(WCHAR));
      if (wlen > 0) {
        int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, entry->FileName, wlen, NULL, 0, NULL, NULL);
        char *name = bytes > 0 ? malloc((size_t)bytes + 1) : NULL;
        if (!name) { result = bytes > 0 ? -7 : -4; break; }
        WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, entry->FileName, wlen, name, bytes, NULL, NULL);
        name[bytes] = 0;
        if (strcmp(name, ".") != 0 && strcmp(name, "..") != 0 &&
            (show_dotfiles || name[0] != '.')) {
          int kind = 0;
          int64_t size = 0, mtime = 0;
          int skip = 0;
          if (entry->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
            char *child_rel = hs_join_rel(j->path, name);
            if (!child_rel) { free(name); result = -7; break; }
            hs_file *child = NULL;
            int c = hs_open_at(root, child_rel, &child);
            free(child_rel);
            if (c == -6) {
              skip = 1;
            } else if (c != 0) {
              free(name); result = c; break;
            } else {
              kind = child->kind;
              size = (kind == 2) ? 0 : child->size;
              mtime = child->seconds;
              hs_file_free(child);
            }
          } else {
            kind = (entry->FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ? 2 : 1;
            size = (kind == 2) ? 0 : (int64_t)entry->EndOfFile.QuadPart;
            uint64_t ticks = (uint64_t)entry->LastWriteTime.QuadPart;
            mtime = (int64_t)(ticks / 10000000ULL) - 11644473600LL;
          }
          if (!skip) {
            result = hs_add_entry(j, name, kind, size, mtime, &used);
          }
        }
        free(name);
        if (result) break;
      }
      if (!entry->NextEntryOffset) break;
      entry = (FILE_ID_BOTH_DIR_INFO *)((unsigned char *)entry + entry->NextEntryOffset);
    }
    if (result) break;
  }
  free(buffer);
  hs_file_free(dir);
  return result;
#else
  int fd = openat(dir->fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY);
  if (fd < 0) { hs_file_free(dir); return -4; }
  DIR *d = fdopendir(fd);
  if (!d) { close(fd); hs_file_free(dir); return -4; }
  int result = 0;
  struct dirent *e;
  errno = 0;
  while ((e = readdir(d))) {
    LOCK(&j->pool->mutex); int cancelled = j->cancelled; UNLOCK(&j->pool->mutex);
    if (cancelled) { result = -9; break; }
    const char *name = e->d_name;
    if (!strcmp(name, ".") || !strcmp(name, "..")) { errno = 0; continue; }
    if (!show_dotfiles && name[0] == '.') { errno = 0; continue; }
    struct stat st;
    if (fstatat(dir->fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
      int err = errno;
      if (err == ENOENT || err == ENOTDIR) { errno = 0; continue; }
      result = (err == EACCES || err == EPERM) ? -5 : -4;
      break;
    }
    int kind = 0;
    int64_t size = 0, mtime = 0;
    if (S_ISLNK(st.st_mode)) {
      char *child_rel = hs_join_rel(j->path, name);
      if (!child_rel) { result = -7; break; }
      hs_file *child = NULL;
      int c = hs_open_at(root, child_rel, &child);
      free(child_rel);
      if (c == -6) { errno = 0; continue; }
      if (c != 0) { result = c; break; }
      kind = child->kind;
      size = (kind == 2) ? 0 : child->size;
      mtime = child->seconds;
      hs_file_free(child);
    } else {
      kind = S_ISDIR(st.st_mode) ? 2 : S_ISREG(st.st_mode) ? 1 : 0;
      if (!kind) { result = -5; break; }
      size = (kind == 2) ? 0 : (int64_t)st.st_size;
#ifdef __APPLE__
      mtime = st.st_mtimespec.tv_sec;
#else
      mtime = st.st_mtim.tv_sec;
#endif
    }
    if ((result = hs_add_entry(j, name, kind, size, mtime, &used))) break;
    errno = 0;
  }
  if (!result && errno) result = -4;
  closedir(d);
  hs_file_free(dir);
  return result;
#endif
}
static int hs_list(hs_job *j) {
  int64_t used = 0;
  if (j->file->kind != 2) return -6;
  if(!hs_io_reserve(j->pool,1,65536))return -7;
  j->directory_charge+=65536;
#ifdef _WIN32
  /* Enumeration is bound to the open directory, not a path reopened by FindFirstFile. */
  unsigned char *buffer = malloc(65536);
  if (!buffer) return -7;
  int first = 1, result = 0;
  for (;;) {
    FILE_INFO_BY_HANDLE_CLASS cls = first ? FileIdBothDirectoryRestartInfo : FileIdBothDirectoryInfo;
    first = 0;
    if (!GetFileInformationByHandleEx(j->file->fd, cls, buffer, 65536)) {
      result = GetLastError() == ERROR_NO_MORE_FILES ? 0 : -4; break;
    }
    FILE_ID_BOTH_DIR_INFO *entry = (FILE_ID_BOTH_DIR_INFO*)buffer;
    for (;;) {
      int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, entry->FileName, entry->FileNameLength/2, NULL, 0, NULL, NULL);
      char *name = malloc((size_t)bytes+1);
      if (!name || !bytes) { free(name); result=-4; break; }
      WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, entry->FileName, entry->FileNameLength/2, name, bytes, NULL, NULL);
      name[bytes]=0; result=hs_add_name(j,name,&used); free(name);
      if (result || !entry->NextEntryOffset) break;
      entry=(FILE_ID_BOTH_DIR_INFO*)((unsigned char*)entry+entry->NextEntryOffset);
    }
    if (result) break;
  }
  free(buffer); return result;
#else
  int fd = openat(j->file->fd, ".", O_RDONLY|O_CLOEXEC|O_DIRECTORY);
  if (fd < 0) return -4;
  DIR *d = fdopendir(fd);
  if (!d) {close(fd); return -4;}
  int result=0; struct dirent *e;
  errno=0;
  while ((e=readdir(d))) { if ((result=hs_add_name(j,e->d_name,&used))) break; errno=0; }
  if (!result && errno) result=-4;
  closedir(d); return result;
#endif
}

#ifdef _WIN32
static volatile LONG hs_win_transmit_active = 0;
#endif

static int hs_send(hs_job *j) {
  int code=hs_stat(j->file,0);
  if (code) return code;
  if (j->offset < 0 || j->length < 0 || j->offset > j->file->size || j->length > j->file->size-j->offset) return -3;
  /* TransmitFile length zero means "whole file", not an empty region. */
  if (!j->length) { j->value=0;return 0; }
#ifdef _WIN32
  /* Windows client/workstation editions limit concurrent TransmitFile
     operations to 2; fall back cleanly to bounded File::read when both
     kernel slots are occupied so slow clients cannot starve peers. */
  if (InterlockedIncrement(&hs_win_transmit_active) > 2) {
    InterlockedDecrement(&hs_win_transmit_active);
    return -8;
  }
  OVERLAPPED ov={0}; ov.Offset=(DWORD)j->offset; ov.OffsetHigh=(DWORD)((uint64_t)j->offset>>32);
  HANDLE event=CreateEventW(NULL,TRUE,FALSE,NULL);
  if (!event) { InterlockedDecrement(&hs_win_transmit_active); return -4; }
  ov.hEvent=(HANDLE)((uintptr_t)event|1);
  BOOL ok=TransmitFile((SOCKET)j->socket,j->file->fd,(DWORD)j->length,0,&ov,NULL,0);
  DWORD sent=0;
  if (!ok && WSAGetLastError()==WSA_IO_PENDING) {
    for (;;) {
      DWORD wait=WaitForSingleObject(event,10);
      LOCK(&j->pool->mutex); int cancelled=j->cancelled; UNLOCK(&j->pool->mutex);
      if (cancelled) CancelIoEx((HANDLE)j->socket,&ov);
      if (wait==WAIT_OBJECT_0) break;
    }
    ok=GetOverlappedResult((HANDLE)j->socket,&ov,&sent,TRUE);
  } else if (ok) GetOverlappedResult((HANDLE)j->socket,&ov,&sent,TRUE);
  CloseHandle(event);
  InterlockedDecrement(&hs_win_transmit_active);
  if (!ok) return -4;
  j->value=sent ? sent : j->length;
#elif defined(__linux__)
  /* io_uring currently uses the bounded read path.  Returning unsupported
     here makes the MoonBit owner switch to File::read without ever labelling a
     normal send as zero-copy; the file reads themselves use IORING_OP_READ. */
  if (j->pool->backend == 1) return -8;
  off_t off=(off_t)j->offset;
  ssize_t n=sendfile((int)j->socket,j->file->fd,&off,(size_t)j->length);
  if (n<0) {if (errno==EAGAIN || errno==EINTR) {j->value=0; return 0;} return errno==EINVAL || errno==ENOSYS || errno==EOPNOTSUPP ? -8 : -4;}
  j->value=n;
#elif defined(__APPLE__)
  off_t count=j->length;
  int ret=sendfile(j->file->fd,(int)j->socket,(off_t)j->offset,&count,NULL,0);
  j->value=count;
  if (ret<0 && !count && errno!=EAGAIN && errno!=EINTR) return errno==EINVAL || errno==ENOTSUP ? -8 : -4;
#else
  return -8;
#endif
  if (!j->value && j->length && hs_stat(j->file,0)) return -3;
  return hs_stat(j->file,0);
}

static void hs_write_notification(hs_pool *p) {
  unsigned char byte=1;
#ifdef _WIN32
  /* Non-overlapped anonymous pipe; at most one byte is in flight until ack. */
  DWORD wrote=0;
  WriteFile(p->notify,&byte,1,&wrote,NULL);
#else
  ssize_t n; do {n=write(p->notify,&byte,1);} while(n<0 && errno==EINTR);
#endif
}
static void hs_notify(hs_pool *p) {
  LOCK(&p->mutex);
  int signal = p->notifications++ == 0;
  UNLOCK(&p->mutex);
  if (signal) hs_write_notification(p);
}
static void hs_wait(hs_cond *cond, hs_mutex *mutex) {
#ifdef _WIN32
  SleepConditionVariableSRW(cond,mutex,INFINITE,0);
#else
  pthread_cond_wait(cond,mutex);
#endif
}
static void hs_wake_all(hs_cond *cond) {
#ifdef _WIN32
  WakeAllConditionVariable(cond);
#else
  pthread_cond_broadcast(cond);
#endif
}
static int hs_worker_limit(hs_budget *b) {
  int limit=64;
  for(hs_pool *p=b->pools;p;p=p->budget_next)
    if(p->worker_limit<limit)limit=p->worker_limit;
  return limit;
}
#ifdef _WIN32
static DWORD WINAPI hs_worker(void *arg) {
#else
static void *hs_worker(void *arg) {
#endif
  hs_budget *b=arg;
  for (;;) {
    LOCK(&b->mutex);
    while ((!b->head || b->active>=hs_worker_limit(b)) && !b->stopping)
      hs_wait(&b->cond,&b->mutex);
    if (!b->head && b->stopping) {UNLOCK(&b->mutex);break;}
    hs_job *j=b->head; hs_pool *p=j->pool;
    b->head=j->next;if(!b->head)b->tail=NULL;
    b->queued--;p->count--;b->active++;p->active++;
    UNLOCK(&b->mutex);
#ifdef HS_IO_TESTING
    if(j->test_delay_ms) {
#ifdef _WIN32
      Sleep(j->test_delay_ms);
#else
      usleep((useconds_t)j->test_delay_ms*1000);
#endif
    }
#endif
    LOCK(&p->mutex);int cancelled=j->cancelled;UNLOCK(&p->mutex);
    int code=-9;
    if(!cancelled) {
#ifdef HS_IO_TESTING
      if(j->test_error)code=j->test_error;else
#endif
      switch(j->operation) {
        case 0:code=hs_open(j);break;
        case 1:code=hs_read(j);break;
        case 2:code=hs_stat(j->file,0);break;
        case 3:code=hs_list(j);break;
        case 4:code=hs_send(j);break;
        case 5:code=hs_list_entries(j);break;
      }
    }
    LOCK(&p->mutex);
    if(j->result)j->result->generation=j->id;
    j->code=j->cancelled?-9:code;j->done=1;
    UNLOCK(&p->mutex);
    /* Do not touch j after publishing done; the owner may already free it.
       p remains alive until its active count reaches zero after notification. */
    hs_notify(p);
    LOCK(&b->mutex);p->active--;b->active--;hs_wake_all(&b->cond);UNLOCK(&b->mutex);
  }
  return 0;
}
static int hs_create_notify_pipe(hs_fd *read_end, hs_fd *write_end) {
#ifdef _WIN32
  HANDLE rh = INVALID_HANDLE_VALUE, wh = INVALID_HANDLE_VALUE;
  if (!CreatePipe(&rh, &wh, NULL, 0)) return 0;
  *read_end = rh;
  *write_end = wh;
  return 1;
#else
  int fds[2];
  if (pipe(fds) != 0) return 0;
  if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 ||
      fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0) {
    close(fds[0]);
    close(fds[1]);
    return 0;
  }
  int flags = fcntl(fds[0], F_GETFL, 0);
  if (flags < 0 || fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) != 0) {
    close(fds[0]);
    close(fds[1]);
    return 0;
  }
  *read_end = fds[0];
  *write_end = fds[1];
  return 1;
#endif
}

static void hs_close_fd(hs_fd *fd) {
#ifdef _WIN32
  if (*fd && *fd != INVALID_HANDLE_VALUE) {
    CloseHandle(*fd);
    *fd = INVALID_HANDLE_VALUE;
  }
#else
  if (*fd >= 0) {
    close(*fd);
    *fd = -1;
  }
#endif
}

MOONBIT_FFI_EXPORT hs_pool *hs_io_pool_new(int count,int capacity,int body_limit,int directory_limit,int backend) {
  if(count<1 || count>64 || capacity<1)return NULL;
  if(!hs_io_backend_supported(backend))return NULL;
  hs_pool *p=calloc(1,sizeof(*p));if(!p)return NULL;
#ifdef _WIN32
  p->notify=INVALID_HANDLE_VALUE;
  p->notify_read=INVALID_HANDLE_VALUE;
  InitializeSRWLock(&p->mutex);
#else
  p->notify=-1;
  p->notify_read=-1;
  pthread_mutex_init(&p->mutex,NULL);
#endif
  if(!hs_create_notify_pipe(&p->notify_read,&p->notify)) {
#ifndef _WIN32
    pthread_mutex_destroy(&p->mutex);
#endif
    free(p);return NULL;
  }
  hs_budget *b=hs_owner_budget;
  if(!b) {
    b=calloc(1,sizeof(*b));
    if(!b) {
      hs_close_fd(&p->notify);
      hs_close_fd(&p->notify_read);
#ifndef _WIN32
      pthread_mutex_destroy(&p->mutex);
#endif
      free(p);return NULL;
    }
#ifdef _WIN32
    InitializeSRWLock(&b->mutex);InitializeConditionVariable(&b->cond);
#else
    pthread_mutex_init(&b->mutex,NULL);pthread_cond_init(&b->cond,NULL);
#endif
    hs_owner_budget=b;
  }
  p->budget=b;p->capacity=capacity;p->worker_limit=count;
  p->body_limit=body_limit;p->directory_limit=directory_limit;p->connection_limit=1024;p->backend=backend;
  LOCK(&b->mutex);
  p->budget_next=b->pools;b->pools=p;b->refs++;
  /* One executor per owner; capacity never scales with instance count.
     Workers above the minimum live limit remain asleep for later reuse. */
  while(b->thread_count<count) {
    int i=b->thread_count;
#ifdef _WIN32
    b->threads[i]=CreateThread(NULL,0,hs_worker,b,0,NULL);
    if(!b->threads[i])break;
#else
    if(pthread_create(&b->threads[i],NULL,hs_worker,b))break;
#endif
    b->thread_count++;
  }
  int ok=b->thread_count>=count;
  UNLOCK(&b->mutex);
  if(!ok){hs_io_pool_free(p);return NULL;}
  return p;
}
MOONBIT_FFI_EXPORT hs_fd hs_io_pool_read_fd(hs_pool *p) {
  hs_fd fd = p->notify_read;
#ifdef _WIN32
  p->notify_read = INVALID_HANDLE_VALUE;
#else
  p->notify_read = -1;
#endif
  return fd;
}
MOONBIT_FFI_EXPORT void hs_io_pool_free(hs_pool *p) {
  if(!p)return;
  hs_budget *b=p->budget;
  LOCK(&b->mutex);p->stopping=1;
  while(p->count || p->active)hs_wait(&b->cond,&b->mutex);
  b->body-=p->body_owned;b->directory-=p->directory_owned;
  hs_pool **entry=&b->pools;
  while(*entry && *entry!=p)entry=&(*entry)->budget_next;
  if(*entry)*entry=p->budget_next;
  int last=--b->refs==0;
  if(last)b->stopping=1;
  hs_wake_all(&b->cond);UNLOCK(&b->mutex);
  if(last) {
    for(int i=0;i<b->thread_count;i++) {
#ifdef _WIN32
      WaitForSingleObject(b->threads[i],INFINITE);CloseHandle(b->threads[i]);
#else
      pthread_join(b->threads[i],NULL);
#endif
    }
#ifndef _WIN32
    pthread_mutex_destroy(&b->mutex);pthread_cond_destroy(&b->cond);
#endif
    hs_owner_budget=NULL;free(b);
  }
  hs_close_fd(&p->notify);
  hs_close_fd(&p->notify_read);
#ifndef _WIN32
  pthread_mutex_destroy(&p->mutex);
#endif
  free(p);
}
/* Shared credits; directory workers also acquire these under the mutex. */
MOONBIT_FFI_EXPORT int hs_io_reserve(hs_pool *p,int directory,int bytes) {
  hs_budget *b=p->budget;
  LOCK(&b->mutex);
  int64_t limit=INT64_MAX;
  for(hs_pool *q=b->pools;q;q=q->budget_next) {
    int64_t n=directory?q->directory_limit:q->body_limit;
    if(n<limit)limit=n;
  }
  int64_t *used=directory?&b->directory:&b->body;
  if(bytes<0 || *used>limit-bytes) {UNLOCK(&b->mutex);return 0;}
  *used+=bytes;
  if(directory)p->directory_owned+=bytes;else p->body_owned+=bytes;
  UNLOCK(&b->mutex);return 1;
}
MOONBIT_FFI_EXPORT void hs_io_release(hs_pool *p,int directory,int bytes) {
  int64_t *used=directory?&p->budget->directory:&p->budget->body;
  LOCK(&p->budget->mutex);
  int64_t *owned=directory?&p->directory_owned:&p->body_owned;
  if(bytes>=0 && *owned>=bytes){*used-=bytes;*owned-=bytes;}
  UNLOCK(&p->budget->mutex);
}
/* These entry points are called only by the current MoonBit owner thread. */
MOONBIT_FFI_EXPORT void hs_io_connection_limit(hs_pool *p,int limit) {
  LOCK(&p->budget->mutex);p->connection_limit=limit;UNLOCK(&p->budget->mutex);
}
MOONBIT_FFI_EXPORT int hs_io_connection_acquire(void) {
  hs_budget *b=hs_owner_budget;if(!b)return 0;
  LOCK(&b->mutex);int limit=INT_MAX;
  for(hs_pool *p=b->pools;p;p=p->budget_next)if(p->connection_limit<limit)limit=p->connection_limit;
  int ok=b->connections<limit;if(ok)b->connections++;
  UNLOCK(&b->mutex);return ok;
}
MOONBIT_FFI_EXPORT void hs_io_connection_release(void) {
  hs_budget *b=hs_owner_budget;if(!b)return;
  LOCK(&b->mutex);if(b->connections>0)b->connections--;UNLOCK(&b->mutex);
}
MOONBIT_FFI_EXPORT int hs_io_body_acquire(int bytes) {
  hs_budget *b=hs_owner_budget;if(!b || bytes<0)return 0;
  LOCK(&b->mutex);int64_t limit=INT64_MAX;
  for(hs_pool *p=b->pools;p;p=p->budget_next)if(p->body_limit<limit)limit=p->body_limit;
  int ok=b->body<=limit-bytes;if(ok)b->body+=bytes;
  UNLOCK(&b->mutex);return ok;
}
MOONBIT_FFI_EXPORT void hs_io_body_release(int bytes) {
  hs_budget *b=hs_owner_budget;if(!b)return;
  LOCK(&b->mutex);if(bytes>=0 && b->body>=bytes)b->body-=bytes;UNLOCK(&b->mutex);
}
MOONBIT_FFI_EXPORT int hs_io_shutdown_write(hs_fd socket) {
#ifdef _WIN32
  return shutdown((SOCKET)socket,SD_SEND)==0;
#else
  return shutdown((int)socket,SHUT_WR)==0;
#endif
}
MOONBIT_FFI_EXPORT hs_job *hs_io_submit(hs_pool *p,int operation,hs_file *file,const char *path,int64_t offset,int length,hs_fd sock) {
  hs_job *j=calloc(1,sizeof(*j)); if(!j)return NULL;
  size_t n=strlen(path)+1; j->path=malloc(n);
  if(!j->path){free(j);return NULL;} memcpy(j->path,path,n);
  j->pool=p;j->operation=operation;j->file=file;j->offset=offset;j->length=length;j->socket=sock;
  hs_budget *b=p->budget;
  LOCK(&b->mutex);
  int limit=INT_MAX;
  for(hs_pool *q=b->pools;q;q=q->budget_next)if(q->capacity<limit)limit=q->capacity;
  if(p->stopping || b->queued>=limit){UNLOCK(&b->mutex);free(j->path);free(j);return NULL;}
  j->id=++b->next_id;j->generation=file?file->generation:0;
#ifdef HS_IO_TESTING
  j->test_delay_ms=hs_test_delay_ms;j->test_error=hs_test_error;j->test_short=hs_test_short;
#endif
  if(b->tail)b->tail->next=j;else b->head=j;b->tail=j;b->queued++;p->count++;
  WAKE(&b->cond);UNLOCK(&b->mutex);
  return j;
}
MOONBIT_FFI_EXPORT int hs_io_null(void *p){return p==NULL;}
MOONBIT_FFI_EXPORT void hs_io_ack(hs_pool *p){
  LOCK(&p->mutex);
  int signal = p->notifications && --p->notifications;
  UNLOCK(&p->mutex);
  if (signal) hs_write_notification(p);
}
MOONBIT_FFI_EXPORT void hs_io_wake(hs_pool *p){
  hs_write_notification(p);
}
MOONBIT_FFI_EXPORT int hs_io_done(hs_job *j){LOCK(&j->pool->mutex);int d=j->done;UNLOCK(&j->pool->mutex);return d;}
MOONBIT_FFI_EXPORT void hs_io_cancel(hs_job *j){LOCK(&j->pool->mutex);j->cancelled=1;UNLOCK(&j->pool->mutex);}
MOONBIT_FFI_EXPORT int hs_io_code(hs_job *j){return j->code;}
MOONBIT_FFI_EXPORT int64_t hs_io_value(hs_job *j){return j->value;}
MOONBIT_FFI_EXPORT hs_file *hs_io_take_file(hs_job *j){hs_file*f=j->result;j->result=NULL;return f;}
MOONBIT_FFI_EXPORT moonbit_bytes_t hs_io_bytes(hs_job*j){int n=(int)j->value;moonbit_bytes_t b=moonbit_make_bytes(n,0);if(n)memcpy(b,j->data,(size_t)n);return b;}
MOONBIT_FFI_EXPORT int hs_io_names_count(hs_job*j){return j->entries_count;}
MOONBIT_FFI_EXPORT int hs_io_take_directory_charge(hs_job*j){int n=j->directory_charge;j->directory_charge=0;return n;}
MOONBIT_FFI_EXPORT moonbit_bytes_t hs_io_name(hs_job*j,int i){int n=(int)strlen(j->entries[i].name);moonbit_bytes_t b=moonbit_make_bytes(n,0);memcpy(b,j->entries[i].name,(size_t)n);return b;}
MOONBIT_FFI_EXPORT int hs_io_entry_kind(hs_job*j,int i){return j->entries[i].kind;}
MOONBIT_FFI_EXPORT int64_t hs_io_entry_size(hs_job*j,int i){return j->entries[i].size;}
MOONBIT_FFI_EXPORT int64_t hs_io_entry_time(hs_job*j,int i){return j->entries[i].mtime;}
MOONBIT_FFI_EXPORT void hs_io_job_free(hs_job*j){if(!j)return;hs_io_release(j->pool,1,j->directory_charge);hs_file_free(j->result);for(int i=0;i<j->entries_count;i++)free(j->entries[i].name);free(j->entries);free(j->path);free(j->data);free(j);}
MOONBIT_FFI_EXPORT void hs_io_file_free(hs_file*f){hs_file_free(f);}
MOONBIT_FFI_EXPORT int hs_io_file_kind(hs_file*f){return f->kind;}
MOONBIT_FFI_EXPORT int64_t hs_io_file_size(hs_file*f){return f->size;}
MOONBIT_FFI_EXPORT int64_t hs_io_file_time(hs_file*f){return f->seconds;}
MOONBIT_FFI_EXPORT void *hs_io_no_file(void){return NULL;}
MOONBIT_FFI_EXPORT hs_fd hs_io_no_socket(void){
#ifdef _WIN32
  return NULL;
#else
  return -1;
#endif
}
MOONBIT_FFI_EXPORT uint32_t hs_io_process_handles(void) {
#ifdef _WIN32
  DWORD count=0;if(!GetProcessHandleCount(GetCurrentProcess(),&count))return 0;return count;
#else
  DIR *dir=opendir(
#ifdef __APPLE__
    "/dev/fd"
#else
    "/proc/self/fd"
#endif
  );
  if(!dir)return 0;
  uint32_t count=0;struct dirent *entry;
  while((entry=readdir(dir)))if(entry->d_name[0]!='.')count++;
  closedir(dir);return count;
#endif
}
