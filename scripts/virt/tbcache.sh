#!/bin/bash
# Boot the same cloud image under TCG with different <tcg><tb-cache> sizes
# set through virt-install --features tcg.tb-cache=, N rounds, interleaved.
#   tbcache.sh <virt-manager srcdir> <image> <sizes MiB, "0" = no option> <rounds> <outdir>
set -u
src=$1 img=$2 sizes=$3 rounds=$4 out=$5
mkdir -p "$out"; D=/var/lib/libvirt/images; here=$(dirname "$(readlink -f "$0")")
printf '%s\n' 'pw' > /tmp/pw.txt
for s in $sizes; do
  opt=""; [ "$s" != 0 ] && opt="--features tcg.tb-cache=$s,tcg.tb-cache.unit=MiB"
  cp "$img" $D/tb$s.qcow2
  $src/virt-install --connect qemu:///system --name tb$s --virt-type qemu --arch x86_64 \
     --memory 2048 --vcpus 2 --import --disk path=$D/tb$s.qcow2,bus=virtio --osinfo linux2022 \
     --network none --graphics none --noautoconsole --noreboot $opt --print-xml > "$out/tb$s.xml" 2>"$out/tb$s.err"
  virsh define "$out/tb$s.xml" >/dev/null || { echo "define tb$s failed"; cat "$out/tb$s.err"; }
  echo "tb$s: $(grep -o '<tcg>.*' "$out/tb$s.xml" | head -1)$(grep -A1 '<tcg>' "$out/tb$s.xml" | tail -1)" | tee -a "$out/summary.txt"
done
for r in $(seq 1 $rounds); do
  for s in $sizes; do
    # fresh copy of the disk each round so every boot does the same work
    cp "$img" $D/tb$s.qcow2
    res=$(python3 "$here/tbcache-boot.py" tb$s 1500 | grep BOOT)
    tbsize=$(grep -o 'tb-size=[0-9]*' /var/log/libvirt/qemu/tb$s.log | tail -1)
    echo "round $r size ${s}MiB: $res qemu:${tbsize:-none}" | tee -a "$out/summary.txt"
    virsh destroy tb$s >/dev/null 2>&1
  done
done
for s in $sizes; do
  echo "median size ${s}MiB: $(grep "size ${s}MiB: BOOT ok" "$out/summary.txt" | awk '{print $7}' | sort -n | awk '{a[NR]=$1} END{print (NR%2? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2), "s of", NR}')" | tee -a "$out/summary.txt"
done
