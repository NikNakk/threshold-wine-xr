// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
/* Synthetic Vulkan probe: instance, physical devices, driver properties, extensions of interest. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <windows.h>
#include <stdio.h>
#include <string.h>
int main(void)
{
    HMODULE m = LoadLibraryA("vulkan-1.dll");
    if (!m) { printf("no vulkan-1.dll\n"); return 1; }
    PFN_vkGetInstanceProcAddr gipa = (void *)GetProcAddress(m, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance create = (void *)gipa(NULL, "vkCreateInstance");
    VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vkprobe", 1, NULL, 0, VK_API_VERSION_1_3};
    VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &app};
    VkInstance inst; VkResult r = create(&ici, NULL, &inst);
    printf("vkCreateInstance %d\n", r); if (r) return 1;
    PFN_vkEnumeratePhysicalDevices enumerate = (void *)gipa(inst, "vkEnumeratePhysicalDevices");
    PFN_vkGetPhysicalDeviceProperties2 props2 = (void *)gipa(inst, "vkGetPhysicalDeviceProperties2");
    PFN_vkEnumerateDeviceExtensionProperties exts = (void *)gipa(inst, "vkEnumerateDeviceExtensionProperties");
    uint32_t n = 8; VkPhysicalDevice pd[8]; enumerate(inst, &n, pd);
    for (uint32_t i = 0; i < n; i++) {
        VkPhysicalDeviceDriverProperties drv = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
        VkPhysicalDeviceProperties2 p = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &drv};
        props2(pd[i], &p);
        printf("device %u: %s driver=%s (%s) api=%u.%u\n", i, p.properties.deviceName, drv.driverName, drv.driverInfo,
               VK_API_VERSION_MAJOR(p.properties.apiVersion), VK_API_VERSION_MINOR(p.properties.apiVersion));
        uint32_t c = 0; exts(pd[i], NULL, &c, NULL);
        VkExtensionProperties *e = calloc(c, sizeof(*e)); exts(pd[i], NULL, &c, e);
        const char *want[] = {"VK_EXT_metal_objects", "VK_EXT_external_memory_host", "VK_KHR_external_memory_win32",
                              "VK_EXT_debug_utils", "VK_KHR_external_semaphore_win32", "VK_KHR_timeline_semaphore",
                              "VK_EXT_fragment_density_map"};
        for (unsigned w = 0; w < sizeof(want)/sizeof(*want); w++) {
            int has = 0; for (uint32_t j = 0; j < c; j++) has |= !strcmp(e[j].extensionName, want[w]);
            printf("  %s: %s\n", want[w], has ? "yes" : "no");
        }
        printf("  device extensions: %u\n", c);
    }
    return 0;
}
