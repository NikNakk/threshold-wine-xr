// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once

// Import the runtime texture once. DSV and shader views share the same storage.
static inline void set_depth_bindings(D3D11_TEXTURE2D_DESC &desc)
{
    switch (desc.Format) {
    case DXGI_FORMAT_D32_FLOAT: desc.Format = DXGI_FORMAT_R32_TYPELESS; break;
    case DXGI_FORMAT_D32_FLOAT_S8X24_UINT: desc.Format = DXGI_FORMAT_R32G8X24_TYPELESS; break;
    case DXGI_FORMAT_D16_UNORM: desc.Format = DXGI_FORMAT_R16_TYPELESS; break;
    default: return;
    }
    desc.BindFlags = D3D11_BIND_DEPTH_STENCIL | D3D11_BIND_SHADER_RESOURCE;
}
