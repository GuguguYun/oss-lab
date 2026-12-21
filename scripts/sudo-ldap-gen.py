#!/usr/bin/env python3
"""Generate sudoRole LDIF (plus /etc/group and /etc/netgroup fragments) for
the sudo LDAP scale tests.

usage: sudo-ldap-gen.py <outdir> <family> <sizes...>

Every tier lives in its own ou=<tier>,ou=SUDOers,dc=example,dc=com and has a
cn=defaults entry (!authenticate, !lecture) and a cn=exec entry
(ALL ALL=(root) /usr/bin/true) so that sudo -l, -v and running a command
work without a password.

families
  entries   N sudoRole entries of mixed shape (user, #uid, %group, %#gid,
            ALL, +netgroup, non-matching users and hosts, negated commands,
            globs, runas lists, options, sudoOrder shuffled, a few with
            sudoNotBefore/After).  Tier e<N>.
  fat       one entry whose attribute has M values, one tier per attribute:
            fuser<M> (sudoUser), fcmd<M> (sudoCommand), fhost<M> (sudoHost),
            frunas<M> (sudoRunAsUser), fopt<M> (sudoOption),
            fgrp<M> (sudoUser %group values), fng<M> (sudoUser +netgroup).
  groups    user gu<G> in G groups (group-<G>.txt, appended to /etc/group per
            tier) and 1000 entries granted to %gg<G>_k / %#gid.  Tier g<G>.
  netgroup  N entries granted to +ng<i % 100>; ldapu is in ng0..ng9 both in
            /etc/netgroup and in ou=netgroup (nisNetgroup).  Tier n<N>.
  nest      one rule with sudoHost: +<top> where <top> is a layered netgroup
            DAG of depth K (two netgroups per layer, each member of both in
            the next layer, the last layer includes <top> again), so a full
            walk has 2^K paths.  Tier k<K>: no triple matches; tier k<K>m:
            <top> also includes a netgroup with (,,) after the DAG, so the
            rule matches only once the DAG has been walked.
            netgroup_base ou=nest<K> / ou=nest<K>m.
  ngesc     ldapu is in a single netgroup named "ne" + "*" * L, one
            ou=ngesc<L> per L, for sudo_ldap_build_pass1's netgroup budget.
            Sizes may be ranges ("1-900").  Tier x<L>, sudoers base ou=escbase.
"""
import os
import random
import sys

BASE = "dc=example,dc=com"
SUDOERS = "ou=SUDOers," + BASE
USER, UID = "ldapu", 30000
GROUPS = [("ldapg%d" % i, 30000 + i) for i in range(10)]
NG_COUNT = 100


def entry(out, dn, oc, attrs):
    out.append("dn: %s\nobjectClass: top\nobjectClass: %s\n" % (dn, oc))
    for k, vals in attrs:
        if isinstance(vals, str):
            vals = [vals]
        for v in vals:
            out.append("%s: %s\n" % (k, v))
    out.append("\n")


def tier_head(out, tier, exec_user="ALL"):
    ou = "ou=%s,%s" % (tier, SUDOERS)
    entry(out, ou, "organizationalUnit", [("ou", tier)])
    entry(out, "cn=defaults," + ou, "sudoRole",
          [("cn", "defaults"), ("sudoOption", ["!authenticate", "!lecture"])])
    entry(out, "cn=exec," + ou, "sudoRole",
          [("cn", "exec"), ("sudoUser", exec_user), ("sudoHost", "ALL"),
           ("sudoRunAsUser", "root"), ("sudoCommand", "/usr/bin/true"),
           ("sudoOrder", "0")])
    return ou


