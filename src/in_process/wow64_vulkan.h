// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include "graphics_vulkan.h"

// Guest Vulkan handles never cross into the native runtime. Imported image
// tokens travel through VK_LAYER_TXR_metal_interop under Wine.
struct WowVulkan {
    XrInstance instance;
    VkDevice device;
    VkQueue queue;
    PFN_vkCreateImage create;
    PFN_vkDestroyImage destroy;
    PFN_vkQueueWaitIdle wait;
};
XrResult wow_vk_bind(WowVulkan *, XrInstance, const XrSessionCreateInfo *, uint64_t *);
XrResult wow_vk_import(WowVulkan *, uint64_t, const XrSwapchainCreateInfo &, VkImage *);
