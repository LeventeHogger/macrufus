/*
 * posix_io.c - ext2fs I/O manager for macOS raw (character) disk devices and regular files.
 *
 * Takes the place of Rufus' nt_io.c. Raw devices only accept transfers that are a multiple of the device sector
 * size at sector-aligned offsets, so unaligned requests (e.g. the 1024-byte superblock writes) go through a
 * read-modify-write bounce buffer, while aligned requests are passed straight to pread()/pwrite().
 *
 * Copyright © 2026 MacRufus contributors. Same licence as the rest of ext2fs (GNU LGPL v2).
 */
#include "config.h"
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/disk.h>

#include "ext2fs.h"
#include "macrufus_ext2.h"

/* ---- callbacks (uprintf, progress) ---------------------------------------------------------------------- */

static mr_ext_log_fn log_fn;
static mr_ext_progress_fn progress_fn;
static void *cb_ctx;

void mr_ext_set_callbacks(mr_ext_log_fn log, mr_ext_progress_fn progress, void *ctx)
{
	log_fn = log;
	progress_fn = progress;
	cb_ctx = ctx;
}

void uprintf(const char *format, ...)
{
	char buf[1024];
	va_list ap;
	size_t n;

	va_start(ap, format);
	vsnprintf(buf, sizeof(buf), format, ap);
	va_end(ap);
	/* Rufus' log trims trailing CR/LF; leading "\r\n" (progress line ends) become empty lines we drop */
	n = strlen(buf);
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
		buf[--n] = 0;
	{
		char *p = buf;
		while (*p == '\r' || *p == '\n')
			p++;
		if (*p && log_fn)
			log_fn(cb_ctx, p);
	}
}

int mr_ext_progress(uint64_t cur, uint64_t max)
{
	return progress_fn ? progress_fn(cb_ctx, cur, max) : 0;
}

/* ---- device helpers (nt_io.c counterparts) -------------------------------------------------------------- */

static int open_device(const char *name, int rw, int *sector, uint64_t *size)
{
	struct stat st;
	uint32_t bs = 0;
	uint64_t blocks = 0;
	int fd = open(name, rw ? O_RDWR : O_RDONLY);

	if (fd < 0)
		return -1;
	if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
		*sector = 512;
		*size = (uint64_t)st.st_size;
		return fd;
	}
	if (ioctl(fd, DKIOCGETBLOCKSIZE, &bs) || bs < 512 || (bs & (bs - 1)))
		bs = 512;
	*sector = (int)bs;
	*size = ioctl(fd, DKIOCGETBLOCKCOUNT, &blocks) ? 0 : blocks * bs;
	return fd;
}

errcode_t ext2fs_check_if_mounted(const char *file, int *mount_flags)
{
	(void)file;
	/* The helper unmounts every volume of the target before formatting (Rufus locks and dismounts) */
	*mount_flags = 0;
	return 0;
}

errcode_t ext2fs_check_mount_point(const char *file, int *mount_flags, char *mtpt, int mtlen)
{
	(void)file; (void)mount_flags; (void)mtpt; (void)mtlen;
	return EXT2_ET_OP_NOT_SUPPORTED;
}

errcode_t ext2fs_get_device_size2(const char *file, int blocksize, blk64_t *retblocks)
{
	int sector;
	uint64_t size = 0;
	int fd = open_device(file, 0, &sector, &size);

	if (fd < 0)
		return errno;
	close(fd);
	*retblocks = (blk64_t)(size / (uint64_t)blocksize);
	return 0;
}

errcode_t ext2fs_get_device_size(const char *file, int blocksize, blk_t *retblocks)
{
	blk64_t b;
	errcode_t r = ext2fs_get_device_size2(file, blocksize, &b);

	if (r)
		return r;
	if (b > 0xFFFFFFFFULL)
		return EFBIG;
	*retblocks = (blk_t)b;
	return 0;
}

/* ---- I/O manager ---------------------------------------------------------------------------------------- */