def mixed_entries(out, ou, n, rng):
    orders = list(range(1, n + 1))
    rng.shuffle(orders)
    for i in range(n):
        r = rng.random()
        if r < 0.40:
            user = USER
        elif r < 0.55:
            user = "%" + GROUPS[i % 10][0]
        elif r < 0.65:
            user = "%%#%d" % GROUPS[i % 10][1]
        elif r < 0.72:
            user = "#%d" % UID
        elif r < 0.80:
            user = "ALL"
        elif r < 0.85:
            user = "+ng%d" % (i % NG_COUNT)
        else:
            user = "other%d" % i
        host = "ALL" if rng.random() < 0.85 else "nohost%d" % i
        r = rng.random()
        if r < 0.65:
            cmd = ["/usr/bin/cmd%d" % i]
        elif r < 0.75:
            cmd = ["/usr/bin/cmd%d --opt%d" % (i, i)]
        elif r < 0.85:
            cmd = ["/usr/bin/cmd%d" % i, "!/usr/bin/forbid%d" % i]
        elif r < 0.93:
            cmd = ["/usr/local/bin/g%d*" % i]
        else:
            cmd = ["/usr/bin/a%d" % i, "/usr/bin/b%d" % i, "/usr/sbin/c%d" % i]
        r = rng.random()
        runas = "root" if r < 0.5 else ("ALL" if r < 0.8 else "svc%d" % i)
        attrs = [("cn", "r%d" % i), ("sudoUser", user), ("sudoHost", host),
                 ("sudoRunAsUser", runas), ("sudoCommand", cmd),
                 ("sudoOrder", str(orders[i]))]
        if rng.random() < 0.1:
            attrs.append(("sudoRunAsGroup", "wheel%d" % (i % 10)))
        r = rng.random()
        if r < 0.3:
            attrs.append(("sudoOption", "!authenticate"))
        elif r < 0.4:
            attrs.append(("sudoOption", ["env_keep+=V%d" % i, "setenv"]))
        r = rng.random()
        if r < 0.10:
            attrs.append(("sudoNotBefore", "20200101000000Z"))
            attrs.append(("sudoNotAfter", "20991231235959Z"))
        elif r < 0.12:
            attrs.append(("sudoNotAfter", "20200101000000Z"))
        entry(out, "cn=r%d,%s" % (i, ou), "sudoRole", attrs)


def fat_tiers(out, m):
    def fat(tier, attrs):
        ou = tier_head(out, tier)
        entry(out, "cn=fat," + ou, "sudoRole", [("cn", "fat")] + attrs)

    rest = [("sudoHost", "ALL"), ("sudoRunAsUser", "root"),
            ("sudoCommand", "/usr/bin/fat"), ("sudoOrder", "1")]
    fat("fuser%d" % m,
        [("sudoUser", ["u%d" % i for i in range(m - 1)] + [USER])] + rest)
    fat("fcmd%d" % m,
        [("sudoUser", USER), ("sudoHost", "ALL"), ("sudoRunAsUser", "root"),
         ("sudoCommand", ["/usr/bin/fc%d" % i for i in range(m)]),
         ("sudoOrder", "1")])
    fat("fhost%d" % m,
        [("sudoUser", USER),
         ("sudoHost", ["h%d" % i for i in range(m - 1)] + ["ALL"]),
         ("sudoRunAsUser", "root"), ("sudoCommand", "/usr/bin/fat"),
         ("sudoOrder", "1")])
    fat("frunas%d" % m,
        [("sudoUser", USER), ("sudoHost", "ALL"),
         ("sudoRunAsUser", ["r%d" % i for i in range(m - 1)] + ["root"]),
         ("sudoCommand", "/usr/bin/fat"), ("sudoOrder", "1")])
    fat("fopt%d" % m,
        [("sudoUser", USER),
         ("sudoOption", ["env_keep+=V%d" % i for i in range(m)])] + rest)
    fat("fgrp%d" % m,
        [("sudoUser", ["%%fg%d" % i for i in range(m - 1)] + [USER])] + rest)
    fat("fng%d" % m,
        [("sudoUser", ["+fn%d" % i for i in range(m - 1)] + [USER])] + rest)


def group_tier(out, outdir, g):
    tier = "g%d" % g
    user = "gu%d" % g
    ou = tier_head(out, tier)
    with open(os.path.join(outdir, "group-%d.txt" % g), "w") as f:
        for k in range(g):
            f.write("gg%d_%d:x:%d:%s\n" % (g, k, 100000 + k, user))
    for i in range(1000):
        k = (i * 7919) % g
        su = "%%gg%d_%d" % (g, k) if i % 10 else "%%#%d" % (100000 + k)
        entry(out, "cn=r%d,%s" % (i, ou), "sudoRole",
              [("cn", "r%d" % i), ("sudoUser", su), ("sudoHost", "ALL"),
               ("sudoRunAsUser", "root"),
               ("sudoCommand", "/usr/bin/gcmd%d" % i),
               ("sudoOrder", str(i + 1))])


def netgroup_tier(out, n):
    ou = tier_head(out, "n%d" % n)
    for i in range(n):
        entry(out, "cn=r%d,%s" % (i, ou), "sudoRole",
              [("cn", "r%d" % i), ("sudoUser", "+ng%d" % (i % NG_COUNT)),
               ("sudoHost", "ALL"), ("sudoRunAsUser", "root"),
               ("sudoCommand", "/usr/bin/ncmd%d" % i),
               ("sudoOrder", str(i + 1))])


