// Check occlusion results from real draws, read on the host and copied on the
// GPU, before and after the device's visibility slots run out.
// The shaders are a fullscreen triangle from gl_VertexIndex and a constant
// colour (see talos_query_draws.vert and .frag beside this file):
//   glslc -o vert.spv talos_query_draws.vert; glslc -o frag.spv talos_query_draws.frag
//   cc talos_query_draws.c -lvulkan -o talos-draws
//   ./talos-draws vert.spv frag.spv
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s returned %d\n", #call, r); exit(1); } } while (0)

#define SIZE 64
#define SLOTS 32768

static VkPhysicalDevice gpu;
static VkDevice dev;

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags flags)
{
    VkPhysicalDeviceMemoryProperties props;
    vkGetPhysicalDeviceMemoryProperties(gpu, &props);
    for (uint32_t i = 0; i < props.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (props.memoryTypes[i].propertyFlags & flags) == flags)
            return i;
    fprintf(stderr, "no memory type\n");
    exit(1);
}

static VkShaderModule load_shader(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    rewind(f);
    uint32_t *code = malloc(size);
    if (fread(code, 1, size, f) != (size_t)size) exit(1);
    fclose(f);
    VkShaderModuleCreateInfo info = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = size, .pCode = code};
    VkShaderModule module;
    CHECK(vkCreateShaderModule(dev, &info, NULL, &module));
    free(code);
    return module;
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s vert.spv frag.spv\n", argv[0]);
        return 2;
    }
    VkInstance instance;
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3};
    VkInstanceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    CHECK(vkCreateInstance(&info, NULL, &instance));
    uint32_t count = 1;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    float priority = 1;
    VkDeviceQueueCreateInfo queue = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount = 1, .pQueuePriorities = &priority};
    VkPhysicalDeviceVulkan13Features features13 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
        .dynamicRendering = VK_TRUE};
    VkPhysicalDeviceFeatures features = {.occlusionQueryPrecise = VK_TRUE};
    VkDeviceCreateInfo device = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &features13,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue, .pEnabledFeatures = &features};
    CHECK(vkCreateDevice(gpu, &device, NULL, &dev));
    VkQueue graphics;
    vkGetDeviceQueue(dev, 0, 0, &graphics);

    // Colour target.
    VkImageCreateInfo image_info = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
        .extent = {SIZE, SIZE, 1}, .mipLevels = 1, .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT};
    VkImage image;
    CHECK(vkCreateImage(dev, &image_info, NULL, &image));
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(dev, image, &req);
    VkMemoryAllocateInfo alloc = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size, .memoryTypeIndex = memory_type(req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)};
    VkDeviceMemory image_memory;
    CHECK(vkAllocateMemory(dev, &alloc, NULL, &image_memory));
    CHECK(vkBindImageMemory(dev, image, image_memory, 0));
    VkImageViewCreateInfo view_info = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .image = image, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = image_info.format,
        .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    VkImageView view;
    CHECK(vkCreateImageView(dev, &view_info, NULL, &view));

    // Result buffer for GPU copies: 8 queries, value + availability.
    VkBufferCreateInfo buffer_info = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = 8 * 2 * sizeof(uint64_t), .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT};
    VkBuffer results;
    CHECK(vkCreateBuffer(dev, &buffer_info, NULL, &results));
    vkGetBufferMemoryRequirements(dev, results, &req);
    alloc.allocationSize = req.size;
    alloc.memoryTypeIndex = memory_type(req.memoryTypeBits,
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    VkDeviceMemory results_memory;
    CHECK(vkAllocateMemory(dev, &alloc, NULL, &results_memory));
    CHECK(vkBindBufferMemory(dev, results, results_memory, 0));
    uint64_t *copied;
    CHECK(vkMapMemory(dev, results_memory, 0, VK_WHOLE_SIZE, 0, (void **)&copied));

    // Fullscreen triangle pipeline.
    VkPipelineLayoutCreateInfo layout_info = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(dev, &layout_info, NULL, &layout));
    VkPipelineShaderStageCreateInfo stages[2] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT,
         .module = load_shader(argv[1]), .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
         .module = load_shader(argv[2]), .pName = "main"},
    };
    VkPipelineVertexInputStateCreateInfo vertex = {.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo assembly = {.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkViewport viewport = {0, 0, SIZE, SIZE, 0, 1};
    VkRect2D scissor = {{0, 0}, {SIZE, SIZE}};
    VkPipelineViewportStateCreateInfo viewport_state = {.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .pViewports = &viewport, .scissorCount = 1, .pScissors = &scissor};
    VkPipelineRasterizationStateCreateInfo raster = {.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1};
    VkPipelineMultisampleStateCreateInfo multisample = {.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
    VkPipelineColorBlendAttachmentState blend_attachment = {.colorWriteMask = 0xf};
    VkPipelineColorBlendStateCreateInfo blend = {.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &blend_attachment};
    VkPipelineRenderingCreateInfo rendering = {.sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        .colorAttachmentCount = 1, .pColorAttachmentFormats = &image_info.format};
    VkGraphicsPipelineCreateInfo pipeline_info = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .pNext = &rendering, .stageCount = 2, .pStages = stages, .pVertexInputState = &vertex,
        .pInputAssemblyState = &assembly, .pViewportState = &viewport_state, .pRasterizationState = &raster,
        .pMultisampleState = &multisample, .pColorBlendState = &blend, .layout = layout};
    VkPipeline pipeline;
    CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pipeline_info, NULL, &pipeline));

    // Talos pools. Pool 0 is tested before any slot is used elsewhere; pools
    // 1-2 then take every slot; pool 3 must fall back.
    VkQueryPoolCreateInfo pool_info = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
        .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = 16384};
    VkQueryPool pools[4];
    for (int i = 0; i < 4; i++)
        CHECK(vkCreateQueryPool(dev, &pool_info, NULL, &pools[i]));

    VkCommandPoolCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
    VkCommandPool commands;
    CHECK(vkCreateCommandPool(dev, &ci, NULL, &commands));
    VkCommandBufferAllocateInfo cb_info = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = commands, .commandBufferCount = 1, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY};

    int failed = 0;
    // Pass 0 runs on pool 3 before pools 1-2 exhaust the slots; pass 1 runs
    // after. Query 16383 of pool 3 begins first in pass 1.
    for (int pass = 0; pass < 2; pass++) {
        VkQueryPool pool = pass ? pools[3] : pools[0];
        uint32_t base = pass ? 16380 : 0;
        if (pass) {
            // Take every remaining slot with empty queries.
            VkCommandBuffer cmd;
            CHECK(vkAllocateCommandBuffers(dev, &cb_info, &cmd));
            VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
            CHECK(vkBeginCommandBuffer(cmd, &begin));
            for (int p = 1; p <= 2; p++) {
                vkCmdResetQueryPool(cmd, pools[p], 0, 16384);
                for (uint32_t q = 0; q < 16384; q++) {
                    vkCmdBeginQuery(cmd, pools[p], q, 0);
                    vkCmdEndQuery(cmd, pools[p], q);
                }
            }
            CHECK(vkEndCommandBuffer(cmd));
            VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd};
            CHECK(vkQueueSubmit(graphics, 1, &submit, VK_NULL_HANDLE));
            CHECK(vkQueueWaitIdle(graphics));
        }

        VkCommandBuffer cmd;
        CHECK(vkAllocateCommandBuffers(dev, &cb_info, &cmd));
        VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        CHECK(vkBeginCommandBuffer(cmd, &begin));
        vkCmdResetQueryPool(cmd, pool, base, 3);
        VkImageMemoryBarrier to_attachment = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .image = image,
            .subresourceRange = view_info.subresourceRange};
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                             0, 0, NULL, 0, NULL, 1, &to_attachment);
        VkRenderingAttachmentInfo attachment = {.sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = view, .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE};
        VkRenderingInfo render = {.sType = VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = scissor,
            .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &attachment};
        vkCmdBeginRendering(cmd, &render);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        // In pass 1, query base+2 (16382) begins before base (16380).
        uint32_t order[3] = {2, 0, 1};
        for (int i = 0; i < 3; i++) {
            uint32_t q = order[i];
            vkCmdBeginQuery(cmd, pool, base + q, VK_QUERY_CONTROL_PRECISE_BIT);
            // q0 and q2 cover the target, q1 draws nothing.
            vkCmdDraw(cmd, 3, q == 1 ? 0 : 1, 0, 0);
            vkCmdEndQuery(cmd, pool, base + q);
        }
        vkCmdEndRendering(cmd);
        vkCmdCopyQueryPoolResults(cmd, pool, base, 3, results, 0, 2 * sizeof(uint64_t),
                                  VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT |
                                  VK_QUERY_RESULT_WITH_AVAILABILITY_BIT);
        CHECK(vkEndCommandBuffer(cmd));
        memset(copied, 0xcc, buffer_info.size);
        VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd};
        CHECK(vkQueueSubmit(graphics, 1, &submit, VK_NULL_HANDLE));
        CHECK(vkQueueWaitIdle(graphics));

        uint64_t host[6];
        CHECK(vkGetQueryPoolResults(dev, pool, base, 3, sizeof(host), host, 2 * sizeof(uint64_t),
                                    VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT));
        for (int q = 0; q < 3; q++) {
            printf("pass %d query %u: host %llu (avail %llu), gpu copy %llu (avail %llu)\n", pass, base + q,
                   (unsigned long long)host[2 * q], (unsigned long long)host[2 * q + 1],
                   (unsigned long long)copied[2 * q], (unsigned long long)copied[2 * q + 1]);
            if (host[2 * q] != copied[2 * q] || !host[2 * q + 1] || !copied[2 * q + 1])
                failed = 1;
            // Exact counts while slots are free. Pool 3 queries that began
            // after the slots ran out report non-zero (visible).
            if (!pass && host[2 * q] != (q == 1 ? 0 : SIZE * SIZE))
                failed = 1;
            if (pass && !host[2 * q])
                failed = 1;
        }
    }

    printf("%s\n", failed ? "FAIL" : "PASS");
    vkDeviceWaitIdle(dev);
    vkDestroyCommandPool(dev, commands, NULL);
    for (int i = 0; i < 4; i++)
        vkDestroyQueryPool(dev, pools[i], NULL);
    vkDestroyPipeline(dev, pipeline, NULL);
    vkDestroyPipelineLayout(dev, layout, NULL);
    vkDestroyShaderModule(dev, stages[0].module, NULL);
    vkDestroyShaderModule(dev, stages[1].module, NULL);
    vkDestroyBuffer(dev, results, NULL);
    vkFreeMemory(dev, results_memory, NULL);
    vkDestroyImageView(dev, view, NULL);
    vkDestroyImage(dev, image, NULL);
    vkFreeMemory(dev, image_memory, NULL);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(instance, NULL);
    return failed;
}
