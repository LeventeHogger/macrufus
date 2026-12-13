/*
 * MacRufus: sector-level helpers of Rufus' iso.c, on top of the bundled libcdio and libfat.
 * Ported from Rufus 4.16 src/iso.c (iso9660_readfat, HasEfiImgBootLoaders, DumpFatDir).
 * Copyright © 2011-2026 Pete Batard <pete@akeo.ie>
 * Based on libcdio's iso & udf samples: Copyright © 2003-2014 Rocky Bernstein <rocky@gnu.org>
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

#include "config.h"
#include <stdio.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <ctype.h>

#include <cdio/cdio.h>
#include <cdio/logging.h>
#include <cdio/iso9660.h>
#include <cdio/udf.h>
#include "rufus_iso.h"
#include "../libfat/libfat.h"

#ifndef ARRAYSIZE
#define ARRAYSIZE(a) (sizeof(a) / sizeof(*(a)))
#endif
#define MIN(a, b) (((a) < (b)) ? (a) : (b))

// libfat sector size globals (Rufus defines them in syslinux.c; this copy of libfat is private, see libfat.h)
uint32_t LIBFAT_SECTOR_SHIFT = 9;
uint32_t LIBFAT_SECTOR_SIZE = 512;
uint32_t LIBFAT_SECTOR_MASK = 511;

// Needed for UDF ISO access (iso.c)
CdIo_t* cdio_open (const char* psz_source, driver_id_t driver_id) {return NULL;}
void cdio_destroy (CdIo_t* p_cdio) {}

// Is an MBR partition type for a FAT12/FAT16/FAT32 partition?
#define IS_FAT_TYPE(x)            ((x) == 0x01 || (x) == 0x04 || (x) == 0x06 || (x) == 0x0b || (x) == 0x0c || (x) == 0x0e)

static const char* efi_archname[] = { "", "ia32", "x64", "arm", "aa64", "ia64", "riscv64", "loongarch64", "ebc" };

static void logf_(rufus_iso_log_fn log, void* ctx, const char* fmt, ...)
{
	char line[1024];
	va_list ap;
	if (log == NULL)
		return;
	va_start(ap, fmt);
	vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	log(ctx, line);
}

// libcdio_log_handler()
// MacRufus deviation: per thread, so that images scanned at the same time (tests, the app and a helper's
// extraction never share a thread) each get their own messages
static __thread rufus_iso_log_fn cdio_log_fn = NULL;
static __thread void* cdio_log_ctx = NULL;
static __thread int cdio_log_min = CDIO_LOG_WARN;
static void cdio_handler(cdio_log_level_t level, const char* message)
{
	if (cdio_log_fn != NULL && (int)level >= cdio_log_min)
		logf_(cdio_log_fn, cdio_log_ctx, "libcdio: %s", message);
}

static pthread_once_t cdio_handler_once = PTHREAD_ONCE_INIT;
static void cdio_install_handler(void)
{
	cdio_log_set_handler(cdio_handler);
}

void rufus_cdio_set_log(rufus_iso_log_fn fn, void* ctx, int min_level)
{
	cdio_log_fn = fn;
	cdio_log_ctx = ctx;
	cdio_log_min = min_level;
	// libcdio filters on cdio_loglevel_default (CDIO_LOG_WARN) first, then cdio_handler() on cdio_log_min
	pthread_once(&cdio_handler_once, cdio_install_handler);
}

#define ISO_NB_BLOCKS 16
typedef struct {
	iso9660_t*      p_iso;
	lsn_t           lsn;
	libfat_sector_t sec_start;
	// Use a multi block buffer, to improve sector reads
	uint8_t         buf[ISO_BLOCKSIZE * ISO_NB_BLOCKS];
	const char*     efi_img_path;
	rufus_iso_log_fn log;
	void*           log_ctx;
} iso9660_readfat_private;

/*
 * Read sectors from a FAT img file residing on an ISO-9660 filesystem.
 * NB: This assumes that the img file sectors are contiguous on the ISO.
 */
static int iso9660_readfat(intptr_t pp, void *buf, size_t secsize, libfat_sector_t sec)
{
	iso9660_readfat_private* p_private = (iso9660_readfat_private*)pp;

	if (sizeof(p_private->buf) % secsize != 0) {
		logf_(p_private->log, p_private->log_ctx, "iso9660_readfat: Sector size %zu is not a divisor of %zu", secsize, sizeof(p_private->buf));
		return 0;
	}

	if ((sec < p_private->sec_start) || (sec >= p_private->sec_start + sizeof(p_private->buf) / secsize)) {
		// Sector being queried is not in our multi block buffer -> Update it
		p_private->sec_start = (((sec * secsize) / ISO_BLOCKSIZE) * ISO_BLOCKSIZE) / secsize;
		if (iso9660_iso_seek_read(p_private->p_iso, p_private->buf,
			p_private->lsn + (lsn_t)((p_private->sec_start * secsize) / ISO_BLOCKSIZE), ISO_NB_BLOCKS)
			!= ISO_NB_BLOCKS * ISO_BLOCKSIZE) {
			logf_(p_private->log, p_private->log_ctx, "Error reading ISO-9660 file %s at LSN %lu", p_private->efi_img_path,
				(long unsigned int)(p_private->lsn + (p_private->sec_start * secsize) / ISO_BLOCKSIZE));
			return 0;
		}
	}
	memcpy(buf, &p_private->buf[(sec - p_private->sec_start)*secsize], secsize);
	return (int)secsize;
}

