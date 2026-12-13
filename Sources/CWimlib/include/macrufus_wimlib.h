/*
 * MacRufus: access to wimlib's read-only registry hive parser (src/registry.c), which wimlib uses to read the
 * SYSTEM and SOFTWARE hives of an image. MacRufus' tests use it as an independent reader of the hives that
 * RufusCore's RegistryHive writes. Key paths are '\'-separated, from the root key; strings are UTF-8.
 *
 * GPLv3 or later (as wimlib).
 */
#ifndef MACRUFUS_WIMLIB_H
#define MACRUFUS_WIMLIB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* All functions return wimlib's enum hive_status: 0 = HIVE_OK. */
int mr_hive_validate(const void *hive, size_t size);
/* REG_SZ value; *value is malloc'ed */
int mr_hive_get_string(const void *hive, const char *key, const char *value_name, char **value);
/* REG_DWORD, REG_DWORD_BIG_ENDIAN or REG_QWORD value */
int mr_hive_get_number(const void *hive, const char *key, const char *value_name, int64_t *value);
/* NULL-terminated array of subkey names; free with mr_hive_free_subkeys() */
int mr_hive_list_subkeys(const void *hive, const char *key, char ***subkeys);
void mr_hive_free_subkeys(char **subkeys);

/*
 * MacRufus: Rufus opens a WIM inside an ISO as "image|path" (its wimlib patch, wim.c open_iso_wim_file()). Here
 * wimlib asks the resolver first for every WIM it opens: it returns 0 and fills *src when it serves `filename`
 * (wimlib then reads only through src->pread, and calls src->close once), nonzero to let wimlib open the path.
 * pread returns the bytes read (0 at the end, -1 on error). Such a WIM is read-only.
 */
struct mr_wim_source {
	void *ctx;
	uint64_t size;
	long (*pread)(void *ctx, void *buf, size_t count, uint64_t offset);
	void (*close)(void *ctx);
};
typedef int (*mr_wim_resolver)(const char *filename, struct mr_wim_source *src);
void mr_wim_set_resolver(mr_wim_resolver resolver);

#ifdef __cplusplus
}
#endif

#endif /* MACRUFUS_WIMLIB_H */
