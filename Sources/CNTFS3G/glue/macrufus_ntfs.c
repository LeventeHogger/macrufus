/*
 * MacRufus: C API over libntfs-3g (see include/macrufus_ntfs.h).
 *
 * This program is free software; you can redistribute it and/or modify it under the terms of the GNU General
 * Public License as published by the Free Software Foundation; either version 2 of the License, or (at your
 * option) any later version.
 */
#ifdef HAVE_CONFIG_H
#include "config.h"
#endif
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "types.h"
#include "layout.h"
#include "volume.h"
#include "inode.h"
#include "attrib.h"
#include "dir.h"
#include "bitmap.h"
#include "mft.h"
#include "reparse.h"
#include "security.h"
#include "param.h"
#include "ea.h"
#include "runlist.h"
#include "unistr.h"
#include "logging.h"
#include "misc.h"

#include "macrufus_ntfs.h"

/* ---- logging ---- */

static mr_log_fn g_log_fn;
static void *g_log_ctx;

static int mr_log_handler(const char *function, const char *file, int line, u32 level, void *data,
			  const char *format, va_list args)
{
	char buf[1024];
	int n = vsnprintf(buf, sizeof(buf), format, args);
	if (level & NTFS_LOG_LEVEL_PERROR) {
		size_t l = strlen(buf);
		snprintf(buf + l, sizeof(buf) - l, ": %s", strerror(errno));
	}
	if (g_log_fn)
		g_log_fn(g_log_ctx, level, buf);
	return n;
}

void mr_ntfs_set_log(mr_log_fn fn, void *ctx)
{
	g_log_fn = fn;
	g_log_ctx = ctx;
	ntfs_log_set_handler(fn ? mr_log_handler : ntfs_log_handler_null);
	ntfs_log_set_levels(NTFS_LOG_LEVEL_QUIET | NTFS_LOG_LEVEL_INFO | NTFS_LOG_LEVEL_PROGRESS |
			    NTFS_LOG_LEVEL_WARNING | NTFS_LOG_LEVEL_ERROR | NTFS_LOG_LEVEL_PERROR |
			    NTFS_LOG_LEVEL_CRITICAL);
}

void mr_ntfs_add_log_levels(uint32_t levels)
{
	ntfs_log_set_levels(levels);
}

extern int mkntfs_main(int argc, char *argv[]);

int mr_mkntfs(int argc, char **argv)
{
	return mkntfs_main(argc, argv);
}

/* Size of the descriptors below: header, DACL with one ACE, owner S-1-5-32-544, group S-1-5-21-a-b-c-513 */
#define MR_SD_SIZE (20 + 28 + 16 + 28)

struct mr_ntfs {
	ntfs_volume *vol;
	le32 securid[2];	/* $Secure ids of the descriptors of new files [0] and directories [1] */
	u8 sd[2][MR_SD_SIZE];	/* those descriptors (mr_sd_init) */
};

/*
 * The security descriptors ntfs.sys gives the files [0] and directories [1] it creates on a volume Windows' format
 * made (whose root allows Everyone full control, inherited by objects and containers): the root's ACE without
 * inheritance flags on files and with them on directories, then the owner and group of the creating token.
 * Measured in WinPE, whose processes run as SYSTEM; Rufus on a desktop runs elevated as an administrator, so its
 * objects get the owner BUILTIN\Administrators and the group "None" of that Windows installation
 * (S-1-5-21-<machine>-513). The machine part is the one mr_ntfs_set_machine_sid() set (one per computer, as Windows
 * draws it at setup), else random for the volume.
 */
static u32 mr_machine_sid[3];
static int mr_machine_sid_set;

void mr_ntfs_set_machine_sid(uint32_t a, uint32_t b, uint32_t c)
{
	mr_machine_sid[0] = a;
	mr_machine_sid[1] = b;
	mr_machine_sid[2] = c;
	mr_machine_sid_set = 1;
}

