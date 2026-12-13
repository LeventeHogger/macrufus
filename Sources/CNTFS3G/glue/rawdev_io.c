/*
 * MacRufus: libntfs-3g device operations for macOS raw disk nodes (/dev/rdiskNsM).
 *
 * Replaces ntfs-3g's unix_io.c (same exported symbol, ntfs_device_unix_io_ops). macOS character ("raw") disk
 * devices only accept I/O whose offset and length are multiples of the sector size, while libntfs-3g issues
 * byte-granular reads and writes; unaligned heads and tails go through a read-modify-write bounce buffer and
 * the aligned middle of a request is passed straight to pread/pwrite (so large writes stay large).
 *
 * This program is free software; you can redistribute it and/or modify it under the terms of the GNU General
 * Public License as published by the Free Software Foundation; either version 2 of the License, or (at your
 * option) any later version.
 */
#ifdef HAVE_CONFIG_H
#include "config.h"
#endif
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/stat.h>

#include "types.h"
#include "device.h"
#include "logging.h"
#include "misc.h"
#include "macrufus_ntfs.h"

struct rawdev {
	int fd;			/* first, so that DEV_FD() keeps working */
	s64 pos;
	u32 sector;
	unsigned char *bounce;	/* one sector */
};

#define RD(dev) ((struct rawdev *)(dev)->d_private)

static int rawdev_open(struct ntfs_device *dev, int flags)
{
	struct stat sbuf;
	struct rawdev *r;
	u32 bs = 0;

	if (NDevOpen(dev)) {
		errno = EBUSY;
		return -1;
	}
	if (stat(dev->d_name, &sbuf)) {
		ntfs_log_perror("Failed to access '%s'", dev->d_name);
		return -1;
	}
	if (S_ISBLK(sbuf.st_mode))
		NDevSetBlock(dev);
	r = calloc(1, sizeof(*r));
	if (!r)
		return -1;
	r->fd = open(dev->d_name, flags & (O_RDONLY | O_WRONLY | O_RDWR));
	if (r->fd < 0) {
		int err = errno;
		free(r);
		errno = (err == EACCES && (flags & O_RDWR) == O_RDWR) ? EROFS : err;
		return -1;
	}
	if (ioctl(r->fd, DKIOCGETBLOCKSIZE, &bs) || bs < 512 || (bs & (bs - 1)))
		bs = 512;	/* regular file (tests) */
	r->sector = bs;
	r->bounce = malloc(bs);
	if (!r->bounce) {
		close(r->fd);
		free(r);
		errno = ENOMEM;
		return -1;
	}
	if ((flags & O_RDWR) != O_RDWR)
		NDevSetReadOnly(dev);
	dev->d_private = r;
	NDevSetOpen(dev);
	return 0;
}

static int rawdev_sync(struct ntfs_device *dev)
{
	if (!NDevReadOnly(dev) && NDevDirty(dev)) {
		if (fsync(RD(dev)->fd))
			return -1;
		(void)ioctl(RD(dev)->fd, DKIOCSYNCHRONIZECACHE);
		NDevClearDirty(dev);
	}
	return 0;
}

static int rawdev_close(struct ntfs_device *dev)
{
	struct rawdev *r = RD(dev);

	if (!NDevOpen(dev)) {
		errno = EBADF;
		return -1;
	}
	rawdev_sync(dev);
	if (close(r->fd))
		return -1;
	free(r->bounce);
	free(r);
	dev->d_private = NULL;
	NDevClearOpen(dev);
	return 0;
}

static s64 rawdev_seek(struct ntfs_device *dev, s64 offset, int whence)
{
	struct rawdev *r = RD(dev);

	switch (whence) {
	case SEEK_SET:
		r->pos = offset;
		break;
	case SEEK_CUR:
		r->pos += offset;
		break;
	case SEEK_END: {
		s64 end = lseek(r->fd, 0, SEEK_END);
		if (end < 0) {
			u64 blocks = 0;
			if (ioctl(r->fd, DKIOCGETBLOCKCOUNT, &blocks))
				return -1;
			end = (s64)(blocks * r->sector);
		}
		r->pos = end + offset;
		break;
	}
	default:
		errno = EINVAL;
		return -1;
	}
	return r->pos;
}

