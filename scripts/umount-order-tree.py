#!/usr/bin/env python3
"""Build a random mount tree below <base> for umount-order.sh.

Usage: umount-order-tree.py <base> <seed> <ops> <loopdev> <outdir>

<base> is an empty tmpfs in a private mount namespace.  The tree gets
nested mounts, overmounts with mounts below and above them, bind and rbind
mounts, shared mounts bound elsewhere (the kernel propagates new mounts to
the peers), slave mounts, moved mounts and the ext2 on <loopdev> bound to
several places.  Random umounts in between make the kernel reuse mount IDs,
so the children of a mount are not listed in ID order in mountinfo.

Writes tree.json (statistics), tree.env (scenario targets for the shell),
tree-row.txt (the start of the summary row) and tree.sig (the tree without
mount IDs, equal for two builds with the same seed) to <outdir>.
"""
import ctypes
import json
import os
import random
import re
import shlex
import sys

MS_BIND = 4096
MS_MOVE = 8192
MS_REC = 16384
MS_SLAVE = 1 << 19
MS_SHARED = 1 << 20
MNT_DETACH = 2

libc = ctypes.CDLL(None, use_errno=True)
libc.mount.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p,
                       ctypes.c_ulong, ctypes.c_void_p]
libc.umount2.argtypes = [ctypes.c_char_p, ctypes.c_int]


def enc(s):
    return s.encode() if s is not None else None


def mount(src, tgt, fstype=None, flags=0):
    """mount(2), returns 0 or errno"""
    if libc.mount(enc(src), enc(tgt), enc(fstype), flags, None) == 0:
        return 0
    return ctypes.get_errno()


def umount(tgt, flags=0):
    if libc.umount2(enc(tgt), flags) == 0:
        return 0
    return ctypes.get_errno()


def count_mounts():
    with open("/proc/self/mountinfo") as f:
        return sum(1 for _ in f)


class Ent:
    __slots__ = ("id", "parent", "devno", "target", "opt", "fstype",
                 "source", "pos")


def mountinfo():
    ents = []
    with open("/proc/self/mountinfo") as f:
        for pos, line in enumerate(f):
            a = line.split()
            e = Ent()
            e.id, e.parent, e.devno = int(a[0]), int(a[1]), a[2]
            e.target = re.sub(r"\\([0-7]{3})",
                              lambda m: chr(int(m.group(1), 8)), a[4])
            sep = a.index("-", 6)
            e.opt = a[6:sep]
            e.fstype, e.source = a[sep + 1], a[sep + 2]
            e.pos = pos
            ents.append(e)
    return ents


class Tree:
    """mountinfo and the mounts below <base> (in table order)"""

    def __init__(self, base):
        self.ents = mountinfo()
        self.kids = {}
        for e in self.ents:
            if e.id != e.parent:
                self.kids.setdefault(e.parent, []).append(e)
        self.root = next(e for e in self.ents if e.target == base)
        mounts, todo = [], [self.root]
        while todo:
            e = todo.pop()
            mounts.append(e)
            todo.extend(self.kids.get(e.id, []))
        mounts.sort(key=lambda e: e.pos)
        self.mounts = mounts
        self.byid = {e.id: e for e in mounts}

    def below(self, path):
        """number of mounts on or below @path"""
        p = path + "/"
        return sum(1 for e in self.mounts
                   if e.target == path or e.target.startswith(p))

    def subtree(self, e):
        n, todo = 0, [e]
        while todo:
            x = todo.pop()
            n += 1
            todo.extend(self.kids.get(x.id, []))
        return n


