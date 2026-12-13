// Exercise Talos VR's occlusion allocation pattern on a selected ICD.
// cc talos_query_pools.c -lvulkan -o talos-pools
#include <stdio.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s returned %d\n", #call, r); return 1; } } while (0)

int main(void)
{
    VkInstance instance;
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2};
    VkInstanceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    CHECK(vkCreateInstance(&info, NULL, &instance));
    VkPhysicalDevice gpu;
    uint32_t count = 1;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    if (!count) return 1;
    float priority = 1;
    VkDeviceQueueCreateInfo queue = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount = 1, .pQueuePriorities = &priority};
    VkDeviceCreateInfo device = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue};
    VkDevice dev;
    CHECK(vkCreateDevice(gpu, &device, NULL, &dev));
    VkQueryPoolCreateInfo pool = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
        .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = 16384};
    VkQueryPool pools[4];
    int failed = 0;
    for (unsigned i = 0; i < 4; i++) {
        VkResult result = vkCreateQueryPool(dev, &pool, NULL, &pools[i]);
        printf("Pool %u returned %d\n", i + 1, result);
        if (result != VK_SUCCESS) {
            pools[i] = VK_NULL_HANDLE;
            failed = 1;
        }
    }
    if (!failed) {
        VkCommandPoolCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        VkCommandPool commands;
        CHECK(vkCreateCommandPool(dev, &ci, NULL, &commands));
        VkCommandBufferAllocateInfo alloc = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = commands, .commandBufferCount = 1, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY};
        VkCommandBuffer cmd;
        CHECK(vkAllocateCommandBuffers(dev, &alloc, &cmd));
        VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        CHECK(vkBeginCommandBuffer(cmd, &begin));
        for (unsigned i = 0; i < 4; i++) {
            vkCmdResetQueryPool(cmd, pools[i], 16383, 1);
            vkCmdBeginQuery(cmd, pools[i], 16383, 0);
            vkCmdEndQuery(cmd, pools[i], 16383);
        }
        CHECK(vkEndCommandBuffer(cmd));
        VkQueue graphics;
        vkGetDeviceQueue(dev, 0, 0, &graphics);
        VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .commandBufferCount = 1, .pCommandBuffers = &cmd};
        CHECK(vkQueueSubmit(graphics, 1, &submit, VK_NULL_HANDLE));
        CHECK(vkQueueWaitIdle(graphics));
        for (unsigned i = 0; i < 4; i++) {
            uint64_t data[2] = {0};
            CHECK(vkGetQueryPoolResults(dev, pools[i], 16383, 1, sizeof(data), data, sizeof(data),
                                        VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT));
            // No draws. Real slots count zero, overflow must conservatively report visible.
            printf("Pool %u visible %d, available %d\n", i + 1, !!data[0], !!data[1]);
            if (!data[1] || !!data[0] != (i >= 2)) failed = 1;
        }
        vkDestroyCommandPool(dev, commands, NULL);
    }
    for (unsigned i = 0; i < 4; i++)
        vkDestroyQueryPool(dev, pools[i], NULL);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(instance, NULL);
    return failed;
}
