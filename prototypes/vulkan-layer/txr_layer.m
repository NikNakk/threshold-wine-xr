// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
/* Prototype: Threshold XR Metal interop layer, loaded below Wine's winevulkan.
 *
 * Wine filters VK_EXT_metal_objects from Windows applications and drops unknown pNext
 * structures, so the layer works on host objects only:
 *  - vkCreateDevice enables VK_EXT_metal_objects when the driver offers it;
 *  - vkCreateImage recognises a marker that Wine copies verbatim: the last two entries of
 *    VkImageFormatListCreateInfo::pViewFormats are TXR_MAGIC and a token. The layer strips
 *    them and chains VkImportMetalIOSurfaceInfoEXT for the IOSurface registered for the token;
 *  - vkCreateSemaphore recognises a timeline initialValue of TXR_SEM_MAGIC | token and chains
 *    VkImportMetalSharedEventInfoEXT for the registered MTLSharedEvent.
 * Registration comes from the bridge's Unix half through txr_interop_v1 (exported, versioned).
 * With TXR_LAYER_SELFTEST=1 the layer registers its own IOSurfaces and events, standing in
 * for Monado, and reports what the GPU wrote when the objects are destroyed.
 */
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>
#include <vulkan/vk_layer.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TXR_MAGIC ((VkFormat)0x54585231) /* 'TXR1' */
#define TXR_SEM_MAGIC 0x5458520000000000ull
#define TXR_SEM_MASK 0xffffff0000000000ull

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int selftest;

/* --- dispatch ---------------------------------------------------------------------- */
typedef struct { void *key; PFN_vkGetInstanceProcAddr gipa; PFN_vkDestroyInstance destroy;
                 PFN_vkEnumerateDeviceExtensionProperties exts; PFN_vkGetPhysicalDeviceProperties2 props2; } Inst;
typedef struct { void *key; VkDevice device; PFN_vkGetDeviceProcAddr gdpa; PFN_vkDestroyDevice destroy;
                 PFN_vkCreateImage create_image; PFN_vkDestroyImage destroy_image;
                 PFN_vkCreateSemaphore create_sem; PFN_vkDestroySemaphore destroy_sem;
                 PFN_vkExportMetalObjectsEXT export_objects; int metal; id<MTLDevice> mtl;
                 PFN_vkSetDebugUtilsObjectNameEXT set_name; uint64_t last_image; } Dev;
static Inst insts[16]; static Dev devs[64];
static void *key(const void *h) { return *(void **)h; }
static Inst *inst_of(const void *h) { for (int i = 0; i < 16; i++) if (insts[i].key == key(h)) return &insts[i]; return NULL; }
static Dev *dev_of(const void *h) { for (int i = 0; i < 64; i++) if (devs[i].key == key(h)) return &devs[i]; return NULL; }

/* --- registration (txr_interop_v1) ---------------------------------------------------- */
typedef struct { uint32_t token; int kind; IOSurfaceRef surface; id<MTLSharedEvent> event; uint64_t handle; } Reg;
static Reg regs[256]; static uint32_t next_token = 1;
enum { REG_IMAGE = 1, REG_EVENT = 2 };

__attribute__((visibility("default"))) uint32_t txr_interop_v1_version(void) { return 1; }
__attribute__((visibility("default"))) uint32_t txr_interop_v1_register_iosurface(IOSurfaceRef surface)
{
    pthread_mutex_lock(&lock);
    uint32_t token = 0;
    for (int i = 0; i < 256; i++) if (!regs[i].token) {
        regs[i] = (Reg){next_token++, REG_IMAGE, (IOSurfaceRef)CFRetain(surface), nil, 0}; token = regs[i].token; break; }
    pthread_mutex_unlock(&lock);
    return token;
}
__attribute__((visibility("default"))) uint32_t txr_interop_v1_register_event(void *event)
{
    pthread_mutex_lock(&lock);
    uint32_t token = 0;
    for (int i = 0; i < 256; i++) if (!regs[i].token) {
        regs[i] = (Reg){next_token++, REG_EVENT, NULL, (__bridge id<MTLSharedEvent>)event, 0}; token = regs[i].token; break; }
    pthread_mutex_unlock(&lock);
    return token;
}
static Reg *reg_token(uint32_t token, int kind) { for (int i = 0; i < 256; i++) if (regs[i].token == token && regs[i].kind == kind) return &regs[i]; return NULL; }
static Reg *reg_handle(uint64_t handle, int kind) { for (int i = 0; i < 256; i++) if (regs[i].handle == handle && regs[i].kind == kind) return &regs[i]; return NULL; }

