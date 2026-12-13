// Exercise Talos VR's occlusion allocation pattern on a selected ICD.
// cc talos_query_pools.c -lvulkan -o talos-pools
//
// Talos creates four pools of 16384 occlusion queries, twice the 32768
// visibility slots Metal gives KosmicKrisp. Slots are taken on a query's
// first begin, so every pool must report exact results while the queries
// in use fit. Only queries that begin once the slots run out may report
// conservatively visible.
#include <stdio.h>
#include <stdlib.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s returned %d\n", #call, r); return 1; } } while (0)

#define POOLS 4
#define QUERIES 16384
#define SLOTS 32768

static VkDevice dev;
static VkQueue graphics;
static VkCommandPool commands;

// Reset, begin and end queries [first, first + count) of a pool, with no draws.
static int run_queries(VkQueryPool pool, uint32_t first, uint32_t count)
{
    VkCommandBufferAllocateInfo alloc = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = commands, .commandBufferCount = 1, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY};
    VkCommandBuffer cmd;
    CHECK(vkAllocateCommandBuffers(dev, &alloc, &cmd));
    VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    CHECK(vkBeginCommandBuffer(cmd, &begin));
    vkCmdResetQueryPool(cmd, pool, first, count);
    for (uint32_t q = first; q < first + count; q++) {
        vkCmdBeginQuery(cmd, pool, q, 0);
        vkCmdEndQuery(cmd, pool, q);
    }
    CHECK(vkEndCommandBuffer(cmd));
    VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1, .pCommandBuffers = &cmd};
    CHECK(vkQueueSubmit(graphics, 1, &submit, VK_NULL_HANDLE));
    CHECK(vkQueueWaitIdle(graphics));
    vkFreeCommandBuffers(dev, commands, 1, &cmd);
    return 0;
}

// Count visible and unavailable results among [first, first + count).
static int read_queries(VkQueryPool pool, uint32_t first, uint32_t count,
                        uint32_t *visible, uint32_t *unavailable)
{
    uint64_t *data = calloc(count, 2 * sizeof(uint64_t));
    if (!data) return 1;
    VkResult r = vkGetQueryPoolResults(dev, pool, first, count, count * 2 * sizeof(uint64_t),
                                       data, 2 * sizeof(uint64_t),
                                       VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT);
    *visible = *unavailable = 0;
    for (uint32_t i = 0; i < count; i++) {
        *visible += !!data[2 * i];
        *unavailable += !data[2 * i + 1];
    }
    free(data);
    return r != VK_SUCCESS;
}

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
    CHECK(vkCreateDevice(gpu, &device, NULL, &dev));
    vkGetDeviceQueue(dev, 0, 0, &graphics);
    VkCommandPoolCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
    CHECK(vkCreateCommandPool(dev, &ci, NULL, &commands));

    VkQueryPoolCreateInfo pool = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
        .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = QUERIES};
    VkQueryPool pools[POOLS] = {0};
    int failed = 0;
    for (unsigned i = 0; i < POOLS; i++) {
        VkResult result = vkCreateQueryPool(dev, &pool, NULL, &pools[i]);
        printf("Pool %u returned %d\n", i + 1, result);
        if (result != VK_SUCCESS) {
            pools[i] = VK_NULL_HANDLE;
            failed = 1;
        }
    }

    // A frame's worth of queries in every pool. No draws, so all count zero.
    const uint32_t frame = 1024;
    for (unsigned i = 0; !failed && i < POOLS; i++) {
        uint32_t visible, unavailable;
        if (run_queries(pools[i], QUERIES - frame, frame) ||
            read_queries(pools[i], QUERIES - frame, frame, &visible, &unavailable))
            return 1;
        printf("Pool %u frame: %u visible, %u unavailable of %u\n", i + 1, visible, unavailable, frame);
        if (visible || unavailable) failed = 1;
    }

    // Use every query. The first SLOTS that begin get slots and stay exact,
    // including the frame above. The rest report conservatively visible.
    uint32_t total_visible = 0;
    for (unsigned i = 0; !failed && i < POOLS; i++) {
        uint32_t visible, unavailable;
        if (run_queries(pools[i], 0, QUERIES) ||
            read_queries(pools[i], 0, QUERIES, &visible, &unavailable))
            return 1;
        printf("Pool %u all: %u visible, %u unavailable of %u\n", i + 1, visible, unavailable, QUERIES);
        if (unavailable) failed = 1;
        total_visible += visible;
    }
    uint32_t expected = POOLS * QUERIES - SLOTS;
    if (!failed) {
        printf("Exhausted: %u visible, expected %u\n", total_visible, expected);
        if (total_visible != expected) failed = 1;
    }

    // Destroying a pool returns its slots. A new pool must get exact results.
    if (!failed) {
        vkDestroyQueryPool(dev, pools[0], NULL);
        pools[0] = VK_NULL_HANDLE;
        CHECK(vkCreateQueryPool(dev, &pool, NULL, &pools[0]));
        uint32_t visible, unavailable;
        if (run_queries(pools[0], 0, QUERIES) ||
            read_queries(pools[0], 0, QUERIES, &visible, &unavailable))
            return 1;
        printf("Recreated pool: %u visible, %u unavailable of %u\n", visible, unavailable, QUERIES);
        if (visible || unavailable) failed = 1;
    }

    vkDestroyCommandPool(dev, commands, NULL);
    for (unsigned i = 0; i < POOLS; i++)
        vkDestroyQueryPool(dev, pools[i], NULL);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(instance, NULL);
    printf("%s\n", failed ? "FAIL" : "PASS");
    return failed;
}
