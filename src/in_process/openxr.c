// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// Native manual operations. The Khronos loader is linked, as in Proton.
#if 0
#pragma makedep unix
#endif
#include "openxr_private.h"
#include "bridge_log.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
struct openxr_instance_funcs g_xr_host_instance_dispatch_table;
static XrInstance live_instance;
static pthread_mutex_t instance_mutex = PTHREAD_MUTEX_INITIALIZER;

int mw_log_call(void *args)
{
    const struct mw_log_params *params = args;
    size_t length = strlen(params->text);
    for (const char *text = params->text; length;) {
        ssize_t written = write(STDERR_FILENO, text, length);
        if (written <= 0) break;
        text += written;
        length -= (size_t)written;
    }
    return 0;
}

// MWXR_LOG_FILE names a file that fd 2 is appended to from here on; see bridge_log.h.
// A relative name is placed in the Steam game's compatdata folder when there is one, since
// a launcher such as NotProton can name a file but not the folder each game gets.
static void open_log_file(void)
{
    const char *name = getenv("MWXR_LOG_FILE"), *compat = getenv("STEAM_COMPAT_DATA_PATH");
    if (!name || !name[0]) return;
    char path[4096];
    if (name[0] != '/' && compat && compat[0]) snprintf(path, sizeof(path), "%s/%s", compat, name);
    else snprintf(path, sizeof(path), "%s", name);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) { fprintf(stderr, "wineopenxr: cannot open MWXR_LOG_FILE %s\n", path); return; }
    if (fd != STDERR_FILENO) { dup2(fd, STDERR_FILENO); close(fd); }
    char stamp[32] = "";
    time_t now = time(NULL);
    struct tm local;
    if (localtime_r(&now, &local)) strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &local);
    fprintf(stderr, "=== wineopenxr log %s ===\n", stamp);
}

NTSTATUS init_openxr(void *args)
{
    open_log_file();
    // One prefix serves Rosetta and FEX tools, so it names Monado's client for each: the
    // arm64 half (FEX) takes MWXR_NATIVE_RUNTIME_JSON_ARM64 when it is set.
    const char *manifest = getenv("MWXR_NATIVE_RUNTIME_JSON");
#ifdef __aarch64__
    const char *arm64 = getenv("MWXR_NATIVE_RUNTIME_JSON_ARM64");
    if (arm64 && arm64[0]) manifest = arm64;
#endif
    if (manifest && manifest[0] && setenv("XR_RUNTIME_JSON", manifest, 1)) return STATUS_UNSUCCESSFUL;
    fprintf(stderr, "wineopenxr: in-process native loader, pid=%d, D3D11/Vulkan to Metal, direct objects required\n", getpid());
    return STATUS_SUCCESS;
}

NTSTATUS is_available_instance_function_openxr(void *args)
{
    struct is_available_instance_function_openxr_params *params = args;
    PFN_xrVoidFunction fn;
    params->ret = xrGetInstanceProcAddr(params->instance ? wine_instance_from_handle(params->instance)->host_instance :
                                      XR_NULL_HANDLE, params->name, &fn);
    return STATUS_SUCCESS;
}

static const char *const win32_time_extension = XR_KHR_WIN32_CONVERT_PERFORMANCE_COUNTER_TIME_EXTENSION_NAME;
static const char *const native_timespec_extension = "XR_KHR_convert_timespec_time";
static const char *const refresh_rate_extension = XR_FB_DISPLAY_REFRESH_RATE_EXTENSION_NAME;
static const char *const display_distortion_extension = XR_MNDX_DISPLAY_DISTORTION_EXTENSION_NAME;
// Adds only a view configuration type; views, swapchains and layers pass through unchanged.
static const char *const quad_views_extension = "XR_VARJO_quad_views";
static const char *const visibility_mask_extension = XR_KHR_VISIBILITY_MASK_EXTENSION_NAME;
static const char *const foveation_extensions[] = {
    "XR_FB_swapchain_update_state", "XR_FB_foveation", "XR_FB_foveation_configuration",
    "XR_META_foveation_eye_tracked"};
