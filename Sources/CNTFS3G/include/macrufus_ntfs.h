/*
 * MacRufus: a small C API over libntfs-3g (vendored, no FUSE) for the helper's NTFS formatter and VolumeWriter.
 * Paths are UTF-8, '/'-separated, relative to the volume root. Functions return 0 (or a valid pointer) on
 * success and set errno on failure.
 *
 * GPLv2 or later (as libntfs-3g / mkntfs).
 */
#ifndef MACRUFUS_NTFS_H
#define MACRUFUS_NTFS_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Log callback: libntfs-3g level bits (NTFS_LOG_LEVEL_*) and one formatted message (may lack a newline). */
typedef void (*mr_log_fn)(void *ctx, uint32_t level, const char *msg);
void mr_ntfs_set_log(mr_log_fn fn, void *ctx);
/* Adds NTFS_LOG_LEVEL_* bits (e.g. debug/trace when MACRUFUS_NTFS_TRACE is set). */
void mr_ntfs_add_log_levels(uint32_t levels);

/*
 * WriteFileWithRetry() (Rufus' stdio.c) for every write libntfs-3g makes to the drive: `count` bytes at `off`,
 * returning 0 or an errno. Unset, each write is tried once.
 */
typedef int (*mr_write_fn)(int fd, const void *buf, int64_t count, int64_t off);
void mr_ntfs_set_write(mr_write_fn fn);

/* mkntfs, as its command line (argv[0] is the program name). Returns mkntfs' exit code. */
int mr_mkntfs(int argc, char **argv);


typedef struct mr_ntfs mr_ntfs;
typedef struct mr_ntfs_file mr_ntfs_file;

/* The machine SID (S-1-5-21-a-b-c) in the group of the files later read-write mounts create; random per volume
   until it is set. */
void mr_ntfs_set_machine_sid(uint32_t a, uint32_t b, uint32_t c);

mr_ntfs *mr_ntfs_mount(const char *device, int readonly);
int mr_ntfs_umount(mr_ntfs *v);
/* Volume label (UTF-8, owned by the volume), NULL if none. */
const char *mr_ntfs_label(mr_ntfs *v);

int mr_ntfs_mkdir(mr_ntfs *v, const char *path);              /* one level; EEXIST if present */
mr_ntfs_file *mr_ntfs_create(mr_ntfs *v, const char *path, uint64_t size_hint);
mr_ntfs_file *mr_ntfs_open(mr_ntfs *v, const char *path);
int64_t mr_ntfs_write(mr_ntfs_file *f, const void *buf, int64_t count);
int64_t mr_ntfs_read(mr_ntfs_file *f, void *buf, int64_t count);
int mr_ntfs_close(mr_ntfs_file *f);

/* Times in NTFS units (100 ns since 1601-01-01 UTC); a negative value leaves that time unchanged. */
int mr_ntfs_set_times(mr_ntfs *v, const char *path, int64_t created, int64_t modified, int64_t accessed);
/* FILE_ATTRIBUTE_* bits to set and to clear, as SetFileAttributes() changes them. */
int mr_ntfs_set_attributes(mr_ntfs *v, const char *path, uint32_t set, uint32_t clear);
/* FILE_ATTRIBUTE_* bits a file was created with (CreateFile()), set once it is written. */
int mr_ntfs_set_create_attributes(mr_ntfs *v, const char *path, uint32_t attrs);
int mr_ntfs_get_attributes(mr_ntfs *v, const char *path, uint32_t *attrs);
/*
 * EnableVolumeCompression(): sets the compressed attribute on the root directory (and its index root), so that
 * what is created in it is compressed. -1 with EOPNOTSUPP when the volume cannot be compressed (clusters > 4 KB).
 */
int mr_ntfs_enable_compression(mr_ntfs *v);
/* compact.exe /u on one file: 1 = it was compressed and now is not, 0 = it was not compressed, -1 = error (ENOSPC
 * when it would not fit uncompressed); on error the file keeps its data, compressed. */
int mr_ntfs_uncompress(mr_ntfs *v, const char *path);
/* 1 = exists, 0 = no */
int mr_ntfs_exists(mr_ntfs *v, const char *path);
int mr_ntfs_get_ea(mr_ntfs *v, const char *path, void *buf, size_t size); /* raw $EA: size, 0 if none, -1 */
/* Removes a file or an empty directory. */
int mr_ntfs_unlink(mr_ntfs *v, const char *path);
int mr_ntfs_rename(mr_ntfs *v, const char *from, const char *to);
/* Lists a directory: calls fn for every entry (Win32/POSIX names only, "." and ".." skipped). */
typedef int (*mr_dir_fn)(void *ctx, const char *name, int is_dir);
int mr_ntfs_list(mr_ntfs *v, const char *path, mr_dir_fn fn, void *ctx);

/*
 * Consistency check after the files were written (MacRufus' counterpart of Rufus' "NTFS Fixup" Chkdsk):
 * walks every in-use MFT record, maps the runlists of all non-resident attributes and compares the clusters
 * they use with $Bitmap; checks that every file name is indexed in its parent directory, that $MFTMirr matches
 * $MFT and that the volume is not marked dirty. With fix != 0 the volume is opened read-write and clusters
 * marked in use by $Bitmap but used by no attribute are freed (chkdsk's "free space marked as allocated");
 * NTFSFixup passes 0, as Rufus' Chkdsk does not correct errors.
 */
typedef struct {
	uint64_t records;          /* in-use base MFT records checked */
	uint64_t clusters_used;    /* clusters referenced by attributes */
	uint64_t not_in_bitmap;    /* referenced but free in $Bitmap (corruption) */
	uint64_t lost;             /* marked used in $Bitmap, referenced by nothing */
	uint64_t cross_linked;     /* referenced twice */
	uint64_t bad_names;        /* file names missing from the parent index */
	uint64_t bad_records;      /* records that could not be opened/mapped */
	int dirty;                 /* volume dirty flag */
	int fixed;                 /* lost clusters freed */
} mr_ntfs_check_result;
typedef void (*mr_progress_fn)(void *ctx, int percent);
int mr_ntfs_check(const char *device, int fix, mr_ntfs_check_result *res, mr_progress_fn fn, void *ctx);

/* Windows symbolic link (IO_REPARSE_TAG_SYMLINK, relative) at path; is_dir makes a directory link. */
int mr_ntfs_symlink(mr_ntfs *v, const char *path, const char *target, int is_dir);
/* A symbolic link's target as NTFS-3G resolves it (malloc'ed), or NULL. */
char *mr_ntfs_readlink(mr_ntfs *v, const char *path);

#ifdef __cplusplus
}
#endif
#endif
