// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
// All Vulkan calls use Wine's PE Vulkan API. Only opaque Metal objects cross
// the unix boundary: Wine's dispatchable Vulkan handles must never do so.
#include "graphics_vulkan.h"
#include <vulkan/vulkan_metal.h>
#include <stdio.h>

static INIT_ONCE loader_once = INIT_ONCE_STATIC_INIT;
static PFN_vkGetInstanceProcAddr gipa;
static BOOL CALLBACK load_vulkan(PINIT_ONCE, PVOID, PVOID *)
{
    HMODULE module = LoadLibraryA("vulkan-1.dll");
    if (module) gipa = (PFN_vkGetInstanceProcAddr)GetProcAddress(module, "vkGetInstanceProcAddr");
    // Keep the loader loaded for the lifetime of application Vulkan objects.
    return TRUE;
}
static bool load_vulkan()
{
    InitOnceExecuteOnce(&loader_once, load_vulkan, nullptr, nullptr);
    return gipa != nullptr;
}
template<typename T> static T instance_proc(VkInstance instance, const char *name)
{ return (T)gipa(instance, name); }
static XrResult vk_result(VkResult r)
{
    if (r == VK_SUCCESS) return XR_SUCCESS;
    if (r == VK_ERROR_OUT_OF_HOST_MEMORY || r == VK_ERROR_OUT_OF_DEVICE_MEMORY) return XR_ERROR_OUT_OF_MEMORY;
    if (r == VK_ERROR_DEVICE_LOST) return XR_ERROR_SESSION_LOST;
    return XR_ERROR_GRAPHICS_DEVICE_INVALID;
}
static XrResult native_call(wine_XrInstance *instance, XrSystemId system, uint32_t op,
                            uint64_t object = 0, uint32_t *array_texture = nullptr)
{
    mw_vulkan_native_params p = {instance, system, object, op, 0, XR_ERROR_RUNTIME_FAILURE};
    if (UNIX_CALL(mw_vulkan_native, &p)) return XR_ERROR_RUNTIME_FAILURE;
    if (array_texture) *array_texture = p.array_texture;
    return p.result;
}
static bool enabled(XrInstance instance, bool v2)
{
    return instance && (v2 ? wine_instance_from_handle(instance)->vulkan2_enabled :
                            wine_instance_from_handle(instance)->vulkan_enabled);
}
static XrResult requirements(XrInstance instance, XrSystemId system, XrGraphicsRequirementsVulkanKHR *out, bool v2)
{
    if (!enabled(instance, v2)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!out || out->type != XR_TYPE_GRAPHICS_REQUIREMENTS_VULKAN_KHR || out->next) return XR_ERROR_VALIDATION_FAILURE;
    XrResult r = native_call(wine_instance_from_handle(instance), system, MW_VK_REQUIREMENTS);
    if (XR_SUCCEEDED(r)) {
        out->minApiVersionSupported = XR_MAKE_VERSION(1, 0, 0);
        out->maxApiVersionSupported = XR_MAKE_VERSION(1, 4, 0);
        wine_instance_from_handle(instance)->vulkan_requirements_called = 1;
    }
    return r;
}
extern "C" XrResult WINAPI xrGetVulkanGraphicsRequirementsKHR(XrInstance i, XrSystemId s, XrGraphicsRequirementsVulkanKHR *r)
{ return requirements(i, s, r, false); }
extern "C" XrResult WINAPI xrGetVulkanGraphicsRequirements2KHR(XrInstance i, XrSystemId s, XrGraphicsRequirementsVulkanKHR *r)
{ return requirements(i, s, r, true); }

static XrResult extension_string(XrInstance instance, XrSystemId system, uint32_t capacity, uint32_t *count,
                                  char *buffer, const char *extensions)
{
    if (!enabled(instance, false)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!count || (capacity && !buffer)) return XR_ERROR_VALIDATION_FAILURE;
    // Validate the system even when the application only asks for the size.
    XrResult r = native_call(wine_instance_from_handle(instance), system, MW_VK_REQUIREMENTS);
    if (XR_FAILED(r)) return r;
    *count = (uint32_t)strlen(extensions) + 1;
    if (!capacity) return XR_SUCCESS;
    if (capacity < *count) return XR_ERROR_SIZE_INSUFFICIENT;
    fprintf(stderr, "wineopenxr: Vulkan required extensions: %s\n", extensions);
    memcpy(buffer, extensions, *count);
    return XR_SUCCESS;
}
extern "C" XrResult WINAPI xrGetVulkanInstanceExtensionsKHR(XrInstance i, XrSystemId s, uint32_t n, uint32_t *c, char *b)
{ return extension_string(i, s, n, c, b, ""); }
extern "C" XrResult WINAPI xrGetVulkanDeviceExtensionsKHR(XrInstance i, XrSystemId s, uint32_t n, uint32_t *c, char *b)
{ return extension_string(i, s, n, c, b, VK_EXT_METAL_OBJECTS_EXTENSION_NAME); }

