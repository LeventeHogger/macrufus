/* config.h for libcdio as bundled by Rufus 4.16 (src/libcdio/config.h), adapted for macOS (MacRufus).
 * Same feature set as the Rufus build: Joliet + Rock Ridge, no iconv (the UCS-2BE conversion that Rufus
 * does with WideCharToMultiByte is reproduced in driver/utf8.c for __APPLE__). */
/* "[0]" as <cdio/iso9660.h> defaults to: Swift imports the public headers without this file, and the
 * flexible "[]" Rufus uses changes sizeof(iso9660_stat_t), so both sides must agree. */
#define EMPTY_ARRAY_SIZE 0
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_FSEEKO 1
#define HAVE_FTRUNCATE 1
#define DO_NOT_WANT_COMPATIBILITY /**/
#define HAVE_INTTYPES_H 1
#define HAVE_JOLIET 1
#define HAVE_LIMITS_H 1
#define HAVE_MEMCPY 1
#define HAVE_MEMORY_H 1
#define HAVE_MEMSET 1
#define HAVE_RAND 1
#define HAVE_ROCK 1
#define HAVE_SNPRINTF 1
#define HAVE_VSNPRINTF 1
#define HAVE_STDARG_H 1
#define HAVE_STDBOOL_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDIO_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRDUP 1
#define HAVE_STRNDUP 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_TZNAME 1
#define HAVE_TZSET 1
#define HAVE_TIMEGM 1
#define HAVE_GMTIME_R 1
#define HAVE_LOCALTIME_R 1
#define HAVE_UNISTD_H 1
#define LIBCDIO_CONFIG_H 1
#define STDC_HEADERS 1
/* macOS off_t is always 64 bit */
#define _FILE_OFFSET_BITS 64
#define HAVE_SETENV 1
#define HAVE_UNSETENV 1
#define HAVE_S_ISLNK 1
#define HAVE_S_ISSOCK 1
