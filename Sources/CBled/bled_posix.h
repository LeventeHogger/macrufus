/* macOS compatibility for Bled (MacRufus). Maps the Windows CRT names used by Bled to POSIX. */
#pragma once
#include <unistd.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <errno.h>
#include <limits.h>

#define _O_RDONLY O_RDONLY
#define _O_WRONLY O_WRONLY
#define _O_RDWR   O_RDWR
#define _O_APPEND O_APPEND
#define _O_CREAT  O_CREAT
#define _O_TRUNC  O_TRUNC
#define _O_EXCL   O_EXCL
#define _O_BINARY 0
#define _S_IREAD  S_IRUSR
#define _S_IWRITE S_IWUSR
#define _S_IFMT   S_IFMT
#define _SH_DENYNO 0
#define MAX_PATH  PATH_MAX

#define _openU open
#define _open open
#define _close close
#define _read(fd, b, c) ((int)read(fd, b, c))
#define _write(fd, b, c) ((int)write(fd, b, c))
#define _dup2 dup2
#define _pipe(fds, size, mode) pipe(fds)
static inline int _sopen_s(int* fd, const char* name, int flags, int share, int mode) {
	(void)share; *fd = open(name, flags, mode); return (*fd < 0) ? errno : 0;
}
#if defined(__x86_64__) || defined(__i386__)
/* The compiler's own (posix_memalign and free): zstd's SSE2 code includes it too, through <emmintrin.h> */
#include <mm_malloc.h>
#else
static inline void* _mm_malloc(size_t size, size_t align) {
	void* p = NULL; return (posix_memalign(&p, align, size) == 0) ? p : NULL;
}
#define _mm_free free
#endif
static inline int SHCreateDirectoryExU(void* hwnd, const char* path, void* sa) {
	(void)hwnd; (void)sa;
	char tmp[PATH_MAX]; size_t len = strlen(path);
	if (len >= sizeof(tmp)) return -1;
	memcpy(tmp, path, len + 1);
	for (char* q = tmp + 1; *q; q++) if (*q == '/') { *q = 0; mkdir(tmp, 0755); *q = '/'; }
	return (mkdir(tmp, 0755) == 0 || errno == EEXIST) ? 0 : -1;
}
#define _mkdirU(x) mkdir(x, 0755)
#include <stdio.h>
#include <alloca.h>
#define _TRUNCATE ((size_t)-1)
#define _snprintf_s(buf, size, count, ...) snprintf(buf, size, __VA_ARGS__)
#define _alloca alloca
#define _unlink unlink
#define _chmod chmod
/* macOS already has a (different) struct timeval64 */
#define timeval64 bled_timeval64