// Export a device's actual Metal identity; selecting Vulkan device zero would
// silently choose the wrong GPU on machines with more than one adapter.
static XrResult match_device(wine_XrInstance *parent, XrSystemId system, VkInstance instance,
                             VkDevice device, uint64_t *metal = nullptr)
{
    auto gdpa = instance_proc<PFN_vkGetDeviceProcAddr>(instance, "vkGetDeviceProcAddr");
    auto export_objects = gdpa ? (PFN_vkExportMetalObjectsEXT)gdpa(device, "vkExportMetalObjectsEXT") : nullptr;
    if (!export_objects) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    VkExportMetalDeviceInfoEXT identity = {VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT};
    VkExportMetalObjectsInfoEXT objects = {VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &identity};
    export_objects(device, &objects);
    if (!identity.mtlDevice) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    XrResult r = native_call(parent, system, MW_VK_MATCH_DEVICE, (uint64_t)identity.mtlDevice);
    if (XR_SUCCEEDED(r) && metal) *metal = (uint64_t)identity.mtlDevice;
    return r;
}
static XrResult graphics_device(XrInstance xr, XrSystemId system, VkInstance instance, VkPhysicalDevice *out)
{
    if (!instance || !out) return XR_ERROR_VALIDATION_FAILURE;
    *out = VK_NULL_HANDLE;
    if (!load_vulkan()) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    auto *parent = wine_instance_from_handle(xr);
    XrResult r = native_call(parent, system, MW_VK_REQUIREMENTS);
    if (XR_FAILED(r)) return r;
    auto enumerate = instance_proc<PFN_vkEnumeratePhysicalDevices>(instance, "vkEnumeratePhysicalDevices");
    auto queues = instance_proc<PFN_vkGetPhysicalDeviceQueueFamilyProperties>(instance, "vkGetPhysicalDeviceQueueFamilyProperties");
    auto extensions = instance_proc<PFN_vkEnumerateDeviceExtensionProperties>(instance, "vkEnumerateDeviceExtensionProperties");
    auto create = instance_proc<PFN_vkCreateDevice>(instance, "vkCreateDevice");
    auto gdpa = instance_proc<PFN_vkGetDeviceProcAddr>(instance, "vkGetDeviceProcAddr");
    if (!enumerate || !queues || !extensions || !create || !gdpa) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    uint32_t count = 0;
    VkResult vr = enumerate(instance, &count, nullptr);
    if (vr != VK_SUCCESS || !count) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    auto *devices = (VkPhysicalDevice *)calloc(count, sizeof(VkPhysicalDevice));
    if (!devices) return XR_ERROR_OUT_OF_MEMORY;
    vr = enumerate(instance, &count, devices);
    r = XR_ERROR_GRAPHICS_DEVICE_INVALID;
    for (uint32_t i = 0; vr == VK_SUCCESS && i < count; ++i) {
        uint32_t ec = 0, qc = 0;
        if (extensions(devices[i], nullptr, &ec, nullptr) != VK_SUCCESS) continue;
        auto *ext = (VkExtensionProperties *)calloc(ec, sizeof(VkExtensionProperties));
        if (!ext) { r = XR_ERROR_OUT_OF_MEMORY; break; }
        bool has_metal = false;
        if (extensions(devices[i], nullptr, &ec, ext) == VK_SUCCESS)
            for (uint32_t j = 0; j < ec; ++j) has_metal |= !strcmp(ext[j].extensionName, VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
        free(ext);
        if (!has_metal) continue;
        queues(devices[i], &qc, nullptr);
        auto *families = (VkQueueFamilyProperties *)calloc(qc, sizeof(VkQueueFamilyProperties));
        if (!families) { r = XR_ERROR_OUT_OF_MEMORY; break; }
        queues(devices[i], &qc, families);
        uint32_t family = 0;
        while (family < qc && !(families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT)) ++family;
        free(families);
        if (family == qc) continue;
        float priority = 1;
        VkDeviceQueueCreateInfo queue = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, nullptr, 0, family, 1, &priority};
        const char *extension = VK_EXT_METAL_OBJECTS_EXTENSION_NAME;
        VkDeviceCreateInfo ci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        ci.queueCreateInfoCount = 1; ci.pQueueCreateInfos = &queue;
        ci.enabledExtensionCount = 1; ci.ppEnabledExtensionNames = &extension;
        VkDevice probe = VK_NULL_HANDLE;
        if (create(devices[i], &ci, nullptr, &probe) != VK_SUCCESS) continue;
        XrResult match = match_device(parent, system, instance, probe);
        ((PFN_vkDestroyDevice)gdpa(probe, "vkDestroyDevice"))(probe, nullptr);
        if (XR_SUCCEEDED(match)) { *out = devices[i]; parent->vulkan_instance = instance; parent->vulkan_physical = devices[i]; r = XR_SUCCESS; break; }
    }
    free(devices);
    return r;
}
extern "C" XrResult WINAPI xrGetVulkanGraphicsDeviceKHR(XrInstance i, XrSystemId s, VkInstance v, VkPhysicalDevice *p)
{
    if (!enabled(i, false)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    return graphics_device(i, s, v, p);
}
extern "C" XrResult WINAPI xrGetVulkanGraphicsDevice2KHR(XrInstance i, const XrVulkanGraphicsDeviceGetInfoKHR *info, VkPhysicalDevice *p)
{
    if (!enabled(i, true)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!info || info->type != XR_TYPE_VULKAN_GRAPHICS_DEVICE_GET_INFO_KHR || info->next) return XR_ERROR_VALIDATION_FAILURE;
    return graphics_device(i, info->systemId, info->vulkanInstance, p);
}
extern "C" XrResult WINAPI xrCreateVulkanInstanceKHR(XrInstance i, const XrVulkanInstanceCreateInfoKHR *info,
                                                     VkInstance *instance, VkResult *result)
{
    if (!enabled(i, true)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!info || info->type != XR_TYPE_VULKAN_INSTANCE_CREATE_INFO_KHR || info->next || info->createFlags ||
        !info->pfnGetInstanceProcAddr || !info->vulkanCreateInfo || !instance || !result) return XR_ERROR_VALIDATION_FAILURE;
    XrResult r = native_call(wine_instance_from_handle(i), info->systemId, MW_VK_REQUIREMENTS);
    if (XR_FAILED(r)) return r;
    auto create = (PFN_vkCreateInstance)info->pfnGetInstanceProcAddr(VK_NULL_HANDLE, "vkCreateInstance");
    if (!create) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    *result = create(info->vulkanCreateInfo, info->vulkanAllocator, instance);
    if (*result == VK_SUCCESS) wine_instance_from_handle(i)->vulkan_instance = *instance;
    return XR_SUCCESS;
}
extern "C" XrResult WINAPI xrCreateVulkanDeviceKHR(XrInstance i, const XrVulkanDeviceCreateInfoKHR *info,
                                                   VkDevice *device, VkResult *result)
{
    if (!enabled(i, true)) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!info || info->type != XR_TYPE_VULKAN_DEVICE_CREATE_INFO_KHR || info->next || info->createFlags ||
        !info->pfnGetInstanceProcAddr || !info->vulkanCreateInfo || !device || !result) return XR_ERROR_VALIDATION_FAILURE;
    auto *parent = wine_instance_from_handle(i);
    if (!parent->vulkan_instance || parent->vulkan_physical != info->vulkanPhysicalDevice)
        return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    XrResult query = native_call(parent, info->systemId, MW_VK_REQUIREMENTS);
    if (XR_FAILED(query)) return query;
    VkDeviceCreateInfo ci = *info->vulkanCreateInfo;
    auto **ext = (const char **)calloc(ci.enabledExtensionCount + 1, sizeof(const char *));
    if (!ext) return XR_ERROR_OUT_OF_MEMORY;
    bool has_metal = false;
    for (uint32_t j = 0; j < ci.enabledExtensionCount; ++j) {
        ext[j] = ci.ppEnabledExtensionNames[j];
        has_metal |= !strcmp(ext[j], VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
    }
    if (!has_metal) ext[ci.enabledExtensionCount++] = VK_EXT_METAL_OBJECTS_EXTENSION_NAME;
    ci.ppEnabledExtensionNames = ext;
    auto create = (PFN_vkCreateDevice)info->pfnGetInstanceProcAddr(parent->vulkan_instance, "vkCreateDevice");
    if (!create) { free(ext); return XR_ERROR_GRAPHICS_DEVICE_INVALID; }
    *result = create(info->vulkanPhysicalDevice, &ci, info->vulkanAllocator, device);
    free(ext);
    return XR_SUCCESS;
}

struct VulkanSwap;
using GetWineVulkanDevice = HRESULT (WINAPI *)(ID3D12Device *, VkInstance *, VkDevice *);
using WrapWineVulkanImage = HRESULT (WINAPI *)(ID3D12Device *, const VkImage *, const D3D12_RESOURCE_DESC *, ID3D12Resource **);
using GetDxmtMetalDevice = HRESULT (WINAPI *)(ID3D12Device *, UINT64 *);
using ImportDxmtMetalTexture = HRESULT (WINAPI *)(ID3D12Device *, UINT64, const D3D12_RESOURCE_DESC *, ID3D12Resource **);
struct VulkanSession {
    VkInstance instance; VkPhysicalDevice physical; VkDevice device; VkQueue queue;
    PFN_vkGetDeviceProcAddr gdpa;
    VkFence fence;
    ID3D12Device *d3d12_device;
    ID3D12CommandQueue *d3d12_queue;
    ID3D12Fence *d3d12_fence;
    UINT64 d3d12_value;
    WrapWineVulkanImage wrap_d3d12_image;
    ImportDxmtMetalTexture import_d3d12_texture;
    // GPU ordering: a timeline semaphore on the session's MTLSharedEvent. Release signals
    // the next value after the application's queue work; Metal waits for it on the GPU.
    VkSemaphore timeline;
    CRITICAL_SECTION lock;
    VulkanSwap *swaps;
    // Gaze foveation: the swapchain holding both eyes, as last submitted.
    XrSwapchain gaze_swapchain; XrRect2Di gaze_rects[2]; XrFovf gaze_fovs[2];
};
struct VulkanSwap {
    wine_XrSwapchain *wrapper;
    VkImage *images;
    ID3D12Resource **d3d12_images;
    uint32_t count, acquired, waited;
    VulkanSwap *next;
    void **textures; uint32_t order[16], head, queued; // native textures; acquired indices in FIFO order
};
template<typename T> static T device_proc(VulkanSession *s, const char *name)
{ return (T)s->gdpa(s->device, name); }
// Release: signal the session's shared event after everything already submitted to the
// application's queue (the eye rendering or xrizer's copy). The native release encodes a
// GPU wait for that value before the runtime's own work, as the D3D11 path does.
static XrResult signal_release(VulkanSession *s, wine_XrSession *session)
{
    uint64_t value = session->fence_value + 1;
    VkTimelineSemaphoreSubmitInfo values = {VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO};
    values.signalSemaphoreValueCount = 1; values.pSignalSemaphoreValues = &value;
    VkSubmitInfo submit = {VK_STRUCTURE_TYPE_SUBMIT_INFO, &values};
    submit.signalSemaphoreCount = 1; submit.pSignalSemaphores = &s->timeline;
    VkResult r = device_proc<PFN_vkQueueSubmit>(s, "vkQueueSubmit")(s->queue, 1, &submit, VK_NULL_HANDLE);
    if (r == VK_SUCCESS) session->fence_value = value;
    return vk_result(r);
}
static XrResult complete(VulkanSession *s)
{
    if (s->d3d12_queue) {
        // Signal through D3D12 so the fence is ordered behind the application's queue work.
        const UINT64 value = ++s->d3d12_value;
        HRESULT hr = s->d3d12_queue->Signal(s->d3d12_fence, value);
        if (SUCCEEDED(hr)) hr = s->d3d12_fence->SetEventOnCompletion(value, nullptr);
        if (FAILED(s->d3d12_device->GetDeviceRemovedReason())) return XR_ERROR_SESSION_LOST;
        return SUCCEEDED(hr) ? XR_SUCCESS : XR_ERROR_RUNTIME_FAILURE;
    }
    // A queue fence orders the submitted eye copy without requiring timeline
    // semaphore features that legacy OpenVR applications did not enable.
    VkResult r = device_proc<PFN_vkResetFences>(s, "vkResetFences")(s->device, 1, &s->fence);
    VkSubmitInfo submit = {VK_STRUCTURE_TYPE_SUBMIT_INFO};
    if (r == VK_SUCCESS) r = device_proc<PFN_vkQueueSubmit>(s, "vkQueueSubmit")(s->queue, 1, &submit, s->fence);
    if (r == VK_SUCCESS) r = device_proc<PFN_vkWaitForFences>(s, "vkWaitForFences")(s->device, 1, &s->fence, VK_TRUE, UINT64_MAX);
    return vk_result(r);
}

extern "C" XrResult WINAPI xrGetD3D12GraphicsRequirementsKHR(XrInstance xr, XrSystemId system,
                                                            XrGraphicsRequirementsD3D12KHR *out)
{
    auto *parent = wine_instance_from_handle(xr);
    if (!parent || !parent->d3d12_enabled) return XR_ERROR_FUNCTION_UNSUPPORTED;
    if (!out || out->type != XR_TYPE_GRAPHICS_REQUIREMENTS_D3D12_KHR || out->next)
        return XR_ERROR_VALIDATION_FAILURE;
    XrResult r = native_call(parent, system, MW_VK_REQUIREMENTS);
    if (XR_FAILED(r)) return r;
    if (FAILED(mw_dxgi_default_adapter_luid(&out->adapterLuid))) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    out->minFeatureLevel = D3D_FEATURE_LEVEL_11_0;
    parent->d3d12_adapter = out->adapterLuid;
    parent->d3d12_system = system;
    return XR_SUCCESS;
}

static XrResult create_metal_session(XrInstance xr, const XrSessionCreateInfo *info, XrSession *out,
                                     VulkanSession *s, uint64_t metal)
{
    auto *wrapper = (wine_XrSession *)calloc(1, sizeof(wine_XrSession));
    if (!wrapper) return XR_ERROR_OUT_OF_MEMORY;
    const bool d3d12 = s->d3d12_device != nullptr;
    if (!d3d12) {
        VkFenceCreateInfo fence = {VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
        XrResult r = vk_result(device_proc<PFN_vkCreateFence>(s, "vkCreateFence")(s->device, &fence, nullptr, &s->fence));
        if (XR_FAILED(r)) { free(wrapper); return r; }
    }
    InitializeCriticalSection(&s->lock);
    wrapper->instance = wine_instance_from_handle(xr);
    wrapper->metal_device = (void *)metal;
    wrapper->graphics = s;
    wrapper->graphics_api = d3d12 ? MW_GRAPHICS_D3D12 : MW_GRAPHICS_VULKAN;
    xrCreateSession_params p = {};
    p.instance = xr; p.createInfo = info; p.session = &wrapper->host_session; p.wine_session = wrapper;
    XrResult r = UNIX_CALL(xrCreateSession, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_FAILED(r)) {
        if (s->fence) device_proc<PFN_vkDestroyFence>(s, "vkDestroyFence")(s->device, s->fence, nullptr);
        DeleteCriticalSection(&s->lock);
        free(wrapper);
        return r;
    }
    // Share Metal's event with Vulkan where possible. D3D12 orders release on its own queue.
    const char *sync = getenv("MWXR_VULKAN_SYNC");
    if (!d3d12 && wrapper->metal_event && !(sync && !strcmp(sync, "fence"))) {
        VkImportMetalSharedEventInfoEXT import = {VK_STRUCTURE_TYPE_IMPORT_METAL_SHARED_EVENT_INFO_EXT};
        import.mtlSharedEvent = (MTLSharedEvent_id)wrapper->metal_event;
        VkSemaphoreTypeCreateInfo type = {VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, &import};
        type.semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE; type.initialValue = wrapper->fence_value;
        VkSemaphoreCreateInfo create = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, &type};
        VkResult vr = device_proc<PFN_vkCreateSemaphore>(s, "vkCreateSemaphore")(s->device, &create, nullptr, &s->timeline);
        if (vr != VK_SUCCESS) {
            s->timeline = VK_NULL_HANDLE;
            fprintf(stderr, "wineopenxr: Vulkan timeline on the Metal event failed (%d); using the CPU fence wait\n", vr);
        }
    }
    fprintf(stderr, "wineopenxr: session backend=%s api=%s sync=%s native=Metal\n",
            s->import_d3d12_texture ? "dxmt" : "kosmickrisp", d3d12 ? "D3D12" : "Vulkan", s->timeline ? "gpu-shared-event" : "fence-cpu-wait");
    *out = (XrSession)wrapper;
    return r;
}

XrResult mw_d3d12_create_session(XrInstance xr, const XrSessionCreateInfo *info, XrSession *out)
{
    auto *parent = wine_instance_from_handle(xr);
    if (!parent->d3d12_enabled) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    if (parent->d3d12_system != info->systemId || parent->d3d12_system == XR_NULL_SYSTEM_ID)
        return XR_ERROR_GRAPHICS_REQUIREMENTS_CALL_MISSING;
    const auto *binding = (const XrGraphicsBindingD3D12KHR *)info->next;
    if (!binding->device || !binding->queue || binding->next || binding->queue->GetDesc().Type != D3D12_COMMAND_LIST_TYPE_DIRECT)
        return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    ID3D12Device *queue_device = nullptr;
    HRESULT hr = binding->queue->GetDevice(IID_PPV_ARGS(&queue_device));
    if (FAILED(hr)) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    bool same_device = queue_device == binding->device;
    queue_device->Release();
    const LUID luid = binding->device->GetAdapterLuid();
    if (!same_device || luid.LowPart != parent->d3d12_adapter.LowPart || luid.HighPart != parent->d3d12_adapter.HighPart)
        return XR_ERROR_GRAPHICS_DEVICE_INVALID;

    HMODULE module = GetModuleHandleW(L"d3d12.dll");
    auto get_metal = module ? (GetDxmtMetalDevice)GetProcAddress(module, "DXMTD3D12GetMetalDevice") : nullptr;
    auto import_texture = module ? (ImportDxmtMetalTexture)GetProcAddress(module, "DXMTD3D12ImportMetalTexture") : nullptr;
    uint64_t metal = 0;
    VkInstance instance = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    WrapWineVulkanImage wrap = nullptr;
    XrResult r;
    if (get_metal && import_texture) {
        // The native session checks the DXMT Metal device against Monado's required device.
        if (FAILED(get_metal(binding->device, &metal)) || !metal) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    } else {
        auto get_device = module ? (GetWineVulkanDevice)GetProcAddress(module, "D3D12GetWineVulkanDeviceMWXR") : nullptr;
        wrap = module ? (WrapWineVulkanImage)GetProcAddress(module, "D3D12WrapWineVulkanImageMWXR") : nullptr;
        if (!get_device || !wrap || !load_vulkan() || FAILED(get_device(binding->device, &instance, &device))
            || !instance || !device) {
            fprintf(stderr, "wineopenxr: D3D12 requires DXMT Metal interop or patched Wine VKD3D\n");
            return XR_ERROR_GRAPHICS_DEVICE_INVALID;
        }
        r = match_device(parent, info->systemId, instance, device, &metal);
        if (XR_FAILED(r)) return r;
    }
    auto *s = (VulkanSession *)calloc(1, sizeof(VulkanSession));
    if (!s) return XR_ERROR_OUT_OF_MEMORY;
    s->device = device;
    if (instance) s->gdpa = instance_proc<PFN_vkGetDeviceProcAddr>(instance, "vkGetDeviceProcAddr");
    s->import_d3d12_texture = get_metal && import_texture ? import_texture : nullptr;
    s->d3d12_device = binding->device;
    s->d3d12_queue = binding->queue;
    s->wrap_d3d12_image = wrap;
    hr = s->d3d12_device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&s->d3d12_fence));
    r = SUCCEEDED(hr) ? create_metal_session(xr, info, out, s, metal) : XR_ERROR_GRAPHICS_DEVICE_INVALID;
    if (XR_FAILED(r)) {
        if (s->d3d12_fence) s->d3d12_fence->Release();
        free(s);
        return r;
    }
    s->d3d12_queue->AddRef();
    s->d3d12_device->AddRef();
    return r;
}

