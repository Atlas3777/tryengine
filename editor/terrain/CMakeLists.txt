# Редакторский слой террейна: кисть, история штриха и сохранение heightmap. Игровой рантайм
# его не видит — модуль регистрируется только в EditorScriptSetup, а EditorApp заводит систему.
file(GLOB_RECURSE SOURCES CONFIGURE_DEPENDS "src/*.cpp" "include/editor/terrain/*.hpp")
list(REMOVE_ITEM SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/src/Module_TryTerrainEditor.cpp")

add_library(editor_terrain STATIC ${SOURCES})
set_target_properties(editor_terrain PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(editor_terrain PUBLIC include)
target_link_libraries(editor_terrain PUBLIC
        engine::core
        engine::resources
        engine::graphics
        engine::async
        bc7enc_lib
)

# Модуль-биндинг нужен и статически (editor_core), и отдельной shared-библиотекой для CLI.
target_sources(editor_core PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/Module_TryTerrainEditor.cpp")
target_link_libraries(editor_core PRIVATE editor_terrain)

tryengine_add_das_module(tryTerrainEditor_shared tryTerrainEditor src/Module_TryTerrainEditor.cpp editor_terrain)
