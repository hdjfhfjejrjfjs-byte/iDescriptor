#!/usr/bin/env bash
# Zero-argument interactive GN/Ninja build launcher for iDescriptor (macOS).
#
# Does not accept CLI arguments; use Up/Down arrow keys and Enter to select
# the desired build, run, test, reconfigure, or clean operation.
set -euo pipefail

if [[ "$#" -gt 0 ]]; then
    printf 'build.sh: 本脚本不接受任何命令行参数（收到参数: %s）。\n' "$*" >&2
    printf '请直接执行 ./build.sh，并通过键盘 ↑ / ↓ 方向键选择具体功能。\n' >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT}"

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == Darwin ]] || die "此脚本仅支持 macOS"
[[ -t 0 && -t 1 ]] || die "请在交互式终端中直接运行 ./build.sh（需使用方向键选择功能）"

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

CURSOR_HIDDEN=0
restore_terminal() {
    if [[ "${CURSOR_HIDDEN}" -eq 1 ]]; then
        printf '\033[?25h'
        CURSOR_HIDDEN=0
    fi
}
trap restore_terminal EXIT INT TERM HUP

ensure_bootstrap() {
    local force="${1:-0}"
    if [[ "${force}" != 1 && -f "${ROOT}/out/Debug/build.ninja" && -f "${ROOT}/out/Release/build.ninja" ]]; then
        return 0
    fi

    xcode-select -p >/dev/null 2>&1 || die "缺少 Xcode Command Line Tools，请先运行: xcode-select --install"
    command -v brew >/dev/null 2>&1 || die "缺少 Homebrew (https://brew.sh)"

    if [[ -f "${ROOT}/.gitmodules" ]] && git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local status
        status="$(git -C "${ROOT}" submodule status --recursive 2>/dev/null || true)"
        if [[ -n "${status}" ]] && grep -q '^[-+U]' <<<"${status}"; then
            log "初始化子模块..."
            git -C "${ROOT}" submodule update --init --recursive
        fi
    fi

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
        log "安装缺失的 Homebrew 依赖: ${missing[*]}"
        brew install "${missing[@]}"
    fi

    if ! command -v cargo >/dev/null 2>&1; then
        log "安装 Rust 工具链 (stable)..."
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
            | sh -s -- -y --no-modify-path --default-toolchain stable
        prepend_path "${CARGO_HOME:-${HOME}/.cargo}/bin"
    fi

    log "生成 Ninja 构建图 (out/Debug & out/Release)..."
    python3 "${ROOT}/tools/configure.py" --config all
}

sync_bundle_profile_stamp() {
    local desired_cfg="$1"
    local active_cfg_file="${ROOT}/build/.active_config"
    if [[ -f "${active_cfg_file}" ]]; then
        local prev_cfg
        prev_cfg="$(tr -d '[:space:]' < "${active_cfg_file}")"
        if [[ -n "${prev_cfg}" && "${prev_cfg}" != "${desired_cfg}" ]]; then
            rm -f "${ROOT}/out/${desired_cfg}/stamps/app_bundle.stamp" \
                  "${ROOT}/out/${desired_cfg}/bundle_state/main_bin.sig"
        fi
    fi
}

run_ninja_target() {
    local cfg="$1"
    local target="$2"
    ensure_bootstrap 0
    local ninja_bin
    ninja_bin="$(command -v ninja || true)"
    [[ -n "${ninja_bin}" ]] || die "未找到 ninja"
    if [[ "${target}" == "app" || "${target}" == "dmg" ]]; then
        sync_bundle_profile_stamp "${cfg}"
    fi
    log "执行: ninja -C out/${cfg} ${target}"
    "${ninja_bin}" -C "${ROOT}/out/${cfg}" "${target}"
}

run_unit_tests() {
    ensure_bootstrap 0
    local brew_prefix sdkroot
    brew_prefix="$(brew --prefix)"
    sdkroot="$(xcrun --sdk macosx --show-sdk-path)"
    prepend_path "${brew_prefix}/opt/qtbase/bin"
    export QMAKE="${brew_prefix}/opt/qtbase/bin/qmake"
    export PKG_CONFIG_PATH="${brew_prefix}/lib/pkgconfig:${brew_prefix}/opt/openssl@3/lib/pkgconfig:${brew_prefix}/opt/sqlite/lib/pkgconfig"
    export SDKROOT="${sdkroot}"
    export IDESCRIPTOR_CPP_BACKEND="ninja"
    log "运行工作区单元测试 (cargo test)..."
    cargo test -p idescriptor-cpp-build
    cargo test -p idescriptor --bins
}

clean_outputs() {
    log "清理 out/ 与 build/ 构建缓存及产物..."
    if command -v ninja >/dev/null 2>&1; then
        [[ -f "${ROOT}/out/Debug/build.ninja" ]] && ninja -C "${ROOT}/out/Debug" -t clean >/dev/null 2>&1 || true
        [[ -f "${ROOT}/out/Release/build.ninja" ]] && ninja -C "${ROOT}/out/Release" -t clean >/dev/null 2>&1 || true
    fi
    rm -rf "${ROOT}/out" "${ROOT}/build/iDescriptor.app" "${ROOT}/build/.active_config"
    log "已清理完毕（Cargo 编译缓存保留于 target/ 以加速下次构建）。"
}