XrResult mw_vk_create_session(XrInstance xr, const XrSessionCreateInfo *info, XrSession *out)
{
    auto *parent = wine_instance_from_handle(xr);
    if (!parent->vulkan_enabled && !parent->vulkan2_enabled) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    if (!parent->vulkan_requirements_called) return XR_ERROR_GRAPHICS_REQUIREMENTS_CALL_MISSING;
    const auto *binding = (const XrGraphicsBindingVulkanKHR *)info->next;
    if (!binding || binding->type != XR_TYPE_GRAPHICS_BINDING_VULKAN_KHR || binding->next ||
        !binding->instance || !binding->physicalDevice || !binding->device) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    if (!load_vulkan()) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    VkPhysicalDevice expected = VK_NULL_HANDLE;
    XrResult r = graphics_device(xr, info->systemId, binding->instance, &expected);
    if (XR_FAILED(r) || expected != binding->physicalDevice) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    auto *s = (VulkanSession *)calloc(1, sizeof(VulkanSession));
    if (!s) return XR_ERROR_OUT_OF_MEMORY;
    s->instance = binding->instance; s->physical = binding->physicalDevice; s->device = binding->device;
    s->gdpa = instance_proc<PFN_vkGetDeviceProcAddr>(s->instance, "vkGetDeviceProcAddr");
    uint64_t metal = 0;
    r = match_device(parent, info->systemId, s->instance, s->device, &metal);
    auto queues = instance_proc<PFN_vkGetPhysicalDeviceQueueFamilyProperties>(s->instance, "vkGetPhysicalDeviceQueueFamilyProperties");
    uint32_t count = 0; queues(s->physical, &count, nullptr);
    auto *families = (VkQueueFamilyProperties *)calloc(count, sizeof(VkQueueFamilyProperties));
    if (!families) r = XR_ERROR_OUT_OF_MEMORY;
    if (families) {
        queues(s->physical, &count, families);
        if (binding->queueFamilyIndex >= count || binding->queueIndex >= families[binding->queueFamilyIndex].queueCount ||
            !(families[binding->queueFamilyIndex].queueFlags & VK_QUEUE_GRAPHICS_BIT)) r = XR_ERROR_GRAPHICS_DEVICE_INVALID;
        free(families);
    }
    if (XR_FAILED(r)) { free(s); return r; }
    device_proc<PFN_vkGetDeviceQueue>(s, "vkGetDeviceQueue")(s->device, binding->queueFamilyIndex, binding->queueIndex, &s->queue);
    if (!s->queue) { free(s); return XR_ERROR_GRAPHICS_DEVICE_INVALID; }
    r = create_metal_session(xr, info, out, s, metal);
    if (XR_FAILED(r)) free(s);
    return r;
}
XrResult mw_vk_create_swapchain(XrSession session, const XrSwapchainCreateInfo *info, XrSwapchain *out)
{
    if (!info || !out || info->type != XR_TYPE_SWAPCHAIN_CREATE_INFO || info->next) return XR_ERROR_VALIDATION_FAILURE;
    *out = XR_NULL_HANDLE;
    auto *parent = wine_session_from_handle(session);
    auto *s = (VulkanSession *)parent->graphics;
    if (s->d3d12_device && (!(info->usageFlags & XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT) || info->arraySize > UINT16_MAX))
        return XR_ERROR_FEATURE_UNSUPPORTED;
    auto *wrapper = (wine_XrSwapchain *)calloc(1, sizeof(wine_XrSwapchain));
    auto *swap = (VulkanSwap *)calloc(1, sizeof(VulkanSwap));
    if (!wrapper || !swap) { free(wrapper); free(swap); return XR_ERROR_OUT_OF_MEMORY; }
    wrapper->session = parent; wrapper->info = *info; wrapper->graphics = swap; swap->wrapper = wrapper;
    XrSwapchainCreateInfo native = *info;
    // D3D12 textures permit copies regardless of the application's transfer flags.
    if (s->d3d12_device) native.usageFlags |= XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT | XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
    xrCreateSwapchain_params p = {session, &native, &wrapper->host_swapchain};
    XrResult r = UNIX_CALL(xrCreateSwapchain, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_FAILED(r)) { free(wrapper); free(swap); return r; }
    swap->next = s->swaps; s->swaps = swap;
    *out = (XrSwapchain)wrapper;
    return r;
}
static VkImageUsageFlags image_usage(XrSwapchainUsageFlags u)
{
    VkImageUsageFlags v = 0;
    if (u & XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT) v |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    if (u & XR_SWAPCHAIN_USAGE_SAMPLED_BIT) v |= VK_IMAGE_USAGE_SAMPLED_BIT;
    if (u & XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT) v |= VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    if (u & XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT) v |= VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    return v;
}