static void mr_sd_init(mr_ntfs *v)
{
	static const u8 head[20 + 28] = {
		0x01, 0x00, 0x04, 0x80, 0x30, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x14, 0x00, 0x00, 0x00, 0x02, 0x00, 0x1c, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14, 0x00,
		0xff, 0x01, 0x1f, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00 };
	static const u8 owner[16] = {
		0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x20, 0x00, 0x00, 0x00, 0x20, 0x02, 0x00, 0x00 };
	u8 group[28] = { 0x01, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x15, 0x00, 0x00, 0x00 };
	int i;
	for (i = 0; i < 3; i++) {
		le32 sub = cpu_to_le32(mr_machine_sid_set ? mr_machine_sid[i] : arc4random());
		memcpy(group + 12 + 4 * i, &sub, 4);
	}
	group[24] = 0x01;	/* RID 513 */
	group[25] = 0x02;
	for (i = 0; i < 2; i++) {
		memcpy(v->sd[i], head, sizeof(head));
		memcpy(v->sd[i] + sizeof(head), owner, sizeof(owner));
		memcpy(v->sd[i] + sizeof(head) + sizeof(owner), group, sizeof(group));
	}
	v->sd[1][29] = 0x03;	/* OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE */
}

static le32 mr_securid(mr_ntfs *v, int dir)
{
	if (!v->securid[dir] && v->vol->ntfssys)
		v->securid[dir] = ntfs_macrufus_securid(v->vol,
			(const SECURITY_DESCRIPTOR_RELATIVE *)v->sd[dir], MR_SD_SIZE);
	return v->securid[dir];
}

struct mr_ntfs_file {
	ntfs_inode *ni;
	ntfs_attr *na;
	s64 pos;
	int writing;
	int sized;	/* the size was set or data written: ntfs.sys stamps the file when it is closed */
};

mr_ntfs *mr_ntfs_mount(const char *device, int readonly)
{
	mr_ntfs *v = calloc(1, sizeof(*v));
	if (!v)
		return NULL;
	v->vol = ntfs_mount(device, readonly ? NTFS_MNT_RDONLY : 0);
	if (!v->vol) {
		int err = errno;
		free(v);
		errno = err;
		return NULL;
	}
	/* Resolve paths like Windows does ("efi/boot" finds "EFI/Boot"); names keep the case they are created with */
	if (ntfs_set_ignore_case(v->vol))
		ntfs_log_error("Could not set case-insensitive lookups\n");
	/* Like Windows, files and directories created in a compressed directory are compressed */
	NVolSetCompression(v->vol);
	/* Files get the descriptors, attributes, records and clusters ntfs.sys gives them (VENDOR.md) */
	if (!readonly) {
		v->vol->ntfssys = 1;
		mr_sd_init(v);
		v->vol->ntfssys_tick_phase = sle64_to_cpu(ntfs_current_time()) % 156250;
	}
	return v;
}

int mr_ntfs_umount(mr_ntfs *v)
{
	int r = ntfs_umount(v->vol, FALSE);
	free(v);
	return r;
}

const char *mr_ntfs_label(mr_ntfs *v)
{
	return v->vol->vol_name;
}

/* "a/b/c" → inode of "a/b/c" (NULL path or "" = root) */
static ntfs_inode *lookup(ntfs_volume *vol, const char *path)
{
	char *p;
	ntfs_inode *ni;
	if (!path || !*path || !strcmp(path, "/"))
		return ntfs_inode_open(vol, FILE_root);
	p = malloc(strlen(path) + 2);
	if (!p)
		return NULL;
	p[0] = '/';
	strcpy(p + 1, path[0] == '/' ? path + 1 : path);
	ni = ntfs_pathname_to_inode(vol, NULL, p);
	free(p);
	return ni;
}

/* Split "a/b/c" into the parent's inode and the last component as UTF-16. */
static ntfs_inode *parent_and_name(ntfs_volume *vol, const char *path, ntfschar **uname, int *ulen)
{
	const char *slash = strrchr(path, '/');
	const char *name = slash ? slash + 1 : path;
	ntfs_inode *dir;
	if (!*name) {
		errno = EINVAL;
		return NULL;
	}
	if (slash) {
		char *parent = strndup(path, (size_t)(slash - path));
		if (!parent)
			return NULL;
		dir = lookup(vol, parent);
		free(parent);
	} else {
		dir = lookup(vol, NULL);
	}
	if (!dir)
		return NULL;
	*uname = NULL;
	*ulen = ntfs_mbstoucs(name, uname);
	if (*ulen <= 0 || *ulen > NTFS_MAX_NAME_LEN) {
		int err = *ulen > 0 ? ENAMETOOLONG : errno;
		free(*uname);
		ntfs_inode_close(dir);
		errno = err;
		return NULL;
	}
	return dir;
}