typedef XrResult (XRAPI_PTR *pfn_timespec_to_time)(XrInstance, const struct timespec *, XrTime *);
typedef XrResult (XRAPI_PTR *pfn_time_to_timespec)(XrInstance, XrTime, struct timespec *);

static int native_extension_present(const char *name)
{
    uint32_t count = 0;
    if (XR_FAILED(xrEnumerateInstanceExtensionProperties(NULL, 0, &count, NULL)) || !count) return 0;
    XrExtensionProperties *native = calloc(count, sizeof(*native));
    if (!native) return 0;
    for (uint32_t i = 0; i < count; ++i) native[i].type = XR_TYPE_EXTENSION_PROPERTIES;
    int found = 0;
    if (XR_SUCCEEDED(xrEnumerateInstanceExtensionProperties(NULL, count, &count, native)))
        for (uint32_t i = 0; i < count && !found; ++i) found = !strcmp(native[i].extensionName, name);
    free(native);
    return found;
}

static const char *const depth_extension = XR_KHR_COMPOSITION_LAYER_DEPTH_EXTENSION_NAME;
static int depth_available(void)
{
    const char *opt = getenv("MWXR_DEPTH_LAYERS");
    return opt && !strcmp(opt, "1") && native_extension_present(depth_extension);
}

static int foveation_d3d11_available(void)
{
    return native_extension_present(XR_MNDX_FOVEATION_METAL_EXTENSION_NAME) &&
           native_extension_present("XR_FB_foveation") &&
           native_extension_present("XR_FB_swapchain_update_state");
}

