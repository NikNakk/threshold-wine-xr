// SPDX-License-Identifier: LGPL-2.1-or-later
// Win32 DXMT exposes borrowed Metal objects as UINT64, never guest pointers.
#include <d3d11_4.h>
#include "depth_d3d11.h"
#include "wow64_vulkan.h"
#include "dxmt_native_interop.h"

namespace {
struct Chain {
    XrSwapchain handle;
    XrSwapchainCreateInfo info;
    ID3D11Texture2D **images;
    VkImage *vk_images;
    uint32_t count;
    Chain *next;
};
struct Session {
    XrSession handle;
    IDXMTNativeDevice2 *device;
    ID3D11DeviceContext4 *context;
    ID3D11Fence *fence;
    uint64_t value;
    Chain *chains;
    WowVulkan vk;
};
Session state;
SRWLOCK lock = SRWLOCK_INIT;
struct Guard {
    Guard() { AcquireSRWLockExclusive(&lock); }
    ~Guard() { ReleaseSRWLockExclusive(&lock); }
};
void clear_images(Chain *c)
{
    if (c->vk_images) {
        for (unsigned j = 0; j < c->count; ++j)
            if (c->vk_images[j]) state.vk.destroy(state.vk.device, c->vk_images[j], nullptr);
        free(c->vk_images);
        c->vk_images = nullptr;
    }
    if (!c->images) return;
    for (unsigned j = 0; j < c->count; ++j) if (c->images[j]) c->images[j]->Release();
    free(c->images);
    c->images = nullptr;
}
void clear_session()
{
    while (state.chains) {
        Chain *c = state.chains;
        state.chains = c->next;
        clear_images(c);
        free(c);
    }
    if (state.fence) state.fence->Release();
    if (state.context) state.context->Release();
    if (state.device) state.device->Release();
    state = {};
}
Chain **lookup(XrSwapchain handle)
{
    Chain **c = &state.chains;
    while (*c && (*c)->handle != handle) c = &(*c)->next;
    return c;
}
}
#define CALL(name, p) (UNIX_CALL(name, &(p)) ? XR_ERROR_RUNTIME_FAILURE : (p).result)

extern "C" XrResult WINAPI xrGetD3D11GraphicsRequirementsKHR(XrInstance instance, XrSystemId system,
                                                           XrGraphicsRequirementsD3D11KHR *requirements)
{
    if (!requirements || requirements->type != XR_TYPE_GRAPHICS_REQUIREMENTS_D3D11_KHR)
        return XR_ERROR_VALIDATION_FAILURE;
    xrGetD3D11GraphicsRequirementsKHR_params p = {instance, system, requirements};
    XrResult result = CALL(xrGetD3D11GraphicsRequirementsKHR, p);
    if (XR_FAILED(result)) return result;
    IDXGIFactory1 *factory = nullptr;
    IDXGIAdapter1 *adapter = nullptr;
    DXGI_ADAPTER_DESC1 desc = {};
    HRESULT hr = CreateDXGIFactory1(__uuidof(IDXGIFactory1), (void **)&factory);
    if (SUCCEEDED(hr)) hr = factory->EnumAdapters1(0, &adapter);
    if (SUCCEEDED(hr)) hr = adapter->GetDesc1(&desc);
    if (adapter) adapter->Release();
    if (factory) factory->Release();
    if (FAILED(hr)) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    requirements->adapterLuid = desc.AdapterLuid;
    requirements->minFeatureLevel = D3D_FEATURE_LEVEL_11_0;
    return XR_SUCCESS;
}

