#!/bin/bash
# virt-manager (virt-install / virt-xml / virt-clone) real-KVM probe.
#   vm-probe.sh deps
#   vm-probe.sh scen <srcdir> <outdir> <backend>     (run as root)
# The same list of real operations runs against qemu:///system for each
# checkout; outputs (exit codes, stderr tails, dumpxml) land in <outdir>
# so different versions / XML backends can be diffed on one machine.
set -u

deps() {
  sudo apt-get update -qq >/dev/null
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    libvirt-daemon-system libvirt-clients qemu-system-x86 qemu-utils ovmf swtpm swtpm-tools \
    python3-libvirt python3-gi gir1.2-libosinfo-1.0 osinfo-db python3-requests python3-libxml2 \
    python3-argcomplete xorriso genisoimage dnsmasq-base xmlstarlet >/dev/null
  sudo systemctl start libvirtd || sudo systemctl start virtqemud
  sudo virsh -c qemu:///system net-start default 2>/dev/null || true
  ls -l /dev/kvm
  virsh --version; qemu-system-x86_64 --version | head -1
  dpkg -l osinfo-db python3-libxml2 | tail -2
  mkdir -p /tmp/img
  curl -fsSL -o /tmp/img/cirros.img https://download.cirros-cloud.net/0.6.2/cirros-0.6.2-x86_64-disk.img
  ls -l /tmp/img
}

# normalise per-run noise out of domain XML
norm() {
  sed -E -e 's/<uuid>[^<]*<\/uuid>/<uuid>UUID<\/uuid>/' \
    -e "s/address='52:54:00:[0-9a-f:]*'/address='MAC'/g" \
    -e 's/<mac address="[^"]*"/<mac address="MAC"/g' \
    -e "s/port='59[0-9][0-9]'/port='PORT'/g" \
    -e "s/(id|portid)='[0-9a-f-]{36}'/\1='ID'/g" \
    -e "s/<partition>[^<]*/<partition>X/" \
    -e "s/<seclabel.*//" -e "s/<label>.*//" -e "s/<imagelabel>.*//" -e "s/<\/seclabel>//" \
    -e "s/(source path|tty)='\/dev\/pts\/[0-9]+'/\1='PTS'/g" \
    -e "s/\/var\/lib\/libvirt\/qemu\/domain-[0-9]+-/\/var\/lib\/libvirt\/qemu\/domain-N-/g" \
    -e "s/<domain type='kvm' id='[0-9]+'/<domain type='kvm' id='N'/" \
    -e "s/(alias name|target dev)='(vnet|tap)[0-9]+'/\1='vnetN'/g" "$@"
}

