// SPDX-FileCopyrightText: 2025-2026 Uncore <https://github.com/uncor3>
// SPDX-License-Identifier: AGPL-3.0-or-later

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn emit_source_watch_paths(manifest_dir: &Path) {
    let source_dir = manifest_dir.join("src");
    for entry in walkdir::WalkDir::new(&source_dir) {
        let Ok(entry) = entry else {
            continue;
        };
        if !entry.file_type().is_file() {
            continue;
        }
        let extension = entry.path().extension().and_then(|ext| ext.to_str());
        let is_cpp_source = matches!(
            extension,
            Some("c" | "cc" | "cpp" | "cxx" | "h" | "hh" | "hpp")
        );
        if !is_cpp_source {
            if extension != Some("rs") {
                continue;
            }
            let Ok(source) = fs::read_to_string(entry.path()) else {
                continue;
            };
            if !source.contains("cpp!") && !source.contains("cpp_class!") {
                continue;
            }
        }
        println!("cargo:rerun-if-changed={}", entry.path().display());
    }
}

fn write_if_different(path: &Path, content: &[u8]) -> std::io::Result<bool> {
    if fs::read(path).is_ok_and(|existing| existing == content) {
        return Ok(false);
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, content)?;
    Ok(true)
}

fn ninja_escape(raw: &str) -> String {
    raw.replace('$', "$$")
        .replace(' ', "$ ")
        .replace(':', "$:")
}

fn shell_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\\''"))
}

