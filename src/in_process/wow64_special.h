// SPDX-License-Identifier: LGPL-2.1-or-later
// Included after the generated Win32 wire declarations. Native wrappers stay
// in the 64-bit address space. The guest sees only opaque 64-bit XR handles.
static wine_XrSession *wow_session;
extern int mw_vulkan_native_call(void *args);
static NTSTATUS wow_vulkan_native(void *args) { return mw_vulkan_native_call(args); }

static NTSTATUS wow_available(void *args)
{
    struct { XrInstance instance; uint32_t name; XrResult result; } *w = args;
    struct is_available_instance_function_openxr_params p = {w->instance, ptr32(w->name)};
    const char *name = p.name;
    wine_XrInstance *i = (wine_XrInstance *)p.instance;
    if (!strcmp(name, "xrGetD3D11GraphicsRequirementsKHR"))
        w->result = i && i->d3d11_enabled ? XR_SUCCESS : XR_ERROR_FUNCTION_UNSUPPORTED;
    else if (strstr(name, "Vulkan"))
        w->result = i && i->vulkan_enabled ? XR_SUCCESS : XR_ERROR_FUNCTION_UNSUPPORTED;
    else if (strstr(name, "Win32PerformanceCounter"))
        w->result = i && i->win32_time_enabled ? XR_SUCCESS : XR_ERROR_FUNCTION_UNSUPPORTED;
    else {
        is_available_instance_function_openxr(&p);
        w->result = p.ret;
    }
    return 0;
}

static int supported32(const char *s)
{
    return !strcmp(s, "XR_KHR_vulkan_enable") || !strcmp(s, "XR_KHR_D3D11_enable") || !strcmp(s, "XR_KHR_visibility_mask") ||
           !strcmp(s, XR_KHR_COMPOSITION_LAYER_DEPTH_EXTENSION_NAME) || !strcmp(s, "XR_FB_display_refresh_rate") ||
           !strcmp(s, "XR_KHR_win32_convert_performance_counter_time");
}

static NTSTATUS wow_xrEnumerateInstanceExtensionProperties(void *args)
{
    win32_xrEnumerateInstanceExtensionProperties_params *w = args;
    uint32_t *count = ptr32(w->propertyCountOutput), total = 0;
    win32_XrExtensionProperties *out = ptr32(w->properties);
    XrExtensionProperties props[32] = {0};
    if (!count || (w->propertyCapacityInput && !out)) return invalid(&w->result);
    for (unsigned j = 0; j < ARRAY_SIZE(props); ++j) props[j].type = XR_TYPE_EXTENSION_PROPERTIES;
    w->result = wine_xrEnumerateInstanceExtensionProperties(ptr32(w->layerName), ARRAY_SIZE(props), &total, props);
    if (XR_FAILED(w->result)) return 0;
    *count = 0;
    for (unsigned j = 0; j < total; ++j) {
        if (!supported32(props[j].extensionName)) continue;
        if (*count < w->propertyCapacityInput) write_XrExtensionProperties(out + *count, props + j);
        ++*count;
    }
    if (w->propertyCapacityInput && *count > w->propertyCapacityInput) w->result = XR_ERROR_SIZE_INSUFFICIENT;
    return 0;
}

static NTSTATUS wow_xrCreateInstance(void *args)
{
    win32_xrCreateInstance_params *w = args;
    win32_XrInstanceCreateInfo *src = ptr32(w->createInfo);
    XrInstance *out = ptr32(w->instance);
    if (!src || !out || src->next || src->type != XR_TYPE_INSTANCE_CREATE_INFO) return invalid(&w->result);
    *out = XR_NULL_HANDLE;
    XrInstanceCreateInfo info;
    read_XrInstanceCreateInfo(&info, src);
    const char *names[32];
    uint32_t *list = ptr32(src->enabledExtensionNames);
    if (info.enabledExtensionCount > ARRAY_SIZE(names) || (info.enabledExtensionCount && !list))
        return invalid(&w->result);
    for (unsigned j = 0; j < info.enabledExtensionCount; ++j) {
        names[j] = ptr32(list[j]);
        if (!names[j] || !supported32(names[j])) { w->result = XR_ERROR_EXTENSION_NOT_PRESENT; return 0; }
    }
    info.enabledExtensionNames = names;
    wine_XrInstance *instance = calloc(1, sizeof(*instance));
    if (!instance) { w->result = XR_ERROR_OUT_OF_MEMORY; return 0; }
    w->result = wine_xrCreateInstance(&info, &instance->host_instance, instance);
    if (XR_SUCCEEDED(w->result)) *out = (XrInstance)instance;
    else free(instance);
    return 0;
}

static NTSTATUS wow_xrDestroyInstance(void *args)
{
    win32_xrDestroyInstance_params *w = args;
    w->result = wine_xrDestroyInstance(w->instance);
    if (XR_SUCCEEDED(w->result)) free(w->instance);
    return 0;
}

