// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include "openxr_loader.h"

// MW_VK_INTEROP and after: Metal interop through VK_LAYER_TXR_metal_interop under an unmodified
// Wine (src/vulkan_layer/txr_interop_v1.h), for runners whose winevulkan hides VK_EXT_metal_objects.
enum mw_vulkan_op { MW_VK_REQUIREMENTS, MW_VK_MATCH_DEVICE, MW_VK_TEXTURE_TYPE,
                    MW_VK_INTEROP,          // result XR_SUCCESS when the layer is active
                    MW_VK_MATCH_UUID,       // object: deviceUUID[16] or 0; out: the matching MTLDevice
                    MW_VK_REGISTER_TEXTURE, // object: MTLTexture; out: token
                    MW_VK_REGISTER_EVENT,   // object: MTLSharedEvent; out: token
                    MW_VK_UNREGISTER };     // object: an unused token
struct mw_vulkan_native_params {
#ifdef _WIN64
    wine_XrInstance *instance;
#else
    uint64_t instance; // Native wrapper, opaque in the guest.
#endif
    XrSystemId system;
    uint64_t object, out;
    uint32_t op, array_texture;
    XrResult result;
};
#ifdef __cplusplus
XrResult mw_vk_create_session(XrInstance, const XrSessionCreateInfo *, XrSession *);
XrResult mw_vk_destroy_session(XrSession);
XrResult mw_vk_create_swapchain(XrSession, const XrSwapchainCreateInfo *, XrSwapchain *);
XrResult mw_vk_destroy_swapchain(XrSwapchain);
XrResult mw_vk_enumerate_images(XrSwapchain, uint32_t, uint32_t *, XrSwapchainImageBaseHeader *);
XrResult mw_vk_acquire(XrSwapchain, const XrSwapchainImageAcquireInfo *, uint32_t *);
XrResult mw_vk_wait(XrSwapchain, const XrSwapchainImageWaitInfo *);
// Both graphics paths' xrWaitSwapchainImage, with the floor of swapchain_wait.h (graphics.cpp).
XrResult mw_wait_swapchain_image(XrSwapchain, const XrSwapchainImageWaitInfo *);
XrResult mw_vk_release(XrSwapchain, const XrSwapchainImageReleaseInfo *);
// The submitted stereo projection layer, for gaze foveation (MWXR_FOVEATION with MWXR_KK_FOVEATION).
void mw_vk_note_projection(XrSession, const XrCompositionLayerProjection *);
#endif
