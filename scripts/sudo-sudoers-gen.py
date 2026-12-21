#!/usr/bin/env python3
"""Generate large sudoers trees for scripts/sudo-sudoers-scale.sh.

usage: sudo-sudoers-gen.py --shape <shape> --n <n> --out <dir>

Writes <dir>/sudoers (plus included files, extra merge inputs or an LDIF
file) and prints the top-level input files, one per line.  All paths
inside the generated files are absolute.

The user "sbt0" is always granted something by the last rule, so
"sudo -U sbt0 -l" and "testsudoers sbt0 /usr/bin/env sblast" have to walk
every rule before they find it.
"""
import argparse
import os

LAST = "sbt0 ALL = (root) NOPASSWD: /usr/bin/env sblast\n"
HEAD = "Defaults listpw=never\n"


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def rule(i, user=None):
    user = user or ("sbt0" if i % 100 == 0 else f"sbu{i % 5000}")
    runas = ("(root)", "(root : sbg%d)" % (i % 7), "(ALL)")[i % 3]
    tags = ("", "NOPASSWD: ", "SETENV: ", "NOEXEC: ", "")[i % 5]
    return f"{user} ALL = {runas} {tags}/usr/bin/env sb{i}\n"


def aliases(n, prefix="", salt=""):
    out = []
    for i in range(n):
        users = f"sbu{i}, sbu{i + 1}, %sbg{i % 50}" + (", sbt0" if i % 10 == 0 else "")
        hosts = f"h{i}, h{i}.example.com, 10.{i // 65536 % 256}.{i // 256 % 256}.{i % 256}" + (
            ", ALL" if i % 10 == 0 else "")
        out.append(f"User_Alias {prefix}UA{i} = {users}\n")
        out.append(f"Runas_Alias {prefix}RA{i} = root, sbr{i}\n")
        out.append(f"Host_Alias {prefix}HA{i} = {hosts}\n")
        out.append(f"Cmnd_Alias {prefix}CA{i} = /usr/bin/env sb{i}{salt}, /usr/bin/sbc{i} *\n")
    for i in range(n):
        out.append(f"{prefix}UA{i} {prefix}HA{i} = ({prefix}RA{i}) {prefix}CA{i}\n")
    return out


