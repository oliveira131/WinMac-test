// WINMAC_MTL4_ALIAS_BEFORE: writes through other GPU addresses of the same memory are made visible before the named
// compute programs only, in place of everywhere (WINMAC_MTL4_ALIAS_VISIBILITY, which must be 0 with it;
// crates/winmac-gpu/src/metal/alias_before.rs names the programs' pipelines). The culls count instances through the raw
// view of all geometry memory, and the two programs after them reach the counts through the buffer of the physical
// section: two addresses of one memory.
// The first part is plain C, tested by tools/macos/tests/alias-before.sh.
#pragma once
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

enum { ALIAS_NAMED_MAX = 16 };
static _Atomic uint64_t alias_named_pipes[ALIAS_NAMED_MAX]; // 0: a free place
static _Atomic int alias_named_n; // places ever used
static pthread_mutex_t alias_named_lock = PTHREAD_MUTEX_INITIALIZER; // for changes

// Whether `pipe` is one of the named programs' pipelines. Nothing is named with the switch off.
static inline int alias_is_named(uint64_t pipe)
{
    const int n = pipe ? atomic_load_explicit(&alias_named_n, memory_order_acquire) : 0;
    for (int i = 0; i < n; i++)
        if (atomic_load_explicit(&alias_named_pipes[i], memory_order_relaxed) == pipe) return 1;
    return 0;
}

// Puts `to` in the first place that holds `from`; 0 if none does. A pipeline handed out twice has two places.
static int alias_put(uint64_t from, uint64_t to)
{
    pthread_mutex_lock(&alias_named_lock);
    int i = 0;
    while (i < ALIAS_NAMED_MAX && atomic_load(&alias_named_pipes[i]) != from) i++;
    if (i < ALIAS_NAMED_MAX) {
        atomic_store(&alias_named_pipes[i], to);
        if (i >= atomic_load(&alias_named_n)) atomic_store_explicit(&alias_named_n, i + 1, memory_order_release);
    }
    pthread_mutex_unlock(&alias_named_lock);
    return i < ALIAS_NAMED_MAX;
}

// Pipelines are made on several threads. 0: no room, `pipe` gets no barriers.
static int alias_name(uint64_t pipe) { return pipe && alias_put(0, pipe); }

// Before any handle is released: Metal gives a released pipeline's address to another one.
static inline void alias_forget(uint64_t handle)
{
    if (alias_is_named(handle)) alias_put(handle, 0);
}

// The barriers a named program needs before it: against compute work and render passes of earlier encoders whose writes
// no compute encoder has made visible since, and inside its own encoder unless that was opened for this very dispatch.
enum { ALIAS_AFTER_COMPUTE = 1, ALIAS_AFTER_RENDER = 2, ALIAS_INSIDE = 4 };
static inline unsigned alias_named_needs(int due, int due_render, int opened_here)
{
    return (due ? ALIAS_AFTER_COMPUTE : 0u) | (due_render ? ALIAS_AFTER_RENDER : 0u) | (opened_here ? 0u : ALIAS_INSIDE);
}

#ifdef __OBJC__
// Entry 33.
struct alias_named_args { uint64_t pipeline, named; };
static NTSTATUS alias_named(void *p)
{
    struct alias_named_args *a = p;
    a->named = (uint64_t)alias_name(a->pipeline);
    return 0;
}

// Under submit_lock: the command the open compute encoder was opened for, and counts for a line now and then.
static u64 alias_opened_at, alias_named_count[3];
static void alias_named_line(unsigned needs)
{
    alias_named_count[0]++;
    alias_named_count[1] += (needs & (ALIAS_AFTER_COMPUTE | ALIAS_AFTER_RENDER)) != 0;
    alias_named_count[2] += (needs & ALIAS_INSIDE) != 0;
    if (alias_named_count[0] % 8192) return;
    fprintf(stderr, "winmac_metal: mtl4 alias before named programs: %llu dispatches, barriers against earlier encoders %llu, "
            "inside their encoder %llu\n", alias_named_count[0], alias_named_count[1], alias_named_count[2]);
}

// Straight before the dispatch of `pipe`, its other barriers encoded.
#define M4_ALIAS_BEFORE(pipe) do { \
    if (alias_is_named(pipe)) { \
        const unsigned _needs = alias_named_needs(mtl4_alias_due, mtl4_alias_due_render, alias_opened_at == at); \
        if (_needs & (ALIAS_AFTER_COMPUTE | ALIAS_AFTER_RENDER)) { \
            [ce4 barrierAfterQueueStages:M4_CE_ALL3 | (_needs & ALIAS_AFTER_RENDER ? M4_ALL_RENDER : 0) beforeStages:M4_CE_ALL3 \
                       visibilityOptions:MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias]; \
            mtl4_alias_due = 0; mtl4_alias_due_render = 0; \
        } \
        if (_needs & ALIAS_INSIDE) \
            [ce4 barrierAfterEncoderStages:M4_CE_ALL3 beforeEncoderStages:MTLStageDispatch \
                         visibilityOptions:MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias]; \
        alias_named_line(_needs); \
    } \
} while (0)
#endif
