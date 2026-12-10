// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
#include "vkd3d_probe.h"

#include <windows.h>
#include <d3d12.h>
#include <wrl/client.h>
#include <stdio.h>
#include <string.h>

using Microsoft::WRL::ComPtr;

#define CHECK_HR(call) do { \
    const HRESULT hr = (call); \
    if (FAILED(hr)) { \
        fprintf(stderr, "%s failed: 0x%08lx\n", #call, (unsigned long)hr); \
        return false; \
    } \
} while (0)

bool render_d3d12_probe_image(uint8_t (&pixels)[probe_image_bytes])
{
    HMODULE module = LoadLibraryW(L"d3d12.dll");
    auto create_device = module ? (PFN_D3D12_CREATE_DEVICE)GetProcAddress(module, "D3D12CreateDevice") : nullptr;
    if (!create_device) {
        fprintf(stderr, "Cannot load D3D12CreateDevice: %lu\n", GetLastError());
        return false;
    }

    ComPtr<ID3D12Device> device;
    CHECK_HR(create_device(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)));
    D3D12_COMMAND_QUEUE_DESC queue_info = {};
    ComPtr<ID3D12CommandQueue> queue;
    CHECK_HR(device->CreateCommandQueue(&queue_info, IID_PPV_ARGS(&queue)));
    ComPtr<ID3D12CommandAllocator> allocator;
    CHECK_HR(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator)));
    ComPtr<ID3D12GraphicsCommandList> commands;
    CHECK_HR(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator.Get(), nullptr,
                                       IID_PPV_ARGS(&commands)));

    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    heap.CreationNodeMask = heap.VisibleNodeMask = 1;
    D3D12_RESOURCE_DESC target_desc = {};
    target_desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    target_desc.Width = target_desc.Height = probe_extent;
    target_desc.DepthOrArraySize = target_desc.MipLevels = target_desc.SampleDesc.Count = 1;
    target_desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    target_desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    ComPtr<ID3D12Resource> target;
    CHECK_HR(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &target_desc,
                                            D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr, IID_PPV_ARGS(&target)));

    D3D12_DESCRIPTOR_HEAP_DESC rtv_desc = {};
    rtv_desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    rtv_desc.NumDescriptors = 1;
    ComPtr<ID3D12DescriptorHeap> rtv;
    CHECK_HR(device->CreateDescriptorHeap(&rtv_desc, IID_PPV_ARGS(&rtv)));
    D3D12_CPU_DESCRIPTOR_HANDLE handle = rtv->GetCPUDescriptorHandleForHeapStart();
    device->CreateRenderTargetView(target.Get(), nullptr, handle);
    const float color[] = {1.0f, 0.0f, 1.0f, 1.0f};
    commands->ClearRenderTargetView(handle, color, 0, nullptr);

    D3D12_RESOURCE_BARRIER barrier = {};
    barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    barrier.Transition = {target.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                          D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE};
    commands->ResourceBarrier(1, &barrier);

    D3D12_TEXTURE_COPY_LOCATION source = {};
    source.pResource = target.Get();
    source.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    D3D12_TEXTURE_COPY_LOCATION destination = {};
    destination.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    UINT64 readback_size;
    device->GetCopyableFootprints(&target_desc, 0, 1, 0, &destination.PlacedFootprint, nullptr, nullptr, &readback_size);
    D3D12_RESOURCE_DESC buffer_desc = {};
    buffer_desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    buffer_desc.Width = readback_size;
    buffer_desc.Height = buffer_desc.DepthOrArraySize = buffer_desc.MipLevels = buffer_desc.SampleDesc.Count = 1;
    buffer_desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    heap.Type = D3D12_HEAP_TYPE_READBACK;
    ComPtr<ID3D12Resource> readback;
    CHECK_HR(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &buffer_desc,
                                            D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&readback)));
    destination.pResource = readback.Get();
    commands->CopyTextureRegion(&destination, 0, 0, 0, &source, nullptr);
    CHECK_HR(commands->Close());

    ComPtr<ID3D12Fence> fence;
    CHECK_HR(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
    HANDLE complete = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!complete) {
        fprintf(stderr, "CreateEventW failed: %lu\n", GetLastError());
        return false;
    }
    ID3D12CommandList *lists[] = {commands.Get()};
    queue->ExecuteCommandLists(1, lists);
    HRESULT hr = queue->Signal(fence.Get(), 1);
    if (SUCCEEDED(hr)) hr = fence->SetEventOnCompletion(1, complete);
    DWORD wait = SUCCEEDED(hr) ? WaitForSingleObject(complete, 10000) : WAIT_FAILED;
    CloseHandle(complete);
    if (wait != WAIT_OBJECT_0 || FAILED(device->GetDeviceRemovedReason())) {
        fprintf(stderr, "D3D12 fence did not complete: HRESULT=0x%08lx wait=%lu\n", (unsigned long)hr, wait);
        return false;
    }

    void *mapped;
    D3D12_RANGE read_range = {0, (SIZE_T)readback_size};
    CHECK_HR(readback->Map(0, &read_range, &mapped));
    for (uint32_t row = 0; row < probe_extent; ++row)
        memcpy(pixels + row * probe_extent * 4,
               (const uint8_t *)mapped + destination.PlacedFootprint.Offset +
                   row * destination.PlacedFootprint.Footprint.RowPitch,
               probe_extent * 4);
    const D3D12_RANGE no_writes = {0, 0};
    readback->Unmap(0, &no_writes);
    const uint8_t expected[] = {255, 0, 255, 255};
    for (uint32_t offset = 0; offset < probe_image_bytes; offset += 4) {
        if (memcmp(pixels + offset, expected, sizeof(expected))) {
            fprintf(stderr, "D3D12 clear mismatch at pixel %u: RGBA=%u,%u,%u,%u\n", offset / 4,
                    pixels[offset], pixels[offset + 1], pixels[offset + 2], pixels[offset + 3]);
            return false;
        }
    }
    puts("PASS D3D12 clear and fence readback, all pixels");
    return true;
}