def netgroups(out, outdir):
    ou = "ou=netgroup," + BASE
    entry(out, ou, "organizationalUnit", [("ou", "netgroup")])
    with open(os.path.join(outdir, "netgroup"), "w") as f:
        for k in range(NG_COUNT):
            triples = ["(,%s,)" % USER] if k < 10 else ["(,nobody%d,)" % k]
            f.write("ng%d %s\n" % (k, " ".join(triples)))
            entry(out, "cn=ng%d,%s" % (k, ou), "nisNetgroup",
                  [("cn", "ng%d" % k), ("nisNetgroupTriple", triples)])


def nest_tier(out, k, match):
    tier = "k%d%s" % (k, "m" if match else "")
    ou = tier_head(out, tier)
    name = lambda lvl, j: "nk%d_%d_%d" % (k, lvl, j)
    entry(out, "cn=nest," + ou, "sudoRole",
          [("cn", "nest"), ("sudoUser", USER), ("sudoHost", "+" + name(0, 0)),
           ("sudoRunAsUser", "root"), ("sudoCommand", "/usr/bin/nestcmd"),
           ("sudoOrder", "1")])
    ngou = "ou=nest%s,%s" % (tier[1:], BASE)
    entry(out, ngou, "organizationalUnit", [("ou", "nest" + tier[1:])])
    for lvl in range(k + 1):
        for j in ((0,) if lvl == 0 else (0, 1)):
            attrs = [("cn", name(lvl, j))]
            if lvl < k:
                members = [name(lvl + 1, 0), name(lvl + 1, 1)]
                if lvl == 0 and match:
                    members.append("nk%d_hit" % k)
                attrs.append(("memberNisNetgroup", members))
            else:
                attrs.append(("nisNetgroupTriple", "(nohost,nouser,)"))
                attrs.append(("memberNisNetgroup", name(0, 0)))
            entry(out, "cn=%s,%s" % (name(lvl, j), ngou), "nisNetgroup", attrs)
    if match:
        entry(out, "cn=nk%d_hit,%s" % (k, ngou), "nisNetgroup",
              [("cn", "nk%d_hit" % k), ("nisNetgroupTriple", "(,,)")])
    return tier


def ngesc_tier(out, l):
    ou = "ou=ngesc%d,%s" % (l, BASE)
    entry(out, ou, "organizationalUnit", [("ou", "ngesc%d" % l)])
    cn = "ne" + "*" * l
    entry(out, "cn=%s,%s" % (cn, ou), "nisNetgroup",
          [("cn", cn), ("nisNetgroupTriple", "(,%s,)" % USER)])


def expand(args):
    for a in args:
        if "-" in a:
            lo, hi = a.split("-")
            yield from range(int(lo), int(hi) + 1)
        else:
            yield int(a)


def main():
    outdir, family, sizes = sys.argv[1], sys.argv[2], list(expand(sys.argv[3:]))
    os.makedirs(outdir, exist_ok=True)
    rng = random.Random(4242)
    out = []
    entry(out, SUDOERS, "organizationalUnit", [("ou", "SUDOers")])
    netgroups(out, outdir)
    tiers = []
    if family == "ngesc":
        tier_head(out, "escbase")
    for s in sizes:
        if family == "nest":
            tiers.append(nest_tier(out, s, False))
            tiers.append(nest_tier(out, s, True))
        elif family == "ngesc":
            ngesc_tier(out, s)
            tiers.append("x%d" % s)
        elif family == "entries":
            ou = tier_head(out, "e%d" % s)
            mixed_entries(out, ou, s, rng)
            tiers.append("e%d" % s)
        elif family == "fat":
            fat_tiers(out, s)
            tiers += ["%s%d" % (a, s) for a in
                      ("fuser", "fcmd", "fhost", "frunas", "fopt", "fgrp", "fng")]
        elif family == "groups":
            group_tier(out, outdir, s)
            tiers.append("g%d" % s)
        elif family == "netgroup":
            netgroup_tier(out, s)
            tiers.append("n%d" % s)
        else:
            sys.exit("unknown family " + family)
    with open(os.path.join(outdir, "data.ldif"), "w") as f:
        f.write("".join(out))
    with open(os.path.join(outdir, "tiers"), "w") as f:
        f.write("\n".join(tiers) + "\n")


if __name__ == "__main__":
    main()
