#!/usr/bin/env python3
"""
ios_retarget.py - retarget a thin arm64 macOS Mach-O (executable or dylib) so the
iOS dyld will accept it. Header edits, plus (main executable only) two instructions in the engine's
address-space reserve functions - see patch_pool_end().

  1. LC_BUILD_VERSION platform macOS(1) -> iOS(2), sets minos / sdk
  2. rewrites LC_LOAD_DYLIB / WEAK / REEXPORT paths:
       - macOS-only frameworks (AppKit, Cocoa, IOKit, CoreGraphics, ...) -> MacShim
       - /System/Library/Frameworks/X.framework/Versions/A/X -> .../X.framework/X (iOS flat layout)
       - @executable_path/../Frameworks/...  -> @rpath/...
  3. rewrites LC_RPATH the same way
  4. leaves LC_CODE_SIGNATURE untouched (the old signature is simply invalid now;
     re-sign the result yourself with `codesign -f -s <identity>`)

Usage:  ios_retarget.py IN OUT [--minos 18.0] [--sdk 18.0] [--game-folder]
        ios_retarget.py --info FILE

--game-folder: for an app with several game versions (Games/<version>/ in the bundle, picked at launch by the shim):
the executable becomes a loadable library (MH_DYLIB: __PAGEZERO's load command turns into LC_ID_DYLIB, LC_MAIN stays so
the shim can call the game's main), its libraries load from its own Frameworks folder (@loader_path), and the shim is
the app's one copy (@executable_path/Frameworks/libMacShim.dylib).
"""
import os, re, struct, sys, argparse

LC_SEGMENT_64, LC_LOAD_DYLIB, LC_ID_DYLIB = 0x19, 0x0c, 0x0d
LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD = 0x80000018, 0x8000001f, 0x80000023
LC_RPATH, LC_CODE_SIGNATURE, LC_BUILD_VERSION, LC_VERSION_MIN_MACOSX = 0x8000001c, 0x1d, 0x32, 0x24
LC_DYLD_CHAINED_FIXUPS = 0x80000034
# libSystem calls the game makes (Mach-O names: C name + leading underscore) that must see iPad-appropriate answers; the shim exports replacements with the same names
# _mmap/_munmap/_madvise/_mprotect: the engine reserves ~118 GB of address space at startup; an iPhone gets ~65 GB even with
# extended-virtual-addressing, so the shim shrinks the big reservations (see "address-space budget" in MacShim.m)
REROUTE = {"__NSGetExecutablePath", "_sysctlbyname", "_mmap", "_munmap", "_madvise", "_mprotect",
           # @available(macOS 26, *): on iOS dyld answers "no" to every macOS question - Apple's MetalFX frame generation
           # (and the rest of the game's macOS 26 paths) stayed off; the shim answers with the iOS version (26 = 26)
           "__availability_version_check",
           # case-insensitive retry for game paths (the Mac build assumes a case-insensitive file system)
           "_opendir", "_realpath$DARWIN_EXTSN", "_stat", "_access", "_fopen", "_open",
           # Save Test v2: observe directory enumeration and the game-visible home.
           "_readdir", "_closedir", "_lstat", "_fstat", "_mkdir", "_rmdir", "_unlink", "_rename", "_readlink",
           "_getenv", "_getpwuid_r",
           # retry + log failed or short reads (game data on an external SSD; the engine treats a short read as fatal)
           "_read", "_close", "_lseek",
           # audio graph: logged by the shim (render sizes) and switchable off (NoAudio) while hunting a memory corruption
           "_AUGraphStart", "_AUGraphSetNodeInputCallback",
           # CPU count (CPUCount setting): the engine has only ever run on Macs with 8+ cores
           "_sysconf", "_sysctl",
           # online services (GOG Galaxy): the game dlopens libGameServices*.dylib; see MSNoGameServices in the shim
           "_dlopen",
           # Bink video (main-menu background): logged, NoVideo switch
           "_BinkOpenWithOptions", "_BinkStartAsyncThread", "_BinkDoFrameAsyncMulti", "_BinkDoFrameAsyncWait",
           "_BinkRegisterFrameBuffers", "_BinkGetFrameBuffersInfo",
           # thread priorities: Mac values park engine threads on the iPhone's efficiency cores (ThreadQoS switch)
           "_pthread_set_qos_class_self_np",
           # SCHED_RR (fixed priority 41-47) on engine threads: on 6 cores they starved the threads that bring mouse and
           # keyboard input in -> made timeshare at the same priority (RealtimeThreads switch)
           "_pthread_setschedparam", "_pthread_attr_setschedpolicy",
           # spinlock waits: back-to-back yields become short sleeps (less heat/throttling; YieldBackoff switch)
           "_sched_yield",
           # job waits: workers / game thread spin briefly before sleeping (wake-ups are slow on a hot iPhone; JobSpin switch)
           "_dispatch_semaphore_wait", "_os_sync_wait_on_address"}
DYLIB_CMDS = (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD)
PLATFORM_MACOS, PLATFORM_IOS = 1, 2

SHIM = "@rpath/libMacShim.dylib"
# Frameworks whose macOS API surface is missing on iOS: send them to the shim.
# The shim re-exports Foundation / CoreGraphics / Security, so anything iOS does have still resolves.
SHIM_FRAMEWORKS = {"AppKit", "Cocoa", "IOKit", "Carbon", "AudioUnit", "CoreAudio",
                   "CoreGraphics", "Security", "Metal"}
