#!/bin/bash

set -euo pipefail

# build.sh already holds this lock across Cargo and deployment. Direct deploy
# invocations take it themselves so they cannot race a full build using the
# same staging directory.
DEPLOY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DEPLOY_LOCK_DIR="${TMPDIR:-/tmp}/idescriptor-build-$(printf '%s' "${DEPLOY_ROOT}" | cksum | awk '{print $1}').lock"
if [[ -z "${IDESCRIPTOR_BUILD_LOCK:-}" ]]; then
  if ! mkdir "${DEPLOY_LOCK_DIR}" 2>/dev/null; then
    owner="$(cat "${DEPLOY_LOCK_DIR}/pid" 2>/dev/null || true)"
    if [[ "${owner}" =~ ^[0-9]+$ ]] && kill -0 "${owner}" 2>/dev/null; then
      echo "Error: another build or deployment is already running (pid ${owner}, lock ${DEPLOY_LOCK_DIR})." >&2
      exit 1
    fi
    rm -rf "${DEPLOY_LOCK_DIR}"
    mkdir "${DEPLOY_LOCK_DIR}" 2>/dev/null \
      || { echo "Error: could not acquire deployment lock ${DEPLOY_LOCK_DIR}." >&2; exit 1; }
  fi
  printf '%s\n' "$$" > "${DEPLOY_LOCK_DIR}/pid"
  IDESCRIPTOR_BUILD_LOCK="${DEPLOY_LOCK_DIR}"
  export IDESCRIPTOR_BUILD_LOCK
  trap 'rm -rf "${IDESCRIPTOR_BUILD_LOCK}"' EXIT HUP INT TERM
fi

ARCH="${1:-x86_64}"
VERSION="${2:-dev}"
BUILD_DIR="build"
FINAL_APP_PATH="${BUILD_DIR}/iDescriptor.app"
STAGE_PATH="${BUILD_DIR}/.iDescriptor.app.staging"
OLD_APP_PATH="${BUILD_DIR}/.iDescriptor.app.old"
APP_PATH="${FINAL_APP_PATH}"


echo "Deploying iDescriptor DMG for ${ARCH} architecture (version: ${VERSION})"

# Determine the platform-specific suffix for the DMG name based on architecture
PLATFORM_SUFFIX=""
if [ "${ARCH}" == "x86_64" ]; then
  PLATFORM_SUFFIX="Apple_Intel"
elif [ "${ARCH}" == "arm64" ]; then
  PLATFORM_SUFFIX="Apple_Silicon"
else
  echo "Error: Unsupported architecture '${ARCH}'."
  exit 1
fi

# Stage the Cargo executable into a native application bundle.
CARGO_PROFILE="${IDESCRIPTOR_CARGO_PROFILE:-release}"
CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target}"
CARGO_EXECUTABLE="${CARGO_TARGET_DIR}/${CARGO_PROFILE}/idescriptor"
if [ ! -f "${CARGO_EXECUTABLE}" ]; then
  echo "Error: ${CARGO_EXECUTABLE} not found; run cargo build --${CARGO_PROFILE} first."
  exit 1
fi

ACTUAL_ARCH="$(file "${CARGO_EXECUTABLE}")"
case "${ARCH}" in
  x86_64) EXPECTED_PATTERN="x86_64" ;;
  arm64) EXPECTED_PATTERN="arm64" ;;
esac
if ! grep -q "${EXPECTED_PATTERN}" <<<"${ACTUAL_ARCH}"; then
  echo "Error: Cargo executable architecture does not match ${ARCH}: ${ACTUAL_ARCH}"
  exit 1
fi

BREW_PREFIX="$(brew --prefix)"
GST_QML6_PLUGIN_SOURCE="${IDESCRIPTOR_GST_QML6_PLUGIN:-${BREW_PREFIX}/lib/gstreamer-1.0/libgstqml6.dylib}"
APP_ONLY="${IDESCRIPTOR_APP_ONLY:-0}"
CODESIGN_IDENTITY="${MACOS_SIGNING_IDENTITY:--}"
STAMP_FILE="${BUILD_DIR}/.iDescriptor.app.fingerprint"
BINARY_STAMP="${BUILD_DIR}/.iDescriptor.app.binary"
LINKMAP_STAMP="${BUILD_DIR}/.iDescriptor.app.linkmap"