static VkFormat d3d12_vk_format(DXGI_FORMAT format)
{
    switch (format) {
    case DXGI_FORMAT_R8G8B8A8_UNORM: return VK_FORMAT_R8G8B8A8_UNORM;
    case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB: return VK_FORMAT_R8G8B8A8_SRGB;
    case DXGI_FORMAT_B8G8R8A8_UNORM: return VK_FORMAT_B8G8R8A8_UNORM;
    case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: return VK_FORMAT_B8G8R8A8_SRGB;
    case DXGI_FORMAT_R16G16B16A16_FLOAT: return VK_FORMAT_R16G16B16A16_SFLOAT;
    default: return VK_FORMAT_UNDEFINED;
    }
}

static D3D12_RESOURCE_DESC d3d12_swapchain_desc(const XrSwapchainCreateInfo &info)
{
    D3D12_RESOURCE_DESC desc = {};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = info.width;
    desc.Height = info.height;
    desc.DepthOrArraySize = info.arraySize;
    desc.MipLevels = 1;
    desc.Format = (DXGI_FORMAT)info.format;
    desc.SampleDesc.Count = 1;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    if (!(info.usageFlags & XR_SWAPCHAIN_USAGE_SAMPLED_BIT)) desc.Flags |= D3D12_RESOURCE_FLAG_DENY_SHADER_RESOURCE;
    return desc;
}

