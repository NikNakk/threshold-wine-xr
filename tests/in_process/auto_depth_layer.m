// SPDX-License-Identifier: LGPL-2.1-or-later
// Build with ARC. Inject the exported Metal objects, exercise real layer bookkeeping.
#import "../../src/vulkan_layer/txr_metal_interop.m"
#include <assert.h>

static VkResult fake_submit(VkQueue q, uint32_t n, const VkSubmitInfo *info, VkFence fence)
{
    return VK_SUCCESS;
}
static void unexpected_export(VkDevice device, VkExportMetalObjectsInfoEXT *info) { assert(0); }

void record_depth(void *left, void *right, unsigned count, unsigned mask, int resolve, int discard)
{
    auto_depth = 1;
    Dev *d = &devs[0];
    d->key = d;
    d->device = (VkDevice)&d->key;
    d->queue_submit = fake_submit;
    d->export_metal = unexpected_export;
    VkCommandBuffer cmd = (VkCommandBuffer)&d->key;
    ad_cmds[0] = (AdCmd){.cmd = cmd};
    for (unsigned i = 0; i < count; ++i) {
        id<MTLTexture> t = (__bridge id)(i == 1 ? right : left);
        unsigned index = i == 1 && left != right ? 1 : 0;
        VkImage image = (VkImage)(uintptr_t)(index + 1);
        VkImageView view = (VkImageView)(uintptr_t)(index + 1);
        ad_images[index] = (AdImage){d->device, image, VK_FORMAT_D32_SFLOAT, t.width, t.height,
                                     t.sampleCount, t.arrayLength, t};
        ad_views[index] = (AdView){d->device, view, image, 0};
        VkRenderingAttachmentInfo depth = {
            .imageView = resolve ? (VkImageView)(uintptr_t)44 : view,
            .resolveMode = resolve ? VK_RESOLVE_MODE_SAMPLE_ZERO_BIT : VK_RESOLVE_MODE_NONE,
            .resolveImageView = resolve ? view : VK_NULL_HANDLE,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = discard ? VK_ATTACHMENT_STORE_OP_DONT_CARE : VK_ATTACHMENT_STORE_OP_STORE,
        };
        VkRenderingInfo info = {.layerCount = 1, .viewMask = mask, .pDepthAttachment = &depth};
        ad_begin_rendering_common(cmd, &info);
        for (unsigned j = 0; j < AD_MIN_DRAWS; ++j) ad_note_draw(cmd, 1);
        ad_end_rp_common(cmd);
    }
    VkSubmitInfo submit = {.commandBufferCount = 1, .pCommandBuffers = &cmd};
    assert(QueueSubmit((VkQueue)&d->key, 1, &submit, VK_NULL_HANDLE) == VK_SUCCESS);
}
