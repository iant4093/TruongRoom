#!/usr/bin/env python3
"""The clang-only build of the pinned static libjxl for Scripts/build-codecs.sh (ADR-038 item 2).

CMake is not installed on this Mac, so this reproduces the upstream CMake configuration with
`xcrun clang`, `xcrun clang++` and `xcrun libtool` only: static, skcms on, boxes on, JPEG transcode
off, `-O2 -DNDEBUG -fvisibility=hidden`, C++17, arm64, macOS 27.0 (document 25). It is not a general
build system: it compiles exactly the translation units the upstream source lists
(`lib/jxl_lists.cmake`) name for those options, into one merged static library, and optionally the
`djxl` tool (test-only second decoder, never bundled).

  build_libjxl.py --sources <dir> --work <dir> --out <dir> --jobs N [--tools] [--print-flags]

`--sources` holds the verified trees `libjxl/`, `highway/`, `brotli/`, `skcms/`. `--out` receives
`libjxl.xcframework/` (one macos-arm64 slice: `libjxl.a` with libjxl, its thread runner, highway,
brotli and skcms; the public headers; the `CJXL` module map) and `bin/djxl`.

Reproducibility: objects are archived in sorted order with `ZERO_AR_DATE=1`; `__DATE__`, `__TIME__`
and `__TIMESTAMP__` are fixed; `-ffile-prefix-map` replaces the build folder, so no absolute path
(and no user name) is compiled into the library. Exit status: 0 built, 1 a compile or link failed.
"""

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True

VERSION = (0, 12, 0)
DEPLOYMENT_TARGET = "27.0"
MODULE_NAME = "CJXL"

COMMON = [
    "-arch", "arm64", f"-mmacosx-version-min={DEPLOYMENT_TARGET}", "-O2", "-DNDEBUG", "-fPIC", "-funwind-tables",
    "-fvisibility=hidden", "-Wno-builtin-macro-redefined",
    '-D__DATE__="redacted"', '-D__TIME__="redacted"', '-D__TIMESTAMP__="redacted"',
]
CXX = ["-std=c++17", "-fvisibility-inlines-hidden"]
C = ["-std=c11"]
JXL_DEFINES = [
    "-DJXL_STATIC_DEFINE", "-DJXL_CMS_STATIC_DEFINE", "-DJXL_THREADS_STATIC_DEFINE", "-DJXL_INTERNAL_LIBRARY_BUILD",
    "-DJPEGXL_ENABLE_SKCMS=1", "-DJPEGXL_ENABLE_BOXES=1", "-DJPEGXL_ENABLE_TRANSCODE_JPEG=0",
    "-fmerge-all-constants", "-fno-builtin-fwrite", "-fno-builtin-fread",
]
LIBRARY_LISTS = ["JPEGXL_INTERNAL_BASE_SOURCES", "JPEGXL_INTERNAL_CMS_SOURCES", "JPEGXL_INTERNAL_DEC_SOURCES",
                 "JPEGXL_INTERNAL_DEC_BOX_SOURCES", "JPEGXL_INTERNAL_ENC_SOURCES"]
THREADS_LISTS = ["JPEGXL_INTERNAL_THREADS_SOURCES"]
TOOL_LISTS = ["JPEGXL_INTERNAL_EXTRAS_SOURCES", "JPEGXL_INTERNAL_EXTRAS_FOR_TOOLS_SOURCES", "JPEGXL_INTERNAL_CODEC_PNM_SOURCES",
              "JPEGXL_INTERNAL_CODEC_PGX_SOURCES", "JPEGXL_INTERNAL_CODEC_NPY_SOURCES", "JPEGXL_INTERNAL_CODEC_JXL_SOURCES",
              "JPEGXL_INTERNAL_CODEC_APNG_SOURCES", "JPEGXL_INTERNAL_CODEC_JPG_SOURCES", "JPEGXL_INTERNAL_CODEC_EXR_SOURCES",
              "JPEGXL_INTERNAL_CODEC_GIF_SOURCES"]
PUBLIC_HEADER_LISTS = ["JPEGXL_INTERNAL_PUBLIC_HEADERS", "JPEGXL_INTERNAL_THREADS_PUBLIC_HEADERS"]
HIGHWAY_SOURCES = ["hwy/abort.cc", "hwy/aligned_allocator.cc", "hwy/nanobenchmark.cc", "hwy/per_target.cc", "hwy/print.cc",
                   "hwy/targets.cc", "hwy/timer.cc"]