class Gen:
    # operation -> weight; only umount and detach when the tree is too big
    WEIGHTS = {"tmpfs": 28, "over": 10, "bind": 12, "rbind": 5, "share": 6,
               "slave": 4, "umount": 22, "detach": 5, "move": 4}
    # number of new mounts an operation creates without propagation
    EXPECT = {"tmpfs": 1, "over": 1, "bind": 1, "share": 1, "slave": 1}

    def __init__(self, base, seed, loopdev):
        self.base = base
        self.rng = random.Random(seed)
        self.loopdev = loopdev
        self.dirs = [base]
        self.pinned = {base}    # targets the random umount/move keep
        self.n = 0
        self.stats = {}         # operation -> [ok, failed, skipped]
        self.propagated = 0
        self.ext2 = []

    def pick_dir(self):
        for _ in range(20):
            d = self.rng.choice(self.dirs)
            if os.path.isdir(d):
                return d
        return self.base

    def mkdir(self, parent, name=None):
        if name is None:
            self.n += 1
            name = f"d{self.n}"
        path = os.path.join(parent, name)
        try:
            os.mkdir(path)
        except FileExistsError:
            pass
        except OSError:
            return None
        self.dirs.append(path)
        return path

    def newdir(self):
        for _ in range(5):
            d = self.mkdir(self.pick_dir())
            if d:
                return d
        return None

    def learn(self, path):
        """add the directories of a new bind mount to the candidates"""
        try:
            names = sorted(os.listdir(path))
        except OSError:
            return
        for name in names[:4]:
            p = os.path.join(path, name)
            if os.path.isdir(p) and not os.path.islink(p):
                self.dirs.append(p)

    def tmpfs(self, tgt):
        rc = mount("tmpfs", tgt, "tmpfs")
        if rc == 0:
            for _ in range(self.rng.randint(0, 2)):
                self.mkdir(tgt)
        return rc

    def free(self, e):
        """@e and the mounts below it are not pinned"""
        p = e.target + "/"
        return e.target not in self.pinned and \
            not any(x.startswith(p) for x in self.pinned)

    def pick_mount(self, t, ok=lambda e: True):
        if len(t.mounts) < 2:
            return None
        for _ in range(30):
            e = self.rng.choice(t.mounts)
            if e is not t.root and ok(e):
                return e
        return None

    # random operations, return 0, errno or None (nothing to do)

    def op_tmpfs(self, t):
        d = self.newdir()
        return self.tmpfs(d) if d else None

    def op_over(self, t):
        depth = {}
        for e in t.mounts:
            depth[e.target] = depth.get(e.target, 0) + 1
        e = self.pick_mount(t, lambda e: depth[e.target] < 3)
        if not e:
            return None
        if self.rng.random() < 0.6:
            return self.tmpfs(e.target)
        rc = mount(self.pick_dir(), e.target, None, MS_BIND)
        if rc == 0:
            self.learn(e.target)
        return rc

    def op_bind(self, t, flags=MS_BIND):
        src, d = self.pick_dir(), self.newdir()
        if not d:
            return None
        rc = mount(src, d, None, flags)
        if rc == 0:
            self.learn(d)
        return rc

    def op_rbind(self, t):
        for _ in range(5):
            src = self.pick_dir()
            if src != self.base and t.below(src) <= 30:
                break
        else:
            return None
        d = self.newdir()
        if not d:
            return None
        rc = mount(src, d, None, MS_BIND | MS_REC)
        if rc == 0:
            self.learn(d)
        return rc

    def op_share(self, t):
        e = self.pick_mount(t)
        if not e:
            return None
        rc = mount(None, e.target, None, MS_SHARED)
        if rc:
            return rc
        d = self.newdir()
        if not d:
            return None
        rc = mount(e.target, d, None, MS_BIND)
        if rc == 0:
            self.learn(d)
        return rc

    def op_slave(self, t):
        e = self.pick_mount(
            t, lambda e: any(o.startswith("shared:") for o in e.opt))
        if not e:
            return self.op_share(t)
        d = self.newdir()
        if not d:
            return None
        rc = mount(e.target, d, None, MS_BIND)
        if rc:
            return rc
        self.learn(d)
        return mount(None, d, None, MS_SLAVE)

    def op_umount(self, t):
        parents = {e.parent for e in t.mounts}
        e = self.pick_mount(
            t, lambda e: e.id not in parents and e.target not in self.pinned)
        return umount(e.target) if e else None

    def op_detach(self, t):
        e = self.pick_mount(
            t, lambda e: self.free(e) and t.below(e.target) <= 10)
        return umount(e.target, MNT_DETACH) if e else None

    def op_move(self, t):
        e = self.pick_mount(t, self.free)
        d = self.newdir() if e else None
        if not d:
            return None
        rc = mount(e.target, d, None, MS_MOVE)
        if rc == 0:
            self.learn(d)
        return rc

    # fixed parts of the tree, kept by the random operations

    def fixed(self, src, tgt, fstype=None, flags=0, expect=1):
        before = count_mounts()
        rc = mount(src, tgt, fstype, flags)
        if rc:
            sys.exit(f"mount {src} {tgt}: {os.strerror(rc)}")
        if expect:
            self.propagated += max(0, count_mounts() - before - expect)
        self.pinned.add(tgt)

    def fixed_dir(self, parent, name=None):
        d = self.mkdir(parent, name)
        while not d:
            d = self.mkdir(self.pick_dir())
        return d

    def setup(self):
        b = self.base
        # a directory that is not a mount point, with mounts below it
        plain = self.fixed_dir(b, "plain")
        for name in ("a", "b"):
            self.fixed("tmpfs", self.fixed_dir(plain, name), "tmpfs")
        self.fixed("tmpfs", self.fixed_dir(f"{plain}/a", "s"), "tmpfs")
        # three layers on one mount point, mounts below and above them
        stack = self.fixed_dir(b, "stack")
        for name in ("x", "y", "z"):
            self.fixed("tmpfs", stack, "tmpfs")
            self.fixed("tmpfs", self.fixed_dir(stack, name), "tmpfs")
        # a shared mount with a peer and a slave; mounts on the shared
        # one and on the peer propagate, mounts on the slave do not
        sh = self.fixed_dir(b, "sh")
        self.fixed("tmpfs", sh, "tmpfs")
        mount(None, sh, None, MS_SHARED)
        peer = self.fixed_dir(plain, "peer")
        self.fixed(sh, peer, None, MS_BIND)
        sl = self.fixed_dir(b, "sl")
        self.fixed(sh, sl, None, MS_BIND)
        mount(None, sl, None, MS_SLAVE)
        self.fixed("tmpfs", self.fixed_dir(sh, "p1"), "tmpfs")
        self.fixed("tmpfs", f"{peer}/p1", "tmpfs")  # over the propagated one
        self.fixed("tmpfs", self.fixed_dir(peer, "q1"), "tmpfs")
        self.fixed("tmpfs", self.fixed_dir(sl, "r1"), "tmpfs")
        for d in (plain, f"{plain}/a", stack, sh, peer, sl):
            self.dirs.append(d)

    def setup_ext2(self):
        """the ext2 mounted and bound to several places, with submounts
        and overmounts on each"""
        first = self.fixed_dir(self.pick_dir())
        self.fixed(self.loopdev, first, "ext2")
        self.ext2.append(first)
        for _ in range(3):
            d = self.fixed_dir(self.pick_dir())
            self.fixed(first, d, None, MS_BIND)
            self.ext2.append(d)
        for i, d in enumerate(self.ext2):
            c = self.fixed_dir(d, f"c{i}")
            self.fixed("tmpfs", c, "tmpfs")
            self.fixed("tmpfs", c, "tmpfs")            # over the submount
            self.fixed("tmpfs", self.fixed_dir(c, "u"), "tmpfs")
            self.learn(d)
        for d in self.ext2[:2]:
            self.fixed("tmpfs", d, "tmpfs")            # over the ext2
            self.fixed("tmpfs", self.fixed_dir(d, "up"), "tmpfs")
        # the ext2 over a tmpfs
        self.fixed(self.ext2[2], f"{self.base}/plain/b", None, MS_BIND)
        self.fixed("tmpfs", self.fixed_dir(f"{self.base}/plain/b", "e"), "tmpfs")

    def last_ext2(self):
        """the ext2 once more after the random operations, with nothing
        over it: "umount --all-targets <loopdev>" fails with EINVAL when
        the last ext2 in mountinfo is overmounted"""
        d = self.fixed_dir(self.base, "ext2top")
        self.fixed(self.loopdev, d, "ext2")
        self.ext2.append(d)
        c = self.fixed_dir(d, "k")
        self.fixed("tmpfs", c, "tmpfs")
        self.fixed("tmpfs", c, "tmpfs")

    def run(self, ops):
        cap = max(3 * ops, 3000)
        self.setup()
        prev = None
        for i in range(ops):
            t = Tree(self.base)
            if prev:
                self.propagated += max(0, len(t.ents) - prev)
                prev = None
            if i == ops // 3:
                self.setup_ext2()
                t = Tree(self.base)
            if i % 200 == 199:
                self.dirs = [d for d in self.dirs if os.path.isdir(d)] \
                    or [self.base]
            names = list(self.WEIGHTS)
            if len(t.mounts) > cap:
                names = ["umount", "detach"]
            op = self.rng.choices(
                names, [self.WEIGHTS[n] for n in names])[0]
            rc = getattr(self, "op_" + op)(t)
            st = self.stats.setdefault(op, [0, 0, 0])
            st[0 if rc == 0 else 1 if rc else 2] += 1
            if rc == 0 and op in self.EXPECT:
                prev = len(t.ents) + self.EXPECT[op]
        t = Tree(self.base)
        if prev:
            self.propagated += max(0, len(t.ents) - prev)
        self.last_ext2()
        return Tree(self.base)


