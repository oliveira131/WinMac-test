#!/bin/sh
# WINMAC_CONSOLE picks the console profile for play-main-mac.sh too; a --console argument wins over it.
# Captures the launcher's arguments without running Wine.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cp tools/macos/play-main-mac.sh "$dir/"
cat > "$dir/winmac.sh" <<'STUB'
#!/bin/sh
echo "$* plane=${WINMAC_PRESENT_PLANE-unset}"
STUB
chmod +x "$dir/winmac.sh"
launch() { env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@"; }
main="$dir/play-main-mac.sh"
test "$(launch sh "$main" test.exe)" = 'run --execute test.exe plane=unset'
test "$(launch WINMAC_CONSOLE= sh "$main" test.exe)" = 'run --execute test.exe plane=unset'
test "$(launch WINMAC_CONSOLE=series-s sh "$main" test.exe --strict)" = 'run --execute test.exe --console series-s --strict plane=0'
test "$(launch WINMAC_CONSOLE=series-x sh "$main" test.exe --console series-s)" = 'run --execute test.exe --console series-s plane=0'
test "$(launch WINMAC_CONSOLE=series-x sh "$main" test.exe --console=series-s)" = 'run --execute test.exe --console=series-s plane=0'
# Only an option of its own counts, not text inside another argument or anything after --.
test "$(launch WINMAC_CONSOLE=series-s sh "$main" test.exe '/a --console b')" = 'run --execute test.exe --console series-s /a --console b plane=0'
test "$(launch WINMAC_CONSOLE=series-s sh "$main" test.exe -- --console=x)" = 'run --execute test.exe --console series-s -- --console=x plane=0'
echo "console-switch: ok"
