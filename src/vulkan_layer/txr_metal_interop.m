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
static int selftest, verbose = 1;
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
    destroy(device, a);
}

// --- images ----------------------------------------------------------------------------------
static VKAPI_ATTR VkResult VKAPI_CALL CreateImage(VkDevice device, const VkImageCreateInfo *ci,
                                                  const VkAllocationCallbacks *a, VkImage *out)
{
    Dev *d = dev_of(device);
    VkBaseOutStructure *before = NULL;
    VkImageFormatListCreateInfo *list = NULL;
    for (VkBaseOutStructure *prev = NULL, *s = (VkBaseOutStructure *)ci->pNext; s; prev = s, s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) { list = (VkImageFormatListCreateInfo *)s; before = prev; }
    if (!list || list->viewFormatCount < 2 ||
        (uint32_t)list->pViewFormats[list->viewFormatCount - 2] != TXR_INTEROP_V1_IMAGE_MARKER)
        return d->create_image(device, ci, a, out);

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

// --- proc addresses ------------------------------------------------------------------------------
static PFN_vkVoidFunction device_intercept(const char *n)
{
#define I(f) if (!strcmp(n, "vk" #f)) return (PFN_vkVoidFunction)f;
    I(DestroyDevice) I(CreateImage) I(DestroyImage) I(CreateSemaphore) I(DestroySemaphore)
    I(SetPrivateData) I(SetPrivateDataEXT)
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