SHIM_DYLIBS = {"/usr/lib/libcurl.4.dylib"}   # not shipped on iOS: shim provides an offline stub

FW_RE = re.compile(r"^/System/Library/Frameworks/(\w+)\.framework/Versions/[A-Z]/\1$")

def ver(s):
    p = [int(x) for x in s.split(".")] + [0, 0]
    return (p[0] << 16) | (p[1] << 8) | p[2]

GAME_FOLDER = False

def map_dylib(p):
    shim = SHIM
    m = FW_RE.match(p)
    if m:
        return shim if m.group(1) in SHIM_FRAMEWORKS else "/System/Library/Frameworks/%s.framework/%s" % (m.group(1), m.group(1))
    if p in SHIM_DYLIBS:
        return shim
    if p.startswith("@executable_path/../Frameworks/"):
        return "@rpath/" + p[len("@executable_path/../Frameworks/"):]
    return None

def map_rpath(p):
    if GAME_FOLDER:                                     # game: Games/<v>/X ; its libraries: Games/<v>/Frameworks/
        return {"@executable_path/../Frameworks": "@loader_path/Frameworks", "@loader_path/../Frameworks": "@loader_path"}.get(p)
    if p in ("@executable_path/../Frameworks", "@loader_path/../Frameworks"):
        return "@executable_path/Frameworks"
    return None

def cstr(b): return bytes(b).split(b"\0", 1)[0].decode("utf-8", "replace")

def thin_arm64(d):
    """If d is a universal (fat) file, return its plain arm64 slice; else return d."""
    if struct.unpack_from(">I", d, 0)[0] != 0xcafebabe:
        return d
    n = struct.unpack_from(">I", d, 4)[0]
    for i in range(n):
        cpu, sub, off, size, _al = struct.unpack_from(">IIIII", d, 8 + 20 * i)
        if cpu == 0x0100000c and (sub & 0xffffff) == 0:      # arm64 (not arm64e)
            return bytearray(d[off:off + size])
    raise SystemExit("universal file has no arm64 slice")

def parse(d):
    magic, cpu, sub, ftype, ncmds, szcmds, flags, _ = struct.unpack_from("<IIIIIIII", d, 0)
    if magic != 0xfeedfacf: raise SystemExit("not a 64-bit little-endian Mach-O")
    if cpu != 0x0100000c:   raise SystemExit("not arm64 (cputype=%#x)" % cpu)
    cmds, off = [], 32
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", d, off); cmds.append((cmd, off, sz)); off += sz
    return dict(ftype=ftype, sub=sub, cmds=cmds)

def name_of(d, off, sz):
    no = struct.unpack_from("<I", d, off + 8)[0]; return no, cstr(d[off + no: off + sz])

def info(path):
    d = thin_arm64(open(path, "rb").read()); m = parse(d)
    print(path, "filetype=%d cpusubtype=%#x" % (m["ftype"], m["sub"] & 0xffffff))
    kinds = {LC_LOAD_DYLIB: "load", LC_LOAD_WEAK_DYLIB: "weak", LC_REEXPORT_DYLIB: "reexport", LC_ID_DYLIB: "id", LC_LOAD_UPWARD: "upward", LC_RPATH: "rpath"}
    for cmd, off, sz in m["cmds"]:
        if cmd == LC_BUILD_VERSION:
            pl, mo, sd = struct.unpack_from("<III", d, off + 8)
            print("  build_version platform=%d minos=%d.%d sdk=%d.%d" % (pl, mo >> 16, (mo >> 8) & 255, sd >> 16, (sd >> 8) & 255))
        elif cmd in kinds:
            print("  %-9s %s" % (kinds[cmd], name_of(d, off, sz)[1]))
        elif cmd == LC_CODE_SIGNATURE:
            print("  code_signature (stale after retarget; re-sign)")

GAME_SRC = None

