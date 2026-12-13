/*
 * MacRufus: umbrella header for Rufus' copy of the Syslinux installer (src/syslinux: libfat + libinstaller).
 */
#ifndef CSYSLINUX_H
#define CSYSLINUX_H

#include <stdint.h>
#include <stddef.h>
#include "../libfat/libfat.h"
#include "../libinstaller/syslinux.h"
#include "../libinstaller/syslxfs.h"

/* Receives the messages the installer prints with uprintf() (NULL: stderr). */
extern void (*syslinux_log)(const char *msg);

/* The sector-size globals InstallSyslinux() sets for 4K drives. */
void syslinux_set_sector_size(uint32_t sector_size);

/* syslinux.c libfat_readfile(): `pp` is a POSIX file descriptor of the partition. */
int libfat_readfile(intptr_t pp, void *buf, size_t secsize, libfat_sector_t sector);

/* The FAT branch of InstallSyslinux(): libfat_open, libfat_searchdir(name83) in the root directory,
 * then the cluster chain as a sector list (partition-relative). Returns the number of sectors, -1 on error. */
int syslinux_map_fat_file(int fd, const char *name83, libfat_sector_t *sectors, int max_sectors,
	struct libfat_direntry *direntry);

/* syslinux_adv[] (2 * ADV_SIZE bytes) */
unsigned char *syslinux_adv_buffer(void);
/* syslinux_ldlinux_buf[]/_len[]: the ldlinux.sys (boot_image) and ldlinux.bss (boot_sector) syslinux_patch() and
 * syslinux_make_bootsect() work on. */
void syslinux_set_ldlinux(uint8_t *sys, uint32_t sys_len, uint8_t *bss, uint32_t bss_len);

#endif