fn find_ninja() -> Option<PathBuf> {
    if let Ok(explicit) = env::var("NINJA") {
        let candidate = PathBuf::from(explicit);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    if let Some(paths) = env::var_os("PATH") {
        for dir in env::split_paths(&paths) {
            let candidate = dir.join(if cfg!(windows) { "ninja.exe" } else { "ninja" });
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    for fallback in ["/opt/homebrew/bin/ninja", "/usr/local/bin/ninja", "/usr/bin/ninja"] {
        let candidate = PathBuf::from(fallback);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

fn resolve_cxx_compiler(target_os: &str) -> String {
    if let Ok(cxx) = env::var("CXX") {
        let trimmed = cxx.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
    }
    if target_os == "macos"
        && let Ok(out) = Command::new("xcrun").args(["-f", "clang++"]).output()
        && out.status.success()
    {
        let resolved = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !resolved.is_empty() {
            return resolved;
        }
    }
    "clang++".to_owned()
}

fn build_generated_cpp_with_ninja(
    manifest_dir: &Path,
    out_dir: &Path,
    target_os: &str,
    ninja_bin: &Path,
    cpp_flags: &[String],
) {
    let rust_cpp_dir = out_dir.join("rust_cpp");
    let emit_lines = env::var_os("IDESCRIPTOR_CPP_LINE_DIRECTIVES")
        .is_some_and(|val| val == "1");
    let generated = cpp_build::generate_units_to(
        manifest_dir,
        manifest_dir.join("src/main.rs"),
        &rust_cpp_dir,
        emit_lines,
    )
    .unwrap_or_else(|err| panic!("failed to generate rust-cpp units: {err}"));

    let pch_header = rust_cpp_dir.join("pch.hxx");
    let pch_content = r#"#pragma once
#include <stdint.h>
#include <stddef.h>
#include <new>
#include <cstdlib>
#include <type_traits>
#include <utility>
#include <memory>
#include <mutex>
#include <condition_variable>
#include <chrono>
#include <string>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariant>
#include <QVariantList>
#include <QVariantMap>
#include <QByteArray>
#include <QUrl>
#include <QImage>
#include <QRectF>
#include <QJSValue>
#include <QQmlEngine>
#include <QQmlApplicationEngine>
#include <QQuickItem>
#include <QQuickWindow>
#include "src/qmetaobject_rust.hpp"
"#;
    write_if_different(&pch_header, pch_content.as_bytes())
        .unwrap_or_else(|err| panic!("failed to write {}: {err}", pch_header.display()));

    let cxx = resolve_cxx_compiler(target_os);
    let mut flags = Vec::with_capacity(cpp_flags.len() + 4);
    if !cpp_flags.iter().any(|flag| flag.starts_with("-std=")) {
        flags.push("-std=c++17".to_owned());
    }
    flags.push("-fPIC".to_owned());
    flags.extend(cpp_flags.iter().cloned());
    if let Ok(sdkroot) = env::var("SDKROOT")
        && !sdkroot.is_empty()
        && !flags.iter().any(|flag| flag == "-isysroot")
    {
        flags.push("-isysroot".to_owned());
        flags.push(sdkroot);
    }

    let quoted_flags = flags
        .iter()
        .map(|f| shell_quote(f))
        .collect::<Vec<_>>()
        .join(" ");
    let quoted_cxx = shell_quote(&cxx);
    let library = out_dir.join("librust_cpp_generated.a");

    let mut ninja_file = String::new();
    ninja_file.push_str("# Generated by build.rs — direct Ninja graph with PCH and restat\n");
    ninja_file.push_str("ninja_required_version = 1.7\n\n");
    ninja_file.push_str(&format!(
        "cxx = {quoted_cxx}\ncxxflags = {quoted_flags}\n\n"
    ));
    ninja_file.push_str(
        "rule pch\n  command = $cxx $cxxflags -fpch-instantiate-templates -x c++-header -MMD -MF $out.d -c $in -o $out\n  depfile = $out.d\n  deps = gcc\n  description = PCH $out\n\n",
    );
    ninja_file.push_str(
        "rule cxx\n  command = $cxx $cxxflags -include-pch pch.hxx.pch -MMD -MF $out.d -c $in -o $out\n  depfile = $out.d\n  deps = gcc\n  description = CXX $out\n\n",
    );
    ninja_file.push_str(
        "rule ar\n  command = rm -f $out.tmp && ZERO_AR_DATE=1 ar crs $out.tmp $in && (cmp -s $out.tmp $out && rm -f $out.tmp || mv $out.tmp $out)\n  restat = 1\n  description = AR $out\n\n",
    );
    ninja_file.push_str("build pch.hxx.pch: pch pch.hxx\n\n");

    let mut objects = Vec::with_capacity(generated.unit_cpps.len() + 1);
    let mut all_sources = Vec::with_capacity(generated.unit_cpps.len() + 1);
    all_sources.push(generated.metadata_cpp.clone());
    all_sources.extend(generated.unit_cpps.iter().cloned());

    for src in &all_sources {
        let file_name = src.file_name().unwrap().to_string_lossy();
        let obj_name = format!("{file_name}.o");
        ninja_file.push_str(&format!(
            "build {}: cxx {} | pch.hxx.pch\n",
            ninja_escape(&obj_name),
            ninja_escape(&file_name)
        ));
        objects.push(ninja_escape(&obj_name));
    }

    let escaped_lib = ninja_escape(&library.to_string_lossy());
    ninja_file.push_str(&format!(
        "\nbuild {}: ar {}\n\ndefault {}\n",
        escaped_lib,
        objects.join(" "),
        escaped_lib
    ));

    let ninja_path = rust_cpp_dir.join("build.ninja");
    write_if_different(&ninja_path, ninja_file.as_bytes())
        .unwrap_or_else(|err| panic!("failed to write {}: {err}", ninja_path.display()));

    let status = Command::new(ninja_bin)
        .arg("-C")
        .arg(&rust_cpp_dir)
        .status()
        .unwrap_or_else(|err| panic!("failed to execute {}: {err}", ninja_bin.display()));
    if !status.success() {
        panic!("Ninja failed while building rust-cpp units in {}", rust_cpp_dir.display());
    }
    if !library.is_file() {
        panic!("Ninja did not produce {}", library.display());
    }

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!(
        "cargo:rustc-link-lib=static=rust_cpp_generated"
    );
    if target_os == "macos" {
        println!("cargo:rustc-link-lib=c++");
    } else if target_os != "windows" {
        println!("cargo:rustc-link-lib=stdc++");
    }
    if generated.changed_count > 0 {
        println!(
            "cargo:warning=updated {} rust-cpp unit(s)",
            generated.changed_count
        );
    }
}

fn main() {
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap();
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let backend_pref = env::var("IDESCRIPTOR_CPP_BACKEND").unwrap_or_default();
    let ninja_bin = if backend_pref == "cc" {
        None
    } else if target_os == "macos" || backend_pref == "ninja" {
        find_ninja()
    } else {
        None
    };

    emit_source_watch_paths(&manifest_dir);
    for variable in [
        "IDESCRIPTOR_CPP_BACKEND",
        "IDESCRIPTOR_CPP_LINE_DIRECTIVES",
        "IDESCRIPTOR_PACKAGE_MANAGER_MESSAGE",
        "SDKROOT",
        "QMAKE",
        "PKG_CONFIG_PATH",
        "CXX",
        "CXXFLAGS",
        "MACOSX_DEPLOYMENT_TARGET",
    ] {
        println!("cargo:rerun-if-env-changed={variable}");
    }
    println!("cargo:rerun-if-changed=packaging/shared/resources/app-icon/icon.ico");
    println!("cargo:rerun-if-changed=packaging/shared/resources/app-icon/icon.png");
    println!("cargo:rerun-if-changed=packaging/windows/idescriptor.rc");

    let qt_include_path = env::var("DEP_QT_INCLUDE_PATH").unwrap();
    let qt_library_path = env::var("DEP_QT_LIBRARY_PATH").unwrap();
    let qt_version = env::var("DEP_QT_VERSION").unwrap();
    let flatpak_build = env::var_os("CARGO_FEATURE_FLATPAK").is_some();

    // compile_translations(&qt_library_path);

    // ------------------------------------------------------------------
    // cpp_build — scans the crate root and compiles its cpp! macro modules
    // ------------------------------------------------------------------
    let mut config = cpp_build::Config::new();
    let mut cpp_flags: Vec<String> = Vec::new();
    if target_os == "macos" {
        config.flag("-fblocks");
        cpp_flags.push("-fblocks".to_owned());
    }
    // GCC 16 diagnoses a SFINAE pattern used by the Qt headers. This is
    // third-party compatibility noise, so suppress it only when supported.
    config.flag_if_supported("-Wno-sfinae-incomplete");

    for flag in env::var("DEP_QT_COMPILE_FLAGS")
        .unwrap()
        .split_terminator(';')
    {
        if flag.is_empty() {
            continue;
        }
        config.flag(flag);
        cpp_flags.push(flag.to_owned());
    }

    for name in [
        "QtCore",
        "QtGui",
        "QtQuick",
        "QtQml",
        "QtQuickControls2",
        "QtWidgets",
    ] {
        if target_os == "macos" {
            let path = format!("{}/{}.framework/Headers/", qt_library_path, name);
            config.include(&path);
            cpp_flags.push(format!("-I{path}"));
        }
        let path = format!("{}/{}", qt_include_path, name);
        config.include(&path);
        cpp_flags.push(format!("-I{path}"));
    }
    if target_os == "linux" && flatpak_build {
        config.define("IDESCRIPTOR_FLATPAK", None);
        cpp_flags.push("-DIDESCRIPTOR_FLATPAK".to_owned());
    }

    for name in ["QtCore", "QtQuick", "QtQml"] {
        if target_os == "macos" {
            let framework_version = format!(
                "{}/{}.framework/Headers/{}",
                qt_library_path, name, qt_version
            );
            let framework_name_version = format!(
                "{}/{}.framework/Headers/{}/{}",
                qt_library_path, name, qt_version, name
            );
            config.include(&framework_version);
            config.include(&framework_name_version);
            cpp_flags.push(format!("-I{framework_version}"));
            cpp_flags.push(format!("-I{framework_name_version}"));
        }
        let versioned = format!("{}/{}/{}", qt_include_path, name, qt_version);
        let name_versioned = format!("{}/{}/{}/{}", qt_include_path, name, qt_version, name);
        config.include(&versioned);
        config.include(&name_versioned);
        cpp_flags.push(format!("-I{versioned}"));
        cpp_flags.push(format!("-I{name_versioned}"));
    }

    for pkg in [
        "gstreamer-1.0",
        "gstreamer-app-1.0",
        "gstreamer-video-1.0",
        "gstreamer-audio-1.0",
        "glib-2.0",
        "gobject-2.0",
    ] {
        if let Ok(lib) = pkg_config::Config::new().cargo_metadata(false).probe(pkg) {
            for path in lib.include_paths {
                config.include(&path);
                cpp_flags.push(format!("-I{}", path.display()));
            }
        }
    }

    if target_os == "macos" {
        let framework_flag = format!("-F{}", qt_library_path);
        config.flag(&framework_flag);
        cpp_flags.push(framework_flag);
    }
    config.include(&qt_include_path);
    cpp_flags.push(format!("-I{qt_include_path}"));
    cpp_flags.push(format!("-I{}", manifest_dir.display()));
    if let Ok(opt_level) = env::var("OPT_LEVEL") {
        cpp_flags.push(format!("-O{opt_level}"));
    }
    cpp_flags.push("-fno-lto".to_owned());

    if let Ok(time) = std::time::SystemTime::now().duration_since(std::time::SystemTime::UNIX_EPOCH)
    {
        println!(
            "cargo:rustc-env=BUILD_TIME={}",
            (time.as_secs() - 1642516578) / 600
        );
    }

    if target_os == "windows" {
        // llvm-rc compiles a preprocessed copy of the resource script from OUT_DIR,
        // so relative payload paths do not resolve consistently with windres. Pass
        // the icon as an absolute, forward-slash path that both compilers accept.
        let icon_path = manifest_dir
            .join("packaging/shared/resources/app-icon/icon.ico")
            .to_string_lossy()
            .replace('\\', "/");
        let icon_macro = format!("IDESCRIPTOR_ICON=\"{icon_path}\"");

        embed_resource::compile(
            "packaging/windows/idescriptor.rc",
            embed_resource::ParamsMacros([icon_macro]),
        )
        .manifest_optional()
        .expect("failed to compile Windows executable resources");
    }

    if let Some(ninja_bin) = ninja_bin {
        build_generated_cpp_with_ninja(
            &manifest_dir,
            &out_dir,
            &target_os,
            &ninja_bin,
            &cpp_flags,
        );
    } else {
        config.include(&qt_include_path).build("src/main.rs");
    }

    pkg_config::Config::new().probe("glib-2.0").unwrap();
    pkg_config::Config::new().probe("gobject-2.0").unwrap();
    // libheif-sys 1.12 links by name; discover non-default library paths here.
    pkg_config::Config::new()
        .atleast_version("1.12")
        .probe("libheif")
        .unwrap();

    // GStreamer
    for pkg in &[
        "gstreamer-1.0",
        "gstreamer-app-1.0",
        "gstreamer-video-1.0",
        "gstreamer-audio-1.0",
    ] {
        pkg_config::Config::new().probe(pkg).unwrap();
    }

    // Qt (macOS needs framework search path; Linux/Windows via pkg-config)
    if target_os == "macos" {
        println!("cargo:rustc-link-search=framework={}", qt_library_path);
        for fw in &["QtCore", "QtGui", "QtQml", "QtQuick", "QtQuickControls2"] {
            println!("cargo:rustc-link-lib=framework={}", fw);
        }
    } else {
        // pkg_config::Config::new().probe("Qt6Core").unwrap();
    }
}

// TODO: allow dead_code until we decide whether this is the right approach for translations
#[allow(dead_code)]
fn compile_translations(qt_library_path: &str) {
    let lrelease = find_lrelease(qt_library_path)
        .unwrap_or_else(|| panic!("lrelease not found for Qt library path {}", qt_library_path));

    let translations_dir = std::path::Path::new("translations");
    let target_translations_dir = std::path::Path::new("target").join("translations");
    fs::create_dir_all(&target_translations_dir).unwrap();

    for entry in fs::read_dir(&target_translations_dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|ext| ext.to_str()) == Some("qm") {
            fs::remove_file(path).unwrap();
        }
    }

    println!("cargo:rerun-if-changed={}", translations_dir.display());

    for entry in fs::read_dir(translations_dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("ts") {
            continue;
        }

        println!("cargo:rerun-if-changed={}", path.display());

        let output = target_translations_dir
            .join(path.file_stem().unwrap())
            .with_extension("qm");
        let status = Command::new(&lrelease)
            .arg(&path)
            .arg("-qm")
            .arg(&output)
            .status()
            .unwrap_or_else(|err| {
                panic!("failed to run {}: {}", lrelease.display(), err);
            });

        if !status.success() {
            panic!(
                "{} failed while compiling {}",
                lrelease.display(),
                path.display()
            );
        }
    }
}

fn find_lrelease(qt_library_path: &str) -> Option<PathBuf> {
    let executables: &[&str] = if cfg!(windows) {
        &["lrelease.exe", "lrelease-qt6.exe"]
    } else {
        &["lrelease", "lrelease-qt6"]
    };

    for bin_dir in qt_bin_dirs(qt_library_path) {
        for executable in executables {
            let candidate = bin_dir.join(executable);
            if candidate.exists() {
                return Some(candidate);
            }
        }
    }

    None
}

fn qt_bin_dirs(qt_library_path: &str) -> Vec<PathBuf> {
    let mut dirs = Vec::new();

    for query in ["QT_HOST_BINS", "QT_INSTALL_BINS"] {
        if let Some(dir) = qmake_query(query) {
            dirs.push(dir);
        }
    }

    let qt_library_path = Path::new(qt_library_path);
    if let Some(parent) = qt_library_path.parent() {
        dirs.push(parent.join("bin"));
    }

    dirs.push(qt_library_path.join("bin"));
    dirs.push(PathBuf::from("/usr/lib/qt6/bin"));
    dirs.push(PathBuf::from("/usr/lib/qt5/bin"));
    dirs.push(PathBuf::from("/usr/bin"));

    dirs
}

fn qmake_query(var: &str) -> Option<PathBuf> {
    let qmake = env::var("QMAKE")
        .ok()
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .map_or_else(
            || {
                vec![
                    "qmake6".into(),
                    "qmake-qt6".into(),
                    "qmake".into(),
                    "qmake-qt5".into(),
                ]
            },
            |qmake| vec![qmake],
        );

    for candidate in qmake {
        let output = match Command::new(candidate).arg("-query").arg(var).output() {
            Ok(output) => output,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => continue,
        };

        if !output.status.success() {
            continue;
        }

        let value = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !value.is_empty() {
            return Some(PathBuf::from(value));
        }
    }

    None
}
