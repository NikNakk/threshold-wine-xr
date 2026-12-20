// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winbase.h"
#ifndef __cplusplus
#include "wine/debug.h"
#include "wine/list.h"
#endif
#include "winternl.h"
#ifdef __cplusplus
extern "C" {
#endif
#include "wine/unixlib.h"
#ifdef __cplusplus
}
#endif
#include <d3d11.h>
#include <vulkan/vulkan_core.h>
#ifdef __cplusplus
extern "C" {
#endif
#include "wineopenxr.h"
#include "loader_thunks.h"
#include "mndx_display_distortion.h"
#include "foveation_d3d11.h"
#ifdef __cplusplus
}
#endif
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
struct openxr_func { const char *name; void *func; };
#ifdef __cplusplus
extern "C" {
#endif
extern void *wine_xr_get_instance_proc_addr(const char *name);
#ifdef __cplusplus
}
#endif
struct is_available_instance_function_openxr_params {
    XrInstance instance;
    const char *name;
    XrResult ret;
};

// win32_time_enabled: XR_KHR_win32_convert_performance_counter_time, served
// by the native XR_KHR_convert_timespec_time functions below.
typedef struct { XrInstance host_instance; void *required_metal_device; uint32_t d3d11_enabled; uint32_t vulkan_enabled, vulkan2_enabled;
    uint32_t vulkan_requirements_called; VkInstance vulkan_instance; VkPhysicalDevice vulkan_physical;
    uint32_t win32_time_enabled; void *native_timespec_to_time; void *native_time_to_timespec;
    uint32_t display_distortion_enabled; // XR_MNDX_display_distortion, passed through natively
    uint32_t refresh_rate_enabled; // XR_FB_display_refresh_rate, passed through natively
    uint32_t quad_views_enabled; // XR_VARJO_quad_views, passed through natively
    uint32_t depth_layers_enabled; // XR_KHR_composition_layer_depth
    uint32_t visibility_mask_enabled; // XR_KHR_visibility_mask, passed through natively
    uint32_t foveation_extensions, foveation_d3d11_enabled;
    void *native_get_foveation_metal;
    void *native_lookup_foveation_extent;
    uint32_t monado_foveation_provider;
    uint32_t gaze_foveation; // MWXR_GAZE_FOVEATION: bridge-built rate maps centred on Monado gaze
} wine_XrInstance;
typedef struct { XrSession host_session; wine_XrInstance *instance; void *metal_device;
    void *metal_queue; void *metal_event; uint64_t fence_value; void *graphics; uint32_t vulkan;
    void *vk_auto_depth;
} wine_XrSession;
// copy_source/copy_target are set only for the duration of a release that
// uses an explicit graphics copy fallback (native MTLTexture objects).
typedef struct { XrSwapchain host_swapchain; wine_XrSession *session; XrSwapchainCreateInfo info;
    void *graphics; void *copy_source, *copy_target;
    uint32_t monado_profile_applied; // fixed implicit policy is installed once per swapchain
    void *capture_texture; // native MTLTexture being released, for MWXR_CAPTURE_DIR
} wine_XrSwapchain;
#ifdef _WIN64
static inline wine_XrInstance *wine_instance_from_handle(XrInstance h) { return (wine_XrInstance *)h; }
static inline wine_XrSession *wine_session_from_handle(XrSession h) { return (wine_XrSession *)h; }
static inline wine_XrSwapchain *wine_swapchain_from_handle(XrSwapchain h) { return (wine_XrSwapchain *)h; }
#endif
#define UNIX_CALL(name, params) WINE_UNIX_CALL(unix_##name, params)
