// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
/* Pass-through libMoltenVK.dylib façade: proves where win32u's bare-name dlopen resolves. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <vulkan/vulkan.h>
static void *real;
static PFN_vkGetInstanceProcAddr real_gipa;
static PFN_vkGetDeviceProcAddr real_gdpa;
__attribute__((constructor)) static void init(void)
{
    const char *target = getenv("TXR_FACADE_TARGET");
    real = dlopen(target, RTLD_NOW | RTLD_LOCAL);
    real_gipa = real ? (PFN_vkGetInstanceProcAddr)dlsym(real, "vkGetInstanceProcAddr") : NULL;
    real_gdpa = real ? (PFN_vkGetDeviceProcAddr)dlsym(real, "vkGetDeviceProcAddr") : NULL;
    fprintf(stderr, "txr-facade: loaded, forwarding to %s (%s)\n", target ? target : "(unset)", real ? "ok" : dlerror());
}
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetInstanceProcAddr(VkInstance i, const char *n) { return real_gipa ? real_gipa(i, n) : NULL; }
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetDeviceProcAddr(VkDevice d, const char *n) { return real_gdpa ? real_gdpa(d, n) : NULL; }