def tree_stats(g, t, ext2_devno):
    byid, kids = t.byid, t.kids
    st = {"mountinfo_lines": len(t.ents), "tree_mounts": len(t.mounts),
          "propagated": g.propagated,
          "ops": g.stats}

    def is_over(e):
        p = byid.get(e.parent)
        return e is not t.root and p is not None and p is not e \
            and p.target == e.target

    depth = {}

    def stack_depth(e):
        if e.id not in depth:
            depth[e.id] = 1 + stack_depth(byid[e.parent]) if is_over(e) else 1
        return depth[e.id]

    overs = [e for e in t.mounts if is_over(e)]
    st["overmounts"] = len(overs)
    st["deepest_stack"] = max((stack_depth(e) for e in t.mounts), default=0)
    st["stacks_below_and_above"] = sum(
        1 for e in overs
        if any(c.target != e.target for c in kids.get(e.parent, []))
        and any(c.target != e.target for c in kids.get(e.id, [])))

    groups = children = 0
    for e in t.mounts:
        ch = [c for c in kids.get(e.id, []) if c.id in byid]
        inv = sum(1 for a, b in zip(ch, ch[1:]) if a.id > b.id)
        if inv:
            groups += 1
            children += len(ch)
    st["id_order_ne_table_groups"] = groups
    st["id_order_ne_table_children"] = children
    st["child_before_parent"] = sum(
        1 for e in t.mounts
        if e is not t.root and byid[e.parent].pos > e.pos)

    peers = {}
    for e in t.mounts:
        for o in e.opt:
            if o.startswith("shared:"):
                peers[o] = peers.get(o, 0) + 1
    st["shared_groups"] = sum(1 for n in peers.values() if n > 1)
    st["shared_members"] = sum(n for n in peers.values() if n > 1)
    st["slaves"] = sum(1 for e in t.mounts
                       if any(o.startswith("master:") for o in e.opt))

    ext2 = [e for e in t.mounts if e.devno == ext2_devno]
    st["ext2_mounts"] = len(ext2)
    st["ext2_with_submounts"] = sum(
        1 for e in ext2 if any(c.target != e.target
                               for c in kids.get(e.id, [])))
    st["ext2_overmounted"] = sum(
        1 for e in ext2 if any(c.target == e.target
                               for c in kids.get(e.id, [])))
    st["ext2_over_other"] = sum(1 for e in ext2 if is_over(e))
    return st


