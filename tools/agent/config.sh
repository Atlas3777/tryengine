# Declarative configuration of the agent tooling. Data and lists live here; behavior and
# helpers live in env.sh. Scripts source env.sh, never this file directly.

AGENT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$AGENT_DIR/../.." && pwd)"

# Two build directories only. Overrides exist for machines with a custom checkout layout.
DEBUG_DIR="${TRY_DEBUG_DIR:-$ROOT/build-debug}"
RELEASE_DIR="${TRY_RELEASE_DIR:-$ROOT/build-release}"
default_jobs="$(nproc 2>/dev/null || echo 4)"
(( default_jobs > 8 )) && default_jobs=8
JOBS="${TRY_JOBS:-$default_jobs}"

# Agent builds use a workspace-local ccache; CLion keeps its own cache.
export CCACHE_DIR="${TRY_CCACHE_DIR:-$ROOT/.cache/ccache}"
export CCACHE_MAXSIZE="${TRY_CCACHE_MAXSIZE:-2G}"

DASLANG="${TRY_DASLANG:-/opt/daslang/bin/daslang}"
DASFMT="${TRY_DASFMT:-/opt/daslang/bin/das-fmt.exe}"
DASLLVM="${TRY_DASLLVM:-/opt/daslang/modules/dasLLVM}"
DAS_PROJECT="$ROOT/project.das_project"
DAS_TIMEOUT="${TRY_DAS_TIMEOUT:-300}"

# Native daslang binding modules: each entry is a folder modules/<name> with a .das_module
# descriptor. The gate, the doctor and the probes read this list; do not repeat it elsewhere.
DAS_MODULES=(
    tryRenderer tryResources tryInput tryAsyncFile tryeditor
    tryPhysics tryUi tryLog tryTerrainEditor
)

TMP_DIR="$ROOT/tools/agent/.tmp"
# Test dependency files survive a run so the next one can run only the affected tests.
TEST_DEPS_DIR="$AGENT_DIR/.cache/tests"

# A change matching one of these patterns can affect the suite without being listed in a
# test's dependency file (compiled code, CMake, runtime fixtures, the runner itself).
TEST_FULL_TRIGGERS=(
    '*.cpp' '*.cc' '*.hpp' '*.h'
    'CMakeLists.txt' '*/CMakeLists.txt'
    'tools/agent/config.sh' 'tools/agent/env.sh' 'tools/agent/test.sh'
    'tools/tests/fixtures/*' 'game.example/*'
)

# Which changed paths require which build target. verify.sh reads these tables; it does not
# know about particular directories itself.
VERIFY_EDITOR_PATHS=('engine_source/*' 'editor/*' 'CMakeLists.txt' '*/CMakeLists.txt')
VERIFY_GAME_PATHS=('game_client/*')
VERIFY_MODULE_PATHS=('*/Module_*.cpp' '*ScriptSetup*.hpp' '*ScriptSetup*.cpp')
