/*
 * MacRufus: create_or_remember_link() is declared in bb_archive.h and called by data_extract_all.c, but Rufus' Bled
 * subset does not include its BusyBox implementation (archival/libarchive/unsafe_symlink_target.c). Rufus only links
 * because its toolchain drops the unreferenced caller; older Apple linkers do not. MacRufus never extracts archives
 * containing links through Bled (zip extraction does not create links), so instead of BusyBox' deferred placeholders
 * a link is created right away, and only when neither its name nor its target can lead out of the extraction
 * directory: no absolute path and no ".." component.
 */
#include <string.h>
#include <unistd.h>
#include "libbb.h"
#include "bb_archive.h"

static int unsafe_link_path(const char* p)
{
	const char* c;
	size_t len;

	if (p == NULL || p[0] == '/' || p[0] == '\\')
		return 1;
	while (*p != 0) {
		c = p;
		while (*p != 0 && *p != '/' && *p != '\\')
			p++;
		len = (size_t)(p - c);
		if (len == 2 && c[0] == '.' && c[1] == '.')
			return 1;
		if (*p != 0)
			p++;
	}
	return 0;
}

void FAST_FUNC create_or_remember_link(llist_t **link_placeholders, const char *target, const char *linkname,
	int hard_link)
{
	(void)link_placeholders;
	if (unsafe_link_path(target) || unsafe_link_path(linkname)) {
		bb_error_msg("skipping unsafe %slink '%s' to '%s'", hard_link ? "hard" : "sym", linkname, target);
		return;
	}
	if ((hard_link ? link(target, linkname) : symlink(target, linkname)) != 0)
		bb_perror_msg("can't create %slink '%s' to '%s'", hard_link ? "hard" : "sym", linkname, target);
}
