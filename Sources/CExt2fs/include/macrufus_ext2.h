/*
 * MacRufus C API over Rufus' ext2fs (e2fsprogs subset): FormatExtFs() port and a small file writer.
 * Copyright © 2026 MacRufus contributors; FormatExtFs() logic © Pete Batard (Rufus, GPLv3).
 */
#ifndef MACRUFUS_EXT2_H
#define MACRUFUS_EXT2_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Log sink for uprintf()/com_err() (one line, no trailing newline). */
typedef void (*mr_ext_log_fn)(void *ctx, const char *msg);
/* Progress (UpdateProgressWithInfo(OP_FORMAT, MSG_217, cur, max)); return non-zero to cancel. */
typedef int (*mr_ext_progress_fn)(void *ctx, uint64_t cur, uint64_t max);
void mr_ext_set_callbacks(mr_ext_log_fn log, mr_ext_progress_fn progress, void *ctx);

/* Rufus FP_* flags used by FormatExtFs() */
#define MR_EXT_FP_QUICK                    0x00000002
#define MR_EXT_FP_CREATE_PERSISTENCE_CONF  0x00000020

/*
 * FormatExtFs(): fs_name is "ext2", "ext3" or "ext4"; block_size 0 = default. Returns 0 on success, otherwise a
 * Rufus status (RUFUS_ERROR(win32 error)) as FormatExtFs() leaves in ErrorStatus.
 */
uint32_t mr_ext_format(const char *device, uint32_t block_size, const char *fs_name, const char *label, uint32_t flags);

/* GetExtFsLabel(): copies the label (≤ 16 bytes + NUL) into out[17]. Returns 0 on success. */
int mr_ext_label(const char *device, char out[17]);

/* Error text for an errcode_t (format_ext.c error_message()). */
const char *mr_ext_error_message(long code);

typedef struct mr_ext mr_ext;
typedef struct mr_ext_file mr_ext_file;

/* All functions returning long return 0 or an errcode_t (errno values or EXT2_ET_*). */
mr_ext *mr_ext_open(const char *device, int readonly, long *err);
long mr_ext_close(mr_ext *v);
long mr_ext_mkdir(mr_ext *v, const char *path);
mr_ext_file *mr_ext_create(mr_ext *v, const char *path, long *err);
mr_ext_file *mr_ext_open_file(mr_ext *v, const char *path, long *err);
long mr_ext_write(mr_ext_file *f, const void *buf, size_t len);
/* Returns bytes read (0 at end) or -1 with *err set. */
long long mr_ext_read(mr_ext_file *f, void *buf, size_t len, long *err);
long mr_ext_file_close(mr_ext_file *f);
long mr_ext_set_times(mr_ext *v, const char *path, int64_t atime, int64_t mtime, int64_t ctime);
/* 0 = missing, 1 = file, 2 = directory */
int mr_ext_exists(mr_ext *v, const char *path);
long mr_ext_unlink(mr_ext *v, const char *path);
long mr_ext_rename(mr_ext *v, const char *from, const char *to);

#ifdef __cplusplus
}
#endif
#endif
