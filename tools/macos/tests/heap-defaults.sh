#!/bin/sh
# Check the launcher's shared buffer heap size without starting Wine.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/bin"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
cat > "$root/bin/sysctl" <<'STUB'
#!/bin/sh
printf '%s\n' "$TEST_CHIP"
STUB
cat > "$root/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
printf '%s\n' "${WINMAC_METAL_BUF_HEAP_MB-unset}"
STUB
chmod +x "$root/tools/macos/winmac.sh" "$root/bin/sysctl"
check() {
    expected=$1
    shift
    actual=$(env -i PATH="$root/bin:/usr/bin:/bin:/usr/sbin:/sbin" WINMAC_GPU=metal RAYS=0 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$actual" = "$expected" ] || { echo "Expected $expected for '$*', got $actual" >&2; exit 1; }
}
check 32 TEST_CHIP='Apple M5 Pro'
check unset TEST_CHIP='Apple M4'
check 32 TEST_CHIP='Apple M4' WINMAC_METAL_BUF_HEAP_MB=32
check 256 TEST_CHIP='Apple M5 Pro' WINMAC_METAL_BUF_HEAP_MB=256
grep -qx 'WINMAC_METAL_BUF_HEAP_MB=64' tools/macos/sets/16gb.txt || { echo "The 16gb set has another buffer heap size" >&2; exit 1; }
echo 'Buffer heap defaults passed'