# Fingerprint everything that requires a full re-stage: the qml6 plugin, the
# plist/icon payloads, this script, and the Homebrew revisions macdeployqt
# embeds. The main executable is tracked separately so a code-only change can
# reuse the existing bundle. Release builds always re-stage for a clean DMG.
bundle_fingerprint() {
  local input
  {
    printf 'arch=%s\nversion=%s\nprofile=%s\n' "${ARCH}" "${VERSION}" "${CARGO_PROFILE}"
    printf 'sign=%s\n' "${MACOS_SIGNING_IDENTITY:-}"
    for input in "${GST_QML6_PLUGIN_SOURCE}" \
                 "packaging/macos/dmg/Info.plist" \
                 "packaging/shared/resources/app-icon/icon.icns" "$0"; do
      if [ -f "${input}" ]; then
        printf '%s %s\n' "$(basename "${input}")" \
          "$(shasum -a 256 "${input}" | awk '{print $1}')"
      else
        printf 'missing %s\n' "$(basename "${input}")"
      fi
    done
    # A new QML import can require a Qt QML module that only macdeployqt
    # deploys; content edits alone do not.
    find "src/ui" -name '*.qml' -type f -print0 2>/dev/null \
      | xargs -0 grep -hE '^[[:space:]]*import[[:space:]]' 2>/dev/null \
      | sed 's/[[:space:]]\+/ /g' | sort -u || true
    brew list --formula --versions 2>/dev/null | sort || true
  } | shasum -a 256 | awk '{print $1}'
}

binary_hash() {
  shasum -a 256 "$1" | awk '{print $1}'
}

dylib_paths() {
  otool -L "$1" | tail -n +2 | awk '{print $1}'
}

# Reduce a load-command path to the identity macdeployqt preserves when it
# relocates the dependency into Contents/Frameworks.
dylib_key() {
  case "$1" in
    */*.framework/*)
      printf '%s\n' "$1" | sed -E 's|^.*/([^/]+\.framework/.*)$|\1|'
      ;;
    *)
      printf '%s\n' "${1##*/}"
      ;;
  esac
}

ensure_rpath() {
  local binary="$1" rpath="$2"
  if otool -l "${binary}" | awk -v expected="${rpath}" '
      /cmd LC_RPATH/ { getline; getline; if ($0 ~ expected) found = 1 }
      END { exit(found ? 0 : 1) }
    '; then
    return 0
  fi
  install_name_tool_quiet -add_rpath "${rpath}" "${binary}"
}

# Homebrew installs Qt modules in separate formula prefixes. macdeployqt only
# searches qtbase/qtdeclarative by default, so QML plugins such as QtLocation
# and QtMultimedia resolve their frameworks only when every prefix is explicit.
macdeployqt_args=(-qmldir=src/ui -verbose=1 -no-codesign)
for qt_formula in \
  qtbase qtdeclarative qtsvg qtshadertools qttools qtmultimedia qtlocation \
  qtpositioning qtquicktimeline qtserialport qt5compat; do
  qt_prefix="${BREW_PREFIX}/opt/${qt_formula}"
  if [ -d "${qt_prefix}/lib" ]; then
    macdeployqt_args+=("-libpath=${qt_prefix}/lib")
  fi
done

install_name_tool_quiet() {
  local diagnostics="${BUILD_DIR}/.iDescriptor.install-name-tool.log"
  if ! install_name_tool "$@" 2>"${diagnostics}"; then
    cat "${diagnostics}" >&2
    return 1
  fi
}

bundled_install_name() {
  local dependency="$1" relative basename directory
  case "${dependency}" in
    */*.framework/*)
      relative="$(printf '%s\n' "${dependency}" | sed -E 's|^.*/([^/]+\.framework/.*)$|\1|')"
      if [ -e "${APP_PATH}/Contents/Frameworks/${relative}" ]; then
        printf '@executable_path/../Frameworks/%s\n' "${relative}"
        return 0
      fi
      ;;
  esac

  basename="${dependency##*/}"
  for directory in "" "gstreamer/"; do
    if [ -e "${APP_PATH}/Contents/Frameworks/${directory}${basename}" ]; then
      printf '@executable_path/../Frameworks/%s%s\n' "${directory}" "${basename}"
      return 0
    fi
  done
  return 1
}