int mr_ntfs_mkdir(mr_ntfs *v, const char *path)
{
	ntfschar *uname;
	int ulen;
	ntfs_inode *ni, *dir;

	ni = lookup(v->vol, path);
	if (ni) {
		ntfs_inode_close(ni);
		errno = EEXIST;
		return -1;
	}
	dir = parent_and_name(v->vol, path, &uname, &ulen);
	if (!dir)
		return -1;
	ni = ntfs_create(dir, mr_securid(v, 1), uname, (u8)ulen, S_IFDIR);
	free(uname);
	if (!ni) {
		int err = errno;
		ntfs_inode_close(dir);
		errno = err;
		return -1;
	}
	/* ntfs.sys stamps the directory a name is added to */
	if (v->vol->ntfssys)
		ntfs_inode_update_times(dir, NTFS_UPDATE_MCTIME);
	ntfs_inode_close_in_dir(ni, dir);
	ntfs_inode_close(dir);
	return 0;
}

mr_ntfs_file *mr_ntfs_create(mr_ntfs *v, const char *path, uint64_t size_hint)
{
	ntfschar *uname;
	int ulen, err;
	ntfs_inode *ni, *dir;
	mr_ntfs_file *f;

	ni = lookup(v->vol, path);
	if (!ni) {
		dir = parent_and_name(v->vol, path, &uname, &ulen);
		if (!dir)
			return NULL;
		ni = ntfs_create(dir, mr_securid(v, 0), uname, (u8)ulen, S_IFREG);
		free(uname);
		err = errno;
		if (ni)
			ntfs_inode_update_times(dir, NTFS_UPDATE_MCTIME);
		ntfs_inode_close(dir);
		if (!ni) {
			errno = err;
			return NULL;
		}
	} else if (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) {
		ntfs_inode_close(ni);
		errno = EISDIR;
		return NULL;
	}
	f = calloc(1, sizeof(*f));
	if (!f)
		goto err;
	f->ni = ni;
	f->writing = 1;
	f->na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
	if (!f->na)
		goto err;
	if (f->na->data_size && ntfs_attr_truncate(f->na, 0))
		goto err;
	/*
	 * Rufus creates the files it extracts with CreatePreallocatedFile() (stdio.c), which sets the end of file
	 * before writing: ntfs.sys allocates all of it at once. Upstream's allocator gives up after one pass over its
	 * data zones (ENOSPC on a partly used volume), so without ntfs.sys's allocator the 8 MiB appends that
	 * ntfs_attr_pwrite() makes allocate the file instead.
	 */
	if (v->vol->ntfssys && size_hint && ntfs_attr_truncate_solid(f->na, (s64)size_hint))
		goto err;
	f->sized = size_hint != 0;
	return f;
err:
	err = errno;
	if (f && f->na)
		ntfs_attr_close(f->na);
	free(f);
	ntfs_inode_close(ni);
	errno = err;
	return NULL;
}

mr_ntfs_file *mr_ntfs_open(mr_ntfs *v, const char *path)
{
	mr_ntfs_file *f;
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return NULL;
	f = calloc(1, sizeof(*f));
	if (!f || !(f->na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0))) {
		int err = f ? errno : ENOMEM;
		free(f);
		ntfs_inode_close(ni);
		errno = err;
		return NULL;
	}
	f->ni = ni;
	return f;
}

int64_t mr_ntfs_write(mr_ntfs_file *f, const void *buf, int64_t count)
{
	int64_t done = 0;
	while (done < count) {
		s64 n = ntfs_attr_pwrite(f->na, f->pos, count - done, (const char *)buf + done);
		if (n <= 0)
			return done ? done : -1;
		done += n;
		f->pos += n;
		f->sized = 1;
	}
	return done;
}

int64_t mr_ntfs_read(mr_ntfs_file *f, void *buf, int64_t count)
{
	s64 n = ntfs_attr_pread(f->na, f->pos, count, buf);
	if (n > 0)
		f->pos += n;
	return n;
}