SKCMS_SOURCES = ["skcms.cc", "src/skcms_TransformBaseline.cc"]
BROTLI_FOLDERS = ["c/common", "c/dec", "c/enc"]
TOOL_SOURCES = ["tools/cmdline.cc", "tools/codec_config.cc", "tools/no_memory_manager.cc", "tools/speed_stats.cc",
                "tools/tool_version.cc", "tools/tracking_memory_manager.cc", "tools/djxl_main.cc"]
UMBRELLA_HEADERS = ["jxl/types.h", "jxl/codestream_header.h", "jxl/color_encoding.h", "jxl/encode.h", "jxl/decode.h",
                    "jxl/thread_parallel_runner.h"]


def source_lists(cmake_path):
    """`set(NAME\\n  file\\n …)` blocks of lib/jxl_lists.cmake → {NAME: [files]}."""
    lists = {}
    name = None
    with open(cmake_path, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.strip()
            match = re.fullmatch(r"set\((\w+)", line)
            if match:
                name = match.group(1)
                lists[name] = []
            elif line == ")":
                name = None
            elif name and line and not line.startswith("#"):
                lists[name].append(line)
    return lists


def flags(sources, generated, prefix_root):
    """Per-group compiler arguments (without the input and output)."""
    remap = [f"-ffile-prefix-map={prefix_root}=."]
    includes = ["-I", os.path.join(sources, "libjxl"), "-I", os.path.join(sources, "libjxl", "lib", "include"),
                "-I", os.path.join(generated, "include"), "-I", os.path.join(sources, "highway"),
                "-I", os.path.join(sources, "brotli", "c", "include"), "-I", os.path.join(sources, "skcms")]
    return {
        "jxl": ["clang++"] + CXX + COMMON + remap + JXL_DEFINES + includes,
        "hwy": ["clang++"] + CXX + COMMON + remap + ["-DHWY_STATIC_DEFINE"] + includes,
        "skcms": ["clang++"] + CXX + COMMON + remap + ["-Wno-psabi", "-DSKCMS_DISABLE_HSW", "-DSKCMS_DISABLE_SKX"] + includes,
        "brotli": ["clang"] + C + COMMON + remap + ["-I", os.path.join(sources, "brotli", "c", "include")],
        "tool": ["clang++"] + CXX + COMMON + remap + JXL_DEFINES + ['-DJPEGXL_COMPILER_ID="AppleClang"', "-DJPEGXL_VERSION_FROM_GIT"]
                + includes + ["-I", generated],
    }


def write_generated(sources, generated):
    """The headers CMake would generate: version.h and the three static export headers."""
    include = os.path.join(generated, "include", "jxl")
    os.makedirs(include, exist_ok=True)
    with open(os.path.join(sources, "libjxl", "lib", "jxl", "version.h.in"), encoding="utf-8") as handle:
        text = handle.read()
    for key, value in zip(("MAJOR", "MINOR", "PATCH"), VERSION):
        text = text.replace(f"@JPEGXL_{key}_VERSION@", str(value))
    if "@JPEGXL_" in text:
        raise RuntimeError("version.h.in has a placeholder this script does not fill")
    with open(os.path.join(include, "version.h"), "w", encoding="utf-8") as handle:
        handle.write(text)
    for prefix in ("JXL", "JXL_CMS", "JXL_THREADS"):
        guard = f"{prefix}_EXPORT_H"
        body = (f"#ifndef {guard}\n#define {guard}\n#define {prefix}_EXPORT\n#define {prefix}_NO_EXPORT\n"
                f"#define {prefix}_DEPRECATED __attribute__((__deprecated__))\n"
                f"#define {prefix}_DEPRECATED_EXPORT {prefix}_EXPORT {prefix}_DEPRECATED\n"
                f"#define {prefix}_DEPRECATED_NO_EXPORT {prefix}_NO_EXPORT {prefix}_DEPRECATED\n#endif\n")
        with open(os.path.join(include, f"{prefix.lower()}_export.h"), "w", encoding="utf-8") as handle:
            handle.write(body)
    with open(os.path.join(generated, "tool_version_git.h"), "w", encoding="utf-8") as handle:
        handle.write('#define JPEGXL_VERSION "v%d.%d.%d (TruongRoom pinned build)"\n' % VERSION)


def units(sources, lists, tools):
    """(group, absolute source path, object name) for every translation unit, sorted by object name."""
    result = []

    def add(group, root, relative):
        path = os.path.join(sources, root, relative)
        if not os.path.isfile(path):
            raise RuntimeError(f"listed source is missing: {root}/{relative}")
        result.append((group, path, f"{root}_{relative}".replace("/", "_") + ".o"))

    for name in LIBRARY_LISTS + THREADS_LISTS:
        for entry in lists.get(name, []):
            if entry.endswith(".cc"):
                add("jxl", "libjxl", "lib/" + entry)
    for entry in HIGHWAY_SOURCES:
        add("hwy", "highway", entry)
    for entry in SKCMS_SOURCES:
        add("skcms", "skcms", entry)
    for folder in BROTLI_FOLDERS:
        for leaf in sorted(os.listdir(os.path.join(sources, "brotli", folder))):
            if leaf.endswith(".c"):
                add("brotli", "brotli", f"{folder}/{leaf}")
    library = sorted(result, key=lambda unit: unit[2])
    tool_units = []
    if tools:
        result = []
        seen = set()
        for name in TOOL_LISTS:
            for entry in lists.get(name, []):
                if entry.endswith(".cc") and entry not in seen:
                    seen.add(entry)
                    add("tool", "libjxl", "lib/" + entry)
        for entry in TOOL_SOURCES:
            add("tool", "libjxl", entry)
        tool_units = sorted(result, key=lambda unit: unit[2])
    return library, tool_units


def compile_all(all_units, group_flags, objects, jobs, log):
    os.makedirs(objects, exist_ok=True)

    def one(unit):
        group, source, name = unit
        command = ["/usr/bin/xcrun"] + group_flags[group] + ["-c", source, "-o", os.path.join(objects, name)]
        done = subprocess.run(command, capture_output=True, text=True)
        return name, done.returncode, done.stderr

    failures = 0
    warnings = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool, open(log, "w", encoding="utf-8") as handle:
        for name, code, stderr in pool.map(one, all_units):
            if stderr:
                handle.write(f"== {name} (exit {code})\n{stderr}\n")
                warnings += stderr.count("warning:")
            if code != 0:
                failures += 1
    return failures, warnings


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def make_xcframework(sources, generated, objects, library_units, out):
    """One static macos-arm64 slice with headers and the CJXL module map; Info.plist written by hand
    (deterministic; `xcodebuild -create-xcframework` is not needed)."""
    framework = os.path.join(out, "libjxl.xcframework")
    if os.path.isdir(framework):
        shutil.rmtree(framework)
    slice_folder = os.path.join(framework, "macos-arm64")
    headers = os.path.join(slice_folder, "Headers")
    os.makedirs(os.path.join(headers, "jxl"))
    os.makedirs(os.path.join(headers, MODULE_NAME))
    archive = os.path.join(slice_folder, "libjxl.a")
    environment = dict(os.environ, ZERO_AR_DATE="1")
    made = subprocess.run(["/usr/bin/xcrun", "libtool", "-static", "-no_warning_for_no_symbols", "-o", archive]
                          + [os.path.join(objects, unit[2]) for unit in library_units], capture_output=True, text=True, env=environment)
    if made.returncode != 0:
        raise RuntimeError("libtool failed: " + made.stderr[-400:])
    lists = source_lists(os.path.join(sources, "libjxl", "lib", "jxl_lists.cmake"))
    for name in PUBLIC_HEADER_LISTS:
        for entry in lists.get(name, []):
            shutil.copyfile(os.path.join(sources, "libjxl", "lib", entry), os.path.join(headers, "jxl", os.path.basename(entry)))
    for leaf in sorted(os.listdir(os.path.join(generated, "include", "jxl"))):
        shutil.copyfile(os.path.join(generated, "include", "jxl", leaf), os.path.join(headers, "jxl", leaf))
    with open(os.path.join(headers, MODULE_NAME, f"{MODULE_NAME}.h"), "w", encoding="utf-8") as handle:
        handle.write("// The C API of the pinned static libjxl, as one Swift-importable module (Scripts/build-codecs.sh).\n"
                     + "".join(f"#include <{header}>\n" for header in UMBRELLA_HEADERS))
    with open(os.path.join(headers, MODULE_NAME, "module.modulemap"), "w", encoding="utf-8") as handle:
        handle.write(f'module {MODULE_NAME} {{\n    header "{MODULE_NAME}.h"\n    link "c++"\n    export *\n}}\n')
    plist = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libjxl.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>macos-arm64</string>
			<key>LibraryPath</key>
			<string>libjxl.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>macos</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
"""
    with open(os.path.join(framework, "Info.plist"), "w", encoding="utf-8") as handle:
        handle.write(plist)
    return framework, archive


def link_tool(objects, tool_units, archive, out):
    binary = os.path.join(out, "bin", "djxl")
    os.makedirs(os.path.dirname(binary), exist_ok=True)
    command = ["/usr/bin/xcrun", "clang++", "-arch", "arm64", f"-mmacosx-version-min={DEPLOYMENT_TARGET}", "-o", binary]
    command += [os.path.join(objects, unit[2]) for unit in tool_units] + [archive, "-Wl,-dead_strip"]
    linked = subprocess.run(command, capture_output=True, text=True)
    if linked.returncode != 0:
        raise RuntimeError("djxl link failed: " + linked.stderr[-600:])
    return binary


def tree_files(root):
    """{relative path: sha256} of every file under root."""
    entries = {}
    for folder, names, leaves in os.walk(root):
        names.sort()
        for leaf in sorted(leaves):
            path = os.path.join(folder, leaf)
            entries[os.path.relpath(path, root)] = sha256(path)
    return entries


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sources", required=True)
    parser.add_argument("--work", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) - 2))
    parser.add_argument("--tools", action="store_true")
    parser.add_argument("--print-flags", action="store_true", help="print the flag sets as JSON (part of the inputs hash) and exit")
    args = parser.parse_args()
    sources, work, out = (os.path.abspath(p) for p in (args.sources, args.work, args.out))
    generated = os.path.join(work, "gen")
    objects = os.path.join(work, "obj")
    prefix_root = os.path.dirname(sources)
    group_flags = flags(sources, generated, prefix_root)
    if args.print_flags:
        # Paths are replaced so the hash does not depend on where the project folder lives.
        printable = {group: [value.replace(prefix_root, "<root>") for value in values] for group, values in group_flags.items()}
        print(json.dumps({"flags": printable, "version": VERSION, "deploymentTarget": DEPLOYMENT_TARGET, "module": MODULE_NAME,
                          "lists": LIBRARY_LISTS + THREADS_LISTS, "highway": HIGHWAY_SOURCES, "skcms": SKCMS_SOURCES,
                          "brotli": BROTLI_FOLDERS, "tools": TOOL_LISTS + TOOL_SOURCES, "umbrella": UMBRELLA_HEADERS}, sort_keys=True))
        return 0
    for folder in ("libjxl", "highway", "brotli", "skcms"):
        if not os.path.isdir(os.path.join(sources, folder)):
            print(f"missing verified source tree: {folder}", file=sys.stderr)
            return 1
    started = time.monotonic()
    if os.path.isdir(objects):
        shutil.rmtree(objects)
    os.makedirs(work, exist_ok=True)
    write_generated(sources, generated)
    lists = source_lists(os.path.join(sources, "libjxl", "lib", "jxl_lists.cmake"))
    library_units, tool_units = units(sources, lists, args.tools)
    log = os.path.join(work, "compile.log")
    failures, warnings = compile_all(library_units + tool_units, group_flags, objects, args.jobs, log)
    if failures:
        print(f"{failures} translation unit(s) failed to compile; see {log}", file=sys.stderr)
        return 1
    try:
        framework, archive = make_xcframework(sources, generated, objects, library_units, out)
        tool = link_tool(objects, tool_units, archive, out) if args.tools else None
    except RuntimeError as error:
        print(str(error), file=sys.stderr)
        return 1
    facts = {
        "libraryUnits": len(library_units), "toolUnits": len(tool_units), "warnings": warnings,
        "xcframework": tree_files(framework), "librarySHA256": sha256(archive), "libraryBytes": os.path.getsize(archive),
        "djxlSHA256": sha256(tool) if tool else None,
    }
    with open(os.path.join(work, "build-facts.json"), "w", encoding="utf-8") as handle:
        json.dump(facts, handle, indent=2, sort_keys=True)
    with open(os.path.join(work, "build-timing.json"), "w", encoding="utf-8") as handle:
        json.dump({"wallSeconds": round(time.monotonic() - started, 1), "jobs": args.jobs}, handle)
    print(json.dumps({"libraryUnits": len(library_units), "toolUnits": len(tool_units), "warnings": warnings,
                      "libraryBytes": facts["libraryBytes"]}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
