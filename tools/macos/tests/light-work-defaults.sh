#!/bin/sh
# The shorter processor work is on for every Apple family; the GPU's joined depth copies, uncleared scratch buffer and
# cheaper estimated light on family 10 only, as are direct indirect dispatches (5). A value set by hand wins. Runs the launcher without Wine, with a stand-in GPU probe.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/tools/macos" "$dir/target/metal"
cp tools/macos/play-main-mac.sh "$dir/tools/macos/"
cat > "$dir/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
for k in SLEEP_PLAIN TASK_YIELDS HIDDEN_CHECK BONE_MATRICES PATH_TABLE MIXER_FILTER DETAIL_WITH_INPUT; do eval "printf %s \"\${WINMAC_$k-u}\""; done
printf ' '
for k in METAL_TWIN_JOIN METAL_BLIT_SCRATCH METAL_AMBIENT_FAST_TRIG METAL_AMBIENT_CACHED_GROUPS; do eval "printf %s \"\${WINMAC_$k-u}\""; done
echo " ${WINMAC_METAL_DIRECT_INDIRECT_COMPUTE-u}"
STUB
cat > "$dir/target/metal/gpu-family" <<'STUB'
#!/bin/sh
[ -n "$TEST_FAMILY" ] || exit 1
echo "$TEST_FAMILY"
STUB
chmod +x "$dir/tools/macos/winmac.sh" "$dir/target/metal/gpu-family"
launch() {
    family=$1; shift
    env -i PATH="$PATH" TEST_FAMILY="$family" WINMAC_GPU=metal RAYS=0 "$@" \
        sh "$dir/tools/macos/play-main-mac.sh" test.exe --console series-s
}
test "$(launch 1010)" = "1111111 1111 5"
for family in 1007 1008 1009 ''; do test "$(launch "$family")" = "1111111 uuuu 0"; done
test "$(launch 1010 WINMAC_HIDDEN_CHECK=0 WINMAC_METAL_TWIN_JOIN=0)" = "1101111 0111 5"
echo "light-work-defaults: ok"