static NTSTATUS wow_xrGetD3D11GraphicsRequirementsKHR(void *args)
{
    win32_xrGetD3D11GraphicsRequirementsKHR_params *w = args;
    XrGraphicsRequirementsD3D11KHR req = {XR_TYPE_GRAPHICS_REQUIREMENTS_D3D11_KHR};
    w->result = wine_xrGetD3D11GraphicsRequirementsKHR(w->instance, w->systemId, &req);
    return 0;
}

static NTSTATUS wow_xrCreateSession(void *args)
{
    win32_xrCreateSession_params *w = args;
    XrSessionCreateInfo info;
    XrSession *out = ptr32(w->session);
    uint64_t *metal = ptr32(w->wine_session);
    if (!out || !metal || !w->createInfo) return invalid(&w->result);
    read_XrSessionCreateInfo(&info, ptr32(w->createInfo));
    wine_XrSession *session = calloc(1, sizeof(*session));
    if (!session) { w->result = XR_ERROR_OUT_OF_MEMORY; return 0; }
    session->instance = (wine_XrInstance *)w->instance;
    session->vulkan = metal[2] != 0;
    session->metal_device = (void *)metal[0];
    w->result = wine_xrCreateSession(w->instance, &info, &session->host_session, session);
    if (XR_SUCCEEDED(w->result)) {
        *out = (XrSession)session;
        wow_session = session;
        metal[1] = (uint64_t)session->metal_event;
    } else free(session);
    return 0;
}

static NTSTATUS wow_xrDestroySession(void *args)
{
    win32_xrDestroySession_params *w = args;
    w->result = wine_xrDestroySession(w->session);
    if (XR_SUCCEEDED(w->result)) { free(w->session); wow_session = NULL; }
    return 0;
}

static NTSTATUS wow_xrCreateSwapchain(void *args)
{
    win32_xrCreateSwapchain_params *w = args;
    XrSwapchain *out = ptr32(w->swapchain);
    if (!w->createInfo || !out) return invalid(&w->result);
    wine_XrSwapchain *swap = calloc(1, sizeof(*swap));
    if (!swap) { w->result = XR_ERROR_OUT_OF_MEMORY; return 0; }
    swap->session = (wine_XrSession *)w->session;
    const win32_XrSwapchainCreateInfo *src = ptr32(w->createInfo);
    if (src->next) { free(swap); return invalid(&w->result); }
    read_XrSwapchainCreateInfo(&swap->info, src);
    w->result = wine_xrCreateSwapchain(w->session, &swap->info, &swap->host_swapchain);
    if (XR_SUCCEEDED(w->result)) *out = (XrSwapchain)swap;
    else free(swap);
    return 0;
}

static NTSTATUS wow_xrDestroySwapchain(void *args)
{
    win32_xrDestroySwapchain_params *w = args;
    wine_XrSwapchain *swap = (wine_XrSwapchain *)w->swapchain;
    w->result = g_xr_host_instance_dispatch_table.p_xrDestroySwapchain(swap->host_swapchain);
    if (XR_SUCCEEDED(w->result)) free(swap);
    return 0;
}

static NTSTATUS wow_xrEnumerateSwapchainImages(void *args)
{
    win32_xrEnumerateSwapchainImages_params *w = args;
    wine_XrSwapchain *swap = (wine_XrSwapchain *)w->swapchain;
    uint32_t cap = w->imageCapacityInput, *count = ptr32(w->imageCountOutput);
    uint64_t *textures = ptr32(w->images);
    if (!count || cap > 1024 || (cap && !textures)) return invalid(&w->result);
    XrSwapchainImageMetalKHR *images = cap ? calloc(cap, sizeof(*images)) : NULL;
    if (cap && !images) { w->result = XR_ERROR_OUT_OF_MEMORY; return 0; }
    for (uint32_t j = 0; j < cap; ++j) images[j].type = XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR;
    w->result = g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainImages(
        swap->host_swapchain, cap, count, (XrSwapchainImageBaseHeader *)images);
    if (XR_SUCCEEDED(w->result))
        for (uint32_t j = 0; j < cap && j < *count; ++j) textures[j] = (uint64_t)images[j].texture;
    free(images);
    return 0;
}