static void destroy_imported_images(VulkanSession *s, uint32_t count, VkImage *images, ID3D12Resource **d3d12)
{
    for (uint32_t i = 0; i < count; ++i) {
        if (d3d12 && d3d12[i]) d3d12[i]->Release();
        if (images && images[i]) device_proc<PFN_vkDestroyImage>(s, "vkDestroyImage")(s->device, images[i], nullptr);
    }
    free(d3d12);
    free(images);
}

XrResult mw_vk_enumerate_images(XrSwapchain sc, uint32_t capacity, uint32_t *count, XrSwapchainImageBaseHeader *out)
{
    if (!count || (capacity && !out)) return XR_ERROR_VALIDATION_FAILURE;
    auto *wrapper = wine_swapchain_from_handle(sc);
    auto *swap = (VulkanSwap *)wrapper->graphics;
    auto *s = (VulkanSession *)wrapper->session->graphics;
    xrEnumerateSwapchainImages_params p = {sc, 0, &swap->count, nullptr};
    XrResult r = UNIX_CALL(xrEnumerateSwapchainImages, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_FAILED(r)) return r;
    *count = swap->count;
    if (!capacity) return XR_SUCCESS;
    if (capacity < swap->count) return XR_ERROR_SIZE_INSUFFICIENT;
    const bool d3d12 = s->d3d12_device != nullptr;
    auto *vk_out = (XrSwapchainImageVulkanKHR *)out;
    auto *d3d_out = (XrSwapchainImageD3D12KHR *)out;
    for (uint32_t i = 0; i < swap->count; ++i) {
        if (d3d12 ? d3d_out[i].type != XR_TYPE_SWAPCHAIN_IMAGE_D3D12_KHR || d3d_out[i].next
                  : vk_out[i].type != XR_TYPE_SWAPCHAIN_IMAGE_VULKAN_KHR || vk_out[i].next)
            return XR_ERROR_VALIDATION_FAILURE;
    }
    if (!swap->images && !swap->d3d12_images) {
        const bool dxmt = s->import_d3d12_texture != nullptr;
        auto *metal = (XrSwapchainImageMetalKHR *)calloc(swap->count, sizeof(XrSwapchainImageMetalKHR));
        auto *vk = dxmt ? nullptr : (VkImage *)calloc(swap->count, sizeof(VkImage));
        auto *resources = d3d12 ? (ID3D12Resource **)calloc(swap->count, sizeof(ID3D12Resource *)) : nullptr;
        if (!metal || (!dxmt && !vk) || (d3d12 && !resources)) {
            free(metal); free(vk); free(resources);
            return XR_ERROR_OUT_OF_MEMORY;
        }
        for (uint32_t i = 0; i < swap->count; ++i) metal[i].type = XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR;
        p.imageCapacityInput = swap->count; p.images = (XrSwapchainImageBaseHeader *)metal;
        r = UNIX_CALL(xrEnumerateSwapchainImages, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
        const XrSwapchainCreateInfo &info = wrapper->info;
        const VkFormat format = d3d12 ? d3d12_vk_format((DXGI_FORMAT)info.format) : (VkFormat)info.format;
        const D3D12_RESOURCE_DESC desc = d3d12_swapchain_desc(info);
        for (uint32_t i = 0; XR_SUCCEEDED(r) && i < swap->count; ++i) {
            if (dxmt) {
                HRESULT hr = s->import_d3d12_texture(s->d3d12_device, (UINT64)metal[i].texture, &desc, &resources[i]);
                if (FAILED(hr)) {
                    fprintf(stderr, "wineopenxr: DXMT D3D12 Metal import failed for image %u: %#lx\n", i, (unsigned long)hr);
                    r = hr == E_OUTOFMEMORY ? XR_ERROR_OUT_OF_MEMORY : XR_ERROR_GRAPHICS_DEVICE_INVALID;
                }
                continue;
            }
            uint32_t is_array = 0;
            r = native_call(wrapper->session->instance, 0, MW_VK_TEXTURE_TYPE, (uint64_t)metal[i].texture, &is_array);
            if (XR_FAILED(r)) break;
            VkImportMetalTextureInfoEXT import = {VK_STRUCTURE_TYPE_IMPORT_METAL_TEXTURE_INFO_EXT};
            import.mtlTexture = (MTLTexture_id)metal[i].texture;
            VkImageCreateInfo ci = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, &import};
            ci.imageType = VK_IMAGE_TYPE_2D; ci.format = format;
            ci.extent = {info.width, info.height, 1};
            ci.mipLevels = 1; ci.arrayLayers = info.arraySize; ci.samples = VK_SAMPLE_COUNT_1_BIT;
            ci.tiling = VK_IMAGE_TILING_OPTIMAL; ci.usage = image_usage(info.usageFlags);
            if (d3d12) ci.usage |= VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
            // KK uses an array texture for input attachments, including one-layer arrays.
            if (is_array && ci.arrayLayers == 1) ci.usage |= VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT;
            if (info.usageFlags & XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT) ci.flags |= VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT;
            r = vk_result(device_proc<PFN_vkCreateImage>(s, "vkCreateImage")(s->device, &ci, nullptr, &vk[i]));
            if (d3d12 && XR_SUCCEEDED(r)) {
                HRESULT hr = s->wrap_d3d12_image(s->d3d12_device, &vk[i], &desc, &resources[i]);
                if (FAILED(hr)) {
                    fprintf(stderr, "wineopenxr: D3D12 image wrap failed for image %u: %#lx\n", i, (unsigned long)hr);
                    r = hr == E_OUTOFMEMORY ? XR_ERROR_OUT_OF_MEMORY : XR_ERROR_GRAPHICS_DEVICE_INVALID;
                }
            }
        }
        if (XR_SUCCEEDED(r) && (swap->textures = (void **)calloc(swap->count, sizeof(void *))))
            for (uint32_t i = 0; i < swap->count; ++i) swap->textures[i] = metal[i].texture;
        free(metal);
        if (XR_FAILED(r)) {
            destroy_imported_images(s, swap->count, vk, resources);
            return r;
        }
        swap->images = vk;
        swap->d3d12_images = resources;
        fprintf(stderr, "wineopenxr: swapchain=%p api=%s images=%u %ux%u array=%u format=%lld zero-copy=yes sync=%s\n",
                wrapper, d3d12 ? "D3D12" : "Vulkan", swap->count, info.width, info.height, info.arraySize,
                (long long)info.format, s->timeline ? "gpu-shared-event" : "fence-cpu-wait");
    }
    for (uint32_t i = 0; i < swap->count; ++i) {
        if (d3d12) d3d_out[i].texture = swap->d3d12_images[i];
        else vk_out[i].image = swap->images[i];
    }
    return XR_SUCCESS;
}
XrResult mw_vk_acquire(XrSwapchain sc, const XrSwapchainImageAcquireInfo *info, uint32_t *index)
{
    auto *swap = (VulkanSwap *)wine_swapchain_from_handle(sc)->graphics;
    xrAcquireSwapchainImage_params p = {sc, info, index};
    XrResult r = UNIX_CALL(xrAcquireSwapchainImage, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_SUCCEEDED(r)) ++swap->acquired;
    if (XR_SUCCEEDED(r) && swap->queued < 16) swap->order[(swap->head + swap->queued++) % 16] = *index;
    // Once per frame, before the application renders it: the gaze-centred profile, which
    // the bridge hands to KosmicKrisp (MWXR_KK_FOVEATION). The runtime images stay ordinary.
    auto *wrapper = wine_swapchain_from_handle(sc);
    auto *s = (VulkanSession *)wrapper->session->graphics;
    if (XR_SUCCEEDED(r) && wrapper->session->instance->gaze_foveation && sc == s->gaze_swapchain) {
        mw_gaze_foveation_params gaze = {sc, wrapper->info.width, wrapper->info.height,
            {s->gaze_rects[0], s->gaze_rects[1]}, {s->gaze_fovs[0], s->gaze_fovs[1]}, 0, XR_SUCCESS};
        UNIX_CALL(mw_gaze_foveation, &gaze);
    }
    return r;
}
XrResult mw_vk_wait(XrSwapchain sc, const XrSwapchainImageWaitInfo *info)
{
    auto *swap = (VulkanSwap *)wine_swapchain_from_handle(sc)->graphics;
    xrWaitSwapchainImage_params p = {sc, info};
    XrResult r = UNIX_CALL(xrWaitSwapchainImage, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (r == XR_SUCCESS || r == XR_SESSION_LOSS_PENDING) ++swap->waited;
    return r;
}
XrResult mw_vk_release(XrSwapchain sc, const XrSwapchainImageReleaseInfo *info)
{
    auto *wrapper = wine_swapchain_from_handle(sc);
    auto *swap = (VulkanSwap *)wrapper->graphics;
    auto *s = (VulkanSession *)wrapper->session->graphics;
    if (!swap->acquired || !swap->waited) return XR_ERROR_CALL_ORDER_INVALID;
    EnterCriticalSection(&s->lock);
    XrResult r = s->timeline ? signal_release(s, wrapper->session) : complete(s);
    if (XR_SUCCEEDED(r)) {
        xrReleaseSwapchainImage_params p = {sc, info};
        uint32_t index = swap->queued ? swap->order[swap->head] : UINT32_MAX;
        wrapper->capture_texture = swap->textures && index < swap->count ? swap->textures[index] : nullptr;
        r = UNIX_CALL(xrReleaseSwapchainImage, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
        wrapper->capture_texture = nullptr;
        if (XR_SUCCEEDED(r)) { --swap->acquired; --swap->waited; }
        if (XR_SUCCEEDED(r) && swap->queued) { swap->head = (swap->head + 1) % 16; --swap->queued; }
    }
    LeaveCriticalSection(&s->lock);
    return r;
}
XrResult mw_vk_destroy_swapchain(XrSwapchain sc)
{
    auto *wrapper = wine_swapchain_from_handle(sc);
    auto *swap = (VulkanSwap *)wrapper->graphics;
    auto *s = (VulkanSession *)wrapper->session->graphics;
    XrResult r = complete(s);
    if (XR_FAILED(r)) return r;
    xrDestroySwapchain_params p = {sc};
    r = UNIX_CALL(xrDestroySwapchain, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_FAILED(r)) return r;
    // Imported images retain their Metal storage independently of the runtime.
    destroy_imported_images(s, swap->count, swap->images, swap->d3d12_images);
    free(swap->textures);
    if (s->gaze_swapchain == sc) s->gaze_swapchain = XR_NULL_HANDLE;
    VulkanSwap **link = &s->swaps;
    while (*link && *link != swap) link = &(*link)->next;
    if (*link) *link = swap->next;
    free(swap); free(wrapper);
    return r;
}
XrResult mw_vk_destroy_session(XrSession session)
{
    auto *wrapper = wine_session_from_handle(session);
    auto *s = (VulkanSession *)wrapper->graphics;
    while (s->swaps) {
        XrResult r = mw_vk_destroy_swapchain((XrSwapchain)s->swaps->wrapper);
        if (XR_FAILED(r)) return r;
    }
    XrResult r = complete(s);
    if (XR_FAILED(r)) return r;
    // Before the native session releases the shared event the semaphore holds.
    if (s->timeline) device_proc<PFN_vkDestroySemaphore>(s, "vkDestroySemaphore")(s->device, s->timeline, nullptr);
    s->timeline = VK_NULL_HANDLE;
    xrDestroySession_params p = {session};
    r = UNIX_CALL(xrDestroySession, &p) ? XR_ERROR_RUNTIME_FAILURE : p.result;
    if (XR_FAILED(r)) return r;
    if (s->fence) device_proc<PFN_vkDestroyFence>(s, "vkDestroyFence")(s->device, s->fence, nullptr);
    if (s->d3d12_device) {
        s->d3d12_fence->Release();
        s->d3d12_queue->Release();
        s->d3d12_device->Release();
    }
    DeleteCriticalSection(&s->lock); free(s); free(wrapper);
    return r;
}

void mw_vk_note_projection(XrSession session, const XrCompositionLayerProjection *projection)
{
    auto *s = (VulkanSession *)wine_session_from_handle(session)->graphics;
    // One swapchain holding both eyes: side by side, or one array layer each (xrizer).
    if (!s || projection->viewCount != 2 || !projection->views[0].subImage.swapchain ||
        projection->views[0].subImage.swapchain != projection->views[1].subImage.swapchain) return;
    s->gaze_swapchain = projection->views[0].subImage.swapchain;
    for (unsigned i = 0; i < 2; ++i) {
        s->gaze_rects[i] = projection->views[i].subImage.imageRect; s->gaze_fovs[i] = projection->views[i].fov;
    }
}
