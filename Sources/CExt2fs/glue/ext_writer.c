/*
 * ext_writer.c - Minimal file writer on top of ext2fs for the helper's ExtVolumeWriter: directories, regular
 * files written front to back, times, existence checks, unlink and rename. Paths are '/'-separated and relative
 * to the root directory.
 *
 * Copyright © 2026 MacRufus contributors. GNU GPL v3 or later.
 */
#include "config.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "ext2fs.h"
#include "macrufus_ext2.h"

extern io_manager mr_posix_io_manager;

/*
 * ext2fs_unlink() and ext2fs_expand_dir() are not part of Rufus' ext2fs subset; these are small
 * implementations of the same e2fsprogs interfaces (no htree or metadata_csum support needed: Rufus' ext2/3
 * file systems use neither on new directories).
 */
struct unlink_ctx {
	const char *name;
	int namelen;
	ext2_ino_t inode;
	int done;
	struct ext2_dir_entry *prev;
};

static int unlink_cb(ext2_ino_t dir, int entry, struct ext2_dir_entry *dirent, int offset, int blocksize,
		     char *buf, void *priv)
{
	struct unlink_ctx *ls = priv;
	struct ext2_dir_entry *prev = ls->prev;
	(void)dir; (void)entry; (void)blocksize; (void)buf;

	ls->prev = dirent;
	if (offset == 0)
		prev = NULL;
	if (dirent->inode == 0)
		return 0;
	if (ls->name && (ext2fs_dirent_name_len(dirent) != ls->namelen ||
			 strncmp(ls->name, dirent->name, (size_t)ls->namelen)))
		return 0;
	if (ls->inode && dirent->inode != ls->inode)
		return 0;
	if (prev) {
		unsigned int a = 0, b = 0;
		/* Fold the entry into the previous one */
		ext2fs_get_rec_len(NULL, prev, &a);
		ext2fs_get_rec_len(NULL, dirent, &b);
		ext2fs_set_rec_len(NULL, a + b, prev);
	} else {
		dirent->inode = 0;
	}
	ls->done = 1;
	return DIRENT_ABORT | DIRENT_CHANGED;
}

errcode_t ext2fs_unlink(ext2_filsys fs, ext2_ino_t dir, const char *name, ext2_ino_t ino, int flags)
{
	struct unlink_ctx ls = { name, name ? (int)strlen(name) : 0, ino, 0, NULL };
	errcode_t r;
	(void)flags;

	if (!(fs->flags & EXT2_FLAG_RW))
		return EXT2_ET_RO_FILSYS;
	r = ext2fs_dir_iterate2(fs, dir, DIRENT_FLAG_INCLUDE_EMPTY, NULL, unlink_cb, &ls);
	if (r)
		return r;
	return ls.done ? 0 : EXT2_ET_DIR_NO_SPACE;
}

errcode_t ext2fs_expand_dir(ext2_filsys fs, ext2_ino_t dir)
{
	struct ext2_inode inode;
	blk64_t lblk, pblk = 0;
	char *block = NULL;
	errcode_t r;

	if (!(fs->flags & EXT2_FLAG_RW))
		return EXT2_ET_RO_FILSYS;
	if ((r = ext2fs_read_inode(fs, dir, &inode)))
		return r;
	if (!LINUX_S_ISDIR(inode.i_mode))
		return EXT2_ET_NO_DIRECTORY;
	lblk = EXT2_I_SIZE(&inode) / fs->blocksize;
	if ((r = ext2fs_bmap2(fs, dir, &inode, NULL, BMAP_ALLOC, lblk, NULL, &pblk)))
		return r;
	if ((r = ext2fs_new_dir_block(fs, 0, 0, &block)))
		return r;
	r = ext2fs_write_dir_block4(fs, pblk, block, 0, dir);
	ext2fs_free_mem(&block);
	if (r)
		return r;
	/* ext2fs_bmap2(BMAP_ALLOC) updated the block count in the on-disk inode */
	if ((r = ext2fs_read_inode(fs, dir, &inode)))
		return r;
	if ((r = ext2fs_inode_size_set(fs, &inode, EXT2_I_SIZE(&inode) + fs->blocksize)))
		return r;
	return ext2fs_write_inode(fs, dir, &inode);
}

