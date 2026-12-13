/*
 * MacRufus: transformer_switch_file() for POSIX paths (bb_archive.h calls this on macOS).
 *
 * Rufus extracts a zip straight to the drive root ("D:"), turning every '/' of an entry name into '\', and Windows
 * then normalises the path: '/' and '\' both separate components, "." vanishes and ".." removes the previous
 * component but never leaves the drive root. On macOS the archive is extracted to a temporary directory first, where
 * a ".." or an absolute name would lead out of it (zip slip). So the entry name gets the same normalisation, relative
 * to dst_dir, and the file is reached with openat() from dst_dir, refusing any symbolic link on the way.
 *
 * With flat staging, each file is written to dst_dir under its sequence number instead: APFS would merge names
 * that NTFS keeps apart (the same name in NFC and NFD), and the caller moves each file onto the target drive as
 * soon as the next one starts.
 *
 * Licensed under GPLv2 or later, like Bled.
 */
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <sys/stat.h>
#include "libbb.h"
#include "bb_archive.h"

/* Normalises `name` into `out` (see above); returns its length, or -1 if it does not fit. */
int bled_mac_normalize_name(const char* name, char* out, size_t size)
{
	size_t n = 0, len;
	const char* c;

	out[0] = 0;
	while (*name != 0) {
		while (*name == '/' || *name == '\\')
			name++;
		if (*name == 0)
			break;
		c = name;
		while (*name != 0 && *name != '/' && *name != '\\')
			name++;
		len = (size_t)(name - c);
		if (len == 1 && c[0] == '.')
			continue;
		if (len == 2 && c[0] == '.' && c[1] == '.') {
			while (n > 0 && out[n - 1] != '/')
				n--;
			if (n > 0)
				n--;
			out[n] = 0;
			continue;
		}
		if (n + (n > 0 ? 1 : 0) + len + 1 > size)
			return -1;
		if (n > 0)
			out[n++] = '/';
		memcpy(&out[n], c, len);
		n += len;
		out[n] = 0;
	}
	return (int)n;
}

static int flat_staging;
static unsigned int flat_index;

void bled_mac_set_flat_staging(int on)
{
	flat_staging = on;
	flat_index = 0;
}

int bled_mac_switch_file(transformer_state_t* xstate)
{
	char rel[MAX_PATH], dst[MAX_PATH];
	char *comp, *slash;
	int len, dfd, nfd, fd, err;
	unsigned int index = flat_index++;

	if (xstate->dst_fd > 0) {
		_close(xstate->dst_fd);
		xstate->dst_fd = -1;
	}
	len = bled_mac_normalize_name(xstate->dst_name, rel, sizeof(rel));
	snprintf(dst, sizeof(dst), "%s/%s", xstate->dst_dir, len < 0 ? xstate->dst_name : rel);
	free(xstate->dst_name);
	xstate->dst_name = NULL;
	if (bled_switch != NULL)
		bled_switch(dst, xstate->bytes_total);
	if (len <= 0) {
		/* Too long, or the drive root itself: CreateFile() fails on Windows too */
		err = (len < 0) ? ENAMETOOLONG : EISDIR;
		bb_error_msg("Could not create '%s' (errno: %d)", dst, err);
		return -err;
	}

	dfd = open(xstate->dst_dir, O_RDONLY | O_DIRECTORY);
	if (dfd < 0) {
		err = errno;
		bb_error_msg("Could not create '%s' (errno: %d)", dst, err);
		return -err;
	}
	if (flat_staging) {
		snprintf(rel, sizeof(rel), "%u", index);
		fd = openat(dfd, rel, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR);
		err = errno;
		close(dfd);
		if (fd < 0) {
			bb_error_msg("Could not create '%s' (errno: %d)", dst, err);
			return -err;
		}
		xstate->dst_fd = fd;
		return 0;
	}
	for (comp = rel; (slash = strchr(comp, '/')) != NULL; comp = slash + 1) {
		*slash = 0;
		if (mkdirat(dfd, comp, 0755) != 0 && errno != EEXIST)
			nfd = -1;
		else
			nfd = openat(dfd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
		err = errno;
		*slash = '/';
		close(dfd);
		if (nfd < 0) {
			bb_error_msg("Could not create '%s' (errno: %d)", dst, err);
			return -err;
		}
		dfd = nfd;
	}
	fd = openat(dfd, comp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, S_IRUSR | S_IWUSR);
	err = errno;
	close(dfd);
	if (fd < 0) {
		bb_error_msg("Could not create '%s' (errno: %d)", dst, err);
		return -err;
	}
	xstate->dst_fd = fd;
	return 0;
}
