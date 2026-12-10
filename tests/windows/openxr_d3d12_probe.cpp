// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
#define XR_USE_GRAPHICS_API_D3D12
#define XR_NO_PROTOTYPES
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>
#include <wrl/client.h>
#include <cstdio>
#include <cstring>
#include <vector>

using Microsoft::WRL::ComPtr;
#define CHECK(condition) do { if (!(condition)) { \
    std::fprintf(stderr, "Probe failed at line %d: %s\n", __LINE__, #condition); return 1; \
} } while (0)
#define XR(call) do { XrResult result = (call); if (XR_FAILED(result)) { \
    std::fprintf(stderr, "Probe failed at line %d: %s = %d\n", __LINE__, #call, result); return 1; \
} } while (0)
#define LOAD(name) PFN_##name name = nullptr; XR(gipa(instance, #name, reinterpret_cast<PFN_xrVoidFunction *>(&name)))

int main()
{
    HMODULE runtime = LoadLibraryW(L"wineopenxr.dll");
    CHECK(runtime);
    auto gipa = reinterpret_cast<PFN_xrGetInstanceProcAddr>(GetProcAddress(runtime, "xrGetInstanceProcAddr"));
    CHECK(gipa);

    XrInstance instance = XR_NULL_HANDLE;
    LOAD(xrCreateInstance);
    const char *extension = XR_KHR_D3D12_ENABLE_EXTENSION_NAME;
    XrInstanceCreateInfo create = {XR_TYPE_INSTANCE_CREATE_INFO};
    std::strcpy(create.applicationInfo.applicationName, "Native D3D12 swapchain probe");
    create.applicationInfo.apiVersion = XR_API_VERSION_1_0;
    create.enabledExtensionCount = 1;
    create.enabledExtensionNames = &extension;
    XR(xrCreateInstance(&create, &instance));
    LOAD(xrGetSystem); LOAD(xrGetD3D12GraphicsRequirementsKHR); LOAD(xrCreateSession);
    LOAD(xrPollEvent); LOAD(xrBeginSession); LOAD(xrCreateReferenceSpace); LOAD(xrLocateViews);
    LOAD(xrEnumerateSwapchainFormats); LOAD(xrCreateSwapchain); LOAD(xrEnumerateSwapchainImages);
    LOAD(xrAcquireSwapchainImage); LOAD(xrWaitSwapchainImage); LOAD(xrReleaseSwapchainImage);
    LOAD(xrWaitFrame); LOAD(xrBeginFrame); LOAD(xrEndFrame);
    LOAD(xrDestroySwapchain); LOAD(xrDestroySpace); LOAD(xrDestroySession); LOAD(xrDestroyInstance);

    XrSystemGetInfo system_info = {XR_TYPE_SYSTEM_GET_INFO, nullptr, XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY};
    XrSystemId system;
    XR(xrGetSystem(instance, &system_info, &system));
    XrSessionCreateInfo session_info = {XR_TYPE_SESSION_CREATE_INFO};
    XrGraphicsBindingD3D12KHR binding = {XR_TYPE_GRAPHICS_BINDING_D3D12_KHR};
    session_info.next = &binding;
    session_info.systemId = system;
    XrSession session = XR_NULL_HANDLE;
    CHECK(xrCreateSession(instance, &session_info, &session) == XR_ERROR_GRAPHICS_REQUIREMENTS_CALL_MISSING);
    XrGraphicsRequirementsD3D12KHR requirements = {XR_TYPE_GRAPHICS_REQUIREMENTS_D3D12_KHR};
    XR(xrGetD3D12GraphicsRequirementsKHR(instance, system, &requirements));

    ComPtr<IDXGIFactory4> factory;
    ComPtr<IDXGIAdapter> adapter;
    CHECK(SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))));
    CHECK(SUCCEEDED(factory->EnumAdapterByLuid(requirements.adapterLuid, IID_PPV_ARGS(&adapter))));
    ComPtr<ID3D12Device> device;
    CHECK(SUCCEEDED(D3D12CreateDevice(adapter.Get(), requirements.minFeatureLevel, IID_PPV_ARGS(&device))));
    ComPtr<ID3D12CommandQueue> queue;
    D3D12_COMMAND_QUEUE_DESC queue_desc = {};
    CHECK(SUCCEEDED(device->CreateCommandQueue(&queue_desc, IID_PPV_ARGS(&queue))));
    binding.device = device.Get();
    binding.queue = queue.Get();
    XR(xrCreateSession(instance, &session_info, &session));

    bool ready = false;
    for (unsigned attempt = 0; attempt < 500 && !ready; ++attempt) {
        XrEventDataBuffer event = {XR_TYPE_EVENT_DATA_BUFFER};
        const XrResult result = xrPollEvent(instance, &event);
        CHECK(XR_SUCCEEDED(result));
        if (result == XR_SUCCESS && event.type == XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED)
            ready = reinterpret_cast<XrEventDataSessionStateChanged *>(&event)->state == XR_SESSION_STATE_READY;
        if (!ready) Sleep(10);
    }
    CHECK(ready);
    XrSessionBeginInfo begin = {XR_TYPE_SESSION_BEGIN_INFO, nullptr, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO};
    XR(xrBeginSession(session, &begin));
    XrReferenceSpaceCreateInfo space_info = {XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
    space_info.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_LOCAL;
    space_info.poseInReferenceSpace.orientation.w = 1;
    XrSpace space;
    XR(xrCreateReferenceSpace(session, &space_info, &space));

    uint32_t count;
    XR(xrEnumerateSwapchainFormats(session, 0, &count, nullptr));
    std::vector<int64_t> formats(count);
    XR(xrEnumerateSwapchainFormats(session, count, &count, formats.data()));
    bool has_rgba = false;
    for (auto format : formats) has_rgba |= format == DXGI_FORMAT_R8G8B8A8_UNORM;
    CHECK(has_rgba);

    constexpr uint32_t extent = 64;
    XrSwapchainCreateInfo image_info = {XR_TYPE_SWAPCHAIN_CREATE_INFO};
    image_info.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
    image_info.format = DXGI_FORMAT_R8G8B8A8_UNORM;
    image_info.sampleCount = image_info.faceCount = image_info.mipCount = 1;
    image_info.width = image_info.height = extent;
    image_info.arraySize = 2;
    XrSwapchain swapchain;
    XR(xrCreateSwapchain(session, &image_info, &swapchain));
    XR(xrEnumerateSwapchainImages(swapchain, 0, &count, nullptr));
    CHECK(count > 0);
    std::vector<XrSwapchainImageD3D12KHR> images(count, {XR_TYPE_SWAPCHAIN_IMAGE_D3D12_KHR});
    XR(xrEnumerateSwapchainImages(swapchain, count, &count, reinterpret_cast<XrSwapchainImageBaseHeader *>(images.data())));
    for (const auto &image : images) {
        CHECK(image.texture);
        auto desc = image.texture->GetDesc();
        CHECK(desc.Width == extent && desc.Height == extent && desc.Format == image_info.format && desc.DepthOrArraySize == 2);
    }

    D3D12_DESCRIPTOR_HEAP_DESC heap_desc = {};
    heap_desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    heap_desc.NumDescriptors = 2;
    ComPtr<ID3D12DescriptorHeap> heap;
    CHECK(SUCCEEDED(device->CreateDescriptorHeap(&heap_desc, IID_PPV_ARGS(&heap))));
    ComPtr<ID3D12CommandAllocator> allocator;
    CHECK(SUCCEEDED(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator))));
    ComPtr<ID3D12GraphicsCommandList> commands;
    CHECK(SUCCEEDED(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator.Get(), nullptr,
                                               IID_PPV_ARGS(&commands))));
    CHECK(SUCCEEDED(commands->Close()));

    const float colors[][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {1, 1, 0, 1}};
    unsigned submitted = 0;
    for (unsigned attempt = 0; submitted < count + 2 && attempt < count + 120; ++attempt) {
        XrResult poll;
        do {
            XrEventDataBuffer event = {XR_TYPE_EVENT_DATA_BUFFER};
            poll = xrPollEvent(instance, &event);
            CHECK(XR_SUCCEEDED(poll));
        } while (poll == XR_SUCCESS);
        XrFrameWaitInfo wait_frame = {XR_TYPE_FRAME_WAIT_INFO};
        XrFrameState frame = {XR_TYPE_FRAME_STATE};
        XR(xrWaitFrame(session, &wait_frame, &frame));
        XrFrameBeginInfo begin_frame = {XR_TYPE_FRAME_BEGIN_INFO};
        XR(xrBeginFrame(session, &begin_frame));
        XrFrameEndInfo end = {XR_TYPE_FRAME_END_INFO, nullptr, frame.predictedDisplayTime, XR_ENVIRONMENT_BLEND_MODE_OPAQUE};
        if (!frame.shouldRender) {
            XR(xrEndFrame(session, &end));
            continue;
        }

        XrSwapchainImageAcquireInfo acquire = {XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
        XrSwapchainImageWaitInfo wait = {XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, nullptr, 5000000000LL};
        uint32_t index;
        XR(xrAcquireSwapchainImage(swapchain, &acquire, &index));
        CHECK(index < count && xrWaitSwapchainImage(swapchain, &wait) == XR_SUCCESS);
        CHECK(SUCCEEDED(allocator->Reset()));
        CHECK(SUCCEEDED(commands->Reset(allocator.Get(), nullptr)));
        for (uint32_t eye = 0; eye < 2; ++eye) {
            D3D12_RENDER_TARGET_VIEW_DESC desc = {};
            desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
            desc.ViewDimension = D3D12_RTV_DIMENSION_TEXTURE2DARRAY;
            desc.Texture2DArray.FirstArraySlice = eye;
            desc.Texture2DArray.ArraySize = 1;
            auto handle = heap->GetCPUDescriptorHandleForHeapStart();
            handle.ptr += eye * device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
            device->CreateRenderTargetView(images[index].texture, &desc, handle);
            commands->ClearRenderTargetView(handle, colors[(submitted % 2) * 2 + eye], 0, nullptr);
        }
        CHECK(SUCCEEDED(commands->Close()));
        ID3D12CommandList *lists[] = {commands.Get()};
        queue->ExecuteCommandLists(1, lists);
        XrSwapchainImageReleaseInfo release = {XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
        XR(xrReleaseSwapchainImage(swapchain, &release));
        CHECK(xrReleaseSwapchainImage(swapchain, &release) == XR_ERROR_CALL_ORDER_INVALID);

        XrViewLocateInfo locate = {XR_TYPE_VIEW_LOCATE_INFO, nullptr, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                                   frame.predictedDisplayTime, space};
        XrViewState view_state = {XR_TYPE_VIEW_STATE};
        XrView views[2] = {{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
        uint32_t view_count;
        XR(xrLocateViews(session, &locate, &view_state, 2, &view_count, views));
        CHECK(view_count == 2);
        XrCompositionLayerProjectionView projection_views[2] = {{XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW},
                                                                {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW}};
        for (uint32_t eye = 0; eye < 2; ++eye) {
            projection_views[eye].pose = views[eye].pose;
            projection_views[eye].fov = views[eye].fov;
            projection_views[eye].subImage = {swapchain, {{0, 0}, {extent, extent}}, eye};
        }
        XrCompositionLayerProjection projection = {XR_TYPE_COMPOSITION_LAYER_PROJECTION, nullptr, 0, space,
                                                    2, projection_views};
        const auto *layer = reinterpret_cast<const XrCompositionLayerBaseHeader *>(&projection);
        end.layerCount = 1;
        end.layers = &layer;
        XR(xrEndFrame(session, &end));
        ++submitted;
    }

    CHECK(submitted == count + 2);
    XR(xrDestroySwapchain(swapchain));
    XR(xrDestroySpace(space));
    XR(xrDestroySession(session));
    XR(xrDestroyInstance(instance));
    std::printf("PASS native D3D12 swapchain, %u stereo frames across %u images\n", submitted, count);
    return 0;
}
