// Read-only inspection of the AudioToolbox functions loaded from the dyld cache.
// Modes:
//   inspect-audio <symbol> [offset] [length]   disassemble
//   inspect-audio scan <text>                  scan AudioToolbox segments for a string
#include <dlfcn.h>
#include <inttypes.h>
#include <ptrauth.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <mach-o/loader.h>
#include <mach-o/getsect.h>

typedef void *LLVMDisasmContextRef;
typedef LLVMDisasmContextRef (*CreateDisasmProc)(const char *, void *, int, void *, void *);
typedef size_t (*DisasmProc)(LLVMDisasmContextRef, uint8_t *, uint64_t, uint64_t, char *, size_t);

static int scan_mode(const char *needle) {
    void *audio = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW | RTLD_LOCAL);
    if (audio == NULL) {
        fprintf(stderr, "AudioToolbox: %s\n", dlerror());
        return 1;
    }
    void *symbol = dlsym(audio, "AudioServicesPlaySystemSound");
    Dl_info info = {0};
    if (symbol == NULL || !dladdr(symbol, &info) || info.dli_fbase == NULL) {
        fprintf(stderr, "no base\n");
        return 1;
    }
    const uint8_t *base = (const uint8_t *)info.dli_fbase;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)base;
    if (mh->magic != MH_MAGIC_64) {
        fprintf(stderr, "not mach-o 64\n");
        return 1;
    }
    size_t needleLength = strlen(needle);
    if (needleLength == 0) {
        return 1;
    }
    const uint8_t *cursor = base + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if ((seg->initprot & VM_PROT_READ) && seg->filesize > 0 && seg->vmsize < (1ULL << 32)) {
                const uint8_t *start = base + seg->vmaddr; // assumes base == 0 image slide applied to vmaddr 0? use fileoff mapping
                // Use vmaddr relative to the __TEXT vmaddr to compute file offset.
            }
        }
        cursor += lc->cmdsize;
    }
    // Simpler: scan all readable segments using fileoff->address = base + vmaddr - text_vmaddr.
    const struct segment_command_64 *textSeg = NULL;
    cursor = base + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                textSeg = seg;
            }
        }
        cursor += lc->cmdsize;
    }
    if (textSeg == NULL) {
        fprintf(stderr, "no __TEXT\n");
        return 1;
    }
    uint64_t textVM = textSeg->vmaddr;
    int hits = 0;
    cursor = base + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if ((seg->initprot & VM_PROT_READ) && seg->filesize > 0) {
                const uint8_t *segStart = base + (seg->vmaddr - textVM);
                const uint8_t *segEnd = segStart + seg->filesize;
                for (const uint8_t *p = segStart; p + needleLength <= segEnd; p++) {
                    if (memcmp(p, needle, needleLength) == 0) {
                        // Print printable context.
                        char ctx[256];
                        size_t n = 0;
                        const uint8_t *cs = p;
                        while (cs > segStart && p - cs < 96 && cs[-1] >= 0x20 && cs[-1] < 0x7f) cs--;
                        const uint8_t *ce = p;
                        while (ce < segEnd && ce - p < 160 && *ce >= 0x20 && *ce < 0x7f) ce++;
                        size_t len = (size_t)(ce - cs);
                        if (len >= sizeof(ctx)) len = sizeof(ctx) - 1;
                        memcpy(ctx, cs, len);
                        ctx[len] = 0;
                        printf("[%s +0x%llx] %s\n", seg->segname, (unsigned long long)(p - segStart), ctx);
                        if (++hits >= 40) return 0;
                        p = ce; // skip
                    }
                }
            }
        }
        cursor += lc->cmdsize;
    }
    printf("hits=%d\n", hits);
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 2 && strcmp(argv[1], "scan") == 0) {
        return scan_mode(argv[2]);
    }

    const char *bin = getenv("APELIN_TOOLCHAIN_BIN");
    if (bin == NULL || bin[0] == '\0') {
        fprintf(stderr, "APELIN_TOOLCHAIN_BIN is required\n");
        return 1;
    }
    char path[4096];
    int pathLength = snprintf(path, sizeof(path), "%s/../lib/libLTO.dylib", bin);
    if (pathLength < 0 || (size_t)pathLength >= sizeof(path)) {
        return 1;
    }
    void *llvm = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (llvm == NULL) {
        fprintf(stderr, "LLVM: %s\n", dlerror());
        return 1;
    }
    void (*initialize)(void) = dlsym(llvm, "lto_initialize_disassembler");
    CreateDisasmProc create = dlsym(llvm, "LLVMCreateDisasm");
    DisasmProc disasm = dlsym(llvm, "LLVMDisasmInstruction");
    if (initialize == NULL || create == NULL || disasm == NULL) {
        fprintf(stderr, "Missing LLVM disassembly API\n");
        return 1;
    }
    initialize();
    LLVMDisasmContextRef context = create("arm64-apple-ios", NULL, 0, NULL, NULL);
    if (context == NULL) {
        fprintf(stderr, "Could not create ARM64 disassembler\n");
        return 1;
    }
    void *audio = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW | RTLD_LOCAL);
    if (audio == NULL) {
        fprintf(stderr, "AudioToolbox: %s\n", dlerror());
        return 1;
    }
    const char *name = argc > 1 ? argv[1] : "AudioServicesPlaySystemSoundWithOptions";
    void *symbol = dlsym(audio, name);
    if (symbol == NULL) {
        fprintf(stderr, "%s: %s\n", name, dlerror());
        return 1;
    }
    uintptr_t base = (uintptr_t)ptrauth_strip(symbol, ptrauth_key_function_pointer);
    size_t offset = argc > 2 ? (size_t)strtoull(argv[2], NULL, 0) : 0;
    size_t length = argc > 3 ? (size_t)strtoull(argv[3], NULL, 0) : 512;
    if (offset > 65536 || length > 16384 || (offset & 3) || (length & 3)) {
        fprintf(stderr, "Inspection range must be aligned and bounded\n");
        return 1;
    }
    printf("%s at 0x%" PRIxPTR " + 0x%zx\n", name, base, offset);
    for (size_t i = offset; i < offset + length; i += 4) {
        uintptr_t pc = base + i;
        uint32_t word;
        memcpy(&word, (const void *)pc, sizeof(word));
        char instruction[1024] = "";
        disasm(context, (uint8_t *)pc, 4, pc, instruction, sizeof(instruction));
        printf("+0x%04zx  %08x %s", i, word, instruction);
        if ((word & 0x7c000000) == 0x14000000) {
            int64_t immediate = ((int64_t)(int32_t)(word << 6)) >> 4;
            uintptr_t destination = pc + immediate;
            Dl_info info = {0};
            if (dladdr((void *)destination, &info) && info.dli_sname != NULL) {
                printf(" ; %s + 0x%" PRIxPTR, info.dli_sname, destination - (uintptr_t)info.dli_saddr);
            } else {
                printf(" ; destination=0x%" PRIxPTR, destination);
            }
        }
        putchar('\n');
    }
    return 0;
}