static s64 full_pread(int fd, void *buf, s64 count, s64 off)
{
	s64 done = 0;
	while (done < count) {
		ssize_t n = pread(fd, (char *)buf + done, (size_t)(count - done), off + done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return done ? done : -1;
		}
		if (n == 0)
			break;
		done += n;
	}
	return done;
}

static mr_write_fn write_hook;

void mr_ntfs_set_write(mr_write_fn fn)
{
	write_hook = fn;
}

static s64 full_pwrite(int fd, const void *buf, s64 count, s64 off)
{
	s64 done = 0;
	if (write_hook) {
		int err = write_hook(fd, buf, count, off);
		if (err) {
			errno = err;
			return -1;
		}
		return count;
	}
	while (done < count) {
		ssize_t n = pwrite(fd, (const char *)buf + done, (size_t)(count - done), off + done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return done ? done : -1;
		}
		if (n == 0)
			break;
		done += n;
	}
	return done;
}

static s64 rawdev_pread(struct ntfs_device *dev, void *buf, s64 count, s64 offset)
{
	struct rawdev *r = RD(dev);
	const s64 ss = r->sector;
	s64 done = 0;

	while (done < count) {
		s64 off = offset + done, head = off % ss;
		if (head || count - done < ss) {
			/* partial sector through the bounce buffer */
			s64 n = ss - head;
			if (n > count - done)
				n = count - done;
			s64 got = full_pread(r->fd, r->bounce, ss, off - head);
			if (got < 0)
				return done ? done : -1;
			if (got <= head)
				break;
			if (n > got - head)
				n = got - head;
			memcpy((char *)buf + done, r->bounce + head, (size_t)n);
			done += n;
			if (got < ss)
				break;
		} else {
			s64 n = (count - done) / ss * ss;
			s64 got = full_pread(r->fd, (char *)buf + done, n, off);
			if (got < 0)
				return done ? done : -1;
			done += got;
			if (got < n)
				break;
		}
	}
	return done;
}

static s64 rawdev_pwrite(struct ntfs_device *dev, const void *buf, s64 count, s64 offset)
{
	struct rawdev *r = RD(dev);
	const s64 ss = r->sector;
	s64 done = 0;

	if (NDevReadOnly(dev)) {
		errno = EROFS;
		return -1;
	}
	NDevSetDirty(dev);
	while (done < count) {
		s64 off = offset + done, head = off % ss;
		if (head || count - done < ss) {
			s64 n = ss - head;
			if (n > count - done)
				n = count - done;
			s64 got = full_pread(r->fd, r->bounce, ss, off - head);
			if (got < 0)
				return done ? done : -1;
			if (got < ss)
				memset(r->bounce + (got > 0 ? got : 0), 0, (size_t)(ss - (got > 0 ? got : 0)));
			memcpy(r->bounce + head, (const char *)buf + done, (size_t)n);
			if (full_pwrite(r->fd, r->bounce, ss, off - head) != ss)
				return done ? done : -1;
			done += n;
		} else {
			s64 n = (count - done) / ss * ss;
			s64 put = full_pwrite(r->fd, (const char *)buf + done, n, off);
			if (put < 0)
				return done ? done : -1;
			done += put;
			if (put < n)
				break;
		}
	}
	return done;
}

static s64 rawdev_read(struct ntfs_device *dev, void *buf, s64 count)
{
	s64 n = rawdev_pread(dev, buf, count, RD(dev)->pos);
	if (n > 0)
		RD(dev)->pos += n;
	return n;
}

static s64 rawdev_write(struct ntfs_device *dev, const void *buf, s64 count)
{
	s64 n = rawdev_pwrite(dev, buf, count, RD(dev)->pos);
	if (n > 0)
		RD(dev)->pos += n;
	return n;
}

static int rawdev_stat(struct ntfs_device *dev, struct stat *buf)
{
	return fstat(RD(dev)->fd, buf);
}

static int rawdev_ioctl(struct ntfs_device *dev, unsigned long request, void *argp)
{
	return ioctl(RD(dev)->fd, request, argp);
}

struct ntfs_device_operations ntfs_device_unix_io_ops = {
	.open		= rawdev_open,
	.close		= rawdev_close,
	.seek		= rawdev_seek,
	.read		= rawdev_read,
	.write		= rawdev_write,
	.pread		= rawdev_pread,
	.pwrite		= rawdev_pwrite,
	.sync		= rawdev_sync,
	.stat		= rawdev_stat,
	.ioctl		= rawdev_ioctl,
};
