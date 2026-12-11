# engine_source/CMakeLists.txt

include(FetchContent)

add_subdirectory(core)
add_subdirectory(async)
# Платформа — граница ОС, поэтому стоит ниже ресурсов: ресурсы видят её заголовки
# (engine/platform/Directory.hpp) через engine::platform_api.
add_subdirectory(platform)
add_subdirectory(resources)
add_subdirectory(graphics)
add_subdirectory(physics)