struct mr_ext {
	ext2_filsys fs;
};

struct mr_ext_file {
	mr_ext *v;
	ext2_file_t f;
};

mr_ext *mr_ext_open(const char *device, int readonly, long *err)
{
	mr_ext *v = calloc(1, sizeof(*v));
	errcode_t r;

	if (v == NULL) {
		*err = ENOMEM;
		return NULL;
	}
	r = ext2fs_open(device, (readonly ? 0 : EXT2_FLAG_RW) | EXT2_FLAG_64BITS | EXT2_FLAG_SKIP_MMP, 0, 0,
			mr_posix_io_manager, &v->fs);
	if (r == 0 && !readonly)
		r = ext2fs_read_bitmaps(v->fs);
	if (r) {
		if (v->fs)
			ext2fs_close_free(&v->fs);
		free(v);
		*err = r;
		return NULL;
	}
	return v;
}

long mr_ext_close(mr_ext *v)
{
	errcode_t r = ext2fs_close_free(&v->fs);
	free(v);
	return r;
}

/* Splits "a/b/c" into the inode of "a/b" and the name "c" */
static errcode_t parent_of(mr_ext *v, const char *path, ext2_ino_t *parent, const char **name)
{
	const char *slash = strrchr(path, '/');

	if (slash == NULL) {
		*parent = EXT2_ROOT_INO;
		*name = path;
		return 0;
	}
	*name = slash + 1;
	{
		size_t n = (size_t)(slash - path);
		char *dir = malloc(n + 1);
		errcode_t r;
		if (dir == NULL)
			return ENOMEM;
		memcpy(dir, path, n);
		dir[n] = 0;
		r = n ? ext2fs_namei(v->fs, EXT2_ROOT_INO, EXT2_ROOT_INO, dir, parent) : 0;
		if (n == 0)
			*parent = EXT2_ROOT_INO;
		free(dir);
		return r;
	}
}

static errcode_t lookup(mr_ext *v, const char *path, ext2_ino_t *ino)
{
	return ext2fs_namei(v->fs, EXT2_ROOT_INO, EXT2_ROOT_INO, path, ino);
}

static errcode_t link_expand(mr_ext *v, ext2_ino_t parent, const char *name, ext2_ino_t ino, int type)
{
	errcode_t r = ext2fs_link(v->fs, parent, name, ino, type);

	if (r == EXT2_ET_DIR_NO_SPACE) {
		if ((r = ext2fs_expand_dir(v->fs, parent)))
			return r;
		r = ext2fs_link(v->fs, parent, name, ino, type);
	}
	return r;
}

long mr_ext_mkdir(mr_ext *v, const char *path)
{
	ext2_ino_t parent, ino;
	const char *name;
	errcode_t r;

	if (lookup(v, path, &ino) == 0)
		return 0;
	if ((r = parent_of(v, path, &parent, &name)))
		return r;
	v->fs->umask = 022;
	r = ext2fs_mkdir(v->fs, parent, 0, name);
	if (r == EXT2_ET_DIR_NO_SPACE) {
		if ((r = ext2fs_expand_dir(v->fs, parent)))
			return r;
		r = ext2fs_mkdir(v->fs, parent, 0, name);
	}
	return r;
}