int mr_ntfs_close(mr_ntfs_file *f)
{
	int r = 0, err = 0;
	/* A compressed attribute's last compression block is only written by ntfs_attr_pclose() */
	if (f->writing && (f->na->data_flags & ATTR_COMPRESSION_MASK) && ntfs_attr_pclose(f->na)) {
		r = -1;
		err = errno;
	}
	if (!r && f->writing && f->na->data_size != f->pos && ntfs_attr_truncate_solid(f->na, f->pos)) {
		r = -1;
		err = errno;
	}
	if (f->writing && f->sized && f->ni->vol->ntfssys)
		ntfs_inode_update_times(f->ni, NTFS_UPDATE_MCTIME);
	ntfs_attr_close(f->na);
	if (ntfs_inode_close(f->ni) && !r) {
		r = -1;
		err = errno;
	}
	free(f);
	if (r)
		errno = err;
	return r;
}

int mr_ntfs_set_times(mr_ntfs *v, const char *path, int64_t created, int64_t modified, int64_t accessed)
{
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	if (created >= 0)
		ni->creation_time = cpu_to_sle64(created);
	if (modified >= 0) {
		ni->last_data_change_time = cpu_to_sle64(modified);
		ni->last_mft_change_time = cpu_to_sle64(modified);
	}
	if (accessed >= 0)
		ni->last_access_time = cpu_to_sle64(accessed);
	NInoSetDirty(ni);
	NInoFileNameSetDirty(ni);
	return ntfs_inode_close(ni);
}

int mr_ntfs_set_attributes(mr_ntfs *v, const char *path, uint32_t set, uint32_t clear)
{
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	ni->flags = (ni->flags & ~cpu_to_le32(clear)) | cpu_to_le32(set);
	/* SetFileAttributes() changes the MFT change time */
	if (v->vol->ntfssys)
		ntfs_inode_update_times(ni, NTFS_UPDATE_CTIME);
	NInoSetDirty(ni);
	NInoFileNameSetDirty(ni);
	return ntfs_inode_close(ni);
}

int mr_ntfs_set_create_attributes(mr_ntfs *v, const char *path, uint32_t attrs)
{
	ntfs_attr_search_ctx *ctx;
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	ni->flags |= cpu_to_le32(attrs);
	/* The file name in the MFT record has the attributes the file was created with */
	if (v->vol->ntfssys && (ctx = ntfs_attr_get_search_ctx(ni, NULL))) {
		while (!ntfs_attr_lookup(AT_FILE_NAME, NULL, 0, CASE_SENSITIVE, 0, NULL, 0, ctx)) {
			FILE_NAME_ATTR *fn = (FILE_NAME_ATTR *)((u8 *)ctx->attr + le16_to_cpu(ctx->attr->value_offset));
			fn->file_attributes |= cpu_to_le32(attrs);
		}
		ntfs_attr_put_search_ctx(ctx);
		ntfs_inode_mark_dirty(ni);
	}
	NInoSetDirty(ni);
	NInoFileNameSetDirty(ni);
	return ntfs_inode_close(ni);
}

int mr_ntfs_enable_compression(mr_ntfs *v)
{
	ntfs_inode *ni;
	u32 attrib;
	int r, err;
	/* FSCTL_SET_COMPRESSION fails with ERROR_INVALID_FUNCTION on these volumes */
	if (v->vol->major_ver < 3 || v->vol->cluster_size > MAX_COMPRESSION_CLUSTER_SIZE) {
		errno = EOPNOTSUPP;
		return -1;
	}
	ni = ntfs_inode_open(v->vol, FILE_root);
	if (!ni)
		return -1;
	/* The compressed attribute, and the compression flag of the $I30 index root, like Windows sets them */
	attrib = le32_to_cpu(ni->flags | FILE_ATTR_COMPRESSED);
	r = ntfs_set_ntfs_attrib(ni, (const char *)&attrib, sizeof(attrib), 0);
	err = errno;
	if (ntfs_inode_close(ni) && !r) {
		r = -1;
		err = errno;
	}
	if (r)
		errno = err;
	return r;
}

/*
 * Replaces the unnamed data attribute of ni with one holding buf, compressed or not. The flag is set once the old
 * attribute is gone: opening a compressed attribute sets FILE_ATTR_COMPRESSED on the inode again.
 */