def retarget(src, dst, minos, sdk):
    global GAME_SRC; GAME_SRC = src                 # baked hooks check this exact binary
    d = bytearray(thin_arm64(open(src, "rb").read())); m = parse(d); log = []; seen = False
    for cmd, off, sz in m["cmds"]:
        if cmd == LC_VERSION_MIN_MACOSX:
            raise SystemExit("legacy LC_VERSION_MIN_MACOSX binary: unsupported")
        if cmd == LC_BUILD_VERSION:
            seen = True
            if struct.unpack_from("<I", d, off + 8)[0] == PLATFORM_MACOS:
                struct.pack_into("<III", d, off + 8, PLATFORM_IOS, ver(minos), ver(sdk))
                log.append("build_version: macOS -> iOS (minos %s, sdk %s)" % (minos, sdk))
        elif cmd in DYLIB_CMDS or cmd == LC_RPATH or cmd == LC_ID_DYLIB:
            no, old = name_of(d, off, sz)
            new = map_rpath(old) if cmd == LC_RPATH else map_dylib(old)
            if new and new != old:
                nb = new.encode() + b"\0"
                if no + len(nb) > sz: raise SystemExit("replacement too long: %s -> %s" % (old, new))
                d[off + no: off + sz] = nb + b"\0" * (sz - no - len(nb))
                log.append("%s -> %s" % (old, new))
    if not seen: raise SystemExit("no LC_BUILD_VERSION: not a modern macOS build")
    log += reroute_imports(d, m)
    if m["ftype"] == 2:                 # MH_EXECUTE
        log += patch_pool_end(d, m) + patch_watchdog(d, m) + patch_pool_sizes(d, m) + patch_free_hook(d, m) + patch_save_path_limit(d, m)
        # the mod support patches only when build.sh bundles the plugin pack (MODS=): a game without plugins runs unchanged
        if os.environ.get("CYPORT_MODS") == "1": log += patch_worldwidget_limit(d, m) + patch_baked_hooks(d, m)
        else: log.append("baked hooks + world widget limit: skipped (no plugin pack, MODS= not set)")
    else: log += patch_steam_signin(d, m)
    log += dedupe_dylibs(d, m)          # it moves load commands, so m["cmds"] offsets are stale afterwards
    if GAME_FOLDER and m["ftype"] == 2: log += make_loadable(d, parse(d))
    if GAME_FOLDER:
        if m["ftype"] != 2: log += add_rpath(d, "@loader_path")             # a game library: its neighbours
        log += add_rpath(d, "@executable_path/Frameworks")                  # the app's one libMacShim
    open(dst, "wb").write(d)
    return log

def add_rpath(d, path):
    """append an LC_RPATH in the free space after the load commands (before the first section's data)"""
    m = parse(d); ncmds, szcmds = struct.unpack_from("<II", d, 16)
    for cmd, off, sz in m["cmds"]:
        if cmd == LC_RPATH and name_of(d, off, sz)[1] == path: return []
    first = len(d)
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i; sf = struct.unpack_from("<I", d, so + 48)[0]
            if sf: first = min(first, sf)
    nb = path.encode() + b"\0"; size = (12 + len(nb) + 7) & ~7; end = 32 + szcmds
    if end + size > first or any(d[end:end + size]): return ["rpath %s: no room after the load commands; NOT added" % path]
    d[end:end + size] = struct.pack("<III", LC_RPATH, size, 12) + nb + b"\0" * (size - 12 - len(nb))
    struct.pack_into("<II", d, 16, ncmds + 1, szcmds + size)
    return ["rpath %s added" % path]

def make_loadable(d, m):
    """MH_EXECUTE -> MH_DYLIB (as LiveContainer does): dyld loads it with dlopen at any address (it is PIE, chained
    fixups are image-relative). __PAGEZERO (4 GB of nothing at address 0) stays a segment - chained fixups count
    segments by index - but shrinks to one page right below __TEXT; LC_ID_DYLIB goes into the free header space.
    LC_MAIN stays for the shim to find the game's main."""
    pz = None
    for cmd, off, sz in m["cmds"]:
        if cmd == LC_SEGMENT_64 and cstr(d[off + 8:off + 24]) == "__PAGEZERO": pz = off
    if pz is None: return ["game folder: no __PAGEZERO; NOT made loadable"]
    vmaddr, vmsize = struct.unpack_from("<QQ", d, pz + 24)
    struct.pack_into("<QQ", d, pz + 24, vmaddr + vmsize - 0x4000, 0x4000)
    name = b"@loader_path/CyberpunkGame.dylib\0"; size = (24 + len(name) + 7) & ~7
    ncmds, szcmds = struct.unpack_from("<II", d, 16); end = 32 + szcmds
    if any(d[end:end + size]): return ["game folder: no header room for LC_ID_DYLIB; NOT made loadable"]
    d[end:end + size] = struct.pack("<IIIIII", LC_ID_DYLIB, size, 24, 2, 0x10000, 0x10000) + name + b"\0" * (size - 24 - len(name))
    struct.pack_into("<II", d, 16, ncmds + 1, szcmds + size)
    struct.pack_into("<I", d, 12, 6)                         # filetype MH_DYLIB
    flags = struct.unpack_from("<I", d, 24)[0]
    struct.pack_into("<I", d, 24, flags & ~0x200000)          # no MH_PIE (executables only)
    return ["game folder: executable -> loadable library (__PAGEZERO one page, LC_ID_DYLIB added, LC_MAIN kept)"]

def reroute_imports(d, m):
    """Chained-fixups images: make `_NSGetExecutablePath` / `_sysctlbyname` bind to the shim instead of libSystem
    (changes only the lib-ordinal byte of those two import records). Replaces fragile dyld interposing."""
    ordinal, n = None, 0
    for cmd, off, sz in m["cmds"]:
        if cmd in DYLIB_CMDS:
            n += 1
            if ordinal is None and cstr(d[off + struct.unpack_from("<I", d, off + 8)[0]: off + sz]) == SHIM: ordinal = n
    fx = [(off, sz) for cmd, off, sz in m["cmds"] if cmd == LC_DYLD_CHAINED_FIXUPS]
    if not fx or ordinal is None or ordinal > 250: return []
    dataoff, datasize = struct.unpack_from("<II", d, fx[0][0] + 8)
    ver, starts, imp_off, sym_off, count, fmt, symfmt = struct.unpack_from("<IIIIIII", d, dataoff)
    if fmt not in (1, 2, 3) or symfmt != 0: return ["chained fixups format %d not handled; not rerouted" % fmt]
    size = {1: 4, 2: 8, 3: 16}[fmt]; done = []
    for i in range(count):
        p = dataoff + imp_off + i * size
        if fmt == 3:
            v = struct.unpack_from("<Q", d, p)[0]; name_off = v >> 32; lib = v & 0xffff
        else:
            v = struct.unpack_from("<I", d, p)[0]; name_off = v >> 9; lib = v & 0xff
        s = dataoff + sym_off + name_off; name = cstr(d[s:s + 64])
        if name in REROUTE:
            if fmt == 3: struct.pack_into("<Q", d, p, (v & ~0xffff) | ordinal)
            else:        struct.pack_into("<I", d, p, (v & ~0xff) | ordinal)
            done.append(name)
    return ["rerouted to shim (ordinal %d): %s" % (ordinal, ", ".join(sorted(set(done))))] if done else []

