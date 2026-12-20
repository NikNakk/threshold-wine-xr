// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// Native graphics adaptation: Khronos Metal binding, runtime-owned images,
// and event ordering before Monado's release-queue completion barrier.
#if 0
#pragma makedep unix
#endif
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#undef LoadResource
#define LoadResource WINE_LoadResource
#define BOOL WINE_BOOL
#include "openxr_private.h"
#undef BOOL
#undef LoadResource
#include <stdio.h>
#include "graphics_vulkan.h"
static wine_XrSession *active_session;
// Only expose depth formats with an exact representation on both sides.
static const struct { int64_t dxgi, vk, metal; bool depth; } formats[] = {
    {28, 37, MTLPixelFormatRGBA8Unorm, false},
    {29, 43, MTLPixelFormatRGBA8Unorm_sRGB, false},
    {87, 44, MTLPixelFormatBGRA8Unorm, false},
    {91, 50, MTLPixelFormatBGRA8Unorm_sRGB, false},
    {10, 97, MTLPixelFormatRGBA16Float, false},
    {40, 126, MTLPixelFormatDepth32Float, true},
    {20, 130, MTLPixelFormatDepth32Float_Stencil8, true},
    {55, 124, MTLPixelFormatDepth16Unorm, true},
};
static int64_t map_format(int64_t format, int to_metal, const wine_XrSession *session)
{
    for (unsigned i = 0; i < ARRAY_SIZE(formats); ++i) {
        if (formats[i].depth && !session->instance->depth_layers_enabled) continue;
        int64_t guest = session->vulkan ? formats[i].vk : formats[i].dxgi;
        if (format == (to_metal ? guest : formats[i].metal))
            return to_metal ? formats[i].metal : guest;
    }
    return 0;
}
void mw_native_instance_cleanup(wine_XrInstance *instance)
{
    @autoreleasepool { [(id)instance->required_metal_device release]; }
    instance->required_metal_device = NULL;
}
static XrResult native_graphics_requirements(XrInstance instance, XrSystemId system)
{
    wine_XrInstance *wrapper = wine_instance_from_handle(instance);
    XrGraphicsRequirementsMetalKHR native = {XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR};
    XrResult result = g_xr_host_instance_dispatch_table.p_xrGetMetalGraphicsRequirementsKHR(
        wrapper->host_instance, system, &native);
    if (XR_SUCCEEDED(result)) @autoreleasepool {
        [(id)wrapper->required_metal_device release];
        wrapper->required_metal_device = [(id)native.metalDevice retain];
    }
    return result;
}
XrResult wine_xrGetD3D11GraphicsRequirementsKHR(XrInstance instance, XrSystemId system,
                                              XrGraphicsRequirementsD3D11KHR *requirements)
{
    return native_graphics_requirements(instance, system);
}
XrResult wine_xrCreateSession(XrInstance instance, const XrSessionCreateInfo *info, XrSession *session, void *wrapper_ptr)
{
    wine_XrSession *wrapper = wrapper_ptr;
    wine_XrInstance *parent = wine_instance_from_handle(instance);
    if (active_session) return XR_ERROR_LIMIT_REACHED;
    if (!parent->required_metal_device) return XR_ERROR_GRAPHICS_REQUIREMENTS_CALL_MISSING;
    @autoreleasepool {
        id<MTLDevice> device = (id<MTLDevice>)wrapper->metal_device;
        if (!device || device.registryID != [(id<MTLDevice>)parent->required_metal_device registryID])
            return XR_ERROR_GRAPHICS_DEVICE_INVALID;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLSharedEvent> event = [device newSharedEvent];
        if (!queue || !event) { [queue release]; [event release]; return XR_ERROR_OUT_OF_MEMORY; }
        XrGraphicsBindingMetalKHR binding = {XR_TYPE_GRAPHICS_BINDING_METAL_KHR, NULL, queue};
        XrSessionCreateInfo native = *info;
        native.next = &binding;
        XrResult result = g_xr_host_instance_dispatch_table.p_xrCreateSession(parent->host_instance, &native, session);
        if (XR_FAILED(result)) { [queue release]; [event release]; return result; }
        wrapper->metal_queue = queue;
        wrapper->metal_event = event;
        active_session = wrapper;
        fprintf(stderr, "wineopenxr: native Metal session queue=%p completion-event=%p\n", queue, event);
        return result;
    }
}
static void gaze_forget_session(wine_XrSession *session);
XrResult wine_xrDestroySession(XrSession session)
{
    extern void txr_destroy_vk_auto_depth(wine_XrSession *);
    wine_XrSession *wrapper = wine_session_from_handle(session);
    gaze_forget_session(wrapper); // its foveation profile dies with the runtime session
    txr_destroy_vk_auto_depth(wrapper);
    XrResult result = g_xr_host_instance_dispatch_table.p_xrDestroySession(wrapper->host_session);
    if (XR_SUCCEEDED(result)) @autoreleasepool {
        [(id)wrapper->metal_queue release]; [(id)wrapper->metal_event release];
        wrapper->metal_queue = wrapper->metal_event = NULL;
        active_session = NULL;
    }
    return result;
}
XrResult wine_xrEnumerateSwapchainFormats(XrSession session, uint32_t capacity, uint32_t *count, int64_t *formats)
{
    if (!count || (capacity && !formats)) return XR_ERROR_VALIDATION_FAILURE;
    wine_XrSession *wrapper = wine_session_from_handle(session);
    uint32_t native_count = 0;
    XrResult result = g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainFormats(wrapper->host_session, 0, &native_count, NULL);
    if (XR_FAILED(result)) return result;
    int64_t *native = calloc(native_count, sizeof(*native));
    if (!native) return XR_ERROR_OUT_OF_MEMORY;
    result = g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainFormats(wrapper->host_session, native_count, &native_count, native);
    *count = 0;
    if (XR_SUCCEEDED(result)) for (uint32_t i = 0; i < native_count; ++i) {
        int64_t mapped = map_format(native[i], 0, wrapper);
        if (mapped) {
            if (formats && *count < capacity) formats[*count] = mapped;
            ++*count;
        }
    }
    free(native);
    if (XR_SUCCEEDED(result) && capacity && capacity < *count) return XR_ERROR_SIZE_INSUFFICIENT;
    return result;
}
static void apply_image_maps(wine_XrSession *session, XrSwapchain host_swapchain);
XrResult wine_xrCreateSwapchain(XrSession session, const XrSwapchainCreateInfo *info, XrSwapchain *swapchain)
{
    fprintf(stderr, "wineopenxr: swapchain %ux%u array=%u samples=%u usage=%#llx format=%lld\n", info->width,
            info->height, info->arraySize, info->sampleCount, (unsigned long long)info->usageFlags, (long long)info->format);
    XrSwapchainCreateInfo native = *info;
    native.format = map_format(info->format, 1, wine_session_from_handle(session));
    if (!native.format) return XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED;
    const bool depth = native.format == MTLPixelFormatDepth32Float ||
                       native.format == MTLPixelFormatDepth32Float_Stencil8 || native.format == MTLPixelFormatDepth16Unorm;
    if (depth != ((info->usageFlags & XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) != 0) ||
        (depth && (info->next || (info->usageFlags & XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT))))
        return XR_ERROR_FEATURE_UNSUPPORTED;
    const XrSwapchainCreateInfoFoveationFB *foveation = info->next;
    bool valid_next = !foveation ||
        ((wine_session_from_handle(session)->instance->foveation_extensions & (1u << 1)) &&
         foveation->type == XR_TYPE_SWAPCHAIN_CREATE_INFO_FOVEATION_FB && !foveation->next);
    if (!valid_next || info->faceCount != 1 || info->sampleCount != 1 || info->mipCount != 1 || !info->arraySize ||
        (info->usageFlags & ~(XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT |
                             XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                             XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT | XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT |
                             XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT))) {
        fprintf(stderr, "wineopenxr: unsupported swapchain next=%p faces=%u samples=%u mips=%u array=%u usage=0x%llx\n",
                info->next, info->faceCount, info->sampleCount, info->mipCount, info->arraySize,
                (unsigned long long)info->usageFlags);
        return XR_ERROR_FEATURE_UNSUPPORTED;
    }
    // OpenComposite requests transfer-destination usage for its OpenVR submit
    // operation. Preserve the flag; importing these runtime-owned images still
    // introduces no copy in the D3D11-to-Metal runtime bridge.
    // Gaze foveation updates this swapchain's runtime foveation state; it never selects a
    // runtime map, so submitted images stay ordinary for the compositor.
    XrSwapchainCreateInfoFoveationFB gaze_info = {XR_TYPE_SWAPCHAIN_CREATE_INFO_FOVEATION_FB};
    wine_XrSession *wrapped = wine_session_from_handle(session);
    if (!depth && wrapped->instance->gaze_foveation == 1 && !native.next) native.next = &gaze_info;
    XrResult result = g_xr_host_instance_dispatch_table.p_xrCreateSwapchain(wrapped->host_session, &native, swapchain);
    // Image maps for a Vulkan session, whichever APIs the instance enabled: an OpenVR layer
    // such as xrizer enables D3D11 and Vulkan and renders through either.
    if (XR_SUCCEEDED(result) && native.next == &gaze_info &&
        (wrapped->instance->monado_foveation_provider == 3 ||
         (wrapped->instance->monado_foveation_provider && wrapped->vulkan)))
        apply_image_maps(wrapped, *swapchain);
    return result;
}