static int replace_data(ntfs_inode *ni, const char *buf, s64 size, BOOL compressed)
{
	ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
	int err;

	if (na) {
		if (ntfs_attr_rm(na)) {
			err = errno;
			ntfs_attr_close(na);
			errno = err;
			return -1;
		}
		ntfs_attr_close(na);
	}
	if (compressed)
		ni->flags |= FILE_ATTR_COMPRESSED;
	else
		ni->flags &= ~FILE_ATTR_COMPRESSED;
	if (ntfs_attr_add(ni, AT_DATA, AT_UNNAMED, 0, NULL, 0))
		return -1;
	na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
	if (!na)
		return -1;
	if (ntfs_attr_pwrite(na, 0, size, buf) != size ||
	    ((na->data_flags & ATTR_COMPRESSION_MASK) && ntfs_attr_pclose(na))) {
		err = errno;
		ntfs_attr_close(na);
		errno = err;
		return -1;
	}
	ntfs_attr_close(na);
	return 0;
}

int mr_ntfs_uncompress(mr_ntfs *v, const char *path)
{
	ntfs_inode *ni = lookup(v->vol, path);
	ntfs_attr *na;
	char *buf = NULL;
	s64 size, need, held;
	int err;

	if (!ni)
		return -1;
	if ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) || !(ni->flags & FILE_ATTR_COMPRESSED)) {
		ntfs_inode_close(ni);
		return 0;
	}
	na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
	if (!na)
		goto err;
	size = na->data_size;
	held = NAttrNonResident(na) ? (na->compressed_size + v->vol->cluster_size - 1) >> v->vol->cluster_size_bits : 0;
	need = (size + v->vol->cluster_size - 1) >> v->vol->cluster_size_bits;
	/* Like compact /u on a full volume: a file that would not fit uncompressed stays as it is */
	if (ntfs_volume_get_free_space(v->vol)) {
		ntfs_attr_close(na);
		goto err;
	}
	if (v->vol->free_clusters + held < need) {
		ntfs_attr_close(na);
		errno = ENOSPC;
		goto err;
	}
	buf = malloc(size ? (size_t)size : 1);
	if (!buf || ntfs_attr_pread(na, 0, size, buf) != size) {
		if (!buf)
			errno = ENOMEM;
		ntfs_attr_close(na);
		goto err;
	}
	ntfs_attr_close(na);
	/* Replace the data attribute: a new one is not compressed once the file is not */
	if (replace_data(ni, buf, size, FALSE)) {
		/* Put the data back, compressed as it was, so that a failure never loses the file */
		err = errno;
		if (replace_data(ni, buf, size, TRUE))
			ntfs_log_error("Could not restore the compressed data of %s\n", path);
		NInoSetDirty(ni);
		NInoFileNameSetDirty(ni);
		errno = err;
		goto err;
	}
	free(buf);
	NInoSetDirty(ni);
	NInoFileNameSetDirty(ni);
	return ntfs_inode_close(ni) ? -1 : 1;
err:
	err = errno;
	free(buf);
	ntfs_inode_close(ni);
	errno = err;
	return -1;
}

int mr_ntfs_get_attributes(mr_ntfs *v, const char *path, uint32_t *attrs)
{
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	*attrs = le32_to_cpu(ni->flags);
	if (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)
		*attrs |= 0x10;	/* FILE_ATTRIBUTE_DIRECTORY */
	return ntfs_inode_close(ni);
}

/* The raw $EA attribute (EA_ATTR records) of a file: its size, 0 without EAs, -1 on error. */
int mr_ntfs_get_ea(mr_ntfs *v, const char *path, void *buf, size_t size)
{
	int r;
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	r = ntfs_get_ntfs_ea(ni, buf, size);
	if (r < 0 && errno == ENODATA)
		r = 0;
	ntfs_inode_close(ni);
	return r;
}

int mr_ntfs_exists(mr_ntfs *v, const char *path)
{
	ntfs_inode *ni = lookup(v->vol, path);
	if (!ni)
		return 0;
	ntfs_inode_close(ni);
	return 1;
}

int mr_ntfs_unlink(mr_ntfs *v, const char *path)
{
	ntfschar *uname;
	int ulen;
	ntfs_inode *dir, *ni = lookup(v->vol, path);
	if (!ni)
		return -1;
	dir = parent_and_name(v->vol, path, &uname, &ulen);
	if (!dir) {
		int err = errno;
		ntfs_inode_close(ni);
		errno = err;
		return -1;
	}
	/* ntfs_delete() closes both inodes */
	int r = ntfs_delete(v->vol, path, ni, dir, uname, (u8)ulen);
	free(uname);
	return r;
}

