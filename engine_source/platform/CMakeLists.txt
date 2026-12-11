#engine_source/platform/CMakeLists.txt

file(GLOB_RECURSE SOURCES CONFIGURE_DEPENDS "src/*.cpp")
file(GLOB_RECURSE HEADERS CONFIGURE_DEPENDS "include/engine/platform/*.hpp")

add_library(engine_platform STATIC ${SOURCES} ${HEADERS})
add_library(engine::platform ALIAS engine_platform)

target_include_directories(engine_platform PUBLIC include PRIVATE src)

target_link_libraries(engine_platform PUBLIC
        engine::core
        engine::async
)

# Заголовки платформенного слоя без реализации. Ресурсам нужны примитивы файловой системы
# (engine/platform/Directory.hpp), а окно, ввод и SDL — нет, поэтому interface-цель даёт
# include-путь, не втягивая библиотеку. Сюда же переедет интерфейс асинхронного ввода-вывода,
# когда io_uring уступит место платформенной реализации (Windows — IOCP).
add_library(engine_platform_api INTERFACE)
add_library(engine::platform_api ALIAS engine_platform_api)
target_include_directories(engine_platform_api INTERFACE include)

# Биндинг daslang: ввод (модуль tryInput). В редакторе и игре он регистрируется
# статически из этой же библиотеки, shared-копия нужна внешнему daslang.
tryengine_add_das_module(tryInput_shared tryInput src/Module_Input.cpp engine::core engine::platform)
