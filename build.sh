#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT}"

# Cargo may redirect its output directory; honor it instead of assuming target/.
TARGET_DIR="${CARGO_TARGET_DIR:-target}"
case "${TARGET_DIR}" in
    /*) ;;
    *) TARGET_DIR="${ROOT}/${TARGET_DIR}" ;;
esac
STATIC_QT_ROOT="${ROOT}/.cache/macos-static/qt6"
STATIC_QT_MARKER="${STATIC_QT_ROOT}/.build-info"
BREW_PREFIX=""
GST_QML6_PLUGIN=""
BREW_FORMULAE_VERSIONS=""
BREW_FORMULAE_LOADED=0

QT_FORMULAE=(
    qtbase
    qtdeclarative
    qtsvg
    qtshadertools
    qttools
    qtmultimedia
    qtlocation
    qtpositioning
    qtquicktimeline
    qtserialport
    qt5compat
)

log() { printf 'build.sh: %s\n' "$*"; }
die() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }

# A deployment owns a fixed staging directory. Two concurrent builds would
# otherwise delete each other's staged files halfway through macdeployqt.
BUILD_LOCK_DIR="${TMPDIR:-/tmp}/idescriptor-build-$(printf '%s' "${ROOT}" | cksum | awk '{print $1}').lock"
acquire_build_lock() {
    local owner
    if mkdir "${BUILD_LOCK_DIR}" 2>/dev/null; then
        printf '%s\n' "$$" > "${BUILD_LOCK_DIR}/pid"
        export IDESCRIPTOR_BUILD_LOCK="${BUILD_LOCK_DIR}"
        return 0
    fi
    owner="$(cat "${BUILD_LOCK_DIR}/pid" 2>/dev/null || true)"
    if [[ "${owner}" =~ ^[0-9]+$ ]] && kill -0 "${owner}" 2>/dev/null; then
        die "another build is already running (pid ${owner}, lock ${BUILD_LOCK_DIR})"
    fi
    log "removing stale build lock (${BUILD_LOCK_DIR})"
    rm -rf "${BUILD_LOCK_DIR}"
    if ! mkdir "${BUILD_LOCK_DIR}" 2>/dev/null; then
        die "could not acquire build lock ${BUILD_LOCK_DIR}"
    fi
    printf '%s\n' "$$" > "${BUILD_LOCK_DIR}/pid"
    export IDESCRIPTOR_BUILD_LOCK="${BUILD_LOCK_DIR}"
}
cleanup_build_lock() {
    if [[ -n "${IDESCRIPTOR_BUILD_LOCK:-}" ]]; then
        rm -rf "${IDESCRIPTOR_BUILD_LOCK}"
    fi
}
trap cleanup_build_lock EXIT HUP INT TERM
acquire_build_lock

PACKAGE_NAME="$(awk -F'"' '/^name = "/ { print $2; exit }' Cargo.toml)"
[[ -n "${PACKAGE_NAME}" ]] || die "failed to read package name from Cargo.toml"

prepend_path() {
    local dir="$1"
    [[ -d "${dir}" ]] || return 0
    case ":${PATH}:" in
        *":${dir}:"*) ;;
        *) export PATH="${dir}:${PATH}" ;;
    esac
}

# Join a colon-separated path list once, keeping the first occurrence of each
# entry. A stable value keeps Cargo from re-running dependency build scripts
# that declare rerun-if-env-changed for PKG_CONFIG_PATH/CMAKE_PREFIX_PATH.
dedup_path_list() {
    local input="$1" out="" item
    local IFS=':'
    for item in ${input}; do
        [[ -n "${item}" ]] || continue
        case ":${out}:" in
            *":${item}:"*) continue ;;
        esac
        out="${out:+${out}:}${item}"
    done
    printf '%s\n' "${out}"
}

formula_prefix() {
    if [[ -n "${BREW_PREFIX}" ]]; then
        printf '%s/opt/%s\n' "${BREW_PREFIX}" "$1"
    else
        brew --prefix "$1"
    fi
}

canonical_formula() {
    case "$1" in
        gst-libav | gst-plugins-base | gst-plugins-good | gst-plugins-bad | gst-plugins-ugly)
            printf '%s\n' gstreamer
            ;;
        pkg-config | pkgconfig)
            printf '%s\n' pkgconf
            ;;
        openssl)
            printf '%s\n' openssl@3
            ;;
        *)
            printf '%s\n' "$1"
            ;;
    esac
}

ensure_macos() {
    [[ "$(uname -s)" == Darwin ]] || die "this helper is macOS-only"
}

ensure_xcode() {
    if xcode-select -p >/dev/null 2>&1; then
        # Pin SDKROOT to the SDK belonging to the selected Xcode/CLT. Without it
        # clang may pick a mismatched CommandLineTools SDK whose stubs the
        # active linker cannot parse (e.g. arm64e.x1-* targets in libSystem).
        local sdk
        sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
        if [[ -n "${sdk}" && -d "${sdk}" ]]; then
            export SDKROOT="${SDKROOT:-${sdk}}"
        fi
        return 0
    fi
    die "Xcode Command Line Tools are missing; run: xcode-select --install"
}

ensure_submodules() {
    [[ -f "${ROOT}/.gitmodules" ]] || return 0
    git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    # lib/idevice-rs is a submodule and Cargo.toml patches `idevice` to it.
    # Only initialize/clone when a submodule is missing ('-'), at a different
    # commit than the index records ('+'), or conflicted ('U'); an initialized
    # tree at the pinned revision needs no work.
    local status
    status="$(git -C "${ROOT}" submodule status --recursive 2>/dev/null || true)"
    if [[ -z "${status}" ]] || ! grep -q '^[-+U]' <<<"${status}"; then
        return 0
    fi
    git -C "${ROOT}" submodule update --init --recursive
}

activate_homebrew() {
    local brew_bin="$1"
    local brew_prefix
    brew_prefix="$("${brew_bin}" --prefix)"
    prepend_path "${brew_prefix}/bin"
    prepend_path "${brew_prefix}/sbin"
    export HOMEBREW_PREFIX="${brew_prefix}"
    export HOMEBREW_CELLAR="${brew_prefix}/Cellar"
    BREW_PREFIX="${brew_prefix}"
}

ensure_homebrew() {
    local brew_bin
    if command -v brew >/dev/null 2>&1; then
        activate_homebrew "$(command -v brew)"
        return 0
    fi

    for brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ -x "${brew_bin}" ]]; then
            activate_homebrew "${brew_bin}"
            return 0
        fi
    done

    die "Homebrew is required (https://brew.sh). Install it, then re-run ./build.sh"
}

# Homebrew starts Ruby for every invocation; fetch the installed set once and
# answer all membership checks from memory.
load_brew_formulae() {
    if [[ "${BREW_FORMULAE_LOADED}" -eq 0 ]]; then
        BREW_FORMULAE_VERSIONS="$(brew list --formula --versions 2>/dev/null || true)"
        BREW_FORMULAE_LOADED=1
    fi
}

formula_installed() {
    load_brew_formulae
    awk -v formula="$1" '$1 == formula { found = 1 } END { exit(found ? 0 : 1) }' <<<"${BREW_FORMULAE_VERSIONS}"
}

ensure_brew_deps() {
    local -a wanted=(
        autoconf
        automake
        cmake
        create-dmg
        ninja
        pkgconf
        openssl@3
        ffmpeg
        libheif
        libplist
        meson
        gstreamer
        jpeg-xl
        sccache
        sqlite
        unicorn
        "${QT_FORMULAE[@]}"
    )
    local -a missing=()
    local -a broken=()
    local dep canonical already queued prefix
    for dep in "${wanted[@]}"; do
        canonical="$(canonical_formula "${dep}")"
        already=0
        for queued in "${missing[@]+"${missing[@]}"}" "${broken[@]+"${broken[@]}"}"; do
            if [[ "${queued}" == "${canonical}" ]]; then
                already=1
                break
            fi
        done
        if [[ "${already}" -eq 1 ]]; then
            continue
        fi
        if formula_installed "${canonical}"; then
            # brew can still list a formula whose Cellar tree was removed; detect
            # that and repair it instead of failing later at link time.
            prefix="$(formula_prefix "${canonical}")"
            if [[ -z "${prefix}" || ! -d "${prefix}" ]]; then
                broken+=("${canonical}")
            fi
        else
            missing+=("${canonical}")
        fi
    done

    if ((${#missing[@]})); then
        log "brew install ${missing[*]}"
        brew install "${missing[@]}"
        BREW_FORMULAE_LOADED=0
    fi
    if ((${#broken[@]})); then
        log "brew reinstall (missing prefix): ${broken[*]}"
        brew reinstall "${broken[@]}"
        BREW_FORMULAE_LOADED=0
    fi
}

version_num() {
    awk -F. -v v="${1:-0.0.0}" 'BEGIN {
        n = split(v, a, /[.-]/)
        printf "%d%03d%03d\n", a[1]+0, a[2]+0, (n >= 3 ? a[3]+0 : 0)
    }'
}

rustc_version_num() {
    version_num "$("$@" --version 2>/dev/null | awk '{print $2}')"
}

ensure_rust() {
    # kstring 2.0.4 (pulled by current Cargo.lock) needs rustc 1.96+.
    local min_rustc="1.96.0"
    local min_num current_num stable_num
    local cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

    prepend_path "${cargo_home}/bin"
    if [[ -f "${cargo_home}/env" ]]; then
        # shellcheck disable=SC1091
        source "${cargo_home}/env"
    fi

    if ! command -v rustup >/dev/null 2>&1; then
        log "installing rustup (stable)"
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
            | sh -s -- -y --no-modify-path --default-toolchain stable
        prepend_path "${cargo_home}/bin"
        if [[ -f "${cargo_home}/env" ]]; then
            # shellcheck disable=SC1091
            source "${cargo_home}/env"
        fi
    fi

    command -v rustup >/dev/null 2>&1 || die "rustup is missing after install"

    min_num="$(version_num "${min_rustc}")"
    current_num=0
    if command -v rustc >/dev/null 2>&1; then
        current_num="$(rustc_version_num rustc)"
    fi

    if [[ "${current_num}" -lt "${min_num}" ]]; then
        log "rustc is too old for this tree (need >= ${min_rustc}); installing stable"
        rustup toolchain install stable
        rustup update stable
        rustup override set stable
        export RUSTUP_TOOLCHAIN=stable
        prepend_path "${HOME}/.cargo/bin"
    fi

    command -v cargo >/dev/null 2>&1 || die "cargo still not found after rustup setup"
    current_num="$(rustc_version_num rustc)"
    if [[ "${current_num}" -lt "${min_num}" ]]; then
        stable_num="$(rustc_version_num rustup run stable rustc)"
        if [[ "${stable_num}" -ge "${min_num}" ]]; then
            rustup override set stable
            export RUSTUP_TOOLCHAIN=stable
        else
            die "rustc $(rustc --version) is still older than ${min_rustc}"
        fi
    fi

    log "rustc $(rustc --version)"
    log "cargo $(cargo --version)"
}

ensure_qt_env() {
    local formula prefix qt_cmake_path
    QT_PREFIXES=()

    for formula in "${QT_FORMULAE[@]}"; do
        prefix="$(formula_prefix "${formula}")"
        [[ -d "${prefix}" ]] || die "missing ${formula} at ${prefix}"
        QT_PREFIXES+=("${prefix}")
    done

    QTBASE_PREFIX="$(formula_prefix qtbase)"
    if [[ -z "${QMAKE:-}" ]]; then
        if [[ -x "${QTBASE_PREFIX}/bin/qmake" ]]; then
            export QMAKE="${QTBASE_PREFIX}/bin/qmake"
        elif [[ -x "${QTBASE_PREFIX}/bin/qmake6" ]]; then
            export QMAKE="${QTBASE_PREFIX}/bin/qmake6"
        else
            die "qmake not found under ${QTBASE_PREFIX}/bin"
        fi
    fi

    prepend_path "$(dirname "${QMAKE}")"
    qt_cmake_path="$(IFS=:; echo "${QT_PREFIXES[*]}")"
    CMAKE_PREFIX_PATH="$(dedup_path_list "${qt_cmake_path}${CMAKE_PREFIX_PATH:+:${CMAKE_PREFIX_PATH}}")"
    export CMAKE_PREFIX_PATH
}

ensure_pkg_config_path() {
    local formula prefix pkg_paths
    pkg_paths="${BREW_PREFIX}/lib/pkgconfig"

    for formula in openssl@3 sqlite; do
        prefix="$(formula_prefix "${formula}")"
        if [[ -d "${prefix}/lib/pkgconfig" ]]; then
            pkg_paths="${pkg_paths}:${prefix}/lib/pkgconfig"
        fi
    done

    # Do not inherit the caller's PKG_CONFIG_PATH: pkg-config records its exact
    # value in every -sys fingerprint, so shell-to-shell differences silently
    # re-run build scripts. Extra roots are opt-in.
    if [[ -n "${IDESCRIPTOR_EXTRA_PKG_CONFIG_PATH:-}" ]]; then
        pkg_paths="${pkg_paths}:${IDESCRIPTOR_EXTRA_PKG_CONFIG_PATH}"
    fi
    PKG_CONFIG_PATH="$(dedup_path_list "${pkg_paths}")"
    export PKG_CONFIG_PATH

    command -v pkg-config >/dev/null 2>&1 || command -v pkgconf >/dev/null 2>&1 \
        || die "pkg-config/pkgconf is missing"
}

# Make the parallelism explicit and controllable; ninja already defaults to
# all cores, but exported knobs keep CI and local runs consistent.
configure_jobs() {
    if [[ -z "${BUILD_JOBS:-}" ]]; then
        BUILD_JOBS="$(sysctl -n hw.ncpu 2>/dev/null || true)"
    fi
    [[ -n "${BUILD_JOBS:-}" ]] || BUILD_JOBS=4
    export BUILD_JOBS
    export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-${BUILD_JOBS}}"
    export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-${BUILD_JOBS}}"
}

ensure_ninja_generator() {
    command -v ninja >/dev/null 2>&1 || die "ninja is required but not found"
    export CMAKE_GENERATOR="Ninja"
    log "using Ninja generator for CMake (fast incremental builds)"
}

# sccache caches native compiler output across build-script and target
# directory changes. Rust incremental output remains Cargo's fast path for
# local debug edits; release builds opt into the Rust wrapper because Cargo
# does not enable incremental compilation there.
ensure_compiler_cache() {
    SCCACHE_BIN=""

    if [[ "${IDESCRIPTOR_USE_SCCACHE:-1}" == 0 ]]; then
        log "compiler cache disabled (IDESCRIPTOR_USE_SCCACHE=0)"
        return 0
    fi
    if ! SCCACHE_BIN="$(command -v sccache)"; then
        log "warning: sccache is unavailable; native compilation will run uncached"
        return 0
    fi

    export IDESCRIPTOR_SCCACHE="${SCCACHE_BIN}"
    export SCCACHE_BASEDIRS="${SCCACHE_BASEDIRS:-${ROOT}}"
    # --start-server exits non-zero when a server is already running, so use a
    # read-only stats request to distinguish "already healthy" from failure.
    "${SCCACHE_BIN}" --start-server >/dev/null 2>&1 || true
    if ! "${SCCACHE_BIN}" --show-stats >/dev/null 2>&1; then
        log "warning: sccache is not responding; native compilation may run uncached"
    fi

    # CMake's launcher settings apply to the main rust-cpp target and native
    # dependency builds that honor these environment defaults.
    export CMAKE_C_COMPILER_LAUNCHER="${SCCACHE_BIN}"
    export CMAKE_CXX_COMPILER_LAUNCHER="${SCCACHE_BIN}"
    export CMAKE_OBJC_COMPILER_LAUNCHER="${SCCACHE_BIN}"
    export CMAKE_OBJCXX_COMPILER_LAUNCHER="${SCCACHE_BIN}"
    log "native compiler cache: ${SCCACHE_BIN}"
}

# Print absolute paths under the active Homebrew prefix that a build graph or
# cache still references even though Homebrew removed them (usually because
# `brew upgrade` replaced a Cellar revision). The prefix comes from the live
# Homebrew installation, so no version or install path is hardcoded.
stale_brew_refs() {
    local file token
    [[ -n "${BREW_PREFIX}" ]] || return 0
    for file in "$@"; do
        [[ -f "${file}" ]] || continue
        while IFS= read -r token; do
            case "${token}" in
                -isystem*) token="${token#-isystem}" ;;
                -iframework*) token="${token#-iframework}" ;;
                -I*) token="${token#-I}" ;;
                -L*) token="${token#-L}" ;;
                -F*) token="${token#-F}" ;;
            esac
            case "${token}" in
                "${BREW_PREFIX}"/*) ;;
                *) continue ;;
            esac
            [[ -e "${token}" ]] || printf '%s\n' "${token}"
        done < <(tr " \t\n\"';:,()<>=\\" "\n" < "${file}")
    done | sort -u
}

# Reinstall Homebrew formulae whose tree vanished entirely. Paths that merely
# moved to a new Cellar revision are left alone; the caller regenerates the
# graph that referenced them.
repair_brew_missing_refs() {
    local path rel formula queued seen
    local -a pending=()
    local -a unique=()

    [[ -n "${BREW_PREFIX}" ]] || return 0

    for path in "$@"; do
        case "${path}" in
            "${BREW_PREFIX}"/Cellar/*) rel="${path#"${BREW_PREFIX}"/Cellar/}" ;;
            "${BREW_PREFIX}"/opt/*) rel="${path#"${BREW_PREFIX}"/opt/}" ;;
            *) continue ;;
        esac
        formula="${rel%%/*}"
        [[ -n "${formula}" ]] || continue
        if [[ ! -d "${BREW_PREFIX}/Cellar/${formula}" && ! -d "${BREW_PREFIX}/opt/${formula}" ]]; then
            if formula_installed "${formula}"; then
                pending+=("${formula}")
            else
                log "warning: ${path} belongs to uninstalled formula '${formula}'; not reinstalling it"
            fi
        fi
    done

    ((${#pending[@]})) || return 0
    for formula in "${pending[@]}"; do
        seen=0
        for queued in "${unique[@]+"${unique[@]}"}"; do
            if [[ "${queued}" == "${formula}" ]]; then
                seen=1
                break
            fi
        done
        if [[ "${seen}" -eq 0 ]]; then
            unique+=("${formula}")
        fi
    done

    log "reinstalling broken Homebrew formula(s): ${unique[*]}"
    if ! brew reinstall "${unique[@]}"; then
        log "warning: could not reinstall ${unique[*]}; continuing with a fresh build graph"
    fi
    BREW_FORMULAE_LOADED=0
}

# Stale caches can only appear when the toolchain environment moved. Hash the
# inputs the scan depends on so unchanged runs skip walking target/.
build_env_fingerprint() {
    load_brew_formulae
    {
        printf 'qmake=%s\n' "${QMAKE:-}"
        printf 'sdkroot=%s\n' "${SDKROOT:-}"
        printf 'pkg_config_path=%s\n' "${PKG_CONFIG_PATH:-}"
        printf 'cmake_prefix_path=%s\n' "${CMAKE_PREFIX_PATH:-}"
        printf '%s\n' "${BREW_FORMULAE_VERSIONS}"
    } | shasum -a 256 | awk '{print $1}'
}

# Cargo build-script outputs and any CMake caches can pin absolute Homebrew
# paths; drop them so the next build re-probes the current environment.
drop_stale_build_caches() {
    local cache graph dir file line fingerprint marker unit
    local -a stale_paths=()

    if [[ "${SKIP_STALE_SCAN:-0}" == 1 ]]; then
        log "skipping stale build-cache scan (SKIP_STALE_SCAN=1)"
        return 0
    fi

    fingerprint="$(build_env_fingerprint)"
    marker="${TARGET_DIR}/.build-env-fingerprint"
    if [[ -f "${marker}" && "$(cat "${marker}")" == "${fingerprint}" ]]; then
        log "build environment unchanged; skipping stale build-cache scan"
        return 0
    fi

    for cache in "${TARGET_DIR}"/*/build/*/out/build/CMakeCache.txt; do
        [[ -f "${cache}" ]] || continue
        graph="${cache%/*}/build.ninja"
        stale_paths=()
        while IFS= read -r line; do
            [[ -n "${line}" ]] && stale_paths+=("${line}")
        done < <(stale_brew_refs "${cache}" "${graph}")
        if ((${#stale_paths[@]})) \
            || grep -Eq '_DIR:PATH=[^=]*-NOTFOUND|\.cache/macos-static/qt6' "${cache}"; then
            log "dropping stale CMake cache (${cache})"
            repair_brew_missing_refs "${stale_paths[@]+"${stale_paths[@]}"}"
            # Remove the whole build-script unit directory, not just out/.
            # Cargo's freshness markers (output, invoked.timestamp,
            # root-output) sit next to out/ and are left behind by an
            # out/-only delete; cargo then replays the old script output
            # instead of re-running it, OUT_DIR stays empty, and the
            # rust-cpp proc macro panics on the missing generated archive.
            unit="${cache%/out/build/CMakeCache.txt}"
            rm -rf "${unit}"
        fi
    done

    # Every build script records the environment it ran in. Dependency crates
    # (gstreamer-sys, libheif-sys, ...) keep dead -I/-L paths there too, so scan
    # every crate's output, not just this package's.
    for dir in "${TARGET_DIR}"/*/build/*/; do
        [[ -d "${dir}" ]] || continue
        if [[ -f "${dir}/output" ]] \
            && grep -qF "${BREW_PREFIX}" "${dir}/output" \
            && [[ -n "$(stale_brew_refs "${dir}/output")" ]]; then
            log "dropping stale build-script output (${dir})"
            rm -rf "${dir}"
            continue
        fi

        # cpp_build dependency files can pin headers the output file omits; keep
        # the recursive scan limited to this package to avoid walking every
        # dependency's out/ tree.
        case "${dir}" in
            *"/${PACKAGE_NAME}-"*) ;;
            *) continue ;;
        esac
        while IFS= read -r file; do
            if grep -qF "${BREW_PREFIX}" "${file}" \
                && [[ -n "$(stale_brew_refs "${file}")" ]]; then
                log "dropping stale build-script output (${dir})"
                rm -rf "${dir}"
                break
            fi
        done < <(find "${dir}" -type f -name '*.d' 2>/dev/null)
    done

    # Recompute after repairs: reinstalling a formula may have changed the
    # environment the fingerprint was taken from.
    mkdir -p "${TARGET_DIR}"
    printf '%s\n' "$(build_env_fingerprint)" > "${marker}"
}

ensure_gst_qml6() {
    local version archive source_url srcdir builddir prefix_dir definition line
    local reconfigure
    local -a stale_paths=()
    local -a missing_paths=()
    local -a setup_flags=()

    command -v meson >/dev/null 2>&1 || die "meson is missing"
    command -v ninja >/dev/null 2>&1 || die "ninja is missing"
    command -v pkg-config >/dev/null 2>&1 || die "pkg-config is missing"

    if ! pkg-config --exists gstreamer-1.0 gstreamer-gl-1.0; then
        log "pkg-config cannot resolve GStreamer development files; reinstalling gstreamer"
        brew reinstall gstreamer
        BREW_FORMULAE_LOADED=0
        pkg-config --exists gstreamer-1.0 gstreamer-gl-1.0 \
            || die "GStreamer development files are still missing after reinstall"
    fi

    version="$(pkg-config --modversion gstreamer-1.0 2>/dev/null || true)"
    [[ -n "${version}" ]] || die "could not read gstreamer-1.0 version from pkg-config"

    GST_QML6_ROOT="${TARGET_DIR}/gst-qml6-${version}"
    srcdir="${GST_QML6_ROOT}/gst-plugins-good-${version}"
    builddir="${srcdir}/build-qml6"
    prefix_dir="${GST_QML6_ROOT}/prefix"
    GST_QML6_PLUGIN="${builddir}/ext/qt6/libgstqml6.dylib"

    mkdir -p "${GST_QML6_ROOT}"
    archive="gst-plugins-good-${version}.tar.xz"
    source_url="https://gstreamer.freedesktop.org/src/gst-plugins-good/${archive}"

    if [[ ! -s "${GST_QML6_ROOT}/${archive}.sha256sum" ]]; then
        log "downloading ${archive}.sha256sum"
        curl --fail --location --retry 3 --output "${GST_QML6_ROOT}/${archive}.sha256sum" "${source_url}.sha256sum"
    fi

    if [[ ! -s "${GST_QML6_ROOT}/${archive}" ]] \
        || ! (cd "${GST_QML6_ROOT}" && shasum -a 256 --check --status "${archive}.sha256sum"); then
        # Re-fetch both files: a truncated checksum download would otherwise
        # make every subsequent run fail against the same bad sum.
        log "downloading ${archive} (checksum missing or stale)"
        rm -f "${GST_QML6_ROOT}/${archive}" "${GST_QML6_ROOT}/${archive}.sha256sum"
        curl --fail --location --retry 3 --output "${GST_QML6_ROOT}/${archive}.sha256sum" "${source_url}.sha256sum"
        curl --fail --location --retry 3 --output "${GST_QML6_ROOT}/${archive}" "${source_url}"
        (cd "${GST_QML6_ROOT}" && shasum -a 256 --check "${archive}.sha256sum") \
            || die "checksum verification failed for ${archive}"
    fi

    if [[ ! -f "${srcdir}/meson.build" ]]; then
        rm -rf "${srcdir}"
        tar -xf "${GST_QML6_ROOT}/${archive}" -C "${GST_QML6_ROOT}"
        [[ -f "${srcdir}/meson.build" ]] || die "failed to extract ${archive}"
    fi

    # Keep qml6 out of Homebrew's GStreamer prefix so `brew upgrade` cannot wipe it.
    # Keep the build dir too: deleting it throws away every object file and turns a
    # 1-line change into a full gst-plugins-good rebuild.
    setup_flags=(
        --prefix="${prefix_dir}"
        --libdir=lib
        --auto-features=disabled
        -Dqt-method=qmake
        -Dqt6=enabled
        -Dqt5=disabled
        -Dtests=disabled
        -Dexamples=disabled
        -Dnls=disabled
    )

    if [[ -f "${builddir}/build.ninja" ]]; then
        while IFS= read -r line; do
            if [[ -n "${line}" ]]; then
                stale_paths+=("${line}")
            fi
        done < <(stale_brew_refs "${builddir}/build.ninja")
    fi

    if [[ ! -f "${builddir}/build.ninja" ]]; then
        log "meson setup qml6glsink (prefix=${prefix_dir})"
        meson setup "${builddir}" "${srcdir}" "${setup_flags[@]}"
    elif ((${#stale_paths[@]})); then
        # Meson caches pkg-config results, so --reconfigure keeps pointing at
        # revisions Homebrew already deleted. Wipe and re-probe instead.
        log "qml6 build dir references ${#stale_paths[@]} path(s) that Homebrew removed; rebuilding it"
        repair_brew_missing_refs "${stale_paths[@]}"
        rm -rf "${builddir}"
        meson setup "${builddir}" "${srcdir}" "${setup_flags[@]}"
    else
        # Reconfigure only when Meson inputs moved; otherwise let Ninja no-op.
        reconfigure=0
        for definition in "${srcdir}/meson.build" "${srcdir}/meson.options"; do
            if [[ -f "${definition}" && "${definition}" -nt "${builddir}/build.ninja" ]]; then
                reconfigure=1
                break
            fi
        done
        if [[ "${reconfigure}" -eq 1 ]]; then
            log "meson setup --reconfigure qml6glsink (meson inputs changed)"
            meson setup --reconfigure "${builddir}" "${srcdir}" "${setup_flags[@]}"
            stale_paths=()
            while IFS= read -r line; do
                if [[ -n "${line}" ]]; then
                    stale_paths+=("${line}")
                fi
            done < <(stale_brew_refs "${builddir}/build.ninja")
            if ((${#stale_paths[@]})); then
                log "reconfigure kept stale Homebrew paths; rebuilding the qml6 build dir"
                repair_brew_missing_refs "${stale_paths[@]}"
                rm -rf "${builddir}"
                meson setup "${builddir}" "${srcdir}" "${setup_flags[@]}"
            fi
        fi
    fi

    if ! ninja -C "${builddir}" -j "${BUILD_JOBS}" 2>&1 | tee "${GST_QML6_ROOT}/ninja.log"; then
        # Auto-repair the common environment failure: the graph, include paths,
        # or link line pin an absolute path that no longer exists. Rebuild once
        # from scratch before surfacing the error.
        if ! grep -Eq 'fatal error: .*file not found|ld: library not found|ninja: error:' "${GST_QML6_ROOT}/ninja.log"; then
            die "ninja failed to build the qml6 plugin (log: ${GST_QML6_ROOT}/ninja.log)"
        fi
        while IFS= read -r line; do
            if [[ -n "${line}" ]]; then
                missing_paths+=("${line}")
            fi
        done < <(sed -n "s/^ninja: error: '\([^']*\)'.*/\1/p" "${GST_QML6_ROOT}/ninja.log" | sort -u)
        if ((${#missing_paths[@]})); then
            repair_brew_missing_refs "${missing_paths[@]}"
        fi
        log "ninja hit missing environment files; rebuilding the qml6 build dir once"
        rm -rf "${builddir}"
        meson setup "${builddir}" "${srcdir}" "${setup_flags[@]}"
        ninja -C "${builddir}" -j "${BUILD_JOBS}" 2>&1 | tee -a "${GST_QML6_ROOT}/ninja.log" \
            || die "ninja failed to build the qml6 plugin (log: ${GST_QML6_ROOT}/ninja.log)"
    fi

    [[ -f "${GST_QML6_PLUGIN}" ]] || die "qml6 plugin was not built at ${GST_QML6_PLUGIN}"
    log "built ${GST_QML6_PLUGIN}"
}

ensure_macos
ensure_xcode
ensure_homebrew
configure_jobs
ensure_submodules

if [[ "${SKIP_DEPS:-}" != 1 ]]; then
    ensure_brew_deps
fi

ensure_rust
ensure_qt_env
ensure_pkg_config_path
ensure_ninja_generator
ensure_compiler_cache
export IDESCRIPTOR_CPP_BACKEND="${IDESCRIPTOR_CPP_BACKEND:-ninja}"
drop_stale_build_caches

# ponytail: check for static Qt and skip gst_qml6 if using static build
if [[ -f "${STATIC_QT_MARKER}" ]]; then
    log "Found static Qt build, using pre-compiled libraries"
    log "$(cat "${STATIC_QT_MARKER}")"
    # ponytail: static Qt already includes qml plugin, skip gst_qml6 build
    GST_QML6_PLUGIN=""
else
    ensure_gst_qml6
fi

log "QMAKE=${QMAKE}"
log "CMAKE_PREFIX_PATH=${CMAKE_PREFIX_PATH}"

HAS_RELEASE=0
CARGO_ARGS=()
for arg in "$@"; do
    if [[ "${arg}" == "--release" ]]; then
        HAS_RELEASE=1
        continue
    fi
    CARGO_ARGS+=("${arg}")
done

if [[ "${HAS_RELEASE}" == 1 ]]; then
    PROFILE="release"
    if [[ -n "${IDESCRIPTOR_SCCACHE:-}" && "${IDESCRIPTOR_RUST_SCCACHE:-1}" != 0 ]]; then
        export RUSTC_WRAPPER="${IDESCRIPTOR_SCCACHE}"
    fi
    log "building release profile"
    cargo build --release "${CARGO_ARGS[@]+"${CARGO_ARGS[@]}"}"
else
    PROFILE="debug"
    if [[ "${IDESCRIPTOR_RUST_SCCACHE:-0}" == 1 && -n "${IDESCRIPTOR_SCCACHE:-}" ]]; then
        export RUSTC_WRAPPER="${IDESCRIPTOR_SCCACHE}"
    fi
    log "building debug profile (pass --release for optimized build)"
    cargo build "${CARGO_ARGS[@]+"${CARGO_ARGS[@]}"}"
fi

VERSION="$(awk -F'"' '/^version = "/ { print $2; exit }' Cargo.toml)"
if [[ -z "${VERSION}" ]]; then
    die "failed to read package version from Cargo.toml"
fi

case "$(uname -m)" in
    arm64) ARCH="arm64" ;;
    x86_64) ARCH="x86_64" ;;
    *)
        die "unsupported macOS architecture: $(uname -m)"
        ;;
esac

log "staging iDescriptor.app (${PROFILE}, ${ARCH}, ${VERSION})"
# Local builds stage the .app only; IDESCRIPTOR_INCREMENTAL_DEPLOY=0 asks
# deploy.sh for the full DMG path used by release/CI.
IDESCRIPTOR_CARGO_PROFILE="${PROFILE}" \
IDESCRIPTOR_APP_ONLY="${IDESCRIPTOR_INCREMENTAL_DEPLOY:-1}" \
IDESCRIPTOR_GST_QML6_PLUGIN="${GST_QML6_PLUGIN}" \
    bash packaging/macos/dmg/deploy.sh "${ARCH}" "${VERSION}"

log "app ready at ${ROOT}/build/iDescriptor.app"