int mr_ntfs_rename(mr_ntfs *v, const char *from, const char *to)
{
	ntfschar *uto, *ufrom;
	int lto, lfrom, r;
	ntfs_inode *ni, *dto, *dfrom;
	u8 *old = NULL;

	ni = lookup(v->vol, from);
	if (!ni)
		return -1;
	/*
	 * Like MoveFile(), fail when the new name exists (lookups ignore case, ntfs_link() does not: it would add a
	 * second name that differs only in case); a new case of the file's own name is no clash
	 */
	dto = lookup(v->vol, to);
	if (dto) {
		r = dto->mft_no != ni->mft_no;
		ntfs_inode_close(dto);
		if (r) {
			ntfs_inode_close(ni);
			errno = EEXIST;
			return -1;
		}
	}
	if (v->vol->ntfssys && !NInoAttrList(ni) && (old = malloc(v->vol->mft_record_size)))
		memcpy(old, ni->mrec, v->vol->mft_record_size);
	dto = parent_and_name(v->vol, to, &uto, &lto);
	if (!dto) {
		int err = errno;
		ntfs_inode_close(ni);
		free(old);
		errno = err;
		return -1;
	}
	r = ntfs_link(ni, dto, uto, (u8)lto);
	free(uto);
	ntfs_inode_close(dto);
	if (r) {
		int err = errno;
		ntfs_inode_close(ni);
		free(old);
		errno = err;
		return -1;
	}
	dfrom = parent_and_name(v->vol, from, &ufrom, &lfrom);
	if (!dfrom) {
		int err = errno;
		ntfs_inode_close(ni);
		free(old);
		errno = err;
		return -1;
	}
	r = ntfs_delete(v->vol, from, ni, dfrom, ufrom, (u8)lfrom);
	free(ufrom);
	/*
	 * ntfs.sys renames by removing the old name, then adding the new one: what is left after the end of the
	 * record is what was there before (libntfs adds first, which leaves the end of the longer record behind).
	 */
	if (!r && old) {
		ntfs_inode *nn = lookup(v->vol, to);
		if (nn) {
			u32 used = le32_to_cpu(nn->mrec->bytes_in_use), size = v->vol->mft_record_size;
			if (used < size) {
				memcpy((u8 *)nn->mrec + used, old + used, size - used);
				ntfs_inode_mark_dirty(nn);
			}
			ntfs_inode_close(nn);
		}
	}
	free(old);
	return r;
}

struct list_ctx {
	mr_dir_fn fn;
	void *ctx;
	int stop;
};

static int list_filldir(void *dirent, const ntfschar *name, const int name_len, const int name_type,
			const s64 pos, const MFT_REF mref, const unsigned dt_type)
{
	struct list_ctx *c = dirent;
	char *s = NULL;
	if (name_type == FILE_NAME_DOS || c->stop)
		return 0;
	if (ntfs_ucstombs(name, name_len, &s, 0) < 0)
		return 0;
	if (strcmp(s, ".") && strcmp(s, "..") && MREF(mref) >= FILE_first_user)
		c->stop = c->fn(c->ctx, s, dt_type == NTFS_DT_DIR);
	free(s);
	return 0;
}

int mr_ntfs_list(mr_ntfs *v, const char *path, mr_dir_fn fn, void *ctx)
{
	s64 pos = 0;
	struct list_ctx c = { fn, ctx, 0 };
	ntfs_inode *ni = lookup(v->vol, path);
	int r;
	if (!ni)
		return -1;
	r = ntfs_readdir(ni, &pos, &c, list_filldir);
	ntfs_inode_close(ni);
	return r;
}

/* ---- consistency check ---- */

static int mr_tbit(const u8 *map, s64 bit) { return (map[bit >> 3] >> (bit & 7)) & 1; }
static void mr_sbit(u8 *map, s64 bit) { map[bit >> 3] |= (u8)(1 << (bit & 7)); }

