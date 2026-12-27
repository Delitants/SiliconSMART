// SPDX-License-Identifier: GPL-2.0-or-later
#include <stdint.h>
// Runs only the installed, root-owned SiliconSMART helper. Caller frees result.
char *silicon_authorized_request(const char *action, const char *disk,
                                const char *identity, const char *mode, int32_t *status);