def dedupe_dylibs(d, m):
    """Several macOS frameworks map to the same @rpath/libMacShim.dylib, which leaves duplicate LC_LOAD_DYLIB commands.
    The normal app launch tolerates that, but dlopen'ing the executable (LiveContainer) collapses duplicates, so every
    import ordinal after the first duplicate shifts onto the wrong library ("Symbol not found: _AUGraphAddNode ...
    Expected in: CoreHaptics"). Keep the first copy of each path, renumber the import ordinals (chained fixups imports +
    symbol table n_desc), and remove the duplicate commands."""
    dylibs = [(cmd, off, sz) for cmd, off, sz in m["cmds"] if cmd in DYLIB_CMDS]
    first, remap, drop = {}, {}, set()
    for i, (cmd, off, sz) in enumerate(dylibs, 1):
        path = name_of(d, off, sz)[1]
        if path in first:
            j = first[path]; drop.add(off)
            if cmd != LC_LOAD_WEAK_DYLIB and dylibs[j - 1][0] == LC_LOAD_WEAK_DYLIB:    # a strong duplicate keeps it strong
                struct.pack_into("<I", d, dylibs[j - 1][1], LC_LOAD_DYLIB)
            remap[i] = remap[j]
        else:
            first[path] = i; remap[i] = len(first)
    if not drop: return []
    if max(remap) > 253: raise SystemExit("too many dylibs to renumber")
    # chained fixups imports
    fx = [off for cmd, off, sz in m["cmds"] if cmd == LC_DYLD_CHAINED_FIXUPS]
    for cmd, off, sz in m["cmds"]:
        if cmd in (0x22, 0x80000022):                                                   # LC_DYLD_INFO(_ONLY): opcode binds
            _ro, _rs, bo, bs, _wo, _ws, lo, ls = struct.unpack_from("<8I", d, off + 8)
            remap_bind_opcodes(d, bo, bs, remap); remap_bind_opcodes(d, lo, ls, remap)
    if fx:
        dataoff = struct.unpack_from("<I", d, fx[0] + 8)[0]
        _v, _st, imp_off, _so, count, fmt, _sf = struct.unpack_from("<IIIIIII", d, dataoff)
        size = {1: 4, 2: 8, 3: 16}[fmt]
        for i in range(count):
            p = dataoff + imp_off + i * size
            if fmt == 3:
                v = struct.unpack_from("<Q", d, p)[0]; lib = v & 0xffff
                if lib in remap: struct.pack_into("<Q", d, p, (v & ~0xffff) | remap[lib])
            else:
                v = struct.unpack_from("<I", d, p)[0]; lib = v & 0xff
                if lib in remap: struct.pack_into("<I", d, p, (v & ~0xff) | remap[lib])
    # symbol table: two-level-namespace library ordinal in the high byte of n_desc (undefined symbols)
    for cmd, off, sz in m["cmds"]:
        if cmd != 0x2: continue                                                         # LC_SYMTAB
        symoff, nsyms = struct.unpack_from("<II", d, off + 8)
        for i in range(nsyms):
            e = symoff + 16 * i
            ntype, desc = d[e + 4], struct.unpack_from("<H", d, e + 6)[0]
            if ntype & 0xe0 or (ntype & 0x0e) != 0: continue                            # stabs / defined symbols
            lib = desc >> 8
            if lib in remap: struct.pack_into("<H", d, e + 6, (desc & 0xff) | (remap[lib] << 8))
    # remove the duplicate load commands
    ncmds, sizeofcmds = struct.unpack_from("<II", d, 16)
    body = b"".join(bytes(d[off:off + sz]) for cmd, off, sz in m["cmds"] if off not in drop)
    d[32:32 + sizeofcmds] = body + b"\0" * (sizeofcmds - len(body))
    struct.pack_into("<II", d, 16, ncmds - len(drop), len(body))
    return ["removed %d duplicate dylib load command(s), import ordinals renumbered" % len(drop)]

