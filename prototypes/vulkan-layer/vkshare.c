// Copyright 2026, Nick Kennedy
// SPDX-License-Identifier: LGPL-2.1-or-later
/* Synthetic swapchain-image fixture: an image and a timeline semaphore carrying the TXR
 * markers, cleared and signalled by the GPU each frame. No CPU readback by the app. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#define TXR_MAGIC ((VkFormat)0x54585231)
#define TXR_SEM_MAGIC 0x5458520000000000ull
#define P(f) PFN_##f f = (PFN_##f)gdpa(dev, #f)
#define CHECK(x) do { VkResult r_ = (x); if (r_) { printf("%s failed: %d\n", #x, r_); return 1; } } while (0)
int main(int argc, char **argv)
{
    int frames = argc > 1 ? atoi(argv[1]) : 600;
    const char *mode = argc > 2 ? argv[2] : "marked";
    int marked_image = !strcmp(mode, "marked") || !strcmp(mode, "image");
    int marked_sem = !strcmp(mode, "marked") || !strcmp(mode, "event");
    HMODULE m = LoadLibraryA("vulkan-1.dll");
    PFN_vkGetInstanceProcAddr gipa = (void *)GetProcAddress(m, "vkGetInstanceProcAddr");
    VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vkshare", 1, NULL, 0, VK_API_VERSION_1_3};
    int named = !strcmp(mode, "named");
    const char *iext[] = {"VK_EXT_debug_utils"};
    VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &app, 0, NULL, named, iext};
    VkInstance inst; CHECK(((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(&ici, NULL, &inst));
    uint32_t n = 1; VkPhysicalDevice pd;
    ((PFN_vkEnumeratePhysicalDevices)gipa(inst, "vkEnumeratePhysicalDevices"))(inst, &n, &pd);
    float prio = 1; VkDeviceQueueCreateInfo q = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, 0, 1, &prio};
    VkPhysicalDeviceVulkan12Features f12 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES}; f12.timelineSemaphore = VK_TRUE;
    VkDeviceCreateInfo dci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f12, 0, 1, &q};
    VkDevice dev; CHECK(((PFN_vkCreateDevice)gipa(inst, "vkCreateDevice"))(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (void *)gipa(inst, "vkGetDeviceProcAddr");
    P(vkGetDeviceQueue); P(vkCreateImage); P(vkDestroyImage); P(vkCreateSemaphore); P(vkDestroySemaphore);
    P(vkCreateCommandPool); P(vkAllocateCommandBuffers); P(vkBeginCommandBuffer); P(vkEndCommandBuffer);
    P(vkCmdPipelineBarrier); P(vkCmdClearColorImage); P(vkQueueSubmit); P(vkWaitSemaphores); P(vkDeviceWaitIdle);
    P(vkGetImageMemoryRequirements); P(vkAllocateMemory); P(vkBindImageMemory); P(vkResetCommandBuffer);
    VkQueue queue; vkGetDeviceQueue(dev, 0, 0, &queue);

    VkFormat formats[3] = {VK_FORMAT_B8G8R8A8_UNORM, TXR_MAGIC, (VkFormat)41};
    VkImageFormatListCreateInfo list = {VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO, NULL, 3, formats};
    VkImageCreateInfo ci = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, marked_image ? &list : NULL, 0, VK_IMAGE_TYPE_2D,
        VK_FORMAT_B8G8R8A8_UNORM, {2048, 2048, 1}, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT};
    VkImage image; CHECK(vkCreateImage(dev, &ci, NULL, &image));
    if (!marked_image) { /* Baseline: an ordinary driver-allocated image. */
        VkMemoryRequirements req; vkGetImageMemoryRequirements(dev, image, &req);
        VkMemoryAllocateInfo mai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, req.size, 0};
        VkDeviceMemory mem; CHECK(vkAllocateMemory(dev, &mai, NULL, &mem)); CHECK(vkBindImageMemory(dev, image, mem, 0));
    }
    if (named) {
        PFN_vkSetDebugUtilsObjectNameEXT setname = (PFN_vkSetDebugUtilsObjectNameEXT)gipa(inst, "vkSetDebugUtilsObjectNameEXT");
        VkDebugUtilsObjectNameInfoEXT ni = {VK_STRUCTURE_TYPE_DEBUG_UTILS_OBJECT_NAME_INFO_EXT, NULL, VK_OBJECT_TYPE_IMAGE,
                                            (uint64_t)image, "txr-xr-image:41"};
        printf("windows image handle 0x%llx; setname %s -> %d\n", (unsigned long long)image, setname ? "found" : "missing",
               setname ? setname(dev, &ni) : -1);
    }
    VkSemaphoreTypeCreateInfo st = {VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, NULL, VK_SEMAPHORE_TYPE_TIMELINE,
                                    marked_sem ? TXR_SEM_MAGIC | 42 : 0};
    VkSemaphoreCreateInfo sci = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, &st};
    VkSemaphore sem; CHECK(vkCreateSemaphore(dev, &sci, NULL, &sem));

    VkCommandPoolCreateInfo pci = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, 0};
    VkCommandPool pool; CHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo cai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkCommandBuffer cmd; CHECK(vkAllocateCommandBuffers(dev, &cai, &cmd));
    LARGE_INTEGER freq, t0, t1; QueryPerformanceFrequency(&freq);
    double total = 0, worst = 0;
    for (int i = 1; i <= frames; i++) {
        vkResetCommandBuffer(cmd, 0);
        VkCommandBufferBeginInfo bi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
        vkBeginCommandBuffer(cmd, &bi);
        VkImageMemoryBarrier b = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, NULL, 0, VK_ACCESS_TRANSFER_WRITE_BIT,
            VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, 0, image, {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
        /* The last frame's colour is the one checked: B=0.75, G=0.5, R=0.25, A=1 -> 0xff4080bf. */
        VkClearColorValue c = {{i == frames ? 0.25f : (i % 2) * 1.0f, 0.5f, 0.75f, 1.0f}};
        VkImageSubresourceRange range = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        vkCmdClearColorImage(cmd, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &c, 1, &range);
        vkEndCommandBuffer(cmd);
        uint64_t value = i;
        VkTimelineSemaphoreSubmitInfo ts = {VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO, NULL, 0, NULL, 1, &value};
        VkSubmitInfo si = {VK_STRUCTURE_TYPE_SUBMIT_INFO, &ts, 0, NULL, NULL, 1, &cmd, 1, &sem};
        QueryPerformanceCounter(&t0);
        CHECK(vkQueueSubmit(queue, 1, &si, VK_NULL_HANDLE));
        VkSemaphoreWaitInfo wi = {VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO, NULL, 0, 1, &sem, &value};
        CHECK(vkWaitSemaphores(dev, &wi, 1000000000ull));
        QueryPerformanceCounter(&t1);
        double ms = (t1.QuadPart - t0.QuadPart) * 1000.0 / freq.QuadPart;
        if (i > 10) { total += ms; if (ms > worst) worst = ms; }
    }
    printf("mode=%s frames=%d submit+wait avg=%.3f ms worst=%.3f ms\n", mode, frames,
           total / (frames - 10), worst);
    vkDeviceWaitIdle(dev);
    vkDestroySemaphore(dev, sem, NULL);
    vkDestroyImage(dev, image, NULL);
    printf("done\n");
    return 0;
}