XrResult wine_xrCreateInstance(const XrInstanceCreateInfo *info, XrInstance *instance, void *wrapper_ptr)
{
    pthread_mutex_lock(&instance_mutex);
    if (live_instance) {
        pthread_mutex_unlock(&instance_mutex);
        return XR_ERROR_LIMIT_REACHED;
    }
    wine_XrInstance *wrapper = wrapper_ptr;
    if (info->enabledApiLayerCount) {
        pthread_mutex_unlock(&instance_mutex);
        return XR_ERROR_API_LAYER_NOT_PRESENT;
    }
    for (uint32_t i = 0; i < info->enabledExtensionCount; ++i)
        fprintf(stderr, "wineopenxr: application requests %s\n", info->enabledExtensionNames[i]);
    for (uint32_t i = 0; i < info->enabledExtensionCount; ++i) {
        const char *name = info->enabledExtensionNames[i];
        if (!strcmp(name, XR_KHR_D3D11_ENABLE_EXTENSION_NAME)) {
            wrapper->d3d11_enabled = 1;
        } else if (!strcmp(name, XR_KHR_VULKAN_ENABLE_EXTENSION_NAME)) {
            wrapper->vulkan_enabled = 1;
        } else if (!strcmp(name, XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME)) {
            wrapper->vulkan2_enabled = 1;
        } else if (!strcmp(name, win32_time_extension) && native_extension_present(native_timespec_extension)) {
            wrapper->win32_time_enabled = 1;
        } else if (!strcmp(name, display_distortion_extension) &&
                   native_extension_present(display_distortion_extension)) {
            wrapper->display_distortion_enabled = 1;
        } else if (!strcmp(name, refresh_rate_extension) && native_extension_present(refresh_rate_extension)) {
            // Plain session functions and an event, passed through by the generated thunks.
            wrapper->refresh_rate_enabled = 1;
        } else if (!strcmp(name, quad_views_extension) && native_extension_present(quad_views_extension)) {
            wrapper->quad_views_enabled = 1;
        } else if (!strcmp(name, depth_extension) && depth_available()) {
            wrapper->depth_layers_enabled = 1;
        } else if (!strcmp(name, visibility_mask_extension) && native_extension_present(visibility_mask_extension)) {
            // A plain session function and an event; the PE side translates the event's session.
            wrapper->visibility_mask_enabled = 1;
        } else if (!strcmp(name, XR_MWXR_FOVEATION_D3D11_EXTENSION_NAME) && foveation_d3d11_available()) {
            wrapper->foveation_d3d11_enabled = 1;
        } else {
            int found = 0;
            for (uint32_t j = 0; j < ARRAY_SIZE(foveation_extensions); ++j)
                if (!strcmp(name, foveation_extensions[j]) && native_extension_present(name)) {
                    wrapper->foveation_extensions |= 1u << j;
                    found = 1;
                }
            if (!found) { pthread_mutex_unlock(&instance_mutex); return XR_ERROR_EXTENSION_NOT_PRESENT; }
        }
    }
    if (wrapper->foveation_d3d11_enabled && (wrapper->foveation_extensions & 3u) != 3u) {
        pthread_mutex_unlock(&instance_mutex);
        return XR_ERROR_EXTENSION_NOT_PRESENT;
    }
    if ((wrapper->foveation_extensions & 2u) && !wrapper->foveation_d3d11_enabled) {
        pthread_mutex_unlock(&instance_mutex);
        return XR_ERROR_FEATURE_UNSUPPORTED;
    }
    const char *native_names[20];
    uint32_t native_count = 0;
    if (wrapper->d3d11_enabled || wrapper->vulkan_enabled || wrapper->vulkan2_enabled) native_names[native_count++] = XR_KHR_METAL_ENABLE_EXTENSION_NAME;
    if (wrapper->win32_time_enabled) native_names[native_count++] = native_timespec_extension;
    if (wrapper->display_distortion_enabled) native_names[native_count++] = display_distortion_extension;
    if (wrapper->refresh_rate_enabled) native_names[native_count++] = refresh_rate_extension;
    if (wrapper->quad_views_enabled) native_names[native_count++] = quad_views_extension;
    if (wrapper->depth_layers_enabled) {
        native_names[native_count++] = depth_extension;
    } else {
        const char *vk_ad = getenv("TXR_VK_AUTO_DEPTH");
        if (vk_ad && !strcmp(vk_ad, "1") && native_extension_present(depth_extension)) {
            wrapper->depth_layers_enabled = 1;
            native_names[native_count++] = depth_extension;
            fprintf(stderr, "wineopenxr: TXR_VK_AUTO_DEPTH enabled native %s\n", depth_extension);
        }
    }
    if (wrapper->visibility_mask_enabled) native_names[native_count++] = visibility_mask_extension;
    for (uint32_t j = 0; j < ARRAY_SIZE(foveation_extensions); ++j)
        if (wrapper->foveation_extensions & (1u << j)) native_names[native_count++] = foveation_extensions[j];
    if (wrapper->foveation_d3d11_enabled) native_names[native_count++] = XR_MNDX_FOVEATION_METAL_EXTENSION_NAME;
    // MWXR_GAZE_FOVEATION: the application asks for nothing. The bridge enables Monado's
    // foveation state itself, only to read the runtime's private gaze centre each frame.
    const char *gaze = getenv("MWXR_GAZE_FOVEATION");
    const int vulkan_only = !wrapper->d3d11_enabled && (wrapper->vulkan_enabled || wrapper->vulkan2_enabled);
    if (gaze && *gaze && strcmp(gaze, "0") && (wrapper->d3d11_enabled || vulkan_only) &&
        !wrapper->foveation_extensions) {
        wrapper->gaze_foveation = 1;
        for (uint32_t j = 0; j < ARRAY_SIZE(foveation_extensions); ++j)
            if (native_extension_present(foveation_extensions[j])) native_names[native_count++] = foveation_extensions[j];
            else if (j < 3) wrapper->gaze_foveation = 2; // no runtime gaze: fixed centre only
        if (wrapper->gaze_foveation == 2)
            while (native_count && strstr(native_names[native_count - 1], "oveation")) --native_count;
        fprintf(stderr, "wineopenxr: gaze foveation %s\n",
                wrapper->gaze_foveation == 1 ? "requested from the runtime" : "fixed (runtime has no foveation state)");
    }
    const char *provider = getenv("MWXR_FOVEATION_PROVIDER");
    int wants_provider = provider && (!strcmp(provider, "monado") || !strcmp(provider, "monado-angular"));
    // A Vulkan application: Monado publishes its maps and per-eye profiles on the swapchain
    // images themselves (XR_MNDX_foveation_metal v7), where the Vulkan driver in this
    // process (KosmicKrisp, also under Zink or VKD3D) finds them. The bridge only applies
    // the angular profile to each swapchain it creates.
    if (wants_provider && vulkan_only) {
        wants_provider = 0;
        const char *fixed = getenv("MWXR_GAZE_FOVEATION_FIXED");
        if (wrapper->foveation_extensions || wrapper->gaze_foveation != 1 ||
            !native_extension_present(XR_MNDX_FOVEATION_METAL_EXTENSION_NAME)) {
            fprintf(stderr, "wineopenxr: Monado image maps unavailable (application foveation, no gaze foveation or no runtime map extension); off\n");
        } else if ((!fixed || strcmp(fixed, "1")) && !native_extension_present("XR_META_foveation_eye_tracked")) {
            fprintf(stderr, "wineopenxr: Monado image maps need eye tracking or MWXR_GAZE_FOVEATION_FIXED=1; off\n");
        } else {
            native_names[native_count++] = XR_MNDX_FOVEATION_METAL_EXTENSION_NAME;
            wrapper->monado_foveation_provider = 3;
            fprintf(stderr, "wineopenxr: Monado image maps for the Vulkan driver\n");
        }
    }
    // The provider only adds foveation: when it cannot run, the game still gets VR without it.
    if (wants_provider) {
        const char *positions = getenv("DXMT_RATE_MAP_POSITION"), *reads = getenv("DXMT_RATE_MAP_READ");
        const char *stay = getenv("DXMT_STAY_WARPED"), *fixed = getenv("MWXR_GAZE_FOVEATION_FIXED");
        // The final imported image is excluded from mapped passes only when
        // the read/layout integration is active. Reject incomplete settings.
        if (!positions || strcmp(positions, "1") || !reads || strcmp(reads, "1") || !stay || strcmp(stay, "external")) {
            fprintf(stderr, "wineopenxr: Monado provider requires DXMT_RATE_MAP_POSITION=1 DXMT_RATE_MAP_READ=1 DXMT_STAY_WARPED=external; off\n");
            wants_provider = 0;
        // Preserve application-owned explicit transport; this provider is only
        // the bridge's opt-in implicit scene map source.
        } else if (wrapper->foveation_extensions || wrapper->foveation_d3d11_enabled ||
                   wrapper->gaze_foveation != 1 || !native_extension_present(XR_MNDX_FOVEATION_METAL_EXTENSION_NAME)) {
            fprintf(stderr, "wineopenxr: Monado foveation provider unavailable (application foveation, no gaze foveation or no runtime map extension); off\n");
            wants_provider = 0;
        } else if ((!fixed || strcmp(fixed, "1")) && !native_extension_present("XR_META_foveation_eye_tracked")) {
            fprintf(stderr, "wineopenxr: Monado foveation provider needs eye tracking (XR_META_foveation_eye_tracked) or MWXR_GAZE_FOVEATION_FIXED=1; off\n");
            wants_provider = 0;
        }
    }
    if (wants_provider) {
        native_names[native_count++] = XR_MNDX_FOVEATION_METAL_EXTENSION_NAME;
        wrapper->monado_foveation_provider = !strcmp(provider, "monado-angular") ? 2 : 1;
    }
    XrInstanceCreateInfo native_info = *info;
    native_info.enabledExtensionCount = native_count;
    native_info.enabledExtensionNames = native_count ? native_names : NULL;
    XrResult result = xrCreateInstance(&native_info, instance);
    if (XR_SUCCEEDED(result)) {
        live_instance = *instance;
#define USE_XR_FUNC(name) xrGetInstanceProcAddr(*instance, #name, (PFN_xrVoidFunction *)&g_xr_host_instance_dispatch_table.p_##name);
        ALL_XR_INSTANCE_FUNCS()
#undef USE_XR_FUNC
        if (wrapper->foveation_d3d11_enabled)
            xrGetInstanceProcAddr(*instance, "xrGetFoveationMetalStateMNDX",
                                 (PFN_xrVoidFunction *)&wrapper->native_get_foveation_metal);
        if (wrapper->monado_foveation_provider) {
            result = xrGetInstanceProcAddr(*instance, wrapper->monado_foveation_provider == 2 ?
                "xrLookupFoveationMetalAngularStateMNDX" : "xrLookupFoveationMetalStateForExtentMNDX",
                                          (PFN_xrVoidFunction *)&wrapper->native_lookup_foveation_extent);
            if (XR_FAILED(result) || !wrapper->native_lookup_foveation_extent) {
                xrDestroyInstance(*instance);
                *instance = XR_NULL_HANDLE;
                live_instance = XR_NULL_HANDLE;
                pthread_mutex_unlock(&instance_mutex);
                return XR_ERROR_FUNCTION_UNSUPPORTED;
            }
        }
        if (wrapper->win32_time_enabled) {
            xrGetInstanceProcAddr(*instance, "xrConvertTimespecTimeToTimeKHR",
                                  (PFN_xrVoidFunction *)&wrapper->native_timespec_to_time);
            xrGetInstanceProcAddr(*instance, "xrConvertTimeToTimespecTimeKHR",
                                  (PFN_xrVoidFunction *)&wrapper->native_time_to_timespec);
        }
    }
    pthread_mutex_unlock(&instance_mutex);
    return result;
}

