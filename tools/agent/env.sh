#!/usr/bin/env bash
# Shared behavior for the tools in this directory. Source it, do not execute it.
#   source "$(dirname "$0")/env.sh"
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/config.sh"

if [[ -t 1 ]]; then
    C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_DIM=$'\e[2m' C_RESET=$'\e[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_DIM='' C_RESET=''
fi

log() { printf '%s\n' "$*" >&2; }
die() { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

need_file() { [[ -e "$1" ]] || die "missing: $1"; }
need_tool() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1"; }

# Human-readable path relative to the repository root.
rel() {
    local p=$1
    printf '%s\n' "${p#"$ROOT"/}"
}

# Merge base with main when it exists; HEAD otherwise. On main this is HEAD, so the diff
# shows uncommitted work only.
base_ref() {
    if [[ -n "${TRY_BASE_REF:-}" ]]; then
        git -C "$ROOT" rev-parse --verify --quiet "${TRY_BASE_REF}^{commit}" ||
            die "TRY_BASE_REF is not a commit: $TRY_BASE_REF"
        return
    fi
    if git -C "$ROOT" rev-parse --verify --quiet main >/dev/null 2>&1; then
        git -C "$ROOT" merge-base HEAD main 2>/dev/null || git -C "$ROOT" rev-parse HEAD
    else
        git -C "$ROOT" rev-parse HEAD
    fi
}

# Changed (tracked, modified/added/renamed) plus untracked files, repo-relative.
changed_files() {
    local base
    base="$(base_ref)"
    {
        git -C "$ROOT" diff --name-only --diff-filter=ACMR "$base"
        git -C "$ROOT" ls-files --others --exclude-standard
    } | sort -u
}

# Absolute path from a repo-relative one.
abs_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s\n' "$ROOT/$1" ;;
    esac
}

# daslang gate flags shared by every .das check: project resolution, the native binding
# modules from DAS_MODULES, the LLVM emitter for just_in_time and the live host that the
# generated @live hooks call.
DAS_GATE=(-project "$DAS_PROJECT")
for _das_module in "${DAS_MODULES[@]}"; do
    DAS_GATE+=(-load_module "$ROOT/modules/$_das_module")
done
DAS_GATE+=(-load_module "$DASLLVM")
DAS_GATE+=(-load_module "$(dirname "$DASLANG")/../modules/dasLiveHost")
unset _das_module

# True when $1 matches at least one path pattern from the remaining arguments.
path_matches_any() {
    local path=$1 pattern
    shift
    for pattern in "$@"; do
        case $path in $pattern) return 0 ;; esac
    done
    return 1
}

ensure_tmp() { mkdir -p "$TMP_DIR"; }

cd "$ROOT"