int mr_ntfs_check(const char *device, int fix, mr_ntfs_check_result *res, mr_progress_fn fn, void *ctx)
{
	ntfs_volume *vol;
	u8 *lcnbmp = NULL, *refmap = NULL, *mftbmp = NULL;
	s64 nr_records, mref, bmpsize, refsize, mftbmpsize;
	int r = -1, last = -1;

	memset(res, 0, sizeof(*res));
	vol = ntfs_mount(device, fix ? 0 : NTFS_MNT_RDONLY);
	if (!vol)
		return -1;
	res->dirty = (vol->flags & VOLUME_IS_DIRTY) ? 1 : 0;

	bmpsize = vol->lcnbmp_na->data_size;
	refsize = (vol->nr_clusters + 7) >> 3;
	mftbmpsize = vol->mftbmp_na->data_size;
	lcnbmp = calloc(1, (size_t)(bmpsize > refsize ? bmpsize : refsize));
	refmap = calloc(1, (size_t)refsize);
	mftbmp = calloc(1, (size_t)mftbmpsize + 1);
	if (!lcnbmp || !refmap || !mftbmp) {
		errno = ENOMEM;
		goto out;
	}
	if (ntfs_attr_pread(vol->lcnbmp_na, 0, bmpsize, lcnbmp) != bmpsize ||
	    ntfs_attr_pread(vol->mftbmp_na, 0, mftbmpsize, mftbmp) != mftbmpsize)
		goto out;

	nr_records = vol->mft_na->initialized_size >> vol->mft_record_size_bits;
	for (mref = 0; mref < nr_records; mref++) {
		ntfs_inode *ni;
		ntfs_attr_search_ctx *actx;
		int pct = (int)(mref * 100 / nr_records);

		if (fn && pct != last) {
			fn(ctx, pct);
			last = pct;
		}
		if ((mref >> 3) >= mftbmpsize || !mr_tbit(mftbmp, mref))
			continue;
		/* Extension records are reached through their base record's attribute list */
		{
			MFT_RECORD *m = NULL;
			int ext = 0;
			if (!ntfs_file_record_read(vol, (MFT_REF)mref, &m, NULL))
				ext = m->base_mft_record != 0;
			free(m);
			if (ext)
				continue;
		}
		/* Records 16-23 are reserved by mkntfs/Windows and may be "in use" without being valid inodes */
		ni = ntfs_inode_open(vol, (MFT_REF)mref);
		if (!ni) {
			if (mref >= 16 && mref < 24)
				continue;
			res->bad_records++;
			continue;
		}
		if (ni->mrec->base_mft_record) {
			ntfs_inode_close(ni);
			continue;
		}
		res->records++;
		actx = ntfs_attr_get_search_ctx(ni, NULL);
		if (!actx) {
			ntfs_inode_close(ni);
			res->bad_records++;
			continue;
		}
		while (!ntfs_attrs_walk(actx)) {
			ATTR_RECORD *a = actx->attr;
			if (a->type == AT_END)
				break;
			if (a->non_resident) {
				runlist_element *rl = ntfs_mapping_pairs_decompress(vol, a, NULL);
				runlist_element *e;
				if (!rl) {
					res->bad_records++;
					continue;
				}
				for (e = rl; e->length; e++) {
					s64 c;
					if (e->lcn < 0)
						continue;
					for (c = e->lcn; c < e->lcn + e->length && c < vol->nr_clusters; c++) {
						if (mr_tbit(refmap, c))
							res->cross_linked++;
						mr_sbit(refmap, c);
						res->clusters_used++;
					}
				}
				free(rl);
			} else if (a->type == AT_FILE_NAME && mref >= FILE_first_user) {
				FILE_NAME_ATTR *fna = (FILE_NAME_ATTR *)((u8 *)a + le16_to_cpu(a->value_offset));
				ntfs_inode *dir = ntfs_inode_open(vol, MREF_LE(fna->parent_directory));
				if (!dir) {
					res->bad_names++;
				} else {
					u64 found = ntfs_inode_lookup_by_name(dir, fna->file_name, fna->file_name_length);
					if (found == (u64)-1 || MREF(found) != (u64)mref)
						res->bad_names++;
					ntfs_inode_close(dir);
				}
			}
		}
		ntfs_attr_put_search_ctx(actx);
		ntfs_inode_close(ni);
	}
	{
		s64 c, run_start = -1;
		for (c = 0; c <= vol->nr_clusters; c++) {
			int used = c < vol->nr_clusters && mr_tbit(lcnbmp, c);
			int ref = c < vol->nr_clusters && mr_tbit(refmap, c);
			if (ref && !used)
				res->not_in_bitmap++;
			if (used && !ref) {
				res->lost++;
				if (run_start < 0)
					run_start = c;
			} else if (run_start >= 0) {
				if (fix && ntfs_bitmap_clear_run(vol->lcnbmp_na, run_start, c - run_start) == 0)
					res->fixed = 1;
				run_start = -1;
			}
		}
	}
	if (fn)
		fn(ctx, 100);
	r = 0;
out:
	{
		int err = errno;
		free(lcnbmp);
		free(refmap);
		free(mftbmp);
		if (ntfs_umount(vol, FALSE) && !r) {
			r = -1;
			err = errno;
		}
		errno = err;
	}
	return r;
}

