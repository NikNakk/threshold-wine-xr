// SPDX-License-Identifier: LGPL-2.1-or-later
#include "config.h"
#include "openxr_private.h"
#include <stdlib.h>
#include <string.h>

static void *ptr32(uint32_t address) { return (void *)(uintptr_t)address; }
static NTSTATUS invalid(XrResult *result) { *result = XR_ERROR_VALIDATION_FAILURE; return 0; }
#include "wow64_generated.h"
