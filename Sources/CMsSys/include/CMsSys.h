/*
 * MacRufus: umbrella header for Rufus' ms-sys (src/ms-sys), compiled for macOS.
 * The ms-sys calls take a FILE* that is really a FAKE_FD { _handle, _offset } (file.h);
 * on macOS `_handle` carries a POSIX file descriptor.
 */
#ifndef CMSSYS_H
#define CMSSYS_H

#include <stdio.h>
#include <stdint.h>
#include "file.h"
#include "br.h"
#include "fat12.h"
#include "fat16.h"
#include "fat32.h"
#include "ntfs.h"
#include "partition_info.h"

/* Receives the messages ms-sys prints with uprintf() (NULL: stderr). */
extern void (*ms_sys_log)(const char *msg);
/* Non-zero once the user cancelled (Rufus' ErrorStatus == ERROR_CANCELLED), for WriteFileWithRetry() (NULL: never). */
extern int (*ms_sys_cancelled)(void);

static inline FAKE_FD ms_sys_fd(int fd, uint64_t offset) { FAKE_FD f = { (void*)(intptr_t)fd, offset }; return f; }
static inline FILE *ms_sys_fp(FAKE_FD *f) { return (FILE*)(void*)f; }

#endif