// XR_VARJO_quad_views' view configuration; the generated header omits that extension's enums.
static const XrViewConfigurationType quad_views_config = (XrViewConfigurationType)1000037000;

// Unreal 4.27 takes the first listed configuration it supports, and Monado lists its
// emulated quad views after stereo. List quad views first unless MWXR_QUAD_VIEWS=stereo-first.
XrResult wine_xrEnumerateViewConfigurations(XrInstance instance, XrSystemId system, uint32_t capacity,
                                            uint32_t *count, XrViewConfigurationType *types)
{
    XrResult result = g_xr_host_instance_dispatch_table.p_xrEnumerateViewConfigurations(
        wine_instance_from_handle(instance)->host_instance, system, capacity, count, types);
    if (result != XR_SUCCESS || !capacity || !types || !count) return result;
    const char *order = getenv("MWXR_QUAD_VIEWS");
    int quad_first = !order || strcmp(order, "stereo-first");
    for (uint32_t i = 1; quad_first && i < *count; ++i)
        if (types[i] == quad_views_config) {
            memmove(types + 1, types, i * sizeof(*types));
            types[0] = quad_views_config;
        }
    fprintf(stderr, "wineopenxr: view configurations:");
    for (uint32_t i = 0; i < *count; ++i) fprintf(stderr, " %d", (int)types[i]);
    fprintf(stderr, "\n");
    return result;
}