int32_t mw_foveation_call(void *args)
{
    struct mw_foveation_params *p = args;
    p->map = 0;
    wine_XrSwapchain *swap = wine_swapchain_from_handle(p->swapchain);
    wine_XrInstance *instance = swap->session->instance;
    if (!instance->foveation_d3d11_enabled || !instance->native_get_foveation_metal) {
        p->result = XR_ERROR_FUNCTION_UNSUPPORTED;
        return 0;
    }
    XrFoveationMetalStateMNDX state = {XR_TYPE_FOVEATION_METAL_STATE_MNDX};
    p->result = ((PFN_xrGetFoveationMetalStateMNDX)instance->native_get_foveation_metal)(
        swap->host_swapchain, p->view_index, 0, &state);
    if (XR_SUCCEEDED(p->result)) {
        p->state->foveationEnabled = state.foveationEnabled;
        p->state->physicalWidth = state.physicalWidth;
        p->state->physicalHeight = state.physicalHeight;
        p->state->revision = state.revision;
        p->map = (uint64_t)state.rasterizationRateMap;
    }
    return 0;
}
// MWXR_CAPTURE_DIR=dir MWXR_CAPTURE_EVERY=n [MWXR_CAPTURE_MAX=m]: every n-th release of a swapchain
// image, up to six times, write each array layer as dir/eye-K-L.png (debugging only;
// it waits for the GPU).
#pragma push_macro("interface")
#undef interface
#import <CoreGraphics/CGBitmapContext.h>
#import <ImageIO/CGImageDestination.h>
#pragma pop_macro("interface")
static void capture_release(id<MTLCommandQueue> queue, id<MTLTexture> texture)
{
    static const char *dir; static int every = -1, taken, most = 6; static unsigned count;
    if (every < 0) {
        const char *e = getenv("MWXR_CAPTURE_EVERY"); dir = getenv("MWXR_CAPTURE_DIR");
        every = dir && *dir && e ? atoi(e) : 0;
        const char *m = getenv("MWXR_CAPTURE_MAX"); // default 6
        if (m && atoi(m) > 0) most = atoi(m);
    }
    if (every <= 0 || !texture || taken >= most || ++count % every) return;
    MTLPixelFormat f = texture.pixelFormat;
    BOOL bgra = f == MTLPixelFormatBGRA8Unorm || f == MTLPixelFormatBGRA8Unorm_sRGB;
    if (!bgra && f != MTLPixelFormatRGBA8Unorm && f != MTLPixelFormatRGBA8Unorm_sRGB) return;
    ++taken;
    NSUInteger w = texture.width, h = texture.height, layers = texture.arrayLength, row = w * 4;
    id<MTLBuffer> buffer = [texture.device newBufferWithLength:row * h * layers options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (NSUInteger l = 0; l < layers; ++l)
        [blit copyFromTexture:texture sourceSlice:l sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1) toBuffer:buffer destinationOffset:l * row * h
      destinationBytesPerRow:row destinationBytesPerImage:row * h];
    [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    for (NSUInteger l = 0; l < layers; ++l) {
        CGBitmapInfo info = bgra ? (kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst)
                                 : (kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast);
        CGContextRef ctx = CGBitmapContextCreate((char *)buffer.contents + l * row * h, w, h, 8, row, space, info);
        CGImageRef image = CGBitmapContextCreateImage(ctx);
        NSString *path = [NSString stringWithFormat:@"%s/eye-%d-%lu.png", dir, taken, (unsigned long)l];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:path],
                                                                     CFSTR("public.png"), 1, NULL);
        if (dest) { CGImageDestinationAddImage(dest, image, NULL); CGImageDestinationFinalize(dest); CFRelease(dest); }
        CGImageRelease(image); CGContextRelease(ctx);
    }
    CGColorSpaceRelease(space);
    [buffer release];
    fprintf(stderr, "wineopenxr: captured %lux%lu x%lu to %s (eye-%d-*)\n", (unsigned long)w, (unsigned long)h,
            (unsigned long)layers, dir, taken);
}
// KosmicKrisp's frame boundary (found with its profile entry point): a released eye image
// ends the application's frame, so implicit foveation may take a new gaze map from the
// next frame's first pass, never in the middle of one.
static void (*kk_frame_boundary)(void);
XrResult wine_xrReleaseSwapchainImage(XrSwapchain swapchain, const XrSwapchainImageReleaseInfo *info)
{
    wine_XrSwapchain *wrapper = wine_swapchain_from_handle(swapchain);
    wine_XrSession *session = wrapper->session;
    const bool depth = (wrapper->info.usageFlags & XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) != 0;
    if (!depth && kk_frame_boundary) kk_frame_boundary();
    @autoreleasepool {
        id<MTLCommandBuffer> buffer = [(id<MTLCommandQueue>)session->metal_queue commandBuffer];
        // D3D11 signals the event from DXMT; Vulkan from the application's queue (a timeline
        // semaphore on the same event). A Vulkan session still on the CPU fence wait has
        // fence_value 0, which is already reached.
        [buffer encodeWaitForEvent:(id<MTLSharedEvent>)session->metal_event value:session->fence_value];
        if (wrapper->copy_source) {
            // Explicit, logged graphics copy fallback only; zero-copy backends never set it.
            id<MTLBlitCommandEncoder> blit = [buffer blitCommandEncoder];
            [blit copyFromTexture:(id<MTLTexture>)wrapper->copy_source toTexture:(id<MTLTexture>)wrapper->copy_target];
            [blit endEncoding];
        }
        [buffer commit];
        if (!depth && wrapper->capture_texture) capture_release((id<MTLCommandQueue>)session->metal_queue, (id<MTLTexture>)wrapper->capture_texture);
        // Monado commits and completes an empty command buffer on this same
        // queue in release, so it waits for the earlier DXMT producer signal.
        return g_xr_host_instance_dispatch_table.p_xrReleaseSwapchainImage(wrapper->host_swapchain, info);
    }
}