/*
 * CreateSymbolicLinkU() (iso.c, Rock Ridge symlinks): a Windows symbolic link, i.e. an empty file (or directory)
 * with an IO_REPARSE_TAG_SYMLINK reparse point. Rufus only creates relative links: the target is stored with
 * backslashes and SYMLINK_FLAG_RELATIVE, print name first, then substitute name, like Windows does.
 */
int mr_ntfs_symlink(mr_ntfs *v, const char *path, const char *target, int is_dir)
{
	ntfschar *uname, *utarget = NULL;
	int ulen, tlen, err = 0;
	ntfs_inode *ni, *dir;
	char *t;
	size_t i, size;
	u8 *buf;

	ni = lookup(v->vol, path);
	if (ni) {
		ntfs_inode_close(ni);
		errno = EEXIST;
		return -1;
	}
	t = strdup(target);
	if (!t)
		return -1;
	for (i = 0; t[i]; i++)
		if (t[i] == '/')
			t[i] = '\\';
	tlen = ntfs_mbstoucs(t, &utarget);
	free(t);
	if (tlen <= 0 || tlen > 0x3FF0) {
		free(utarget);
		errno = tlen <= 0 ? errno : ENAMETOOLONG;
		return -1;
	}
	/* REPARSE_POINT header (8) + offsets/lengths (8) + flags (4) + print name + substitute name */
	size = 8 + 12 + 2 * (size_t)tlen * sizeof(ntfschar);
	buf = calloc(1, size);
	if (!buf) {
		free(utarget);
		return -1;
	}
	{
		REPARSE_POINT *rp = (REPARSE_POINT *)buf;
		le16 *f = (le16 *)rp->reparse_data;
		u16 bytes = (u16)(tlen * sizeof(ntfschar));
		rp->reparse_tag = IO_REPARSE_TAG_SYMLINK;
		rp->reparse_data_length = cpu_to_le16((u16)(size - 8));
		f[0] = cpu_to_le16(bytes);	/* substitute name offset */
		f[1] = cpu_to_le16(bytes);	/* substitute name length */
		f[2] = cpu_to_le16(0);		/* print name offset */
		f[3] = cpu_to_le16(bytes);	/* print name length */
		*(le32 *)&f[4] = cpu_to_le32(1);	/* SYMLINK_FLAG_RELATIVE */
		memcpy(rp->reparse_data + 12, utarget, bytes);
		memcpy(rp->reparse_data + 12 + bytes, utarget, bytes);
	}
	free(utarget);
	dir = parent_and_name(v->vol, path, &uname, &ulen);
	if (!dir) {
		free(buf);
		return -1;
	}
	ni = ntfs_create(dir, mr_securid(v, is_dir ? 1 : 0), uname, (u8)ulen, is_dir ? S_IFDIR : S_IFREG);
	if (!ni) {
		err = errno;
		free(uname);
		goto out;
	}
	if (ntfs_set_ntfs_reparse_data(ni, (const char *)buf, size, 0)) {
		/* No link: no empty file or directory under its name either. ntfs_delete() closes both inodes; it was
		   never looked up by path, so its cache entries go by inode number */
		err = errno;
		ntfs_delete(v->vol, NULL, ni, dir, uname, (u8)ulen);
		free(uname);
		free(buf);
		errno = err;
		return -1;
	}
	free(uname);
	ntfs_inode_update_times(dir, NTFS_UPDATE_MCTIME);
	ntfs_inode_close_in_dir(ni, dir);
out:
	ntfs_inode_close(dir);
	free(buf);
	if (err) {
		errno = err;
		return -1;
	}
	return 0;
}

/* Reads a symbolic link's target back ("/"-separated), as NTFS-3G presents it. Caller frees. */
char *mr_ntfs_readlink(mr_ntfs *v, const char *path)
{
	ntfs_inode *ni = lookup(v->vol, path);
	char *r = NULL;

	if (!ni)
		return NULL;
	if (ni->flags & FILE_ATTR_REPARSE_POINT)
		r = ntfs_make_symlink(ni, "");
	ntfs_inode_close(ni);
	return r;
}
