#!/bin/sh
# WINMAC_METALFX_FG_SETTLE at 100 km/h and 17 rendered frames a second, 8 bits: walls and poles that leave through the sides
# must not leave a ghost there. The street of fg-settle-same.sh is drawn at half time as well, and the made picture is
# compared with that. Apple family 9 or 10 only. No Wine, no title files.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
same=tools/macos/tests/fg-settle-same.sh
sed -n '/^static BOOL fg_project_encode_mtl4(/,/^}/p' tools/metal/bridge/mtl4-fx.h > "$root/encode.h"
sed -n "/<<'STEP'\$/,/^STEP\$/p" "$same" | sed '1d;$d' > "$root/step.m"
# Its street, at 1280x800 and with the motion of every wall; then how both pictures are filled.
sed -n "/<<'HOST'\$/,/^static float over(/p" "$same" | sed '1d;$d' | sed 's/W = 2304, H = 1440, IW = 1552, IH = 970/W = 1280, H = 800, IW = 800, IH = 496/; /and some of it lost its motion/d' > "$root/side.m"
cat >> "$root/side.m" <<'HOST'
static id<MTLTexture> tex(MTLPixelFormat f, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [device newTextureWithDescriptor:d];
    way[0].keep(t);
    return t;
}
static void fill(id<MTLTexture> t, const void *p, int texel) { [t replaceRegion:MTLRegionMake2D(0, 0, t.width, t.height) mipmapLevel:0 withBytes:p bytesPerRow:t.width * texel]; }
static void draw(uint32_t *px, struct view v, struct view p, float t)
{
    dispatch_apply(H, dispatch_get_global_queue(0, 0), ^(size_t y) {
        for (int x = 0; x < W; x++) {
            float c[3] = { 0 };
            for (int s = 0; s < 4; s++) {
                struct hit h = look((x + 0.25f + 0.5f * (s & 1)) / W, (y + 0.25f + 0.5f * (s >> 1)) / H, v, p, t);
                c[0] += h.r; c[1] += h.g; c[2] += h.b;
            }
            uint32_t q = 255u << 24;
            for (int i = 0; i < 3; i++) q |= (uint32_t)(fminf(c[i] / 4, 1) * 254 + 0.5f) << (8 * i);
            px[y * W + x] = q;
        }
    });
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device || ![device supportsFamily:(MTLGPUFamily)1009]) { puts("fg-side: not Apple family 9 or 10, nothing checked"); return 0; }
        void *l = dlopen(argv[1], RTLD_NOW);
        if (!l) { fprintf(stderr, "%s\n", dlerror()); return 1; }
        *(void **)&way[0].init = dlsym(l, "step_init"); *(void **)&way[0].keep = dlsym(l, "step_keep"); *(void **)&way[0].make = dlsym(l, "step_make");
        if (!way[0].init(device)) { fputs("fg-side: not ready\n", stderr); return 1; }
        const MTLPixelFormat f = MTLPixelFormatRGBA8Unorm;
        id<MTLTexture> pic[2] = { tex(f, W, H), tex(f, W, H) }, ui = tex(f, W, H), out = tex(f, W, H), depth = tex(MTLPixelFormatR32Float, IW, IH), motion = tex(MTLPixelFormatRG32Float, IW, IH);
        uint32_t *px = malloc(N * 4), *want = malloc(N * 4);
        float *z = malloc(M * 4), *m = malloc(M * 8);
        struct view v = { 0.4f, 600, 0.02f, 1954 }, p = v;
        for (int n = 0; n < 4; n++) @autoreleasepool {
            p = v; v.z += 1.65f;
            const struct view now = v, before = p;
            draw(px, now, before, n);
            dispatch_apply(IH, dispatch_get_global_queue(0, 0), ^(size_t y) {
                for (int x = 0; x < IW; x++) {
                    float sx = (x + 0.5f) / IW, sy = (y + 0.5f) / IH;
                    struct hit h = look(sx, sy, now, before, n);
                    size_t i = y * IW + x;
                    z[i] = h.depth; m[2 * i] = (h.px - sx) * IW; m[2 * i + 1] = (h.py - sy) * IH;
                }
            });
            fill(pic[n & 1], px, 4); fill(ui, px, 4); fill(depth, z, 4); fill(motion, m, 8);
            id<MTLTexture> t[8] = { pic[n & 1], pic[~n & 1], ui, out, depth, motion, nil, nil };
            if (way[0].make(t, FOV, !n) < 0) { fputs("fg-side: no picture made\n", stderr); return 1; }
        }
        struct view mid = { v.x, 0.5f * (v.z + p.z), v.yaw, v.seed };
        draw(want, mid, mid, 2.5f);
        [out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        double off = 0; long count = 0;
        for (int y = 0; y < 450; y++) for (int x = 0; x < W; x++) { // the outer fifth of the picture above the road, beside the smoke
            if (x >= 256 && x < 1152) continue;
            for (int c = 0; c < 24; c += 8) off += abs((int)(px[y * W + x] >> c & 255) - (int)(want[y * W + x] >> c & 255));
            count += 3;
        }
        off /= count;
        printf("fg-side: the sides are %.2f of 255 off on average\n", off);
        if (off > LIMIT) { puts("fg-side: FAILED, a ghost at the sides"); return 1; }
    }
    return 0;
}
HOST
flags="-O2 -Wall -Wno-unused-function -Wno-unused-variable -fobjc-arc -mmacosx-version-min=26.0 -framework Foundation -framework Metal"
clang $flags -dynamiclib -I. -I"$root" "$root/step.m" -o "$root/step.dylib"
clang $flags -DLIMIT="${FG_SIDE_LIMIT:-5.0}" "$root/side.m" -o "$root/side"
WINMAC_METALFX_FG_SETTLE=1 "$root/side" "$root/step.dylib"