mr_ext_file *mr_ext_create(mr_ext *v, const char *path, long *err)
{
	ext2_ino_t parent, ino;
	const char *name;
	struct ext2_inode inode;
	mr_ext_file *f;
	errcode_t r;
	time_t now = time(NULL);

	if (lookup(v, path, &ino) == 0 && (r = mr_ext_unlink(v, path)))
		goto fail;
	if ((r = parent_of(v, path, &parent, &name)))
		goto fail;
	if ((r = ext2fs_new_inode(v->fs, parent, LINUX_S_IFREG | 0644, 0, &ino)))
		goto fail;
	if ((r = link_expand(v, parent, name, ino, EXT2_FT_REG_FILE)))
		goto fail;
	ext2fs_inode_alloc_stats2(v->fs, ino, 1, 0);
	memset(&inode, 0, sizeof(inode));
	inode.i_mode = LINUX_S_IFREG | 0644;
	inode.i_links_count = 1;
	inode.i_atime = inode.i_ctime = inode.i_mtime = (__u32)now;
	if (ext2fs_has_feature_extents(v->fs->super)) {
		ext2_extent_handle_t h;
		inode.i_flags |= EXT4_EXTENTS_FL;
		if ((r = ext2fs_extent_open2(v->fs, ino, &inode, &h)))
			goto fail;
		ext2fs_extent_free(h);
	}
	if ((r = ext2fs_write_new_inode(v->fs, ino, &inode)))
		goto fail;
	f = calloc(1, sizeof(*f));
	if (f == NULL) {
		r = ENOMEM;
		goto fail;
	}
	f->v = v;
	if ((r = ext2fs_file_open(v->fs, ino, EXT2_FILE_WRITE, &f->f))) {
		free(f);
		goto fail;
	}
	return f;
fail:
	*err = r;
	return NULL;
}

mr_ext_file *mr_ext_open_file(mr_ext *v, const char *path, long *err)
{
	ext2_ino_t ino;
	mr_ext_file *f;
	errcode_t r;

	if ((r = lookup(v, path, &ino))) {
		*err = r;
		return NULL;
	}
	f = calloc(1, sizeof(*f));
	if (f == NULL) {
		*err = ENOMEM;
		return NULL;
	}
	f->v = v;
	if ((r = ext2fs_file_open(v->fs, ino, 0, &f->f))) {
		free(f);
		*err = r;
		return NULL;
	}
	return f;
}

long mr_ext_write(mr_ext_file *f, const void *buf, size_t len)
{
	const char *p = buf;

	while (len > 0) {
		unsigned int chunk = len > (1u << 30) ? (1u << 30) : (unsigned int)len, written = 0;
		errcode_t r = ext2fs_file_write(f->f, p, chunk, &written);
		if (r)
			return r;
		if (written == 0)
			return EXT2_ET_SHORT_WRITE;
		p += written;
		len -= written;
	}
	return 0;
}

long long mr_ext_read(mr_ext_file *f, void *buf, size_t len, long *err)
{
	unsigned int got = 0;
	errcode_t r = ext2fs_file_read(f->f, buf, len > (1u << 30) ? (1u << 30) : (unsigned int)len, &got);

	if (r) {
		*err = r;
		return -1;
	}
	return got;
}

long mr_ext_file_close(mr_ext_file *f)
{
	errcode_t r = ext2fs_file_close(f->f);
	free(f);
	return r;
}

long mr_ext_set_times(mr_ext *v, const char *path, int64_t atime, int64_t mtime, int64_t ctime)
{
	ext2_ino_t ino;
	struct ext2_inode inode;
	errcode_t r;

	if ((r = lookup(v, path, &ino)) || (r = ext2fs_read_inode(v->fs, ino, &inode)))
		return r;
	/* ext2/ext3 time stamps are 32-bit: clamp like Rufus does for 'persistence.conf' */
#define CLAMP32(t) ((t) < 0 ? 0 : ((t) > UINT32_MAX ? UINT32_MAX : (__u32)(t)))
	if (atime >= 0)
		inode.i_atime = CLAMP32(atime);
	if (mtime >= 0)
		inode.i_mtime = CLAMP32(mtime);
	if (ctime >= 0)
		inode.i_ctime = CLAMP32(ctime);
	return ext2fs_write_inode(v->fs, ino, &inode);
}

int mr_ext_exists(mr_ext *v, const char *path)
{
	ext2_ino_t ino;
	struct ext2_inode inode;

	if (lookup(v, path, &ino) || ext2fs_read_inode(v->fs, ino, &inode))
		return 0;
	return LINUX_S_ISDIR(inode.i_mode) ? 2 : 1;
}

