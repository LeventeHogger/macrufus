/*
 * MacRufus: WIM files that are not files of their own. Rufus patches wimlib (wim.c open_iso_wim_file()) so that a
 * WIM named "image|path" is read inside the ISO through libcdio; MacRufus keeps wimlib free of libcdio and asks a
 * resolver registered by the app instead (RufusCore WimFile, which reads the ISO with the same libcdio calls).
 *
 * GPLv3 or later (as wimlib).
 */
#ifdef HAVE_CONFIG_H
#  include "config.h"
#endif

#include <stdatomic.h>

#include "wimlib/file_io.h"
#include "wimlib/util.h"
#include "macrufus_wimlib.h"

static _Atomic(mr_wim_resolver) resolver;

void
mr_wim_set_resolver(mr_wim_resolver r)
{
	atomic_store(&resolver, r);
}

int
mr_wim_resolve(const char *filename, struct filedes *fd_ret)
{
	mr_wim_resolver r = atomic_load(&resolver);
	struct mr_wim_source src = { 0 };

	if (r == NULL || r(filename, &src) != 0 || src.pread == NULL)
		return -1;
	filedes_init(fd_ret, -2);
	fd_ret->vsrc = MALLOC(sizeof(src));
	if (fd_ret->vsrc == NULL) {
		if (src.close)
			src.close(src.ctx);
		filedes_invalidate(fd_ret);
		return -1;
	}
	*fd_ret->vsrc = src;
	return 0;
}