def defaults(n):
    out = []
    for i in range(n):
        k = i % 5
        if k == 0:
            out.append(f'Defaults:sbu{i} env_keep += "SBV{i}"\n')
        elif k == 1:
            out.append(f"Defaults@h{i} timestamp_timeout={i % 60}\n")
        elif k == 2:
            out.append(f"Defaults!/usr/bin/sbc{i} !requiretty\n")
        elif k == 3:
            out.append(f"Defaults>sbr{i} umask=022\n")
        else:
            out.append(f'Defaults env_keep += "SBG{i}"\n')
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shape", required=True)
    ap.add_argument("--n", type=int, required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    n, d = a.n, os.path.abspath(a.out)
    top = os.path.join(d, "sudoers")
    tops = [top]

    if a.shape == "rules":
        write(top, HEAD + "".join(rule(i) for i in range(n)) + LAST)
    elif a.shape == "aliases":
        write(top, HEAD + "".join(aliases(n)) + LAST)
    elif a.shape == "alias-chain":
        # each alias refers to the previous one: n levels of nesting
        out = [HEAD, "Cmnd_Alias C0 = /usr/bin/env sb0\n", "User_Alias U0 = sbu0\n"]
        for i in range(1, n):
            out.append(f"Cmnd_Alias C{i} = C{i - 1}, /usr/bin/env sb{i}\n")
            out.append(f"User_Alias U{i} = U{i - 1}, sbu{i}\n")
        out.append(f"U{n - 1} ALL = (root) C{n - 1}\n")
        out.append(f"sbt0 ALL = (root) NOPASSWD: C{n - 1}\n")
        out.append(LAST)
        write(top, "".join(out))
    elif a.shape == "alias-dag":
        # each alias refers to the two previous ones (shared sub-aliases)
        out = [HEAD, "User_Alias U0 = sbu0\n", "User_Alias U1 = sbu1\n",
               "Cmnd_Alias C0 = /usr/bin/env sb0\n", "Cmnd_Alias C1 = /usr/bin/env sb1\n"]
        for i in range(2, n):
            out.append(f"User_Alias U{i} = U{i - 1}, U{i - 2}\n")
            out.append(f"Cmnd_Alias C{i} = C{i - 1}, C{i - 2}\n")
        # sbt0 is not in U(n-1): matching has to visit the whole expansion
        out.append(f"U{n - 1} ALL = (root) C{n - 1}\n")
        out.append(f"sbt0 ALL = (root) C{n - 1}\n")
        out.append(LAST)
        write(top, "".join(out))
    elif a.shape == "defaults":
        write(top, HEAD + "".join(defaults(n)) + "".join(rule(i) for i in range(100)) + LAST)
    elif a.shape == "includedir":
        idir = os.path.join(d, "sudoers.d")
        write(top, HEAD + f"@includedir {idir}\n")
        for i in range(n):
            text = rule(i)
            if i % 4 == 0:
                text += f"Cmnd_Alias INC{i} = /usr/bin/sbc{i}\n"
            if i == n - 1:
                text += LAST
            write(os.path.join(idir, f"f{i:07d}"), text)
    elif a.shape == "include-chain":
        write(top, HEAD + rule(0) + f"@include {d}/inc/1\n")
        for i in range(1, n + 1):
            nxt = f"@include {d}/inc/{i + 1}\n" if i < n else LAST
            write(os.path.join(d, "inc", str(i)), rule(i) + nxt)
    elif a.shape == "groups":
        # sbgu is a member of sbx0..sbx(n-1) (created by the bench script)
        out = [HEAD]
        out += [f"%sbx{i} ALL = (root) /usr/bin/env sb{i}\n" for i in range(n)]
        out += [f"%#{100000 + i} ALL = (root) /usr/bin/env sbgid{i}\n" for i in range(0, n, 10)]
        out.append("sbgu ALL = (root) NOPASSWD: /usr/bin/env sblast\n")
        out.append(LAST)
        write(top, "".join(out))
    elif a.shape == "netgroup":
        out = [HEAD]
        out += [f"+sbng{i} ALL = (root) /usr/bin/env sb{i}\n" for i in range(n)]
        out += [f"sbt0 +sbhng{i} = (root) /usr/bin/env sbh{i}\n" for i in range(0, n, 10)]
        out.append(LAST)
        write(top, "".join(out))
    elif a.shape == "merge-hosts":
        # n per-host files "h<f>:<file>", each with the same 50 rules
        tops = []
        text = "".join(rule(i) for i in range(50))
        for f in range(n):
            p = os.path.join(d, f"host{f}")
            write(p, text + (LAST if f == n - 1 else ""))
            tops.append(f"h{f}:{p}")
    elif a.shape == "merge-suffix":
        # same alias names with other members, and the second file already
        # has the "<name>_1" that a rename would pick
        p0, p1 = os.path.join(d, "part0"), os.path.join(d, "part1")
        write(p0, "".join(f"User_Alias SA{i} = sbu{i}\nSA{i} ALL = (root) /usr/bin/env sb{i}\n"
                          for i in range(n)))
        write(p1, "".join(f"User_Alias SA{i} = sbx{i}\nUser_Alias SA{i}_1 = sby{i}\n"
                          f"SA{i} ALL = (root) /usr/bin/env sb{i}\nSA{i}_1 ALL = (root) /usr/bin/sbc{i}\n"
                          for i in range(n)) + LAST)
        tops = [p0, p1]
    elif a.shape.startswith("merge-"):
        k = 4
        tops = []
        for f in range(k):
            p = os.path.join(d, f"part{f}")
            kind = a.shape[len("merge-"):]
            if kind == "disjoint":
                # n/k different rules and aliases per file
                lo, hi = f * n // k, (f + 1) * n // k
                text = "".join(rule(i) for i in range(lo, hi))
                text += "".join(aliases(max(1, (hi - lo) // 10), prefix=f"P{f}"))
            elif kind == "onegroup":
                # n/k rules per file, all for one group, different commands
                lo, hi = f * n // k, (f + 1) * n // k
                text = "".join(f"%sbadmin ALL = (root) /usr/bin/env sb{i}\n" for i in range(lo, hi))
            elif kind == "same":
                # k identical files of n rules
                text = "".join(rule(i) for i in range(n))
            elif kind == "alias":
                # the same n/k alias names in every file, different contents
                text = "".join(aliases(n // k, salt=f"f{f}"))
            elif kind == "defaults":
                text = "".join(defaults(n // k))
            else:
                raise SystemExit(f"unknown shape {a.shape}")
            if f == k - 1:
                text += LAST
            write(p, text)
            tops.append(p)
    elif a.shape == "ldif-wide":
        # one sudoRole with n users and n commands, plus n small roles
        lines = ["dn: cn=wide,ou=SUDOers,dc=example,dc=com", "objectClass: top",
                 "objectClass: sudoRole", "cn: wide"]
        lines += [f"sudoUser: sbu{i}" for i in range(n)]
        lines += ["sudoHost: ALL", "sudoRunAsUser: root"]
        lines += [f"sudoCommand: /usr/bin/env sb{i}" for i in range(n)]
        lines += ["sudoOrder: 1", ""]
        for i in range(n):
            lines += [f"dn: cn=r{i},ou=SUDOers,dc=example,dc=com", "objectClass: top",
                      "objectClass: sudoRole", f"cn: r{i}", f"sudoUser: sbu{i}",
                      "sudoHost: ALL", f"sudoCommand: /usr/bin/sbc{i}",
                      f"sudoOption: env_keep+=SBV{i}", f"sudoOrder: {i + 2}", ""]
        lines += ["dn: cn=last,ou=SUDOers,dc=example,dc=com", "objectClass: top",
                  "objectClass: sudoRole", "cn: last", "sudoUser: sbt0", "sudoHost: ALL",
                  "sudoRunAsUser: root", "sudoOption: !authenticate",
                  "sudoCommand: /usr/bin/env sblast", f"sudoOrder: {n + 2}", ""]
        top = os.path.join(d, "sudoers.ldif")
        write(top, "\n".join(lines))
        tops = [top]
    else:
        raise SystemExit(f"unknown shape {a.shape}")

    for t in tops:
        print(t)


if __name__ == "__main__":
    main()
