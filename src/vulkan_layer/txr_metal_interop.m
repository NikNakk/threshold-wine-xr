// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// VK_LAYER_TXR_metal_interop: Metal interop for Windows Vulkan applications under an
// unmodified Wine. Loaded by the Khronos loader that the runner opens as libMoltenVK.dylib,
// so it sees host Vulkan objects only, below winevulkan. The protocol is txr_interop_v1.h.
//
// TXR_LAYER_SELFTEST=1 (prototypes/vulkan-layer): the layer registers its own IOSurfaces and
// shared events for tokens nobody registered, standing in for Monado, and reports what the
// GPU wrote when they are destroyed.
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>
#include <vulkan/vk_layer.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "txr_interop_v1.h"

#define EXPORT __attribute__((visibility("default")))
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int selftest, verbose = 1, auto_depth = 0;
static uint32_t instances_created;

// --- dispatch tables, keyed by the loader's dispatch pointer -------------------------
typedef struct {
    void *key; PFN_vkGetInstanceProcAddr gipa; PFN_vkDestroyInstance destroy;
    PFN_vkEnumerateDeviceExtensionProperties exts; PFN_vkGetPhysicalDeviceProperties2 props2;
    PFN_vkGetPhysicalDeviceProperties props;
} Inst;
typedef struct {
    void *key; PFN_vkGetDeviceProcAddr gdpa; PFN_vkDestroyDevice destroy;
    PFN_vkCreateImage create_image; PFN_vkDestroyImage destroy_image;
    PFN_vkCreateSemaphore create_sem; PFN_vkDestroySemaphore destroy_sem;
    PFN_vkCreateImageView create_image_view; PFN_vkDestroyImageView destroy_image_view;
    PFN_vkCreateRenderPass create_rp; PFN_vkCreateRenderPass2 create_rp2; PFN_vkCreateRenderPass2 create_rp2_khr;
    PFN_vkDestroyRenderPass destroy_rp;
    PFN_vkCreateFramebuffer create_fb; PFN_vkDestroyFramebuffer destroy_fb;
    PFN_vkBeginCommandBuffer begin_cmd; PFN_vkResetCommandBuffer reset_cmd; PFN_vkFreeCommandBuffers free_cmds;
    PFN_vkCmdBeginRenderPass cmd_begin_rp; PFN_vkCmdBeginRenderPass2 cmd_begin_rp2; PFN_vkCmdBeginRenderPass2 cmd_begin_rp2_khr;
    PFN_vkCmdEndRenderPass cmd_end_rp; PFN_vkCmdEndRenderPass2 cmd_end_rp2; PFN_vkCmdEndRenderPass2 cmd_end_rp2_khr;
    PFN_vkCmdBeginRendering cmd_begin_rendering; PFN_vkCmdBeginRendering cmd_begin_rendering_khr;
    PFN_vkCmdEndRendering cmd_end_rendering; PFN_vkCmdEndRendering cmd_end_rendering_khr;
    PFN_vkCmdDraw cmd_draw; PFN_vkCmdDrawIndexed cmd_draw_indexed;
    PFN_vkCmdDrawIndirect cmd_draw_indirect; PFN_vkCmdDrawIndexedIndirect cmd_draw_indexed_indirect;
    PFN_vkCmdDrawIndirectCount cmd_draw_indirect_count; PFN_vkCmdDrawIndirectCount cmd_draw_indirect_count_khr;
    PFN_vkCmdDrawIndexedIndirectCount cmd_draw_indexed_indirect_count; PFN_vkCmdDrawIndexedIndirectCount cmd_draw_indexed_indirect_count_khr;
    PFN_vkCmdDrawMultiEXT cmd_draw_multi_ext; PFN_vkCmdDrawMultiIndexedEXT cmd_draw_multi_indexed_ext;
    PFN_vkCmdExecuteCommands cmd_execute_commands;
    PFN_vkCmdClearAttachments cmd_clear_attachments;
    PFN_vkQueueSubmit queue_submit; PFN_vkQueueSubmit2 queue_submit2; PFN_vkQueueSubmit2 queue_submit2_khr;
    VkDevice device;
    PFN_vkExportMetalObjectsEXT export_metal;
    int metal; id<MTLDevice> mtl;
} Dev;
enum { MAX_INSTANCES = 16, MAX_DEVICES = 64, MAX_REGS = 512, MAX_METAL_DEVICES = 8 };
static Inst insts[MAX_INSTANCES];
static Dev devs[MAX_DEVICES];
static void *key(const void *handle) { return *(void **)handle; }
static Inst *inst_of(const void *h)
{
    Inst *r = NULL;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_INSTANCES && !r; i++) if (insts[i].key == key(h)) r = &insts[i];
    pthread_mutex_unlock(&lock);
    return r;
}
static Dev *dev_of(const void *h)
{
    Dev *r = NULL;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_DEVICES && !r; i++) if (devs[i].key == key(h)) r = &devs[i];
    pthread_mutex_unlock(&lock);
    return r;
}

// Host devices seen, by deviceUUID: kept for the process, as Metal devices are.
static struct { uint8_t uuid[VK_UUID_SIZE]; id<MTLDevice> device; } metal_devices[MAX_METAL_DEVICES];
static unsigned metal_device_count;

// --- registrations ------------------------------------------------------------------------
// A registration is claimed by the one Vulkan object created with its token, and released
// when that object is destroyed. Tokens are never reused within a process.
enum { REG_TEXTURE = 1, REG_IOSURFACE, REG_EVENT };
typedef struct { uint32_t token; int kind, claimed; id object; VkDevice device; uint64_t handle; } Reg;
static Reg regs[MAX_REGS];
static uint32_t next_token = 1;

static uint32_t add_reg(int kind, id object, uint32_t token)
{
    if (!object) return 0;
    pthread_mutex_lock(&lock);
    if (!token && next_token <= TXR_INTEROP_V1_TOKEN_MAX) token = next_token++;
    int slot = -1;
    for (int i = 0; i < MAX_REGS && slot < 0; i++) if (!regs[i].token) slot = i;
    if (slot >= 0 && token) regs[slot] = (Reg){token, kind, 0, object, VK_NULL_HANDLE, 0};
    pthread_mutex_unlock(&lock);
    return slot >= 0 ? token : 0;
}
// Claim the registration for a token: the object is returned retained, or nil.
static id claim(uint32_t token, int kind)
{
    id object = nil;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_REGS; i++)
        if (regs[i].token == token && regs[i].kind == kind && !regs[i].claimed) {
            regs[i].claimed = 1; object = regs[i].object; break;
        }
    pthread_mutex_unlock(&lock);
    return object;
}
// After the create call: record the Vulkan device and handle, or unclaim on failure.
static void settle(uint32_t token, int kind, VkDevice device, uint64_t handle)
{
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_REGS; i++)
        if (regs[i].token == token && regs[i].kind == kind) {
            if (handle) { regs[i].device = device; regs[i].handle = handle; }
            else { regs[i].claimed = 0; }
            break;
        }
    pthread_mutex_unlock(&lock);
}
// The Vulkan object is gone: drop its registration, returning the object for the self-test.
static id release_handle(VkDevice device, uint64_t handle, int kind, uint32_t *token)
{
    id object = nil;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_REGS; i++)
        if (handle && regs[i].device == device && regs[i].handle == handle && regs[i].kind == kind) {
            object = regs[i].object; *token = regs[i].token; regs[i] = (Reg){0}; break;
        }
    pthread_mutex_unlock(&lock);
    return object;
}

EXPORT uint32_t txr_interop_v1_version(void) { return 1; }
EXPORT uint32_t txr_interop_v1_active(void) { return __atomic_load_n(&instances_created, __ATOMIC_ACQUIRE) != 0; }
EXPORT uint32_t txr_interop_v1_register_texture(void *texture)
{
    id<MTLTexture> t = (__bridge id<MTLTexture>)texture;
    if (!t || (t.textureType != MTLTextureType2D && t.textureType != MTLTextureType2DArray)) return 0;
    return add_reg(REG_TEXTURE, t, 0);
}
EXPORT uint32_t txr_interop_v1_register_iosurface(void *surface)
{ return add_reg(REG_IOSURFACE, (__bridge id)surface, 0); }
EXPORT uint32_t txr_interop_v1_register_event(void *event)
{ return add_reg(REG_EVENT, (__bridge id)event, 0); }
EXPORT void txr_interop_v1_unregister(uint32_t token)
{
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_REGS; i++)
        if (regs[i].token == token && !regs[i].handle) { regs[i] = (Reg){0}; break; }
    pthread_mutex_unlock(&lock);
}
EXPORT void *txr_interop_v1_metal_device(const uint8_t *uuid)
{
    void *device = NULL;
    pthread_mutex_lock(&lock);
    for (unsigned i = 0; i < metal_device_count; i++)
        if (uuid ? !memcmp(metal_devices[i].uuid, uuid, VK_UUID_SIZE) : metal_device_count == 1)
            device = (__bridge void *)metal_devices[i].device;
    pthread_mutex_unlock(&lock);
    return device;
}

