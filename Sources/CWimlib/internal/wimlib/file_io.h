#ifndef _WIMLIB_FILE_IO_H
#define _WIMLIB_FILE_IO_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

/* Wrapper around a file descriptor that keeps track of offset (including in
 * pipes, which don't support lseek()) and a cached flag that tells whether the
 * file descriptor is a pipe or not.  */
struct mr_wim_source;

struct filedes {
	int fd;
	unsigned int is_pipe : 1;
	off_t offset;
	/* MacRufus: a WIM that is not a file of its own (Rufus' "image|path", wim.c open_iso_wim_file()); fd is -2 */
	struct mr_wim_source *vsrc;
};

int
full_read(struct filedes *fd, void *buf, size_t n);

int
full_pread(struct filedes *fd, void *buf, size_t nbyte, off_t offset);

int
full_write(struct filedes *fd, const void *buf, size_t n);

int
full_pwrite(struct filedes *fd, const void *buf, size_t count, off_t offset);

#ifndef _WIN32
#  define O_BINARY 0
#endif

off_t
filedes_seek(struct filedes *fd, off_t offset);

bool
filedes_is_seekable(struct filedes *fd);

static inline void filedes_init(struct filedes *fd, int raw_fd)
{
	fd->fd = raw_fd;
	fd->offset = 0;
	fd->is_pipe = 0;
	fd->vsrc = NULL;	/* MacRufus */
}

static inline void filedes_invalidate(struct filedes *fd)
{
	fd->fd = -1;
}

/* MacRufus: also closes a virtual source */
int
mr_filedes_close(struct filedes *fd);
#define filedes_close(f) mr_filedes_close(f)

static inline bool
filedes_valid(const struct filedes *fd)
{
	return fd->fd != -1;
}

/* MacRufus: the resolver of mr_wim_set_resolver() (glue/macrufus_wim_source.c); 0 when it serves `filename` */
int
mr_wim_resolve(const char *filename, struct filedes *fd_ret);

#endif /* _WIMLIB_FILE_IO_H */