// Common init of HasEfiImgBootLoaders() and DumpFatDir()
static iso9660_readfat_private* open_fat_private(iso9660_t* p_iso, const char* efi_img_path, bool check_lba,
	rufus_iso_log_fn log, void* log_ctx)
{
	iso9660_stat_t* p_statbuf;
	iso9660_readfat_private* p_private;

	p_statbuf = iso9660_ifs_stat_translate(p_iso, efi_img_path);
	if (p_statbuf == NULL) {
		logf_(log, log_ctx, "Could not get ISO-9660 file information for file %s", efi_img_path);
		return NULL;
	}
	p_private = malloc(sizeof(iso9660_readfat_private));
	if (p_private == NULL) {
		iso9660_stat_free(p_statbuf);
		return NULL;
	}
	p_private->p_iso = p_iso;
	p_private->lsn = p_statbuf->lsn;
	p_private->sec_start = 0;
	p_private->efi_img_path = efi_img_path;
	p_private->log = log;
	p_private->log_ctx = log_ctx;
	iso9660_stat_free(p_statbuf);
	// Populate our initial buffer
	if (iso9660_iso_seek_read(p_private->p_iso, p_private->buf, p_private->lsn, ISO_NB_BLOCKS) != ISO_NB_BLOCKS * ISO_BLOCKSIZE) {
		logf_(log, log_ctx, "Error reading ISO-9660 file %s at LSN %lu", efi_img_path, (long unsigned int)p_private->lsn);
		free(p_private);
		return NULL;
	}
	// Try to skip to first FAT partition, if working with an MBR partitioned image
	if (p_private->buf[0x1fe] == 0x55 && p_private->buf[0x1ff] == 0xaa &&
		p_private->buf[0x1be] == 0x80 && IS_FAT_TYPE(p_private->buf[0x1c2])) {
		uint32_t lba;
		memcpy(&lba, &p_private->buf[0x1c6], sizeof(lba));
		if (check_lba && lba % 4 != 0) {
			logf_(log, log_ctx, "Error: First MBR partition doesn't map to ISO-9660 sector");
			free(p_private);
			return NULL;
		}
		p_private->lsn += lba / 4;
		if (iso9660_iso_seek_read(p_private->p_iso, p_private->buf, p_private->lsn, ISO_NB_BLOCKS) != ISO_NB_BLOCKS * ISO_BLOCKSIZE) {
			logf_(log, log_ctx, "Error reading ISO-9660 file %s at LSN %lu", efi_img_path, (long unsigned int)p_private->lsn);
			free(p_private);
			return NULL;
		}
	}
	return p_private;
}

/*
 * Returns TRUE if an EFI bootloader exists in the img.
 */