// --- MWXR_GAZE_FOVEATION="outer[,core,edge[,step]]" -------------------------------------
// One separable rate map over the packed stereo target, in angular terms through each
// view's own FOV: full rate within `core` degrees of the centre, smoothstep to `outer` at
// `edge` degrees. The centre is Monado's private gaze (XR_META_foveation_eye_tracked),
// quantised to `step` degrees. Without valid gaze the centre is straight ahead with the
// wider fixed profile (20/35 degrees), as DXMT_STAY_WARPED_FIXED_PROFILE=psvr2 does.
// MWXR_GAZE_FOVEATION_FIXED=1 forces that; MWXR_GAZE_FOVEATION_TEST=1 sweeps a synthetic gaze
// (2 holds it straight ahead, for timing a profile).
#include <math.h>
static struct {
    wine_XrSession *session; XrSession host_session; XrFoveationProfileFB profile;
    int eye_tracked, configured, force_fixed, test, runtime_valid, runtime_trace;
    float outer, core, edge, step, yaw, pitch; int have_gaze, mode; unsigned invalid_calls, built; uint64_t calls;
    id<MTLRasterizationRateMap> runtime_map;
    NSMutableDictionary *maps; uint64_t current; int valid_logged;
    uint32_t logged_width, logged_height; int32_t logged_extent;
} gaze;
// A session's profile belongs to its runtime session. NMS (through xrizer) destroys its first
// session and creates another, which can reuse the wrapper's address: the state must not
// outlive the session, or every update names a destroyed profile (XR_ERROR_HANDLE_INVALID).
static void gaze_forget_session(wine_XrSession *session)
{
    if (gaze.session != session) return;
    if (gaze.profile) g_xr_host_instance_dispatch_table.p_xrDestroyFoveationProfileFB(gaze.profile);
    @autoreleasepool { [gaze.maps release]; [gaze.runtime_map release]; }
    memset(&gaze, 0, sizeof(gaze));
}
static float gaze_rate(float delta, float core, float edge, float outer)
{
    float t = (fabsf(delta) - core) / fmaxf(edge - core, .01f);
    t = fminf(1.f, fmaxf(0.f, t));
    t = t * t * (3.f - 2.f * t);
    return 1.f + (outer - 1.f) * t;
}
// MWXR_KK_FOVEATION=1|flip: also give the profile to KosmicKrisp in this process, for a
// Vulkan or OpenGL (Zink) application that renders its eyes itself (KK_IMPLICIT_FDM=auto;
// docs/build-and-run.md). Per eye, so it fits a per-eye or a side-by-side target.
// "flip": the application's images are bottom-up (OpenGL).
#include <dlfcn.h>
#include <mach-o/dyld.h>
static void gaze_push_kosmickrisp(const struct mw_gaze_foveation_params *p, float yaw, float pitch,
                                  float core, float edge)
{
    enum { count = 64 };
    typedef void (*set_profile_fn)(uint32_t, uint32_t, uint32_t, const float *, const float *, const float *);
    static set_profile_fn set_profile;
    static int mode = -1, pushed;
    static unsigned attempts;
    static float last[5];
    if (mode < 0) {
        const char *text = getenv("MWXR_KK_FOVEATION");
        mode = !text ? 0 : !strcmp(text, "flip") ? 2 : !strcmp(text, "1") ? 1 : 0;
    }
    if (!mode || p->rects[0].extent.width <= 0 || p->rects[0].extent.height <= 0) return;
    if (!set_profile) {
        // The Vulkan loader opens the driver privately, so find it by its image name.
        if (attempts++ % 300) return;
        for (uint32_t i = 0; i < _dyld_image_count() && !set_profile; ++i) {
            const char *name = _dyld_get_image_name(i);
            if (!name || !strstr(name, "libvulkan_kosmickrisp")) continue;
            void *handle = dlopen(name, RTLD_LAZY | RTLD_NOLOAD);
            if (handle) {
                set_profile = (set_profile_fn)dlsym(handle, "kk_implicit_fdm_set_profile");
                kk_frame_boundary = (void (*)(void))dlsym(handle, "kk_implicit_fdm_frame_boundary");
            }
        }
        if (!set_profile) {
            if (attempts == 1) fprintf(stderr, "wineopenxr: KosmicKrisp foveation: driver not loaded yet\n");
            return;
        }
        fprintf(stderr, "wineopenxr: KosmicKrisp foveation: driver found%s\n", mode == 2 ? ", bottom-up images" : "");
    }
    const float now[5] = {yaw, pitch, core, edge, (float)p->rects[0].extent.width * 4096.f + p->rects[0].extent.height};
    if (pushed && !memcmp(now, last, sizeof(now))) return;
    memcpy(last, now, sizeof(now));
    const float deg = 57.29577951308232f;
    float horizontal[2][count], vertical[count];
    for (unsigned i = 0; i < count; ++i) {
        float rate = gaze.outer;
        for (unsigned v = 0; v < 2; ++v) {
            float l = tanf(p->fovs[v].angleLeft), r = tanf(p->fovs[v].angleRight);
            float angle = atanf(l + (i + .5f) / count * (r - l)) * deg;
            horizontal[v][i] = gaze_rate(angle - yaw, core, edge, gaze.outer);
            float u = tanf(p->fovs[v].angleUp), d = tanf(p->fovs[v].angleDown);
            angle = atanf(u - (i + .5f) / count * (u - d)) * deg;
            rate = fmaxf(rate, gaze_rate(angle - pitch, core, edge, gaze.outer));
        }
        vertical[mode == 2 ? count - 1 - i : i] = rate;
    }
    set_profile((uint32_t)p->rects[0].extent.width, (uint32_t)p->rects[0].extent.height, count,
                horizontal[0], horizontal[1], vertical);
    if (!pushed++) fprintf(stderr, "wineopenxr: KosmicKrisp foveation: view %dx%d, first profile sent\n",
                           p->rects[0].extent.width, p->rects[0].extent.height);
}
static id<MTLRasterizationRateMap> gaze_build(id<MTLDevice> device, const struct mw_gaze_foveation_params *p,
                                              float yaw, float pitch, float core, float edge)
{
    enum { columns = 64, rows = 32 };
    const float deg = 57.29577951308232f;
    MTLRasterizationRateLayerDescriptor *layer =
        [[MTLRasterizationRateLayerDescriptor alloc] initWithSampleCount:MTLSizeMake(columns, rows, 1)];
    for (unsigned i = 0; i < columns; ++i) {
        float x = (i + .5f) / columns * p->width, rate = gaze.outer;
        for (unsigned v = 0; v < 2; ++v) {
            const XrRect2Di *r = &p->rects[v];
            if (x < r->offset.x || x >= r->offset.x + r->extent.width) continue;
            float l = tanf(p->fovs[v].angleLeft), rt = tanf(p->fovs[v].angleRight);
            float angle = atanf(l + (x - r->offset.x) / r->extent.width * (rt - l)) * deg;
            rate = fmaxf(rate, gaze_rate(angle - yaw, core, edge, gaze.outer));
        }
        layer.horizontal[i] = @(rate);
    }
    for (unsigned j = 0; j < rows; ++j) {
        float y = (j + .5f) / rows * p->height, rate = gaze.outer;
        for (unsigned v = 0; v < 2; ++v) {
            const XrRect2Di *r = &p->rects[v];
            if (y < r->offset.y || y >= r->offset.y + r->extent.height) continue;
            float u = tanf(p->fovs[v].angleUp), d = tanf(p->fovs[v].angleDown);
            float angle = atanf(u - (y - r->offset.y) / r->extent.height * (u - d)) * deg;
            rate = fmaxf(rate, gaze_rate(angle - pitch, core, edge, gaze.outer));
        }
        layer.vertical[j] = @(rate);
    }
    MTLRasterizationRateMapDescriptor *desc = [MTLRasterizationRateMapDescriptor
        rasterizationRateMapDescriptorWithScreenSize:MTLSizeMake(p->width, p->height, 1) layer:layer];
    id<MTLRasterizationRateMap> map = [device newRasterizationRateMapWithDescriptor:desc];
    [layer release];
    return map;
}
// The profile's numbers (outer,core,edge,step). MWXR_GAZE_FOVEATION switches gaze foveation
// on and carries them; MWXR_GAZE_FOVEATION_PROFILE, when set, replaces just the numbers, so a
// launcher can offer profiles while one setting keeps foveation on.
static const char *gaze_profile_text(void)
{
    const char *profile = getenv("MWXR_GAZE_FOVEATION_PROFILE");
    return profile && *profile ? profile : getenv("MWXR_GAZE_FOVEATION");
}
// An angular profile (XR_MNDX_foveation_metal) with the shape MWXR_ANGULAR_PROFILE and
// MWXR_ANGULAR_SIGMA_DEGREES select.
static XrResult create_angular_profile(wine_XrSession *session, float outer, float core, float edge, float step,
                                       int eye_tracked, XrFoveationProfileFB *out)
{
    XrFoveationMetalAngularProfileCreateInfoMNDX angular = {
        XR_TYPE_FOVEATION_METAL_ANGULAR_PROFILE_CREATE_INFO_MNDX, NULL, outer, core, edge, step,
        eye_tracked ? XR_TRUE : XR_FALSE};
    XrFoveationMetalAngularShapeCreateInfoMNDX shape = {
        XR_TYPE_FOVEATION_METAL_ANGULAR_SHAPE_CREATE_INFO_MNDX,NULL,XR_FOVEATION_METAL_ANGULAR_SHAPE_SMOOTHSTEP_MNDX,15.f};
    const char *name=getenv("MWXR_ANGULAR_PROFILE"), *sigma=getenv("MWXR_ANGULAR_SIGMA_DEGREES");
    if (name && strcmp(name,"smoothstep")) {
        if (!strcmp(name,"gaussian-clamped")) shape.shape=XR_FOVEATION_METAL_ANGULAR_SHAPE_GAUSSIAN_CLAMPED_MNDX;
        else if (!strcmp(name,"gaussian-floor")) shape.shape=XR_FOVEATION_METAL_ANGULAR_SHAPE_GAUSSIAN_FLOOR_MNDX;
        else if (!strcmp(name,"gaussian-core")) shape.shape=XR_FOVEATION_METAL_ANGULAR_SHAPE_GAUSSIAN_CORE_MNDX;
        else return XR_ERROR_VALIDATION_FAILURE;
        if (sigma) {
            char *end=NULL; shape.sigmaDegrees=strtof(sigma,&end);
            if (end==sigma || *end || !isfinite(shape.sigmaDegrees)) return XR_ERROR_VALIDATION_FAILURE;
        }
        angular.next=&shape;
    }
    if (sigma && (!name || !strcmp(name,"smoothstep"))) return XR_ERROR_VALIDATION_FAILURE;
    fprintf(stderr,"wineopenxr: angular shape=%s sigma=%.6g degrees\n",name?name:"smoothstep",shape.sigmaDegrees);
    XrFoveationProfileCreateInfoFB info = {XR_TYPE_FOVEATION_PROFILE_CREATE_INFO_FB,&angular};
    return g_xr_host_instance_dispatch_table.p_xrCreateFoveationProfileFB(session->host_session,&info,out);
}

