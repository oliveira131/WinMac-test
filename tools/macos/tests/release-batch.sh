#!/bin/sh
# Regression check for tools/metal/bridge/release-batch.h (WINMAC_METAL_RELEASE_BATCH=1):
# verifies that batched handle release frees pooled texture/buffer views (WINMAC_METAL_VIEW_POOL=1)
# so their parent MTLTexture/MTLBuffer and owning MTLHeap are not leaked, and invokes the same
# per-handle cleanup hooks as release_handle() (pass_reuse_release, direct_released, ps_take, alias_forget).
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
bridge="$root/tools/metal/bridge"

# Static check (runs anywhere, including Linux CI): release-batch.h must call every cleanup hook release_handle() calls.
for hook in view_pool_release ps_take pass_reuse_release release_kind direct_released alias_forget; do
    grep -q "$hook" "$bridge/release-batch.h" || { echo "release-batch: missing $hook in release-batch.h" >&2; exit 1; }
done
echo "release-batch: static hook check passed"

[ "$(uname)" = Darwin ] || { echo "release-batch: SKIPPED on Metal (not a Mac)"; exit 0; }
case "$(xcrun --show-sdk-version)" in
    1[0-9]*|[0-9].*) echo "release-batch: SKIPPED on Metal (needs macOS 26's SDK)"; exit 0;;
esac

tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-release-batch.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/check.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef uint64_t u64;
typedef int NTSTATUS;
#define WINMAC_HAVE_MTL4 1
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "release-batch: line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static id<MTLDevice> device;
static _Atomic u64 tex_heap_free_gen = 1;
static _Atomic long long placed_heaps, placed_heap_bytes, mem_wrap, mem_buf, mem_tex;
static os_unfair_lock pend_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock residency_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray *pend_add, *pend_remove;
static id residency;
static int residency_dirty;
static int pace_release;

static int pace_on(void) { return 0; }
static u64 now_ns(void) { return 2000000000ull; }
static void pace_note(int *p, u64 dt) { (void)p; (void)dt; }
static int res_queue_on(void) { return 0; }

static int n_conc, n_ps, n_alias, n_shadow, n_pass_reuse, n_direct, n_prune, n_unres;
static void conc_drop(u64 h) { (void)h; n_conc++; }
static u64 ps_take(u64 h) { (void)h; n_ps++; return 0; }
static void alias_forget(u64 h) { (void)h; n_alias++; }
static void shadowRelease(u64 h) { (void)h; n_shadow++; }
static void pass_reuse_release(u64 h) { (void)h; n_pass_reuse++; }
static void direct_released(id obj) { (void)obj; n_direct++; }
static void prune_empty_tex_heaps(void) { n_prune++; }
static void residency_batch_remove(id res, NSArray *arr) { (void)res; n_unres += (int)arr.count; }

#include "release-kind.h"
#include "view-pool.h"
#include "release-batch.h"

int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) { puts("release-batch: SKIPPED on Metal (no device)"); return 0; }

        // 1. Pooled view over a standalone buffer: release_batch must release the pool slot AND drop the parent.
        __weak id<MTLBuffer> weak_buf = nil;
        u64 pooled_buf_view = 0, rid = 0;
        @autoreleasepool {
            id<MTLBuffer> buf = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
            CHECK(buf);
            weak_buf = buf;
            MTLTextureDescriptor *bd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                              width:16
                                                                                    resourceOptions:buf.resourceOptions
                                                                                              usage:MTLTextureUsageShaderRead];
            pooled_buf_view = view_pool_buffer(buf, bd, 0, 64, &rid);
            if (!pooled_buf_view) { puts("release-batch: SKIPPED on Metal (no texture view pools)"); return 0; }
        }
        @autoreleasepool { CHECK(weak_buf != nil && view_pool_live == 1); }

        // 2. Pooled view over a heap-backed texture: release_batch must release the pool slot, drop the heap texture,
        //    bump tex_heap_free_gen, and allow prune_empty_tex_heaps() to run.
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.size = 1 << 20;
        hd.storageMode = MTLStorageModePrivate;
        id<MTLHeap> heap = [device newHeapWithDescriptor:hd];
        CHECK(heap);
        __weak id<MTLTexture> weak_heap_tex = nil;
        u64 pooled_tex_view = 0;
        @autoreleasepool {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            id<MTLTexture> ht = [heap newTextureWithDescriptor:td];
            CHECK(ht);
            weak_heap_tex = ht;
            pooled_tex_view = view_pool_texture(ht, MTLPixelFormatRGBA8Unorm, MTLTextureType2D,
                                                NSMakeRange(0, 1), NSMakeRange(0, 1), MTLTextureSwizzleChannelsDefault, &rid);
            CHECK(pooled_tex_view);
        }
        @autoreleasepool { CHECK(weak_heap_tex != nil && view_pool_live == 2); }

        // 3. Regular standalone texture handle: release_batch must run all per-handle hooks and unresident it.
        __weak id<MTLTexture> weak_reg_tex = nil;
        u64 reg_tex_handle = 0;
        @autoreleasepool {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> rt = [device newTextureWithDescriptor:td];
            CHECK(rt);
            weak_reg_tex = rt;
            atomic_store(&mem_tex, (long long)rt.allocatedSize);
            reg_tex_handle = (u64)(uintptr_t)(__bridge_retained void *)rt;
        }

        // Release all three together in one batch (exact scenario when WINMAC_METAL_RELEASE_BATCH=1 + WINMAC_METAL_VIEW_POOL=1).
        u64 gen_before = atomic_load(&tex_heap_free_gen);
        u64 batch[3] = { pooled_buf_view, pooled_tex_view, reg_tex_handle };
        struct release_batch_args args = { .handles = (u64)(uintptr_t)batch, .count = 3 };
        @autoreleasepool { CHECK(release_batch(&args) == 0); }

        CHECK(view_pool_live == 0);
        CHECK(weak_buf == nil);
        CHECK(weak_heap_tex == nil);
        CHECK(weak_reg_tex == nil);
        CHECK(atomic_load(&tex_heap_free_gen) == gen_before + 1);
        CHECK(atomic_load(&mem_tex) == 0);
        CHECK(n_prune == 1);
        CHECK(n_conc == 1 && n_ps == 1 && n_alias == 1 && n_shadow == 1 && n_pass_reuse == 1 && n_direct == 1 && n_unres == 1);
        puts("release-batch: Metal view-pool and hook checks passed");
    }
    return 0;
}
OBJC

xcrun clang -fobjc-arc -O2 -Wall -Werror -Wno-unused-function -framework Foundation -framework Metal \
    -I"$bridge" "$tmp/check.m" -o "$tmp/check"
MTL_DEBUG_LAYER=1 "$tmp/check"
"$tmp/check"
