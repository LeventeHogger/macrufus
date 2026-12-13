/*
 * MacRufus: thin wrappers over wimlib's registry hive parser (see include/macrufus_wimlib.h).
 *
 * This program is free software; you can redistribute it and/or modify it under the terms of the GNU General
 * Public License as published by the Free Software Foundation; either version 3 of the License, or (at your
 * option) any later version.
 */
#ifdef HAVE_CONFIG_H
#include "config.h"
#endif
#include <stdlib.h>

#include "macrufus_wimlib.h"
#include "wimlib.h"
#include "wimlib/registry.h"

/* The parser compares names through wimlib's upcase table, which wimlib_global_init() fills in. The first
 * initialisation wins: the same flags as WimFile's (RufusCore/WimLib.swift), so the order does not matter. */
static void mr_init(void)
{
	wimlib_global_init(WIMLIB_INIT_FLAG_DEFAULT_CASE_INSENSITIVE);
}

int mr_hive_validate(const void *hive, size_t size)
{
	mr_init();
	return hive_validate(hive, size);
}

int mr_hive_get_string(const void *hive, const char *key, const char *value_name, char **value)
{
	mr_init();
	return hive_get_string((const struct regf *)hive, key, value_name, value);
}

int mr_hive_get_number(const void *hive, const char *key, const char *value_name, int64_t *value)
{
	s64 v = 0;
	int r;

	mr_init();
	r = hive_get_number((const struct regf *)hive, key, value_name, &v);
	*value = v;
	return r;
}

int mr_hive_list_subkeys(const void *hive, const char *key, char ***subkeys)
{
	mr_init();
	return hive_list_subkeys((const struct regf *)hive, key, subkeys);
}

void mr_hive_free_subkeys(char **subkeys)
{
	hive_free_subkeys_list(subkeys);
}
