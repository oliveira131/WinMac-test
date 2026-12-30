#!/bin/zsh
# tools/macos/build-fex-arm64.sh with stand-ins for cmake, ninja and patch: the build folder is configured once, and again
# only after the checkout was moved or renamed (#869). Touches nothing outside its own temporary folder.
set -eu
repo="${0:A:h:h:h:h}"
work="${$(mktemp -d):A}"
trap 'rm -rf "${work:?}"' EXIT
fail() { print -u2 -- "FAIL fex-moved-folder: $*"; exit 1; }
export HOME="$work/home" BREW="$work/brew" CALLS="$work/calls"
unset LLVM_MINGW WINMAC_LLVM_MINGW FEX_DARWIN
mkdir -p "$HOME" "$BREW/bin"

# Like the real ones: cmake writes the compiler's real path beside the one it was given, and ninja needs that file.
cat > "$BREW/bin/cmake" <<'STUB'
#!/bin/zsh
set -eu
build="${@[${@[(i)-B]}+1]}"
[[ $build == */build-arm64ec ]] || exit 0
print configure >> "$CALLS"
[[ ! -f $build/CMakeCache.txt ]] || exit 0
mkdir -p "$build"
real="${HOME:A}/Library/Caches/winmac-macos-arm64/target/llvm-mingw"
print -r -- "CMAKE_LINKER:FILEPATH=$real/bin/ld.lld
CMAKE_CXX_COMPILER_AR:FILEPATH=${real:A}/bin/llvm-ar" > "$build/CMakeCache.txt"
print -r -- "${real:A}/bin/ld.lld" > "$build/build.ninja"
STUB
cat > "$BREW/bin/ninja" <<'STUB'
#!/bin/zsh
[[ $2 == */build-arm64ec ]] || exit 0
needed=$(<"$2/build.ninja")
[[ -f $needed ]] || { print -u2 "ninja: error: missing $needed"; exit 1; }
STUB
printf '#!/bin/sh\nexit 0\n' > "$BREW/bin/patch"   # every patch is applied already
chmod +x "$BREW/bin/"*

root="$work/old name/WinMac"
out=target/fex-darwin-src/build/hadron-plus-perf
mkdir -p "$root/tools/macos" "$root/target/llvm-mingw/bin" "$root/target/fex-darwin-src/Darwin/patches" \
  "$root/$out/source/.git" "$root/$out/source/Source/Common/cpp-optparse"
cp -R "$repo/tools/macos/build-fex-arm64.sh" "$repo/tools/macos/patches-fex" "$root/tools/macos/"
: > "$root/target/fex-darwin-src/Darwin/patches/series"
: > "$root/$out/source/Source/Common/cpp-optparse/CMakeLists.txt"
for tool in arm64ec-w64-mingw32-clang ld.lld; do
  print '#!/bin/sh' > "$root/target/llvm-mingw/bin/$tool"; chmod +x "$root/target/llvm-mingw/bin/$tool"
done

check() { # check <label> <times configured>
  : > "$CALLS"
  "$root/tools/macos/build-fex-arm64.sh" > "$work/log" 2>&1 || { cat "$work/log" >&2; fail "$1: the build stopped"; }
  (( $(wc -l < "$CALLS") == $2 )) || fail "$1: configured $(wc -l < "$CALLS") times, expected $2"
  print "ok $1"
}
check "first build" 1
check "same folder" 0
mv "$work/old name" "$work/new_name"; root="$work/new_name/WinMac"
check "renamed folder" 1
check "renamed folder, second run" 0
rm "$root/$out/build-arm64ec/CMakeCache.txt"
check "no CMakeCache.txt" 1
print "PASS fex-moved-folder"