def remap_bind_opcodes(d, start, size, remap):
    """Renumber SET_DYLIB_ORDINAL_IMM / _ULEB in a dyld-info bind stream (same byte length; ordinals only shrink)."""
    def uleb(i):
        v = sh = 0
        while True:
            b = d[i]; i += 1; v |= (b & 0x7f) << sh; sh += 7
            if not b & 0x80: return v, i
    def skip_str(i):
        while d[i]: i += 1
        return i + 1
    i, end = start, start + size
    while i < end:
        b = d[i]; op, imm = b & 0xf0, b & 0x0f; i += 1
        if op == 0x10:                                                                  # SET_DYLIB_ORDINAL_IMM
            if imm in remap: d[i - 1] = 0x10 | remap[imm]
        elif op == 0x20:                                                                # SET_DYLIB_ORDINAL_ULEB
            v, j = uleb(i)
            if v in remap:
                n, w = j - i, remap[v]
                for k in range(n): d[i + k] = ((w >> (7 * k)) & 0x7f) | (0x80 if k < n - 1 else 0)
            i = j
        elif op == 0x40: i = skip_str(i)                                                # SET_SYMBOL_TRAILING_FLAGS_IMM
        elif op in (0x60, 0x70, 0x80, 0xa0): i = uleb(i)[1]                             # SLEB addend / seg+ULEB / ADD_ADDR / DO_BIND_ADD_ADDR_ULEB
        elif op == 0xc0: i = uleb(uleb(i)[1])[1]                                        # DO_BIND_ULEB_TIMES_SKIPPING_ULEB
        elif op == 0xf0 and imm == 0: i = uleb(i)[1]                                    # THREADED: SET_BIND_ORDINAL_TABLE_SIZE_ULEB
        elif op == 0xf0: pass

ARM_NOP, ARM_CMN_X0_1, ARM_ADD_X1_X0_X19 = 0xd503201f, 0xb100041f, 0x8b130001

def patch_pool_end(d, m):
    """The engine reserves its memory pools with   bl mmap ; cmn x0,#1 ; b.eq fail ; add x1,x0,x19 ; ret
    i.e. pool = [base, base + requested size). iOS has far less address space than the ~130 GB it asks for, and
    a pool whose recorded end lies past its real mapping overlaps whatever gets mapped there later (GPU driver
    buffers, malloc). The `add` is replaced by a NOP so x1 (the pool end) is whatever the shim's mmap returned
    in x1: base + the size it really mapped. Applied only if exactly the two known sites match."""
    text = None
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64 or cstr(d[off + 8:off + 24]) != "__TEXT": continue
        nsects = struct.unpack_from("<I", d, off + 64)[0]
        for i in range(nsects):
            so = off + 72 + 80 * i
            if cstr(d[so:so + 16]) == "__text": text = struct.unpack_from("<QQI", d, so + 32)
    if not text: return ["pool-end patch: no __text section; not applied"]
    addr, size, foff = text; sites = []; bl_targets = set()
    for i in range(foff + 4, foff + size - 8, 4):
        if struct.unpack_from("<I", d, i)[0] != ARM_CMN_X0_1: continue
        bl, beq, add = struct.unpack_from("<I", d, i - 4)[0], struct.unpack_from("<I", d, i + 4)[0], struct.unpack_from("<I", d, i + 8)[0]
        if bl >> 26 == 0b100101 and beq & 0xff00001f == 0x54000000 and add in (ARM_ADD_X1_X0_X19, ARM_NOP):
            imm = bl & 0x3ffffff; imm -= (1 << 26) if imm & (1 << 25) else 0
            bl_targets.add(addr + (i - 4 - foff) + imm * 4); sites.append(i + 8)
    if len(sites) != 2 or len(bl_targets) != 1:
        return ["pool-end patch: expected 2 sites, found %d; NOT applied (shim keeps the old address-space layout)" % len(sites)]
    for s in sites: struct.pack_into("<I", d, s, ARM_NOP)
    return ["pool-end patch: add x1,x0,x19 -> nop at " + ", ".join(hex(addr + s - foff) for s in sites)]

def patch_pool_sizes(d, m):
    """The engine's memory setup asks for three big pools with constant sizes (16, 64 and 32 GB): mov x8/x9,#size<<32
    followed by the store into the pool descriptor. iOS gives an app 64 GB of address space in total, so the shim used to
    map 8 GB and hand back the real end - but the engine still keeps the requested size, and with neighbouring pools
    inside each other's requested range it frees memory into the wrong pool (double allocations, crashes ~1 min in on
    the main menu). The constants are lowered to POOL_GB (8) so requested == mapped."""
    gb = int(os.environ.get("POOL_GB", "8"))
    new = lambda reg: 0xd2c00000 | (((gb << 30) >> 32) << 5) | reg     # movz xN, #(gb/4), lsl #32
    pats = [(0xd2c00088, 0xf90023e8, 8, "16 GB"), (0xd2c00209, 0xa90227e8, 9, "64 GB"), (0xd2c00109, 0xa900a7e8, 9, "32 GB")]
    out = []
    for mov, nxt, reg, name in pats:
        key = struct.pack("<II", mov, nxt); j = d.find(key)
        if j < 0 or d.find(key, j + 1) >= 0:
            already = struct.pack("<II", new(reg), nxt)
            out.append("pool-size patch: %s %s" % (name, "already patched" if d.find(already) >= 0 else "NOT found; not applied")); continue
        struct.pack_into("<I", d, j, new(reg)); out.append("pool-size patch: %s pool -> %d GB" % (name, gb))
    return out