extern "C" XrResult WINAPI xrCreateSession(XrInstance instance, const XrSessionCreateInfo *info, XrSession *out)
{
    Guard guard;
    if (!info || !out || info->type != XR_TYPE_SESSION_CREATE_INFO) return XR_ERROR_VALIDATION_FAILURE;
    if (state.handle) return XR_ERROR_LIMIT_REACHED;
    *out = 0;
    auto b = (const XrGraphicsBindingD3D11KHR *)info->next;
    uint64_t metal[3] = {};
    if (b && b->type == XR_TYPE_GRAPHICS_BINDING_VULKAN_KHR) {
        metal[2] = 1;
        XrResult result = wow_vk_bind(&state.vk, instance, info, metal);
        if (XR_FAILED(result)) { clear_session(); return result; }
        xrCreateSession_params p = {instance, info, &state.handle, metal};
        result = CALL(xrCreateSession, p);
        if (XR_FAILED(result)) { clear_session(); return result; }
        *out = state.handle;
        return XR_SUCCESS;
    }
    if (!b || b->type != XR_TYPE_GRAPHICS_BINDING_D3D11_KHR || !b->device) return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    HRESULT hr = b->device->QueryInterface(DXMT_IID_NATIVE_DEVICE2, (void **)&state.device);
    if (SUCCEEDED(hr)) hr = state.device->GetMetalDevice(&metal[0]);
    if (SUCCEEDED(hr)) {
        ID3D11DeviceContext *ctx = nullptr;
        b->device->GetImmediateContext(&ctx);
        hr = ctx->QueryInterface(__uuidof(ID3D11DeviceContext4), (void **)&state.context);
        ctx->Release();
    }
    if (FAILED(hr)) { clear_session(); return XR_ERROR_GRAPHICS_DEVICE_INVALID; }
    xrCreateSession_params p = {instance, info, &state.handle, metal};
    XrResult result = CALL(xrCreateSession, p);
    if (XR_FAILED(result)) { clear_session(); return result; }
    if (FAILED(state.device->ImportMetalSharedEvent(metal[1], &state.fence))) {
        xrDestroySession_params rollback = {state.handle};
        UNIX_CALL(xrDestroySession, &rollback);
        clear_session();
        return XR_ERROR_GRAPHICS_DEVICE_INVALID;
    }
    *out = state.handle;
    return XR_SUCCESS;
}

extern "C" XrResult WINAPI xrDestroySession(XrSession session)
{
    Guard guard;
    if (!session || session != state.handle) return XR_ERROR_HANDLE_INVALID;
    while (state.chains) {
        Chain *c = state.chains;
        xrDestroySwapchain_params release = {c->handle};
        XrResult r = CALL(xrDestroySwapchain, release);
        if (XR_FAILED(r)) return r;
        state.chains = c->next;
        clear_images(c);
        free(c);
    }
    xrDestroySession_params p = {session};
    XrResult result = CALL(xrDestroySession, p);
    if (XR_SUCCEEDED(result)) clear_session();
    return result;
}

extern "C" XrResult WINAPI xrCreateSwapchain(XrSession session, const XrSwapchainCreateInfo *info, XrSwapchain *out)
{
    Guard guard;
    if (!session || session != state.handle) return XR_ERROR_HANDLE_INVALID;
    if (!info || !out || info->next) return XR_ERROR_VALIDATION_FAILURE;
    Chain *c = (Chain *)calloc(1, sizeof(Chain));
    if (!c) return XR_ERROR_OUT_OF_MEMORY;
    xrCreateSwapchain_params p = {session, info, out};
    XrResult result = CALL(xrCreateSwapchain, p);
    if (XR_FAILED(result)) { free(c); return result; }
    c->handle = *out;
    c->info = *info;
    c->next = state.chains;
    state.chains = c;
    return result;
}

extern "C" XrResult WINAPI xrDestroySwapchain(XrSwapchain swap)
{
    Guard guard;
    Chain **slot = lookup(swap);
    Chain *c = *slot;
    if (!c) return XR_ERROR_HANDLE_INVALID;
    xrDestroySwapchain_params p = {swap};
    XrResult result = CALL(xrDestroySwapchain, p);
    if (XR_SUCCEEDED(result)) { *slot = c->next; clear_images(c); free(c); }
    return result;
}

