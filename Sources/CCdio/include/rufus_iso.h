/*
 * MacRufus: C glue around Rufus' bundled libcdio + libfat, for the parts of Rufus' iso.c that work at the
 * sector level (iso9660_readfat, HasEfiImgBootLoaders, DumpFatDir). Ported from Rufus 4.16 src/iso.c.
 * Copyright © 2011-2026 Pete Batard <pete@akeo.ie>, GPLv3 or later.
 */
#ifndef RUFUS_ISO_H
#define RUFUS_ISO_H

#include <stdint.h>
#include <stdbool.h>
#include <time.h>
#include <cdio/iso9660.h>

/* Log sink (uprintf). The scanner sets it to collect the Rufus log lines. */
typedef void (*rufus_iso_log_fn)(void* ctx, const char* line);

/* iso.c HasEfiImgBootLoaders(): TRUE if efi_img_path (an El-Torito/FAT image on the ISO) holds /EFI/BOOT/boot<arch>.efi */
bool rufus_has_efi_img_bootloaders(iso9660_t* p_iso, const char* efi_img_path, rufus_iso_log_fn log, void* log_ctx);

/* DumpFatDir() callbacks. Paths are relative to the target root, '/' separated, without a leading '/'. */
typedef struct {
    void* ctx;
    rufus_iso_log_fn log;
    /* CreateDirectoryU(): return 0 on success or if it already exists */
    int (*make_dir)(void* ctx, const char* rel);
    /* PathFileExistsU() */
    int (*exists)(void* ctx, const char* rel);
    /* CreatePreallocatedFile + writes + close: the complete content of a FAT file. Return 0 on success. */
    int (*write_file)(void* ctx, const char* rel, const uint8_t* data, uint32_t size, uint8_t attributes);
} rufus_fat_dump_cb;

/* iso.c DumpFatDir(p_iso, dest, 0): extract every file of efi_img_path that does not already exist on the target.
   Returns true on success (Rufus' BOOL ret). */
bool rufus_dump_fat_dir(iso9660_t* p_iso, const char* efi_img_path, const rufus_fat_dump_cb* cb);

/* Install a libcdio log handler that forwards to `fn` (libcdio_log_handler(), set by rufus.c:3713). With NULL,
   messages are dropped: libcdio's default handler would exit() the process on an error, which Rufus never lets it.
   `fn` and `ctx` apply to the calling thread. */
void rufus_cdio_set_log(rufus_iso_log_fn fn, void* ctx, int min_level);

/* Accessors for iso9660_stat_t fields Swift cannot import (flexible array member, anonymous enum) */
const char* rufus_stat_filename(const iso9660_stat_t* p);
bool rufus_stat_is_dir(const iso9660_stat_t* p);
bool rufus_stat_has_rock(const iso9660_stat_t* p);
time_t rufus_stat_mktime(iso9660_stat_t* p);

#endif
