// SPDX-License-Identifier: LGPL-2.1-or-later
// Drive the game's unmodified Win32 OpenVR loader, including C++ thiscall
// and aggregate returns, before switching xrizer to the submitter's device.
#include <windows.h>
#include <d3d11.h>
#include <openvr.h>
#include <cstdio>
#include <cmath>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAILED line %d: %s\n", __LINE__, #x); return 1; } } while (0)
int main()
{
    setbuf(stdout, nullptr);
    HMODULE loader = LoadLibraryA("openvr_api.dll");
    CHECK(loader);
    auto init = (uint32_t (__cdecl *)(vr::EVRInitError *, int, const char *))GetProcAddress(loader, "VR_InitInternal2");
    auto get = (void *(__cdecl *)(const char *, vr::EVRInitError *))GetProcAddress(loader, "VR_GetGenericInterface");
    auto quit = (void (__cdecl *)())GetProcAddress(loader, "VR_ShutdownInternal");
    CHECK(init && get && quit);
    vr::EVRInitError error = vr::VRInitError_None;
    auto token = init(&error, vr::VRApplication_Scene, nullptr);
    printf("VR_InitInternal2 error=%d token=%u\n", int(error), token);
    CHECK(token && !error);
    auto system = (vr::IVRSystem *)get(vr::IVRSystem_Version, &error);
    CHECK(system && !error);
    auto compositor = (vr::IVRCompositor *)get(vr::IVRCompositor_Version, &error);
    CHECK(compositor && !error);
    CHECK(get(vr::IVRInput_Version, &error) && !error);
    CHECK(get(vr::IVROverlay_Version, &error) && !error);
    uint32_t width = 0, height = 0;
    system->GetRecommendedRenderTargetSize(&width, &height);
    printf("Recommended size %ux%u\n", width, height);
    CHECK(width && height);
    // MinGW passes the return buffer in ECX. HL2's MSVC ABI puts this in
    // ECX and passes the buffer on the stack, so use the explicit slot.
    static_assert(sizeof(void *) == 4);
    using Transform = vr::HmdMatrix34_t *(__thiscall *)(vr::IVRSystem *, vr::HmdMatrix34_t *, vr::EVREye);
    auto method = reinterpret_cast<Transform>((*reinterpret_cast<void ***>(system))[5]);
    vr::HmdMatrix34_t transform = {};
    CHECK(method(system, &transform, vr::Eye_Left) == &transform);
    CHECK(std::isfinite(transform.m[0][3]) && transform.m[0][0] != 0);

    ID3D11Device *device = nullptr;
    ID3D11DeviceContext *ctx = nullptr;
    CHECK(SUCCEEDED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
        nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &ctx)));
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = 256;
    desc.Height = 256;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    ID3D11Texture2D *image = nullptr;
    ID3D11RenderTargetView *rtv = nullptr;
    CHECK(SUCCEEDED(device->CreateTexture2D(&desc, nullptr, &image)));
    CHECK(SUCCEEDED(device->CreateRenderTargetView(image, nullptr, &rtv)));
    vr::Texture_t texture = {image, vr::TextureType_DirectX, vr::ColorSpace_Gamma};
    for (unsigned frame = 0; frame < 8; ++frame) {
        vr::TrackedDevicePose_t poses[vr::k_unMaxTrackedDeviceCount] = {};
        CHECK(compositor->WaitGetPoses(poses, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == 0);
        for (int eye = 0; eye < 2; ++eye) {
            float color[] = {float(!eye), float(eye), 0.f, 1.f};
            ctx->ClearRenderTargetView(rtv, color);
            auto result = compositor->Submit(vr::EVREye(eye), &texture);
            printf("Frame %u eye %d Submit=%d\n", frame, eye, int(result));
            CHECK(!result);
        }
        compositor->PostPresentHandoff();
    }
    quit();
    rtv->Release();
    image->Release();
    ctx->Release();
    device->Release();
    puts("PASS OpenVR Win32 stereo and shutdown");
    return 0;
}
