/* MacRufus: variadic printf_t for Bled that forwards formatted lines to a plain callback (Swift). */
#include <stdarg.h>
#include <stdio.h>
#include "bled.h"

void (*bled_mac_log_cb)(const char* line) = NULL;

void bled_mac_printf(const char* format, ...)
{
	char buf[1024];
	va_list ap;
	va_start(ap, format);
	vsnprintf(buf, sizeof(buf), format, ap);
	va_end(ap);
	if (bled_mac_log_cb != NULL)
		bled_mac_log_cb(buf);
}

int bled_mac_init(uint32_t buffer_size, write_t write_function, progress_t progress_function, switch_t switch_function,
	unsigned long* cancel_request)
{
	return bled_init(buffer_size, bled_mac_printf, NULL, write_function, progress_function, switch_function, cancel_request);
}
