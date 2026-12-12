file(GLOB_RECURSE SOURCES CONFIGURE_DEPENDS "src/*.cpp")
file(GLOB_RECURSE HEADERS CONFIGURE_DEPENDS "include/*.hpp")

add_executable(bench ${SOURCES} ${HEADERS}
        # Рендер-путь у бенчмарка тот же, что у игры: тот же порядок проходов, та же
        # камера из скрипта. Копия разошлась бы с игрой на первой правке кадра, поэтому
        # цель собирает исходник game_client, а не его дубликат.
        ../game_client/src/GameRender.cpp)

set_target_properties(bench PROPERTIES
        BUILD_RPATH   "$ORIGIN/lib;$ORIGIN"
        INSTALL_RPATH "$ORIGIN/lib;$ORIGIN"
        BUILD_WITH_INSTALL_RPATH ON
)

target_include_directories(bench PRIVATE include ../game_client/include)

target_link_libraries(bench PRIVATE
        engine::core
        engine::resources
        engine::async
        engine::graphics
        engine::physics
)