def scenario_targets(t, base):
    """b: a directory that is not a mount point with the most mounts below,
    c: the mount point with the deepest overmount stack (the largest
    subtree on a tie)"""
    targets = {e.target for e in t.mounts}
    below = {}
    for e in t.mounts:
        p = os.path.dirname(e.target)
        while p.startswith(base + "/"):
            if p not in targets:
                below[p] = below.get(p, 0) + 1
            p = os.path.dirname(p)
    cand = sorted((-n, len(p), p) for p, n in below.items()
                  if os.path.isdir(p))
    b_dir, b_count = (cand[0][2], -cand[0][0]) if cand else ("", 0)

    first, height = {}, {}
    for e in t.mounts:
        first.setdefault(e.target, e)
        height[e.target] = height.get(e.target, 0) + 1
    best = None
    for tgt, e in first.items():
        if e is t.root or not any(c.target == tgt
                                  for c in t.kids.get(e.id, [])):
            continue
        key = (height[tgt], t.subtree(e), tgt)
        if best is None or key > best:
            best = key
    c_tgt, c_height, c_sub = (best[2], best[0], best[1]) if best else ("", 0, 0)
    return {"b_dir": b_dir, "b_mounts_below": b_count,
            "c_target": c_tgt, "c_mounts_on_target": c_height,
            "c_subtree": c_sub}