def patch_watchdog(d, m):
    """The engine's WatchdogThread aborts the game (brk) when the main loop hasn't ticked for N seconds. On a phone,
    loading from an external SSD (throttled reads, waits while the drive reconnects) easily exceeds that, so the
    timeout path is skipped:   tbnz w0,#0,out ; adrp x1,"!!! EngineWatchdog timeout!" ; ...   -> the adrp becomes b out."""
    secs = {}
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i
            secs[cstr(d[so:so + 16])] = struct.unpack_from("<QQI", d, so + 32)
    if "__text" not in secs or "__cstring" not in secs: return ["watchdog patch: sections missing; not applied"]
    caddr, csize, cfoff = secs["__cstring"]
    j = d.find(b"!!! EngineWatchdog timeout!\n\0", cfoff, cfoff + csize)
    if j < 0: return ["watchdog patch: message not found; NOT applied"]
    target = caddr + j - cfoff
    addr, size, foff = secs["__text"]; sites = []
    for i in range(foff + 4, foff + size - 8, 4):
        adrp = struct.unpack_from("<I", d, i)[0]
        if adrp & 0x9f00001f != 0x90000001: continue                       # adrp x1
        add = struct.unpack_from("<I", d, i + 4)[0]
        if add & 0xffc003ff != 0x91000021: continue                         # add x1,x1,#imm
        pc = addr + i - foff
        imm = ((adrp >> 29) & 3) | (((adrp >> 5) & 0x7ffff) << 2); imm -= (1 << 21) if imm & (1 << 20) else 0
        if (pc & ~0xfff) + (imm << 12) + ((add >> 10) & 0xfff) != target: continue
        tb = struct.unpack_from("<I", d, i - 4)[0]
        if tb & 0xff00001f != 0x37000000: continue                          # tbnz w0,#0,out
        o = (tb >> 5) & 0x3fff; o -= (1 << 14) if o & (1 << 13) else 0
        sites.append((i, o - 1))                                            # out, relative to the adrp
    if len(sites) != 1: return ["watchdog patch: expected 1 site, found %d; NOT applied" % len(sites)]
    i, rel = sites[0]
    struct.pack_into("<I", d, i, 0x14000000 | (rel & 0x3ffffff))
    return ["watchdog patch: engine watchdog timeout skipped at " + hex(addr + i - foff)]

FREE_ENTRY = 0x100012cac        # the engine allocator's core Free(allocator, Block&) (all PoolStorageProxy::Free go through it)
FREE_PROLOGUE = (0xa9bd57f6, 0xa9014ff4, 0xa9027bfd, 0x910083fd, 0xaa0103f3, 0xaa0003f4)   # stp;stp;stp;add x29;mov x19,x1;mov x20,x0

def patch_save_path_limit(d, m):
    """The game lists its saves folder and drops every slot whose folder path is over 200 characters before reading
    it:   bl <length> ; cmp w0,#200 ; b.hi <next slot>   (a few instructions before it looks for "metadata.*.json").
    On a Mac the path is ~100 characters; inside LiveContainer it is ~220, so the Load menu stayed empty and every
    new save went to ManualSave-0. The b.hi becomes a nop. Same as patchSavePathLimit in MachORetarget.swift."""
    secs = {}
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i
            secs[cstr(d[so:so + 16])] = struct.unpack_from("<QQI", d, so + 32)
    if "__text" not in secs or "__cstring" not in secs: return ["save path patch: sections missing; not applied"]
    caddr, csize, cfoff = secs["__cstring"]
    j = d.find(b"metadata.*.json\0", cfoff, cfoff + csize)
    if j < 0: return ["save path patch: save scan not found; not applied"]
    target = caddr + j - cfoff
    addr, size, foff = secs["__text"]; sites = set()
    for i in range(foff, foff + size - 8, 4):
        adrp = struct.unpack_from("<I", d, i)[0]
        if adrp & 0x9f000000 != 0x90000000: continue
        add = struct.unpack_from("<I", d, i + 4)[0]
        if add & 0xffc00000 != 0x91000000 or (add >> 5) & 31 != adrp & 31: continue
        pc = addr + i - foff
        imm = ((adrp >> 29) & 3) | (((adrp >> 5) & 0x7ffff) << 2); imm -= (1 << 21) if imm & (1 << 20) else 0
        if (pc & ~0xfff) + (imm << 12) + ((add >> 10) & 0xfff) != target: continue
        k = i - 4
        while k > max(foff, i - 0x400):
            if struct.unpack_from("<I", d, k)[0] == 0x7103201f and struct.unpack_from("<I", d, k + 4)[0] & 0xff00001f == 0x54000008:
                sites.add(k + 4); break                                     # cmp w0,#200 ; b.hi
            k -= 4
    if len(sites) != 1: return ["save path patch: expected 1 site, found %d; NOT applied" % len(sites)]
    at = sites.pop()
    struct.pack_into("<I", d, at, 0xd503201f)
    return ["save path patch: saves in folders with paths over 200 characters are listed (b.hi -> nop at %s)" % hex(addr + at - foff)]


STEAM_SIGNIN = (0xaa0103e2, 0xaa0003e1)          # SignIn(cb, ctx): mov x2,x1 ; mov x1,x0 ; adrp/add this ; b GameServicesSteam::SignIn
STEAM_INIT_SUB = 0x51000400                         # Initialize: ... sub w0,w0,#1 (0 = ok, -1 = failed)

