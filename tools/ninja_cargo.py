#!/usr/bin/env python3
"""Cargo <-> Ninja bridge with exact depfile generation.

Invokes `cargo build` under the configured toolchain environment, translates
Cargo's `.d` dep-info into a Ninja-compatible `depfile` covering workspace
manifests and embedded resources, and stages the output executable.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import subprocess
import sys
from pathlib import Path


def parse_cargo_depfile(depfile_path: Path) -> list[str]:
    if not depfile_path.is_file():
        return []
    text = depfile_path.read_text(encoding="utf-8", errors="replace")
    deps: list[str] = []
    seen: set[str] = set()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or ":" not in line:
            continue
        # Only parse lines that start at column 0 (target: dep1 dep2 ...)
        if raw_line[0].isspace():
            continue
        _, rhs = line.split(":", 1)
        # Cargo escapes spaces in paths with `\ `; shlex in POSIX mode handles it.
        try:
            tokens = shlex.split(rhs, posix=True)
        except ValueError:
            tokens = rhs.split()
        for tok in tokens:
            if tok and tok not in seen and os.path.exists(tok):
                seen.add(tok)
                deps.append(tok)
    return deps


def escape_depfile_path(path_str: str) -> str:
    return path_str.replace("\\", "\\\\").replace(" ", "\\ ").replace("#", "\\#")


def write_ninja_depfile(depfile_out: Path, target_out: Path, deps: list[str]) -> None:
    depfile_out.parent.mkdir(parents=True, exist_ok=True)
    escaped_target = escape_depfile_path(str(target_out))
    escaped_deps = " ".join(escape_depfile_path(d) for d in deps)
    depfile_out.write_text(f"{escaped_target}: {escaped_deps}\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--profile", choices=["debug", "release"], required=True)
    parser.add_argument("--target-dir", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--depfile", required=True)
    parser.add_argument("--env-file", required=True)
    parser.add_argument("cargo_args", nargs="*")
    args = parser.parse_args()

    root = Path(args.root).resolve()
    target_dir = Path(args.target_dir).resolve()
    out_bin = Path(args.out)
    depfile_out = Path(args.depfile)
    env_data = json.loads(Path(args.env_file).read_text(encoding="utf-8"))

    env = os.environ.copy()
    for key, value in env_data.get("cargo_env", {}).items():
        if value is not None:
            env[key] = str(value)

    cargo_bin = env_data.get("cargo_bin", "cargo")
    cmd = [cargo_bin, "build"]
    if args.profile == "release":
        cmd.append("--release")
    cmd.extend(args.cargo_args)

    res = subprocess.run(cmd, cwd=str(root), env=env)
    if res.returncode != 0:
        return res.returncode

    exe_name = "idescriptor.exe" if sys.platform == "win32" else "idescriptor"
    built_bin = target_dir / args.profile / exe_name
    if not built_bin.is_file():
        print(f"ninja_cargo.py: expected binary not found: {built_bin}", file=sys.stderr)
        return 1

    out_bin.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = out_bin.with_suffix(".tmp")
    shutil.copy2(built_bin, tmp_out)
    os.chmod(tmp_out, 0o755)
    os.replace(tmp_out, out_bin)
    # Guarantee mtime(out_bin) >= max(mtime(inputs)) so Ninja marks this edge
    # clean on the next no-op invocation even when Cargo reused a cached binary.
    os.utime(out_bin, None)

    cargo_d = target_dir / args.profile / "idescriptor.d"
    deps = parse_cargo_depfile(cargo_d)
    extra_manifests = [
        root / "Cargo.toml",
        root / "Cargo.lock",
        root / "build.rs",
        root / "lib/macros/Cargo.toml",
        root / "lib/zupdater/Cargo.toml",
        root / "lib/idescriptor-cpp-build/Cargo.toml",
        root / "lib/idescriptor-resources/Cargo.toml",
        root / "lib/idevice-rs/idevice/Cargo.toml",
    ]
    seen = set(deps)
    for manifest in extra_manifests:
        m_str = str(manifest)
        if manifest.is_file() and m_str not in seen:
            seen.add(m_str)
            deps.append(m_str)

    # Cargo's top-level .d file omits files read inside sub-crate proc-macros
    # (`qrc!` in idescriptor-resources); include resource & UI trees explicitly.
    resource_roots = [root / "resources", root / "translations", root / "DeveloperDiskImages.json"]
    if args.profile == "release":
        resource_roots.append(root / "src/ui")
    for r_root in resource_roots:
        if r_root.is_file():
            s = str(r_root)
            if s not in seen:
                seen.add(s)
                deps.append(s)
        elif r_root.is_dir():
            for dirpath, _, filenames in os.walk(r_root):
                for fname in filenames:
                    fpath = os.path.join(dirpath, fname)
                    if fpath not in seen:
                        seen.add(fpath)
                        deps.append(fpath)

    write_ninja_depfile(depfile_out, out_bin, deps)
    return 0


if __name__ == "__main__":
    sys.exit(main())
