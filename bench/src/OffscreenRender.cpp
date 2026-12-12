#include "bench/OffscreenRender.hpp"

#include "bench/VideoSink.hpp"
#include "engine/core/Assert.hpp"
#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/BlitPass.hpp"
#include "engine/graphics/OpaquePass.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/SkyPass.hpp"
#include "engine/graphics/UiPass.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace trybench {

using namespace tryengine::core;
using namespace tryengine::graphics;

namespace {

constexpr uint32_t kMainScope = 1;

}  // namespace

OffscreenRender::OffscreenRender(RenderGraph& render_graph, FrameSync& frame_sync, OffscreenTarget& target,
                                 VideoSink& video)
    : rg_(render_graph), frame_sync_(frame_sync), target_(target), video_(video) {
    // Проходы те же и в том же порядке, что у `trygame::GameRender`, кроме `PresentPass`.
    // Правка порядка в одном месте без другого развалит композит: `UiPass` обязан быть
    // последним писателем `ForwardColor`, `BlitPass` — читателем.
    rg_.AddNode<OpaquePass>(kMainScope);
    rg_.AddNode<SkyPass>(kMainScope);
    rg_.AddNode<UiPass>(kMainScope, kMainScope);
    rg_.AddNode<BlitPass>(kMainScope);
}

void OffscreenRender::Render(Engine& engine, VulkanDevice& device) {
    const uint32_t frame_index = frame_sync_.GetCurrentFrameIndex();
    FrameContext& frame = frame_sync_.GetCurrentFrame();
    const OffscreenTarget::Slot& slot = target_.At(frame_index);
    VkDevice vk_device = device.GetDevice();

    if (slot.image == VK_NULL_HANDLE)
        return;

    // Своя fence на слот: она и ограничивает очередь кадров (GPU не успел — следующий кадр
    // слота ждёт), и говорит, что буфер выгрузки можно читать.
    {
        TRY_PROFILE_SCOPE("Render.WaitFence");
        TRY_CHECK(vkWaitForFences(vk_device, 1, &frame.in_flight_fence, VK_TRUE, UINT64_MAX) == VK_SUCCESS,
                  "Ошибка vkWaitForFences в бенчмарке");
    }
    if (pending_video_[frame_index]) {
        video_.Write(slot.mapped, target_.FrameBytes());
        pending_video_[frame_index] = false;
    }

    vkResetFences(vk_device, 1, &frame.in_flight_fence);
    vkResetCommandBuffer(frame.command_buffer, 0);

    VkCommandBufferBeginInfo begin_info{};
    begin_info.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    begin_info.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    TRY_CHECK(vkBeginCommandBuffer(frame.command_buffer, &begin_info) == VK_SUCCESS,
              "Не удалось начать запись командного буфера бенчмарка");

    VkCommandBuffer cmd = frame.command_buffer;
    rg_.BeginFrame(frame_index);
    ImportTarget(slot);

    auto& script = engine.Get<ScriptSystem>();
    const VkExtent2D viewport = target_.Extent();
    if (viewport.width != last_viewport_.width || viewport.height != last_viewport_.height) {
        rg_.Invalidate();
        last_viewport_ = viewport;
    }

    auto camera_res =
        script.SimpleReturnUnsafe<"GetGameCamera", CameraData*>(das::float2(viewport.width, viewport.height));
    CameraData cam_data{};
    if (camera_res.has_value() && *camera_res != nullptr)
        cam_data = *(*camera_res);

    rg_.GetCPUBlackboard().Put(kMainScope, RGTag_v<"ViewportSize">, viewport);
    rg_.GetCPUBlackboard().Put(kMainScope, RGTag_v<"Camera">, cam_data);

    {
        TRY_PROFILE_SCOPE("Render.Graph");
        rg_.Collect(engine);
        rg_.Compile();
        rg_.Execute(cmd);
    }

    // Выгрузка идёт только на кадрах замера: прогревочные в клип не попадают, а readback
    // идёт по PCIe и не должен попадать в цифры.
    if (video_.IsOpen() && Profiler::Instance().IsCapturing()) {
        RecordReadback(cmd, slot);
        pending_video_[frame_index] = true;
    }

    TRY_CHECK(vkEndCommandBuffer(cmd) == VK_SUCCESS, "Не удалось завершить запись командного буфера бенчмарка");

    VkCommandBufferSubmitInfo cmd_info{};
    cmd_info.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO;
    cmd_info.commandBuffer = cmd;

    // Ждать нечего: кадр слота уже дождались, а зависимостей между слотами нет. Семафоры
    // нужны только паре acquire/present, которых здесь нет.
    VkSubmitInfo2 submit_info{};
    submit_info.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2;
    submit_info.commandBufferInfoCount = 1;
    submit_info.pCommandBufferInfos = &cmd_info;

    {
        TRY_PROFILE_SCOPE("Render.Submit");
        const VkResult submit_res = vkQueueSubmit2(device.GetGraphicsQueue(), 1, &submit_info, frame.in_flight_fence);
        TRY_CHECK(submit_res == VK_SUCCESS, "Ошибка vkQueueSubmit2 в бенчмарке: {}", static_cast<int>(submit_res));
    }

    frame_sync_.AdvanceFrame();
}

void OffscreenRender::ImportTarget(const OffscreenTarget::Slot& slot) const {
    const VkExtent2D extent = target_.Extent();
    const RGTextureDesc desc{.width = extent.width,
                             .height = extent.height,
                             .layers = 1,
                             .mips = 1,
                             .format = target_.Format(),
                             .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
                             .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                             .debug_name = "BenchOffscreenColor"};

    // Тег `Swapchain` — это «куда композитится кадр»: `BlitPass` пишет в него, не зная, что
    // за образами стоит не swapchain, а своя картинка.
    rg_.ImportExternalTexture(kMainScope, RGTag_v<"Swapchain">, slot.image, slot.view, desc, VK_IMAGE_LAYOUT_UNDEFINED);
}

void OffscreenRender::RecordReadback(const VkCommandBuffer cmd, const OffscreenTarget::Slot& slot) const {
    // `BlitPass` оставил образ в TRANSFER_DST: копия читает его как TRANSFER_SRC.
    VkImageMemoryBarrier2 barrier{};
    barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2;
    barrier.srcStageMask = VK_PIPELINE_STAGE_2_TRANSFER_BIT;
    barrier.srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT;
    barrier.dstStageMask = VK_PIPELINE_STAGE_2_TRANSFER_BIT;
    barrier.dstAccessMask = VK_ACCESS_2_TRANSFER_READ_BIT;
    barrier.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.image = slot.image;
    barrier.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    barrier.subresourceRange.levelCount = 1;
    barrier.subresourceRange.layerCount = 1;

    VkDependencyInfo dependency{};
    dependency.sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO;
    dependency.imageMemoryBarrierCount = 1;
    dependency.pImageMemoryBarriers = &barrier;
    vkCmdPipelineBarrier2(cmd, &dependency);

    VkBufferImageCopy2 region{};
    region.sType = VK_STRUCTURE_TYPE_BUFFER_IMAGE_COPY_2;
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.layerCount = 1;
    region.imageExtent = {target_.Extent().width, target_.Extent().height, 1};

    VkCopyImageToBufferInfo2 copy{};
    copy.sType = VK_STRUCTURE_TYPE_COPY_IMAGE_TO_BUFFER_INFO_2;
    copy.srcImage = slot.image;
    copy.srcImageLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    copy.dstBuffer = slot.readback;
    copy.regionCount = 1;
    copy.pRegions = &region;
    vkCmdCopyImageToBuffer2(cmd, &copy);
}

}  // namespace trybench