// Vulkan applications (monado_foveation_provider 3): Monado publishes maps and per-eye
// profiles on each image of a swapchain carrying an angular profile, for the Vulkan
// driver. The swapchain keeps its own copy, so the profile is destroyed straight away.
static void apply_image_maps(wine_XrSession *session, XrSwapchain host_swapchain)
{
    float outer=.3f, core=12.f, edge=27.f, step=2.f;
    const char *text=gaze_profile_text();
    if (text) sscanf(text,"%f,%f,%f,%f",&outer,&core,&edge,&step);
    outer=fmaxf(.1f,fminf(1.f,outer)); step=fmaxf(.25f,fminf(10.f,step));
    core=fmaxf(1.f,core); edge=fmaxf(core+1.f,edge);
    const char *fixed=getenv("MWXR_GAZE_FOVEATION_FIXED");
    const int eye_tracked=!(fixed && !strcmp(fixed,"1"));
    XrFoveationProfileFB profile=XR_NULL_HANDLE;
    XrResult result=create_angular_profile(session,outer,core,edge,step,eye_tracked,&profile);
    if (XR_SUCCEEDED(result)) {
        XrSwapchainStateFoveationFB state={XR_TYPE_SWAPCHAIN_STATE_FOVEATION_FB,NULL,0,profile};
        result=g_xr_host_instance_dispatch_table.p_xrUpdateSwapchainFB(host_swapchain,
            (const XrSwapchainStateBaseHeaderFB *)&state);
        g_xr_host_instance_dispatch_table.p_xrDestroyFoveationProfileFB(profile);
    }
    fprintf(stderr,"wineopenxr: Monado image maps on swapchain %p: profile=%g,%g,%g,%g %s result=%d\n",
            (void *)host_swapchain,outer,core,edge,step,eye_tracked?"runtime gaze":"fixed",result);
}

// Angular v5: the bridge passes render geometry; Monado owns gaze filtering,
// profile evaluation and the map cache. No FB swapchain update/selecting query.
static int32_t runtime_angular_foveation(struct mw_gaze_foveation_params *p, wine_XrSession *session,
                                        id<MTLDevice> device)
{
    @autoreleasepool {
        if (gaze.session != session || gaze.host_session != session->host_session) {
            [gaze.maps release]; [gaze.runtime_map release]; memset(&gaze, 0, sizeof(gaze));
            gaze.session = session; gaze.host_session = session->host_session;
            const char *fixed = getenv("MWXR_GAZE_FOVEATION_FIXED"), *trace = getenv("MWXR_FOVEATION_TRACE");
            gaze.force_fixed = fixed && !strcmp(fixed, "1");
            gaze.runtime_trace = trace && !strcmp(trace, "1");
            gaze.outer=.3f; gaze.core=12.f; gaze.edge=27.f; gaze.step=2.f;
            const char *text=gaze_profile_text();
            if(text) sscanf(text,"%f,%f,%f,%f",&gaze.outer,&gaze.core,&gaze.edge,&gaze.step);
            gaze.outer=fmaxf(.1f,fminf(1.f,gaze.outer)); gaze.step=fmaxf(.25f,fminf(10.f,gaze.step));
            gaze.core=fmaxf(1.f,gaze.core); gaze.edge=fmaxf(gaze.core+1.f,gaze.edge);
            fprintf(stderr,"wineopenxr: Monado angular map provider active (%s) profile=%g,%g,%g,%g\n",
                    gaze.force_fixed?"fixed":"runtime gaze",gaze.outer,gaze.core,gaze.edge,gaze.step);
        }
        if(!gaze.profile) {
            p->result=create_angular_profile(session,gaze.outer,gaze.core,gaze.edge,gaze.step,!gaze.force_fixed,&gaze.profile);
            if(XR_FAILED(p->result)) return 0;
        }
        XrFoveationMetalAngularLookupInfoMNDX info={XR_TYPE_FOVEATION_METAL_ANGULAR_LOOKUP_INFO_MNDX};
        info.width=p->width; info.height=p->height; info.referenceViewIndex=p->view_indices[0];
        for(unsigned i=0;i<2;++i) { info.views[i].imageRect=p->rects[i]; info.views[i].fov=p->fovs[i]; }
        XrFoveationMetalAngularDiagnosticsMNDX diag={XR_TYPE_FOVEATION_METAL_ANGULAR_DIAGNOSTICS_MNDX};
        XrFoveationMetalStateMNDX state={XR_TYPE_FOVEATION_METAL_STATE_MNDX,gaze.runtime_trace?&diag:NULL};
        PFN_xrLookupFoveationMetalAngularStateMNDX lookup=session->instance->native_lookup_foveation_extent;
        p->result=lookup(gaze.profile,&info,&state); if(XR_FAILED(p->result)) return 0;
        id<MTLRasterizationRateMap> map=state.foveationEnabled?(id<MTLRasterizationRateMap>)state.rasterizationRateMap:nil;
        if(state.foveationEnabled && (!map || map.device.registryID!=device.registryID || map.layerCount!=1 ||
            map.screenSize.width!=p->width || map.screenSize.height!=p->height)) { p->result=XR_ERROR_GRAPHICS_DEVICE_INVALID; return 0; }
        int changed=map!=gaze.runtime_map;
        if(changed) { [map retain]; [gaze.runtime_map release]; gaze.runtime_map=map; }
        p->map=(uint64_t)map;
        if(gaze.runtime_trace && (!gaze.calls || changed || gaze.runtime_valid!=(int)diag.gazeValid ||
            gaze.logged_width!=p->width || gaze.logged_height!=p->height)) {
            fprintf(stderr,"wineopenxr: Monado map provider target=%ux%u physical=%ux%u revision=%u gaze=%s valid=%d angular=1 held=%u builds=%u\n",
                p->width,p->height,state.physicalWidth,state.physicalHeight,state.revision,
                gaze.force_fixed?"fixed":"runtime",(int)diag.gazeValid,diag.hasGaze,diag.buildCount);
            gaze.runtime_valid=diag.gazeValid; gaze.logged_width=p->width; gaze.logged_height=p->height;
        }
        ++gaze.calls;
    }
    return 0;
}
// Runtime-owned policy and map construction. This path never calls the
// selecting Get transport: DXMT reconstructs the final ordinary output itself.
static int32_t runtime_gaze_foveation(struct mw_gaze_foveation_params *p, wine_XrSwapchain *swap,
                                     wine_XrSession *session, id<MTLDevice> device)
{
    @autoreleasepool {
        if (gaze.session != session || gaze.host_session != session->host_session) {
            [gaze.maps release]; [gaze.runtime_map release];
            memset(&gaze, 0, sizeof(gaze));
            gaze.session = session; gaze.host_session = session->host_session;
            const char *fixed = getenv("MWXR_GAZE_FOVEATION_FIXED");
            gaze.force_fixed = fixed && !strcmp(fixed, "1");
            const char *trace = getenv("MWXR_FOVEATION_TRACE");
            gaze.runtime_trace = trace && !strcmp(trace, "1");
            fprintf(stderr, "wineopenxr: Monado map provider active (%s)\n", gaze.force_fixed ? "fixed" : "runtime gaze");
        }
        if (!gaze.profile) {
            XrFoveationEyeTrackedProfileCreateInfoMETA eye = {XR_TYPE_FOVEATION_EYE_TRACKED_PROFILE_CREATE_INFO_META};
            XrFoveationLevelProfileCreateInfoFB level = {XR_TYPE_FOVEATION_LEVEL_PROFILE_CREATE_INFO_FB,
                gaze.force_fixed ? NULL : &eye, XR_FOVEATION_LEVEL_HIGH_FB, 0.f, XR_FOVEATION_DYNAMIC_DISABLED_FB};
            XrFoveationProfileCreateInfoFB info = {XR_TYPE_FOVEATION_PROFILE_CREATE_INFO_FB, &level};
            p->result = g_xr_host_instance_dispatch_table.p_xrCreateFoveationProfileFB(session->host_session, &info, &gaze.profile);
            if (XR_FAILED(p->result)) return 0;
        }
        // Fixed policy has no per-frame input to refresh. Applying it again
        // would repeat FOV/transport work without changing a map. Tracked
        // policy still refreshes every frame until the runtime samples it as
        // part of its frame lifecycle.
        if (!gaze.force_fixed || !swap->monado_profile_applied) {
            XrSwapchainStateFoveationFB update = {XR_TYPE_SWAPCHAIN_STATE_FOVEATION_FB, NULL, 0, gaze.profile};
            p->result = g_xr_host_instance_dispatch_table.p_xrUpdateSwapchainFB(swap->host_swapchain,
                                                                            (const XrSwapchainStateBaseHeaderFB *)&update);
            if (XR_FAILED(p->result)) return 0;
            swap->monado_profile_applied = 1;
        }
        XrFoveationMetalViewMNDX views[2] = {{p->view_indices[0], p->rects[0]}, {p->view_indices[1], p->rects[1]}};
        XrFoveationMetalPackedStateMNDX packed = {0};
        packed.type = XR_TYPE_FOVEATION_METAL_PACKED_STATE_MNDX; packed.viewCount = 2; packed.views = views;
        XrFoveationMetalStateMNDX state = {XR_TYPE_FOVEATION_METAL_STATE_MNDX, &packed};
        PFN_xrLookupFoveationMetalStateForExtentMNDX lookup = session->instance->native_lookup_foveation_extent;
        p->result = lookup(swap->host_swapchain, 0, 0, p->width, p->height, &state);
        if (XR_FAILED(p->result)) return 0;
        id<MTLRasterizationRateMap> map = state.foveationEnabled ? (id<MTLRasterizationRateMap>)state.rasterizationRateMap : nil;
        if (state.foveationEnabled && (!map || map.device.registryID != device.registryID || map.layerCount != 1 ||
            map.screenSize.width != p->width || map.screenSize.height != p->height)) {
            p->result = XR_ERROR_GRAPHICS_DEVICE_INVALID;
            return 0;
        }
        int gaze_valid = -1;
        if (gaze.runtime_trace && !gaze.force_fixed) {
            XrFoveationEyeTrackedStateMETA eye_state = {XR_TYPE_FOVEATION_EYE_TRACKED_STATE_META};
            if (XR_SUCCEEDED(g_xr_host_instance_dispatch_table.p_xrGetFoveationEyeTrackedStateMETA(session->host_session, &eye_state)))
                gaze_valid = !!(eye_state.flags & XR_FOVEATION_EYE_TRACKED_STATE_VALID_BIT_META);
        }
        // Own a snapshot across future policy updates/lookups and the PE call.
        const int changed = map != gaze.runtime_map;
        if (changed) { [map retain]; [gaze.runtime_map release]; gaze.runtime_map = map; }
        p->map = (uint64_t)map;
        if (gaze.runtime_trace && (gaze.calls == 0 || changed || gaze_valid != gaze.runtime_valid || gaze.logged_width != p->width || gaze.logged_height != p->height)) {
            gaze.logged_width = p->width; gaze.logged_height = p->height;
            fprintf(stderr, "wineopenxr: Monado map provider target=%ux%u physical=%ux%u revision=%u gaze=%s valid=%d\n",
                    p->width, p->height, state.physicalWidth, state.physicalHeight, state.revision,
                    gaze.force_fixed ? "fixed" : "runtime", gaze_valid);
            gaze.runtime_valid = gaze_valid;
        }
        ++gaze.calls;
    }
    return 0;
}

