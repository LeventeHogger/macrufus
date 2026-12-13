/* MacRufus: <malloc.h> / _mm_malloc stand-ins for compiling Rufus' libfat on macOS. */
#ifndef CSYSLINUX_COMPAT_MALLOC_H
#define CSYSLINUX_COMPAT_MALLOC_H
#include <stdlib.h>
static inline void *_mm_malloc(size_t size, size_t align)
{
	void *p = NULL;
	return (posix_memalign(&p, align < sizeof(void*) ? sizeof(void*) : align, size) == 0) ? p : NULL;
}
static inline void _mm_free(void *p) { free(p); }
#endif
