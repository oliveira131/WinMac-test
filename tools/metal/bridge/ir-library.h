// A converted shader library out of its file in the IR cache.
//
// Metal keeps the data a library is made of for as long as the library lives, and the cache of them (ir_cache) lives as
// long as the game: thousands of them. WINMAC_LEAN_SHADERS=1 (or `libraries`, this half alone) hands
// Metal the file itself, mapped, in place of a copy (tried on an M5 Pro, Apple family 10,
// outside the game). macOS can drop such pages and read them again, so they do not count as the game's memory. A file of
// this cache is written under another name and renamed, never changed in place; one that is replaced or deleted
// meanwhile stays whole for the map.
#pragma once
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>

static int lean_libraries(void)
{
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("WINMAC_LEAN_SHADERS");
        on = v && (!strcmp(v, "1") || !strcmp(v, "libraries"));
    }
    return on;
}

static _Atomic u64 lean_mapped, lean_mapped_bytes;

static id<MTLLibrary> ir_library(const uint8_t *p, size_t length, uint32_t magic, dispatch_block_t done, NSString **out_entry, NSString **out_reflected)
{
    uint32_t h[4];
    if (length >= 16) memcpy(h, p, 16);
    if (length < 16 || h[0] != magic || (size_t)16 + h[1] + h[2] + h[3] != length || h[1] == 0 || h[3] == 0) {
        if (done) done();
        return nil;
    }
    NSString *e_str = [[NSString alloc] initWithBytes:p + 16 length:h[1] encoding:NSUTF8StringEncoding];
    NSString *j_str = h[2] ? [[NSString alloc] initWithBytes:p + 16 + h[1] length:h[2] encoding:NSUTF8StringEncoding] : nil;
    // With `done` the data is not copied: the block runs when Metal has let go of it.
    dispatch_data_t data = done ? dispatch_data_create(p + 16 + h[1] + h[2], h[3], NULL, done)
                                : dispatch_data_create(p + 16 + h[1] + h[2], h[3], NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *lib_err = nil;
    id<MTLLibrary> lib = [device newLibraryWithData:data error:&lib_err];
    if (!lib || !e_str) return nil;
    *out_entry = e_str;
    *out_reflected = j_str;
    return lib;
}

static id<MTLLibrary> ir_load_file(NSString *path, uint32_t magic, NSString **out_entry, NSString **out_reflected)
{
    if (lean_libraries()) {
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return nil;
        struct stat s;
        size_t length = fstat(fd, &s) == 0 && s.st_size > 0 ? (size_t)s.st_size : 0;
        void *map = length ? mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
        close(fd);
        if (map != MAP_FAILED) {
            id<MTLLibrary> lib = ir_library(map, length, magic, ^{ munmap(map, length); }, out_entry, out_reflected);
            if (lib) {
                u64 n = atomic_fetch_add(&lean_mapped, 1) + 1, bytes = atomic_fetch_add(&lean_mapped_bytes, length) + length;
                if ((n & (n - 1)) == 0 || n % 1000 == 0) // 1, 2, 4 ... and every 1,000th
                    fprintf(stderr, "winmac_metal: %llu converted libraries mapped from their files, %llu MiB not copied (WINMAC_LEAN_SHADERS)\n", n, bytes >> 20);
            }
            return lib;
        }
        // No map (a volume without them): read, as without the switch.
    }
    NSData *blob = [NSData dataWithContentsOfFile:path];
    return ir_library(blob.bytes, blob.length, magic, nil, out_entry, out_reflected);
}
