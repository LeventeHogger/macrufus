/*
 * MacRufus: hand-written config.h for the vendored wimlib 1.14.5: the values its `./configure` produces on
 * macOS, the same on arm64 and x86_64 (no CPU-specific values), plus WITH_NTFS_3G (built against Sources/CNTFS3G);
 * no FUSE (wimlib_mount_image() is a stub).
 */
#define HAVE_ALLOCA_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FDOPENDIR 1
#define HAVE_FLOCK 1
#define HAVE_FSETXATTR 1
#define HAVE_FSTATAT 1
#define HAVE_FUTIMENS 1
#define HAVE_INTTYPES_H 1
#define HAVE_MACHINE_ENDIAN_H 1
#define HAVE_OPENAT 1
#define HAVE_PTHREAD 1
#define HAVE_PTHREAD_PRIO_INHERIT 1
#define HAVE_READLINKAT 1
#define HAVE_STDARG_H 1
#define HAVE_STDDEF_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDIO_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRINGS_H 1
#define HAVE_STRING_H 1
/* <sys/endian.h> is new in recent macOS SDKs; the Xcode 16 SDK does not have it */
#if __has_include(<sys/endian.h>)
#define HAVE_SYS_ENDIAN_H 1
#endif
#define HAVE_SYS_FILE_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_SYSCALL_H 1
#define HAVE_SYS_SYSCTL_H 1
#define HAVE_SYS_TIMES_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_XATTR_H 1
#define HAVE_TIME_H 1
#define HAVE_UNISTD_H 1
#define HAVE_UTIMENSAT 1
#define HAVE_UTIME_H 1
#define PACKAGE "wimlib"
#define PACKAGE_BUGREPORT "https://wimlib.net/forums/"
#define PACKAGE_NAME "wimlib"
#define PACKAGE_STRING "wimlib 1.14.5"
#define PACKAGE_TARNAME "wimlib"
#define PACKAGE_URL ""
#define PACKAGE_VERSION "1.14.5"
#define STDC_HEADERS 1
#define VERSION "1.14.5"

/* Apply to / capture from NTFS volumes with libntfs-3g (Sources/CNTFS3G) */
#define WITH_NTFS_3G 1