bool rufus_has_efi_img_bootloaders(iso9660_t* p_iso, const char* efi_img_path, rufus_iso_log_fn log, void* log_ctx)
{
	bool ret = false;
	iso9660_readfat_private* p_private = NULL;
	int32_t dc, c;
	struct libfat_filesystem *lf_fs = NULL;
	struct libfat_direntry direntry;
	char bootloader_name[16];
	size_t i, j;

	if ((p_iso == NULL) || (efi_img_path == NULL) || (efi_img_path[0] == 0))
		return false;

	p_private = open_fat_private(p_iso, efi_img_path, true, log, log_ctx);
	if (p_private == NULL)
		goto out;
	lf_fs = libfat_open(iso9660_readfat, (intptr_t)p_private);
	if (lf_fs == NULL) {
		logf_(log, log_ctx, "FAT access error");
		goto out;
	}

	// Navigate to /EFI/BOOT
	if (libfat_searchdir(lf_fs, 0, "EFI        ", &direntry) < 0)
		goto out;
	dc = direntry.entry[26] + (direntry.entry[27] << 8);
	if (libfat_searchdir(lf_fs, dc, "BOOT       ", &direntry) < 0)
		goto out;
	dc = direntry.entry[26] + (direntry.entry[27] << 8);

	for (i = 1; i < ARRAYSIZE(efi_archname); i++) {
		// We consider it unlikely that any bootri#####.efi or bootlo#####.efi files
		// in the /efi/boot/ subdirectory will be anything but 'bootriscv64.efi' and
		// 'bootloongarch64.efi', so we'll use the ~1 LFN shortened names for them.
		snprintf(bootloader_name, sizeof(bootloader_name), "BOOT%c%c%c%cEFI", efi_archname[i][0], efi_archname[i][1],
			strlen(efi_archname[i]) > 4 ? '~' : efi_archname[i][2],
			strlen(efi_archname[i]) > 4 ? '1' : (strlen(efi_archname[i]) > 3 ? efi_archname[i][3] : ' '));
		for (j = 0; bootloader_name[j] != 0; j++)
			bootloader_name[j] = (char)toupper((unsigned char)bootloader_name[j]);
		c = libfat_searchdir(lf_fs, dc, bootloader_name, &direntry);
		if (c > 0) {
			if (!ret)
				logf_(log, log_ctx, "  Detected EFI bootloader(s) (from '%s'):", efi_img_path);
			logf_(log, log_ctx, "  \xe2\x97\x8f 'boot%s.efi'", efi_archname[i]);
			ret = true;
		}
	}

out:
	if (lf_fs != NULL)
		libfat_close(lf_fs);
	free(p_private);
	return ret;
}

// wchar_to_utf8() of a libfat UCS-2/UTF-16 name (one UTF-16 code unit per wchar_t element)
static char* fat_name_to_utf8(const wchar_t* w)
{
	size_t i, j = 0, n;
	char* out;
	for (n = 0; n < 256 && w[n] != 0; n++);
	out = malloc(n * 3 + 1);
	if (out == NULL)
		return NULL;
	for (i = 0; i < n; i++) {
		uint32_t c = (uint32_t)w[i] & 0xFFFF;
		if (c >= 0xD800 && c <= 0xDBFF && i + 1 < n && ((uint32_t)w[i + 1] & 0xFFFF) >= 0xDC00 && ((uint32_t)w[i + 1] & 0xFFFF) <= 0xDFFF) {
			c = 0x10000 + ((c - 0xD800) << 10) + (((uint32_t)w[i + 1] & 0xFFFF) - 0xDC00);
			i++;
		} else if (c >= 0xD800 && c <= 0xDFFF) {
			c = 0xFFFD;
		}
		if (c < 0x80) {
			out[j++] = (char)c;
		} else if (c < 0x800) {
			out[j++] = (char)(0xC0 | (c >> 6)); out[j++] = (char)(0x80 | (c & 0x3F));
		} else if (c < 0x10000) {
			out[j++] = (char)(0xE0 | (c >> 12)); out[j++] = (char)(0x80 | ((c >> 6) & 0x3F));
			out[j++] = (char)(0x80 | (c & 0x3F));
		} else {
			out[j++] = (char)(0xF0 | (c >> 18)); out[j++] = (char)(0x80 | ((c >> 12) & 0x3F));
			out[j++] = (char)(0x80 | ((c >> 6) & 0x3F)); out[j++] = (char)(0x80 | (c & 0x3F));
		}
	}
	out[j] = 0;
	return out;
}

// MacRufus: the directory clusters already dumped. Rufus' DumpFatDir() follows every directory entry, so a
// crafted efi.img whose directories lead back to an ancestor recurses until the stack overflows.
typedef struct {
	int32_t* clusters;
	size_t count, size;
} fat_dir_visited;

// 1: a directory not dumped yet, 0: one already dumped, -1: out of memory
static int fat_dir_visit(fat_dir_visited* v, int32_t cluster)
{
	size_t i;
	int32_t* p;
	for (i = 0; i < v->count; i++)
		if (v->clusters[i] == cluster)
			return 0;
	if (v->count == v->size) {
		p = realloc(v->clusters, (v->size + 64) * sizeof(int32_t));
		if (p == NULL)
			return -1;
		v->clusters = p;
		v->size += 64;
	}
	v->clusters[v->count++] = cluster;
	return 1;
}

