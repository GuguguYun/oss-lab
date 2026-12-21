#!/usr/bin/env python3
"""Inputs for the dracut C tool scale tests (scripts/dracut-c-scale.sh).

  mods      fake kernel modules (ELF64 .ko like kmod-fake-modules.py) with
            firmware= lines, optional glob firmware and softdep= lines
  firmware  the firmware files the fake modules ask for
  elfroot   a sysroot with fake ELF executables and shared libraries:
            /etc/ld.so.conf includes --confdirs dirs with --dirlibs unrelated
            libraries each, the libraries the executables need are in
            /usr/lib64 (searched after ld.so.conf), optionally a RUNPATH
  bigcpio   a sparse newc cpio archive whose member offsets cross 4 GiB
"""
import argparse
import importlib.util
import os
import struct

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("kfm", os.path.join(HERE, "kmod-fake-modules.py"))
kfm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(kfm)


def mods(a):
    os.makedirs(a.out, exist_ok=True)
    names = [f"{a.prefix}{i}" for i in range(a.count)]
    for i, name in enumerate(names):
        imports = []
        if i >= a.group and a.deps:
            g0 = (i // a.group) * a.group
            for k in range(1, min(a.deps, i - g0) + 1):
                imports.append(f"{names[i - k]}_sym0")
        modinfo = ["license=GPL", f"description=fake {i}", "vermagic=6.99.0 SMP mod_unload"]
        modinfo += [f"alias=fake:{name}:a{k}*" for k in range(2)]
        for k in range(a.firmware):
            # a third plain, a third only as .zst, a third missing
            modinfo.append(f"firmware=fw/{name}/f{k}.bin")
        for k in range(a.fwglob):
            modinfo.append(f"firmware=fwglob/{name}-g{k}-*.bin")
        if a.softdep and i % a.softdep == 0 and i + 1 < a.count:
            modinfo.append(f"softdep=pre: {names[i + 1]}")
        modinfo += [f"name={name}", "depends="]
        rel = os.path.join(f"d{i % a.subdirs}", f"{name}.ko")
        path = os.path.join(a.out, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(kfm.elf(modinfo, [f"{name}_sym{k}" for k in range(2)], imports, False))
    if a.names:
        with open(a.names, "w") as f:
            f.write("\n".join(names) + "\n")


def firmware(a):
    for i in range(a.count):
        name = f"{a.prefix}{i}"
        d = os.path.join(a.out, "fw", name)
        os.makedirs(d, exist_ok=True)
        for k in range(a.firmware):
            if k % 3 == 0:
                open(os.path.join(d, f"f{k}.bin"), "wb").close()
            elif k % 3 == 1:
                open(os.path.join(d, f"f{k}.bin.zst"), "wb").close()
        if a.fwglob:
            g = os.path.join(a.out, "fwglob")
            os.makedirs(g, exist_ok=True)
            for k in range(a.fwglob):
                open(os.path.join(g, f"{name}-g{k}-x.bin"), "wb").close()
    if a.extra:
        g = os.path.join(a.out, "fwglob")
        os.makedirs(g, exist_ok=True)
        for k in range(a.extra):
            open(os.path.join(g, f"other-{k}.bin"), "wb").close()


def dyn_elf(needed=(), soname=None, runpath=None, interp=None, etype=3):
    """ELF64 LSB x86_64 with .dynstr/.dynamic sections (and PT_INTERP)."""
    dynstr = bytearray(b"\0")

    def s(x):
        off = len(dynstr)
        dynstr.extend(x.encode() + b"\0")
        return off

    dyn = []
    for n in needed:
        dyn.append((1, s(n)))           # DT_NEEDED
    if soname:
        dyn.append((14, s(soname)))     # DT_SONAME
    if runpath:
        dyn.append((29, s(runpath)))    # DT_RUNPATH
    dyn.append((0, 0))
    dynamic = b"".join(struct.pack("<qQ", t, v) for t, v in dyn)
    interp_b = (interp.encode() + b"\0") if interp else b""
    shstr = b"\0.dynstr\0.dynamic\0.shstrtab\0.interp\0"

    def shname(n):
        return shstr.index(n.encode() + b"\0")

    phnum = 1 if interp else 0
    pos = 64 + 56 * phnum
    blobs = []
    for name, data, align in ((".interp", interp_b, 1), (".dynstr", bytes(dynstr), 1),
                              (".dynamic", dynamic, 8), (".shstrtab", shstr, 1)):
        if not data:
            continue
        pos += (-pos) % align
        blobs.append((name, data, pos))
        pos += len(data)
    pos += (-pos) % 8
    shoff = pos
    out = bytearray(shoff)
    for _, data, off in blobs:
        out[off:off + len(data)] = data
    idx = {name: i + 1 for i, (name, _, _) in enumerate(blobs)}
    shdrs = [b"\0" * 64]
    for name, data, off in blobs:
        typ = {".interp": 1, ".dynstr": 3, ".dynamic": 6, ".shstrtab": 3}[name]
        link = idx[".dynstr"] if name == ".dynamic" else 0
        shdrs.append(struct.pack("<IIQQQQIIQQ", shname(name), typ, 2, 0, off, len(data),
                                 link, 0, 8 if name == ".dynamic" else 1,
                                 16 if name == ".dynamic" else 0))
    if interp:
        ioff = [o for n, _, o in blobs if n == ".interp"][0]
        out[64:64 + 56] = struct.pack("<IIQQQQQQ", 3, 4, ioff, 0, 0, len(interp_b), len(interp_b), 1)
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\0" * 8
    out[0:64] = ident + struct.pack("<HHIQQQIHHHHHH", etype, 62, 1, 0, 64 if phnum else 0, shoff,
                                    0, 64, 56, phnum, 64, len(shdrs), idx[".shstrtab"])
    return bytes(out) + b"".join(shdrs)


def elfroot(a):
    r = a.out
    for d in ("etc/ld.so.conf.d", "usr/bin", "usr/lib64", "lib64"):
        os.makedirs(os.path.join(r, d), exist_ok=True)
    with open(os.path.join(r, "etc/ld.so.conf"), "w") as f:
        f.write("include /etc/ld.so.conf.d/*.conf\n")
    for c in range(a.confdirs):
        libdir = f"/opt/lib{c}"
        os.makedirs(r + libdir, exist_ok=True)
        with open(os.path.join(r, f"etc/ld.so.conf.d/{c:03d}.conf"), "w") as f:
            f.write(libdir + "\n")
        for k in range(a.dirlibs):
            n = f"libother{c}_{k}.so.1"
            with open(os.path.join(r + libdir, n), "wb") as f:
                f.write(dyn_elf(soname=n))
    with open(os.path.join(r, "lib64/ld-linux-x86-64.so.2"), "wb") as f:
        f.write(dyn_elf(soname="ld-linux-x86-64.so.2"))
    for k in range(a.libs):
        n = f"libneed{k}.so.1"
        with open(os.path.join(r, "usr/lib64", n), "wb") as f:
            f.write(dyn_elf(soname=n))
    runpath = None
    if a.runpath:
        dirs = []
        for k in range(a.runpath):
            d = f"/opt/rp{k}"
            os.makedirs(r + d, exist_ok=True)
            for j in range(a.dirlibs):
                n = f"librp{k}_{j}.so.1"
                with open(os.path.join(r + d, n), "wb") as f:
                    f.write(dyn_elf(soname=n))
            dirs.append(d)
        runpath = ":".join(dirs)
    for b in range(a.bins):
        needed = [f"libneed{(b + j) % a.libs}.so.1" for j in range(a.needed)]
        needed += [f"libmissing{j}.so.1" for j in range(a.missing)]
        with open(os.path.join(r, "usr/bin", f"bin{b}"), "wb") as f:
            f.write(dyn_elf(needed=needed, runpath=runpath, interp="/lib64/ld-linux-x86-64.so.2", etype=3))
        os.chmod(os.path.join(r, "usr/bin", f"bin{b}"), 0o755)


def newc(name, size, mode=0o100644, ino=1):
    nb = name.encode() + b"\0"
    hdr = b"070701" + b"".join(b"%08X" % v for v in
                               (ino, mode, 0, 0, 1, 0, size, 0, 0, 0, 0, len(nb), 0))
    blob = hdr + nb
    return blob + b"\0" * ((-len(blob)) % 4)


def bigcpio(a):
    """Member 1 is a hole of --first bytes, then --small small members.

    With --wrap the second member's size is chosen so that its end is
    exactly 4 GiB: a reader that keeps offsets in 32 bits goes back to 0."""
    with open(a.out, "wb") as f:
        h = newc("big.bin", a.first, ino=1)
        f.write(h)
        pos = len(h) + a.first
        pos += (-pos) % 4
        f.seek(pos)
        if a.wrap:
            h2 = newc("wrap.bin", 0, ino=2)
            size2 = (1 << 32) - pos - len(h2)
            assert 0 < size2 < (1 << 32), size2
            h2 = newc("wrap.bin", size2, ino=2)
            assert len(h2) + pos + size2 == 1 << 32
            f.write(h2)
            pos += len(h2) + size2
            f.seek(pos)
        for k in range(a.small):
            data = f"small {k}\n".encode()
            h = newc(f"small{k}.txt", len(data), ino=10 + k)
            blob = h + data
            blob += b"\0" * ((-len(blob)) % 4)
            f.write(blob)
            pos += len(blob)
        t = newc("TRAILER!!!", 0, mode=0, ino=0)
        f.write(t)
        pos += len(t)
        f.write(b"\0" * ((-pos) % 512))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("mods")
    p.add_argument("--out", required=True)
    p.add_argument("--count", type=int, required=True)
    p.add_argument("--prefix", default="fm")
    p.add_argument("--firmware", type=int, default=0)
    p.add_argument("--fwglob", type=int, default=0)
    p.add_argument("--softdep", type=int, default=0, help="every Nth module softdeps on the next")
    p.add_argument("--deps", type=int, default=2)
    p.add_argument("--group", type=int, default=20)
    p.add_argument("--subdirs", type=int, default=100)
    p.add_argument("--names")
    p = sub.add_parser("firmware")
    p.add_argument("--out", required=True)
    p.add_argument("--count", type=int, required=True)
    p.add_argument("--prefix", default="fm")
    p.add_argument("--firmware", type=int, default=0)
    p.add_argument("--fwglob", type=int, default=0)
    p.add_argument("--extra", type=int, default=0, help="unrelated files in fwglob/")
    p = sub.add_parser("elfroot")
    p.add_argument("--out", required=True)
    p.add_argument("--bins", type=int, default=100)
    p.add_argument("--needed", type=int, default=10)
    p.add_argument("--missing", type=int, default=0)
    p.add_argument("--libs", type=int, default=50)
    p.add_argument("--confdirs", type=int, default=5)
    p.add_argument("--dirlibs", type=int, default=100)
    p.add_argument("--runpath", type=int, default=0, help="RUNPATH dirs (each with --dirlibs libs)")
    p = sub.add_parser("bigcpio")
    p.add_argument("--out", required=True)
    p.add_argument("--first", type=lambda x: int(x, 0), required=True)
    p.add_argument("--small", type=int, default=3)
    p.add_argument("--wrap", action="store_true")
    a = ap.parse_args()
    {"mods": mods, "firmware": firmware, "elfroot": elfroot, "bigcpio": bigcpio}[a.cmd](a)


if __name__ == "__main__":
    main()
