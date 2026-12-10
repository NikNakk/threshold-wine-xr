// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#include <stdint.h>

constexpr uint32_t probe_extent = 64;
constexpr uint32_t probe_image_bytes = probe_extent * probe_extent * 4;

// Clear a D3D12 render target, wait for the command queue and read back RGBA8.
bool render_d3d12_probe_image(uint8_t (&pixels)[probe_image_bytes]);