struct posix_private {
	int magic;
	int fd;
	int sector;
	uint8_t *bounce;
	struct struct_io_stats stats;
};

#define PRIV(ch) ((struct posix_private *)(ch)->private_data)

static errcode_t full_io(int fd, void *buf, size_t count, off_t off, int write)
{
	size_t done = 0;

	while (done < count) {
		ssize_t n = write ? pwrite(fd, (const char *)buf + done, count - done, off + (off_t)done)
				  : pread(fd, (char *)buf + done, count - done, off + (off_t)done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return errno;
		}
		if (n == 0) {
			if (!write) {	/* past the end: zeroes, like a short read in unix_io */
				memset((char *)buf + done, 0, count - done);
				return EXT2_ET_SHORT_READ;
			}
			return EXT2_ET_SHORT_WRITE;
		}
		done += (size_t)n;
	}
	return 0;
}

/* Byte-granular read/write on top of sector-granular device I/O */
static errcode_t raw_io(struct posix_private *p, uint64_t off, void *buf, size_t count, int write)
{
	const uint64_t ss = (uint64_t)p->sector;
	uint8_t *b = buf;
	errcode_t r;

	if (write)
		p->stats.bytes_written += count;
	else
		p->stats.bytes_read += count;
	while (count > 0) {
		uint64_t head = off % ss;
		if (head == 0 && count >= ss) {
			size_t n = (size_t)(count - count % ss);
			if ((r = full_io(p->fd, b, n, (off_t)off, write)))
				return r;
			b += n; off += n; count -= n;
			continue;
		}
		{
			size_t n = (size_t)(ss - head);
			if (n > count)
				n = count;
			if ((r = full_io(p->fd, p->bounce, (size_t)ss, (off_t)(off - head), 0)) && r != EXT2_ET_SHORT_READ)
				return r;
			if (write) {
				memcpy(p->bounce + head, b, n);
				if ((r = full_io(p->fd, p->bounce, (size_t)ss, (off_t)(off - head), 1)))
					return r;
			} else {
				memcpy(b, p->bounce + head, n);
			}
			b += n; off += n; count -= n;
		}
	}
	return 0;
}

static struct struct_io_manager struct_posix_manager;
io_manager mr_posix_io_manager = &struct_posix_manager;

static errcode_t posix_open(const char *name, int flags, io_channel *channel)
{
	io_channel io = NULL;
	struct posix_private *p = NULL;
	uint64_t size;
	errcode_t r;

	if (name == NULL)
		return EXT2_ET_BAD_DEVICE_NAME;
	if ((r = ext2fs_get_mem(sizeof(struct struct_io_channel), &io)))
		return r;
	memset(io, 0, sizeof(struct struct_io_channel));
	io->magic = EXT2_ET_MAGIC_IO_CHANNEL;
	if ((r = ext2fs_get_mem(sizeof(struct posix_private), &p)))
		goto fail;
	memset(p, 0, sizeof(struct posix_private));
	p->magic = EXT2_ET_MAGIC_UNIX_IO_CHANNEL;
	p->stats.num_fields = 2;
	if ((r = ext2fs_get_mem(strlen(name) + 1, &io->name)))
		goto fail;
	strcpy(io->name, name);
	io->manager = mr_posix_io_manager;
	io->private_data = p;
	io->block_size = 1024;
	io->refcount = 1;
	p->fd = open_device(name, flags & IO_FLAG_RW, &p->sector, &size);
	if (p->fd < 0) {
		r = errno;
		goto fail;
	}
	p->bounce = malloc((size_t)p->sector);
	if (p->bounce == NULL) {
		r = EXT2_ET_NO_MEMORY;
		goto fail;
	}
	*channel = io;
	return 0;
fail:
	if (p) {
		if (p->fd > 0)
			close(p->fd);
		free(p->bounce);
		ext2fs_free_mem(&p);
	}
	if (io) {
		if (io->name)
			ext2fs_free_mem(&io->name);
		ext2fs_free_mem(&io);
	}
	return r;
}

