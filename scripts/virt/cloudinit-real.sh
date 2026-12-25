#!/bin/bash
# Boot a real distro cloud image with virt-install --cloud-init and log in on
# the serial console (run as root).
#   cloudinit-real.sh <virt-manager srcdir> <image path> <default user> <outdir> <base srcdir>
set -u
src=$1 img=$2 user=$3 out=$4 base=${5:-}
mkdir -p "$out"
D=/var/lib/libvirt/images
here=$(dirname "$(readlink -f "$0")")
printf '%s\n' 'p@ss: w#rd "x" \y' > /tmp/clouduser-pw.txt
printf '%s\n' 'R00t:pw #1' > /tmp/root-pw.txt

run() { # run <name> <cloud-init opts> <login user> <password or GEN> [srcdir]
  local name=$1 opts=$2 luser=$3 pw=$4 s=${5:-$src}
  virsh destroy $name >/dev/null 2>&1; virsh undefine $name >/dev/null 2>&1
  cp "$img" $D/$name.qcow2
  local t0=$(date +%s)
  timeout 300 $s/virt-install --connect qemu:///system --name $name --memory 1536 --vcpus 2 \
    --import --disk path=$D/$name.qcow2,bus=virtio --osinfo linux2022 \
    --cloud-init "$opts" --network none --graphics none --noautoconsole --wait 0 \
    > "$out/$name.vi.out" 2>&1 </dev/null
  local rc=$?
  echo "== $name: virt-install --cloud-init $opts -> rc=$rc" | tee -a "$out/summary.txt"
  grep -E "Password for|ERROR|Unknown" "$out/$name.vi.out" | sed 's/^/   /' | tee -a "$out/summary.txt"
  if [ $rc = 0 ]; then
    if [ "$pw" = GEN ]; then pw=$(sed -n 's/^Password for first login of the default cloud user is: //p' "$out/$name.vi.out"); fi
    local r; r=$(python3 "$here/console-login.py" $name "$luser" "$pw" 420 2>&1 | grep RESULT | tail -1)
    echo "   login as $luser: $r ($(( $(date +%s) - t0 ))s after virt-install)" | tee -a "$out/summary.txt"
    cp /tmp/console-$name.log "$out/" 2>/dev/null
    # what cloud-init got
    virsh destroy $name >/dev/null 2>&1
  fi
  virsh undefine $name >/dev/null 2>&1; rm -f $D/$name.qcow2
}

run cu-file "clouduser-password-file=/tmp/clouduser-pw.txt,disable=on" "$user" 'p@ss: w#rd "x" \y'
run cu-gen "clouduser-password-generate=on,disable=on" "$user" GEN
run root-file "root-password-file=/tmp/root-pw.txt,disable=on" root 'R00t:pw #1'
run cu-root-both "root-password-file=/tmp/root-pw.txt,clouduser-password-file=/tmp/clouduser-pw.txt" "$user" x
[ -n "$base" ] && run base-cu-file "clouduser-password-file=/tmp/clouduser-pw.txt,disable=on" "$user" x "$base"
true
