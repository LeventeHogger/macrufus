/*
 * MacRufus: the globals and callbacks Rufus' syslinux.c provides to libfat/libinstaller,
 * with POSIX I/O instead of the Windows HANDLE calls.
 *
 * Copyright 2012-2024 Pete Batard (syslinux.c), MacRufus port.
 * This program is free software; you can redistribute it and/or modify it under the terms of the
 * GNU General Public License as published by the Free Software Foundation; either version 2 of the
 * License, or (at your option) any later version.
 */
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include "CSyslinux.h"

uint8_t* syslinux_ldlinux_buf[2] = { NULL, NULL };
uint32_t syslinux_ldlinux_len[2];

/* Workaround for 4K support */
uint32_t SECTOR_SHIFT = 9;
uint32_t SECTOR_SIZE = 512;
uint32_t LIBFAT_SECTOR_SHIFT = 9;
uint32_t LIBFAT_SECTOR_SIZE = 512;
uint32_t LIBFAT_SECTOR_MASK = 511;

void (*syslinux_log)(const char *msg) = NULL;

void uprintf(const char* format, ...)
{
	char buf[512];
	va_list ap;
	va_start(ap, format);
	vsnprintf(buf, sizeof(buf), format, ap);
	va_end(ap);
	size_t n = strlen(buf);
	while (n > 0 && buf[n - 1] == '\n')
		buf[--n] = 0;
	if (syslinux_log != NULL)
		syslinux_log(buf);
	else
		fprintf(stderr, "%s\n", buf);
}

void syslinux_set_sector_size(uint32_t sector_size)
{
	/* syslinux.c InstallSyslinux(): 4K sector size workaround */
	SECTOR_SHIFT = 0;
	SECTOR_SIZE = sector_size;
	while (SECTOR_SIZE >>= 1)
		SECTOR_SHIFT++;
	SECTOR_SIZE = sector_size;
	LIBFAT_SECTOR_SHIFT = SECTOR_SHIFT;
	LIBFAT_SECTOR_SIZE = SECTOR_SIZE;
	LIBFAT_SECTOR_MASK = SECTOR_SIZE - 1;
}

/*
 * Wrapper for pread() suitable for libfat (syslinux.c libfat_readfile)
 */
int libfat_readfile(intptr_t pp, void *buf, size_t secsize, libfat_sector_t sector)
{
	ssize_t n = pread((int)pp, buf, secsize, (off_t)(sector * secsize));
	if (n < 0) {
		uprintf("Could not read sector %llu: %s", (unsigned long long)sector, strerror(errno));
		return 0;
	}
	if ((size_t)n != secsize) {
		uprintf("Sector %llu: Read %zd bytes instead of %zu requested", (unsigned long long)sector, n, secsize);
		return 0;
	}
	return (int)secsize;
}

int syslinux_map_fat_file(int fd, const char *name83, libfat_sector_t *sectors, int max_sectors,
	struct libfat_direntry *direntry)
{
	struct libfat_filesystem *lf_fs;
	libfat_sector_t s;
	int32_t cluster;
	int nsectors = 0;

	lf_fs = libfat_open(libfat_readfile, (intptr_t)fd);
	if (lf_fs == NULL) {
		uprintf("Syslinux FAT access error");
		return -1;
	}
	cluster = libfat_searchdir(lf_fs, 0, name83, direntry);
	if (cluster < 0) {
		libfat_close(lf_fs);
		return -1;
	}
	s = libfat_clustertosector(lf_fs, cluster);
	while (s && nsectors < max_sectors) {
		sectors[nsectors++] = s;
		s = libfat_nextsector(lf_fs, s);
	}
	libfat_close(lf_fs);
	return nsectors;
}

/* Swift-friendly accessors for the libinstaller globals */
unsigned char *syslinux_adv_buffer(void)
{
	return syslinux_adv;
}

void syslinux_set_ldlinux(uint8_t *sys, uint32_t sys_len, uint8_t *bss, uint32_t bss_len)
{
	syslinux_ldlinux_buf[0] = sys;
	syslinux_ldlinux_len[0] = sys_len;
	syslinux_ldlinux_buf[1] = bss;
	syslinux_ldlinux_len[1] = bss_len;
}