static errcode_t posix_flush(io_channel channel)
{
	struct posix_private *p = PRIV(channel);

	if (fsync(p->fd) && errno != ENOTSUP && errno != ENOTTY)
		return errno;
	(void)ioctl(p->fd, DKIOCSYNCHRONIZECACHE);
	return 0;
}

static errcode_t posix_close(io_channel channel)
{
	struct posix_private *p;
	errcode_t r = 0;

	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	if (--channel->refcount > 0)
		return 0;
	p = PRIV(channel);
	(void)posix_flush(channel);
	if (close(p->fd) < 0)
		r = errno;
	free(p->bounce);
	ext2fs_free_mem(&channel->private_data);
	if (channel->name)
		ext2fs_free_mem(&channel->name);
	ext2fs_free_mem(&channel);
	return r;
}

static errcode_t posix_set_blksize(io_channel channel, int blksize)
{
	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	channel->block_size = blksize;
	return 0;
}

static size_t span(io_channel channel, int count)
{
	/* A negative count means a byte count (ext2fs convention) */
	return count < 0 ? (size_t)(-count) : (size_t)count * (size_t)channel->block_size;
}

static errcode_t posix_read_blk64(io_channel channel, unsigned long long block, int count, void *buf)
{
	errcode_t r;
	size_t size = span(channel, count);

	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	r = raw_io(PRIV(channel), block * (uint64_t)channel->block_size, buf, size, 0);
	if (r && channel->read_error)
		r = (channel->read_error)(channel, (unsigned long)block, count, buf, size, 0, r);
	return r;
}

static errcode_t posix_read_blk(io_channel channel, unsigned long block, int count, void *buf)
{
	return posix_read_blk64(channel, block, count, buf);
}

static errcode_t posix_write_blk64(io_channel channel, unsigned long long block, int count, const void *buf)
{
	errcode_t r;
	size_t size = span(channel, count);

	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	r = raw_io(PRIV(channel), block * (uint64_t)channel->block_size, (void *)buf, size, 1);
	if (r && channel->write_error)
		r = (channel->write_error)(channel, (unsigned long)block, count, buf, size, 0, r);
	return r;
}

static errcode_t posix_write_blk(io_channel channel, unsigned long block, int count, const void *buf)
{
	return posix_write_blk64(channel, block, count, buf);
}

static errcode_t posix_write_byte(io_channel channel, unsigned long offset, int size, const void *buf)
{
	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	if (size < 0)
		return EXT2_ET_INVALID_ARGUMENT;
	return raw_io(PRIV(channel), offset, (void *)buf, (size_t)size, 1);
}

static errcode_t posix_get_stats(io_channel channel, io_stats *stats)
{
	EXT2_CHECK_MAGIC(channel, EXT2_ET_MAGIC_IO_CHANNEL);
	if (stats)
		*stats = &PRIV(channel)->stats;
	return 0;
}

static errcode_t posix_zeroout(io_channel channel, unsigned long long block, unsigned long long count)
{
	/* Let ext2fs_zero_blocks2() fall back to writing zero buffers */
	(void)channel; (void)block; (void)count;
	return EXT2_ET_UNIMPLEMENTED;
}

static struct struct_io_manager struct_posix_manager = {
	.magic		= EXT2_ET_MAGIC_IO_MANAGER,
	.name		= "MacRufus POSIX I/O Manager",
	.open		= posix_open,
	.close		= posix_close,
	.set_blksize	= posix_set_blksize,
	.read_blk	= posix_read_blk,
	.write_blk	= posix_write_blk,
	.flush		= posix_flush,
	.write_byte	= posix_write_byte,
	.get_stats	= posix_get_stats,
	.read_blk64	= posix_read_blk64,
	.write_blk64	= posix_write_blk64,
	.zeroout	= posix_zeroout,
};