VERSION="$(awk -F'"' '/^version = "/ { print $2; exit }' "${ROOT}/Cargo.toml")"
ARCH="$(uname -m)"
ACTIVE_BUNDLE="未生成"
if [[ -d "${ROOT}/build/iDescriptor.app" ]]; then
    if [[ -f "${ROOT}/build/.active_config" ]]; then
        ACTIVE_BUNDLE="已就绪 ($(tr -d '[:space:]' < "${ROOT}/build/.active_config"))"
    else
        ACTIVE_BUNDLE="已就绪"
    fi
fi

MENU_LABELS=(
    "增量构建 Debug 应用            (out/Debug -> build/iDescriptor.app)"
    "增量构建并启动 Debug 应用      (构建完成后自动打开 iDescriptor.app)"
    "增量构建 Release 应用          (out/Release 优化编译 -> build/iDescriptor.app)"
    "构建 Release DMG 安装镜像      (生成 build/iDescriptor-${VERSION}-*.dmg)"
    "仅增量编译 Debug 二进制        (跳过 .app 打包与签名，极速语法/链接验证)"
    "运行全部单元测试               (cargo test)"
    "重新生成 Ninja 构建图          (重新探测环境并刷新 out/*/build.ninja)"
    "清理构建图与 .app 产物         (清理 out/ 与 build/iDescriptor.app)"
    "退出                           (Quit)"
)
MENU_COUNT=${#MENU_LABELS[@]}
SELECTED=0

draw_menu() {
    local i
    for ((i = 0; i < MENU_COUNT; i++)); do
        printf '\r\033[2K'
        if [[ "${i}" -eq "${SELECTED}" ]]; then
            printf '  \033[1;36m❯ [%d] %s\033[0m\n' "$((i + 1))" "${MENU_LABELS[i]}"
        else
            printf '    \033[2m[%d]\033[0m %s\n' "$((i + 1))" "${MENU_LABELS[i]}"
        fi
    done
}

printf '\n\033[1miDescriptor 构建控制台\033[0m  \033[2m(v%s · %s · 当前应用包: %s)\033[0m\n' \
    "${VERSION}" "${ARCH}" "${ACTIVE_BUNDLE}"
printf '\033[2m使用 ↑ / ↓ 方向键（或 j / k / 数字键）选择，按 Enter 执行，按 q 退出：\033[0m\n\n'

printf '\033[?25l'
CURSOR_HIDDEN=1
draw_menu

while true; do
    IFS= read -rsn1 key || break
    case "${key}" in
        "")
            # Enter key
            break
            ;;
        $'\x1b')
            rest=""
            IFS= read -rsn2 -t 1 rest || true
            case "${rest}" in
                "[A" | "OA")
                    SELECTED=$(( (SELECTED - 1 + MENU_COUNT) % MENU_COUNT ))
                    ;;
                "[B" | "OB")
                    SELECTED=$(( (SELECTED + 1) % MENU_COUNT ))
                    ;;
                "")
                    SELECTED=$((MENU_COUNT - 1))
                    break
                    ;;
            esac
            ;;
        k | K)
            SELECTED=$(( (SELECTED - 1 + MENU_COUNT) % MENU_COUNT ))
            ;;
        j | J)
            SELECTED=$(( (SELECTED + 1) % MENU_COUNT ))
            ;;
        [1-9])
            idx=$((key - 1))
            if [[ "${idx}" -lt "${MENU_COUNT}" ]]; then
                SELECTED="${idx}"
                printf '\033[%dA' "${MENU_COUNT}"
                draw_menu
                break
            fi
            ;;
        q | Q)
            SELECTED=$((MENU_COUNT - 1))
            break
            ;;
    esac
    printf '\033[%dA' "${MENU_COUNT}"
    draw_menu
done

restore_terminal
printf '\n'

case "${SELECTED}" in
    0)
        run_ninja_target "Debug" "app"
        log "Debug 应用包已就绪: ${ROOT}/build/iDescriptor.app"
        ;;
    1)
        run_ninja_target "Debug" "app"
        log "正在启动 ${ROOT}/build/iDescriptor.app ..."
        open "${ROOT}/build/iDescriptor.app"
        ;;
    2)
        run_ninja_target "Release" "app"
        log "Release 应用包已就绪: ${ROOT}/build/iDescriptor.app"
        ;;
    3)
        run_ninja_target "Release" "dmg"
        log "Release DMG 镜像已生成于: ${ROOT}/build/"
        ;;
    4)
        run_ninja_target "Debug" "bin"
        log "Debug 二进制已就绪: ${ROOT}/out/Debug/bin/idescriptor"
        ;;
    5)
        run_unit_tests
        ;;
    6)
        ensure_bootstrap 1
        log "Ninja 构建图已刷新完毕。"
        ;;
    7)
        clean_outputs
        ;;
    8)
        log "已退出。"
        exit 0
        ;;
esac