static NTSTATUS wow_xrReleaseSwapchainImage(void *args)
{
    win32_xrReleaseSwapchainImage_params *w = args;
    wine_XrSwapchain *swap = (wine_XrSwapchain *)w->swapchain;
    XrSwapchainImageReleaseInfo info = {XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
    swap->session->fence_value = *(uint64_t *)ptr32(w->releaseInfo);
    w->result = wine_xrReleaseSwapchainImage(w->swapchain, &info);
    return 0;
}

static NTSTATUS wow_xrApplyHapticFeedback(void *args)
{
    win32_xrApplyHapticFeedback_params *w = args;
    win32_XrHapticVibration *v = ptr32(w->hapticFeedback);
    if (!w->hapticActionInfo || !v || v->type != XR_TYPE_HAPTIC_VIBRATION) return invalid(&w->result);
    XrHapticActionInfo info;
    XrHapticVibration vibration;
    read_XrHapticActionInfo(&info, ptr32(w->hapticActionInfo));
    read_XrHapticVibration(&vibration, v);
    w->result = g_xr_host_instance_dispatch_table.p_xrApplyHapticFeedback(
        wine_session_from_handle(w->session)->host_session, &info, (XrHapticBaseHeader *)&vibration);
    return 0;
}

static NTSTATUS wow_xrPollEvent(void *args)
{
    win32_xrPollEvent_params *w = args;
    win32_XrEventDataBuffer *out = ptr32(w->eventData);
    XrEventDataBuffer data = {XR_TYPE_EVENT_DATA_BUFFER};
    if (!out) return invalid(&w->result);
    w->result = g_xr_host_instance_dispatch_table.p_xrPollEvent(
        wine_instance_from_handle(w->instance)->host_instance, &data);
    if (w->result == XR_SUCCESS) {
        // Core and advertised extension events have no pointers past next.
        // Their payload begins on an 8-byte boundary in both layouts.
        switch (data.type) {
        case XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED:
        case XR_TYPE_EVENT_DATA_REFERENCE_SPACE_CHANGE_PENDING:
        case XR_TYPE_EVENT_DATA_INTERACTION_PROFILE_CHANGED:
        case XR_TYPE_EVENT_DATA_VISIBILITY_MASK_CHANGED_KHR: {
            XrSession session = (XrSession)wow_session;
            memcpy(data.varying, &session, sizeof(session));
            break;
        }
        default: break;
        }
        write_XrEventDataBuffer(out, &data);
    }
    return 0;
}

#include "depth_layer.h"
static NTSTATUS wow_xrEndFrame(void *args)
{
    win32_xrEndFrame_params *w = args;
    win32_XrFrameEndInfo *src = ptr32(w->frameEndInfo);
    if (!src || src->layerCount > 16 || (src->layerCount && !src->layers)) return invalid(&w->result);
    XrFrameEndInfo info;
    read_XrFrameEndInfo(&info, src);
    const uint32_t *list = ptr32(src->layers);
    const XrCompositionLayerBaseHeader *layers[16];
    XrCompositionLayerProjection proj[16];
    XrCompositionLayerProjectionView views[16][4];
    XrCompositionLayerDepthInfoKHR depths[16][4];
    XrCompositionLayerQuad quad[16];
    for (unsigned i = 0; i < src->layerCount; ++i) {
        win32_XrCompositionLayerProjection *p = ptr32(list[i]);
        if (!p || p->next) return invalid(&w->result);
        if (p->type == XR_TYPE_COMPOSITION_LAYER_QUAD) {
            read_XrCompositionLayerQuad(&quad[i], (void *)p);
            XrSwapchainSubImage *image = &quad[i].subImage;
            if (!image->swapchain) return invalid(&w->result);
            image->swapchain = wine_swapchain_from_handle(image->swapchain)->host_swapchain;
            layers[i] = (void *)&quad[i];
        } else if (p->type == XR_TYPE_COMPOSITION_LAYER_PROJECTION && p->viewCount <= 4 && p->views) {
            read_XrCompositionLayerProjection(&proj[i], p);
            win32_XrCompositionLayerProjectionView *v = ptr32(p->views);
            for (unsigned j = 0; j < p->viewCount; ++j) {
                read_XrCompositionLayerProjectionView(&views[i][j], &v[j]);
                XrSwapchainSubImage *image = &views[i][j].subImage;
                if (!image->swapchain) return invalid(&w->result);
                if (v[j].next) {
                    const win32_XrCompositionLayerDepthInfoKHR *depth = ptr32(v[j].next);
                    if (depth->type != XR_TYPE_COMPOSITION_LAYER_DEPTH_INFO_KHR || depth->next)
                        return invalid(&w->result);
                    read_XrCompositionLayerDepthInfoKHR(&depths[i][j], depth);
                    if (!translate_depth_layer(wine_session_from_handle(w->session), &depths[i][j]))
                        return invalid(&w->result);
                    views[i][j].next = &depths[i][j];
                }
                image->swapchain = wine_swapchain_from_handle(image->swapchain)->host_swapchain;
            }
            if (p->viewCount == 2 && !views[i][0].next && !views[i][1].next) {
                extern int txr_attach_vk_auto_depth(wine_XrSession *, XrCompositionLayerProjection *,
                                                    XrCompositionLayerProjectionView *, XrCompositionLayerDepthInfoKHR *);
                txr_attach_vk_auto_depth(wine_session_from_handle(w->session), &proj[i], views[i], depths[i]);
            }
            proj[i].views = views[i];
            layers[i] = (void *)&proj[i];
        } else { w->result = XR_ERROR_LAYER_INVALID; return 0; }
    }
    extern void txr_drop_vk_auto_depth(void);
    txr_drop_vk_auto_depth();
    info.layers = layers;
    w->result = g_xr_host_instance_dispatch_table.p_xrEndFrame(
        wine_session_from_handle(w->session)->host_session, &info);
    return 0;
}
