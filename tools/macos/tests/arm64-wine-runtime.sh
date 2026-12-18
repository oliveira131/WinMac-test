#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
. tools/macos/arm64-wine-runtime.sh

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

app="$root/Runtime With Spaces.app"
mkdir -p "$app/Contents/bin"
printf '#!/bin/sh\nexit 0\n' > "$app/Contents/bin/wine"
chmod +x "$app/Contents/bin/wine"

test "$(WINMAC_WINE_ARM64_RUNTIME="$app" winmac_arm64_runtime_wine)" = "$app/Contents/bin/wine"
test "$(WINMAC_WINE_ARM64_RUNTIME="$app/Contents/bin/wine" winmac_arm64_runtime_wine)" = "$app/Contents/bin/wine"

if WINMAC_WINE_ARM64_RUNTIME="$root/missing.app" winmac_arm64_runtime_wine >/dev/null 2>&1; then
    echo "a missing runtime unexpectedly resolved" >&2
    exit 1
fi

echo "ARM64 Wine runtime resolution passed"
