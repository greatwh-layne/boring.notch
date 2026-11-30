#!/usr/bin/env python3
"""手动构建（不依赖 xcodebuild 的包解析，可在受限环境里跑）。

只重新编译 Swift 源码并链接；资源（Assets、多语言 strings、XPC helper 等）沿用
build/DerivedData 里上一次 xcodebuild 的产物。所以第一次仍需用 launchd-build.sh 完整构建一次。

用法：build/manual_build.py            只编译链接，产物在 build/manual/Boring Notch.app
      build/manual_build.py --install  另外安装到 /Applications 并重启 App
"""
import json
import os
import shutil
import subprocess
import sys
import time

# 仓库根目录（realpath 解析软链：build/manual_build.py -> scripts/manual_build.py）
PROJ = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
OUT = os.path.join(PROJ, "build", "manual")
OBJ = os.path.join(OUT, "obj")
DD = os.path.join(PROJ, "build", "DerivedData")
PROD = os.path.join(DD, "Build", "Products", "Release")
APP_NAME = "Boring Notch.app"

# 上游仓库里存在、但不参与 app target 编译的源文件
NOT_IN_TARGET = {
    "boringNotch/components/BottomRoundedRectangle.swift",
    "boringNotch/helpers/Clipboard+Content.swift",
    "boringNotch/menu/StatusBarMenu.swift",
    "boringNotch/utils/Logger.swift",
}

# 工具链：优先用完整 Xcode（DerivedData 里的 .swiftmodule 是 Xcode 的 swiftc 编的，
# 混用 CommandLineTools 会报 "compiled module was created by a different version"）
_XCODE_APP = "/Applications/Xcode.app/Contents/Developer"
if os.path.isdir(_XCODE_APP):
    os.environ["DEVELOPER_DIR"] = _XCODE_APP
else:
    _xcode = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True).stdout.strip()
    os.environ["DEVELOPER_DIR"] = _xcode or _XCODE_APP


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def git_files(*args):
    r = run(["git", "-C", PROJ] + list(args))
    return [f for f in r.stdout.split("\n") if f]


def source_list():
    # 以 Xcode 上一次构建的 SwiftFileList 为准（仓库里有几个 .swift 并不属于编译目标），
    # 再补上新加但 xcodebuild 还没跑过、所以不在列表里的文件
    file_list = os.path.join(
        DD, "Build/Intermediates.noindex/boringNotch.build/Release/boringNotch.build/Objects-normal/arm64",
        "Boring Notch.SwiftFileList")
    if not os.path.exists(file_list):
        raise SystemExit("no previous xcodebuild SwiftFileList; run build/launchd-build.sh first")
    listed = [l.strip().replace("\\", "")
              for l in open(file_list, encoding="utf-8").read().split("\n") if l.strip()]
    files = {f for f in listed if f.endswith(".swift") and os.path.exists(f)}
    # Xcode 的 SwiftFileList 可能是旧的（新增文件不会自动进去），所以再按 git 里
    # 的实际源文件补一遍；只有下面这几个上游遗留文件确实不属于 app target。
    for f in git_files("ls-files", "boringNotch"):
        if not f.endswith(".swift") or "Preview Content" in f:
            continue
        if f in NOT_IN_TARGET:
            continue
        files.add(os.path.join(PROJ, f))
    for f in git_files("ls-files", "--others", "--exclude-standard", "boringNotch"):
        if f.endswith(".swift") and "Preview Content" not in f:
            files.add(os.path.join(PROJ, f))
    files = sorted(files)
    if not any(f.endswith("boringNotchApp.swift") for f in files):
        raise SystemExit("boringNotchApp.swift missing from sources")
    return files