static int dir_empty_cb(struct ext2_dir_entry *dirent, int offset, int blocksize, char *buf, void *priv)
{
	int len = ext2fs_dirent_name_len(dirent);
	(void)offset; (void)blocksize; (void)buf;
	if (dirent->inode && !(len == 1 && dirent->name[0] == '.') && !(len == 2 && dirent->name[0] == '.' && dirent->name[1] == '.')) {
		*(int *)priv = 1;
		return DIRENT_ABORT;
	}
	return 0;
}

long mr_ext_unlink(mr_ext *v, const char *path)
{
	ext2_ino_t parent, ino;
	const char *name;
	struct ext2_inode inode;
	errcode_t r;
	int is_dir, used = 0;

	if ((r = lookup(v, path, &ino)) || (r = parent_of(v, path, &parent, &name)) ||
	    (r = ext2fs_read_inode(v->fs, ino, &inode)))
		return r;
	is_dir = LINUX_S_ISDIR(inode.i_mode);
	if (is_dir) {
		if ((r = ext2fs_dir_iterate(v->fs, ino, 0, NULL, dir_empty_cb, &used)))
			return r;
		if (used)
			return ENOTEMPTY;
	}
	if ((r = ext2fs_unlink(v->fs, parent, name, ino, 0)))
		return r;
	if (is_dir) {
		struct ext2_inode pinode;
		if (ext2fs_read_inode(v->fs, parent, &pinode) == 0 && pinode.i_links_count > 1) {
			pinode.i_links_count--;
			ext2fs_write_inode(v->fs, parent, &pinode);
		}
		inode.i_links_count = 0;
	} else if (inode.i_links_count > 0) {
		inode.i_links_count--;
	}
	if (inode.i_links_count == 0) {
		inode.i_dtime = (__u32)time(NULL);
		if ((r = ext2fs_write_inode(v->fs, ino, &inode)))
			return r;
		if (ext2fs_inode_has_valid_blocks2(v->fs, &inode) &&
		    (r = ext2fs_punch(v->fs, ino, &inode, NULL, 0, ~0ULL)))
			return r;
		ext2fs_inode_alloc_stats2(v->fs, ino, -1, is_dir);
		return 0;
	}
	return ext2fs_write_inode(v->fs, ino, &inode);
}

long mr_ext_rename(mr_ext *v, const char *from, const char *to)
{
	ext2_ino_t fparent, tparent, ino;
	const char *fname, *tname;
	struct ext2_inode inode;
	errcode_t r;

	if ((r = lookup(v, from, &ino)) || (r = ext2fs_read_inode(v->fs, ino, &inode)))
		return r;
	if (mr_ext_exists(v, to) && (r = mr_ext_unlink(v, to)))
		return r;
	if ((r = parent_of(v, from, &fparent, &fname)) || (r = parent_of(v, to, &tparent, &tname)))
		return r;
	if ((r = link_expand(v, tparent, tname, ino, LINUX_S_ISDIR(inode.i_mode) ? EXT2_FT_DIR : EXT2_FT_REG_FILE)))
		return r;
	if ((r = ext2fs_unlink(v->fs, fparent, fname, ino, 0)))
		return r;
	if (LINUX_S_ISDIR(inode.i_mode) && fparent != tparent) {
		struct ext2_inode p;
		/* Fix '..' and the parents' link counts */
		r = ext2fs_unlink(v->fs, ino, "..", fparent, 0);
		if (r == 0)
			r = ext2fs_link(v->fs, ino, "..", tparent, EXT2_FT_DIR);
		if (r)
			return r;
		if (ext2fs_read_inode(v->fs, fparent, &p) == 0) {
			p.i_links_count--;
			ext2fs_write_inode(v->fs, fparent, &p);
		}
		if (ext2fs_read_inode(v->fs, tparent, &p) == 0) {
			p.i_links_count++;
			ext2fs_write_inode(v->fs, tparent, &p);
		}
	}
	return 0;
}