int32_t mw_gaze_foveation_call(void *args)
{
    struct mw_gaze_foveation_params *p = args;
    p->map = 0; p->result = XR_SUCCESS;
    wine_XrSwapchain *swap = wine_swapchain_from_handle(p->swapchain);
    wine_XrSession *session = swap->session;
    id<MTLDevice> device = (id<MTLDevice>)session->metal_device;
    if (!session->instance->gaze_foveation || !device || !p->width || !p->height ||
        ![device supportsRasterizationRateMapWithLayerCount:1]) {
        if (session->instance->monado_foveation_provider) p->result = XR_ERROR_FEATURE_UNSUPPORTED;
        return 0;
    }
    // Image maps (a Vulkan session): Monado publishes on the images; nothing to do per frame.
    if (session->instance->monado_foveation_provider == 3 ||
        (session->instance->monado_foveation_provider && session->vulkan)) return 0;
    if (session->instance->monado_foveation_provider == 2)
        return runtime_angular_foveation(p, session, device);
    if (session->instance->monado_foveation_provider)
        return runtime_gaze_foveation(p, swap, session, device);
    @autoreleasepool {
        if (gaze.session != session || gaze.host_session != session->host_session) {
            if (gaze.profile && gaze.host_session == session->host_session)
                g_xr_host_instance_dispatch_table.p_xrDestroyFoveationProfileFB(gaze.profile);
            [gaze.maps release];
            memset(&gaze, 0, sizeof(gaze));
            gaze.session = session; gaze.host_session = session->host_session;
            gaze.maps = [NSMutableDictionary new];
            gaze.outer = .3f; gaze.core = 12.f; gaze.edge = 27.f; gaze.step = 2.f;
            sscanf(gaze_profile_text(), "%f,%f,%f,%f", &gaze.outer, &gaze.core, &gaze.edge, &gaze.step);
            gaze.outer = fminf(1.f, fmaxf(.1f, gaze.outer)); gaze.step = fminf(10.f, fmaxf(.25f, gaze.step));
            gaze.core = fmaxf(1.f, gaze.core); gaze.edge = fmaxf(gaze.core + 1.f, gaze.edge);
            const char *text = getenv("MWXR_GAZE_FOVEATION_FIXED");
            gaze.force_fixed = (text && !strcmp(text, "1")) || session->instance->gaze_foveation != 1;
            text = getenv("MWXR_GAZE_FOVEATION_TEST");
            gaze.test = text && !strcmp(text, "1") ? 1 : text && !strcmp(text, "2") ? 2 : 0; // 2: held straight ahead
            const char *fixed = getenv("MWXR_GAZE_FOVEATION_FIXED");
            if (fixed && !strcmp(fixed, "1")) gaze.test = 0;
            if (!gaze.force_fixed && !gaze.test) {
                XrFoveationEyeTrackedProfileCreateInfoMETA eye = {XR_TYPE_FOVEATION_EYE_TRACKED_PROFILE_CREATE_INFO_META};
                XrFoveationLevelProfileCreateInfoFB level = {XR_TYPE_FOVEATION_LEVEL_PROFILE_CREATE_INFO_FB, &eye,
                    XR_FOVEATION_LEVEL_HIGH_FB, 0.f, XR_FOVEATION_DYNAMIC_DISABLED_FB};
                XrFoveationProfileCreateInfoFB info = {XR_TYPE_FOVEATION_PROFILE_CREATE_INFO_FB, &level};
                XrResult r = g_xr_host_instance_dispatch_table.p_xrCreateFoveationProfileFB(
                    session->host_session, &info, &gaze.profile);
                gaze.eye_tracked = XR_SUCCEEDED(r);
                if (!gaze.eye_tracked) gaze.profile = XR_NULL_HANDLE;
            }
            fprintf(stderr, "wineopenxr: gaze foveation outer=%.2f core=%.1f edge=%.1f step=%.2f source=%s\n", gaze.outer,
                    gaze.core, gaze.edge, gaze.step, gaze.test ? "synthetic" : gaze.eye_tracked ? "runtime gaze" : "fixed");
        }
        const float deg = 57.29577951308232f;
        int valid = 0; float yaw = 0, pitch = 0;
        if (gaze.test) {
            double t = gaze.calls / 90.0;
            yaw = 25.f * sinf(t * 2.1); pitch = 15.f * sinf(t * 1.3); valid = 1;
            if (gaze.test == 2) yaw = pitch = 0; // the given core and edge, without the sweep
        } else if (gaze.eye_tracked) {
            // Each update makes the runtime resample its private gaze for this swapchain.
            XrSwapchainStateFoveationFB update = {XR_TYPE_SWAPCHAIN_STATE_FOVEATION_FB, NULL, 0, gaze.profile};
            XrFoveationEyeTrackedStateMETA state = {XR_TYPE_FOVEATION_EYE_TRACKED_STATE_META};
            if (XR_SUCCEEDED(g_xr_host_instance_dispatch_table.p_xrUpdateSwapchainFB(
                    swap->host_swapchain, (const XrSwapchainStateBaseHeaderFB *)&update)) &&
                XR_SUCCEEDED(g_xr_host_instance_dispatch_table.p_xrGetFoveationEyeTrackedStateMETA(
                    session->host_session, &state)) &&
                (state.flags & XR_FOVEATION_EYE_TRACKED_STATE_VALID_BIT_META)) {
                // The centre is NDC within view 0's tangent-space FOV; one gaze direction serves both eyes.
                float l = tanf(p->fovs[0].angleLeft), r = tanf(p->fovs[0].angleRight);
                float d = tanf(p->fovs[0].angleDown), u = tanf(p->fovs[0].angleUp);
                yaw = atanf(l + (state.foveationCenter[0].x + 1.f) * .5f * (r - l)) * deg;
                pitch = atanf(d + (state.foveationCenter[0].y + 1.f) * .5f * (u - d)) * deg;
                valid = isfinite(yaw) && isfinite(pitch);
            }
        }
        ++gaze.calls;
        if (valid) {
            gaze.invalid_calls = 0;
            // Hysteresis: keep the quantised centre until the gaze leaves its cell by a margin.
            if (!gaze.have_gaze || fabsf(yaw - gaze.yaw) > .6f * gaze.step || fabsf(pitch - gaze.pitch) > .6f * gaze.step) {
                gaze.yaw = fminf(45.f, fmaxf(-45.f, roundf(yaw / gaze.step) * gaze.step));
                gaze.pitch = fminf(45.f, fmaxf(-45.f, roundf(pitch / gaze.step) * gaze.step));
            }
            gaze.have_gaze = 1;
        } else if (gaze.have_gaze && ++gaze.invalid_calls > 30) {
            gaze.have_gaze = 0; // a blink keeps the last centre; longer loss falls back to fixed
        }
        if (valid != gaze.valid_logged || gaze.calls % 1800 == 1) {
            gaze.valid_logged = valid;
            fprintf(stderr, "wineopenxr: gaze foveation call=%llu valid=%d centre=(%+.1f,%+.1f) maps=%u\n",
                    (unsigned long long)gaze.calls, valid, gaze.yaw, gaze.pitch, gaze.built);
        }
        float core = gaze.have_gaze ? gaze.core : 20.f, edge = gaze.have_gaze ? gaze.edge : 35.f;
        float cy = gaze.have_gaze ? gaze.yaw : 0.f, cp = gaze.have_gaze ? gaze.pitch : 0.f;
        gaze_push_kosmickrisp(p, cy, cp, core, edge);
        // The fields of view are in the key too: a per-eye map has one eye's over a rectangle
        // that the other eye's map shares.
        NSString *key = [NSString stringWithFormat:@"%d,%d,%d,%u,%u,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d", (int)lroundf(cy * 8),
                         (int)lroundf(cp * 8), gaze.have_gaze, p->width, p->height,
                         p->rects[0].offset.x, p->rects[0].offset.y, p->rects[0].extent.width, p->rects[0].extent.height,
                         p->rects[1].offset.x, p->rects[1].offset.y, p->rects[1].extent.width, p->rects[1].extent.height,
                         (int)lroundf(p->fovs[0].angleLeft * 1000), (int)lroundf(p->fovs[0].angleRight * 1000),
                         (int)lroundf(p->fovs[1].angleLeft * 1000), (int)lroundf(p->fovs[1].angleRight * 1000)];
        if (p->width != gaze.logged_width || p->height != gaze.logged_height || p->rects[0].extent.width != gaze.logged_extent) {
            gaze.logged_width = p->width; gaze.logged_height = p->height; gaze.logged_extent = p->rects[0].extent.width;
            fprintf(stderr, "wineopenxr: gaze foveation target %ux%u eyes (%d,%d %dx%d) (%d,%d %dx%d)\n", p->width, p->height,
                    p->rects[0].offset.x, p->rects[0].offset.y, p->rects[0].extent.width, p->rects[0].extent.height,
                    p->rects[1].offset.x, p->rects[1].offset.y, p->rects[1].extent.width, p->rects[1].extent.height);
        }
        id<MTLRasterizationRateMap> map = gaze.maps[key];
        if (!map) {
            if (gaze.maps.count >= 256) [gaze.maps removeAllObjects]; // the translation layer retains what it uses
            map = gaze_build(device, p, cy, cp, core, edge);
            if (map) { gaze.maps[key] = map; [map release]; ++gaze.built; }
        }
        p->map = (uint64_t)map;
    }
    return 0;
}

