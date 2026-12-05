options gen2
options relaxed_assign = false
// The preview descriptor is a VkDescriptorSet the editor hands out: ImTextureRef(intptr(...)) is
// the only way to pass it, and the imgui layer has no widget for a foreign descriptor
// (same escape as Material.das).
options _allow_imgui_legacy = true

module AssetPreview shared public

//! What a selected asset looks like, one form per kind.
//!
//! A preview is a *result*, not a re-bake: the picture is the imported runtime resource, so a
//! texture shows exactly what the runtime samples (format, mips, size clamp and sampler
//! included), and a font shows the distance-field atlas FontBaker produced for the current
//! settings. With unsaved settings the panel therefore shows the last import — the Import
//! Settings panel says so next to its Save buttons.
//!
//! Kinds without a raster form fall back to their source text (shaders, materials, scenes,
//! prefabs, bundles); a model has no CPU picture and points at the scene view instead.
//!
//! The ImGui descriptors come from the ImGuiPass pool, which keeps only a handful of asset
//! previews (see ImGuiPass::GetAssetTexture), so this draws one asset at a time — never a list
//! of thumbnails.

require TryEditor
require tryengine/core/Profiling
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_id_builtin
require imgui/imgui_drawlist_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require strings
require math

// GetPreviewState(guid) == PREVIEW_FAILED: the import failed, so a null descriptor is not just
// "still loading".
let PREVIEW_FAILED : int = 2

// Source head of the last text preview. Reading it every frame would put the disk on the UI
// path; the key carries the selection serial, so picking the same file again re-reads it.
var private g_text_key : string = ""
var private g_text_head : string = ""

def private IsTextureExt(ext : uint64) : bool {
    if (ext == asset_ext_key(".png") || ext == asset_ext_key(".jpg")) {
        return true
    }
    return ext == asset_ext_key(".jpeg")
}

def private IsFontExt(ext : uint64) : bool {
    return ext == asset_ext_key(".ttf")
}

def private IsModelExt(ext : uint64) : bool {
    if (ext == asset_ext_key(".glb")) {
        return true
    }
    return ext == asset_ext_key(".gltf")
}

def private IsTextExt(ext : uint64) : bool {
    if (ext == asset_ext_key(".slang") || ext == asset_ext_key(".mat") || ext == asset_ext_key(".scene")) {
        return true
    }
    return ext == asset_ext_key(".prefab") || ext == asset_ext_key(".bundle")
}

//! Scales `size` into `box` keeping the aspect ratio. A zero result means "unknown yet".
def public FitPreviewSize(size : float2; box : float2) : float2 {
    if (size.x <= 0.0f || size.y <= 0.0f || box.x <= 0.0f || box.y <= 0.0f) {
        return float2(0.0f, 0.0f)
    }
    let scale = min(box.x / size.x, box.y / size.y)
    return size * scale
}

def private PreviewDescriptor(guid : uint64; is_font : bool) : void? {
    if (is_font) {
        return GetFontPreview(guid)
    }
    return GetTexturePreview(guid)
}

// Checkerboard under the picture: textures have alpha, and without a background a transparent
// area reads as black. Drawn into the window draw list first, so the image lands on top.
def private DrawCheckerboard(var dl : ImDrawList?; origin : float2; size : float2) {
    let cell = 8.0f
    let dark = uint(0xFF232323)
    let light = uint(0xFF2E2E2E)
    let cols = int(ceil(size.x / cell))
    let rows = int(ceil(size.y / cell))
    for (row in range(rows)) {
        for (col in range(cols)) {
            let a = origin + float2(float(col) * cell, float(row) * cell)
            let b = float2(min(a.x + cell, origin.x + size.x), min(a.y + cell, origin.y + size.y))
            dl |> add_rect_filled(a, b, (row + col) % 2 == 0 ? dark : light)
        }
    }
}

def private DrawImagePreview(guid : uint64; is_font : bool; box : float2) {
    var preview : void? = null
    if (guid != 0ul) {
        preview = PreviewDescriptor(guid, is_font)
    }

    if (preview == null) {
        if (guid == 0ul) {
            text_disabled(PREVIEW_NO_IMPORT, (text = "No preview: this file is not imported yet."))
        } elif (GetPreviewState(guid) == PREVIEW_FAILED) {
            text_disabled(PREVIEW_FAILED_TEXT, (text = "No preview: the import failed (see the Log)."))
        } else {
            text_disabled(PREVIEW_LOADING_TEXT, (text = "Loading preview..."))
        }
        return
    }

    let pixels = GetPreviewSize(guid)
    var fit = FitPreviewSize(float2(float(pixels.x), float(pixels.y)), box)
    if (fit.x <= 0.0f || fit.y <= 0.0f) {
        fit = box
    }

    SetCursorPosX(GetCursorPosX() + max(0.0f, (box.x - fit.x) * 0.5f))
    let origin = GetCursorScreenPos()
    with_window_drawlist() $(var dl) {
        DrawCheckerboard(dl, origin, fit)
    }
    image(PREVIEW_IMAGE, ImTextureRef(intptr(preview)), fit)
    with_window_drawlist() $(var dl) {
        dl |> add_rect(origin, origin + fit, uint(0xFF606060))
    }

    if (pixels.x > 0) {
        let caption = is_font ? "atlas {pixels.x} x {pixels.y}" : "imported {pixels.x} x {pixels.y}"
        text_disabled(PREVIEW_CAPTION, (text = caption))
    }
}

def private DrawTextPreview(path : string; serial : uint64; box : float2) {
    let key = "{path}#{serial}"
    if (g_text_key != key) {
        g_text_key = key
        g_text_head = ReadAssetTextHead(path, 2048)
    }
    if (empty(g_text_head)) {
        text_disabled(PREVIEW_NO_TEXT, (text = "No preview: nothing readable at the start of the file."))
    } else {
        child(PREVIEW_TEXT_REGION, (text = "asset_preview_text", size = float2(0.0f, box.y),
                                    child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
            text("{g_text_head}")
        }
    }
}

//! Draws one preview of the selected asset: `box` is the space it may use (the width of the
//! panel, a fixed height). `serial` only busts the source-head cache of text previews.
//!
//! Single-instance on purpose: the image and the text region are widgets with one state each,
//! so one panel draws the preview per frame. A list of thumbnails would also fight the
//! ImGuiPass preview limit.
[profile]
def public DrawAssetPreview(path : string; ext : uint64; guid : uint64; serial : uint64; box : float2) {
    with_id("asset_preview") {
        if (IsTextureExt(ext)) {
            DrawImagePreview(guid, false, box)
        } elif (IsFontExt(ext)) {
            DrawImagePreview(guid, true, box)
        } elif (IsModelExt(ext)) {
            text_disabled(PREVIEW_MODEL, (text = "A model has no raster preview: drop it into the scene view to look at it."))
        } elif (IsTextExt(ext)) {
            DrawTextPreview(path, serial, box)
        } else {
            text_disabled(PREVIEW_NONE, (text = "No preview for this kind of file."))
        }
    }
}
