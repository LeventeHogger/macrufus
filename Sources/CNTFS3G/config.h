/* config.h for the MacRufus build of libntfs-3g + mkntfs (macOS, no FUSE). Hand-written equivalent of what
 * ntfs-3g's configure produces on Darwin for "--disable-ntfs-3g --disable-plugins --enable-mkntfs". */
#ifndef MACRUFUS_NTFS3G_CONFIG_H
#define MACRUFUS_NTFS3G_CONFIG_H

#define PACKAGE "ntfs-3g"
#define PACKAGE_NAME "ntfs-3g"
#define PACKAGE_VERSION "2026.11.30"
#define VERSION "2026.11.30"

#define HAVE_CTYPE_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_GETOPT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_LIBGEN_H 1
#define HAVE_LIMITS_H 1
#define HAVE_LOCALE_H 1
#define HAVE_MACHINE_ENDIAN_H 1
#define HAVE_STDARG_H 1
#define HAVE_STDDEF_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDIO_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_SYSLOG_H 1
#define HAVE_SYS_DISK_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_MOUNT_H 1
#define HAVE_SYS_PARAM_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_TIME_H 1
#define HAVE_UNISTD_H 1
#define HAVE_WCHAR_H 1

#define HAVE_CLOCK_GETTIME 1
#define HAVE_DAEMON 1
#define HAVE_FFS 1
#define HAVE_GETTIMEOFDAY 1
#define HAVE_MBSINIT 1
#define HAVE_REALPATH 1
#define HAVE_STRSEP 1

#define WORDS_LITTLEENDIAN 1
#define ENABLE_UUID 1

/* MacRufus: mkntfs.c is built as a library function (mkntfs_main), see its MACRUFUS blocks */
#define MACRUFUS 1

#endif
