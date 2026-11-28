#!/usr/bin/env python3
"""GN-style build graph generator for iDescriptor.

Probes the host toolchain once and emits self-regenerating Ninja build graphs in
`out/Debug/build.ninja` and `out/Release/build.ninja`.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

QT_FORMULAE = [
    "qtbase",
    "qtdeclarative",
    "qtsvg",
    "qtshadertools",
    "qttools",
    "qtmultimedia",
    "qtlocation",
    "qtpositioning",
    "qtquicktimeline",
    "qtserialport",
    "qt5compat",
]

GST_PLUGINS = [
    "libgstapp",
    "libgstaudioconvert",
    "libgstaudioresample",
    "libgstautodetect",
    "libgstavi",
    "libgstcoreelements",
    "libgstimagefreeze",
    "libgstjpeg",
    "libgstlevel",
    "libgstlibav",
    "libgstosxaudio",
    "libgstplayback",
    "libgstvideobox",
    "libgstvideofilter",
    "libgstvideocrop",
    "libgstvideoparsersbad",
    "libgstvolume",
    "libgstvideoconvertscale",
    "libgstvideorate",
    "libgstopengl",
]

GST_CORE_LIBS = [
    "libgstreamer-1.0.0.dylib",
    "libgstbase-1.0.0.dylib",
    "libgstaudio-1.0.0.dylib",
    "libgstvideo-1.0.0.dylib",
    "libgstapp-1.0.0.dylib",
    "libgstpbutils-1.0.0.dylib",
    "libgsttag-1.0.0.dylib",
    "libgstriff-1.0.0.dylib",
    "libgstcodecparsers-1.0.0.dylib",
    "libgstcodecs-1.0.0.dylib",
    "libgstrtp-1.0.0.dylib",
    "libgstsdp-1.0.0.dylib",
    "libglib-2.0.0.dylib",
    "libgobject-2.0.0.dylib",
    "libgmodule-2.0.0.dylib",
    "libgio-2.0.0.dylib",
    "libgthread-2.0.0.dylib",
    "libgstgl-1.0.0.dylib",
]

FFMPEG_BASES = [
    "libavformat",
    "libavcodec",
    "libavutil",
    "libswscale",
    "libavfilter",
]


def ninja_escape(path_str: str) -> str:
    return path_str.replace("$", "$$").replace(" ", "$ ").replace(":", "$:")


def write_if_different(path: Path, text: str, force_touch: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = text.encode("utf-8")
    if path.is_file() and path.read_bytes() == data:
        if force_touch:
            os.utime(path, None)
        return
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def find_tool(name: str, extra_dirs: list[str]) -> str | None:
    path_env = ":".join(extra_dirs + [os.environ.get("PATH", "")])
    return shutil.which(name, path=path_env)


def read_cargo_version(cargo_toml: Path) -> str:
    m = re.search(r'^version\s*=\s*"([^"]+)"', cargo_toml.read_text(encoding="utf-8"), re.M)
    if not m:
        raise SystemExit(f"Could not read version from {cargo_toml}")
    return m.group(1)


def probe_macos_toolchain(root: Path) -> dict:
    brew = find_tool("brew", ["/opt/homebrew/bin", "/usr/local/bin"])
    if not brew:
        raise SystemExit("Homebrew is required on macOS")
    brew_prefix = subprocess.check_output([brew, "--prefix"], text=True).strip()

    cargo_home = os.environ.get("CARGO_HOME", str(Path.home() / ".cargo"))
    extra_bins = [
        f"{cargo_home}/bin",
        f"{brew_prefix}/opt/qtbase/bin",
        f"{brew_prefix}/bin",
        f"{brew_prefix}/sbin",
    ]

    cargo_bin = find_tool("cargo", extra_bins)
    rustc_bin = find_tool("rustc", extra_bins)
    ninja_bin = find_tool("ninja", extra_bins)
    meson_bin = find_tool("meson", extra_bins)
    pkg_config_bin = find_tool("pkg-config", extra_bins) or find_tool("pkgconf", extra_bins)
    sccache_bin = find_tool("sccache", extra_bins)
    if not all([cargo_bin, rustc_bin, ninja_bin, meson_bin, pkg_config_bin]):
        raise SystemExit("Missing required build tools (cargo/rustc/ninja/meson/pkg-config)")

    sdkroot = os.environ.get("SDKROOT", "")
    if not sdkroot:
        sdkroot = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()

    qt_prefixes = [f"{brew_prefix}/opt/{f}" for f in QT_FORMULAE]
    qmake_bin = os.environ.get("QMAKE", "")
    if not qmake_bin:
        for cand in (f"{brew_prefix}/opt/qtbase/bin/qmake", f"{brew_prefix}/opt/qtbase/bin/qmake6"):
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                qmake_bin = cand
                break
    if not qmake_bin:
        raise SystemExit("qmake not found under qtbase")

    macdeployqt_bin = f"{brew_prefix}/opt/qtbase/bin/macdeployqt"
    if not os.path.isfile(macdeployqt_bin):
        raise SystemExit(f"macdeployqt not found at {macdeployqt_bin}")

    pkg_paths = [f"{brew_prefix}/lib/pkgconfig"]
    for f in ("openssl@3", "sqlite"):
        cand = f"{brew_prefix}/opt/{f}/lib/pkgconfig"
        if os.path.isdir(cand):
            pkg_paths.append(cand)
    extra_pkg = os.environ.get("IDESCRIPTOR_EXTRA_PKG_CONFIG_PATH", "")
    if extra_pkg:
        pkg_paths.extend(p for p in extra_pkg.split(":") if p)
    dedup_pkg = ":".join(dict.fromkeys(pkg_paths))

    env_for_pkg = os.environ.copy()
    env_for_pkg["PKG_CONFIG_PATH"] = dedup_pkg
    gst_version = subprocess.check_output(
        [pkg_config_bin, "--modversion", "gstreamer-1.0"], text=True, env=env_for_pkg
    ).strip()

    path_parts = list(dict.fromkeys(extra_bins + os.environ.get("PATH", "").split(":")))
    clean_path = ":".join(p for p in path_parts if p)

    target_dir_raw = os.environ.get("CARGO_TARGET_DIR", "target")
    target_dir = Path(target_dir_raw) if os.path.isabs(target_dir_raw) else (root / target_dir_raw)

    machine = platform.machine()
    arch = "arm64" if machine in ("arm64", "aarch64") else "x86_64"
    platform_suffix = "Apple_Silicon" if arch == "arm64" else "Apple_Intel"
    version = read_cargo_version(root / "Cargo.toml")

    jxl_matches = sorted(glob.glob(f"{brew_prefix}/lib/libjxl_cms.*.dylib"))
    if not jxl_matches:
        raise SystemExit(f"libjxl_cms.*.dylib not found in {brew_prefix}/lib")
    jxl_lib = jxl_matches[0]

    ffmpeg_libs: list[str] = []
    ffmpeg_dir = f"{brew_prefix}/opt/ffmpeg/lib"
    for base in FFMPEG_BASES:
        matches = sorted(glob.glob(f"{ffmpeg_dir}/{base}.*.dylib"))
        if matches:
            ffmpeg_libs.append(matches[0])

    unicorn_dylib = f"{brew_prefix}/opt/unicorn/lib/libunicorn.2.dylib"
    if not os.path.isfile(unicorn_dylib):
        raise SystemExit(f"Unicorn dylib not found at {unicorn_dylib}")

    brew_vers = subprocess.check_output([brew, "list", "--formula", "--versions"], text=True)
    toolchain_hash = hashlib.sha256(
        f"{sdkroot}\n{qmake_bin}\n{dedup_pkg}\n{gst_version}\n{brew_vers}".encode("utf-8")
    ).hexdigest()

    return {
        "root": str(root),
        "brew_prefix": brew_prefix,
        "cargo_bin": cargo_bin,
        "rustc_bin": rustc_bin,
        "ninja_bin": ninja_bin,
        "meson_bin": meson_bin,
        "sccache_bin": sccache_bin or "",
        "macdeployqt_bin": macdeployqt_bin,
        "qt_prefixes": qt_prefixes,
        "gst_version": gst_version,
        "target_dir": str(target_dir),
        "arch": arch,
        "platform_suffix": platform_suffix,
        "version": version,
        "jxl_lib": jxl_lib,
        "ffmpeg_libs": ffmpeg_libs,
        "unicorn_dylib": unicorn_dylib,
        "toolchain_hash": toolchain_hash,
        "base_cargo_env": {
            "PATH": clean_path,
            "SDKROOT": sdkroot,
            "QMAKE": qmake_bin,
            "PKG_CONFIG_PATH": dedup_pkg,
            "CMAKE_PREFIX_PATH": ":".join(qt_prefixes),
            "NINJA": ninja_bin,
            "IDESCRIPTOR_CPP_BACKEND": "ninja",
        },
    }


def emit_config(root: Path, config_name: str, tc: dict, is_regen: bool) -> None:
    is_release = config_name.lower() == "release"
    profile = "release" if is_release else "debug"
    out_dir = root / "out" / config_name
    out_dir.mkdir(parents=True, exist_ok=True)

    cargo_env = dict(tc["base_cargo_env"])
    use_sccache = os.environ.get("IDESCRIPTOR_USE_SCCACHE", "1") != "0"
    if use_sccache and tc["sccache_bin"]:
        if is_release and os.environ.get("IDESCRIPTOR_RUST_SCCACHE", "1") != "0":
            cargo_env["RUSTC_WRAPPER"] = tc["sccache_bin"]
        elif not is_release and os.environ.get("IDESCRIPTOR_RUST_SCCACHE", "0") == "1":
            cargo_env["RUSTC_WRAPPER"] = tc["sccache_bin"]

    env_payload = dict(tc)
    env_payload["config_name"] = config_name
    env_payload["cargo_env"] = cargo_env
    env_file = out_dir / "toolchain.env"
    write_if_different(env_file, json.dumps(env_payload, indent=2, sort_keys=True) + "\n")

    app_dir = root / "build/iDescriptor.app"
    # Note: Debug and Release share `build/iDescriptor.app` when built locally;
    # store bundle linkmap/sign state inside `build/.ninja-bundle-state` keyed
    # by active config so switching Debug <-> Release re-validates cleanly.
    bundle_state_dir = out_dir / "bundle_state"
    gen_gst_qml6 = out_dir / "gen/libgstqml6.dylib"
    staged_bin = out_dir / "bin/idescriptor"
    app_stamp = out_dir / "stamps/app_bundle.stamp"
    dmg_path = root / f"build/iDescriptor-{tc['version']}-{tc['platform_suffix']}.dmg"

    py = ninja_escape(sys.executable)
    r_esc = ninja_escape(str(root))
    out_esc = ninja_escape(str(out_dir))
    env_esc = ninja_escape(str(env_file))
    app_esc = ninja_escape(str(app_dir))

    ui_dirs: list[str] = []
    ui_qml_files: list[str] = []
    for dirpath, _, filenames in os.walk(root / "src/ui"):
        ui_dirs.append(ninja_escape(dirpath))
        for fn in sorted(filenames):
            if fn.endswith(".qml"):
                ui_qml_files.append(ninja_escape(os.path.join(dirpath, fn)))
    ui_dirs.sort()

    lines: list[str] = [
        f"# Auto-generated by tools/configure.py ({config_name}). Do not edit manually.",
        "ninja_required_version = 1.7",
        "",
        f"python3 = {py}",
        f"root = {r_esc}",
        f"out_dir = {out_esc}",
        f"env_file = {env_esc}",
        f"config = {config_name}",
        f"cargo_profile = {profile}",
        f"cargo_target_dir = {ninja_escape(tc['target_dir'])}",
        "",
        "rule regen",
        "  command = $python3 $root/tools/configure.py --config $config --regen",
        "  generator = 1",
        f"  description = GEN out/{config_name}/build.ninja",
        "",
        "rule gst_qml6",
        "  command = $python3 $root/tools/bundle_macos.py gst-qml6 --env-file $env_file --out $out",
        "  description = GST-QML6 $out",
        "",
        "rule cargo_bin",
        "  command = $python3 $root/tools/ninja_cargo.py --root $root --profile $cargo_profile --target-dir $cargo_target_dir --out $out --depfile $out.d --env-file $env_file",
        "  depfile = $out.d",
        "  deps = gcc",
        "  pool = console",
        f"  description = CARGO {profile} idescriptor",
        "",
        "rule gen_plist",
        f"  command = $python3 $root/tools/bundle_macos.py plist --src $in --dst $out --version {tc['version']}",
        "  description = PLIST $out",
        "",
        "rule copy_asset",
        "  command = $python3 $root/tools/bundle_macos.py copy --src $in --dst $out $extra_flags",
        "  description = BUNDLE $out",
        "",
        "rule finalize_bundle",
        f"  command = $python3 $root/tools/bundle_macos.py finalize --env-file $env_file --app {app_esc} --bin {ninja_escape(str(staged_bin))} --state-dir {ninja_escape(str(bundle_state_dir))} --stamp $out",
        "  description = CODESIGN & VERIFY build/iDescriptor.app",
        "",
        "rule build_dmg",
        f"  command = $python3 $root/tools/bundle_macos.py dmg --app {app_esc} --icon $root/packaging/shared/resources/app-icon/icon.icns --out $out",
        "  pool = console",
        "  description = DMG $out",
        "",
    ]

    regen_deps = [
        f"{r_esc}/tools/configure.py",
        f"{r_esc}/Cargo.toml",
        f"{r_esc}/lib/idescriptor-resources/Cargo.toml",
        f"{r_esc}/lib/idescriptor-cpp-build/Cargo.toml",
        *ui_dirs,
    ]
    lines.append(f"build build.ninja: regen | {' '.join(regen_deps)}")
    lines.append("")

    # 1. GStreamer qml6 plugin
    qml6_esc = ninja_escape(str(gen_gst_qml6))
    lines.append(f"build {qml6_esc}: gst_qml6 | $env_file $root/tools/bundle_macos.py")
    lines.append("")

    # 2. Rust executable
    bin_esc = ninja_escape(str(staged_bin))
    lines.append(
        f"build {bin_esc}: cargo_bin | $root/Cargo.toml $root/Cargo.lock $env_file $root/tools/ninja_cargo.py"
    )
    lines.append("")

    # 3. Individual .app bundle file edges
    bundle_assets: list[str] = []

    plist_dst = f"{app_esc}/Contents/Info.plist"
    lines.append(f"build {plist_dst}: gen_plist $root/packaging/macos/dmg/Info.plist | $root/Cargo.toml $root/tools/bundle_macos.py")
    bundle_assets.append(plist_dst)

    icon_dst = f"{app_esc}/Contents/Resources/iDescriptor.icns"
    lines.append(f"build {icon_dst}: copy_asset $root/packaging/shared/resources/app-icon/icon.icns | $root/tools/bundle_macos.py")
    lines.append("  extra_flags =")
    bundle_assets.append(icon_dst)

    unicorn_dst = f"{app_esc}/Contents/Frameworks/libunicorn.2.dylib"
    lines.append(f"build {unicorn_dst}: copy_asset {ninja_escape(tc['unicorn_dylib'])} | $root/tools/bundle_macos.py")
    lines.append("  extra_flags = --deref --executable --install-id @rpath/libunicorn.2.dylib")
    bundle_assets.append(unicorn_dst)

    sqlite_src = f"{tc['brew_prefix']}/opt/sqlite/lib/libsqlite3.dylib"
    sqlite_dst = f"{app_esc}/Contents/Frameworks/libsqlite3.dylib"
    lines.append(f"build {sqlite_dst}: copy_asset {ninja_escape(sqlite_src)} | $root/tools/bundle_macos.py")
    lines.append("  extra_flags = --executable --install-id @rpath/libsqlite3.dylib")
    bundle_assets.append(sqlite_dst)

    jxl_name = os.path.basename(tc["jxl_lib"])
    jxl_dst = f"{app_esc}/Contents/Frameworks/{ninja_escape(jxl_name)}"
    lines.append(f"build {jxl_dst}: copy_asset {ninja_escape(tc['jxl_lib'])} | $root/tools/bundle_macos.py")
    lines.append(f"  extra_flags = --executable --install-id @rpath/{jxl_name}")
    bundle_assets.append(jxl_dst)

    scanner_src = f"{tc['brew_prefix']}/opt/gstreamer/libexec/gstreamer-1.0/gst-plugin-scanner"
    scanner_dst = f"{app_esc}/Contents/Frameworks/gst-plugin-scanner"
    lines.append(f"build {scanner_dst}: copy_asset {ninja_escape(scanner_src)} | $root/tools/bundle_macos.py")
    lines.append("  extra_flags = --executable")
    bundle_assets.append(scanner_dst)

    for plugin in GST_PLUGINS:
        p_src = f"{tc['brew_prefix']}/lib/gstreamer-1.0/{plugin}.dylib"
        p_dst = f"{app_esc}/Contents/Frameworks/gstreamer/{plugin}.dylib"
        lines.append(f"build {p_dst}: copy_asset {ninja_escape(p_src)} | $root/tools/bundle_macos.py")
        lines.append("  extra_flags = --executable")
        bundle_assets.append(p_dst)

    qml6_bundle_dst = f"{app_esc}/Contents/Frameworks/gstreamer/libgstqml6.dylib"
    lines.append(f"build {qml6_bundle_dst}: copy_asset {qml6_esc} | $root/tools/bundle_macos.py")
    lines.append("  extra_flags = --executable")
    bundle_assets.append(qml6_bundle_dst)

    for gst_lib in GST_CORE_LIBS:
        l_src = f"{tc['brew_prefix']}/lib/{gst_lib}"
        if os.path.isfile(l_src):
            l_dst = f"{app_esc}/Contents/Frameworks/{gst_lib}"
            lines.append(f"build {l_dst}: copy_asset {ninja_escape(l_src)} | $root/tools/bundle_macos.py")
            lines.append(f"  extra_flags = --executable --install-id @rpath/{gst_lib}")
            bundle_assets.append(l_dst)

    for ff_src in tc["ffmpeg_libs"]:
        ff_name = os.path.basename(ff_src)
        ff_dst = f"{app_esc}/Contents/Frameworks/{ninja_escape(ff_name)}"
        lines.append(f"build {ff_dst}: copy_asset {ninja_escape(ff_src)} | $root/tools/bundle_macos.py")
        lines.append(f"  extra_flags = --executable --install-id @rpath/{ff_name}")
        bundle_assets.append(ff_dst)

    lines.append("")
    stamp_esc = ninja_escape(str(app_stamp))
    finalize_inputs = [bin_esc, *bundle_assets, *ui_qml_files, "$env_file", "$root/tools/bundle_macos.py"]
    lines.append(
        f"build {stamp_esc} | {app_esc}/Contents/MacOS/iDescriptor: finalize_bundle | {' '.join(finalize_inputs)}"
    )
    lines.append(f"build app: phony {stamp_esc}")
    lines.append(f"build bin: phony {bin_esc}")
    dmg_esc = ninja_escape(str(dmg_path))
    lines.append(f"build {dmg_esc}: build_dmg | {stamp_esc} $root/packaging/shared/resources/app-icon/icon.icns")
    lines.append(f"build dmg: phony {dmg_esc}")
    lines.append("")
    lines.append("default app")
    lines.append("")

    write_if_different(out_dir / "build.ninja", "\n".join(lines), force_touch=is_regen)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", choices=["Debug", "Release", "all"], default="all")
    parser.add_argument("--regen", action="store_true")
    args = parser.parse_args()

    root = Path(__file__).resolve().parent.parent
    if sys.platform != "darwin":
        raise SystemExit("tools/configure.py currently targets macOS host builds")

    tc = probe_macos_toolchain(root)
    configs = ["Debug", "Release"] if args.config == "all" else [args.config]
    for cfg in configs:
        emit_config(root, cfg, tc, is_regen=args.regen)
        if not args.regen:
            print(f"Configured out/{cfg}/build.ninja")
    return 0


if __name__ == "__main__":
    sys.exit(main())
