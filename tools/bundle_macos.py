#!/usr/bin/env python3
"""Atomic macOS bundle, GStreamer qml6, Qt deployment, and incremental codesign actions.

Invoked by fine-grained Ninja rules in `out/<Config>/build.ninja`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

REQUIRED_FRAMEWORKS = [
    "QtCore",
    "QtGui",
    "QtQml",
    "QtQuick",
    "QtQuickControls2",
    "QtMultimedia",
    "QtMultimediaQuick",
    "QtLocation",
    "QtPositioning",
    "QtPositioningQuick",
    "QtSvg",
    "QtQuickTimeline",
    "QtQuickTimelineBlendTrees",
]

REQUIRED_PLUGINS = [
    "Contents/PlugIns/platforms/libqcocoa.dylib",
    "Contents/PlugIns/styles/libqmacstyle.dylib",
    "Contents/PlugIns/imageformats/libqjpeg.dylib",
    "Contents/PlugIns/tls/libqsecuretransportbackend.dylib",
    "Contents/Frameworks/libunicorn.2.dylib",
    "Contents/Frameworks/gstreamer/libgstvideocrop.dylib",
    "Contents/Frameworks/gstreamer/libgstqml6.dylib",
]


def run_checked(cmd: list[str], env: dict[str, str] | None = None, cwd: str | None = None) -> str:
    proc = subprocess.run(cmd, env=env, cwd=cwd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(f"Command failed ({proc.returncode}): {' '.join(cmd)}\n")
        if proc.stdout:
            sys.stderr.write(proc.stdout)
        if proc.stderr:
            sys.stderr.write(proc.stderr)
        raise SystemExit(proc.returncode)
    return proc.stdout


def is_macho(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open("rb") as f:
            magic = f.read(4)
    except OSError:
        return False
    return magic in {
        b"\xfe\xed\xfa\xce",
        b"\xce\xfa\xed\xfe",
        b"\xfe\xed\xfa\xcf",
        b"\xcf\xfa\xed\xfe",
        b"\xca\xfe\xba\xbe",
        b"\xbe\xba\xfe\xca",
    }


def otool_deps(binary: Path) -> list[str]:
    out = run_checked(["otool", "-L", str(binary)])
    deps: list[str] = []
    for line in out.splitlines()[1:]:
        stripped = line.strip()
        if stripped:
            deps.append(stripped.split(" (", 1)[0].strip())
    return deps


def otool_id(binary: Path) -> str | None:
    out = run_checked(["otool", "-D", str(binary)])
    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    return lines[1] if len(lines) >= 2 else None


def has_rpath(binary: Path, expected: str) -> bool:
    out = run_checked(["otool", "-l", str(binary)])
    lines = out.splitlines()
    for idx, line in enumerate(lines):
        if "cmd LC_RPATH" in line and idx + 2 < len(lines):
            if expected in lines[idx + 2]:
                return True
    return False


def cmd_plist(args: argparse.Namespace) -> int:
    src = Path(args.src)
    dst = Path(args.dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(".tmp")
    shutil.copy2(src, tmp)
    os.chmod(tmp, 0o644)
    version = args.version.lstrip("v")
    run_checked(["plutil", "-replace", "CFBundleShortVersionString", "-string", version, str(tmp)])
    run_checked(["plutil", "-replace", "CFBundleVersion", "-string", version, str(tmp)])
    os.replace(tmp, dst)
    os.utime(dst, None)
    return 0


def cmd_copy_file(args: argparse.Namespace) -> int:
    src = Path(args.src).resolve() if args.deref else Path(args.src)
    dst = Path(args.dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.parent / f".{dst.name}.tmp"
    shutil.copy2(src, tmp)
    mode = 0o755 if args.executable else 0o644
    os.chmod(tmp, mode)
    if args.install_id:
        run_checked(["install_name_tool", "-id", args.install_id, str(tmp)])
    os.replace(tmp, dst)
    os.utime(dst, None)
    return 0


def stale_brew_refs_in_file(path: Path, brew_prefix: str) -> list[str]:
    if not path.is_file():
        return []
    text = path.read_text(encoding="utf-8", errors="ignore")
    tokens = re.split(r"[\s\"';:,()<>=\\]+", text)
    missing: set[str] = set()
    for tok in tokens:
        for prefix in ("-isystem", "-iframework", "-I", "-L", "-F"):
            if tok.startswith(prefix) and len(tok) > len(prefix):
                tok = tok[len(prefix) :]
                break
        if tok.startswith(brew_prefix + "/") and not os.path.exists(tok):
            missing.add(tok)
    return sorted(missing)


def cmd_gst_qml6(args: argparse.Namespace) -> int:
    env_data = json.loads(Path(args.env_file).read_text(encoding="utf-8"))
    env = os.environ.copy()
    for k, v in env_data.get("cargo_env", {}).items():
        if v is not None:
            env[k] = str(v)

    gst_version = env_data["gst_version"]
    brew_prefix = env_data["brew_prefix"]
    target_dir = Path(env_data["target_dir"])
    gst_root = target_dir / f"gst-qml6-{gst_version}"
    gst_root.mkdir(parents=True, exist_ok=True)
    archive = gst_root / f"gst-plugins-good-{gst_version}.tar.xz"
    sha_file = gst_root / f"gst-plugins-good-{gst_version}.tar.xz.sha256sum"
    url = f"https://gstreamer.freedesktop.org/src/gst-plugins-good/{archive.name}"
    srcdir = gst_root / f"gst-plugins-good-{gst_version}"
    builddir = srcdir / "build-qml6"
    prefix_dir = gst_root / "prefix"
    built_plugin = builddir / "ext/qt6/libgstqml6.dylib"

    if not srcdir.joinpath("meson.build").is_file():
        if not archive.is_file():
            run_checked(["curl", "--fail", "--location", "--retry", "3", "-o", str(sha_file), f"{url}.sha256sum"])
            run_checked(["curl", "--fail", "--location", "--retry", "3", "-o", str(archive), url])
            run_checked(["shasum", "-a", "256", "--check", sha_file.name], cwd=str(gst_root))
        shutil.rmtree(srcdir, ignore_errors=True)
        run_checked(["tar", "-xf", str(archive), "-C", str(gst_root)])

    setup_flags = [
        f"--prefix={prefix_dir}",
        "--libdir=lib",
        "--auto-features=disabled",
        "-Dqt-method=qmake",
        "-Dqt6=enabled",
        "-Dqt5=disabled",
        "-Dtests=disabled",
        "-Dexamples=disabled",
        "-Dnls=disabled",
    ]
    ninja_file = builddir / "build.ninja"
    if ninja_file.is_file() and stale_brew_refs_in_file(ninja_file, brew_prefix):
        shutil.rmtree(builddir, ignore_errors=True)
    if not ninja_file.is_file():
        run_checked([env_data["meson_bin"], "setup", str(builddir), str(srcdir), *setup_flags], env=env)

    run_checked([env_data["ninja_bin"], "-C", str(builddir)], env=env)
    if not built_plugin.is_file():
        raise SystemExit(f"qml6 plugin missing after build: {built_plugin}")

    dst = Path(args.out)
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(".tmp")
    shutil.copy2(built_plugin, tmp)
    os.chmod(tmp, 0o755)
    os.replace(tmp, dst)
    os.utime(dst, None)
    return 0


def qml_imports_signature(ui_dir: Path) -> str:
    imports: set[str] = set()
    import_re = re.compile(r"^\s*import\s+(.+)$")
    for root_dir, _, files in os.walk(ui_dir):
        for fname in sorted(files):
            if not fname.endswith(".qml"):
                continue
            fpath = Path(root_dir) / fname
            for line in fpath.read_text(encoding="utf-8", errors="ignore").splitlines():
                m = import_re.match(line)
                if m:
                    imports.add(" ".join(m.group(1).split()))
    payload = "\n".join(sorted(imports)).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def bundle_is_structurally_complete(app_path: Path) -> bool:
    for rel in REQUIRED_PLUGINS:
        if not (app_path / rel).is_file():
            return False
    if not (app_path / "Contents/Resources/qml/QtQuick").is_dir():
        return False
    quick_dir = app_path / "Contents/PlugIns/quick"
    if not quick_dir.is_dir() or not any(p.is_file() for p in quick_dir.rglob("*")):
        return False
    for fw in REQUIRED_FRAMEWORKS:
        if not (app_path / f"Contents/Frameworks/{fw}.framework/Versions/A/{fw}").is_file():
            return False
    return True


def bundled_install_name(app_path: Path, dep: str) -> str | None:
    m = re.search(r"/([^/]+\.framework/.*)$", dep)
    if m:
        rel = m.group(1)
        if (app_path / "Contents/Frameworks" / rel).exists():
            return f"@executable_path/../Frameworks/{rel}"
    base = os.path.basename(dep)
    for sub in ("", "gstreamer/"):
        if (app_path / f"Contents/Frameworks/{sub}{base}").exists():
            return f"@executable_path/../Frameworks/{sub}{base}"
    return None


def relocate_macho_file(app_path: Path, binary: Path) -> None:
    os.chmod(binary, os.stat(binary).st_mode | 0o200)
    rel = binary.relative_to(app_path).as_posix()
    args: list[str] = []
    if rel.startswith("Contents/Frameworks/") and otool_id(binary) is not None:
        sub_rel = rel[len("Contents/Frameworks/") :]
        args.extend(["-id", f"@executable_path/../Frameworks/{sub_rel}"])
    for dep in otool_deps(binary):
        if dep.startswith(("/usr/lib/", "/System/Library/", "@rpath/", "@loader_path/", "@executable_path/")):
            continue
        if dep.startswith("/"):
            repl = bundled_install_name(app_path, dep)
            if not repl:
                raise SystemExit(f"Unbundled dependency in {rel}: {dep}")
            args.extend(["-change", dep, repl])
        else:
            raise SystemExit(f"Unsupported dependency path in {rel}: {dep}")
    if args:
        run_checked(["install_name_tool", *args, str(binary)])


def relocate_all_bundle_machos(app_path: Path) -> None:
    for binary in app_path.rglob("*"):
        if is_macho(binary):
            relocate_macho_file(app_path, binary)


def validate_bundle_closure(app_path: Path) -> None:
    for binary in app_path.rglob("*"):
        if not is_macho(binary):
            continue
        for dep in otool_deps(binary):
            if dep.startswith(("/usr/lib/", "/System/Library/")):
                continue
            if dep.startswith("@rpath/"):
                resolved = app_path / "Contents/Frameworks" / dep[len("@rpath/") :]
            elif dep.startswith("@loader_path/"):
                resolved = binary.parent / dep[len("@loader_path/") :]
            elif dep.startswith("@executable_path/"):
                resolved = app_path / "Contents/MacOS" / dep[len("@executable_path/") :]
            else:
                raise SystemExit(f"{binary} links outside bundle: {dep}")
            if not resolved.exists():
                raise SystemExit(f"{binary} has unresolved dependency: {dep} -> {resolved}")


def run_full_macdeployqt(app_path: Path, cargo_bin: Path, env_data: dict, linkmap_path: Path) -> None:
    main_dst = app_path / "Contents/MacOS/iDescriptor"
    main_dst.parent.mkdir(parents=True, exist_ok=True)
    original_deps = otool_deps(cargo_bin)

    shutil.copy2(cargo_bin, main_dst)
    os.chmod(main_dst, 0o755)
    init_changes: list[str] = []
    if not has_rpath(main_dst, "@executable_path/../Frameworks"):
        init_changes.extend(["-add_rpath", "@executable_path/../Frameworks"])
    if "/usr/lib/libsqlite3.dylib" in original_deps:
        init_changes.extend(["-change", "/usr/lib/libsqlite3.dylib", "@rpath/libsqlite3.dylib"])
    if init_changes:
        run_checked(["install_name_tool", *init_changes, str(main_dst)])

    for p in app_path.rglob("*"):
        if p.is_file() and not p.is_symlink():
            os.chmod(p, os.stat(p).st_mode | 0o200)

    macdeployqt = env_data["macdeployqt_bin"]
    qt_libpaths = [f"-libpath={p}/lib" for p in env_data["qt_prefixes"] if Path(f"{p}/lib").is_dir()]
    deploy_cmd = [macdeployqt, str(app_path), "-qmldir=src/ui", "-verbose=0", "-no-codesign", *qt_libpaths]
    run_checked(deploy_cmd, cwd=env_data["root"])
    run_checked(deploy_cmd, cwd=env_data["root"])

    relocate_all_bundle_machos(app_path)
    final_deps = otool_deps(main_dst)
    if len(original_deps) == len(final_deps):
        lines = [f"{src}\t{dst}" for src, dst in zip(original_deps, final_deps)]
        linkmap_path.parent.mkdir(parents=True, exist_ok=True)
        linkmap_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def try_replay_linkmap(cargo_bin: Path, main_dst: Path, linkmap_path: Path) -> bool:
    if not linkmap_path.is_file():
        return False
    mapping: dict[str, str] = {}
    for line in linkmap_path.read_text(encoding="utf-8").splitlines():
        if "\t" in line:
            s, d = line.split("\t", 1)
            mapping[s] = d
    new_deps = otool_deps(cargo_bin)
    if not new_deps or len(new_deps) != len(mapping):
        return False
    changes: list[str] = []
    for src in new_deps:
        dst = mapping.get(src)
        if not dst:
            return False
        if src != dst:
            changes.extend(["-change", src, dst])

    main_dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = main_dst.with_suffix(".tmp")
    shutil.copy2(cargo_bin, tmp)
    os.chmod(tmp, 0o755)
    if not has_rpath(tmp, "@executable_path/../Frameworks"):
        changes.extend(["-add_rpath", "@executable_path/../Frameworks"])
    if changes:
        run_checked(["install_name_tool", *changes, str(tmp)])
    os.replace(tmp, main_dst)
    return True


def sign_single_macho(path: Path, identity: str) -> None:
    cmd = ["codesign", "--force"]
    if identity != "-":
        cmd.extend(["--options", "runtime", "--timestamp"])
    cmd.extend(["--sign", identity, str(path)])
    run_checked(cmd)


def incremental_codesign(app_path: Path, identity: str, cache_path: Path) -> tuple[int, bool]:
    cache: dict[str, list[int]] = {}
    if cache_path.is_file():
        try:
            cache = json.loads(cache_path.read_text(encoding="utf-8"))
        except Exception:
            cache = {}

    main_rel = "Contents/MacOS/iDescriptor"
    nested_to_sign: list[Path] = []
    new_cache: dict[str, list[int]] = {}

    for p in app_path.rglob("*"):
        if not is_macho(p):
            continue
        rel = p.relative_to(app_path).as_posix()
        if rel == main_rel:
            continue
        st = p.stat()
        sig = [st.st_mtime_ns, st.st_size]
        if cache.get(rel) != sig:
            nested_to_sign.append(p)

    if nested_to_sign:
        for p in nested_to_sign:
            relocate_macho_file(app_path, p)
        workers = min(16, max(1, (os.cpu_count() or 4)))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futures = [pool.submit(sign_single_macho, p, identity) for p in nested_to_sign]
            for fut in futures:
                fut.result()

    # Record post-codesign stat of all nested Mach-O files so subsequent builds skip them.
    for p in app_path.rglob("*"):
        if not is_macho(p):
            continue
        rel = p.relative_to(app_path).as_posix()
        if rel == main_rel:
            continue
        st = p.stat()
        new_cache[rel] = [st.st_mtime_ns, st.st_size]

    main_bin = app_path / main_rel
    sign_single_macho(main_bin, identity)
    sign_single_macho(app_path, identity)

    cache_path.parent.mkdir(parents=True, exist_ok=True)
    cache_path.write_text(json.dumps(new_cache, sort_keys=True), encoding="utf-8")
    return len(nested_to_sign), True


def cmd_finalize(args: argparse.Namespace) -> int:
    env_data = json.loads(Path(args.env_file).read_text(encoding="utf-8"))
    root = Path(env_data["root"])
    app_path = Path(args.app)
    cargo_bin = Path(args.bin)
    state_dir = Path(args.state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)

    linkmap_path = state_dir / "linkmap.tsv"
    qml_sig_path = state_dir / "qml_imports.sig"
    env_sig_path = state_dir / "qt_env.sig"
    bin_sig_path = state_dir / "main_bin.sig"
    sign_cache_path = state_dir / "signed_cache.json"

    current_qml_sig = qml_imports_signature(root / "src/ui")
    current_env_sig = env_data["toolchain_hash"]
    bin_st = cargo_bin.stat()
    current_bin_sig = f"{bin_st.st_mtime_ns}:{bin_st.st_size}"
    identity = os.environ.get("MACOS_SIGNING_IDENTITY", "") or "-"

    need_full_qt = (
        not bundle_is_structurally_complete(app_path)
        or not qml_sig_path.is_file()
        or qml_sig_path.read_text(encoding="utf-8").strip() != current_qml_sig
        or not env_sig_path.is_file()
        or env_sig_path.read_text(encoding="utf-8").strip() != current_env_sig
    )

    main_dst = app_path / "Contents/MacOS/iDescriptor"

    active_cfg_path = app_path.parent / ".active_config"
    config_name = env_data.get("config_name", "")

    # Fast path for QML-only content edits in Debug: if Qt/QML imports, the
    # staged Rust binary, and every nested Mach-O in Contents/Frameworks &
    # PlugIns are unchanged, skip binary copy and codesign completely.
    if (
        not need_full_qt
        and main_dst.is_file()
        and (not config_name or (active_cfg_path.is_file() and active_cfg_path.read_text(encoding="utf-8").strip() == config_name))
        and bin_sig_path.is_file()
        and bin_sig_path.read_text(encoding="utf-8").strip() == current_bin_sig
        and sign_cache_path.is_file()
    ):
        cache = json.loads(sign_cache_path.read_text(encoding="utf-8"))
        any_nested_changed = False
        for p in app_path.rglob("*"):
            if not is_macho(p):
                continue
            rel = p.relative_to(app_path).as_posix()
            if rel == "Contents/MacOS/iDescriptor":
                continue
            st = p.stat()
            if cache.get(rel) != [st.st_mtime_ns, st.st_size]:
                any_nested_changed = True
                break
        if not any_nested_changed:
            stamp = Path(args.stamp)
            stamp.parent.mkdir(parents=True, exist_ok=True)
            stamp.write_text(f"{current_qml_sig}:{current_env_sig}:{current_bin_sig}\n", encoding="utf-8")
            os.utime(stamp, None)
            return 0

    did_full_qt = False
    if need_full_qt or not try_replay_linkmap(cargo_bin, main_dst, linkmap_path):
        run_full_macdeployqt(app_path, cargo_bin, env_data, linkmap_path)
        qml_sig_path.write_text(current_qml_sig + "\n", encoding="utf-8")
        env_sig_path.write_text(current_env_sig + "\n", encoding="utf-8")
        did_full_qt = True

    nested_signed, _ = incremental_codesign(app_path, identity, sign_cache_path)
    if did_full_qt or nested_signed > 0:
        validate_bundle_closure(app_path)

    run_checked(["codesign", "--verify", "--deep", "--strict", str(app_path)])
    bin_sig_path.write_text(current_bin_sig + "\n", encoding="utf-8")
    if config_name:
        active_cfg_path.write_text(config_name + "\n", encoding="utf-8")

    stamp = Path(args.stamp)
    stamp.parent.mkdir(parents=True, exist_ok=True)
    stamp.write_text(f"{current_qml_sig}:{current_env_sig}:{current_bin_sig}\n", encoding="utf-8")
    os.utime(stamp, None)
    return 0


def cmd_dmg(args: argparse.Namespace) -> int:
    app_path = Path(args.app)
    dmg_path = Path(args.out)
    dmg_path.parent.mkdir(parents=True, exist_ok=True)
    if dmg_path.exists():
        dmg_path.unlink()
    run_checked([
        "create-dmg",
        "--volname", "iDescriptor",
        "--volicon", args.icon,
        "--window-pos", "200", "120",
        "--window-size", "600", "400",
        "--icon-size", "100",
        "--icon", "iDescriptor.app", "175", "190",
        "--hide-extension", "iDescriptor.app",
        "--app-drop-link", "425", "190",
        str(dmg_path),
        str(app_path),
    ])
    identity = os.environ.get("MACOS_SIGNING_IDENTITY", "")
    if identity:
        run_checked(["codesign", "--force", "--timestamp", "--sign", identity, str(dmg_path)])
    os.utime(dmg_path, None)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_plist = sub.add_parser("plist")
    p_plist.add_argument("--src", required=True)
    p_plist.add_argument("--dst", required=True)
    p_plist.add_argument("--version", required=True)
    p_plist.set_defaults(func=cmd_plist)

    p_copy = sub.add_parser("copy")
    p_copy.add_argument("--src", required=True)
    p_copy.add_argument("--dst", required=True)
    p_copy.add_argument("--install-id", default="")
    p_copy.add_argument("--executable", action="store_true")
    p_copy.add_argument("--deref", action="store_true")
    p_copy.set_defaults(func=cmd_copy_file)

    p_qml6 = sub.add_parser("gst-qml6")
    p_qml6.add_argument("--env-file", required=True)
    p_qml6.add_argument("--out", required=True)
    p_qml6.set_defaults(func=cmd_gst_qml6)

    p_fin = sub.add_parser("finalize")
    p_fin.add_argument("--env-file", required=True)
    p_fin.add_argument("--app", required=True)
    p_fin.add_argument("--bin", required=True)
    p_fin.add_argument("--state-dir", required=True)
    p_fin.add_argument("--stamp", required=True)
    p_fin.set_defaults(func=cmd_finalize)

    p_dmg = sub.add_parser("dmg")
    p_dmg.add_argument("--app", required=True)
    p_dmg.add_argument("--icon", required=True)
    p_dmg.add_argument("--out", required=True)
    p_dmg.set_defaults(func=cmd_dmg)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
