#include "engine/graphics/VulkanSwapchain.hpp"

#include <EASTL/algorithm.h>
#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>
#include <cstdlib>

#include "engine/core/Assert.hpp"
#include "engine/core/Log.hpp"

namespace {

const char* PresentModeName(const VkPresentModeKHR mode) {
    switch (mode) {
        case VK_PRESENT_MODE_IMMEDIATE_KHR:
            return "immediate";
        case VK_PRESENT_MODE_MAILBOX_KHR:
            return "mailbox";
        case VK_PRESENT_MODE_FIFO_KHR:
            return "fifo";
        case VK_PRESENT_MODE_FIFO_RELAXED_KHR:
            return "fifo_relaxed";
        default:
            return "other";
    }
}

//! Режим из `TRY_PRESENT_MODE` (`immediate`/`mailbox`/`fifo`): прогон должен уметь
//! проверить, что поверхность реально предлагает, не пересобирая движок.
bool PresentModeFromEnv(VkPresentModeKHR& out) {
    const char* text = std::getenv("TRY_PRESENT_MODE");
    if (text == nullptr || *text == '\0')
        return false;

    const eastl::string_view name{text};
    if (name == "immediate")
        out = VK_PRESENT_MODE_IMMEDIATE_KHR;
    else if (name == "mailbox")
        out = VK_PRESENT_MODE_MAILBOX_KHR;
    else if (name == "fifo")
        out = VK_PRESENT_MODE_FIFO_KHR;
    else {
        LogWarn("TRY_PRESENT_MODE={} is not a known mode; ignored", text);
        return false;
    }
    return true;
}

//! Режим презентации под флаг vsync.
//!
//! FIFO — единственный режим, который обязан поддерживать любой драйвер: он ждёт vblank.
//! MAILBOX тоже привязан к vblank (просто не копит очередь), поэтому «выключить vsync»
//! означает именно IMMEDIATE: кадр презентуется сразу, fps упирается в GPU, а не в
//! частоту монитора. Профилировать имеет смысл только так.
//!
//! Выбранный режим пишется в лог: когда кадр стоит ровно 1/120 с, единственный способ
//! отличить «GPU успел» от «композитор не отдал образ» — знать, что драйвер получил.
VkPresentModeKHR ChoosePresentMode(const VkPhysicalDevice physical_device, const VkSurfaceKHR surface,
                                   const bool vsync) {
    if (vsync) {
        LogInfo("Vulkan present mode: fifo (vsync on)");
        return VK_PRESENT_MODE_FIFO_KHR;
    }

    uint32_t count = 0;
    vkGetPhysicalDeviceSurfacePresentModesKHR(physical_device, surface, &count, nullptr);
    if (count == 0) {
        LogWarn("Vulkan present modes: none reported; falling back to fifo");
        return VK_PRESENT_MODE_FIFO_KHR;
    }

    eastl::vector<VkPresentModeKHR> modes(count);
    vkGetPhysicalDeviceSurfacePresentModesKHR(physical_device, surface, &count, modes.data());

    eastl::string supported;
    for (const VkPresentModeKHR mode : modes) {
        if (!supported.empty())
            supported += " ";
        supported += PresentModeName(mode);
    }
    LogInfo("Vulkan present modes: {} (requested after vsync off)", supported.c_str());

    const auto has = [&modes](const VkPresentModeKHR mode) {
        return eastl::find(modes.begin(), modes.end(), mode) != modes.end();
    };

    VkPresentModeKHR chosen = VK_PRESENT_MODE_FIFO_KHR;
    if (has(VK_PRESENT_MODE_IMMEDIATE_KHR))
        chosen = VK_PRESENT_MODE_IMMEDIATE_KHR;
    else if (has(VK_PRESENT_MODE_MAILBOX_KHR))
        chosen = VK_PRESENT_MODE_MAILBOX_KHR;

    VkPresentModeKHR override_mode{};
    if (PresentModeFromEnv(override_mode)) {
        if (has(override_mode)) {
            chosen = override_mode;
        } else {
            LogWarn("TRY_PRESENT_MODE={} is not offered by the surface; keeping {}", PresentModeName(override_mode),
                    PresentModeName(chosen));
        }
    }

    if (chosen == VK_PRESENT_MODE_FIFO_KHR)
        LogWarn("Vulkan present mode: fifo — the frame is vblank-locked, fps reports the monitor, not the GPU");
    else
        LogInfo("Vulkan present mode: {}", PresentModeName(chosen));
    return chosen;
}

}  // namespace

namespace tryengine::graphics {

VulkanSwapchain::VulkanSwapchain(VulkanDevice& device, const uint32_t width, const uint32_t height, const bool vsync)
    : device_(device) {
    Build(width, height, vsync);
}

VulkanSwapchain::~VulkanSwapchain() {
    vkDeviceWaitIdle(device_.GetDevice());
    Cleanup();
}

void VulkanSwapchain::Recreate(const uint32_t width, const uint32_t height, const bool vsync) {
    vkDeviceWaitIdle(device_.GetDevice());
    Cleanup();
    Build(width, height, vsync);
}

void VulkanSwapchain::Build(const uint32_t width, const uint32_t height, const bool vsync) {
    vsync_ = vsync;
    vkb::SwapchainBuilder builder{device_.GetPhysicalDevice(), device_.GetDevice(), device_.GetSurface()};

    auto ret =
        builder.set_desired_extent(width, height)
            .set_desired_format({VK_FORMAT_B8G8R8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR})
            .set_desired_present_mode(ChoosePresentMode(device_.GetPhysicalDevice(), device_.GetSurface(), vsync))
            .add_image_usage_flags(VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT)
            .build();

    TRY_CHECK(ret.has_value(), "Не удалось создать Swapchain: {}", ret.error().message());

    vkb::Swapchain vkb_swapchain = ret.value();
    swapchain_ = vkb_swapchain.swapchain;
    image_format_ = vkb_swapchain.image_format;
    extent_ = vkb_swapchain.extent;

    auto images_ret = vkb_swapchain.get_images();
    TRY_CHECK(images_ret.has_value(), "Не удалось получить изображения Swapchain");

    const auto& std_images = images_ret.value();
    images_.assign(std_images.data(), std_images.data() + std_images.size());

    auto views_ret = vkb_swapchain.get_image_views();
    TRY_CHECK(views_ret.has_value(), "Не удалось получить ImageView Swapchain");

    const auto& std_views = views_ret.value();
    image_views_.assign(std_views.data(), std_views.data() + std_views.size());

    // NEW: по семафору на каждую картинку swapchain (не на кадр в полёте)
    VkSemaphoreCreateInfo sem_info{};
    sem_info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;

    render_finished_semaphores_.resize(images_.size(), VK_NULL_HANDLE);
    for (auto& sem : render_finished_semaphores_) {
        TRY_CHECK(vkCreateSemaphore(device_.GetDevice(), &sem_info, nullptr, &sem) == VK_SUCCESS,
                  "Не удалось создать render_finished семафор для swapchain");
    }
}

void VulkanSwapchain::Cleanup() {
    VkDevice dev = device_.GetDevice();

    for (auto sem : render_finished_semaphores_)
        if (sem)
            vkDestroySemaphore(dev, sem, nullptr);
    render_finished_semaphores_.clear();

    for (auto view : image_views_)
        vkDestroyImageView(dev, view, nullptr);
    image_views_.clear();
    images_.clear();

    if (swapchain_) {
        vkDestroySwapchainKHR(dev, swapchain_, nullptr);
        swapchain_ = VK_NULL_HANDLE;
    }
}

}  // namespace tryengine::graphics