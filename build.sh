#!/usr/bin/env bash
# GN/Ninja-backed macOS build entrypoint.
#
# Ensures system prerequisites & submodules on first setup, generates
# `out/<Config>/build.ninja` when absent, and delegates incremental execution
# directly to `ninja -C out/<Config>`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT}"

log() { printf 'build.sh: %s\n' "$*"; }
die() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == Darwin ]] || die "this helper is macOS-only"

CONFIG="Debug"
EXTRA_CARGO_ARGS=()
for arg in "$@"; do
    case "${arg}" in
        --release) CONFIG="Release" ;;
        --reconfigure) FORCE_RECONFIGURE=1 ;;
        *) EXTRA_CARGO_ARGS+=("${arg}") ;;
    esac
done

OUT_DIR="${ROOT}/out/${CONFIG}"
NINJA_FILE="${OUT_DIR}/build.ninja"

prepend_path() {
    [[ -d "$1" ]] || return 0
    case ":${PATH}:" in
        *":$1:"*) ;;
        *) export PATH="$1:${PATH}" ;;
    esac
}

for cand in /opt/homebrew/bin /usr/local/bin "${CARGO_HOME:-${HOME}/.cargo}/bin"; do
    prepend_path "${cand}"
done

ensure_bootstrap() {
    xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools missing; run: xcode-select --install"
    command -v brew >/dev/null 2>&1 || die "Homebrew is required (https://brew.sh)"

    if [[ -f "${ROOT}/.gitmodules" ]] && git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local status
        status="$(git -C "${ROOT}" submodule status --recursive 2>/dev/null || true)"
        if [[ -n "${status}" ]] && grep -q '^[-+U]' <<<"${status}"; then
            git -C "${ROOT}" submodule update --init --recursive
        fi
    fi

    if [[ "${SKIP_DEPS:-}" != 1 ]]; then
        local -a wanted=(
            autoconf automake cmake create-dmg ninja pkgconf openssl@3 ffmpeg
            libheif libplist meson gstreamer jpeg-xl sccache sqlite unicorn
            qtbase qtdeclarative qtsvg qtshadertools qttools qtmultimedia
            qtlocation qtpositioning qtquicktimeline qtserialport qt5compat
        )
        local installed missing=() dep
        installed="$(brew list --formula 2>/dev/null || true)"
        for dep in "${wanted[@]}"; do
            if ! grep -qxF "${dep}" <<<"${installed}"; then
                missing+=("${dep}")
            fi
        done
        if ((${#missing[@]})); then
            log "brew install ${missing[*]}"
            brew install "${missing[@]}"
        fi
    fi

    if ! command -v cargo >/dev/null 2>&1; then
        log "installing rustup (stable)"
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
            | sh -s -- -y --no-modify-path --default-toolchain stable
        prepend_path "${CARGO_HOME:-${HOME}/.cargo}/bin"
    fi

    python3 "${ROOT}/tools/configure.py" --config all
}

if [[ ! -f "${NINJA_FILE}" || "${FORCE_RECONFIGURE:-0}" == 1 ]]; then
    ensure_bootstrap
fi

NINJA_BIN="$(command -v ninja || true)"
[[ -n "${NINJA_BIN}" ]] || die "ninja not found in PATH"

# Fast path: when no extra cargo flags are passed, let Ninja drive the entire
# DAG directly (0-overhead no-op in milliseconds when inputs are clean).
if ((${#EXTRA_CARGO_ARGS[@]} > 0)); then
    ENV_FILE="${OUT_DIR}/toolchain.env"
    PROFILE="$(tr '[:upper:]' '[:lower:]' <<<"${CONFIG}")"
    TARGET_DIR="${CARGO_TARGET_DIR:-${ROOT}/target}"
    python3 "${ROOT}/tools/ninja_cargo.py" \
        --root "${ROOT}" \
        --profile "${PROFILE}" \
        --target-dir "${TARGET_DIR}" \
        --out "${OUT_DIR}/bin/idescriptor" \
        --depfile "${OUT_DIR}/bin/idescriptor.d" \
        --env-file "${ENV_FILE}" \
        "${EXTRA_CARGO_ARGS[@]}"
fi

TARGET="app"
if [[ "${IDESCRIPTOR_INCREMENTAL_DEPLOY:-1}" == 0 ]]; then
    TARGET="dmg"
fi

"${NINJA_BIN}" -C "${OUT_DIR}" "${TARGET}"
