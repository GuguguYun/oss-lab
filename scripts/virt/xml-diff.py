#!/usr/bin/env python3
# Differential probe for virt-xml: feed every <domain> XML of a corpus
# through a list of virt-xml edit operations (stdin mode, --print-xml,
# libvirt test:///default driver) in-process, and write one result file per
# (xml, op).  Run once per VIRTINST_XML_BACKEND and diff the output trees.
#   xml-diff.py <virt-manager srcdir> <outdir> <corpus dir>...
import io
import os
import sys
import traceback

src, outdir = sys.argv[1], sys.argv[2]
corpus = sys.argv[3:]
sys.path.insert(0, src)
os.chdir(src)

from virtinst import cli, virtxml  # noqa: E402
from virtinst import xmlapi  # noqa: E402

OPS = [
    "--edit --metadata title=T,description=a&<b>",
    "--edit --metadata name=renamed",
    "--edit --memory 1500",
    "--edit --vcpus 3",
    "--edit --boot network,hd",
    "--edit --boot hd,cdrom,menu=on",
    "--edit 1 --disk boot.order=1",
    "--edit all --disk driver.cache=none",
    "--edit --cpu host-passthrough",
    "--edit --cpu clear",
    "--edit --clock offset=localtime",
    "--edit --features acpi=off",
    "--edit --features clear",
    "--edit --qemu-commandline=-foo bar",
    "--edit --qemu-commandline clear",
    "--edit --xml ./title=X",
    "--edit --xml xpath.delete=./devices/video",
    "--edit --xml ./devices/disk[1]/driver/@cache=none",
    "--edit --xml xpath.create=./devices/disk[1]/readonly",
    "--edit --graphics password=a&b<c",
    "--edit --os-variant fedora40",
    "--add-device --network network=default",
    "--add-device --rng /dev/urandom",
    "--add-device --disk device=cdrom,target.dev=sdz",
    "--add-device --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0",
    "--add-device --sound default",
    "--add-device --watchdog i6300esb",
    "--add-device --controller usb,model=qemu-xhci",
    "--remove-device --disk 1",
    "--remove-device --disk all",
    "--remove-device --network all",
    "--remove-device --graphics all",
    "--remove-device --video all",
    "--remove-device --sound all",
    "--remove-device --serial all",
    "--remove-device --console all",
    "--remove-device --controller all",
    "--remove-device --input all",
    "--remove-device --channel all",
    "--remove-device --memballoon all",
    "--edit --xml xpath.delete=./devices",
    "--edit --xml xpath.delete=./metadata",
    "--convert-to-q35",
    "--convert-to-vnc",
]

conn = cli.getConnection("test:///default")


def run(argv, xmltext):
    oldout, olderr, oldin, oldargv = sys.stdout, sys.stderr, sys.stdin, sys.argv
    out = io.StringIO()
    try:
        sys.stdout = out
        sys.stderr = out
        sys.argv = argv
        sys.stdin = io.StringIO(xmltext)
        exc = ""
        try:
            ret = virtxml.main(conn=conn)
        except SystemExit as e:
            ret = e.code
        except Exception:  # noqa
            ret = "EXC"
            exc = "\n" + traceback.format_exc()
        return ret, out.getvalue() + exc
    finally:
        sys.stdout, sys.stderr, sys.stdin, sys.argv = oldout, olderr, oldin, oldargv
        cli.setupLogging("virt-xml", False, True)


files = []
for d in corpus:
    for root, _dirs, names in os.walk(d):
        for n in sorted(names):
            p = os.path.join(root, n)
            try:
                t = open(p, encoding="utf-8").read()
            except Exception:  # noqa
                continue
            if t.lstrip().startswith("<domain") or (t.lstrip().startswith("<?xml") and "<domain" in t):
                files.append(p)

import shlex  # noqa: E402

nexc = 0
for p in sorted(files):
    xmltext = open(p, encoding="utf-8").read()
    key = p.replace("/", "_").lstrip("_")
    os.makedirs(os.path.join(outdir, key), exist_ok=True)
    for i, op in enumerate(OPS):
        argv = ["virt-xml", "--connect", "test:///default"] + shlex.split(op) + ["--print-xml"]
        ret, text = run(argv, xmltext)
        if ret == "EXC":
            nexc += 1
        with open(os.path.join(outdir, key, "%02d.txt" % i), "w") as f:
            f.write("op: %s\nrc: %s\n%s" % (op, ret, text))
print("backend=%s files=%d ops=%d exceptions=%d" % (xmlapi.XMLAPI.__name__, len(files), len(OPS), nexc))