extern "C" XrResult WINAPI xrEnumerateSwapchainImages(XrSwapchain swap, uint32_t cap,
    uint32_t *count, XrSwapchainImageBaseHeader *images)
{
    Guard guard;
    Chain *c = *lookup(swap);
    if (!c) return XR_ERROR_HANDLE_INVALID;
    if (!count || (cap && !images)) return XR_ERROR_VALIDATION_FAILURE;
    xrEnumerateSwapchainImages_params p = {swap, 0, count, nullptr};
    XrResult result = CALL(xrEnumerateSwapchainImages, p);
    if (XR_FAILED(result) || !cap) return result;
    if (cap < *count) return XR_ERROR_SIZE_INSUFFICIENT;
    if (state.vk.device) {
        auto dst = (XrSwapchainImageVulkanKHR *)images;
        for (unsigned j = 0; j < *count; ++j)
            if (dst[j].type != XR_TYPE_SWAPCHAIN_IMAGE_VULKAN_KHR) return XR_ERROR_VALIDATION_FAILURE;
        if (!c->vk_images) {
            c->count = *count;
            auto textures = (uint64_t *)calloc(c->count, sizeof(uint64_t));
            c->vk_images = (VkImage *)calloc(c->count, sizeof(VkImage));
            if (!textures || !c->vk_images) { free(textures); clear_images(c); return XR_ERROR_OUT_OF_MEMORY; }
            p.imageCapacityInput = c->count;
            p.images = (XrSwapchainImageBaseHeader *)textures;
            result = CALL(xrEnumerateSwapchainImages, p);
            for (unsigned j = 0; XR_SUCCEEDED(result) && j < c->count; ++j)
                result = wow_vk_import(&state.vk, textures[j], c->info, &c->vk_images[j]);
            free(textures);
            if (XR_FAILED(result)) { clear_images(c); return result; }
        }
        if (*count != c->count) return XR_ERROR_RUNTIME_FAILURE;
        for (unsigned j = 0; j < *count; ++j) dst[j].image = c->vk_images[j];
        return result;
    }
    auto dst = (XrSwapchainImageD3D11KHR *)images;
    for (unsigned j = 0; j < *count; ++j)
        if (dst[j].type != XR_TYPE_SWAPCHAIN_IMAGE_D3D11_KHR) return XR_ERROR_VALIDATION_FAILURE;
    if (!c->images) {
        c->count = *count;
        auto textures = (uint64_t *)calloc(c->count, sizeof(uint64_t));
        c->images = (ID3D11Texture2D **)calloc(c->count, sizeof(*c->images));
        if (!textures || !c->images) { free(textures); clear_images(c); return XR_ERROR_OUT_OF_MEMORY; }
        p.imageCapacityInput = c->count;
        p.images = (XrSwapchainImageBaseHeader *)textures;
        result = CALL(xrEnumerateSwapchainImages, p);
        D3D11_TEXTURE2D_DESC desc = {};
        desc.Width = c->info.width;
        desc.Height = c->info.height;
        desc.ArraySize = c->info.arraySize;
        desc.MipLevels = desc.SampleDesc.Count = 1;
        desc.Format = (DXGI_FORMAT)c->info.format;
        desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        set_depth_bindings(desc);
        for (unsigned j = 0; XR_SUCCEEDED(result) && j < c->count; ++j)
            if (FAILED(state.device->ImportMetalTexture(textures[j], &desc, &c->images[j])))
                result = XR_ERROR_GRAPHICS_DEVICE_INVALID;
        free(textures);
        if (XR_FAILED(result)) { clear_images(c); return result; }
    }
    if (*count != c->count) return XR_ERROR_RUNTIME_FAILURE;
    for (unsigned j = 0; j < *count; ++j) dst[j].texture = c->images[j];
    return result;
}

extern "C" XrResult WINAPI xrReleaseSwapchainImage(XrSwapchain swap, const XrSwapchainImageReleaseInfo *info)
{
    Guard guard;
    if (!*lookup(swap)) return XR_ERROR_HANDLE_INVALID;
    if (info && info->type != XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO) return XR_ERROR_VALIDATION_FAILURE;
    if (state.vk.device) {
        // Legacy applications may not have enabled timeline semaphores.
        if (state.vk.wait(state.vk.queue) != VK_SUCCESS) return XR_ERROR_RUNTIME_FAILURE;
    } else {
        if (FAILED(state.context->Signal(state.fence, ++state.value))) return XR_ERROR_RUNTIME_FAILURE;
        state.context->Flush();
    }
    xrReleaseSwapchainImage_params p = {swap, (const XrSwapchainImageReleaseInfo *)&state.value};
    return CALL(xrReleaseSwapchainImage, p);
}
