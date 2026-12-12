#include "engine/graphics/Dlss.hpp"

#include <cstdio>

#include "engine/core/Log.hpp"
#include "engine/graphics/VulkanDevice.hpp"

#ifdef TRY_HAVE_DLSS
#include <nvsdk_ngx.h>
#include <nvsdk_ngx_helpers.h>
#include <nvsdk_ngx_helpers_vk.h>
#endif

namespace tryengine::graphics {

namespace {

//! GUID проекта для NGX. Для `NVSDK_NGX_ENGINE_TYPE_CUSTOM` нужен свой
//! идентификатор, и NGX проверяет его форму: строка вида `tryengine` отвергается с
//! `FAIL_InvalidParameter` (0xBAD00005). Значение постоянное — по нему драйвер кеширует
//! профиль приложения.
constexpr const char* kNgxProjectId = "7a1c2f4e-6b3d-4f8a-9c21-3e5d7b9a0c14";

//! Каталог, где NGX держит журналы и откуда берёт модель. Это каталог исполняемого файла:
//! рядом с ним сборка кладёт `libnvidia-ngx-dlss.so.*`.
//!
//! Возвращается широкой строкой, потому что таков интерфейс NGX. Конверсия побайтовая:
//! NGX на Linux и так не разбирает нелатинские пути, и притворяться, что мы решаем эту
//! задачу, не стоит.
const wchar_t* ExecutableDirWide() {
    static wchar_t path[512] = {};
    if (path[0] != L'\0')
        return path;

    size_t length = 0;
    if (const char* base = SDL_GetBasePath()) {
        length = eastl::CharStrlen(base);
        // Разделитель в конце NGX не нужен, а лишний не мешает только на вид.
        if (length > 0 && base[length - 1] == '/')
            --length;
        if (length > 511)
            length = 511;
        for (size_t i = 0; i < length; ++i)
            path[i] = static_cast<wchar_t>(static_cast<unsigned char>(base[i]));
        // SDL_GetBasePath отдаёт свой закешированный буфер, а не копию: его освобождает
        // SDL_QuitFilesystem, и SDL_free здесь — второе освобождение того же чанка. glibc
        // замечает это на первом же free после него: double free или порча кучи на выходе.
    }
    if (length == 0) {
        path[0] = L'.';
        length = 1;
    }
    path[length] = L'\0';
    return path;
}

#ifdef TRY_HAVE_DLSS
//! Описание фичи для запросов NGX: те же значения, что уходят в Init, — иначе ответ про
//! требования и ответ про доступность относятся к разным приложениям.
NVSDK_NGX_FeatureDiscoveryInfo MakeDiscoveryInfo(const NVSDK_NGX_FeatureCommonInfo* info) {
    NVSDK_NGX_FeatureDiscoveryInfo discovery{};
    discovery.SDKVersion = NVSDK_NGX_Version_API;
    discovery.FeatureID = NVSDK_NGX_Feature_SuperSampling;
    discovery.Identifier.IdentifierType = NVSDK_NGX_Application_Identifier_Type_Project_Id;
    discovery.Identifier.v.ProjectDesc.ProjectId = kNgxProjectId;
    discovery.Identifier.v.ProjectDesc.EngineType = NVSDK_NGX_ENGINE_TYPE_CUSTOM;
    discovery.Identifier.v.ProjectDesc.EngineVersion = "0.1.0";
    discovery.ApplicationDataPath = ExecutableDirWide();
    discovery.FeatureInfo = info;
    return discovery;
}

//! `eastl::string::sprintf` тянет EAStdC, которого в сборке нет, поэтому форматирование
//! идёт через обычный `snprintf` в стековый буфер.
void FormatReason(eastl::string& out, const char* format, unsigned value) {
    char buffer[128];
    snprintf(buffer, sizeof(buffer), format, value);
    out = buffer;
}

//! Режим качества в нумерации NGX. Порядок перечисления у него свой (MaxPerf идёт первым),
//! поэтому совпадением значений обойтись нельзя. DLAA — тот же путь с нулевым апскейлом:
//! NGX получает InWidth == InTargetWidth и не растягивает кадр, а только сглаживает его.
NVSDK_NGX_PerfQuality_Value PerfQuality(UpscaleQuality quality) {
    switch (quality) {
        case UpscaleQuality::Quality:
            return NVSDK_NGX_PerfQuality_Value_MaxQuality;
        case UpscaleQuality::Balanced:
            return NVSDK_NGX_PerfQuality_Value_Balanced;
        case UpscaleQuality::Performance:
            return NVSDK_NGX_PerfQuality_Value_MaxPerf;
        case UpscaleQuality::UltraPerformance:
            return NVSDK_NGX_PerfQuality_Value_UltraPerformance;
        case UpscaleQuality::Dlaa:
            return NVSDK_NGX_PerfQuality_Value_DLAA;
    }
    return NVSDK_NGX_PerfQuality_Value_MaxQuality;
}

//! Пресет модели в нумерации NGX. Имя модели пишется в журнал вместе с созданием фичи:
//! от него вдвое меняется и цена кадра, и вид картинки, а по коду этого не видно.
NVSDK_NGX_DLSS_Hint_Render_Preset RenderPreset(UpscalePreset preset) {
    switch (preset) {
        case UpscalePreset::Default:
            return NVSDK_NGX_DLSS_Hint_Render_Preset_Default;
        case UpscalePreset::TransformerK:
            return NVSDK_NGX_DLSS_Hint_Render_Preset_K;
        case UpscalePreset::TransformerJ:
            return NVSDK_NGX_DLSS_Hint_Render_Preset_J;
        case UpscalePreset::TransformerM:
            return NVSDK_NGX_DLSS_Hint_Render_Preset_M;
        case UpscalePreset::Convolutional:
            return NVSDK_NGX_DLSS_Hint_Render_Preset_E;
    }
    return NVSDK_NGX_DLSS_Hint_Render_Preset_Default;
}

//! Имя пресета для журнала: `Default` — это ответ NGX, а не фиксированная модель.
const char* PresetName(UpscalePreset preset) {
    switch (preset) {
        case UpscalePreset::Default:
            return "default";
        case UpscalePreset::TransformerK:
            return "transformer (K)";
        case UpscalePreset::TransformerJ:
            return "transformer (J)";
        case UpscalePreset::TransformerM:
            return "transformer (M)";
        case UpscalePreset::Convolutional:
            return "convolutional (E)";
    }
    return "default";
}

//! Пресет задаётся до создания фичи и лежит в общих параметрах NGX ключом того режима
//! качества, с которым фича создаётся: одного ключа на все режимы в SDK нет. У DLAA ключ
//! свой — это отдельный режим, а не «Quality без апскейла».
void SetRenderPreset(NVSDK_NGX_Parameter* params, UpscaleQuality quality, UpscalePreset preset) {
    const char* key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Quality;
    switch (quality) {
        case UpscaleQuality::Quality:
            key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Quality;
            break;
        case UpscaleQuality::Balanced:
            key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Balanced;
            break;
        case UpscaleQuality::Performance:
            key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Performance;
            break;
        case UpscaleQuality::UltraPerformance:
            key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_UltraPerformance;
            break;
        case UpscaleQuality::Dlaa:
            key = NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_DLAA;
            break;
    }
    NVSDK_NGX_Parameter_SetI(params, key, static_cast<int>(RenderPreset(preset)));
}
#endif

#ifdef TRY_HAVE_DLSS
//! Строки NGX идут в журнал движка. Без этого причина «SuperResolution недоступен» лежит в
//! чужом файле рядом с бинарником, а в `logs/engine-*.log` видно только факт.
void NVSDK_CONV NgxLogCallback(const char* message, NVSDK_NGX_Logging_Level, NVSDK_NGX_Feature) {
    LogInfo(LogCategory::Graphics, "NGX: {}", message);
}
#endif

}  // namespace

DlssExtensions QueryDlssExtensions(VkInstance instance, VkPhysicalDevice physical_device) {
    DlssExtensions extensions;
#ifdef TRY_HAVE_DLSS
    const wchar_t* exe_dir = ExecutableDirWide();
    const wchar_t* paths[] = {exe_dir};
    NVSDK_NGX_FeatureCommonInfo info{};
    info.PathListInfo.Path = paths;
    info.PathListInfo.Length = 1;
    const NVSDK_NGX_FeatureDiscoveryInfo discovery = MakeDiscoveryInfo(&info);

    uint32_t instance_count = 0;
    VkExtensionProperties* instance_props = nullptr;
    if (NVSDK_NGX_VULKAN_GetFeatureInstanceExtensionRequirements(&discovery, &instance_count, &instance_props) ==
        NVSDK_NGX_Result_Success) {
        for (uint32_t i = 0; i < instance_count; ++i)
            extensions.instance.push_back(instance_props[i].extensionName);
    }

    uint32_t device_count = 0;
    VkExtensionProperties* device_props = nullptr;
    if (NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements(instance, physical_device, &discovery, &device_count,
                                                               &device_props) == NVSDK_NGX_Result_Success) {
        for (uint32_t i = 0; i < device_count; ++i)
            extensions.device.push_back(device_props[i].extensionName);
    }
#else
    (void) instance;
    (void) physical_device;
#endif
    return extensions;
}

Dlss::Dlss(VulkanDevice& device) : device_(device.GetDevice()) {
#ifdef TRY_HAVE_DLSS
    const wchar_t* exe_dir = ExecutableDirWide();
    const wchar_t* paths[] = {exe_dir};
    NVSDK_NGX_FeatureCommonInfo info{};
    info.PathListInfo.Path = paths;
    info.PathListInfo.Length = 1;
    info.LoggingInfo.LoggingCallback = &NgxLogCallback;

    NVSDK_NGX_Result result = NVSDK_NGX_VULKAN_Init_with_ProjectID(
        kNgxProjectId, NVSDK_NGX_ENGINE_TYPE_CUSTOM, "0.1.0", exe_dir, device.GetInstance(), device.GetPhysicalDevice(),
        device.GetDevice(), vkGetInstanceProcAddr, vkGetDeviceProcAddr, &info);
    if (result != NVSDK_NGX_Result_Success) {
        FormatReason(reason_, "NGX init failed (0x%08x)", static_cast<unsigned>(result));
        LogWarn(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        return;
    }
    ngx_initialised_ = true;

    // Официальный способ узнать причину: NGX сравнивает драйвер и адаптер с требованиями
    // фичи и отдаёт битовую маску. Ноль — «поддерживается»; 2 — старый драйвер, 4 — адаптер.
    const NVSDK_NGX_FeatureDiscoveryInfo discovery = MakeDiscoveryInfo(&info);

    NVSDK_NGX_FeatureRequirement requirement{};
    unsigned support_mask = 0;
    if (NVSDK_NGX_VULKAN_GetFeatureRequirements(device.GetInstance(), device.GetPhysicalDevice(), &discovery,
                                                &requirement) == NVSDK_NGX_Result_Success) {
        support_mask = static_cast<unsigned>(requirement.FeatureSupported);
        LogInfo(LogCategory::Graphics, "DLSS: NGX feature check: support={:#x} min_hw={:#x} min_os={}", support_mask,
                requirement.MinHWArchitecture, requirement.MinOSVersion);
    }

    NVSDK_NGX_Parameter* params = nullptr;
    result = NVSDK_NGX_VULKAN_GetCapabilityParameters(&params);
    if (result != NVSDK_NGX_Result_Success || params == nullptr) {
        FormatReason(reason_, "NGX capability parameters failed (0x%08x)", static_cast<unsigned>(result));
        LogWarn(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        return;
    }
    // Тот же объект создаёт фичу: по документации `GetCapabilityParameters` возвращает
    // параметры, которые нужно переиспользовать, а не заводить вторые.
    params_ = params;

    // Драйвер сам решает, умеет ли эта карта и этот драйвер Super Resolution: на чужой
    // карте NGX инициализируется, но ответ будет отрицательным — ровно тот случай, ради
    // которого реестр возможностей и существует.
    int needs_updated_driver = 0;
    NVSDK_NGX_Parameter_GetI(params, NVSDK_NGX_Parameter_SuperSampling_NeedsUpdatedDriver, &needs_updated_driver);
    int super_sampling_available = 0;
    result = NVSDK_NGX_Parameter_GetI(params, NVSDK_NGX_Parameter_SuperSampling_Available, &super_sampling_available);
    if (needs_updated_driver != 0) {
        reason_ = "NGX needs a newer NVIDIA driver";
        LogInfo(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        return;
    }
    if (result != NVSDK_NGX_Result_Success || super_sampling_available == 0) {
        FormatReason(reason_, "NGX reports Super Resolution unsupported (0x%08x)", support_mask);
        LogInfo(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        return;
    }

    available_ = true;
#else
    reason_ = "engine was built without the DLSS SDK (TRY_DLSS=OFF)";
#endif
}

Dlss::~Dlss() {
#ifdef TRY_HAVE_DLSS
    // Фичи держат память NGX и должны уйти раньше сессии.
    ReleaseFeatures();
    // Выключаем только свою сессию: NGX держит состояние на устройство, и чужая сессия
    // (второе окно, второй рендер) к этому моменту может быть ещё нужна.
    if (ngx_initialised_)
        NVSDK_NGX_VULKAN_Shutdown1(device_);
#endif
}

bool Dlss::EnsureFeature(const uint32_t slot, VkCommandBuffer cmd, const Dlss::Frame& frame) {
#ifdef TRY_HAVE_DLSS
    if (features_.size() <= slot)
        features_.resize(slot + 1);
    Feature& feature = features_[slot];
    if (feature.handle != nullptr && feature.render.width == frame.render.width &&
        feature.render.height == frame.render.height && feature.target.width == frame.target.width &&
        feature.target.height == frame.target.height && feature.quality == frame.quality &&
        feature.preset == frame.preset)
        return true;

    ReleaseFeature(feature);

    SetRenderPreset(static_cast<NVSDK_NGX_Parameter*>(params_), frame.quality, frame.preset);
    NVSDK_NGX_DLSS_Create_Params create{};
    create.Feature.InWidth = frame.render.width;
    create.Feature.InHeight = frame.render.height;
    create.Feature.InTargetWidth = frame.target.width;
    create.Feature.InTargetHeight = frame.target.height;
    create.Feature.InPerfQualityValue = PerfQuality(frame.quality);
    // Векторы движения нарисованы в разрешении рендера, а не в целевом: без этого флага NGX
    // читает их как векторы целевого разрешения и промахивается на всю разницу.
    // Джиттер из них не вычтен (шейдер считает их по проекции без сдвига), поэтому
    // MVJittered не ставим: NGX снимает сдвиг сам, по значению из Evaluate.
    create.InFeatureCreateFlags = NVSDK_NGX_DLSS_Feature_Flags_MVLowRes;

    NVSDK_NGX_Result result =
        NGX_VULKAN_CREATE_DLSS_EXT1(device_, cmd, 1, 1, reinterpret_cast<NVSDK_NGX_Handle**>(&feature.handle),
                                    static_cast<NVSDK_NGX_Parameter*>(params_), &create);
    if (NVSDK_NGX_FAILED(result)) {
        FormatReason(reason_, "NGX could not create the Super Resolution feature (0x%08x)",
                     static_cast<unsigned>(result));
        LogWarn(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        ReleaseFeature(feature);
        return false;
    }

    feature.render = frame.render;
    feature.target = frame.target;
    feature.quality = frame.quality;
    feature.preset = frame.preset;
    feature.reset = true;
    LogInfo(LogCategory::Graphics, "DLSS[{}]: {}x{} -> {}x{}, preset {}", slot, frame.render.width, frame.render.height,
            frame.target.width, frame.target.height, PresetName(frame.preset));
    return true;
#else
    (void) slot;
    (void) cmd;
    (void) frame;
    return false;
#endif
}

void Dlss::ReleaseFeature(Feature& feature) {
#ifdef TRY_HAVE_DLSS
    if (feature.handle != nullptr) {
        NVSDK_NGX_VULKAN_ReleaseFeature(static_cast<NVSDK_NGX_Handle*>(feature.handle));
        feature.handle = nullptr;
    }
#endif
    feature = Feature{};
}

void Dlss::ReleaseFeatures() {
#ifdef TRY_HAVE_DLSS
    for (Feature& feature : features_)
        ReleaseFeature(feature);
    features_.clear();
#endif
}

bool Dlss::Evaluate(const uint32_t slot, VkCommandBuffer cmd, const Dlss::Frame& frame) {
#ifdef TRY_HAVE_DLSS
    if (!available_ || params_ == nullptr)
        return false;
    if (frame.color_image == VK_NULL_HANDLE || frame.output_image == VK_NULL_HANDLE ||
        frame.depth_image == VK_NULL_HANDLE || frame.motion_image == VK_NULL_HANDLE)
        return false;
    if (!EnsureFeature(slot, cmd, frame))
        return false;
    Feature& feature = features_[slot];

    const auto make_resource = [](VkImage image, VkImageView view, VkFormat format, VkExtent2D extent,
                                  bool read_write) {
        VkImageSubresourceRange range{};
        range.aspectMask = (format == VK_FORMAT_D32_SFLOAT || format == VK_FORMAT_D32_SFLOAT_S8_UINT ||
                            format == VK_FORMAT_D24_UNORM_S8_UINT)
                               ? VK_IMAGE_ASPECT_DEPTH_BIT
                               : VK_IMAGE_ASPECT_COLOR_BIT;
        range.levelCount = VK_REMAINING_MIP_LEVELS;
        range.layerCount = VK_REMAINING_ARRAY_LAYERS;
        return NVSDK_NGX_Create_ImageView_Resource_VK(view, image, range, format, extent.width, extent.height,
                                                      read_write);
    };

    NVSDK_NGX_Resource_VK color =
        make_resource(frame.color_image, frame.color_view, frame.color_format, frame.render, false);
    NVSDK_NGX_Resource_VK depth =
        make_resource(frame.depth_image, frame.depth_view, frame.depth_format, frame.render, false);
    NVSDK_NGX_Resource_VK motion =
        make_resource(frame.motion_image, frame.motion_view, frame.motion_format, frame.render, false);
    NVSDK_NGX_Resource_VK output =
        make_resource(frame.output_image, frame.output_view, frame.color_format, frame.target, true);

    NVSDK_NGX_VK_DLSS_Eval_Params eval{};
    eval.Feature.pInColor = &color;
    eval.Feature.pInOutput = &output;
    eval.pInDepth = &depth;
    eval.pInMotionVectors = &motion;
    eval.InJitterOffsetX = frame.jitter_x;
    eval.InJitterOffsetY = frame.jitter_y;
    eval.InRenderSubrectDimensions = {frame.render.width, frame.render.height};
    eval.InReset = feature.reset ? 1 : 0;
    // Шейдер пишет векторы в NDC (`prev - cur`), NGX читает их в пикселях рендера. Половина
    // размера на ось — и есть этот пересчёт; знак по Y не меняется, потому что у Vulkan и у
    // пиксельных координат ось Y смотрит вниз в одну сторону.
    eval.InMVScaleX = 0.5f * static_cast<float>(frame.render.width);
    eval.InMVScaleY = 0.5f * static_cast<float>(frame.render.height);

    const NVSDK_NGX_Result result = NGX_VULKAN_EVALUATE_DLSS_EXT(cmd, static_cast<NVSDK_NGX_Handle*>(feature.handle),
                                                                 static_cast<NVSDK_NGX_Parameter*>(params_), &eval);
    if (NVSDK_NGX_FAILED(result)) {
        FormatReason(reason_, "NGX Evaluate failed (0x%08x)", static_cast<unsigned>(result));
        LogWarn(LogCategory::Graphics, "DLSS: {}", reason_.c_str());
        return false;
    }
    feature.reset = false;
    return true;
#else
    (void) slot;
    (void) cmd;
    (void) frame;
    return false;
#endif
}

}  // namespace tryengine::graphics
