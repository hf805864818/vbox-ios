#!/usr/bin/env bash
set -euo pipefail

# Wave G · R-渲3：把 libmpv 动态库集合打入 macOS App Bundle（D28 随包分发）。
#
# 为什么是「集合」而不是单文件：libmpv.dylib 的 LC_LOAD_DYLIB 全是 @rpath 同组依赖
# （libavcodec / libavformat / libass / libplacebo …），必须整组随 App 分发，缺一
# 就会在 dlopen（PlayerPlugin.swift `Contents/Frameworks/libmpv.dylib`）时报
# "Library not loaded"。
#
# 流程（与 scripts/bundle-jsc-macos.sh / bundle-libmpv-windows.ps1 同口径）：
#   1. scripts/fetch_libmpv.sh 拉取 D28 登记表里的 macOS 资产（tar.gz）并解包出 *.dylib
#   2. 整组拷入 <App>/Contents/Frameworks/（App 主二进制自带
#      @executable_path/../Frameworks 这条 rpath，所以组内 @rpath 依赖可互相命中）
#   3. install_name_tool 把每个库的 id 归一为 @rpath/<name>（幂等；已是该形式则跳过）
#   4. ad-hoc 重签：先签嵌套 dylib，再签 App 本体（追加 dylib 会让原签名失效）
#   5. dlopen + mpv_create/mpv_terminate_destroy 冒烟（签名链 / 依赖解析 / 符号）
#
# 用法：scripts/bundle-libmpv-macos.sh [--config Debug|Release] [--app <path.app>]
#   --config  Flutter 构建配置（决定 .app 搜索目录与 entitlements；默认 Release）
#   --app     显式 .app 路径（跳过自动定位）
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

CONFIG="Release"
APP=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --app)    APP="$2"; shift 2 ;;
    *) echo "用法: $0 [--config Debug|Release] [--app <path.app>]"; exit 1 ;;
  esac
done

ARCH="$(uname -m)"
CACHE="${LIBMPV_DEPS_CACHE_DIR:-$ROOT/.mpv-cache}"

# ── 1. 取资产（已缓存且校验通过时 fetch_libmpv.sh 会直接复用）──
bash "$ROOT/scripts/fetch_libmpv.sh" --os macos --arch "$ARCH" --cache-dir "$CACHE"

shopt -s nullglob
DYLIBS=("$CACHE"/*.dylib)
shopt -u nullglob
if [[ ${#DYLIBS[@]} -eq 0 ]]; then
  echo "❌ $CACHE 下没有 *.dylib（fetch_libmpv.sh 未产出资产集合）"
  exit 1
fi

# ── 2. 定位 .app ──
if [[ -z "$APP" ]]; then
  APP="$(ls -d "$ROOT"/build/macos/Build/Products/"$CONFIG"/*.app 2>/dev/null | head -1 || true)"
  if [[ -z "$APP" ]]; then
    echo "❌ 未找到 $CONFIG 产物 .app（先 flutter build macos --${CONFIG}，或用 --app 指定）"
    exit 1
  fi
fi
[[ -d "$APP" ]] || { echo "❌ .app 不存在：$APP"; exit 1; }

FW="$APP/Contents/Frameworks"
mkdir -p "$FW"

# ── 3. 整组拷贝 + install_name 归一 ──
count=0
for dylib in "${DYLIBS[@]}"; do
  base="$(basename "$dylib")"
  cp -f "$dylib" "$FW/$base"
  current_id="$(otool -D "$FW/$base" 2>/dev/null | sed -n 2p || true)"
  if [[ "$current_id" != "@rpath/$base" ]]; then
    install_name_tool -id "@rpath/$base" "$FW/$base"
  fi
  # 关键：资产里的 libmpv.dylib 及其同组依赖，LC_LOAD_DYLIB 写的是
  # `@rpath/libass.dylib` 这类相对名，但 LC_RPATH 只登记了构建机上的 nix 绝对路径
  # （/nix/store/...、/opt/homebrew/lib）→ 在 CI/用户机上 @rpath 解析不到同目录的
  # dylib，dlopen 直接报 "Library not loaded: @rpath/libass.dylib"。
  # 补一条 `@loader_path`，让 @rpath 落到「库自身所在目录」（即 Contents/Frameworks）。
  if ! otool -l "$FW/$base" | grep -q 'path @loader_path'; then
    install_name_tool -add_rpath "@loader_path" "$FW/$base"
  fi
  count=$((count + 1))
done
echo "✅ 已拷入 $count 个 dylib → $FW"

# ── 4. ad-hoc 重签（先嵌套、后本体）──
case "$CONFIG" in
  Debug) ENT="$ROOT/macos/Runner/DebugProfile.entitlements" ;;
  *)     ENT="$ROOT/macos/Runner/Release.entitlements" ;;
esac
for dylib in "$FW"/*.dylib; do
  codesign --force --sign - "$dylib" >/dev/null 2>&1
done
codesign --force --sign - --entitlements "$ENT" "$APP"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -1

# ── 5. dlopen 冒烟 ──
python3 - "$FW" <<'PY'
import ctypes, os, sys

fw = sys.argv[1]
lib = ctypes.CDLL(os.path.join(fw, "libmpv.dylib"), mode=ctypes.RTLD_LOCAL)

lib.mpv_create.restype = ctypes.c_void_p
handle = lib.mpv_create()
if not handle:
    raise SystemExit("❌ mpv_create 返回 NULL")

lib.mpv_terminate_destroy.argtypes = [ctypes.c_void_p]
lib.mpv_terminate_destroy.restype = None
lib.mpv_terminate_destroy(handle)
print("✅ dlopen + mpv_create / mpv_terminate_destroy 冒烟通过")
PY

echo "✅ libmpv 动态库集合已随 App 分发：$FW"