static bool dump_fat_dir(struct libfat_filesystem* lf_fs, const rufus_fat_dump_cb* cb, const char* efi_img_path,
	const char* path, int32_t cluster, fat_dir_visited* visited)
{
	uint32_t nent = 0;
	uint8_t* buf;
	uint8_t* data = NULL;
	char *target = NULL, *name = NULL;
	bool ret = false;
	uint32_t size, written;
	libfat_diritem_t diritem = { 0 };
	libfat_dirpos_t dirpos = { cluster, -1, 0 };
	libfat_sector_t s;

	do {
		// MacRufus: at most 65536 entries per directory (a cyclic cluster chain never ends)
		if (++nent > 65536) {
			logf_(cb->log, cb->ctx, "Too many entries in '%s' of '%s'", path, efi_img_path);
			goto out;
		}
		dirpos.cluster = libfat_dumpdir(lf_fs, &dirpos, &diritem);
		if (dirpos.cluster >= 0) {
			name = fat_name_to_utf8(diritem.name);
			target = malloc(strlen(path) + (name == NULL ? 0 : strlen(name)) + 2);
			if ((name == NULL) || (target == NULL)) {
				logf_(cb->log, cb->ctx, "Could not allocate buffer");
				goto out;
			}
			// Rufus: strcpy(target, path); strcat(target, "\\"); strcat(target, name);
			if (path[0] == 0) {
				strcpy(target, name);
			} else {
				strcpy(target, path);
				strcat(target, "/");
				strcat(target, name);
			}
			if (diritem.attributes & 0x10) {
				// Directory => Create directory
				if (cb->make_dir(cb->ctx, target) != 0) {
					logf_(cb->log, cb->ctx, "Could not create directory '%s'", target);
					free(target); target = NULL;
					free(name); name = NULL;
					continue;
				}
				switch (fat_dir_visit(visited, dirpos.cluster)) {
				case 0:
					logf_(cb->log, cb->ctx, "Directory '%s' of '%s' loops back - skipped", target, efi_img_path);
					break;
				case 1:
					if (!dump_fat_dir(lf_fs, cb, efi_img_path, target, dirpos.cluster, visited))
						goto out;
					break;
				default:
					// As Rufus reports a failed allocation in DumpFatDir()
					logf_(cb->log, cb->ctx, "Could not allocate buffer");
					goto out;
				}
			} else if (!cb->exists(cb->ctx, target)) {
				data = malloc(diritem.size == 0 ? 1 : diritem.size);
				if (data == NULL) {
					logf_(cb->log, cb->ctx, "Could not allocate buffer");
					goto out;
				}
				written = 0;
				s = libfat_clustertosector(lf_fs, dirpos.cluster);
				while ((s != 0) && (s < 0xFFFFFFFFULL) && (written < diritem.size)) {
					buf = libfat_get_sector(lf_fs, s);
					if (buf == NULL) {
						logf_(cb->log, cb->ctx, "Could not read '%s' from '%s'", target, efi_img_path);
						goto out;
					}
					size = MIN(LIBFAT_SECTOR_SIZE, diritem.size - written);
					memcpy(&data[written], buf, size);
					written += size;
					s = libfat_nextsector(lf_fs, s);
					// Trust me, you *REALLY* want to invoke libfat_flush() here
					libfat_flush(lf_fs);
				}
				// Rufus preallocates the file to its full size, then writes what the chain provides
				if (written < diritem.size)
					memset(&data[written], 0, diritem.size - written);
				if (cb->write_file(cb->ctx, target, data, diritem.size, diritem.attributes) != 0)
					logf_(cb->log, cb->ctx, "Could not create '%s'", target);
				free(data);
				data = NULL;
			}
			free(target); target = NULL;
			free(name); name = NULL;
		}
	} while (dirpos.cluster >= 0);
	ret = true;

out:
	free(data);
	free(name);
	free(target);
	return ret;
}

bool rufus_dump_fat_dir(iso9660_t* p_iso, const char* efi_img_path, const rufus_fat_dump_cb* cb)
{
	bool ret = false;
	struct libfat_filesystem *lf_fs = NULL;
	iso9660_readfat_private* p_private = NULL;

	if (p_iso == NULL || efi_img_path == NULL || cb == NULL)
		return false;
	p_private = open_fat_private(p_iso, efi_img_path, false, cb->log, cb->ctx);
	if (p_private == NULL)
		goto out;
	lf_fs = libfat_open(iso9660_readfat, (intptr_t)p_private);
	if (lf_fs == NULL) {
		logf_(cb->log, cb->ctx, "FAT access error");
		goto out;
	}
	fat_dir_visited visited = { NULL, 0, 0 };
	if (fat_dir_visit(&visited, 0) > 0)
		ret = dump_fat_dir(lf_fs, cb, efi_img_path, "", 0, &visited);
	else
		logf_(cb->log, cb->ctx, "Could not allocate buffer");
	free(visited.clusters);

out:
	if (lf_fs != NULL)
		libfat_close(lf_fs);
	free(p_private);
	return ret;
}

const char* rufus_stat_filename(const iso9660_stat_t* p) { return p->filename; }
bool rufus_stat_is_dir(const iso9660_stat_t* p) { return p->type == _STAT_DIR; }
bool rufus_stat_has_rock(const iso9660_stat_t* p) { return p->rr.b3_rock == yep; }
time_t rufus_stat_mktime(iso9660_stat_t* p) { return mktime(&p->tm); }
