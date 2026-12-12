cmake_minimum_required(VERSION 3.31)
project(tryengine)
set(CMAKE_POLICY_VERSION_MINIMUM 3.5)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE RelWithDebInfo CACHE STRING "Choose the type of build" FORCE)
endif()

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
cmake_policy(SET CMP0168 NEW)

set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin")

# Общий кэш исходников для всех профилей
if(NOT DEFINED CPM_SOURCE_CACHE AND DEFINED ENV{CPM_SOURCE_CACHE})
    set(CPM_SOURCE_CACHE "$ENV{CPM_SOURCE_CACHE}")
endif()
set(CPM_SOURCE_CACHE "${CMAKE_SOURCE_DIR}/3rdparty" CACHE PATH "Shared third-party sources")
include(cmake/get_cpm.cmake)
include(cmake/DasModule.cmake)

# DLSS (NVIDIA NGX) — необязательная фича рендера и единственная внешняя зависимость,
# которой нет в CPM: SDK лежит в своём репозитории (см. cmake/DlssSdk.cmake). Вне Linux
# x86_64 DLSS не существует, а без сети файлы не скачать, поэтому сборка без него — это
# штатный режим: движок видит RenderFeatures::dlss = false и меню не предлагает функцию.
option(TRY_DLSS "Fetch the NVIDIA DLSS (NGX) SDK and build the DLSS upscaler" ON)
if(TRY_DLSS AND CMAKE_SYSTEM_NAME STREQUAL "Linux" AND CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64")
    include(cmake/DlssSdk.cmake)
elseif(TRY_DLSS)
    message(STATUS "DLSS: disabled, only Linux x86_64 is supported")
endif()

# Кеш
find_program(CCACHE_PROGRAM ccache)
if(CCACHE_PROGRAM)
    set(CMAKE_CXX_COMPILER_LAUNCHER "${CCACHE_PROGRAM}")
    set(CMAKE_C_COMPILER_LAUNCHER "${CCACHE_PROGRAM}")
endif()

# Линковщик
if(UNIX)
    find_program(MOLD_EXECUTABLE mold)
    if(MOLD_EXECUTABLE)
        add_link_options("-fuse-ld=mold")
    endif()
endif()

# Для helix
set(SRC_LINK "${CMAKE_SOURCE_DIR}/compile_commands.json")
set(BIN_FILE "${CMAKE_BINARY_DIR}/compile_commands.json")
if(UNIX)
    execute_process(COMMAND ${CMAKE_COMMAND} -E rm -f "${SRC_LINK}")
    execute_process(COMMAND ${CMAKE_COMMAND} -E create_symlink "${BIN_FILE}" "${SRC_LINK}")
endif()

if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang" AND USE_ASAN)
    message(STATUS "ASAN IS ENABLED")
    set(ASAN_FLAGS "-fsanitize=address" "-fno-omit-frame-pointer" "-fsanitize=undefined")
    add_compile_options(${ASAN_FLAGS})
    add_link_options(${ASAN_FLAGS})
endif()

if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    add_compile_options("-fno-rtti" "-fno-exceptions")
    message(STATUS "RTTI and Exceptions are DISABLED (-fno-rtti, -fno-exceptions)")
elseif(MSVC)
    add_compile_options("/GR-" "/EHs-" "/EHc-")
    add_compile_definitions(_HAS_EXCEPTIONS=0)
    message(STATUS "RTTI and Exceptions are DISABLED (/GR-, /EHs-, /EHc-, _HAS_EXCEPTIONS=0)")
endif()

add_subdirectory(engine_source)
add_subdirectory(editor)
add_subdirectory(game_client)
add_subdirectory(bench)

# Все shared-биндинги daslang разом: cmake --build <dir> --target das_modules
tryengine_add_das_module_all()