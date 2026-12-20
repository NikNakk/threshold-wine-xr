// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once

// The caller owns a copy for each view until the native xrEndFrame returns.
static inline int translate_depth_layer(wine_XrSession *session, XrCompositionLayerDepthInfoKHR *depth)
{
    if (!session->instance->depth_layers_enabled || depth->type != XR_TYPE_COMPOSITION_LAYER_DEPTH_INFO_KHR ||
        depth->next || !depth->subImage.swapchain) return 0;
    wine_XrSwapchain *swap = wine_swapchain_from_handle(depth->subImage.swapchain);
    if (swap->session != session || !(swap->info.usageFlags & XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) ||
        depth->subImage.imageArrayIndex >= swap->info.arraySize) return 0;
    depth->subImage.swapchain = swap->host_swapchain;
    return 1;
}