// VK_LAYER_TXR_metal_interop, loaded privately by the Vulkan loader: find it by image name
// and speak version 1 of its protocol.
#include "../vulkan_layer/txr_interop_v1.h"
static struct {
    int looked;
    txr_interop_v1_active_fn active;
    txr_interop_v1_register_texture_fn register_texture;
    txr_interop_v1_register_event_fn register_event;
    txr_interop_v1_unregister_fn unregister;
    txr_interop_v1_metal_device_fn metal_device;
    txr_interop_v1_take_depth_pair_fn take_depth_pair;
} interop;
static int interop_active(void)
{
    if (!interop.active && interop.looked++ % 60 == 0) {
        for (uint32_t i = 0; i < _dyld_image_count() && !interop.active; ++i) {
            const char *name = _dyld_get_image_name(i);
            size_t n = name ? strlen(name) : 0, k = strlen(TXR_INTEROP_V1_LIBRARY);
            if (n < k || strcmp(name + n - k, TXR_INTEROP_V1_LIBRARY)) continue;
            void *handle = dlopen(name, RTLD_LAZY | RTLD_NOLOAD);
            txr_interop_v1_version_fn version = handle ? (txr_interop_v1_version_fn)dlsym(handle, "txr_interop_v1_version") : NULL;
            if (!version || version() != 1) continue;
            interop.register_texture = (txr_interop_v1_register_texture_fn)dlsym(handle, "txr_interop_v1_register_texture");
            interop.register_event = (txr_interop_v1_register_event_fn)dlsym(handle, "txr_interop_v1_register_event");
            interop.unregister = (txr_interop_v1_unregister_fn)dlsym(handle, "txr_interop_v1_unregister");
            interop.metal_device = (txr_interop_v1_metal_device_fn)dlsym(handle, "txr_interop_v1_metal_device");
            interop.take_depth_pair = (txr_interop_v1_take_depth_pair_fn)dlsym(handle, "txr_interop_v1_take_depth_pair");
            if (interop.register_texture && interop.register_event && interop.unregister && interop.metal_device)
                interop.active = (txr_interop_v1_active_fn)dlsym(handle, "txr_interop_v1_active");
            if (interop.active) fprintf(stderr, "wineopenxr: Vulkan Metal interop layer found (protocol 1)\n");
        }
    }
    return interop.active && interop.active();
}

// Vulkan graphics queries use Metal identities; no native Vulkan handles enter here.
int32_t mw_vulkan_native_call(void *args)
{
    struct mw_vulkan_native_params *p = args;
    p->result = XR_ERROR_GRAPHICS_DEVICE_INVALID;
    @autoreleasepool {
        if (p->op == MW_VK_REQUIREMENTS) {
            p->result = native_graphics_requirements((XrInstance)p->instance, p->system);
        } else if (p->op == MW_VK_MATCH_DEVICE) {
            if (p->instance->required_metal_device && p->object &&
                [(id<MTLDevice>)(uintptr_t)p->object registryID] ==
                [(id<MTLDevice>)p->instance->required_metal_device registryID]) p->result = XR_SUCCESS;
        } else if (p->op == MW_VK_TEXTURE_TYPE && p->object) {
            id<MTLTexture> texture = (id<MTLTexture>)(uintptr_t)p->object;
            p->array_texture = texture.textureType == MTLTextureType2DArray;
            if (texture.textureType == MTLTextureType2D || p->array_texture) p->result = XR_SUCCESS;
        } else if (p->op == MW_VK_INTEROP) {
            if (interop_active()) p->result = XR_SUCCESS;
        } else if (p->op == MW_VK_MATCH_UUID && interop_active()) {
            id<MTLDevice> device = (id<MTLDevice>)interop.metal_device((const uint8_t *)(uintptr_t)p->object);
            if (device && p->instance->required_metal_device &&
                device.registryID == [(id<MTLDevice>)p->instance->required_metal_device registryID]) {
                p->out = (uint64_t)(uintptr_t)device; p->result = XR_SUCCESS;
            }
        } else if ((p->op == MW_VK_REGISTER_TEXTURE || p->op == MW_VK_REGISTER_EVENT) && p->object && interop_active()) {
            void *object = (void *)(uintptr_t)p->object;
            p->out = p->op == MW_VK_REGISTER_TEXTURE ? interop.register_texture(object) : interop.register_event(object);
            if (p->out) p->result = XR_SUCCESS;
        } else if (p->op == MW_VK_UNREGISTER && interop_active()) {
            interop.unregister((uint32_t)p->object);
            p->result = XR_SUCCESS;
        }
    }
    return 0;
}

