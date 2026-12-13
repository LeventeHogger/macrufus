/* Umbrella header for Rufus' bundled libcdio (ISO9660/Joliet/Rock Ridge + UDF) as built for MacRufus. */
/* config.h (used by the libcdio sources) defines these; whoever includes the public headers must agree, or
 * sizeof(iso9660_stat_t) differs (the legacy size/secsize fields). */
#ifndef DO_NOT_WANT_COMPATIBILITY
#define DO_NOT_WANT_COMPATIBILITY 1
#endif
#include <cdio/cdio.h>
#include <cdio/logging.h>
#include <cdio/iso9660.h>
#include <cdio/udf.h>
#include <cdio/rock.h>
#include <cdio/utf8.h>
#include "rufus_iso.h"
