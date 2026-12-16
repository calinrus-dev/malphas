/* One coherent BDA allocation, one compute pipeline, no descriptors or WSI. */
#include "vk_sirius.h"
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s returned %d\n", #call, r); exit(2); } } while (0)
extern const size_t scene_bytes;
extern int probe_scene(void *, uint64_t, void (*)(const SdfUpdatePush64GPU *));

static VkQueue queue;
static VkPipeline pipeline;
static VkPipelineLayout layout;
static VkCommandBuffer cmd;

static void dispatch(const SdfUpdatePush64GPU *push) {
    CHECK(vkResetCommandBuffer(cmd, 0));
    CHECK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}));
    vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(*push),push);
    vkCmdDispatch(cmd,4,16,3*push->slice_count);
    VkMemoryBarrier host = {.sType=VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT, .dstAccessMask=VK_ACCESS_HOST_READ_BIT};
    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_HOST_BIT,
                         0,1,&host,0,NULL,0,NULL);
    CHECK(vkEndCommandBuffer(cmd));
    CHECK(vkQueueSubmit(queue,1,&(VkSubmitInfo){.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount=1, .pCommandBuffers=&cmd},VK_NULL_HANDLE));
    CHECK(vkQueueWaitIdle(queue));
}

int main(int argc, char **argv) {
    if (argc != 2) { fprintf(stderr,"usage: %s sdf_clipmap.comp.spv\n",argv[0]); return 2; }
    FILE *f = fopen(argv[1],"rb");
    if (!f) { perror(argv[1]); return 2; }
    fseek(f,0,SEEK_END);
    long len = ftell(f);
    rewind(f);
    if (len <= 0 || len % 4) return 2;
    uint32_t *code = malloc(len);
    if (!code || fread(code,len,1,f) != 1) return 2;
    fclose(f);

    VkInstance instance;
    CHECK(vkCreateInstance(&(VkInstanceCreateInfo){.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo=&(VkApplicationInfo){.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .apiVersion=VK_API_VERSION_1_3}},NULL,&instance));
    VkPhysicalDevice list[16], gpu = NULL;
    uint32_t count = 16, family = 0;
    CHECK(vkEnumeratePhysicalDevices(instance,&count,list));
    for (uint32_t i = 0; i < count; ++i) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(list[i],&props);
        if (props.apiVersion < VK_API_VERSION_1_3 || props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) continue;
        gpu = list[i];
        if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) break;
    }
    if (!gpu) { fputs("No Vulkan 1.3 GPU\n",stderr); return 2; }
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(gpu,&props);
    printf("GPU: %s\n",props.deviceName);
    VkQueueFamilyProperties families[32];
    count = 32;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu,&count,families);
    while (family < count && !(families[family].queueFlags & VK_QUEUE_COMPUTE_BIT)) ++family;
    if (family == count) return 2;

    VkDevice device;
    VkDeviceQueueCreateInfo family_info = {.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex=family, .queueCount=1, .pQueuePriorities=&(float){1}};
    VkPhysicalDeviceVulkan12Features features = {.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        .bufferDeviceAddress=VK_TRUE, .scalarBlockLayout=VK_TRUE};
    CHECK(vkCreateDevice(gpu,&(VkDeviceCreateInfo){.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext=&features, .queueCreateInfoCount=1, .pQueueCreateInfos=&family_info,
        .pEnabledFeatures=&(VkPhysicalDeviceFeatures){.shaderInt64=VK_TRUE}},NULL,&device));
    vkGetDeviceQueue(device,family,0,&queue);

    VkBuffer buffer;
    CHECK(vkCreateBuffer(device,&(VkBufferCreateInfo){.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size=scene_bytes, .usage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT},NULL,&buffer));
    VkMemoryRequirements req;
    VkPhysicalDeviceMemoryProperties mem;
    vkGetBufferMemoryRequirements(device,buffer,&req);
    vkGetPhysicalDeviceMemoryProperties(gpu,&mem);
    uint32_t type = 0, flags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    for (;type < mem.memoryTypeCount; ++type)
        if ((req.memoryTypeBits & (1u<<type)) && (mem.memoryTypes[type].propertyFlags & flags) == flags) break;
    if (type == mem.memoryTypeCount) return 2;
    VkDeviceMemory memory;
    VkMemoryAllocateFlagsInfo addr = {.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO,
        .flags=VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT};
    CHECK(vkAllocateMemory(device,&(VkMemoryAllocateInfo){.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .pNext=&addr, .allocationSize=req.size, .memoryTypeIndex=type},NULL,&memory));
    CHECK(vkBindBufferMemory(device,buffer,memory,0));
    void *mapped;
    CHECK(vkMapMemory(device,memory,0,VK_WHOLE_SIZE,0,&mapped));
    VkDeviceAddress bda = vkGetBufferDeviceAddress(device,&(VkBufferDeviceAddressInfo){
        .sType=VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO, .buffer=buffer});

    VkShaderModule shader;
    CHECK(vkCreateShaderModule(device,&(VkShaderModuleCreateInfo){.sType=VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize=len, .pCode=code},NULL,&shader));
    free(code);
    VkPushConstantRange range = {VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(SdfUpdatePush64GPU)};
    CHECK(vkCreatePipelineLayout(device,&(VkPipelineLayoutCreateInfo){.sType=VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .pushConstantRangeCount=1, .pPushConstantRanges=&range},NULL,&layout));
    CHECK(vkCreateComputePipelines(device,VK_NULL_HANDLE,1,&(VkComputePipelineCreateInfo){
        .sType=VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .layout=layout,
        .stage={.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage=VK_SHADER_STAGE_COMPUTE_BIT,
                .module=shader, .pName="main"}},NULL,&pipeline));
    VkCommandPool pool;
    CHECK(vkCreateCommandPool(device,&(VkCommandPoolCreateInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags=VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, .queueFamilyIndex=family},NULL,&pool));
    CHECK(vkAllocateCommandBuffers(device,&(VkCommandBufferAllocateInfo){.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool=pool, .level=VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount=1},&cmd));
    int rc = probe_scene(mapped,bda,dispatch);
    vkDestroyCommandPool(device,pool,NULL);
    vkDestroyPipeline(device,pipeline,NULL);
    vkDestroyPipelineLayout(device,layout,NULL);
    vkDestroyShaderModule(device,shader,NULL);
    vkUnmapMemory(device,memory);
    vkDestroyBuffer(device,buffer,NULL);
    vkFreeMemory(device,memory,NULL);
    vkDestroyDevice(device,NULL);
    vkDestroyInstance(instance,NULL);
    return rc;
}