// --- Opt-in Vulkan auto-depth (1x + MSAA) host Metal resolve & Monado depth swapchain ---
typedef struct {
    XrSwapchain swapchain;
    uint32_t width;
    uint32_t height;
    uint32_t image_count;
    id<MTLTexture> images[8];
    id<MTLRenderPipelineState> pso_1x;
    id<MTLRenderPipelineState> pso_msaa;
    id<MTLDepthStencilState> dss;
    int transfer_dst;
    int logged;
} TxrVkAutoDepthState;

void txr_destroy_vk_auto_depth(wine_XrSession *wrapper)
{
    if (!wrapper || !wrapper->vk_auto_depth) return;
    TxrVkAutoDepthState *st = (TxrVkAutoDepthState *)wrapper->vk_auto_depth;
    @autoreleasepool {
        if (st->swapchain) {
            g_xr_host_instance_dispatch_table.p_xrDestroySwapchain(st->swapchain);
            st->swapchain = XR_NULL_HANDLE;
        }
        [st->pso_1x release];
        [st->pso_msaa release];
        [st->dss release];
    }
    free(st);
    wrapper->vk_auto_depth = NULL;
}

// Copy both eyes in a single encoder only when no resampling or format
// conversion is necessary. Array views and side-by-side crops use texel offsets.
static int vk_auto_depth_can_copy(const TxrAutoDepthEye *eyes, uint32_t w, uint32_t h, int sbs)
{
    for (int e = 0; e < 2; ++e) {
        id<MTLTexture> src = (id<MTLTexture>)eyes[e].mtl_texture;
        if (src.sampleCount != 1 || src.pixelFormat != MTLPixelFormatDepth32Float ||
            (src.textureType != MTLTextureType2D && src.textureType != MTLTextureType2DArray) ||
            src.width != (sbs ? 2ull * w : w) || src.height != h ||
            eyes[e].array_slice >= src.arrayLength || src.framebufferOnly) return 0;
    }
    return 1;
}