// Quad views' recommended sizes: MWXR_QUAD_CONTEXT_SCALE scales the two wide context
// views and MWXR_QUAD_INSET_SCALE the two insets (Monado recommends the stereo size for both).
static uint32_t scaled_size(uint32_t size, uint32_t max, const char *variable)
{
    const char *text = getenv(variable);
    double scale = text ? atof(text) : 1.0;
    if (!(scale > 0.05 && scale <= 4.0)) return size;
    uint32_t scaled = (uint32_t)(size * scale + 0.5);
    return scaled < 16 ? 16 : scaled > max ? max : scaled;
}

XrResult wine_xrEnumerateViewConfigurationViews(XrInstance instance, XrSystemId system, XrViewConfigurationType type,
                                                uint32_t capacity, uint32_t *count, XrViewConfigurationView *views)
{
    XrResult result = g_xr_host_instance_dispatch_table.p_xrEnumerateViewConfigurationViews(
        wine_instance_from_handle(instance)->host_instance, system, type, capacity, count, views);
    if (result != XR_SUCCESS || !capacity || !views || !count) return result;
    for (uint32_t i = 0; type == quad_views_config && i < *count; ++i) {
        const char *variable = i < 2 ? "MWXR_QUAD_CONTEXT_SCALE" : "MWXR_QUAD_INSET_SCALE";
        views[i].recommendedImageRectWidth = scaled_size(views[i].recommendedImageRectWidth,
                                                         views[i].maxImageRectWidth, variable);
        views[i].recommendedImageRectHeight = scaled_size(views[i].recommendedImageRectHeight,
                                                          views[i].maxImageRectHeight, variable);
    }
    for (uint32_t i = 0; i < *count; ++i)
        fprintf(stderr, "wineopenxr: view configuration %d view %u recommended %ux%u\n", (int)type, i,
                views[i].recommendedImageRectWidth, views[i].recommendedImageRectHeight);
    return result;
}