/* --- instance ------------------------------------------------------------------------- */
static VKAPI_ATTR VkResult VKAPI_CALL CreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out)
{
    VkLayerInstanceCreateInfo *link = (VkLayerInstanceCreateInfo *)ci->pNext;
    while (link && !(link->sType == VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO && link->function == VK_LAYER_LINK_INFO))
        link = (VkLayerInstanceCreateInfo *)link->pNext;
    if (!link) return VK_ERROR_INITIALIZATION_FAILED;
    PFN_vkGetInstanceProcAddr gipa = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
    link->u.pLayerInfo = link->u.pLayerInfo->pNext;
    VkResult r = ((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(ci, a, out);
    if (r) return r;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < 16; i++) if (!insts[i].key) {
        insts[i] = (Inst){key(*out), gipa, (PFN_vkDestroyInstance)gipa(*out, "vkDestroyInstance"),
            (PFN_vkEnumerateDeviceExtensionProperties)gipa(*out, "vkEnumerateDeviceExtensionProperties"),
            (PFN_vkGetPhysicalDeviceProperties2)gipa(*out, "vkGetPhysicalDeviceProperties2")};
        break; }
    pthread_mutex_unlock(&lock);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyInstance(VkInstance i, const VkAllocationCallbacks *a)
{ Inst *in = inst_of(i); PFN_vkDestroyInstance d = in->destroy; in->key = NULL; d(i, a); }

/* --- device ----------------------------------------------------------------------------- */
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

    /* Enable VK_EXT_metal_objects below Wine when the driver has it. */
    uint32_t n = 0; in->exts(pd, NULL, &n, NULL);
    VkExtensionProperties *e = calloc(n, sizeof(*e)); in->exts(pd, NULL, &n, e);
    int has = 0, enabled = 0;
    for (uint32_t i = 0; i < n; i++) has |= !strcmp(e[i].extensionName, VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
    free(e);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
        enabled |= !strcmp(ci->ppEnabledExtensionNames[i], VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
    VkDeviceCreateInfo copy = *ci;
    const char **names = calloc(ci->enabledExtensionCount + 1, sizeof(char *));
    memcpy(names, ci->ppEnabledExtensionNames, ci->enabledExtensionCount * sizeof(char *));
    if (has && !enabled) names[copy.enabledExtensionCount++] = VK_EXT_METAL_OBJECTS_EXTENSION_NAME;
    copy.ppEnabledExtensionNames = names;
    VkResult r = ((PFN_vkCreateDevice)gipa(NULL, "vkCreateDevice"))(pd, &copy, a, out);
    free(names);
    if (r) return r;

    VkPhysicalDeviceIDProperties id = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &id};
    in->props2(pd, &p2);
    pthread_mutex_lock(&lock);
    Dev *d = NULL;
    for (int i = 0; i < 64; i++) if (!devs[i].key) { d = &devs[i]; break; }
    *d = (Dev){key(*out), *out, gdpa, (PFN_vkDestroyDevice)gdpa(*out, "vkDestroyDevice"),
        (PFN_vkCreateImage)gdpa(*out, "vkCreateImage"), (PFN_vkDestroyImage)gdpa(*out, "vkDestroyImage"),
        (PFN_vkCreateSemaphore)gdpa(*out, "vkCreateSemaphore"), (PFN_vkDestroySemaphore)gdpa(*out, "vkDestroySemaphore"),
        has ? (PFN_vkExportMetalObjectsEXT)gdpa(*out, "vkExportMetalObjectsEXT") : NULL, has, nil,
        (PFN_vkSetDebugUtilsObjectNameEXT)gdpa(*out, "vkSetDebugUtilsObjectNameEXT"), 0};
    if (d->export_objects) {
        VkExportMetalDeviceInfoEXT dev = {VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT};
        VkExportMetalObjectsInfoEXT objs = {VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &dev};
        d->export_objects(*out, &objs);
        d->mtl = dev.mtlDevice;
    }
    pthread_mutex_unlock(&lock);
    fprintf(stderr, "txr-layer: device %s metal_objects=%s mtlDevice=%s registryID=0x%llx uuid=%02x%02x%02x%02x...\n",
            p2.properties.deviceName, has ? "enabled" : "unavailable", d->mtl ? [d->mtl.name UTF8String] : "-",
            d->mtl ? (unsigned long long)d->mtl.registryID : 0ull, id.deviceUUID[0], id.deviceUUID[1], id.deviceUUID[2], id.deviceUUID[3]);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyDevice(VkDevice dv, const VkAllocationCallbacks *a)
{ Dev *d = dev_of(dv); PFN_vkDestroyDevice f = d->destroy; d->key = NULL; f(dv, a); }

/* --- images ----------------------------------------------------------------------------- */
static VKAPI_ATTR VkResult VKAPI_CALL CreateImage(VkDevice dv, const VkImageCreateInfo *ci, const VkAllocationCallbacks *a, VkImage *out)
{
    Dev *d = dev_of(dv);
    VkImageFormatListCreateInfo *list = NULL;
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)ci->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) list = (VkImageFormatListCreateInfo *)s;
    if (!list || list->viewFormatCount < 2 || list->pViewFormats[list->viewFormatCount - 2] != TXR_MAGIC)
    {
        VkResult r0 = d->create_image(dv, ci, a, out);
        if (!r0) d->last_image = (uint64_t)*out;
        return r0;
    }

    uint32_t token = (uint32_t)list->pViewFormats[list->viewFormatCount - 1];
    if (selftest && !reg_token(token, REG_IMAGE)) {
        NSDictionary *props = @{(id)kIOSurfaceWidth: @(ci->extent.width), (id)kIOSurfaceHeight: @(ci->extent.height),
                                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA')};
        IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        pthread_mutex_lock(&lock);
        for (int i = 0; i < 256; i++) if (!regs[i].token) { regs[i] = (Reg){token, REG_IMAGE, s, nil, 0}; break; }
        pthread_mutex_unlock(&lock);
    }
    pthread_mutex_lock(&lock);
    Reg *reg = reg_token(token, REG_IMAGE);
    pthread_mutex_unlock(&lock);
    if (!reg || !d->metal) {
        fprintf(stderr, "txr-layer: image token %u has no registration or device lacks metal_objects\n", token);
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    /* Strip the marker for the call (an empty view-format list is valid) and put the
     * import at the head of the chain; the caller's list is restored afterwards. */
    VkImportMetalIOSurfaceInfoEXT import = {VK_STRUCTURE_TYPE_IMPORT_METAL_IO_SURFACE_INFO_EXT, (void *)ci->pNext, reg->surface};
    VkImageCreateInfo copy = *ci;
    copy.pNext = &import;
    list->viewFormatCount -= 2;
    VkResult r = d->create_image(dv, &copy, a, out);
    list->viewFormatCount += 2;
    if (!r) { pthread_mutex_lock(&lock); reg->handle = (uint64_t)*out; pthread_mutex_unlock(&lock); }
    fprintf(stderr, "txr-layer: image token %u -> %s (IOSurface %u, %ux%u) r=%d\n", token, r ? "failed" : "imported",
            IOSurfaceGetID(reg->surface), ci->extent.width, ci->extent.height, r);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroyImage(VkDevice dv, VkImage img, const VkAllocationCallbacks *a)
{
    Dev *d = dev_of(dv);
    d->destroy_image(dv, img, a);
    pthread_mutex_lock(&lock);
    Reg *reg = img ? reg_handle((uint64_t)img, REG_IMAGE) : NULL;
    if (reg) {
        if (selftest) { /* Verification only: read what the GPU wrote, after the app's own fence. */
            IOSurfaceLock(reg->surface, kIOSurfaceLockReadOnly, NULL);
            uint32_t px = *(uint32_t *)IOSurfaceGetBaseAddress(reg->surface);
            IOSurfaceUnlock(reg->surface, kIOSurfaceLockReadOnly, NULL);
            fprintf(stderr, "txr-layer: selftest image token %u pixel0=0x%08x\n", reg->token, px);
        }
        CFRelease(reg->surface); *reg = (Reg){0};
    }
    pthread_mutex_unlock(&lock);
}

/* --- semaphores --------------------------------------------------------------------------- */
static VKAPI_ATTR VkResult VKAPI_CALL CreateSemaphore(VkDevice dv, const VkSemaphoreCreateInfo *ci,
                                                      const VkAllocationCallbacks *a, VkSemaphore *out)
{
    Dev *d = dev_of(dv);
    VkSemaphoreTypeCreateInfo *type = NULL;
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)ci->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO) type = (VkSemaphoreTypeCreateInfo *)s;
    if (!type || type->semaphoreType != VK_SEMAPHORE_TYPE_TIMELINE || (type->initialValue & TXR_SEM_MASK) != TXR_SEM_MAGIC)
        return d->create_sem(dv, ci, a, out);
    uint32_t token = (uint32_t)(type->initialValue & 0xffffffff);
    if (selftest && !reg_token(token, REG_EVENT) && d->mtl) {
        id<MTLSharedEvent> ev = [d->mtl newSharedEvent];
        pthread_mutex_lock(&lock);
        for (int i = 0; i < 256; i++) if (!regs[i].token) { regs[i] = (Reg){token, REG_EVENT, NULL, ev, 0}; break; }
        pthread_mutex_unlock(&lock);
    }
    pthread_mutex_lock(&lock);
    Reg *reg = reg_token(token, REG_EVENT);
    pthread_mutex_unlock(&lock);
    if (!reg || !d->metal) return VK_ERROR_INITIALIZATION_FAILED;
    VkImportMetalSharedEventInfoEXT import = {VK_STRUCTURE_TYPE_IMPORT_METAL_SHARED_EVENT_INFO_EXT, (void *)ci->pNext,
                                              reg->event};
    uint64_t saved = type->initialValue;
    type->initialValue = reg->event.signaledValue;
    VkSemaphoreCreateInfo copy = *ci; copy.pNext = &import;
    VkResult r = d->create_sem(dv, &copy, a, out);
    type->initialValue = saved;
    if (!r) { pthread_mutex_lock(&lock); reg->handle = (uint64_t)*out; pthread_mutex_unlock(&lock); }
    fprintf(stderr, "txr-layer: semaphore token %u -> %s r=%d\n", token, r ? "failed" : "imported MTLSharedEvent", r);
    return r;
}
static VKAPI_ATTR void VKAPI_CALL DestroySemaphore(VkDevice dv, VkSemaphore sem, const VkAllocationCallbacks *a)
{
    Dev *d = dev_of(dv);
    d->destroy_sem(dv, sem, a);
    pthread_mutex_lock(&lock);
    Reg *reg = sem ? reg_handle((uint64_t)sem, REG_EVENT) : NULL;
    if (reg) {
        if (selftest) fprintf(stderr, "txr-layer: selftest event token %u signaledValue=%llu\n", reg->token,
                              (unsigned long long)reg->event.signaledValue);
        *reg = (Reg){0};
    }
    pthread_mutex_unlock(&lock);
}

static VKAPI_ATTR VkResult VKAPI_CALL SetDebugUtilsObjectNameEXT(VkDevice dv, const VkDebugUtilsObjectNameInfoEXT *ni)
{
    Dev *d = dev_of(dv);
    fprintf(stderr, "txr-layer: name \"%s\" type=%d host handle 0x%llx (last host image 0x%llx: %s)\n", ni->pObjectName ? ni->pObjectName : "",
            ni->objectType, (unsigned long long)ni->objectHandle, (unsigned long long)d->last_image,
            ni->objectHandle == d->last_image ? "match" : "different");
    return d->set_name ? d->set_name(dv, ni) : VK_SUCCESS;
}

/* --- proc addresses ----------------------------------------------------------------------- */
static PFN_vkVoidFunction intercept(const char *n)
{
#define I(f) if (!strcmp(n, "vk" #f)) return (PFN_vkVoidFunction)f;
    I(CreateInstance) I(DestroyInstance) I(CreateDevice) I(DestroyDevice)
    I(CreateImage) I(DestroyImage) I(CreateSemaphore) I(DestroySemaphore) I(SetDebugUtilsObjectNameEXT)
#undef I
    return NULL;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL GetDeviceProcAddr(VkDevice dv, const char *n);
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL GetInstanceProcAddr(VkInstance i, const char *n)
{
    if (!strcmp(n, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)GetInstanceProcAddr;
    if (!strcmp(n, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)GetDeviceProcAddr;
    PFN_vkVoidFunction f = intercept(n);
    if (f) return f;
    Inst *in = i ? inst_of(i) : NULL;
    return in ? in->gipa(i, n) : NULL;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL GetDeviceProcAddr(VkDevice dv, const char *n)
{
    if (!strcmp(n, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)GetDeviceProcAddr;
    PFN_vkVoidFunction f = intercept(n);
    if (f && strcmp(n, "vkCreateInstance") && strcmp(n, "vkDestroyInstance") && strcmp(n, "vkCreateDevice")) return f;
    Dev *d = dev_of(dv);
    return d ? d->gdpa(dv, n) : NULL;
}
__attribute__((visibility("default"))) VKAPI_ATTR VkResult VKAPI_CALL
vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *v)
{
    selftest = getenv("TXR_LAYER_SELFTEST") && *getenv("TXR_LAYER_SELFTEST") == '1';
    if (v->loaderLayerInterfaceVersion > 2) v->loaderLayerInterfaceVersion = 2;
    v->pfnGetInstanceProcAddr = GetInstanceProcAddr;
    v->pfnGetDeviceProcAddr = GetDeviceProcAddr;
    v->pfnGetPhysicalDeviceProcAddr = NULL;
    return VK_SUCCESS;
}