// --- instance --------------------------------------------------------------------------------
static VKAPI_ATTR VkResult VKAPI_CALL CreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a,
                                                     VkInstance *out)
{
    VkLayerInstanceCreateInfo *link = (VkLayerInstanceCreateInfo *)ci->pNext;
    while (link && !(link->sType == VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO && link->function == VK_LAYER_LINK_INFO))
        link = (VkLayerInstanceCreateInfo *)link->pNext;
    if (!link) return VK_ERROR_INITIALIZATION_FAILED;
    PFN_vkGetInstanceProcAddr gipa = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
    link->u.pLayerInfo = link->u.pLayerInfo->pNext;
    VkResult r = ((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(ci, a, out);
    if (r) return r;
    int slot = -1;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_INSTANCES && slot < 0; i++) if (!insts[i].key) slot = i;
    if (slot >= 0)
        insts[slot] = (Inst){key(*out), gipa, (PFN_vkDestroyInstance)gipa(*out, "vkDestroyInstance"),
            (PFN_vkEnumerateDeviceExtensionProperties)gipa(*out, "vkEnumerateDeviceExtensionProperties"),
            (PFN_vkGetPhysicalDeviceProperties2)gipa(*out, "vkGetPhysicalDeviceProperties2"),
            (PFN_vkGetPhysicalDeviceProperties)gipa(*out, "vkGetPhysicalDeviceProperties")};
    pthread_mutex_unlock(&lock);
    if (slot < 0) { ((PFN_vkDestroyInstance)gipa(*out, "vkDestroyInstance"))(*out, a); return VK_ERROR_TOO_MANY_OBJECTS; }
    __atomic_add_fetch(&instances_created, 1, __ATOMIC_RELEASE);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyInstance(VkInstance instance, const VkAllocationCallbacks *a)
{
    if (!instance) return;
    Inst *in = inst_of(instance);
    PFN_vkDestroyInstance destroy = in->destroy;
    pthread_mutex_lock(&lock); in->key = NULL; pthread_mutex_unlock(&lock);
    destroy(instance, a);
}

// --- device ----------------------------------------------------------------------------------
static VKAPI_ATTR VkResult VKAPI_CALL CreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci,
                                                   const VkAllocationCallbacks *a, VkDevice *out)
{
    Inst *in = inst_of(pd);
    VkLayerDeviceCreateInfo *link = (VkLayerDeviceCreateInfo *)ci->pNext;
    while (link && !(link->sType == VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO && link->function == VK_LAYER_LINK_INFO))
        link = (VkLayerDeviceCreateInfo *)link->pNext;
    if (!link || !in) return VK_ERROR_INITIALIZATION_FAILED;
    PFN_vkGetInstanceProcAddr gipa = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
    PFN_vkGetDeviceProcAddr gdpa = link->u.pLayerInfo->pfnNextGetDeviceProcAddr;
    link->u.pLayerInfo = link->u.pLayerInfo->pNext;

    // Enable VK_EXT_metal_objects on the host device when the driver has it.
    uint32_t n = 0;
    in->exts(pd, NULL, &n, NULL);
    VkExtensionProperties *e = calloc(n ? n : 1, sizeof(*e));
    const char **names = calloc(ci->enabledExtensionCount + 1, sizeof(char *));
    if (!e || !names) { free(e); free(names); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    in->exts(pd, NULL, &n, e);
    int has = 0, enabled = 0;
    for (uint32_t i = 0; i < n; i++) has |= !strcmp(e[i].extensionName, VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
    free(e);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
        enabled |= !strcmp(ci->ppEnabledExtensionNames[i], VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
    VkDeviceCreateInfo copy = *ci;
    if (ci->enabledExtensionCount) memcpy(names, ci->ppEnabledExtensionNames, ci->enabledExtensionCount * sizeof(char *));
    if (has && !enabled) names[copy.enabledExtensionCount++] = VK_EXT_METAL_OBJECTS_EXTENSION_NAME;
    copy.ppEnabledExtensionNames = names;
    VkResult r = ((PFN_vkCreateDevice)gipa(NULL, "vkCreateDevice"))(pd, &copy, a, out);
    free(names);
    if (r) return r;

    Dev d = {key(*out), gdpa, (PFN_vkDestroyDevice)gdpa(*out, "vkDestroyDevice"),
        (PFN_vkCreateImage)gdpa(*out, "vkCreateImage"), (PFN_vkDestroyImage)gdpa(*out, "vkDestroyImage"),
        (PFN_vkCreateSemaphore)gdpa(*out, "vkCreateSemaphore"), (PFN_vkDestroySemaphore)gdpa(*out, "vkDestroySemaphore"),
        (PFN_vkCreateImageView)gdpa(*out, "vkCreateImageView"), (PFN_vkDestroyImageView)gdpa(*out, "vkDestroyImageView"),
        (PFN_vkCreateRenderPass)gdpa(*out, "vkCreateRenderPass"), (PFN_vkCreateRenderPass2)gdpa(*out, "vkCreateRenderPass2"),
        (PFN_vkCreateRenderPass2)gdpa(*out, "vkCreateRenderPass2KHR"), (PFN_vkDestroyRenderPass)gdpa(*out, "vkDestroyRenderPass"),
        (PFN_vkCreateFramebuffer)gdpa(*out, "vkCreateFramebuffer"), (PFN_vkDestroyFramebuffer)gdpa(*out, "vkDestroyFramebuffer"),
        (PFN_vkBeginCommandBuffer)gdpa(*out, "vkBeginCommandBuffer"), (PFN_vkResetCommandBuffer)gdpa(*out, "vkResetCommandBuffer"),
        (PFN_vkFreeCommandBuffers)gdpa(*out, "vkFreeCommandBuffers"),
        (PFN_vkCmdBeginRenderPass)gdpa(*out, "vkCmdBeginRenderPass"), (PFN_vkCmdBeginRenderPass2)gdpa(*out, "vkCmdBeginRenderPass2"),
        (PFN_vkCmdBeginRenderPass2)gdpa(*out, "vkCmdBeginRenderPass2KHR"),
        (PFN_vkCmdEndRenderPass)gdpa(*out, "vkCmdEndRenderPass"), (PFN_vkCmdEndRenderPass2)gdpa(*out, "vkCmdEndRenderPass2"),
        (PFN_vkCmdEndRenderPass2)gdpa(*out, "vkCmdEndRenderPass2KHR"),
        (PFN_vkCmdBeginRendering)gdpa(*out, "vkCmdBeginRendering"), (PFN_vkCmdBeginRendering)gdpa(*out, "vkCmdBeginRenderingKHR"),
        (PFN_vkCmdEndRendering)gdpa(*out, "vkCmdEndRendering"), (PFN_vkCmdEndRendering)gdpa(*out, "vkCmdEndRenderingKHR"),
        (PFN_vkCmdDraw)gdpa(*out, "vkCmdDraw"), (PFN_vkCmdDrawIndexed)gdpa(*out, "vkCmdDrawIndexed"),
        (PFN_vkCmdDrawIndirect)gdpa(*out, "vkCmdDrawIndirect"), (PFN_vkCmdDrawIndexedIndirect)gdpa(*out, "vkCmdDrawIndexedIndirect"),
        (PFN_vkCmdDrawIndirectCount)gdpa(*out, "vkCmdDrawIndirectCount"), (PFN_vkCmdDrawIndirectCount)gdpa(*out, "vkCmdDrawIndirectCountKHR"),
        (PFN_vkCmdDrawIndexedIndirectCount)gdpa(*out, "vkCmdDrawIndexedIndirectCount"), (PFN_vkCmdDrawIndexedIndirectCount)gdpa(*out, "vkCmdDrawIndexedIndirectCountKHR"),
        (PFN_vkCmdDrawMultiEXT)gdpa(*out, "vkCmdDrawMultiEXT"), (PFN_vkCmdDrawMultiIndexedEXT)gdpa(*out, "vkCmdDrawMultiIndexedEXT"),
        (PFN_vkCmdExecuteCommands)gdpa(*out, "vkCmdExecuteCommands"),
        (PFN_vkCmdClearAttachments)gdpa(*out, "vkCmdClearAttachments"),
        (PFN_vkQueueSubmit)gdpa(*out, "vkQueueSubmit"), (PFN_vkQueueSubmit2)gdpa(*out, "vkQueueSubmit2"),
        (PFN_vkQueueSubmit2)gdpa(*out, "vkQueueSubmit2KHR"), *out,
        has ? (PFN_vkExportMetalObjectsEXT)gdpa(*out, "vkExportMetalObjectsEXT") : NULL,
        has, nil};
    VkPhysicalDeviceIDProperties id = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &id};
    if (in->props2) in->props2(pd, &p2); else in->props(pd, &p2.properties);
    PFN_vkExportMetalObjectsEXT export_objects = has ? (PFN_vkExportMetalObjectsEXT)gdpa(*out, "vkExportMetalObjectsEXT") : NULL;
    if (export_objects) {
        VkExportMetalDeviceInfoEXT device = {VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT};
        VkExportMetalObjectsInfoEXT objects = {VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &device};
        export_objects(*out, &objects);
        d.mtl = device.mtlDevice;
    }
    int slot = -1;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_DEVICES && slot < 0; i++) if (!devs[i].key) slot = i;
    if (slot >= 0) devs[slot] = d;
    if (d.mtl && in->props2) {
        unsigned i = 0;
        while (i < metal_device_count && memcmp(metal_devices[i].uuid, id.deviceUUID, VK_UUID_SIZE)) ++i;
        if (i == metal_device_count && i < MAX_METAL_DEVICES) {
            memcpy(metal_devices[i].uuid, id.deviceUUID, VK_UUID_SIZE);
            metal_devices[i].device = d.mtl; ++metal_device_count;
        }
    }
    pthread_mutex_unlock(&lock);
    if (slot < 0) { d.destroy(*out, a); *out = VK_NULL_HANDLE; return VK_ERROR_TOO_MANY_OBJECTS; }
    if (verbose)
        fprintf(stderr, "txr-layer: device \"%s\" metal_objects=%s registryID=0x%llx\n", p2.properties.deviceName,
                has ? "enabled" : "unavailable", d.mtl ? (unsigned long long)d.mtl.registryID : 0ull);
    return r;
}
static void ad_untrack_device(VkDevice dev);
static VKAPI_ATTR void VKAPI_CALL DestroyDevice(VkDevice device, const VkAllocationCallbacks *a)
{
    if (!device) return;
    Dev *d = dev_of(device);
    PFN_vkDestroyDevice destroy = d->destroy;
    pthread_mutex_lock(&lock);
    d->key = NULL; d->mtl = nil;
    for (int i = 0; i < MAX_REGS; i++)
        if (regs[i].device == device) regs[i] = (Reg){0};
    pthread_mutex_unlock(&lock);
    if (auto_depth) ad_untrack_device(device);
    destroy(device, a);
}

// --- images ----------------------------------------------------------------------------------
static int is_depth_vk_format(VkFormat f)
{
    return f == VK_FORMAT_D32_SFLOAT || f == VK_FORMAT_D32_SFLOAT_S8_UINT ||
           f == VK_FORMAT_D24_UNORM_S8_UINT || f == VK_FORMAT_X8_D24_UNORM_PACK32 ||
           f == VK_FORMAT_D16_UNORM || f == VK_FORMAT_D16_UNORM_S8_UINT;
}

// --- opt-in Vulkan auto-depth capture (TXR_VK_AUTO_DEPTH=1) -----------------------------
enum {
    MAX_AD_IMAGES = 128, MAX_AD_VIEWS = 256, MAX_AD_RPS = 256, MAX_AD_FBS = 256,
    MAX_AD_CMDS = 256, MAX_AD_PASSES_PER_CMD = 64, AD_MIN_DRAWS = 16
};
typedef struct {
    VkDevice device; VkImage image; VkFormat format;
    uint32_t width, height, samples, layers;
    id<MTLTexture> mtl;
} AdImage;
typedef struct { VkDevice device; VkImageView view; VkImage image; uint32_t base_layer; } AdView;
typedef struct { VkDevice device; VkRenderPass rp; int depth_att, clear_att; uint32_t views; } AdRp;
typedef struct { VkDevice device; VkFramebuffer fb; VkImage depth_image; uint32_t array_slice; int depth_att; } AdFb;
typedef struct { VkImage image; uint32_t slice; float clear_depth; uint32_t draws, views; int cleared, discard_store, read_only; } AdPass;
typedef struct {
    VkCommandBuffer cmd;
    AdPass active;
    AdPass done[MAX_AD_PASSES_PER_CMD];
    uint32_t done_count;
    uint32_t sec_draws;
} AdCmd;
// Bounded per-frame history. Never silently truncate a stereo pair.
enum { MAX_AD_FRAME = 128 };
typedef struct { VkDevice device; AdPass pass; } AdCandidate;
static AdCandidate ad_frame[MAX_AD_FRAME];
static unsigned ad_count;
static int ad_overflow;

static pthread_mutex_t ad_lock = PTHREAD_MUTEX_INITIALIZER;
static AdImage ad_images[MAX_AD_IMAGES];
static AdView ad_views[MAX_AD_VIEWS];
static AdRp ad_rps[MAX_AD_RPS];
static AdFb ad_fbs[MAX_AD_FBS];
static AdCmd ad_cmds[MAX_AD_CMDS];
static AdImage *ad_find_image_locked(VkDevice dev, VkImage img)
{
    for (int i = 0; i < MAX_AD_IMAGES; i++)
        if (ad_images[i].image == img && (!dev || ad_images[i].device == dev)) return &ad_images[i];
    return NULL;
}
static AdCmd *ad_find_or_add_cmd_locked(VkCommandBuffer cmd)
{
    AdCmd *empty = NULL;
    for (int i = 0; i < MAX_AD_CMDS; i++) {
        if (ad_cmds[i].cmd == cmd) return &ad_cmds[i];
        if (!ad_cmds[i].cmd && !empty) empty = &ad_cmds[i];
    }
    if (empty) { memset(empty, 0, sizeof(*empty)); empty->cmd = cmd; return empty; }
    memset(&ad_cmds[0], 0, sizeof(ad_cmds[0]));
    ad_cmds[0].cmd = cmd;
    return &ad_cmds[0];
}
static void ad_track_image(VkDevice dev, VkImage img, const VkImageCreateInfo *ci)
{
    pthread_mutex_lock(&ad_lock);
    for (int i = 0; i < MAX_AD_IMAGES; i++) {
        if (!ad_images[i].image) {
            ad_images[i] = (AdImage){dev, img, ci->format, ci->extent.width, ci->extent.height,
                                     (uint32_t)ci->samples, ci->arrayLayers, nil};
            break;
        }
    }
    pthread_mutex_unlock(&ad_lock);
}
static void ad_untrack_image(VkDevice dev, VkImage img)
{
    pthread_mutex_lock(&ad_lock);
    for (int i = 0; i < MAX_AD_IMAGES; i++)
        if (ad_images[i].device == dev && ad_images[i].image == img) {
            ad_images[i].mtl = nil;
            ad_images[i] = (AdImage){0};
        }
    for (unsigned i = 0; i < ad_count; ++i)
        if (ad_frame[i].device == dev && ad_frame[i].pass.image == img)
            ad_overflow = 1;
    pthread_mutex_unlock(&ad_lock);
}
static void ad_untrack_device(VkDevice dev)
{
    pthread_mutex_lock(&ad_lock);
    for (int i = 0; i < MAX_AD_IMAGES; i++) if (ad_images[i].device == dev) { ad_images[i].mtl = nil; ad_images[i] = (AdImage){0}; }
    for (int i = 0; i < MAX_AD_VIEWS; i++) if (ad_views[i].device == dev) ad_views[i] = (AdView){0};
    for (int i = 0; i < MAX_AD_RPS; i++) if (ad_rps[i].device == dev) ad_rps[i] = (AdRp){0};
    for (int i = 0; i < MAX_AD_FBS; i++) if (ad_fbs[i].device == dev) ad_fbs[i] = (AdFb){0};
    for (unsigned i = 0; i < ad_count; ++i)
        if (ad_frame[i].device == dev) ad_overflow = 1;
    pthread_mutex_unlock(&ad_lock);
}

// Retain the optional legacy symbol. Older bridges cannot signal skipped
// frames, so fail closed instead of mixing depth from consecutive frames.
EXPORT uint32_t txr_interop_v1_acquire_auto_depth(
    uint32_t eye, uint32_t w, uint32_t h, TxrAutoDepthEye *out)
{
    if (out) memset(out, 0, sizeof(*out));
    return 0;
}

// Consume a frame atomically. A NULL output discards a skipped or explicit-depth frame.
// No references escape until the entire stereo pair is known to be usable.
EXPORT uint32_t txr_interop_v1_take_depth_pair(uint32_t w, uint32_t h, TxrAutoDepthEye *out)
{
    if (!auto_depth) return 0;
    pthread_mutex_lock(&ad_lock);
    uint32_t ok = 0, n = 0;
    AdImage *images[4] = {0};
    AdPass passes[4] = {0};
    unsigned raw_n = 0;
    const char *reason = NULL;
    uint32_t reason_bit = 0;
    unsigned matching_passes = 0, match_disc = 0, match_ro = 0, match_clr = 0;
    uint32_t match_w = 0, match_h = 0, match_s = 0, max_raw_draws = 0;
    if (!out || !w || !h) goto done;
    if (ad_overflow) { reason = "frame-overflow-or-destroyed"; reason_bit = 1u << 0; goto done; }
    for (unsigned i = 0; i < ad_count; ++i) {
        AdPass pass = ad_frame[i].pass;
        AdImage *img = ad_find_image_locked(ad_frame[i].device, pass.image);
        if (!img || img->height != h || (img->width != w && img->width != 2ull * w)) continue;
        if (!matching_passes) { match_w = img->width; match_h = img->height; match_s = img->samples; }
        matching_passes++;
        if (pass.discard_store) match_disc++;
        if (pass.read_only) match_ro++;
        if (pass.cleared) match_clr++;
        if (pass.slice >= img->layers) {
            reason = "slice-out-of-range"; reason_bit = 1u << 4; goto done;
        }
        int existing = -1;
        for (unsigned j = 0; j < raw_n; ++j)
            if (images[j] == img && passes[j].slice == pass.slice) { existing = (int)j; break; }
        if (pass.discard_store) {
            if (existing >= 0) {
                passes[existing].draws = 0;
                passes[existing].discard_store = 1;
            }
            continue;
        }
        if (pass.read_only) {
            // storeOp == NONE: read-only depth test pass preserves existing depth without modifying it.
            continue;
        }
        if (pass.cleared) {
            if (existing >= 0) {
                // Re-clearing the same single-eye image destroys eye 0 if it already had full draws;
                // for side-by-side (2x width) or a fresh clear before draws, reset and track the new clear.
                if (img->width == w && passes[existing].draws >= AD_MIN_DRAWS) {
                    reason = "same-image-same-slice-reused"; reason_bit = 1u << 11; goto done;
                }
                passes[existing] = pass;
            } else {
                if (raw_n == 4) { reason = "more-than-four-targets"; reason_bit = 1u << 3; goto done; }
                images[raw_n] = img;
                passes[raw_n++] = pass;
            }
        } else {
            // loadOp == LOAD with storeOp == STORE: accumulate draws onto the same depth buffer
            // (DXVK commonly splits a frame into a CLEAR pass followed by multiple LOAD passes).
            if (existing >= 0) {
                if (!passes[existing].discard_store) {
                    passes[existing].draws += pass.draws;
                }
            } else {
                if (raw_n == 4) { reason = "more-than-four-targets"; reason_bit = 1u << 3; goto done; }
                pass.clear_depth = 1.0f;
                images[raw_n] = img;
                passes[raw_n++] = pass;
            }
        }
    }
    // Filter accumulated targets to those with enough 3D draws.
    for (unsigned j = 0; j < raw_n; ++j) {
        if (!passes[j].discard_store && passes[j].draws > max_raw_draws) max_raw_draws = passes[j].draws;
        if (passes[j].discard_store || passes[j].draws < AD_MIN_DRAWS) continue;
        if (n == 2) { reason = "more-than-two-qualifying-passes"; reason_bit = 1u << 3; goto done; }
        images[n] = images[j];
        passes[n++] = passes[j];
    }
    if (!n) {
        reason = ad_count ? (matching_passes ? "matching-passes-too-few-draws" : "no-size-match") : "no-depth-passes-recorded";
        reason_bit = ad_count ? (matching_passes ? (1u << 5) : (1u << 6)) : (1u << 7);
        goto done;
    }
    if (images[0]->width != w) {
        if (n != 1) { reason = "sbs-multiple-passes"; reason_bit = 1u << 8; goto done; }
        images[1] = images[0];
        passes[1] = passes[0];
    } else {
        if (n != 2 || images[1]->width != w || images[0]->device != images[1]->device ||
            images[0]->samples != images[1]->samples ||
            (passes[0].clear_depth < 0.5f) != (passes[1].clear_depth < 0.5f)) {
            reason = (n != 2) ? "single-eye-only" : "eye-pair-mismatch";
            reason_bit = (n != 2) ? (1u << 9) : (1u << 10);
            goto done;
        }
        if (images[0] == images[1]) {
            if (passes[0].slice == passes[1].slice || passes[0].slice > 1 || passes[1].slice > 1) {
                reason = "same-image-same-slice-reused";
                reason_bit = 1u << 11;
                goto done;
            }
            if (passes[0].slice == 1) {
                AdPass tmp = passes[0]; passes[0] = passes[1]; passes[1] = tmp;
            }
        }
    }
    for (unsigned e = 0; e < 2; ++e) {
        if (!images[e]->mtl) { reason = "missing-exported-mtl-texture"; reason_bit = 1u << 12; goto done; }
        if (e && images[0]->width == w && images[0]->mtl == images[1]->mtl &&
            passes[0].slice == passes[1].slice) {
            reason = "duplicate-mtl-texture";
            reason_bit = 1u << 13;
            goto done;
        }
    }
    for (unsigned e = 0; e < 2; ++e) {
        AdImage *img = images[e];
        out[e] = (TxrAutoDepthEye){(__bridge_retained void *)img->mtl, img->width, img->height,
                                  img->samples, passes[e].slice, passes[e].clear_depth};
    }
    ok = 1;
done:
    if (!ok && reason) {
        static uint32_t logged_reasons = 0;
        if (!(logged_reasons & reason_bit)) {
            logged_reasons |= reason_bit;
            uint32_t sample_w = 0, sample_h = 0, sample_s = 0, sample_draws = 0;
            if (ad_count) {
                AdImage *first = ad_find_image_locked(ad_frame[0].device, ad_frame[0].pass.image);
                if (first) { sample_w = first->width; sample_h = first->height; sample_s = first->samples; }
                sample_draws = ad_frame[0].pass.draws;
            }
            fprintf(stderr,
                    "txr-layer: TXR_VK_AUTO_DEPTH dropped (%s) want=%ux%u ad_count=%u match=%u(m=%ux%u s=%u clr=%u disc=%u ro=%u raw_n=%u max_draws=%u) n=%u first=%ux%u s=%u draws=%u\n",
                    reason, w, h, ad_count, matching_passes, match_w, match_h, match_s, match_clr, match_disc, match_ro, raw_n, max_raw_draws, n, sample_w, sample_h, sample_s, sample_draws);
        }
    }
    ad_count = 0;
    ad_overflow = 0;
    pthread_mutex_unlock(&ad_lock);
    return ok;
}

static VKAPI_ATTR VkResult VKAPI_CALL CreateImage(VkDevice device, const VkImageCreateInfo *ci,
                                                  const VkAllocationCallbacks *a, VkImage *out)
{
    Dev *d = dev_of(device);
    VkBaseOutStructure *before = NULL;
    VkImageFormatListCreateInfo *list = NULL;
    for (VkBaseOutStructure *prev = NULL, *s = (VkBaseOutStructure *)ci->pNext; s; prev = s, s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) { list = (VkImageFormatListCreateInfo *)s; before = prev; }
    if (!list || list->viewFormatCount < 2 ||
        (uint32_t)list->pViewFormats[list->viewFormatCount - 2] != TXR_INTEROP_V1_IMAGE_MARKER) {
        if (auto_depth && d->metal && is_depth_vk_format(ci->format) &&
            ci->imageType == VK_IMAGE_TYPE_2D && (ci->usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) &&
            !(ci->usage & VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT) &&
            ci->extent.width >= 512 && ci->extent.height >= 512) {
            VkImageCreateInfo copy = *ci;
            copy.usage |= VK_IMAGE_USAGE_SAMPLED_BIT;
            VkExportMetalObjectCreateInfoEXT exp = {
                VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT, copy.pNext,
                VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT
            };
            copy.pNext = &exp;
            VkResult r = d->create_image(device, &copy, a, out);
            if (r == VK_SUCCESS) {
                ad_track_image(device, *out, &copy);
                return r;
            }
        }
        return d->create_image(device, ci, a, out);
    }

    uint32_t token = (uint32_t)list->pViewFormats[list->viewFormatCount - 1];
    if (selftest) {
        NSDictionary *props = @{(id)kIOSurfaceWidth: @(ci->extent.width), (id)kIOSurfaceHeight: @(ci->extent.height),
                                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA')};
        IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (s) { add_reg(REG_IOSURFACE, (__bridge_transfer id)s, token); }
    }
    int kind = REG_TEXTURE;
    id object = claim(token, REG_TEXTURE);
    if (!object && (object = claim(token, REG_IOSURFACE))) kind = REG_IOSURFACE;
    const char *why = !object ? "no registration" : !d->metal ? "the driver lacks VK_EXT_metal_objects" : NULL;
    if (!why && kind == REG_TEXTURE) {
        id<MTLTexture> t = object;
        if (t.width != ci->extent.width || t.height != ci->extent.height ||
            (t.textureType == MTLTextureType2DArray ? t.arrayLength : 1) != ci->arrayLayers) why = "texture does not match the image";
    } else if (!why) {
        IOSurfaceRef s = (__bridge IOSurfaceRef)object;
        if (IOSurfaceGetWidth(s) != ci->extent.width || IOSurfaceGetHeight(s) != ci->extent.height || ci->arrayLayers != 1)
            why = "IOSurface does not match the image";
    }
    if (why) {
        if (object) settle(token, kind, device, 0);
        fprintf(stderr, "txr-layer: image token %u refused: %s\n", token, why);
        return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    }
    // Strip the marker for the call without mutating caller structs in the standard case
    // where the format list sits at the head of ci->pNext. With nothing else in the list,
    // unlink it, as the device need not support format lists.
    VkImportMetalTextureInfoEXT texture = {VK_STRUCTURE_TYPE_IMPORT_METAL_TEXTURE_INFO_EXT};
    VkImportMetalIOSurfaceInfoEXT surface = {VK_STRUCTURE_TYPE_IMPORT_METAL_IO_SURFACE_INFO_EXT};
    VkImageFormatListCreateInfo list_copy = *list;
    VkImageCreateInfo copy = *ci;
    VkBaseOutStructure *unlinked = list->viewFormatCount == 2 ? (VkBaseOutStructure *)list : NULL;
    int mutated = 0;
    if (!before) {
        if (unlinked) {
            copy.pNext = unlinked->pNext;
        } else {
            list_copy.viewFormatCount -= 2;
            copy.pNext = &list_copy;
        }
    } else if (unlinked) {
        before->pNext = unlinked->pNext;
        mutated = 1;
    } else {
        list->viewFormatCount -= 2;
        mutated = 1;
    }
    if (kind == REG_TEXTURE) {
        texture.pNext = copy.pNext; texture.plane = VK_IMAGE_ASPECT_PLANE_0_BIT;
        texture.mtlTexture = object; copy.pNext = &texture;
    } else {
        surface.pNext = copy.pNext; surface.ioSurface = (__bridge IOSurfaceRef)object; copy.pNext = &surface;
    }
    VkResult r = d->create_image(device, &copy, a, out);
    if (mutated) {
        if (unlinked) before->pNext = unlinked;
        else list->viewFormatCount += 2;
    }
    settle(token, kind, device, r ? 0 : (uint64_t)*out);
    if (verbose)
        fprintf(stderr, "txr-layer: image token %u %ux%ux%u -> %s %s (r=%d)\n", token, ci->extent.width, ci->extent.height,
                ci->arrayLayers, r ? "failed to import" : "imported", kind == REG_TEXTURE ? "MTLTexture" : "IOSurface", r);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyImage(VkDevice device, VkImage image, const VkAllocationCallbacks *a)
{
    if (auto_depth && image) ad_untrack_image(device, image);
    Dev *d = dev_of(device);
    d->destroy_image(device, image, a);
    uint32_t token = 0;
    id object = release_handle(device, (uint64_t)image, REG_TEXTURE, &token);
    if (!object && (object = release_handle(device, (uint64_t)image, REG_IOSURFACE, &token)) && selftest) {
        // Verification only: what the GPU wrote, read after the application's own wait.
        IOSurfaceRef s = (__bridge IOSurfaceRef)object;
        IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
        uint32_t px = *(uint32_t *)IOSurfaceGetBaseAddress(s);
        IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
        fprintf(stderr, "txr-layer: selftest image token %u pixel0=0x%08x\n", token, px);
    }
}

// --- semaphores --------------------------------------------------------------------------------
static VKAPI_ATTR VkResult VKAPI_CALL CreateSemaphore(VkDevice device, const VkSemaphoreCreateInfo *ci,
                                                      const VkAllocationCallbacks *a, VkSemaphore *out)
{
    Dev *d = dev_of(device);
    VkBaseOutStructure *before = NULL;
    VkSemaphoreTypeCreateInfo *type = NULL;
    for (VkBaseOutStructure *prev = NULL, *s = (VkBaseOutStructure *)ci->pNext; s; prev = s, s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO) { type = (VkSemaphoreTypeCreateInfo *)s; before = prev; }
    if (!type || type->semaphoreType != VK_SEMAPHORE_TYPE_TIMELINE ||
        (type->initialValue & TXR_INTEROP_V1_SEMAPHORE_MASK) != TXR_INTEROP_V1_SEMAPHORE_MAGIC)
        return d->create_sem(device, ci, a, out);
    uint32_t token = (uint32_t)(type->initialValue & 0xffffffffu);
    if (selftest && d->mtl) add_reg(REG_EVENT, [d->mtl newSharedEvent], token);
    id<MTLSharedEvent> event = claim(token, REG_EVENT);
    if (!event || !d->metal) {
        if (event) settle(token, REG_EVENT, device, 0);
        fprintf(stderr, "txr-layer: semaphore token %u refused: %s\n", token, event ? "no VK_EXT_metal_objects" : "no registration");
        return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    }
    // The semaphore continues the event's own count; copy type on the stack when it heads
    // ci->pNext so we do not mutate the caller's const chain.
    VkSemaphoreTypeCreateInfo type_copy = *type;
    VkImportMetalSharedEventInfoEXT import = {VK_STRUCTURE_TYPE_IMPORT_METAL_SHARED_EVENT_INFO_EXT, NULL, event};
    uint64_t saved = type->initialValue;
    if (!before) {
        type_copy.initialValue = event.signaledValue;
        import.pNext = &type_copy;
    } else {
        type->initialValue = event.signaledValue;
        import.pNext = (void *)ci->pNext;
    }
    VkSemaphoreCreateInfo copy = *ci;
    copy.pNext = &import;
    VkResult r = d->create_sem(device, &copy, a, out);
    if (before) type->initialValue = saved;
    settle(token, REG_EVENT, device, r ? 0 : (uint64_t)*out);
    if (verbose)
        fprintf(stderr, "txr-layer: semaphore token %u -> %s MTLSharedEvent (r=%d)\n", token, r ? "failed to import" : "imported", r);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroySemaphore(VkDevice device, VkSemaphore semaphore, const VkAllocationCallbacks *a)
{
    Dev *d = dev_of(device);
    d->destroy_sem(device, semaphore, a);
    uint32_t token = 0;
    id<MTLSharedEvent> event = release_handle(device, (uint64_t)semaphore, REG_EVENT, &token);
    if (event && selftest)
        fprintf(stderr, "txr-layer: selftest event token %u signaledValue=%llu\n", token, (unsigned long long)event.signaledValue);
}

// --- texture export ---------------------------------------------------------------------------
static VkResult set_private(VkDevice device, VkObjectType type, uint64_t handle, VkPrivateDataSlot slot,
                            uint64_t data, const char *name)
{
    Dev *d = dev_of(device);
    PFN_vkSetPrivateData next = (PFN_vkSetPrivateData)d->gdpa(device, name);
    if (!next) return VK_ERROR_EXTENSION_NOT_PRESENT;
    if (data != TXR_INTEROP_V1_EXPORT_TEXTURE_MARKER || type != VK_OBJECT_TYPE_IMAGE_VIEW)
        return next(device, type, handle, slot, data);
    uint64_t texture = 0;
    PFN_vkExportMetalObjectsEXT export_objects = d->metal ?
        (PFN_vkExportMetalObjectsEXT)d->gdpa(device, "vkExportMetalObjectsEXT") : NULL;
    if (export_objects) {
        VkExportMetalTextureInfoEXT info = {VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT, NULL,
            VK_NULL_HANDLE, (VkImageView)handle, VK_NULL_HANDLE, VK_IMAGE_ASPECT_PLANE_0_BIT};
        VkExportMetalObjectsInfoEXT objects = {VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &info};
        export_objects(device, &objects);
        texture = (uint64_t)(uintptr_t)info.mtlTexture;
        if (verbose > 1 && info.mtlTexture) {
            // Debugging only: the centre pixel, to check what the caller rendered.
            id<MTLTexture> t = info.mtlTexture;
            uint32_t pixel = 0;
            id<MTLBuffer> buffer = [t.device newBufferWithLength:4 options:MTLResourceStorageModeShared];
            id<MTLCommandQueue> queue = [t.device newCommandQueue];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (t.sampleCount == 1 && t.pixelFormat != MTLPixelFormatInvalid) {
                [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(t.width / 2, t.height / 2, 0)
                           sourceSize:MTLSizeMake(1, 1, 1) toBuffer:buffer destinationOffset:0
                  destinationBytesPerRow:4 destinationBytesPerImage:4];
            }
            [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
            memcpy(&pixel, buffer.contents, 4);
            fprintf(stderr, "txr-layer: exported texture %ux%u format %lu centre 0x%08x\n", (unsigned)t.width,
                    (unsigned)t.height, (unsigned long)t.pixelFormat, pixel);
        }
    }
    return next(device, type, handle, slot, texture);
}
static VKAPI_ATTR VkResult VKAPI_CALL SetPrivateData(VkDevice device, VkObjectType type, uint64_t handle,
                                                     VkPrivateDataSlot slot, uint64_t data)
{ return set_private(device, type, handle, slot, data, "vkSetPrivateData"); }
static VKAPI_ATTR VkResult VKAPI_CALL SetPrivateDataEXT(VkDevice device, VkObjectType type, uint64_t handle,
                                                        VkPrivateDataSlot slot, uint64_t data)
{ return set_private(device, type, handle, slot, data, "vkSetPrivateDataEXT"); }

// --- auto-depth Vulkan command/renderpass/submit hooks ------------------------------------
static VKAPI_ATTR VkResult VKAPI_CALL CreateImageView(VkDevice device, const VkImageViewCreateInfo *ci,
                                                      const VkAllocationCallbacks *a, VkImageView *out)
{
    Dev *d = dev_of(device);
    VkResult r = d->create_image_view(device, ci, a, out);
    if (r == VK_SUCCESS && auto_depth) {
        pthread_mutex_lock(&ad_lock);
        if (ci->subresourceRange.baseMipLevel == 0 &&
            (ci->subresourceRange.aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) &&
            ad_find_image_locked(device, ci->image)) {
            for (int i = 0; i < MAX_AD_VIEWS; i++) {
                if (!ad_views[i].view) {
                    ad_views[i] = (AdView){device, *out, ci->image, ci->subresourceRange.baseArrayLayer};
                    break;
                }
            }
        }
        pthread_mutex_unlock(&ad_lock);
    }
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyImageView(VkDevice device, VkImageView view, const VkAllocationCallbacks *a)
{
    if (auto_depth && view) {
        pthread_mutex_lock(&ad_lock);
        for (int i = 0; i < MAX_AD_VIEWS; i++)
            if (ad_views[i].device == device && ad_views[i].view == view) ad_views[i] = (AdView){0};
        pthread_mutex_unlock(&ad_lock);
    }
    dev_of(device)->destroy_image_view(device, view, a);
}
static void ad_record_rp(VkDevice device, VkRenderPass rp, int depth_att, int clear_att, uint32_t views)
{
    if (depth_att < 0) return;
    pthread_mutex_lock(&ad_lock);
    for (int i = 0; i < MAX_AD_RPS; i++) {
        if (!ad_rps[i].rp) { ad_rps[i] = (AdRp){device, rp, depth_att, clear_att, views}; break; }
    }
    pthread_mutex_unlock(&ad_lock);
}
static VKAPI_ATTR VkResult VKAPI_CALL CreateRenderPass(VkDevice device, const VkRenderPassCreateInfo *ci,
                                                       const VkAllocationCallbacks *a, VkRenderPass *out)
{
    Dev *d = dev_of(device);
    VkResult r = d->create_rp(device, ci, a, out);
    if (r == VK_SUCCESS && auto_depth) {
        if (ci->subpassCount != 1) return r;
        const VkAttachmentReference *ref = ci->pSubpasses[0].pDepthStencilAttachment;
        if (!ref || ref->attachment >= ci->attachmentCount) return r;
        uint32_t att = ref->attachment, mask = 0;
        for (const VkBaseInStructure *p = ci->pNext; p; p = p->pNext)
            if (p->sType == VK_STRUCTURE_TYPE_RENDER_PASS_MULTIVIEW_CREATE_INFO) {
                const VkRenderPassMultiviewCreateInfo *mv = (const void *)p;
                if (mv->subpassCount) mask = mv->pViewMasks[0];
            }
        int stored = ci->pAttachments[att].storeOp == VK_ATTACHMENT_STORE_OP_STORE &&
                     ci->pAttachments[att].loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR;
        if (mask == 0 || mask == 3)
            ad_record_rp(device, *out, att, stored ? (int)att : -1, mask ? 2 : 1);
    }
    return r;
}
static VKAPI_ATTR VkResult VKAPI_CALL CreateRenderPass2Impl(VkDevice device, const VkRenderPassCreateInfo2 *ci,
                                                            const VkAllocationCallbacks *a, VkRenderPass *out,
                                                            PFN_vkCreateRenderPass2 next)
{
    VkResult r = next(device, ci, a, out);
    if (r == VK_SUCCESS && auto_depth) {
        if (ci->subpassCount != 1) return r;
        const VkSubpassDescription2 *sp = ci->pSubpasses;
        const VkAttachmentReference2 *ref = sp->pDepthStencilAttachment;
        if (!ref || ref->attachment >= ci->attachmentCount || (sp->viewMask && sp->viewMask != 3)) return r;
        uint32_t src = ref->attachment, att = src;
        for (const VkBaseInStructure *p = sp->pNext; p; p = p->pNext)
            if (p->sType == VK_STRUCTURE_TYPE_SUBPASS_DESCRIPTION_DEPTH_STENCIL_RESOLVE) {
                const VkSubpassDescriptionDepthStencilResolve *ds = (const void *)p;
                if (ds->depthResolveMode && ds->pDepthStencilResolveAttachment &&
                    ds->pDepthStencilResolveAttachment->attachment < ci->attachmentCount)
                    att = ds->pDepthStencilResolveAttachment->attachment;
            }
        int stored = ci->pAttachments[att].storeOp == VK_ATTACHMENT_STORE_OP_STORE &&
                     ci->pAttachments[src].loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR;
        ad_record_rp(device, *out, att, stored ? (int)src : -1, sp->viewMask ? 2 : 1);
    }
    return r;
}
static VKAPI_ATTR VkResult VKAPI_CALL CreateRenderPass2(VkDevice device, const VkRenderPassCreateInfo2 *ci,
                                                        const VkAllocationCallbacks *a, VkRenderPass *out)
{ return CreateRenderPass2Impl(device, ci, a, out, dev_of(device)->create_rp2); }
static VKAPI_ATTR VkResult VKAPI_CALL CreateRenderPass2KHR(VkDevice device, const VkRenderPassCreateInfo2 *ci,
                                                           const VkAllocationCallbacks *a, VkRenderPass *out)
{ return CreateRenderPass2Impl(device, ci, a, out, dev_of(device)->create_rp2_khr); }
static VKAPI_ATTR void VKAPI_CALL DestroyRenderPass(VkDevice device, VkRenderPass rp, const VkAllocationCallbacks *a)
{
    if (auto_depth && rp) {
        pthread_mutex_lock(&ad_lock);
        for (int i = 0; i < MAX_AD_RPS; i++)
            if (ad_rps[i].device == device && ad_rps[i].rp == rp) ad_rps[i] = (AdRp){0};
        pthread_mutex_unlock(&ad_lock);
    }
    dev_of(device)->destroy_rp(device, rp, a);
}
static VKAPI_ATTR VkResult VKAPI_CALL CreateFramebuffer(VkDevice device, const VkFramebufferCreateInfo *ci,
                                                        const VkAllocationCallbacks *a, VkFramebuffer *out)
{
    Dev *d = dev_of(device);
    VkResult r = d->create_fb(device, ci, a, out);
    if (r == VK_SUCCESS && auto_depth && !(ci->flags & VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT) && ci->pAttachments && ci->layers == 1) {
        pthread_mutex_lock(&ad_lock);
        int depth_att = -1;
        for (int i = 0; i < MAX_AD_RPS; i++)
            if (ad_rps[i].device == device && ad_rps[i].rp == ci->renderPass) { depth_att = ad_rps[i].depth_att; break; }
        if (depth_att >= 0 && (uint32_t)depth_att < ci->attachmentCount) {
            VkImageView v = ci->pAttachments[depth_att];
            for (int i = 0; i < MAX_AD_VIEWS; i++) {
                if (ad_views[i].device == device && ad_views[i].view == v) {
                    for (int j = 0; j < MAX_AD_FBS; j++) {
                        if (!ad_fbs[j].fb) {
                            ad_fbs[j] = (AdFb){device, *out, ad_views[i].image, ad_views[i].base_layer, depth_att};
                            break;
                        }
                    }
                    break;
                }
            }
        }
        pthread_mutex_unlock(&ad_lock);
    }
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyFramebuffer(VkDevice device, VkFramebuffer fb, const VkAllocationCallbacks *a)
{
    if (auto_depth && fb) {
        pthread_mutex_lock(&ad_lock);
        for (int i = 0; i < MAX_AD_FBS; i++)
            if (ad_fbs[i].device == device && ad_fbs[i].fb == fb) ad_fbs[i] = (AdFb){0};
        pthread_mutex_unlock(&ad_lock);
    }
    dev_of(device)->destroy_fb(device, fb, a);
}
static VKAPI_ATTR VkResult VKAPI_CALL BeginCommandBuffer(VkCommandBuffer cmd, const VkCommandBufferBeginInfo *info)
{
    if (auto_depth) {
        pthread_mutex_lock(&ad_lock);
        AdCmd *c = ad_find_or_add_cmd_locked(cmd);
        memset(&c->active, 0, sizeof(c->active));
        c->done_count = 0;
        c->sec_draws = 0;
        pthread_mutex_unlock(&ad_lock);
    }
    return dev_of(cmd)->begin_cmd(cmd, info);
}
static VKAPI_ATTR VkResult VKAPI_CALL ResetCommandBuffer(VkCommandBuffer cmd, VkCommandBufferResetFlags flags)
{
    if (auto_depth) {
        pthread_mutex_lock(&ad_lock);
        for (int i = 0; i < MAX_AD_CMDS; i++)
            if (ad_cmds[i].cmd == cmd) { memset(&ad_cmds[i].active, 0, sizeof(ad_cmds[i].active)); ad_cmds[i].done_count = 0; ad_cmds[i].sec_draws = 0; break; }
        pthread_mutex_unlock(&ad_lock);
    }
    return dev_of(cmd)->reset_cmd(cmd, flags);
}
static VKAPI_ATTR void VKAPI_CALL FreeCommandBuffers(VkDevice device, VkCommandPool pool, uint32_t count, const VkCommandBuffer *cmds)
{
    if (auto_depth && cmds) {
        pthread_mutex_lock(&ad_lock);
        for (uint32_t k = 0; k < count; k++)
            for (int i = 0; i < MAX_AD_CMDS; i++)
                if (ad_cmds[i].cmd == cmds[k]) ad_cmds[i] = (AdCmd){0};
        pthread_mutex_unlock(&ad_lock);
    }
    dev_of(device)->free_cmds(device, pool, count, cmds);
}
static void ad_begin_rp_common(VkCommandBuffer cmd, const VkRenderPassBeginInfo *bi)
{
    if (!auto_depth || !bi) return;
    pthread_mutex_lock(&ad_lock);
    AdCmd *c = ad_find_or_add_cmd_locked(cmd);
    memset(&c->active, 0, sizeof(c->active));
    for (int i = 0; i < MAX_AD_FBS; i++) {
        if (ad_fbs[i].fb == bi->framebuffer) {
            for (int j = 0; j < MAX_AD_RPS; j++) {
                AdRp *rp = &ad_rps[j];
                if (rp->rp == bi->renderPass && rp->device == ad_fbs[i].device &&
                    rp->depth_att == ad_fbs[i].depth_att) {
                    c->active.image = ad_fbs[i].depth_image;
                    c->active.slice = ad_fbs[i].array_slice;
                    c->active.views = rp->views;
                    c->active.cleared = rp->clear_att >= 0 && bi->pClearValues && (uint32_t)rp->clear_att < bi->clearValueCount;
                    c->active.discard_store = 0;
                    if (c->active.cleared)
                        c->active.clear_depth = bi->pClearValues[rp->clear_att].depthStencil.depth;
                    break;
                }
            }
            break;
        }
    }
    pthread_mutex_unlock(&ad_lock);
}
static void ad_end_rp_common(VkCommandBuffer cmd)
{
    if (!auto_depth) return;
    pthread_mutex_lock(&ad_lock);
    for (int i = 0; i < MAX_AD_CMDS; i++) {
        if (ad_cmds[i].cmd == cmd) {
            AdCmd *c = &ad_cmds[i];
            if (c->active.image) {
                for (uint32_t v = 0; v < c->active.views; ++v) {
                    if (c->done_count >= MAX_AD_PASSES_PER_CMD) {
                        c->done_count = MAX_AD_PASSES_PER_CMD + 1;
                        break;
                    }
                    AdPass pass = c->active;
                    pass.slice += v;
                    c->done[c->done_count++] = pass;
                }
            }
            memset(&c->active, 0, sizeof(c->active));
            break;
        }
    }
    pthread_mutex_unlock(&ad_lock);
}
static void ad_note_draw(VkCommandBuffer cmd, uint32_t count)
{
    if (!auto_depth || !count) return;
    pthread_mutex_lock(&ad_lock);
    AdCmd *c = ad_find_or_add_cmd_locked(cmd);
    if (c->active.image) {
        c->active.draws += count;
    } else {
        c->sec_draws += count;
    }
    pthread_mutex_unlock(&ad_lock);
}
static VKAPI_ATTR void VKAPI_CALL CmdBeginRenderPass(VkCommandBuffer cmd, const VkRenderPassBeginInfo *bi, VkSubpassContents contents)
{ ad_begin_rp_common(cmd, bi); dev_of(cmd)->cmd_begin_rp(cmd, bi, contents); }
static VKAPI_ATTR void VKAPI_CALL CmdBeginRenderPass2(VkCommandBuffer cmd, const VkRenderPassBeginInfo *bi, const VkSubpassBeginInfo *sb)
{ ad_begin_rp_common(cmd, bi); dev_of(cmd)->cmd_begin_rp2(cmd, bi, sb); }
static VKAPI_ATTR void VKAPI_CALL CmdBeginRenderPass2KHR(VkCommandBuffer cmd, const VkRenderPassBeginInfo *bi, const VkSubpassBeginInfo *sb)
{ ad_begin_rp_common(cmd, bi); dev_of(cmd)->cmd_begin_rp2_khr(cmd, bi, sb); }
static VKAPI_ATTR void VKAPI_CALL CmdEndRenderPass(VkCommandBuffer cmd)
{ ad_end_rp_common(cmd); dev_of(cmd)->cmd_end_rp(cmd); }
static VKAPI_ATTR void VKAPI_CALL CmdEndRenderPass2(VkCommandBuffer cmd, const VkSubpassEndInfo *se)
{ ad_end_rp_common(cmd); dev_of(cmd)->cmd_end_rp2(cmd, se); }
static VKAPI_ATTR void VKAPI_CALL CmdEndRenderPass2KHR(VkCommandBuffer cmd, const VkSubpassEndInfo *se)
{ ad_end_rp_common(cmd); dev_of(cmd)->cmd_end_rp2_khr(cmd, se); }
static void ad_begin_rendering_common(VkCommandBuffer cmd, const VkRenderingInfo *ri)
{
    if (!auto_depth || !ri) return;
    pthread_mutex_lock(&ad_lock);
    AdCmd *c = ad_find_or_add_cmd_locked(cmd);
    memset(&c->active, 0, sizeof(c->active));
    const VkRenderingAttachmentInfo *a = ri->pDepthAttachment;
    if (a && a->imageView && (ri->viewMask == 3 || (!ri->viewMask && ri->layerCount == 1))) {
        VkImageView v = a->resolveMode ? a->resolveImageView : a->imageView;
        c->active.cleared = a->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR;
        c->active.discard_store = !a->resolveMode && a->storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE;
        c->active.read_only = !a->resolveMode && a->storeOp == VK_ATTACHMENT_STORE_OP_NONE;
        for (int i = 0; v && i < MAX_AD_VIEWS; i++) {
            if (ad_views[i].view != v) continue;
            c->active.image = ad_views[i].image;
            c->active.slice = ad_views[i].base_layer;
            c->active.views = ri->viewMask ? 2 : 1;
            if (c->active.cleared) c->active.clear_depth = a->clearValue.depthStencil.depth;
            break;
        }
    }
    pthread_mutex_unlock(&ad_lock);
}
static VKAPI_ATTR void VKAPI_CALL CmdBeginRendering(VkCommandBuffer cmd, const VkRenderingInfo *ri)
{ ad_begin_rendering_common(cmd, ri); dev_of(cmd)->cmd_begin_rendering(cmd, ri); }
static VKAPI_ATTR void VKAPI_CALL CmdBeginRenderingKHR(VkCommandBuffer cmd, const VkRenderingInfo *ri)
{ ad_begin_rendering_common(cmd, ri); dev_of(cmd)->cmd_begin_rendering_khr(cmd, ri); }
static VKAPI_ATTR void VKAPI_CALL CmdEndRendering(VkCommandBuffer cmd)
{ ad_end_rp_common(cmd); dev_of(cmd)->cmd_end_rendering(cmd); }
static VKAPI_ATTR void VKAPI_CALL CmdEndRenderingKHR(VkCommandBuffer cmd)
{ ad_end_rp_common(cmd); dev_of(cmd)->cmd_end_rendering_khr(cmd); }
static VKAPI_ATTR void VKAPI_CALL CmdDraw(VkCommandBuffer cmd, uint32_t vc, uint32_t ic, uint32_t fv, uint32_t fi)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw(cmd, vc, ic, fv, fi); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndexed(VkCommandBuffer cmd, uint32_t ic, uint32_t inst, uint32_t fi, int32_t vo, uint32_t finst)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw_indexed(cmd, ic, inst, fi, vo, finst); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndirect(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, uint32_t dc, uint32_t s)
{ ad_note_draw(cmd, dc ? dc : 1); dev_of(cmd)->cmd_draw_indirect(cmd, b, o, dc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndexedIndirect(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, uint32_t dc, uint32_t s)
{ ad_note_draw(cmd, dc ? dc : 1); dev_of(cmd)->cmd_draw_indexed_indirect(cmd, b, o, dc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndirectCount(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, VkBuffer cb, VkDeviceSize co, uint32_t mdc, uint32_t s)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw_indirect_count(cmd, b, o, cb, co, mdc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndirectCountKHR(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, VkBuffer cb, VkDeviceSize co, uint32_t mdc, uint32_t s)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw_indirect_count_khr(cmd, b, o, cb, co, mdc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndexedIndirectCount(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, VkBuffer cb, VkDeviceSize co, uint32_t mdc, uint32_t s)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw_indexed_indirect_count(cmd, b, o, cb, co, mdc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawIndexedIndirectCountKHR(VkCommandBuffer cmd, VkBuffer b, VkDeviceSize o, VkBuffer cb, VkDeviceSize co, uint32_t mdc, uint32_t s)
{ ad_note_draw(cmd, 1); dev_of(cmd)->cmd_draw_indexed_indirect_count_khr(cmd, b, o, cb, co, mdc, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawMultiEXT(VkCommandBuffer cmd, uint32_t dc, const VkMultiDrawInfoEXT *v, uint32_t ic, uint32_t fi, uint32_t s)
{ ad_note_draw(cmd, dc ? dc : 1); dev_of(cmd)->cmd_draw_multi_ext(cmd, dc, v, ic, fi, s); }
static VKAPI_ATTR void VKAPI_CALL CmdDrawMultiIndexedEXT(VkCommandBuffer cmd, uint32_t dc, const VkMultiDrawIndexedInfoEXT *v, uint32_t ic, uint32_t fi, uint32_t s, const int32_t *vo)
{ ad_note_draw(cmd, dc ? dc : 1); dev_of(cmd)->cmd_draw_multi_indexed_ext(cmd, dc, v, ic, fi, s, vo); }
static VKAPI_ATTR void VKAPI_CALL CmdExecuteCommands(VkCommandBuffer cmd, uint32_t count, const VkCommandBuffer *cmds)
{
    if (auto_depth && count && cmds) {
        pthread_mutex_lock(&ad_lock);
        uint32_t total = 0;
        for (uint32_t k = 0; k < count; ++k) {
            for (int j = 0; j < MAX_AD_CMDS; ++j) {
                if (ad_cmds[j].cmd == cmds[k]) {
                    total += ad_cmds[j].sec_draws;
                    break;
                }
            }
        }
        if (total) {
            for (int i = 0; i < MAX_AD_CMDS; i++) {
                if (ad_cmds[i].cmd == cmd && ad_cmds[i].active.image) {
                    ad_cmds[i].active.draws += total;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&ad_lock);
    }
    dev_of(cmd)->cmd_execute_commands(cmd, count, cmds);
}
static VKAPI_ATTR void VKAPI_CALL CmdClearAttachments(VkCommandBuffer cmd, uint32_t count, const VkClearAttachment *atts, uint32_t rc, const VkClearRect *rects)
{
    if (auto_depth && atts) {
        for (uint32_t k = 0; k < count; ++k) {
            if (atts[k].aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) {
                pthread_mutex_lock(&ad_lock);
                for (int i = 0; i < MAX_AD_CMDS; i++) {
                    if (ad_cmds[i].cmd == cmd && ad_cmds[i].active.image) {
                        ad_cmds[i].active.cleared = 1;
                        ad_cmds[i].active.clear_depth = atts[k].clearValue.depthStencil.depth;
                        break;
                    }
                }
                pthread_mutex_unlock(&ad_lock);
                break;
            }
        }
    }
    dev_of(cmd)->cmd_clear_attachments(cmd, count, atts, rc, rects);
}

static void ad_collect_locked(Dev *d, VkCommandBuffer cmd)
{
    for (int i = 0; i < MAX_AD_CMDS; ++i) {
        AdCmd *c = &ad_cmds[i];
        if (c->cmd != cmd) continue;
        if (c->done_count > MAX_AD_PASSES_PER_CMD || c->done_count > MAX_AD_FRAME - ad_count) {
            ad_overflow = 1;
            return;
        }
        for (unsigned j = 0; j < c->done_count; ++j) {
            AdPass pass = c->done[j];
            AdImage *img = ad_find_image_locked(d->device, pass.image);
            if (!img) continue;
            if (!pass.discard_store && !img->mtl && (pass.draws > 0 || pass.cleared)) {
                VkExportMetalTextureInfoEXT ti = {VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT, NULL,
                    img->image, VK_NULL_HANDLE, VK_NULL_HANDLE, VK_IMAGE_ASPECT_PLANE_0_BIT};
                VkExportMetalObjectsInfoEXT oi = {VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &ti};
                d->export_metal(d->device, &oi);
                if (!ti.mtlTexture) {
                    ti.plane = VK_IMAGE_ASPECT_DEPTH_BIT;
                    d->export_metal(d->device, &oi);
                }
                img->mtl = ti.mtlTexture;
            }
            ad_frame[ad_count++] = (AdCandidate){d->device, pass};
        }
        return;
    }
}

static VKAPI_ATTR VkResult VKAPI_CALL QueueSubmit(VkQueue queue, uint32_t count, const VkSubmitInfo *submits, VkFence fence)
{
    Dev *d = dev_of(queue);
    VkResult r = d->queue_submit(queue, count, submits, fence);
    if (r == VK_SUCCESS && auto_depth && d->export_metal) {
        pthread_mutex_lock(&ad_lock);
        for (uint32_t i = 0; i < count; ++i)
            for (uint32_t j = 0; j < submits[i].commandBufferCount; ++j)
                ad_collect_locked(d, submits[i].pCommandBuffers[j]);
        pthread_mutex_unlock(&ad_lock);
    }
    return r;
}
static VKAPI_ATTR VkResult VKAPI_CALL QueueSubmit2Impl(VkQueue queue, uint32_t count, const VkSubmitInfo2 *submits,
                                                       VkFence fence, PFN_vkQueueSubmit2 next)
{
    Dev *d = dev_of(queue);
    VkResult r = next(queue, count, submits, fence);
    if (r == VK_SUCCESS && auto_depth && d->export_metal) {
        pthread_mutex_lock(&ad_lock);
        for (uint32_t i = 0; i < count; ++i)
            for (uint32_t j = 0; j < submits[i].commandBufferInfoCount; ++j)
                ad_collect_locked(d, submits[i].pCommandBufferInfos[j].commandBuffer);
        pthread_mutex_unlock(&ad_lock);
    }
    return r;
}
static VKAPI_ATTR VkResult VKAPI_CALL QueueSubmit2(VkQueue q, uint32_t c, const VkSubmitInfo2 *s, VkFence f)
{ return QueueSubmit2Impl(q, c, s, f, dev_of(q)->queue_submit2); }
static VKAPI_ATTR VkResult VKAPI_CALL QueueSubmit2KHR(VkQueue q, uint32_t c, const VkSubmitInfo2 *s, VkFence f)
{ return QueueSubmit2Impl(q, c, s, f, dev_of(q)->queue_submit2_khr); }

// --- proc addresses ------------------------------------------------------------------------------
static PFN_vkVoidFunction device_intercept(const char *n)
{
#define I(f) if (!strcmp(n, "vk" #f)) return (PFN_vkVoidFunction)f;
    I(DestroyDevice) I(CreateImage) I(DestroyImage) I(CreateSemaphore) I(DestroySemaphore)
    I(SetPrivateData) I(SetPrivateDataEXT)
    if (auto_depth) {
        I(CreateImageView) I(DestroyImageView)
        I(CreateRenderPass) I(CreateRenderPass2) I(CreateRenderPass2KHR) I(DestroyRenderPass)
        I(CreateFramebuffer) I(DestroyFramebuffer)
        I(BeginCommandBuffer) I(ResetCommandBuffer) I(FreeCommandBuffers)
        I(CmdBeginRenderPass) I(CmdBeginRenderPass2) I(CmdBeginRenderPass2KHR)
        I(CmdEndRenderPass) I(CmdEndRenderPass2) I(CmdEndRenderPass2KHR)
        I(CmdBeginRendering) I(CmdBeginRenderingKHR) I(CmdEndRendering) I(CmdEndRenderingKHR)
        I(CmdDraw) I(CmdDrawIndexed) I(CmdDrawIndirect) I(CmdDrawIndexedIndirect)
        I(CmdDrawIndirectCount) I(CmdDrawIndirectCountKHR)
        I(CmdDrawIndexedIndirectCount) I(CmdDrawIndexedIndirectCountKHR)
        I(CmdDrawMultiEXT) I(CmdDrawMultiIndexedEXT)
        I(CmdExecuteCommands) I(CmdClearAttachments)
        I(QueueSubmit) I(QueueSubmit2) I(QueueSubmit2KHR)
    }
#undef I
    return NULL;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL GetDeviceProcAddr(VkDevice device, const char *n)
{
    if (!strcmp(n, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)GetDeviceProcAddr;
    PFN_vkVoidFunction f = device_intercept(n);
    if (f) return f;
    Dev *d = device ? dev_of(device) : NULL;
    return d ? d->gdpa(device, n) : NULL;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL GetInstanceProcAddr(VkInstance instance, const char *n)
{
    if (!strcmp(n, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)GetInstanceProcAddr;
    if (!strcmp(n, "vkCreateInstance")) return (PFN_vkVoidFunction)CreateInstance;
    if (!strcmp(n, "vkDestroyInstance")) return (PFN_vkVoidFunction)DestroyInstance;
    if (!strcmp(n, "vkCreateDevice")) return (PFN_vkVoidFunction)CreateDevice;
    PFN_vkVoidFunction f = !strcmp(n, "vkGetDeviceProcAddr") ? (PFN_vkVoidFunction)GetDeviceProcAddr : device_intercept(n);
    if (f) return f;
    Inst *in = instance ? inst_of(instance) : NULL;
    return in ? in->gipa(instance, n) : NULL;
}
EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *v)
{
    const char *test = getenv("TXR_LAYER_SELFTEST"), *quiet = getenv("TXR_LAYER_QUIET");
    const char *ad = getenv("TXR_VK_AUTO_DEPTH");
    auto_depth = ad && !strcmp(ad, "1");
    selftest = test && *test == '1';
    const char *debug = getenv("TXR_LAYER_DEBUG");
    verbose = (quiet && *quiet == '1') ? 0 : (debug && *debug == '1') ? 2 : 1;
    if (v->loaderLayerInterfaceVersion < 2) return VK_ERROR_INITIALIZATION_FAILED;
    v->loaderLayerInterfaceVersion = 2;
    v->pfnGetInstanceProcAddr = GetInstanceProcAddr;
    v->pfnGetDeviceProcAddr = GetDeviceProcAddr;
    v->pfnGetPhysicalDeviceProcAddr = NULL;
    return VK_SUCCESS;
}