def signature(t, base, loopdev):
    """the tree in table order with parents as positions, without mount and
    peer group IDs"""
    index = {e.id: i for i, e in enumerate(t.mounts)}
    groups = {}
    lines = []
    for e in t.mounts:
        opt = []
        for o in e.opt:
            k, _, v = o.partition(":")
            opt.append(f"{k}:{groups.setdefault(v, len(groups))}" if v else o)
        src = e.source.replace(loopdev, "<loop>").replace(base, "<root>")
        lines.append(f"{index.get(e.parent, -1)} "
                     f"{e.target.replace(base, '<root>', 1)} {e.fstype} "
                     f"{src} {' '.join(opt)}\n")
    return "".join(lines)


def main():
    base, seed, ops, loopdev, outdir = sys.argv[1:6]
    g = Gen(base, int(seed), loopdev)
    t = g.run(int(ops))
    rdev = os.stat(loopdev).st_rdev
    st = tree_stats(g, t, f"{os.major(rdev)}:{os.minor(rdev)}")
    st.update(scenario_targets(t, base))
    st["ext2_places"] = g.ext2

    with open(os.path.join(outdir, "tree.json"), "w") as f:
        json.dump(st, f, indent=1, sort_keys=True)
    with open(os.path.join(outdir, "tree.sig"), "w") as f:
        f.write(signature(t, base, loopdev))
    with open(os.path.join(outdir, "tree.env"), "w") as f:
        f.write(f"B_DIR={shlex.quote(st['b_dir'])}\n")
        f.write(f"C_TGT={shlex.quote(st['c_target'])}\n")
    ok = sum(v[0] for v in g.stats.values())
    failed = sum(v[1] for v in g.stats.values())
    cells = [seed, st["mountinfo_lines"], st["tree_mounts"],
             f"{st['overmounts']} ({st['deepest_stack']})",
             st["stacks_below_and_above"], st["propagated"],
             f"{st['shared_groups']} ({st['shared_members']})", st["slaves"],
             f"{st['id_order_ne_table_groups']} "
             f"({st['id_order_ne_table_children']})",
             st["child_before_parent"],
             f"{st['ext2_mounts']} ({st['ext2_with_submounts']} / "
             f"{st['ext2_overmounted']} / {st['ext2_over_other']})",
             f"{ok} / {failed}"]
    with open(os.path.join(outdir, "tree-row.txt"), "w") as f:
        f.write("| " + " | ".join(str(c) for c in cells) + " |")
    json.dump(st, sys.stdout, indent=1, sort_keys=True)
    print()


if __name__ == "__main__":
    main()
