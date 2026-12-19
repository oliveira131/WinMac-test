#!/bin/zsh
set -eu
ROOT="${0:A:h:h:h}"
cd "$ROOT"
say() { print -P "%F{cyan}==>%f $*"; }
die() { print -P "%F{red}error:%f $*" >&2; exit 1; }

[[ $(uname -m) == arm64 ]] || die "this needs an Apple Silicon Mac"

source "$ROOT/tools/macos/arm64-wine-runtime.sh"
WINE="$(winmac_arm64_runtime_wine)" || exit 1
file -bL "$WINE" 2>/dev/null | grep -q 'arm64' \
  || die "the selected Wine executable is not ARM64: $WINE"
WINEDEBUG=-all "$WINE" --version \
  || die "the selected Wine runtime could not start: $WINE"

SDK_DIR="${WINMAC_ARM64EC_SDK:-$HOME/Library/Caches/winmac-macos-arm64/arm64ec-sdk}"
[[ -f $SDK_DIR/crt/lib/arm64ec/msvcrt.lib ]] \
  || die "ARM64EC SDK not found at $SDK_DIR; run tools/macos/fetch-arm64ec-sdk.sh"
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
rustup target list --installed | grep -qx arm64ec-pc-windows-msvc \
  || die "Rust ARM64EC target is missing; install it with: rustup target add arm64ec-pc-windows-msvc"

LLVM_MINGW="${WINMAC_LLVM_MINGW:-$ROOT/target/llvm-mingw}"
[[ -x $LLVM_MINGW/bin/arm64ec-w64-mingw32-clang ]] \
  || die "ARM64EC compiler not found at $LLVM_MINGW/bin/arm64ec-w64-mingw32-clang; install llvm-mingw first"
export WINMAC_LLVM_MINGW="$LLVM_MINGW"

MSC_LIB="${WINMAC_MSC_LIB:-/usr/local/lib/libmetalirconverter.dylib}"
[[ -f $MSC_LIB ]] && file -bL "$MSC_LIB" 2>/dev/null | grep -q 'arm64' \
  || die "ARM64 Metal Shader Converter not found; install Apple's standalone Metal Shader Converter"
export WINMAC_MSC_LIB="$MSC_LIB"

bridge_dll="$ROOT/target/metal-arm64/aarch64-windows/winmac_metal.dll"
bridge_so="$ROOT/target/metal-arm64/aarch64-unix/winmac_metal.so"
if [[ ! -f $bridge_dll || ! -f $bridge_so ||
      tools/macos/metal-bridge.sh -nt $bridge_so ||
      tools/metal/bridge/arm64-wine.h -nt $bridge_so ]]; then
  say "building the ARM64 Metal bridge"
  WINMAC_BRIDGE_ARCH=arm64 sh tools/macos/metal-bridge.sh \
    "$ROOT/target/metal-arm64" "$LLVM_MINGW/bin/arm64ec-w64-mingw32-clang" \
    || die "the ARM64 Metal bridge failed to build"
fi

export WINMAC_WINE_ARM64=1
export WINMAC_WINE_ARM64_RUNTIME="${WINMAC_WINE_ARM64_RUNTIME:A}"
export WINMAC_WINE_ARM64_PREFIX="${WINMAC_WINE_ARM64_PREFIX:-${WINEPREFIX:-$ROOT/target/wineprefix-arm64-runtime}}"
export WINEPREFIX="${WINEPREFIX:-$WINMAC_WINE_ARM64_PREFIX}"
export WINMAC_GPU=metal
export WINMAC_ARM64EC=1
export WINE
export WINEDEBUG="${WINEDEBUG:--all}"
export WINEMSYNC="${WINEMSYNC:-1}"
export LMISXH_AKMOCL_EFLAGS="${LMISXH_AKMOCL_EFLAGS:-0}"
export FEX_MULTIBLOCK="${FEX_MULTIBLOCK:-1}"
export FEX_DISKCACHE="${FEX_DISKCACHE:-1}"
export FEX_DISABLEL2CACHE="${FEX_DISABLEL2CACHE:-1}"
export FEX_DISKCACHEMAXFILESIZE="${FEX_DISKCACHEMAXFILESIZE:-4294967296}"
export WINEDLLOVERRIDES="mscoree,mshtml=;winedbg.exe=d"

say "initializing the separate ARM64 runtime prefix at $WINEPREFIX"
mkdir -p "$WINEPREFIX"
wineboot="$(dirname "$WINE")/wineboot"
if [[ -x $wineboot ]]; then
  "$wineboot" --init || die "Wine could not initialize $WINEPREFIX"
else
  "$WINE" wineboot --init || die "Wine could not initialize $WINEPREFIX"
fi

[[ -f winmac.toml ]] || cp winmac.example.toml winmac.toml
say "building and smoke-testing WinMac (arm64ec-pc-windows-msvc)"
tools/macos/winmac.sh --version || die "WinMac failed to build or start with the selected ARM64 runtime"

print
print -P "%F{green}ARM64 runtime setup finished.%f"
print "Use the same runtime and prefix when launching:"
print "  WINMAC_WINE_ARM64=1 WINMAC_WINE_ARM64_RUNTIME=\"$WINMAC_WINE_ARM64_RUNTIME\" WINMAC_WINE_ARM64_PREFIX=\"$WINMAC_WINE_ARM64_PREFIX\" tools/macos/repro-native.sh \"/path/to/<the game's executable>.exe\""