def patch_steam_signin(d, m):
    """libGameServicesSteam (Steam Mac build): with no Steam client SteamAPI_Init fails, Initialize answers -1 and
    SignIn calls back "not signed in" - and the game then lists no saves (its own saves folder is read but every
    slot dropped; new saves always go to ManualSave-0). Like the GOG build's fake sign-in, SignIn now calls back
    "signed in" right away and Initialize answers ok. Every other function there checks Steam itself (its own
    initialized flag / null interfaces), so nothing else reaches the missing Steam."""
    syms = {}; steam = False; text = None
    for cmd, off, sz in m["cmds"]:
        if cmd == LC_SEGMENT_64 and cstr(d[off + 8:off + 24]) == "__TEXT":
            text = struct.unpack_from("<QQQ", d, off + 24)          # vmaddr, vmsize, fileoff
        if cmd == 0x2:                                                  # LC_SYMTAB
            symoff, nsyms, stroff = struct.unpack_from("<III", d, off + 8)
            for i in range(nsyms):
                strx, typ, sect, desc, val = struct.unpack_from("<IBBHQ", d, symoff + 16 * i)
                name = cstr(d[stroff + strx:stroff + strx + 128])
                if "GameServicesSteam6SignIn" in name: steam = True
                if typ & 0x0f == 0x0f and name in ("_SignIn", "_Initialize"): syms[name] = val
    if not steam: return []
    if not text or len(syms) != 2: return ["steam sign-in patch: symbols missing; NOT applied"]
    fo = lambda a: text[2] + a - text[0]
    s, i = fo(syms["_SignIn"]), fo(syms["_Initialize"])
    if struct.unpack_from("<2I", d, s) != STEAM_SIGNIN or struct.unpack_from("<I", d, i + 0x18)[0] != STEAM_INIT_SUB:
        return ["steam sign-in patch: unexpected code; NOT applied"]
    struct.pack_into("<3I", d, s, 0xaa0003e2, 0x52800020, 0xd61f0040)      # mov x2,x0 ; mov w0,#1 ; br x2
    struct.pack_into("<I", d, i + 0x18, 0x52800000)                         # mov w0,#0
    return ["steam sign-in patch: SignIn answers signed in, Initialize answers ok (no Steam client on iOS)"]