relocate_bundle_dependencies() {
  local binary dependency replacement id_lines relative
  while IFS= read -r -d '' binary; do
    LC_ALL=C file "${binary}" | grep -q 'Mach-O' || continue

    relative="${binary#"${APP_PATH}/"}"
    case "${relative}" in
      Contents/Frameworks/*)
        id_lines="$(otool -D "${binary}" | wc -l | tr -d ' ')"
        if [ "${id_lines}" -gt 1 ]; then
          install_name_tool_quiet -id \
            "@executable_path/../Frameworks/${relative#Contents/Frameworks/}" "${binary}"
        fi
        ;;
    esac

    while IFS= read -r dependency; do
      case "${dependency}" in
        /usr/lib/* | /System/Library/* | @rpath/* | @loader_path/* | @executable_path/*)
          continue
          ;;
        /*)
          replacement="$(bundled_install_name "${dependency}")" || {
            echo "Error: ${relative} links to a dependency that is not bundled: ${dependency}" >&2
            return 1
          }
          install_name_tool_quiet -change "${dependency}" "${replacement}" "${binary}"
          ;;
        *)
          echo "Error: ${relative} has an unsupported dependency path: ${dependency}" >&2
          return 1
          ;;
      esac
    done < <(otool -L "${binary}" | tail -n +2 | awk '{print $1}')
  done < <(find "${APP_PATH}" -type f -print0)
  return 0
}

sign_nested_code() {
  local file diagnostics="${BUILD_DIR}/.iDescriptor.codesign.log"
  local -a options=(--force)
  if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
    options+=(--options runtime --timestamp)
  fi
  while IFS= read -r -d '' file; do
    if LC_ALL=C file "${file}" | grep -q 'Mach-O'; then
      if ! codesign "${options[@]}" --sign "${CODESIGN_IDENTITY}" "${file}" 2>"${diagnostics}"; then
        cat "${diagnostics}" >&2
        return 1
      fi
    fi
  done < <(find "${APP_PATH}" -type f -print0)
  if ! codesign "${options[@]}" --sign "${CODESIGN_IDENTITY}" "${APP_PATH}" 2>"${diagnostics}"; then
    cat "${diagnostics}" >&2
    return 1
  fi
}

bundle_dependencies_valid() {
  local binary dependency resolved
  while IFS= read -r -d '' binary; do
    LC_ALL=C file "${binary}" | grep -q 'Mach-O' || continue
    while IFS= read -r dependency; do
      case "${dependency}" in
        /usr/lib/* | /System/Library/*) continue ;;
        @rpath/*)
          resolved="${APP_PATH}/Contents/Frameworks/${dependency#@rpath/}"
          ;;
        @loader_path/*)
          resolved="$(dirname "${binary}")/${dependency#@loader_path/}"
          ;;
        @executable_path/*)
          resolved="${APP_PATH}/Contents/MacOS/${dependency#@executable_path/}"
          ;;
        *)
          echo "Error: ${binary} links outside the bundle: ${dependency}" >&2
          return 1
          ;;
      esac
      [ -e "${resolved}" ] || {
        echo "Error: ${binary} has an unresolved dependency: ${dependency}" >&2
        return 1
      }
    done < <(otool -L "${binary}" | tail -n +2 | awk '{print $1}')
  done < <(find "${APP_PATH}" -type f -print0)
  return 0
}

write_linkmap() {
  local final_dylibs original_count final_count map_lines src dst
  local temporary_map="${LINKMAP_STAMP}.tmp"
  final_dylibs="$(dylib_paths "${APP_PATH}/Contents/MacOS/iDescriptor")"
  original_count="$(printf '%s\n' "${ORIGINAL_DYLIBS}" | awk 'NF { n++ } END { print n + 0 }')"
  final_count="$(printf '%s\n' "${final_dylibs}" | awk 'NF { n++ } END { print n + 0 }')"
  if [ "${original_count}" -eq 0 ] || [ "${original_count}" -ne "${final_count}" ]; then
    rm -f "${temporary_map}"
    return 0
  fi

  : >"${temporary_map}"
  while IFS=$'\t' read -r src dst; do
    if [ -n "${src}" ] && [ -n "${dst}" ]; then
      printf '%s\t%s\n' "${src}" "${dst}" >>"${temporary_map}"
    fi
  done < <(paste <(printf '%s\n' "${ORIGINAL_DYLIBS}") <(printf '%s\n' "${final_dylibs}"))
  map_lines="$(awk 'NF { n++ } END { print n + 0 }' "${temporary_map}")"
  if [ "${map_lines}" -eq "${original_count}" ]; then
    mv "${temporary_map}" "${LINKMAP_STAMP}"
  else
    rm -f "${temporary_map}"
  fi
}

# Replace only the main executable. The last full stage recorded the exact
# original -> deployed path mapping; replay it when the new binary links the
# same dependencies. Any added, removed, or differently-provided dependency
# falls back to a full stage.
try_incremental_stage() {
  local old_bin new_list src dst map_count new_count
  local -a changes=()

  old_bin="${APP_PATH}/Contents/MacOS/iDescriptor"
  [ -f "${old_bin}" ] || return 1
  [ -f "${LINKMAP_STAMP}" ] || return 1
  new_list="$(dylib_paths "${CARGO_EXECUTABLE}")"
  [ -n "${new_list}" ] || return 1
  map_count="$(awk 'NF { n++ } END { print n + 0 }' "${LINKMAP_STAMP}")"
  new_count="$(printf '%s\n' "${new_list}" | awk 'NF { n++ } END { print n + 0 }')"
  [ "${map_count}" -gt 0 ] && [ "${map_count}" -eq "${new_count}" ] || return 1

  while IFS= read -r src; do
    [ -n "${src}" ] || continue
    dst="$(awk -F '\t' -v p="${src}" '$1 == p { print $2; exit }' "${LINKMAP_STAMP}")"
    [ -n "${dst}" ] || return 1
    [ "${src}" = "${dst}" ] || changes+=(-change "${src}" "${dst}")
  done <<<"${new_list}"

  cp "${CARGO_EXECUTABLE}" "${old_bin}" || return 1
  chmod +x "${old_bin}" || return 1
  if ((${#changes[@]})); then
    install_name_tool "${changes[@]}" "${old_bin}" || return 1
  fi
  if ! otool -l "${old_bin}" | awk '/cmd LC_RPATH/ { getline; getline; if ($0 ~ /@executable_path\/\.\.\/Frameworks/) found = 1 } END { exit(found ? 0 : 1) }'; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${old_bin}" || return 1
  fi

  if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "${MACOS_SIGNING_IDENTITY}" "${APP_PATH}" || return 1
  else
    codesign --force --sign - "${APP_PATH}" || return 1
  fi
  codesign --verify --deep --strict "${APP_PATH}" >/dev/null 2>&1 || return 1
  return 0
}

# A staged bundle is only reusable when macdeployqt produced the artifacts the
# app needs to start. An interrupted deployment can leave a structurally valid
# but incomplete bundle whose ad-hoc signature still verifies.
bundle_is_complete() {
  local file
  for file in \
    "Contents/MacOS/iDescriptor" \
    "Contents/Frameworks/libunicorn.2.dylib" \
    "Contents/Frameworks/gstreamer/libgstvideocrop.dylib" \
    "Contents/PlugIns/platforms/libqcocoa.dylib" \
    "Contents/PlugIns/styles/libqmacstyle.dylib" \
    "Contents/PlugIns/imageformats/libqjpeg.dylib" \
    "Contents/PlugIns/tls/libqsecuretransportbackend.dylib"; do
    [ -f "${APP_PATH}/${file}" ] || return 1
  done
  [ -d "${APP_PATH}/Contents/Frameworks/QtCore.framework" ] || return 1
  [ -d "${APP_PATH}/Contents/Resources/qml/QtQuick" ] || return 1
  [ -n "$(find "${APP_PATH}/Contents/PlugIns/quick" -type f -print -quit 2>/dev/null)" ] || return 1
  for framework in \
    QtCore QtGui QtQml QtQuick QtQuickControls2 QtMultimedia QtMultimediaQuick \
    QtLocation QtPositioning QtPositioningQuick QtSvg QtQuickTimeline \
    QtQuickTimelineBlendTrees; do
    [ -f "${APP_PATH}/Contents/Frameworks/${framework}.framework/Versions/A/${framework}" ] \
      || return 1
  done
  return 0
}

BUNDLE_FINGERPRINT="$(bundle_fingerprint)"
BINARY_HASH="$(binary_hash "${CARGO_EXECUTABLE}")"
if [ "${APP_ONLY}" = "1" ] && [ -d "${APP_PATH}" ] && bundle_is_complete \
   && [ -f "${STAMP_FILE}" ] && [ -f "${BINARY_STAMP}" ] \
   && [ "$(cat "${STAMP_FILE}")" = "${BUNDLE_FINGERPRINT}" ]; then
  if [ "$(cat "${BINARY_STAMP}")" = "${BINARY_HASH}" ] \
     && [ -f "${APP_PATH}/Contents/MacOS/iDescriptor" ] \
     && codesign --verify --deep --strict "${APP_PATH}" >/dev/null 2>&1; then
    echo "iDescriptor.app is up to date; skipping staging, macdeployqt and codesign"
    exit 0
  fi
  echo "binary changed or signature invalid; updating the staged executable in place"
  if try_incremental_stage; then
    printf '%s\n' "${BINARY_HASH}" > "${BINARY_STAMP}"
    echo "iDescriptor.app updated in place (no macdeployqt)"
    exit 0
  fi
  echo "incremental update not possible; falling back to a full stage"
fi

# Never leave a previous stamp behind: if this stage fails, the next run must
# rebuild instead of trusting a half-written bundle.
ORIGINAL_DYLIBS="$(dylib_paths "${CARGO_EXECUTABLE}")"
rm -f "${STAMP_FILE}" "${BINARY_STAMP}" "${LINKMAP_STAMP}"
# Build into a private directory and publish it only after it is complete and
# signed. An interrupted run leaves the previous bundle untouched, and a
# launch can never observe a half-deployed app.
rm -f "${STAMP_FILE}" "${BINARY_STAMP}"
rm -rf "${STAGE_PATH}"
APP_PATH="${STAGE_PATH}"
mkdir -p "${APP_PATH}/Contents/MacOS" "${APP_PATH}/Contents/Resources" "${APP_PATH}/Contents/Frameworks"
cp "${CARGO_EXECUTABLE}" "${APP_PATH}/Contents/MacOS/iDescriptor"
chmod +x "${APP_PATH}/Contents/MacOS/iDescriptor"

# ipatool loads Unicorn dynamically for SAP request signing.
UNICORN_DYLIB="$(brew --prefix unicorn)/lib/libunicorn.2.dylib"
if [ ! -f "${UNICORN_DYLIB}" ]; then
  echo "Error: Unicorn library not found at ${UNICORN_DYLIB}"
  exit 1
fi
cp -L "${UNICORN_DYLIB}" "${APP_PATH}/Contents/Frameworks/libunicorn.2.dylib"
install_name_tool_quiet -id "@rpath/libunicorn.2.dylib" "${APP_PATH}/Contents/Frameworks/libunicorn.2.dylib"
cp "packaging/macos/dmg/Info.plist" "${APP_PATH}/Contents/Info.plist"
cp "packaging/shared/resources/app-icon/icon.icns" "${APP_PATH}/Contents/Resources/iDescriptor.icns"
plutil -replace CFBundleShortVersionString -string "${VERSION#v}" "${APP_PATH}/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${VERSION#v}" "${APP_PATH}/Contents/Info.plist"

GST_PLUGIN_DIR="${APP_PATH}/Contents/Frameworks/gstreamer"
mkdir -p "${GST_PLUGIN_DIR}"

PLUGINS=(
  "libgstapp"
  "libgstaudioconvert"
  "libgstaudioresample"
  "libgstautodetect"
  "libgstavi"
  "libgstcoreelements"
  "libgstimagefreeze"
  "libgstjpeg"
  "libgstlevel"
  "libgstlibav"
  "libgstosxaudio"
  "libgstplayback"
  "libgstvideobox"
  "libgstvideofilter"
  "libgstvideocrop"
  "libgstvideoparsersbad"
  "libgstvolume"
  "libgstvideoconvertscale"
  "libgstvideorate"
  # GL plugins
  "libgstopengl"
  "libgstqml6"
)

# Copy GStreamer plugins; the qml6 sink may come from build.sh's local build.
for plugin in "${PLUGINS[@]}"; do
  plugin_source="${BREW_PREFIX}/lib/gstreamer-1.0/${plugin}.dylib"
  if [ "${plugin}" = "libgstqml6" ]; then
    plugin_source="${GST_QML6_PLUGIN_SOURCE}"
  fi
  cp "${plugin_source}" "${GST_PLUGIN_DIR}/"
done

# Copy gst-plugin-scanner
cp "${BREW_PREFIX}/opt/gstreamer/libexec/gstreamer-1.0/gst-plugin-scanner" "${APP_PATH}/Contents/Frameworks/"

# Bundle libjxl_cms.
# For some reason libjxl_cms is not bundled by macdeployqt, so we do it manually.
LIBJXL_CMS_PATH="$(find "${BREW_PREFIX}/lib" -name 'libjxl_cms.*.dylib' -print -quit)"
if [ -z "${LIBJXL_CMS_PATH}" ]; then
  echo "Error: libjxl_cms was not found under ${BREW_PREFIX}/lib"
  exit 1
fi
LIBJXL_CMS_NAME="$(basename "${LIBJXL_CMS_PATH}")"
cp "${LIBJXL_CMS_PATH}" "${APP_PATH}/Contents/Frameworks/"
install_name_tool_quiet -id "@rpath/${LIBJXL_CMS_NAME}" "${APP_PATH}/Contents/Frameworks/${LIBJXL_CMS_NAME}"

# Add RPATH to main executable
ensure_rpath "${APP_PATH}/Contents/MacOS/iDescriptor" "@executable_path/../Frameworks"

# Bundle libsqlite3 - if not done macOS tries to load sqlite from system libs
cp "${BREW_PREFIX}/opt/sqlite/lib/libsqlite3.dylib" "${APP_PATH}/Contents/Frameworks/"
install_name_tool_quiet -change /usr/lib/libsqlite3.dylib @rpath/libsqlite3.dylib "${APP_PATH}/Contents/MacOS/iDescriptor"

# Copy GStreamer + GLib core libraries
GST_LIBS=(
  "libgstreamer-1.0.0.dylib"
  "libgstbase-1.0.0.dylib"
  "libgstaudio-1.0.0.dylib"
  "libgstvideo-1.0.0.dylib"
  "libgstapp-1.0.0.dylib"
  "libgstpbutils-1.0.0.dylib"
  "libgsttag-1.0.0.dylib"
  "libgstriff-1.0.0.dylib"
  "libgstcodecparsers-1.0.0.dylib"
  "libgstcodecs-1.0.0.dylib"
  "libgstrtp-1.0.0.dylib"
  "libgstsdp-1.0.0.dylib"
  "libglib-2.0.0.dylib"
  "libgobject-2.0.0.dylib"
  "libgmodule-2.0.0.dylib"
  "libgio-2.0.0.dylib"
  "libgthread-2.0.0.dylib"
  "libgstgl-1.0.0.dylib"
)

FRAMEWORKS_DIR="${APP_PATH}/Contents/Frameworks"

for lib in "${GST_LIBS[@]}"; do
  if [ -f "${BREW_PREFIX}/lib/${lib}" ]; then
    cp "${BREW_PREFIX}/lib/${lib}" "${FRAMEWORKS_DIR}/"
    install_name_tool_quiet -id "@rpath/${lib}" "${FRAMEWORKS_DIR}/${lib}"
    echo "Fixed rpath for ${lib}"
  fi
done

# Copy FFmpeg libraries
FFMPEG_LIB_DIR="${BREW_PREFIX}/opt/ffmpeg/lib"
FFMPEG_LIBS=(
  "libavformat"
  "libavcodec"
  "libavutil"
  "libswscale"
  "libavfilter"
)

for lib_base in "${FFMPEG_LIBS[@]}"; do
  # Use find to get the full versioned filename
  lib_path=$(find "${FFMPEG_LIB_DIR}" -name "${lib_base}.*.dylib" -print -quit)
  if [ -f "$lib_path" ]; then
    lib_name=$(basename "$lib_path")
    cp "$lib_path" "${FRAMEWORKS_DIR}/"
    #These maybe unneeded, macdeployqt already does this but just in case
    install_name_tool_quiet -id "@rpath/${lib_name}" "${FRAMEWORKS_DIR}/${lib_name}"
    echo "Fixed rpath for ${lib_name}"
  else
    echo "Warning: ${lib_base} library not found in ${FFMPEG_LIB_DIR}"
  fi
done

# Homebrew ships dylibs read-only; make the staged copies writable so
# macdeployqt's strip pass does not fail on them.
chmod -R u+w "${APP_PATH}"
# A new bundle needs two passes with split Homebrew Qt prefixes: the first
# discovers and copies QML plugins, while the second resolves the framework
# dependencies of those newly copied plugins. The completeness and Mach-O
# closure checks below reject any bundle that either pass failed to finish.
MACDEPLOYQT_FIRST_LOG="${BUILD_DIR}/.iDescriptor.app.macdeployqt-first.log"
if ! macdeployqt "${APP_PATH}" "${macdeployqt_args[@]}" >"${MACDEPLOYQT_FIRST_LOG}" 2>&1; then
  cat "${MACDEPLOYQT_FIRST_LOG}" >&2
  exit 1
fi
macdeployqt "${APP_PATH}" "${macdeployqt_args[@]}"

relocate_bundle_dependencies
sign_nested_code

if ! bundle_is_complete; then
  echo "Error: staged bundle is incomplete (macdeployqt did not deploy required plugins); refusing to publish ${APP_PATH}" >&2
  exit 1
fi
bundle_dependencies_valid \
  || { echo "Error: staged bundle has unresolved dependencies: ${APP_PATH}" >&2; exit 1; }
codesign --verify --deep --strict "${APP_PATH}" >/dev/null 2>&1 \
  || { echo "Error: code signature verification failed for ${APP_PATH}" >&2; exit 1; }

rm -rf "${OLD_APP_PATH}"
if [ -d "${FINAL_APP_PATH}" ]; then
  mv "${FINAL_APP_PATH}" "${OLD_APP_PATH}"
fi
mv "${APP_PATH}" "${FINAL_APP_PATH}"
APP_PATH="${FINAL_APP_PATH}"
rm -rf "${OLD_APP_PATH}"

codesign --verify --deep --strict "${APP_PATH}" >/dev/null 2>&1 \
  || { echo "Error: code signature verification failed after publishing ${APP_PATH}" >&2; exit 1; }
bundle_dependencies_valid \
  || { echo "Error: published bundle has unresolved dependencies: ${APP_PATH}" >&2; exit 1; }

write_linkmap
printf '%s\n' "${BUNDLE_FINGERPRINT}" > "${STAMP_FILE}"
printf '%s\n' "${BINARY_HASH}" > "${BINARY_STAMP}"

if [ "${APP_ONLY}" = "1" ]; then
  echo "Skipping DMG (IDESCRIPTOR_APP_ONLY=1): ${APP_PATH}"
  exit 0
fi

DMG_NAME="iDescriptor-${VERSION}-${PLATFORM_SUFFIX}.dmg"
rm -f "${BUILD_DIR}/${DMG_NAME}"

create-dmg \
  --volname "iDescriptor" \
  --volicon "packaging/shared/resources/app-icon/icon.icns" \
  --window-pos 200 120 \
  --window-size 600 400 \
  --icon-size 100 \
  --icon "iDescriptor.app" 175 190 \
  --hide-extension "iDescriptor.app" \
  --app-drop-link 425 190 \
  "${BUILD_DIR}/${DMG_NAME}" \
  "${APP_PATH}"

if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "${MACOS_SIGNING_IDENTITY}" "${BUILD_DIR}/${DMG_NAME}"
fi
