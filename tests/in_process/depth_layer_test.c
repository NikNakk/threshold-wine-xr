// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// Use the generated bridge types and a stub runtime. No Wine prefix or headset required.
#include "openxr_private.h"
#include "depth_layer.h"
#include <stdio.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); return 1; } } while (0)

struct openxr_instance_funcs g_xr_host_instance_dispatch_table;
static const int64_t metal[] = {70, 252, 260, 250, 9999};
static const int64_t guest[][4] = {{28, 40, 20, 55}, {37, 126, 130, 124}};
static XrSwapchainCreateInfo received;

static XrResult enumerate(XrSession session, uint32_t capacity, uint32_t *count, int64_t *out)
{
    *count = ARRAY_SIZE(metal);
    if (capacity >= *count) memcpy(out, metal, sizeof(metal));
    return XR_SUCCESS;
}

static XrResult create(XrSession session, const XrSwapchainCreateInfo *info, XrSwapchain *out)
{
    received = *info;
    *out = (XrSwapchain)(uintptr_t)0x1234;
    return XR_SUCCESS;
}

int main(void)
{
    g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainFormats = enumerate;
    g_xr_host_instance_dispatch_table.p_xrCreateSwapchain = create;
    wine_XrInstance instance = {0};
    instance.gaze_foveation = 1;
    wine_XrSession session = {.instance = &instance};
    XrSession handle = (XrSession)&session;
    wine_XrSwapchain swap = {.session = &session};
    XrSwapchainCreateInfo *info = &swap.info;
    info->type = XR_TYPE_SWAPCHAIN_CREATE_INFO;
    info->width = info->height = 64;
    info->sampleCount = info->mipCount = info->faceCount = 1;
    info->arraySize = 2;
    info->usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
    for (unsigned api = 0; api < 2; ++api) {
        session.vulkan = api;
        uint32_t count;
        int64_t formats[4];
        instance.depth_layers_enabled = 0;
        CHECK(wine_xrEnumerateSwapchainFormats(handle, 4, &count, formats) == XR_SUCCESS);
        CHECK(count == 1 && formats[0] == guest[api][0]);
        info->format = guest[api][1];
        CHECK(wine_xrCreateSwapchain(handle, info, &swap.host_swapchain) == XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED);
        instance.depth_layers_enabled = 1;
        CHECK(wine_xrEnumerateSwapchainFormats(handle, 0, &count, NULL) == XR_SUCCESS && count == 4);
        CHECK(wine_xrEnumerateSwapchainFormats(handle, 1, &count, formats) == XR_ERROR_SIZE_INSUFFICIENT);
        CHECK(wine_xrEnumerateSwapchainFormats(handle, 4, &count, formats) == XR_SUCCESS);
        CHECK(count == 4 && !memcmp(formats, guest[api], sizeof(formats)));
        info->format = guest[api][0];
        CHECK(wine_xrCreateSwapchain(handle, info, &swap.host_swapchain) == XR_ERROR_FEATURE_UNSUPPORTED);
        for (unsigned i = 1; i < 4; ++i) {
            info->format = guest[api][i];
            CHECK(wine_xrCreateSwapchain(handle, info, &swap.host_swapchain) == XR_SUCCESS);
            CHECK(received.format == metal[i] && !received.next && received.usageFlags == info->usageFlags);
        }
    }
    XrCompositionLayerDepthInfoKHR depth = {XR_TYPE_COMPOSITION_LAYER_DEPTH_INFO_KHR};
    depth.subImage.swapchain = (XrSwapchain)&swap;
    depth.nearZ = 1000.f;
    depth.farZ = 0.1f;
    depth.maxDepth = 1.f;
    for (unsigned eye = 0; eye < 2; ++eye) {
        depth.subImage.imageArrayIndex = eye;
        XrCompositionLayerDepthInfoKHR copy = depth;
        CHECK(translate_depth_layer(&session, &copy));
        CHECK(copy.subImage.swapchain == swap.host_swapchain && copy.subImage.imageArrayIndex == eye);
        CHECK(copy.nearZ == depth.nearZ && copy.farZ == depth.farZ && copy.maxDepth == 1.f);
    }
    depth.subImage.imageArrayIndex = 2;
    CHECK(!translate_depth_layer(&session, &depth));
    depth.subImage.imageArrayIndex = 0;
    depth.next = &depth;
    CHECK(!translate_depth_layer(&session, &depth));
    depth.next = NULL;
    wine_XrSession other = {.instance = &instance};
    CHECK(!translate_depth_layer(&other, &depth));
    instance.depth_layers_enabled = 0;
    CHECK(!translate_depth_layer(&session, &depth));
    puts("PASS depth format negotiation, swapchain usage and stereo depth translation");
    return 0;
}