scen() {
  local src=$1 out=$2 be=$3
  mkdir -p "$out"
  export VIRTINST_XML_BACKEND=$be
  local C="--connect qemu:///system"
  local VI="$src/virt-install $C" VX="$src/virt-xml $C" VC="$src/virt-clone $C"
  local D=/var/lib/libvirt/images
  local n=0
  step() { # step <name> <cmd...>
    local name=$1; shift
    n=$((n+1))
    local tag; tag=$(printf '%02d-%s' "$n" "$name")
    timeout 300 "$@" >"$out/$tag.stdout" 2>"$out/$tag.stderr" </dev/null
    local rc=$?
    echo "$tag rc=$rc" | tee -a "$out/rc.txt"
    if [ $rc != 0 ]; then tail -3 "$out/$tag.stderr" | sed 's/^/    /' | tee -a "$out/rc.txt"; fi
  }
  dump() { # dump <tag> <dom>
    virsh dumpxml "$2" 2>/dev/null | norm >"$out/$1.live.xml"
    virsh dumpxml --inactive "$2" 2>/dev/null | norm >"$out/$1.cfg.xml"
  }
  cleanup() {
    for d in vmA vmA-clone vmB vmC vmD vmE vmF vmG; do
      virsh destroy $d >/dev/null 2>&1
      virsh undefine --nvram --remove-all-storage $d >/dev/null 2>&1 || virsh undefine --nvram $d >/dev/null 2>&1 || virsh undefine $d >/dev/null 2>&1
    done
    rm -f $D/vmA*.qcow2 $D/extra*.qcow2 $D/vmB*.qcow2 $D/vmC*.qcow2 $D/vmD*.qcow2 $D/vmP*.qcow2 $D/vmG*.qcow2; virsh pool-refresh default >/dev/null 2>&1
  }
  cleanup
  cp /tmp/img/cirros.img $D/vmA.qcow2
  qemu-img create -f qcow2 $D/extra1.qcow2 64M >/dev/null
  qemu-img create -f qcow2 $D/extra2.qcow2 64M >/dev/null

  step install-import $VI --name vmA --memory 256 --vcpus 2 --import --disk path=$D/vmA.qcow2,bus=virtio --osinfo cirros0.5.2 --network network=default --graphics vnc --noautoconsole
  sleep 5; dump 01-install vmA
  step hotplug-disk $VX vmA --add-device --disk path=$D/extra1.qcow2,target.dev=vdb,bus=virtio --update
  dump 02-hotplug-disk vmA
  step hotplug-disk-scsi $VX vmA --add-device --disk path=$D/extra2.qcow2,target.dev=sdb,bus=scsi --update
  dump 03-hotplug-scsi vmA
  step hotplug-nic $VX vmA --add-device --network network=default,model=virtio --update
  dump 04-hotplug-nic vmA
  step edit-memory $VX vmA --edit --memory 384
  step edit-vcpus $VX vmA --edit --vcpus 3
  step edit-metadata $VX vmA --edit --metadata title=probe,description="a <b> & c"
  step edit-boot $VX vmA --edit --boot hd,network
  step edit-disk-bootorder $VX vmA --edit target=vda --disk boot.order=1
  step add-sound $VX vmA --add-device --sound default
  step edit-video $VX vmA --edit --video model=virtio
  step add-qemu-cmdline $VX vmA --edit --qemu-commandline="-device isa-debugcon,iobase=0x402,chardev=dbg -chardev null,id=dbg"
  step add-channel $VX vmA --add-device --channel unix,target.type=virtio,target.name=org.example.probe.0
  step add-rng $VX vmA --add-device --rng /dev/urandom
  step add-watchdog $VX vmA --add-device --watchdog i6300esb
  step edit-cpu $VX vmA --edit --cpu host-passthrough
  dump 05-after-edits vmA
  step unplug-disk $VX vmA --remove-device --disk target=vdb --update
  sleep 2; dump 06-unplug-disk vmA
  step remove-nic-cfg $VX vmA --remove-device --network 2
  step remove-sound $VX vmA --remove-device --sound all
  step remove-rng $VX vmA --remove-device --rng all
  dump 07-after-removes vmA
  step shutdown virsh destroy vmA
  step clone $VC --original vmA --auto-clone
  dump 08-clone vmA-clone
  step clone-start virsh start vmA-clone
  sleep 3; dump 09-clone-running vmA-clone
  step restart-vmA virsh start vmA
  sleep 3; dump 10-restart vmA
  step virt-xml-start $VX vmA-clone --edit --memory 300 --start
  step destroy-clone virsh destroy vmA-clone
  # install-phase XML (two-phase) printed against the real conn
  qemu-img create -f qcow2 $D/vmB.qcow2 1G >/dev/null
  xorriso -as mkisofs -quiet -o /tmp/img/fake.iso -V FAKE /etc/hostname 2>/dev/null
  step print-cdrom $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --cdrom /tmp/img/fake.iso --osinfo linux2022 --print-xml 1
  step print-cdrom2 $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --cdrom /tmp/img/fake.iso --osinfo linux2022 --print-xml 2
  step print-uefi-tpm $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --import --osinfo linux2022 --boot uefi --tpm default --print-xml
  step print-cloudinit1 $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --import --osinfo cirros0.5.2 --cloud-init root-password-generate=on --print-xml 1
  step print-cloudinit2 $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --import --osinfo cirros0.5.2 --cloud-init root-password-generate=on --print-xml 2
  step print-pxe $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2 --pxe --osinfo linux2022 --network network=default --print-xml
  step print-userorder $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2,boot.order=2 --network network=default,boot.order=1 --cdrom /tmp/img/fake.iso --osinfo linux2022 --print-xml 1
  step print-userorder2 $VI --name vmB --memory 256 --disk path=$D/vmB.qcow2,boot.order=2 --network network=default,boot.order=1 --cdrom /tmp/img/fake.iso --osinfo linux2022 --print-xml 2
  # real UEFI + TPM + cdrom install (VM is created and started; install media is fake)
  step install-uefi-cdrom $VI --name vmC --memory 512 --disk size=1 --cdrom /tmp/img/fake.iso --osinfo linux2022 --boot uefi --tpm default --graphics vnc --noautoconsole --wait 0
  sleep 3; dump 11-uefi-cdrom vmC
  step uefi-cdrom-destroy virsh destroy vmC
  dump 12-uefi-cdrom-after vmC
  step uefi-eject-edit $VX vmC --edit target=sda --disk path=
  step uefi-boot-edit $VX vmC --edit --boot hd,cdrom
  dump 13-uefi-edited vmC
  # cloud-init real two-phase install with cirros (it powers off by itself? no: --wait bounded)
  cp /tmp/img/cirros.img $D/vmD.qcow2
  step install-cloudinit $VI --name vmD --memory 256 --import --disk path=$D/vmD.qcow2,bus=virtio --osinfo cirros0.5.2 --cloud-init root-password-generate=on,disable=on --graphics none --noautoconsole --wait 2
  sleep 2; dump 14-cloudinit vmD
  # VM that already uses per-device boot order (virt-manager Boot Options page / --disk boot.order=)
  cp /tmp/img/cirros.img $D/vmG.qcow2
  step bo-install $VI --name vmG --memory 256 --import --disk path=$D/vmG.qcow2,bus=virtio,boot.order=1 --network network=default,boot.order=2 --osinfo cirros0.5.2 --graphics none --noautoconsole
  sleep 2; step bo-destroy virsh destroy vmG
  step bo-edit-boot $VX vmG --edit --boot hd,network,menu=on
  dump 22-bo-edited vmG
  step bo-start virsh start vmG
  sleep 3; dump 23-bo-running vmG; virsh destroy vmG >/dev/null 2>&1
  # same edit on the VM created by this version's plain virt-install (vmA)
  virsh destroy vmA >/dev/null 2>&1
  step plain-edit-boot $VX vmA --edit --boot network,hd
  dump 24-plain-edited vmA
  step plain-edit-boot-cdrom $VX vmA --edit --boot cdrom,hd
  # long form of the same option, on a VM that uses per-device order again
  step reorder-disk $VX vmA --edit target=vda --disk boot.order=1
  step long-form-boot $VX vmA --edit --boot boot0.dev=network,boot1.dev=hd
  dump 25-long-form vmA
  step long-form-start virsh start vmA
  sleep 2; virsh destroy vmA >/dev/null 2>&1
  # secure boot toggles (new --boot secure-boot= in main; base will reject the option)
  step sb-install $VI --name vmE --memory 512 --disk none --boot uefi --osinfo linux2022 --graphics vnc --noautoconsole --wait 0 --tpm none
  sleep 2; step sb-destroy virsh destroy vmE
  dump 15-sb-before vmE
  step sb-off $VX vmE --edit --boot secure-boot=off
  dump 16-sb-off vmE
  step sb-off-start virsh start vmE --reset-nvram
  sleep 2; dump 17-sb-off-running vmE; virsh destroy vmE >/dev/null 2>&1
  step sb-on $VX vmE --edit --boot secure-boot=on
  dump 18-sb-on vmE
  step sb-on-start virsh start vmE --reset-nvram
  sleep 2; virsh destroy vmE >/dev/null 2>&1
  # old style explicit loader (what virt-install/virt-manager wrote before firmware autoselection)
  local code=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
  [ -f $code ] || { code=/usr/share/OVMF/OVMF_CODE.secboot.fd; vars=/usr/share/OVMF/OVMF_VARS.ms.fd; }
  step sbl-install $VI --name vmF --memory 512 --disk none --machine q35 --features smm.state=on --boot loader=$code,loader.readonly=yes,loader.type=pflash,loader.secure=yes,nvram.template=$vars --osinfo linux2022 --graphics vnc --noautoconsole --wait 0 --tpm none
  sleep 2; step sbl-destroy virsh destroy vmF
  dump 19-sbl-before vmF
  step sbl-off $VX vmF --edit --boot secure-boot=off
  dump 20-sbl-off vmF
  step sbl-off-start virsh start vmF --reset-nvram
  sleep 2; dump 21-sbl-off-running vmF; virsh destroy vmF >/dev/null 2>&1
  # typical virt-install command lines, XML only (both install phases)
  local P="--name vmP --memory 2048 --vcpus 2"
  local i=0
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    i=$((i+1))
    for ph in 1 2; do
      eval "step px$(printf %02d $i)p$ph \$VI \$P $line --print-xml $ph"
    done
  done <<'CMDS'
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo fedora39
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo win11
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo win10
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo win2k22
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo ubuntu22.04 --boot uefi
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo debian12 --machine pc
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo rhel9.0 --graphics spice --video qxl --sound default
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo rhel9.0 --graphics spice,gl.enable=yes,listen=none --video virtio,accel3d=yes
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo linux2022 --network none --graphics none --console pty,target.type=virtio
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo linux2022 --filesystem /tmp,mnt,driver.type=virtiofs --memorybacking source.type=memfd,access.mode=shared
--disk size=10 --pxe --osinfo linux2022 --network network=default
--disk size=10 --pxe --osinfo linux2022 --network network=default,boot.order=1 --disk size=5,boot.order=2
--disk /var/lib/libvirt/images/vmB.qcow2 --import --osinfo cirros0.5.2 --cloud-init root-password-generate=on
--disk /var/lib/libvirt/images/vmB.qcow2 --import --osinfo cirros0.5.2 --boot hd,network
--disk /var/lib/libvirt/images/vmB.qcow2 --import --osinfo linux2022 --boot uefi --tpm default --rng /dev/urandom
--disk size=10 --cdrom /tmp/img/fake.iso --disk /tmp/img/fake.iso,device=cdrom --osinfo linux2022
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo freebsd14.0
--disk size=10 --cdrom /tmp/img/fake.iso --osinfo linux2022 --transient
CMDS
  for f in "$out"/*.stdout; do case "$f" in *print*|*px*) norm -i "$f";; esac; done
  cleanup
}

case "$1" in
  deps) deps ;;
  scen) shift; scen "$@" ;;
  norm) shift; norm "$@" ;;
esac