static int vk_auto_depth_copy(id<MTLCommandBuffer> cb, id<MTLTexture> dst, const TxrAutoDepthEye *eyes,
                              uint32_t w, uint32_t h, int sbs)
{
    if (dst.textureType != MTLTextureType2DArray || dst.arrayLength < 2 || dst.sampleCount != 1 ||
        dst.width != w || dst.height != h || dst.pixelFormat != MTLPixelFormatDepth32Float ||
        dst.framebufferOnly) return 0;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return 0;
    for (unsigned e = 0; e < 2; ++e) {
        [blit copyFromTexture:(id<MTLTexture>)eyes[e].mtl_texture
                  sourceSlice:eyes[e].array_slice sourceLevel:0
                 sourceOrigin:MTLOriginMake(sbs ? e * w : 0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1)
                    toTexture:dst destinationSlice:e destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [blit endEncoding];
    return 1;
}

static int vk_auto_depth_init_pipelines(TxrVkAutoDepthState *st, id<MTLDevice> device)
{
    if (st->pso_1x && st->pso_msaa && st->dss) return 1;
    NSString *msl =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct VOut { float4 pos [[position]]; float2 uv; };\n"
         "struct Params { float2 uv_offset; float2 uv_scale; };\n"
         "vertex VOut v_fs(uint id [[vertex_id]]) {\n"
         "  VOut o; float2 p = float2((id==1)?3.0:-1.0, (id==2)?3.0:-1.0);\n"
         "  o.pos = float4(p, 0.0, 1.0); o.uv = p * 0.5 + 0.5; o.uv.y = 1.0 - o.uv.y; return o;\n"
         "}\n"
         "struct DOut { float d [[depth(any)]]; };\n"
         "fragment DOut f_1x(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant Params &p [[buffer(0)]]) {\n"
         "  float2 uv = p.uv_offset + in.uv * p.uv_scale;\n"
         "  uint2 c = uint2(clamp(uv * float2(t.get_width(), t.get_height()), float2(0.0), float2(t.get_width()-1, t.get_height()-1)));\n"
         "  DOut o; o.d = t.read(c).x; return o;\n"
         "}\n"
         "fragment DOut f_ms(VOut in [[stage_in]], texture2d_ms<float> t [[texture(0)]], constant Params &p [[buffer(0)]]) {\n"
         "  float2 uv = p.uv_offset + in.uv * p.uv_scale;\n"
         "  uint2 c = uint2(clamp(uv * float2(t.get_width(), t.get_height()), float2(0.0), float2(t.get_width()-1, t.get_height()-1)));\n"
         "  DOut o; o.d = t.read(c, 0).x; return o;\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:msl options:nil error:&err];
    if (!lib) return 0;
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    id<MTLFunction> vf = [lib newFunctionWithName:@"v_fs"];
    id<MTLFunction> f1 = [lib newFunctionWithName:@"f_1x"];
    id<MTLFunction> fm = [lib newFunctionWithName:@"f_ms"];
    pd.vertexFunction = vf;
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pd.fragmentFunction = f1;
    st->pso_1x = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    pd.fragmentFunction = fm;
    st->pso_msaa = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    [vf release]; [f1 release]; [fm release]; [pd release]; [lib release];
    MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = YES;
    st->dss = [device newDepthStencilStateWithDescriptor:dd];
    [dd release];
    return st->pso_1x && st->pso_msaa && st->dss;
}

void txr_drop_vk_auto_depth(void)
{
    const char *env = getenv("TXR_VK_AUTO_DEPTH");
    if (env && !strcmp(env, "1") && interop_active() && interop.take_depth_pair)
        interop.take_depth_pair(0, 0, NULL);
}

int txr_attach_vk_auto_depth(
    wine_XrSession *session,
    XrCompositionLayerProjection *proj,
    XrCompositionLayerProjectionView *views,
    XrCompositionLayerDepthInfoKHR *depths)
{
    if (!session || !proj || !views || !depths || proj->viewCount != 2) return 0;
    if (!session->instance->depth_layers_enabled) return 0;
    const char *env = getenv("TXR_VK_AUTO_DEPTH");
    if (!env || strcmp(env, "1")) return 0;
    if (!interop_active() || !interop.take_depth_pair) return 0;

    uint32_t w = (uint32_t)views[0].subImage.imageRect.extent.width;
    uint32_t h = (uint32_t)views[0].subImage.imageRect.extent.height;
    if (w < 64 || h < 64 || w > INT32_MAX || h > INT32_MAX) return 0;

    if (views[1].subImage.imageRect.extent.width != (int32_t)w ||
        views[1].subImage.imageRect.extent.height != (int32_t)h) return 0;
    TxrAutoDepthEye eyes[2] = {0};
    if (!interop.take_depth_pair(w, h, eyes)) return 0;
    int sbs = eyes[0].width == 2ull * w;
    if (!sbs && eyes[0].mtl_texture == eyes[1].mtl_texture &&
        views[0].subImage.swapchain == views[1].subImage.swapchain &&
        views[0].subImage.imageArrayIndex == 1 && views[1].subImage.imageArrayIndex == 0) {
        TxrAutoDepthEye tmp = eyes[0]; eyes[0] = eyes[1]; eyes[1] = tmp;
    }
    int ok = 0;
    @autoreleasepool {
        id<MTLTexture> t0 = (id<MTLTexture>)eyes[0].mtl_texture;
        id<MTLDevice> device = t0 ? t0.device : (id<MTLDevice>)session->metal_device;
        if (!device || device.registryID != [(id<MTLDevice>)session->metal_device registryID] ||
            device.registryID != [(id<MTLTexture>)eyes[1].mtl_texture device].registryID) goto done;

        TxrVkAutoDepthState *st = (TxrVkAutoDepthState *)session->vk_auto_depth;
        if (!st) {
            st = calloc(1, sizeof(*st));
            if (!st) goto done;
            session->vk_auto_depth = st;
        }
        int copy = vk_auto_depth_can_copy(eyes, w, h, sbs);
        if (!st->swapchain || st->width != w || st->height != h) {
            if (st->swapchain) {
                g_xr_host_instance_dispatch_table.p_xrDestroySwapchain(st->swapchain);
                st->swapchain = XR_NULL_HANDLE;
            }
            XrSwapchainCreateInfo sci = {
                .type = XR_TYPE_SWAPCHAIN_CREATE_INFO,
                .usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT,
                .format = (int64_t)MTLPixelFormatDepth32Float,
                .sampleCount = 1,
                .width = w,
                .height = h,
                .faceCount = 1,
                .arraySize = 2,
                .mipCount = 1,
            };
            // A runtime without transfer destinations can still use the render path.
            st->transfer_dst = copy;
            if (copy) sci.usageFlags |= XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
            XrResult created = g_xr_host_instance_dispatch_table.p_xrCreateSwapchain(session->host_session, &sci, &st->swapchain);
            if (copy && (created == XR_ERROR_FEATURE_UNSUPPORTED || created == XR_ERROR_SWAPCHAIN_FORMAT_UNSUPPORTED ||
                         created == XR_ERROR_VALIDATION_FAILURE)) {
                st->transfer_dst = 0;
                sci.usageFlags &= ~XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
                created = g_xr_host_instance_dispatch_table.p_xrCreateSwapchain(session->host_session, &sci, &st->swapchain);
            }
            if (XR_FAILED(created)) {
                st->swapchain = XR_NULL_HANDLE;
                goto done;
            }
            uint32_t cnt = 0;
            if (XR_FAILED(g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainImages(
                    st->swapchain, 0, &cnt, NULL))) goto reset;
            if (cnt == 0 || cnt > 8) goto reset;
            XrSwapchainImageMetalKHR imgs[8];
            memset(imgs, 0, sizeof(imgs));
            for (uint32_t i = 0; i < cnt; ++i) imgs[i].type = XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR;
            if (XR_FAILED(g_xr_host_instance_dispatch_table.p_xrEnumerateSwapchainImages(
                    st->swapchain, cnt, &cnt, (XrSwapchainImageBaseHeader *)imgs))) goto reset;
            st->image_count = cnt;
            for (uint32_t i = 0; i < cnt; ++i) st->images[i] = (id<MTLTexture>)imgs[i].texture;
            st->width = w;
            st->height = h;
        }

        uint32_t idx = 0;
        if (XR_FAILED(g_xr_host_instance_dispatch_table.p_xrAcquireSwapchainImage(st->swapchain, NULL, &idx)))
            goto done;
        XrSwapchainImageWaitInfo wi = {.type = XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, .timeout = XR_INFINITE_DURATION};
        if (idx >= st->image_count ||
            g_xr_host_instance_dispatch_table.p_xrWaitSwapchainImage(st->swapchain, &wi) != XR_SUCCESS)
            goto reset;

        // Follow the colour producer's event wait on the session queue. Some runtimes
        // release asynchronously. Check this command buffer before publishing depth.
        id<MTLTexture> dst = st->images[idx];
        id<MTLCommandBuffer> cb = [(id<MTLCommandQueue>)session->metal_queue commandBuffer];
        if (!cb || !dst) goto abandon;
        if (!copy || !st->transfer_dst || !vk_auto_depth_copy(cb, dst, eyes, w, h, sbs)) {
            if (!vk_auto_depth_init_pipelines(st, device)) {
                g_xr_host_instance_dispatch_table.p_xrReleaseSwapchainImage(st->swapchain, NULL);
                goto reset;
            }
            for (int e = 0; e < 2; ++e) {
                id<MTLTexture> src = (id<MTLTexture>)eyes[e].mtl_texture;
                id<MTLTexture> view = src;
                int owned_view = 0;
                MTLTextureType type = src.sampleCount > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
                if (src.textureType == MTLTextureType2DArray || src.textureType == MTLTextureType2DMultisampleArray) {
                    if (eyes[e].array_slice >= src.arrayLength) goto abandon;
                    view = [src newTextureViewWithPixelFormat:src.pixelFormat textureType:type
                                                       levels:NSMakeRange(0, 1)
                                                       slices:NSMakeRange(eyes[e].array_slice, 1)];
                    if (!view) goto abandon;
                    owned_view = 1;
                } else if (src.textureType != type || eyes[e].array_slice) {
                    goto abandon;
                }
                struct { float uv_off[2]; float uv_scale[2]; } params;
                if (sbs) {
                    params.uv_off[0] = e ? 0.5f : 0.0f; params.uv_off[1] = 0.0f;
                    params.uv_scale[0] = 0.5f; params.uv_scale[1] = 1.0f;
                } else {
                    params.uv_off[0] = 0.0f; params.uv_off[1] = 0.0f;
                    params.uv_scale[0] = 1.0f; params.uv_scale[1] = 1.0f;
                }
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.depthAttachment.texture = dst;
                rp.depthAttachment.slice = (NSUInteger)e;
                rp.depthAttachment.loadAction = MTLLoadActionDontCare;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                if (!enc) {
                    if (owned_view) [view release];
                    goto abandon;
                }
                [enc setRenderPipelineState:(src.sampleCount > 1 ? st->pso_msaa : st->pso_1x)];
                [enc setDepthStencilState:st->dss];
                [enc setFragmentTexture:view atIndex:0];
                [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                if (owned_view) [view release];
            }
        }
        [cb commit];
        // Let Monado enqueue its release barrier behind the conversion on the
        // session queue immediately. A blocking release may already have drained
        // it. A shared-event release need not have done so. In both cases finish
        // reading the application's textures before returning, even on failure.
        XrResult released = g_xr_host_instance_dispatch_table.p_xrReleaseSwapchainImage(st->swapchain, NULL);
        if (cb.status != MTLCommandBufferStatusCompleted) [cb waitUntilCompleted];
        if (XR_FAILED(released)) goto reset;
        if (cb.status != MTLCommandBufferStatusCompleted || cb.error) goto done;

        const char *en = getenv("TXR_AUTO_DEPTH_NEAR_Z"), *ef = getenv("TXR_AUTO_DEPTH_FAR_Z");
        float near_z = (en && atof(en) > 0.0) ? (float)atof(en) : 0.1f;
        float far_z = (ef && atof(ef) > 0.0) ? (float)atof(ef) : 1000.0f;
        if (eyes[0].clear_depth < 0.5f && near_z < far_z) { float t = near_z; near_z = far_z; far_z = t; }
        for (int e = 0; e < 2; ++e) {
            memset(&depths[e], 0, sizeof(depths[e]));
            depths[e].type = XR_TYPE_COMPOSITION_LAYER_DEPTH_INFO_KHR;
            depths[e].subImage.swapchain = st->swapchain;
            depths[e].subImage.imageRect.extent.width = (int32_t)w;
            depths[e].subImage.imageRect.extent.height = (int32_t)h;
            depths[e].subImage.imageArrayIndex = (uint32_t)e;
            depths[e].minDepth = 0.0f;
            depths[e].maxDepth = 1.0f;
            depths[e].nearZ = near_z;
            depths[e].farZ = far_z;
            views[e].next = &depths[e];
        }
        if (!st->logged) {
            fprintf(stderr, "wineopenxr: TXR_VK_AUTO_DEPTH active %ux%u samples=%u clear=%.2f near=%.3f far=%.1f sbs=%d\n",
                    w, h, eyes[0].sample_count, eyes[0].clear_depth, near_z, far_z, sbs);
            st->logged = 1;
        }
        ok = 1;
        goto done;
    abandon:
        if (XR_SUCCEEDED(g_xr_host_instance_dispatch_table.p_xrReleaseSwapchainImage(st->swapchain, NULL)))
            goto done;
    reset:
        txr_destroy_vk_auto_depth(session);
    done:
        if (eyes[0].mtl_texture) CFRelease(eyes[0].mtl_texture);
        if (eyes[1].mtl_texture) CFRelease(eyes[1].mtl_texture);
    }
    return ok;
}