XrResult wine_xrEnumerateInstanceExtensionProperties(const char *layer, uint32_t capacity,
                                                    uint32_t *count, XrExtensionProperties *properties)
{
    if (!count) return XR_ERROR_VALIDATION_FAILURE;
    if (layer) return XR_ERROR_API_LAYER_NOT_PRESENT;
    const char *names[16];
    uint32_t versions[16], exposed = 0;
    if (native_extension_present(XR_KHR_METAL_ENABLE_EXTENSION_NAME)) {
        names[exposed] = XR_KHR_D3D11_ENABLE_EXTENSION_NAME;
        versions[exposed++] = XR_KHR_D3D11_enable_SPEC_VERSION;
        names[exposed] = XR_KHR_VULKAN_ENABLE_EXTENSION_NAME;
        versions[exposed++] = XR_KHR_vulkan_enable_SPEC_VERSION;
        names[exposed] = XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME;
        versions[exposed++] = XR_KHR_vulkan_enable2_SPEC_VERSION;
    }
    if (native_extension_present(native_timespec_extension)) {
        names[exposed] = win32_time_extension;
        versions[exposed++] = XR_KHR_win32_convert_performance_counter_time_SPEC_VERSION;
    }
    if (native_extension_present(display_distortion_extension)) {
        names[exposed] = display_distortion_extension;
        versions[exposed++] = XR_MNDX_display_distortion_SPEC_VERSION;
    }
    if (native_extension_present(refresh_rate_extension)) {
        names[exposed] = refresh_rate_extension;
        versions[exposed++] = XR_FB_display_refresh_rate_SPEC_VERSION;
    }
    // MWXR_QUAD_VIEWS=0 hides quad views from applications.
    const char *quad = getenv("MWXR_QUAD_VIEWS");
    if (native_extension_present(quad_views_extension) && !(quad && !strcmp(quad, "0"))) {
        names[exposed] = quad_views_extension;
        versions[exposed++] = 1;
    }
    if (depth_available()) {
        names[exposed] = depth_extension;
        versions[exposed++] = XR_KHR_composition_layer_depth_SPEC_VERSION;
    }
    // MWXR_VISIBILITY_MASK=0 hides the runtime's hidden-area mesh from applications.
    const char *mask = getenv("MWXR_VISIBILITY_MASK");
    if (native_extension_present(visibility_mask_extension) && !(mask && !strcmp(mask, "0"))) {
        names[exposed] = visibility_mask_extension;
        versions[exposed++] = XR_KHR_visibility_mask_SPEC_VERSION;
    }
    for (uint32_t j = 0; j < ARRAY_SIZE(foveation_extensions); ++j)
        if (native_extension_present(foveation_extensions[j])) {
            names[exposed] = foveation_extensions[j]; versions[exposed++] = 1;
        }
    if (foveation_d3d11_available()) {
        names[exposed] = XR_MWXR_FOVEATION_D3D11_EXTENSION_NAME;
        versions[exposed++] = XR_MWXR_foveation_d3d11_SPEC_VERSION;
    }
    *count = exposed;
    if (!capacity) return XR_SUCCESS;
    if (capacity < exposed) return XR_ERROR_SIZE_INSUFFICIENT;
    if (!properties) return XR_ERROR_VALIDATION_FAILURE;
    for (uint32_t i = 0; i < exposed; ++i) {
        if (properties[i].type != XR_TYPE_EXTENSION_PROPERTIES) return XR_ERROR_VALIDATION_FAILURE;
        strcpy(properties[i].extensionName, names[i]);
        properties[i].extensionVersion = versions[i];
    }
    return XR_SUCCESS;
}

