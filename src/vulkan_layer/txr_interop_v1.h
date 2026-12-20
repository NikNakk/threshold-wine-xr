// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// Threshold XR native Vulkan interop, version 1 (docs/vulkan-runner-independent.md).
//
// VK_LAYER_TXR_metal_interop runs below Wine's winevulkan, on host Vulkan objects. A
// native caller in the same process (the bridge's Unix half) registers a Metal object
// and receives a token; the Windows side then creates the Vulkan object carrying that
// token in a form Wine copies without knowing it:
//  - an image: the last two entries of VkImageFormatListCreateInfo::pViewFormats are
//    TXR_INTEROP_V1_IMAGE_MARKER and the token;
//  - a semaphore: a timeline whose initialValue is TXR_INTEROP_V1_SEMAPHORE_MAGIC | token.
// The layer removes the marker and imports the registered object (VK_EXT_metal_objects,
// which it enables on the host device). Without the layer the marker reaches the driver
// as an invalid format, so a caller checks txr_interop_v1_active() first.
//
// The protocol changes only by adding a version: a caller looks up the functions of the
// version it speaks, and these never change meaning.
#pragma once
#include <stdint.h>

#define TXR_INTEROP_V1_LAYER_NAME "VK_LAYER_TXR_metal_interop"
#define TXR_INTEROP_V1_LIBRARY "libVkLayer_txr_metal_interop.dylib"
#define TXR_INTEROP_V1_IMAGE_MARKER 0x54585231u /* 'TXR1', not a VkFormat */
#define TXR_INTEROP_V1_SEMAPHORE_MAGIC 0x5458520000000000ull
#define TXR_INTEROP_V1_SEMAPHORE_MASK 0xffffff0000000000ull
#define TXR_INTEROP_V1_TOKEN_MAX 0x7fffffffu
/* Set as an image view's private data (vkSetPrivateData), this asks the layer for the
 * view's MTLTexture: the layer stores the texture's id in its place, or 0 when it has
 * none, and a vkGetPrivateData on the same slot reads it. The texture is borrowed and
 * lives as long as the view. Windows code reaches it this way through an unmodified
 * winevulkan, which hides VK_EXT_metal_objects but passes private data through. Without
 * the layer the marker itself reads back. */
#define TXR_INTEROP_V1_EXPORT_TEXTURE_MARKER 0x5458524d544c5458ull /* 'TXRMTLTX' */

#ifdef __cplusplus
extern "C" {
#endif
// 1 for this protocol.
typedef uint32_t (*txr_interop_v1_version_fn)(void);
// Nonzero once a Vulkan instance has been created through the layer in this process.
typedef uint32_t (*txr_interop_v1_active_fn)(void);
// Register an object (retained until the Vulkan object made from it is destroyed, or until
// unregistered). Returns a token for one Vulkan object, or 0 on failure. A texture or
// IOSurface must match the image's extent (and for a texture its array length).
typedef uint32_t (*txr_interop_v1_register_texture_fn)(void *mtl_texture);
typedef uint32_t (*txr_interop_v1_register_iosurface_fn)(void *iosurface);
typedef uint32_t (*txr_interop_v1_register_event_fn)(void *mtl_shared_event);
// Drop a registration whose token was never used (an error path).
typedef void (*txr_interop_v1_unregister_fn)(uint32_t token);
// The MTLDevice behind the host Vulkan device with this VkPhysicalDeviceIDProperties
// deviceUUID, once a VkDevice on it has been created; NULL picks the only one known.
// Not retained: Metal devices live for the process.
typedef void *(*txr_interop_v1_metal_device_fn)(const uint8_t *uuid);

// Atomically consume both eyes, each retained for the caller to CFRelease.
// Passing NULL drops all pending candidates at an unused frame boundary.
typedef struct {
    void *mtl_texture;
    uint32_t width;
    uint32_t height;
    uint32_t sample_count;
    uint32_t array_slice;
    float clear_depth;
} TxrAutoDepthEye;
// Legacy callers without a frame boundary cannot safely consume partial pairs.
typedef uint32_t (*txr_interop_v1_acquire_auto_depth_fn)(
    uint32_t eye, uint32_t expected_w, uint32_t expected_h, TxrAutoDepthEye *out);
typedef uint32_t (*txr_interop_v1_take_depth_pair_fn)(
    uint32_t expected_w, uint32_t expected_h, TxrAutoDepthEye *out);
#ifdef __cplusplus
}
#endif
