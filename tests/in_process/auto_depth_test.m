// SPDX-License-Identifier: LGPL-2.1-or-later
// Use the actual bridge shaders and a minimal OpenXR swapchain on a real Metal queue.
#import "../../src/in_process/graphics_native.m"
#include <assert.h>
struct openxr_instance_funcs g_xr_host_instance_dispatch_table;
extern uint32_t txr_interop_v1_take_depth_pair(uint32_t, uint32_t, TxrAutoDepthEye *);
extern void record_depth(void *, void *, unsigned, unsigned, int, int);

static uint32_t active(void) { return 1; }
static id<MTLTexture> target;
static id<MTLCommandQueue> queue;
static XrResult release_result;
static int blocking_release;
static unsigned releases, transfer_requests;
static int reject_transfer;
static XrResult create(XrSession s, const XrSwapchainCreateInfo *info, XrSwapchain *out)
{
    if (info->usageFlags & XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT) {
        transfer_requests++;
        if (reject_transfer) return XR_ERROR_FEATURE_UNSUPPORTED;
    }
    *out = (XrSwapchain)(uintptr_t)1;
    return XR_SUCCESS;
}
static XrResult destroy(XrSwapchain s) { return XR_SUCCESS; }
static XrResult enumerate(XrSwapchain s, uint32_t capacity, uint32_t *n, XrSwapchainImageBaseHeader *images)
{
    *n = 1;
    if (capacity) ((XrSwapchainImageMetalKHR *)images)->texture = target;
    return XR_SUCCESS;
}
static XrResult acquire(XrSwapchain s, const XrSwapchainImageAcquireInfo *info, uint32_t *idx)
{
    *idx = 0;
    return XR_SUCCESS;
}
static XrResult wait_image(XrSwapchain s, const XrSwapchainImageWaitInfo *info) { return XR_SUCCESS; }
static XrResult release_image(XrSwapchain s, const XrSwapchainImageReleaseInfo *info)
{
    releases++;
    if (blocking_release) {
        id<MTLCommandBuffer> barrier = [queue commandBuffer];
        [barrier commit];
        [barrier waitUntilCompleted];
        assert(barrier.status == MTLCommandBufferStatusCompleted);
    }
    return release_result;
}

static id<MTLTexture> texture(unsigned samples, unsigned layers, unsigned width)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                width:width height:512 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    td.textureType = layers > 1 ? (samples > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DArray) :
                     samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    td.sampleCount = samples;
    td.arrayLength = layers;
    id<MTLTexture> t = [queue.device newTextureWithDescriptor:td];
    assert(t);
    return [t autorelease];
}
static void fill(id<MTLTexture> t, unsigned slice, float z)
{
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = t;
    rp.depthAttachment.slice = slice;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.depthAttachment.clearDepth = z;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
    [cb commit];
}
static float readback(unsigned slice)
{
    id<MTLBuffer> b = [queue.device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(128,128,0)
               sourceSize:MTLSizeMake(1,1,1) toBuffer:b destinationOffset:0 destinationBytesPerRow:256
       destinationBytesPerImage:256];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(!cb.error);
    float value = *(float *)b.contents;
    [b release];
    return value;
}

static int attach(wine_XrSession *session)
{
    XrCompositionLayerProjection proj = {.viewCount = 2};
    XrCompositionLayerProjectionView views[2] = {0};
    XrCompositionLayerDepthInfoKHR depths[2];
    for (unsigned i = 0; i < 2; ++i) views[i].subImage.imageRect.extent = (XrExtent2Di){512,512};
    int ok = txr_attach_vk_auto_depth(session, &proj, views, depths);
    for (unsigned i = 0; i < 2; ++i) assert(views[i].next == (ok ? &depths[i] : NULL));
    return ok;
}

