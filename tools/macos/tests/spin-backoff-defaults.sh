#!/bin/sh
# Check which chips the launcher backs the title's yield loops off on, without starting Wine.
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
printf '%s\n' "${WINMAC_SPIN_BACKOFF-unset}"
STUB
chmod +x "$root/tools/macos/winmac.sh" "$root/bin/sysctl"
check() {
    expected=$1
    shift
    actual=$(env -i PATH="$root/bin:/usr/bin:/bin:/usr/sbin:/sbin" WINMAC_GPU=metal RAYS=0 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$actual" = "$expected" ] || { echo "Expected $expected for '$*', got $actual" >&2; exit 1; }
}
check 1 TEST_CHIP='Apple M4'
check 1 TEST_CHIP='Apple M3'
check 1 TEST_CHIP='Apple M4' WINMAC_WINE_ARM64=1
check unset TEST_CHIP='Apple M4 Max'
check unset TEST_CHIP='Apple M3 Pro'
check unset TEST_CHIP='Apple M5 Pro'
check unset TEST_CHIP='Apple M2'
check 0 TEST_CHIP='Apple M4' WINMAC_SPIN_BACKOFF=0
check 2000 TEST_CHIP='Apple M5' WINMAC_SPIN_BACKOFF=2000
echo 'Spin backoff defaults passed'