/* Win32 performance counters, following Proton: sample the Wine counter and
 * CLOCK_MONOTONIC together, then convert through XR_KHR_convert_timespec_time.
 * Wine's counter runs at 10 MHz. */
#define TICKS_PER_SECOND 10000000LL
#define NANOSECONDS_PER_TICK 100LL

static LONGLONG qpc_to_monotonic_offset(void)
{
    LARGE_INTEGER qpc;
    struct timespec ts;
    NtQueryPerformanceCounter(&qpc, NULL);
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return qpc.QuadPart - ((LONGLONG)ts.tv_sec * TICKS_PER_SECOND + ts.tv_nsec / NANOSECONDS_PER_TICK);
}

XrResult wine_xrConvertWin32PerformanceCounterToTimeKHR(XrInstance instance, const LARGE_INTEGER *performanceCounter,
                                                        XrTime *time)
{
    wine_XrInstance *wrapper = wine_instance_from_handle(instance);
    if (!performanceCounter || !time) return XR_ERROR_VALIDATION_FAILURE;
    if (!wrapper->win32_time_enabled || !wrapper->native_timespec_to_time) return XR_ERROR_FUNCTION_UNSUPPORTED;
    LONGLONG monotonic = performanceCounter->QuadPart - qpc_to_monotonic_offset();
    struct timespec ts = {.tv_sec = monotonic / TICKS_PER_SECOND,
                          .tv_nsec = (monotonic % TICKS_PER_SECOND) * NANOSECONDS_PER_TICK};
    return ((pfn_timespec_to_time)wrapper->native_timespec_to_time)(wrapper->host_instance, &ts, time);
}

XrResult wine_xrConvertTimeToWin32PerformanceCounterKHR(XrInstance instance, XrTime time,
                                                        LARGE_INTEGER *performanceCounter)
{
    wine_XrInstance *wrapper = wine_instance_from_handle(instance);
    if (!performanceCounter) return XR_ERROR_VALIDATION_FAILURE;
    if (!wrapper->win32_time_enabled || !wrapper->native_time_to_timespec) return XR_ERROR_FUNCTION_UNSUPPORTED;
    struct timespec ts;
    XrResult result = ((pfn_time_to_timespec)wrapper->native_time_to_timespec)(wrapper->host_instance, time, &ts);
    if (XR_FAILED(result)) return result;
    performanceCounter->QuadPart = (LONGLONG)ts.tv_sec * TICKS_PER_SECOND + ts.tv_nsec / NANOSECONDS_PER_TICK +
                                   qpc_to_monotonic_offset();
    return XR_SUCCESS;
}