int main(void)
{
    @autoreleasepool {
        setenv("TXR_VK_AUTO_DEPTH", "1", 1);
        interop.active = active;
        interop.take_depth_pair = txr_interop_v1_take_depth_pair;
        g_xr_host_instance_dispatch_table = (struct openxr_instance_funcs){
            .p_xrCreateSwapchain = create, .p_xrDestroySwapchain = destroy,
            .p_xrEnumerateSwapchainImages = enumerate, .p_xrAcquireSwapchainImage = acquire,
            .p_xrWaitSwapchainImage = wait_image, .p_xrReleaseSwapchainImage = release_image,
        };
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        assert(gpu);
        queue = [gpu newCommandQueue];
        target = texture(1, 2, 512);
        wine_XrInstance instance = {.depth_layers_enabled = 1};
        wine_XrSession session = {.instance = &instance, .metal_device = gpu, .metal_queue = queue};
        for (unsigned n = 1; n <= 4; n *= 4) {
            id<MTLTexture> l = texture(n, 1, 512), r = texture(n, 1, 512);
            fill(l, 0, .25f);
            fill(r, 0, .75f);
            record_depth(l, r, 2, 0, 0, 0);
            assert(attach(&session));
            assert(readback(0) == .25f && readback(1) == .75f);
            if (n == 1) {
                TxrVkAutoDepthState *st = session.vk_auto_depth;
                assert(st->transfer_dst && !st->pso_1x && transfer_requests == 1);
                id<MTLTexture> packed = texture(1, 1, 1024);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                for (int e = 0; e < 2; ++e) {
                    [blit copyFromTexture:(e ? r : l) sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(512, 512, 1)
                                toTexture:packed destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(512 * e, 0, 0)];
                }
                [blit endEncoding];
                [cb commit];
                record_depth(packed, NULL, 1, 0, 0, 0);
                assert(attach(&session));
                assert(readback(0) == .25f && readback(1) == .75f);
                assert(!st->pso_1x);
                puts("PASS single-encoder stereo and side-by-side depth copy");
            }
            assert(!attach(&session));
            record_depth(l, l, 2, 0, 0, 0);
            assert(!attach(&session));
            record_depth(l, r, 3, 0, 0, 0);
            assert(!attach(&session));
            record_depth(l, r, 2, 0, 0, 1);
            assert(!attach(&session));
            record_depth(l, r, 2, 0, 0, 0);
            txr_drop_vk_auto_depth();
            assert(!attach(&session));
            printf("PASS %ux stereo .25/.75, reuse, extra pass, discard and frame reset\n", n);
        }
        id<MTLTexture> array = texture(1, 2, 512);
        fill(array, 0, .25f);
        fill(array, 1, .75f);
        record_depth(array, NULL, 1, 3, 1, 1);
        assert(attach(&session));
        assert(readback(0) == .25f && readback(1) == .75f);
        id<MTLTexture> ms = texture(4, 2, 512);
        fill(ms, 0, .25f);
        fill(ms, 1, .75f);
        record_depth(ms, NULL, 1, 3, 0, 0);
        assert(attach(&session));
        assert(readback(0) == .25f && readback(1) == .75f);
        puts("PASS 4x multisample array");
        blocking_release = 1;
        unsigned before = releases;
        record_depth(array, NULL, 1, 3, 1, 1);
        assert(attach(&session));
        assert(releases == before + 1);
        assert(readback(0) == .25f && readback(1) == .75f);
        blocking_release = 0;
        release_result = XR_ERROR_RUNTIME_FAILURE;
        record_depth(array, NULL, 1, 3, 1, 1);
        assert(!attach(&session));
        assert(releases == before + 2);
        txr_destroy_vk_auto_depth(&session);
        reject_transfer = 1;
        release_result = XR_SUCCESS;
        record_depth(array, NULL, 1, 3, 0, 0);
        assert(attach(&session));
        TxrVkAutoDepthState *fallback = session.vk_auto_depth;
        assert(!fallback->transfer_dst && fallback->pso_1x && transfer_requests == 2);
        assert(readback(0) == .25f && readback(1) == .75f);
        txr_destroy_vk_auto_depth(&session);
        puts("PASS transfer usage rejected, shader fallback");
        [queue release];
        [gpu release];
        puts("PASS multiview resolve, blocking release and single release on failure");
    }
}