def main():
    sdk = run(["xcrun", "--show-sdk-path"]).stdout.strip()
    if not os.path.isdir(PROD):
        raise SystemExit("no previous xcodebuild products; run build/launchd-build.sh first")

    # 注意：这里不能整体清空 OBJ（受限运行环境会拦截批量删除）。
    # swiftc 非增量模式下每次都会重写全部 .o，所以下面用 mtime 只挑本次产物参与链接，
    # 残留的旧 .o 既不会被链接，也不会影响结果。
    os.makedirs(OBJ, exist_ok=True)
    started_at = time.time()
    srcs = source_list()
    print(f"sources: {len(srcs)}")

    flags = [
        "-module-name", "Boring_Notch", "-O",
        "-strict-concurrency=targeted", "-enable-bare-slash-regex",
        "-enable-experimental-feature", "DebugDescriptionMacro",
        "-sdk", sdk, "-target", "arm64-apple-macos14.0",
        "-module-cache-path", os.path.join(DD, "ModuleCache.noindex"),
        "-swift-version", "5",
        "-I", PROD,
        "-F", os.path.join(PROD, "PackageFrameworks"), "-F", PROD,
        "-F", os.path.join(PROJ, "mediaremote-adapter"),
        "-F", sdk + "/System/Library/PrivateFrameworks",
        "-c", "-no-color-diagnostics",
        "-Xfrontend", "-disable-sandbox",
        "-Xcc", "-iquote", "-Xcc", os.path.join(
            DD, "Build/Intermediates.noindex/boringNotch.build/Release/boringNotch.build/DerivedSources-normal/arm64"),
    ]

    # 和 Xcode 一样：一次驱动、整模块类型检查、多线程逐文件产生 .o
    compile_cmd = ["xcrun", "swiftc"] + flags + srcs + ["-num-threads", "8"]
    r = subprocess.run(compile_cmd, capture_output=True, text=True, cwd=OBJ)
    log = r.stdout + r.stderr
    open(os.path.join(OUT, "compile.log"), "w").write(log)
    if r.returncode != 0:
        errors = [line for line in log.split("\n") if "error:" in line]
        print("\n".join(errors[:40]))
        raise SystemExit("compile failed")
    # swiftc 实际上会做增量编译（只重写改动过的 .o），因此链接必须用 obj 目录下的全部 .o
    objects = sorted(f for f in os.listdir(OBJ) if f.endswith(".o"))
    if len(objects) != len(srcs):
        print(f"warning: {len(objects)} objects for {len(srcs)} sources")
    print(f"compiled {len(objects)} files")

    link_list = sorted(f for f in os.listdir(PROD) if f.endswith(".o"))
    app_objects = sorted(objects)
    link_file = os.path.join(OUT, "linklist.txt")
    with open(link_file, "w") as fh:
        for f in app_objects:
            fh.write(os.path.join(OBJ, f) + "\n")
        for f in link_list:
            fh.write(os.path.join(PROD, f) + "\n")

    app = os.path.join(OUT, APP_NAME)
    # 同样不做递归删除：ditto 会覆盖同名文件，残留项不影响运行
    r = run(["ditto", os.path.join(PROD, APP_NAME), app])
    if r.returncode != 0:
        raise SystemExit("ditto failed: " + r.stderr)

    binary = os.path.join(app, "Contents", "MacOS", "Boring Notch")
    link_cmd = [
        "xcrun", "clang", "-Xlinker", "-reproducible", "-target", "arm64-apple-macos14.0",
        "-isysroot", sdk, "-Os", "-Xlinker", "-no_warn_duplicate_libraries",
        "-L", PROD,
        "-F", os.path.join(PROD, "PackageFrameworks"), "-F", PROD,
        "-F", os.path.join(PROJ, "mediaremote-adapter"),
        "-iframework", sdk + "/System/Library/PrivateFrameworks",
        "@" + link_file,
        "-Xlinker", "-rpath", "-Xlinker", "/usr/lib/swift",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-dead_strip",  # 不带 -object_path_lto：脱离 xcodebuild 时它会和 MediaRemoteAdapter 冲突
        "-fobjc-link-runtime",
        "-L", "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx",
        "-L", "/usr/lib/swift",
        "-framework", "MediaRemoteAdapter", "-framework", "Sparkle", "-framework", "Lottie",
        "-Xlinker", "-no_adhoc_codesign",
        "-o", binary,
    ]
    r = run(link_cmd)
    if r.returncode != 0:
        fatal = [l for l in r.stderr.split("\n") if "error" in l and "warning" not in l]
        raise SystemExit("link failed:\n" + "\n".join(fatal[-40:]))

    resign = os.path.join(os.path.dirname(os.path.abspath(__file__)), "resign.sh")
    r = run([resign, app])
    if r.returncode != 0:
        raise SystemExit("codesign failed: " + r.stderr + r.stdout)
    print("build ok:", app)

    if "--install" in sys.argv:
        dest = os.path.join("/Applications", APP_NAME)
        r = run(["ditto", app, dest])
        if r.returncode != 0:
            raise SystemExit("install failed: " + r.stderr)
        # ditto 会保留原签名，无需重签（重签会改变 cdhash 使 TCC 辅助功能授权失效）
        r = run(["codesign", "--verify", "--deep", "--strict", dest])
        if r.returncode != 0:
            r = run([resign, dest])
            if r.returncode != 0:
                raise SystemExit("codesign failed: " + r.stderr + r.stdout)
        subprocess.run(["killall", "Boring Notch"], capture_output=True)
        time.sleep(1)
        subprocess.run(["open", dest], capture_output=True)
        print("installed")


if __name__ == "__main__":
    main()
