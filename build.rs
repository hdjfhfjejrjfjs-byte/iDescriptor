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

fn collect_cpp_dependencies(manifest_dir: &Path) -> Vec<PathBuf> {
    let mut dependencies = Vec::new();
    let source_dir = manifest_dir.join("src");
    for entry in walkdir::WalkDir::new(&source_dir) {
        let Ok(entry) = entry else {
            continue;
        };
        if !entry.file_type().is_file() {
            continue;
        }
        let extension = entry.path().extension().and_then(|ext| ext.to_str());
        if matches!(
            extension,
            Some("c" | "cc" | "cpp" | "cxx" | "h" | "hh" | "hpp")
        ) {
            dependencies.push(entry.path().to_path_buf());
        }
    }
    dependencies
}

fn build_generated_cpp_with_ninja(
    manifest_dir: &Path,
    out_dir: &Path,
    config: &mut cpp_build::Config,
    cpp_flags: &[String],
) {
    let generated_path = out_dir.join("rust_cpp/cpp_closures.cpp");
    let generated = cpp_build::generate_to(manifest_dir.join("src/main.rs"), &generated_path)
        .unwrap_or_else(|err| panic!("failed to generate rust-cpp source: {err}"));

    let dependencies_path = out_dir.join("rust_cpp/CMakeDeps.txt");
    let dependencies = collect_cpp_dependencies(manifest_dir);
    let dependencies_text = dependencies
        .iter()
        .map(|path| path.to_string_lossy())
        .collect::<Vec<_>>()
        .join("\n");
    fs::write(&dependencies_path, dependencies_text)
        .unwrap_or_else(|err| panic!("failed to write {}: {err}", dependencies_path.display()));

    // Keep the exact rust-cpp compile configuration in the normal cc backend
    // as well. It ensures flag support probing and include validation remain
    // identical if the Ninja backend has to be disabled for diagnosis.
    config.include(manifest_dir);

    let mut cmake = cmake::Config::new(manifest_dir.join("native/cpp"));
    cmake
        .generator("Ninja")
        .build_target("rust_cpp_generated")
        .always_configure(true)
        .define("CMAKE_BUILD_TYPE", "None")
        .define("IDESCRIPTOR_CPP_SOURCE", &generated.path)
        .define("IDESCRIPTOR_CPP_OUTPUT", out_dir)
        .define("IDESCRIPTOR_CPP_DEPENDS_FILE", &dependencies_path);

    for flag in cpp_flags {
        cmake.cxxflag(flag);
    }
    if let Ok(sccache) = env::var("IDESCRIPTOR_SCCACHE") {
        if !sccache.is_empty() {
            cmake.define("IDESCRIPTOR_SCCACHE", sccache);
        }
    }
    if let Ok(sdkroot) = env::var("SDKROOT") {
        cmake.env("SDKROOT", sdkroot);
    }

    let destination = cmake.build();
    let library = out_dir.join("librust_cpp_generated.a");
    if !library.is_file() {
        panic!(
            "CMake/Ninja did not produce {} (cmake output: {})",
            library.display(),
            destination.display()
        );
    }

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=rust_cpp_generated");
    println!("cargo:rustc-link-lib=c++");
    if generated.changed {
        println!("cargo:warning=regenerated rust-cpp translation unit");
    }
}

fn main() {
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap();
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let ninja_cpp = env::var("IDESCRIPTOR_CPP_BACKEND").as_deref() == Ok("ninja");

    emit_source_watch_paths(&manifest_dir);
    for variable in [
        "IDESCRIPTOR_CPP_BACKEND",
        "IDESCRIPTOR_SCCACHE",
        "IDESCRIPTOR_PACKAGE_MANAGER_MESSAGE",
        "SDKROOT",
        "QMAKE",
        "CMAKE_PREFIX_PATH",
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
    println!("cargo:rerun-if-changed=native/cpp/CMakeLists.txt");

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

    if ninja_cpp {
        if target_os != "macos" {
            panic!("IDESCRIPTOR_CPP_BACKEND=ninja is currently supported on macOS only");
        }
        build_generated_cpp_with_ninja(&manifest_dir, &out_dir, &mut config, &cpp_flags);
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
