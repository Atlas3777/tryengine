#include "engine/graphics/RenderFeatures.hpp"

#include "engine/core/Log.hpp"
#include "engine/graphics/Dlss.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace tryengine::graphics {

namespace {

//! MSAA-таргет обязан совпадать по числу сэмплов с depth-таргетом, поэтому потолок — это
//! пересечение возможностей цвета и глубины, а не максимум каждого по отдельности.
uint32_t MaxCommonSampleCount(const VkPhysicalDeviceLimits& limits) {
    const VkSampleCountFlags common = limits.framebufferColorSampleCounts & limits.framebufferDepthSampleCounts;
    for (uint32_t samples = 16; samples > 1; samples /= 2)
        if ((common & static_cast<VkSampleCountFlags>(samples)) != 0)
            return samples;
    return 1;
}

}  // namespace

RenderFeatures ProbeRenderFeatures(VulkanDevice& device, Dlss& dlss) {
    VkPhysicalDeviceProperties properties{};
    vkGetPhysicalDeviceProperties(device.GetPhysicalDevice(), &properties);

    RenderFeatures features{};
    features.max_samples = MaxCommonSampleCount(properties.limits);
    features.ray_tracing = device.SupportsRayTracing();
    features.dlss = dlss.Available();
    if (!features.dlss)
        features.dlss_reason = dlss.UnavailableReason();

    // Одна строка в журнале на старте: по ней видно и что включилось, и чего не хватило.
    LogInfo(LogCategory::Graphics, "Render features: msaa<={}, ray_tracing={}, dlss={}", features.max_samples,
            features.ray_tracing ? "yes" : "no", features.dlss ? "yes" : "no");
    if (!features.dlss)
        LogInfo(LogCategory::Graphics, "Render features: dlss unavailable: {}", features.dlss_reason.c_str());
    return features;
}

}  // namespace tryengine::graphics
