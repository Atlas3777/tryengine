# Окна редактора: докинг в одном окне, без multi-viewport

Статус: **ImGui-докинг включён, multi-viewport выключен.** Редактор живёт в одном SDL-окне,
панели докнутся и ходят вкладками внутри него. Вытаскивание панели на другой монитор
(platform windows) отключено: на Wayland оно невозможно, а на X11 через XWayland работало
криво. Вернуть его — отдельная задача; файл фиксирует, что для этого нужно и на какие грабли
мы уже наступали.

## Что включено сейчас

- `ImGuiPass` выставляет `ImGuiConfigFlags_NavEnableKeyboard | ImGuiConfigFlags_DockingEnable`
  и больше ничего: `ImGuiConfigFlags_ViewportsEnable` не включается, вторых OS-окон нет.
- `DrawEditor` сразу после меню рисует `dockspace(MAIN_DOCK_SPACE)`: у панелей есть dock node,
  их можно тащить друг в друга, вкладки и сплиты работают как обычно.
- Раскладка живёт в `editor/imgui.ini`: `DockId=` у окна и блок `[Docking][Data]` описывают
  дерево. ImGui перезаписывает файл на выходе, поэтому расстановка липкая.
- Панели создаются с `closable = true` и `ImGuiWindowFlags.NoCollapse`, меню **Window**
  прячет и возвращает их. У плавающей панели в заголовке есть кнопка maximize/restore
  (`EditorWindows`), у докнутой её нет: заголовок — вкладка, а прямоугольником владеет dock
  node, и двойной клик по вкладке разворачивает узел сам ImGui.
- `F11` — borderless fullscreen единственного окна.

## Почему multi-viewport выключен

- У SDL3 platform windows возможны только на X11: бэкенд читает глобальную позицию мыши и
  ставит окна по абсолютным координатам, а Wayland не даёт ни того, ни другого.
- Чтобы функция работала на Wayland-сессии, редактор уходил под XWayland
  (`SDL_HINT_VIDEO_DRIVER = x11`), и именно там всё вело себя плохо: двойной клик по заголовку
  сворачивал панель вместо разворота, вытащенное окно не растягивалось, а главное окно не
  закрывалось, пока панели не возвращены в док.
- Докинг внутри одного окна от этого не зависит. Поэтому оставлен он, убран multi-viewport.

## Обслуживающий код multi-viewport, который убран

Всё это существовало только ради platform windows и удалено из кода, а не закомментировано.

| Что было | Зачем | Где было |
| --- | --- | --- |
| `ImGuiConfigFlags_ViewportsEnable` + `ImGuiBackendFlags_PlatformHasViewports` + предупреждение «multi-viewport is unavailable» | панель отдельным OS-окном | `editor/src/render/ImGuiPass.cpp` |
| Обёртка `Platform_CreateWindow` -> `SDL_SetWindowResizable` | SDL3 создаёт borderless platform-окно без `SDL_WINDOW_RESIZABLE`; на X11 из-за size hints окно можно было сузить, но не расширить до клика по нему | `ImGuiPass` |
| `PipelineInfoForViewports.MSAASamples` | у вторичных viewport свои swapchain/pipeline | `ImGuiPass` |
| `EditorRender::RenderPlatformWindows()` (`UpdatePlatformWindows` + `RenderPlatformWindowsDefault`) после основного present | платформенные окна презентуются вне render graph, до следующего `NewFrame` | `editor/src/render/EditorRender.cpp/.hpp` |
| `SDL_HINT_VIDEO_DRIVER = "x11"` в `EditorApp::Init` | ради viewports уводило Wayland-сессию под XWayland | `editor/src/EditorApp.cpp` |
| `InputService(SDL_Window*)` и разбор `SDL_EVENT_WINDOW_CLOSE_REQUESTED` главного окна | SDL3 шлёт `SDL_EVENT_QUIT` только при закрытии **последнего** видимого окна, а каждый viewport — отдельное видимое окно | `engine_source/platform/include/engine/platform/InputService.hpp`, `EditorApp` |
| `SanitizeViewportSize` (скрипт) и `SanitizeViewportExtent` (C++) | свёрнутое платформенное окно отдавало неположительный `GetContentRegionAvail`, отрицательный float заворачивался в ~4e9, и граф падал на выделении `SceneColor` | `SceneViewPort.das`, `EditorRender.cpp` |
| Свой validation-мессенджер (`set_debug_callback`), глушивший `UNASSIGNED-non-acquired-swapchain-image-used` | `ImGui_ImplVulkanH_CreateOrResizeWindow` переводит все изображения нового swapchain'а платформенного окна в `PRESENT_SRC` до acquire (апстрим: ocornut/imgui#9553) | `engine_source/graphics/src/VulkanDevice.cpp` |

`VK_KHR_deferred_host_operations` в `VulkanDevice` к этому отношения не имеет — это требование
`VK_KHR_acceleration_structure`, оно осталось.

## Урок про выключение докинга

`DockingEnable` — не только отрисовка: без него ImGui не создаёт dock node, и при сохранении
`editor/imgui.ini` выбрасывает и `DockId=` у окон, и весь блок `[Docking][Data]`. Раскладка
теряется безвозвратно (окна возвращаются плавающими по координатам, которые им достались).
Если докинг когда-нибудь снова придётся выключить — сначала сохрани копию `editor/imgui.ini`,
иначе раскладку придётся собирать заново.

## Если возвращать multi-viewport

Докинг при этом не трогаем, он ортогонален. Нужны:

1. Включение только когда бэкенд умеет platform windows
   (`ImGuiBackendFlags_PlatformHasViewports`); у SDL3 это X11 и не Wayland. На Wayland
   альтернатива — свои SDL-окна с собственными Vulkan swapchain'ами вне ImGui-бэкенда.
2. `PipelineInfoForViewports.MSAASamples`.
3. `RenderPlatformWindows` после `EndFrameAndPresent` (и до следующего `NewFrame`).
4. Обёртка `Platform_CreateWindow` с `SDL_SetWindowResizable`.
5. SDL3 закрытие окна: пока у приложения больше одного видимого окна, `SDL_EVENT_QUIT`
   приходит только на последнее, поэтому кнопку закрытия главного окна надо ловить через
   `SDL_EVENT_WINDOW_CLOSE_REQUESTED` по его `SDL_WindowID`, иначе редактор не закрывается,
   пока панели не в доке.
6. Зажим размера вьюпорта сцены: свёрнутое/минимизированное вторичное окно отдаёт
   неположительный content region.
7. Если вендоренная копия ImGui всё ещё без фикса #9553, вернётся шум
   `UNASSIGNED-non-acquired-swapchain-image-used`; либо обновить ImGui, либо снова
   фильтровать это сообщение в validation-колбэке.
8. Докинг и viewports вместе: у докнутой панели заголовок — вкладка, поэтому
   `AfterWindowBegin` уже пропускает такие окна (`IsWindowDocked`), а кнопка живёт только у
   плавающих.

## Что не проверено

GUI агентом не запускается, поэтому визуальную раскладку проверяет человек. `editor/imgui.ini`
содержит восстановленную последнюю док-раскладку; если она не совпала с ожидаемой, панели
достаточно расставить один раз — файл сохранит это сам.