def patch_free_hook(d, m):
    """Use-after-free writes in the engine corrupt memory a few seconds after the main menu loads (freed blocks are
    reused and then written to through stale pointers). The shim delays frees (quarantine) so those late writes land
    in memory nobody owns yet. The core Free's first three instructions become  adrp x16,slot ; ldr x16,[x16] ; br x16
    where slot is an 8-byte pointer in the zero-filled padding at the end of __DATA (past __common); the shim stores
    its hook there at load and re-runs the three replaced stp's itself before jumping back to entry+12.
    Slot = __DATA vmaddr + vmsize - 0x100 (the shim computes the same address)."""
    segs = {}; text = None; last_end = 0
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        name = cstr(d[off + 8:off + 24]); vmaddr, vmsize = struct.unpack_from("<QQ", d, off + 24)
        segs[name] = (vmaddr, vmsize)
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i; sa, ss, sf = struct.unpack_from("<QQI", d, so + 32)
            if cstr(d[so:so + 16]) == "__text": text = (sa, ss, sf)
            if name == "__DATA": last_end = max(last_end, sa + ss)
    if not text or "__DATA" not in segs: return ["free hook: segments missing; NOT applied"]
    slot = segs["__DATA"][0] + segs["__DATA"][1] - 0x100
    if slot < last_end: return ["free hook: no padding after the last __DATA section; NOT applied"]
    addr, size, foff = text
    if not (addr <= FREE_ENTRY < addr + size): return ["free hook: entry outside __text; NOT applied"]
    fo = foff + FREE_ENTRY - addr
    cur = struct.unpack_from("<6I", d, fo)
    if cur[3:] != FREE_PROLOGUE[3:] or (cur[:3] != FREE_PROLOGUE[:3] and cur[0] & 0x9f00001f != 0x90000010):
        return ["free hook: unexpected code at %#x; NOT applied" % FREE_ENTRY]
    imm = ((slot & ~0xfff) - (FREE_ENTRY & ~0xfff)) >> 12
    adrp = 0x90000010 | ((imm & 3) << 29) | (((imm >> 2) & 0x7ffff) << 5)
    ldr = 0xf9400210 | (((slot & 0xfff) // 8) << 10)
    struct.pack_into("<3I", d, fo, adrp, ldr, 0xd61f0200)
    return ["free hook: engine Free %#x -> through slot %#x (shim quarantine)" % (FREE_ENTRY, slot)]

WW_JOB_BODY = 0x1043181c8      # ArchiveXL InkWorldLayer_UpdateComponents row (macos/MacAddressResolver.cpp, RVA 0x43181C8): the parallel-for
                               # job body the world widget update lambda is inlined into (2.5.0)
WW_CMP, WW_BHI = 0xf10026df, 0x540004a8   # cmp x22,#9 ; b.hi +0x94   at job body +0x12C / +0x130

def patch_worldwidget_limit(d, m):
    """ArchiveXL's WorldWidgetLimitPatch lifts the engine's limit of 10 world-space widget components per layer by NOPing
    the b.hi of  cmp x22,#9 ; b.hi over_limit  in the world widget job body. On macOS it writes the code at run time;
    iOS forbids that, so the same instruction is NOPed here. Same search as the plugin (cmp xN,#9 + b.hi in the first
    0x200 bytes of the job body, exactly one match), and the match must be the known words at the known place."""
    text = None
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i
            if cstr(d[so:so + 16]) == "__text": text = struct.unpack_from("<QQI", d, so + 32)
    if not text: return ["world widget limit: no __text section; NOT applied"]
    addr, size, foff = text
    if not (addr <= WW_JOB_BODY and WW_JOB_BODY + 0x200 <= addr + size): return ["world widget limit: job body outside __text; NOT applied"]
    base = foff + WW_JOB_BODY - addr
    w = struct.unpack_from("<128I", d, base)
    hits = [i + 1 for i in range(len(w) - 1) if w[i] & 0xfffffc1f == 0xf100241f and w[i + 1] & 0xff00001f == 0x54000008]
    if not hits:
        k = 0x130 // 4
        if w[k - 1] == WW_CMP and w[k] == ARM_NOP: return ["world widget limit: already patched at %#x" % (WW_JOB_BODY + 0x130)]
    if len(hits) != 1: return ["world widget limit: expected 1 cmp #9/b.hi pair, found %d; NOT applied" % len(hits)]
    k = hits[0]
    if k * 4 != 0x130 or w[k - 1] != WW_CMP or w[k] != WW_BHI:
        return ["world widget limit: unexpected code at %#x (%08x %08x); NOT applied" % (WW_JOB_BODY + 4 * k, w[k - 1], w[k])]
    struct.pack_into("<I", d, base + 4 * k, ARM_NOP)
    return ["world widget limit: b.hi -> nop at %#x (cmp x22,#9 limit of 10 world widgets lifted)" % (WW_JOB_BODY + 4 * k)]

# Generic build-time ("baked") hooks, the iOS-safe way to detour game functions (no code is written at run time):
# each entry's first three instructions become  adrp x16,slot ; ldr x16,[x16,#off] ; br x16  through an 8-byte slot
# in the __DATA padding. The shim (MSInstallBakedHooks) fills every slot before the game runs, with its hook or with
# a pass-through trampoline that replays the three original instructions and jumps to entry+12. Only sites whose
# first three instructions are position independent are listed; each is checked against the expected words, so a
# different game build is left untouched. Keep in sync with kMSBakedHooks in shim/MacShim.m (same order).
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import baked_sites                                    # the site table (also generates shim/BakedSites.inc)
BAKED_SLOTS_FROM_END = baked_sites.SLOTS_FROM_END

def patch_baked_hooks(d, m):
    segs = {}; text = None; last_end = 0
    for cmd, off, sz in m["cmds"]:
        if cmd != LC_SEGMENT_64: continue
        name = cstr(d[off + 8:off + 24]); vmaddr, vmsize = struct.unpack_from("<QQ", d, off + 24)
        segs[name] = (vmaddr, vmsize)
        for i in range(struct.unpack_from("<I", d, off + 64)[0]):
            so = off + 72 + 80 * i; sa, ss, sf = struct.unpack_from("<QQI", d, so + 32)
            if cstr(d[so:so + 16]) == "__text": text = (sa, ss, sf)
            if name == "__DATA": last_end = max(last_end, sa + ss)
    if not text or "__DATA" not in segs: return ["baked hooks: segments missing; NOT applied"]
    base = segs["__DATA"][0] + segs["__DATA"][1] - BAKED_SLOTS_FROM_END
    try: sites = baked_sites.fill_words(GAME_SRC or baked_sites.GAME)
    except SystemExit as e: return [str(e) + "; NOT applied"]
    if base < last_end or len(sites) * 8 > BAKED_SLOTS_FROM_END - 0x100: return ["baked hooks: no room in the __DATA padding; NOT applied"]
    addr, size, foff = text; log = []
    for i, (name, entry, words, _desc) in enumerate(sites):
        slot = base + 8 * i
        if not (addr <= entry < addr + size): log.append("baked hook %s: entry outside __text; skipped" % name); continue
        fo = foff + entry - addr
        if struct.unpack_from("<3I", d, fo) != words: log.append("baked hook %s: other code at %#x (different game build); skipped" % (name, entry)); continue
        imm = ((slot & ~0xfff) - (entry & ~0xfff)) >> 12
        adrp = 0x90000010 | ((imm & 3) << 29) | (((imm >> 2) & 0x7ffff) << 5)
        ldr = 0xf9400210 | (((slot & 0xfff) // 8) << 10)
        struct.pack_into("<3I", d, fo, adrp, ldr, 0xd61f0200)
        log.append("baked hook %s: %#x -> through slot %#x" % (name, entry, slot))
    return log

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("src", nargs="?"); ap.add_argument("dst", nargs="?")
    ap.add_argument("--info"); ap.add_argument("--minos", default="18.0"); ap.add_argument("--sdk", default="18.0")
    ap.add_argument("--game-folder", action="store_true")
    a = ap.parse_args()
    GAME_FOLDER = a.game_folder
    if a.info: info(a.info); sys.exit(0)
    if not (a.src and a.dst): ap.error("need IN OUT")
    for l in retarget(a.src, a.dst, a.minos, a.sdk): print("  " + l)