XrResult wine_xrEndFrame(XrSession session, const XrFrameEndInfo *frameEndInfo)
{
    extern void txr_drop_vk_auto_depth(void);
    extern int txr_attach_vk_auto_depth(wine_XrSession *, XrCompositionLayerProjection *,
                                        XrCompositionLayerProjectionView *, XrCompositionLayerDepthInfoKHR *);
    wine_XrSession *s = wine_session_from_handle(session);
    if (!frameEndInfo || !frameEndInfo->layerCount || frameEndInfo->layerCount > 16 ||
        !s->instance->depth_layers_enabled) {
        txr_drop_vk_auto_depth();
        return g_xr_host_instance_dispatch_table.p_xrEndFrame(s->host_session, frameEndInfo);
    }
    const char *vk_ad = getenv("TXR_VK_AUTO_DEPTH");
    if (!vk_ad || strcmp(vk_ad, "1")) {
        return g_xr_host_instance_dispatch_table.p_xrEndFrame(s->host_session, frameEndInfo);
    }
    const XrCompositionLayerBaseHeader *layers[16];
    XrCompositionLayerProjection proj_copy;
    XrCompositionLayerProjectionView views_copy[2];
    XrCompositionLayerDepthInfoKHR depths[2];
    int patched = 0;
    uint32_t count = frameEndInfo->layerCount < 16 ? frameEndInfo->layerCount : 16;
    for (uint32_t i = 0; i < count; ++i) {
        layers[i] = frameEndInfo->layers[i];
        if (!patched && layers[i] && layers[i]->type == XR_TYPE_COMPOSITION_LAYER_PROJECTION) {
            const XrCompositionLayerProjection *p = (const XrCompositionLayerProjection *)layers[i];
            if (p->viewCount == 2 && p->views && !p->views[0].next && !p->views[1].next) {
                proj_copy = *p;
                views_copy[0] = p->views[0];
                views_copy[1] = p->views[1];
                if (txr_attach_vk_auto_depth(s, &proj_copy, views_copy, depths)) {
                    proj_copy.views = views_copy;
                    layers[i] = (const XrCompositionLayerBaseHeader *)&proj_copy;
                    patched = 1;
                }
            }
        }
    }
    if (!patched) {
        txr_drop_vk_auto_depth();
        return g_xr_host_instance_dispatch_table.p_xrEndFrame(s->host_session, frameEndInfo);
    }
    XrFrameEndInfo copy = *frameEndInfo;
    copy.layers = layers;
    return g_xr_host_instance_dispatch_table.p_xrEndFrame(s->host_session, &copy);
}

XrResult wine_xrDestroyInstance(XrInstance instance)
{
    pthread_mutex_lock(&instance_mutex);
    XrResult result = g_xr_host_instance_dispatch_table.p_xrDestroyInstance(wine_instance_from_handle(instance)->host_instance);
    if (XR_SUCCEEDED(result)) {
        extern void mw_native_instance_cleanup(wine_XrInstance *);
        mw_native_instance_cleanup(wine_instance_from_handle(instance));
        live_instance = XR_NULL_HANDLE;
        memset(&g_xr_host_instance_dispatch_table, 0, sizeof(g_xr_host_instance_dispatch_table));
    }
    pthread_mutex_unlock(&instance_mutex);
    return result;
}

XrResult wine_xrEnumerateApiLayerProperties(uint32_t capacity, uint32_t *count, XrApiLayerProperties *properties)
{
    if (!count) return XR_ERROR_VALIDATION_FAILURE;
    *count = 0;
    return XR_SUCCESS;
}

/* XR_MNDX_display_distortion: the structures are plain data with the same
 * layout on both sides, so the native functions are called directly. */
int32_t mw_display_distortion_call(void *args)
{
    struct mw_display_distortion_params *params = args;
    wine_XrInstance *wrapper = params->instance ? wine_instance_from_handle(params->instance) : NULL;
    params->result = XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!wrapper || !wrapper->display_distortion_enabled) return STATUS_SUCCESS;
    if (params->op == MW_DISPLAY_DISTORTION_PROPERTIES) {
        PFN_xrGetDisplayDistortionPropertiesMNDX get = NULL;
        if (XR_SUCCEEDED(xrGetInstanceProcAddr(wrapper->host_instance, "xrGetDisplayDistortionPropertiesMNDX",
                                               (PFN_xrVoidFunction *)&get)) && get)
            params->result = get(wrapper->host_instance, params->system, params->properties);
    } else if (params->op == MW_DISPLAY_DISTORTION_COMPUTE) {
        PFN_xrComputeDisplayDistortionMNDX compute = NULL;
        if (XR_SUCCEEDED(xrGetInstanceProcAddr(wrapper->host_instance, "xrComputeDisplayDistortionMNDX",
                                               (PFN_xrVoidFunction *)&compute)) && compute)
            params->result = compute(wrapper->host_instance, params->system, params->view_index,
                                     params->point_count, params->points, params->red, params->green, params->blue);
    } else {
        params->result = XR_ERROR_VALIDATION_FAILURE;
    }
    return STATUS_SUCCESS;
}
