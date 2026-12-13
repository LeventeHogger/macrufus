/* config.h for Rufus' ext2fs (e2fsprogs subset) built on macOS (Darwin, little-endian arm64/x86_64). */
#ifndef MACRUFUS_EXT2FS_CONFIG_H
#define MACRUFUS_EXT2FS_CONFIG_H

#define MACRUFUS 1

/* SwiftPM debug builds pass -DDEBUG=1, which would compile e2fsprogs' test programs (main()) */
#undef DEBUG

#define HAVE_UNISTD_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_PARAM_H 1
#define HAVE_ERRNO_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_POSIX_MEMALIGN 1
#define HAVE_GETHOSTNAME 1
#define HAVE_SRANDOM 1
#define HAVE_STRNLEN 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1

#define SIZEOF_SHORT 2
#define SIZEOF_INT 4
#define SIZEOF_LONG 8
#define SIZEOF_LONG_LONG 8

/* Multiple mount protection is not used by Rufus */
#undef CONFIG_MMP

#endif
