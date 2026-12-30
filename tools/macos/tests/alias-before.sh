#!/bin/sh
# Which barriers a program named by WINMAC_MTL4_ALIAS_BEFORE gets (tools/metal/bridge/alias-before.h). Needs no Mac.
set -eu
root=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/check.c" <<'C'
#include <stdio.h>
#include "alias-before.h"

static int failed;
static void want(int ok, const char *what) { if (!ok && !failed) printf("FAILED: %s\n", what); if (!ok) failed = 1; }

int main(void)
{
    want(!alias_is_named(0) && !alias_is_named(7), "nothing is named with the switch off");
    want(alias_name(7) && alias_name(9) && alias_name(7) && !alias_name(0), "a pipeline is named, and 0 is none");
    want(alias_is_named(7) && alias_is_named(9) && !alias_is_named(8) && !alias_is_named(0), "the named ones and no other");
    alias_forget(7);
    want(alias_is_named(7), "handed out twice, released once: still named");
    alias_forget(7); alias_forget(8); alias_forget(0);
    want(!alias_is_named(7) && alias_is_named(9) && !alias_is_named(0), "a released pipeline's address names nothing");
    for (int i = 0; i < 10 * ALIAS_NAMED_MAX; i++) {
        want(alias_name(100 + i) && alias_is_named(100 + i), "released ones leave their place to later ones");
        alias_forget(100 + i);
    }
    int taken = 1; // 9
    while (taken <= ALIAS_NAMED_MAX && alias_name(1000 + taken)) taken++;
    want(taken == ALIAS_NAMED_MAX && !alias_is_named(1000 + taken), "a full list says so");
    want(alias_is_named(9) && alias_is_named(1001), "and keeps what it has");

    want(alias_named_needs(0, 0, 1) == 0, "nothing written: no barrier");
    want(alias_named_needs(1, 0, 1) == ALIAS_AFTER_COMPUTE, "compute of an earlier encoder");
    want(alias_named_needs(0, 1, 1) == ALIAS_AFTER_RENDER, "a render pass");
    want(alias_named_needs(0, 0, 0) == ALIAS_INSIDE, "work of the same encoder");

    // Random streams of commands: a named program sees every write before it; the others ask for nothing.
    unsigned seed = 42;
    for (int run = 0; run < 100000; run++) {
        int due = 0, due_render = 0, open = 0, opened_at = -1;
        int by_compute = 0, by_render = 0, inside = 0; // writes not yet visible at other addresses
        for (int at = 0; at < 32; at++) {
            seed = seed * 1664525u + 1013904223u;
            const unsigned dice = seed >> 29;
            if (dice == 0) { // a render pass that writes buffers ends the compute encoder
                if (open) { due = 1; by_compute |= inside; inside = 0; open = 0; }
                due_render = 1; by_render = 1;
                continue;
            }
            if (dice == 1 && open) { due = 1; by_compute |= inside; inside = 0; open = 0; } // the bridge ends it itself
            if (!open) { open = 1; opened_at = at; }
            if (dice < 4) {
                const unsigned needs = alias_named_needs(due, due_render, opened_at == at);
                if (needs & ALIAS_AFTER_COMPUTE) by_compute = 0;
                if (needs & ALIAS_AFTER_RENDER) by_render = 0;
                if (needs & (ALIAS_AFTER_COMPUTE | ALIAS_AFTER_RENDER)) due = due_render = 0;
                if (needs & ALIAS_INSIDE) inside = 0;
                want(!by_compute && !by_render && !inside, "a named program sees every write before it");
            }
            inside = 1; // it writes
        }
    }
    return failed;
}
C
${CC:-cc} -std=gnu11 -O1 -Wall -Wextra -Werror -I"$root/tools/metal/bridge" "$tmp/check.c" -o "$tmp/check"
"$tmp/check"
# The bridge's side, read from its text.
bridge="$root/tools/metal/bridge"
submit="$bridge/mtl4-cmd-submit.h"
fail() { echo "FAILED: $1"; exit 1; }
# Both kinds of dispatch ask, for the pipeline they set next, and so before the dispatch itself.
[ "$(grep -c 'M4_ALIAS_BEFORE(o\[' "$submit")" = 2 ] || fail "a dispatch in mtl4-cmd-submit.h does not ask"
for o in 0 8; do
    grep -A1 "M4_ALIAS_BEFORE(o\[$o\]);" "$submit" | tail -1 | grep -q "if (cur_cpipe != o\[$o\]) {" ||
        fail "the dispatch of o[$o] does not ask straight before it sets its pipeline"
done
[ "$(grep -c 'alias_opened_at = at;' "$submit")" = 1 ] || fail "nobody notes where a compute encoder opens"
grep -A4 'if (!ok) {' "$submit" | grep -q 'mtl4_alias_due = mtl4_alias_due_cpass = mtl4_alias_due_render = mtl4_alias_due_pass = 1;' ||
    fail "a command buffer thrown away takes its barriers with it"
# Both ways to release a handle forget it first.
for f in "$root/tools/macos/metal-bridge.sh" "$bridge/release-batch.h"; do
    awk '/alias_forget\(/ { asked = 1 } /__bridge_transfer id\)/ { if (!asked) bad = 1; n++ } END { exit bad || n != 1 }' "$f" ||
        fail "$(basename "$f") releases a pipeline that stays named"
done
echo "alias-before: passed"
