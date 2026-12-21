#!/usr/bin/env python3
"""Write fake kernel modules (minimal ELF64 relocatable files) for depmod.

depmod/libkmod only look at a few sections of a .ko: .modinfo (alias=,
softdep=, ...), __ksymtab_strings (exported symbols, used when .symtab has
no __crc_ symbols), .symtab/.strtab (undefined symbols = dependencies) and
optionally __versions (modversions CRCs of the undefined symbols).

Shapes:
  groups  N modules in groups of --group; module k of a group imports from
          up to --imports earlier modules of its group plus --core-imports
          symbols from the first --core modules (like real kernels: a few
          core libs, small subsystem trees).
  chain   module i imports one symbol of module i-1 (dependency depth N).
  ring    like chain, plus module 0 imports from module N-1 (one N-cycle).
  pairs   modules 2k and 2k+1 import from each other (N/2 two-cycles).

--spec FILE writes exactly the graph in FILE instead, one module per line:
  "name: dep dep ..." (imports in this order, each module exports name_sym0).
"""
import argparse
import os
import random
import struct


def elf(modinfo, exports, imports, modversions):
    """Return the bytes of an ELF64 LSB x86_64 relocatable object."""
    shstr = b"\0.modinfo\0__ksymtab_strings\0.symtab\0.strtab\0.shstrtab\0__versions\0"

    def shname(n):
        return shstr.index(n.encode() + b"\0")

    modinfo_b = b"".join(s.encode() + b"\0" for s in modinfo)
    ksym_b = b"\0" + b"".join(s.encode() + b"\0" for s in exports)

    strtab = bytearray(b"\0")
    syms = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    for s in imports:
        off = len(strtab)
        strtab += s.encode() + b"\0"
        # STB_GLOBAL << 4 | STT_NOTYPE, SHN_UNDEF
        syms.append(struct.pack("<IBBHQQ", off, 0x10, 0, 0, 0, 0))
    symtab = b"".join(syms)

    versions = b""
    if modversions:
        for i, s in enumerate(imports):
            versions += struct.pack("<Q56s", 0x1000 + i, s.encode()[:55])

    # name, type, flags, data, link, info, align, entsize
    sections = [
        (".modinfo", 1, 2, modinfo_b, 0, 0, 1, 0),
        ("__ksymtab_strings", 1, 0x32, ksym_b, 0, 0, 1, 1),
        (".symtab", 2, 0, symtab, 4, 1, 8, 24),
        (".strtab", 3, 0, bytes(strtab), 0, 0, 1, 0),
        (".shstrtab", 3, 0, shstr, 0, 0, 1, 0),
    ]
    if modversions:
        sections.append(("__versions", 1, 2, versions, 0, 0, 32, 0))

    body = bytearray()
    offsets = []
    pos = 64
    for _, _, _, data, _, _, align, _ in sections:
        pad = (-pos) % max(align, 1)
        body += b"\0" * pad
        pos += pad
        offsets.append(pos)
        body += data
        pos += len(data)
    pad = (-pos) % 8
    body += b"\0" * pad
    pos += pad
    shoff = pos

    shdrs = [b"\0" * 64]
    for (name, typ, flags, data, link, info, align, entsize), off in zip(sections, offsets):
        shdrs.append(struct.pack("<IIQQQQIIQQ", shname(name), typ, flags, 0, off,
                                 len(data), link, info, align, entsize))
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\0" * 8
    hdr = ident + struct.pack("<HHIQQQIHHHHHH", 1, 62, 1, 0, 0, shoff, 0, 64, 0,
                              0, 64, len(shdrs), 5)
    return hdr + bytes(body) + b"".join(shdrs)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="directory for the .ko files")
    ap.add_argument("--count", type=int, default=0)
    ap.add_argument("--spec", help="graph file, see above")
    ap.add_argument("--shape", default="groups", choices=["groups", "chain", "ring", "pairs"])
    ap.add_argument("--prefix", default="fk")
    ap.add_argument("--exports", type=int, default=4, help="exported symbols per module")
    ap.add_argument("--imports", type=int, default=3, help="intra-group imports per module")
    ap.add_argument("--core", type=int, default=50, help="core modules (groups shape)")
    ap.add_argument("--core-imports", type=int, default=2)
    ap.add_argument("--group", type=int, default=20)
    ap.add_argument("--aliases", type=int, default=3, help="alias= lines per module")
    ap.add_argument("--modversions", action="store_true", help="write __versions")
    ap.add_argument("--subdirs", type=int, default=100, help="spread files over this many dirs")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--order", help="append the relative paths to this modules.order file")
    a = ap.parse_args()

    if a.spec:
        order = []
        os.makedirs(a.out, exist_ok=True)
        with open(a.spec) as f:
            for line in f:
                if ":" not in line:
                    continue
                name, deps = line.split(":", 1)
                name = name.strip()
                modinfo = ["license=GPL", f"name={name}", "depends="]
                imports = [f"{d}_sym0" for d in deps.split()]
                rel = f"{name}.ko"
                with open(os.path.join(a.out, rel), "wb") as o:
                    o.write(elf(modinfo, [f"{name}_sym0"], imports, a.modversions))
                order.append(rel)
        if a.order:
            base = os.path.basename(os.path.normpath(a.out))
            with open(a.order, "a") as f:
                for rel in order:
                    f.write(f"{base}/{rel}\n")
        return

    rnd = random.Random(a.seed)
    n = a.count
    names = [f"{a.prefix}{i}" for i in range(n)]

    def sym(i, k):
        return f"{names[i]}_sym{k}"

    order = []
    for i in range(n):
        imports = set()
        if a.shape == "groups":
            if i >= a.core:
                for _ in range(a.core_imports):
                    imports.add(sym(rnd.randrange(a.core), rnd.randrange(a.exports)))
                g0 = a.core + ((i - a.core) // a.group) * a.group
                if i > g0:
                    for _ in range(a.imports):
                        imports.add(sym(rnd.randrange(g0, i), rnd.randrange(a.exports)))
            elif i > 0:
                imports.add(sym(rnd.randrange(i), rnd.randrange(a.exports)))
        elif a.shape in ("chain", "ring"):
            if i > 0:
                imports.add(sym(i - 1, 0))
            elif a.shape == "ring" and n > 1:
                imports.add(sym(n - 1, 0))
        elif a.shape == "pairs" and (i ^ 1) < n:
            imports.add(sym(i ^ 1, 0))

        modinfo = ["license=GPL", f"description=fake module {i}", "vermagic=6.8.0 SMP mod_unload"]
        modinfo += [f"alias=fake:{names[i]}:a{k}*" for k in range(a.aliases)]
        modinfo += [f"name={names[i]}", "depends="]
        exports = [sym(i, k) for k in range(a.exports)]

        rel = os.path.join(f"d{i % a.subdirs}", f"{names[i]}.ko")
        path = os.path.join(a.out, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(elf(modinfo, exports, sorted(imports), a.modversions))
        order.append(rel)

    if a.order:
        base = os.path.basename(os.path.normpath(a.out))
        with open(a.order, "a") as f:
            for rel in order:
                f.write(f"{base}/{rel}\n")


if __name__ == "__main__":
    main()
