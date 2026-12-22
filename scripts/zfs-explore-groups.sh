# Scenario groups for zfs-explore.sh (sourced).

rep() { printf "%${2}s" "" | tr ' ' "$1"; }

g_datasets() {
	local N=$((20000 * SCALE)) M=$((3000 * SCALE))
	mkpool tp $(vdevs "$W/d" 4 8G)
	zfs create -o canmount=off tp/flat
	zfs create tp/mnt
	EXPECT=0 r "create $N unmounted fs" bash -c "seq 1 $N | xargs -P4 -n500 sh -c 'for i; do zfs create -o canmount=off tp/flat/f\$i || exit 1; done' _"
	EXPECT=0 r "create $M mounted fs" bash -c "seq 1 $M | xargs -P4 -n200 sh -c 'for i; do zfs create tp/mnt/m\$i || exit 1; done' _"
	EXPECT=0 r "create deep -p" zfs create -p tp/deep/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z
	zfs set com.example:tag=hello tp/flat
	for i in 1 2 3; do zfs set com.example:x$i="v $i" tp/flat/f$i; done
	EXPECT=0 r "list all" zfs list -r tp
	EXPECT=0 r "list -Hp cols" zfs list -Hp -o name,used,avail,refer,mountpoint,creation,guid,com.example:tag -r tp
	EXPECT=0 r "list -s used -S name" zfs list -s used -S name -r tp
	EXPECT=0 r "list -o space" zfs list -o space -r tp
	EXPECT=0 r "list -d 1" zfs list -d 1 tp/flat
	EXPECT=0 r "list -t all" zfs list -t all -r tp
	r "list -o all" zfs list -o all -r tp/mnt
	j "list -j" zfs list -j -r tp
	j "list -j --json-int" zfs list -j --json-int -r tp
	j "list -j -o name,used" zfs list -j -o name,used,com.example:tag -r tp/flat
	EXPECT=0 r "get all -r" zfs get all -r tp
	j "get -j all -r" zfs get -j all -r tp
	j "get -j --json-int all -r" zfs get -j --json-int all -r tp/mnt
	EXPECT=0 r "get -s local,inherited" zfs get -s local,inherited -r all tp
	EXPECT=0 r "get -o all" zfs get -o all -r compression tp
	EXPECT=0 r "get user prop -r" zfs get -r com.example:tag tp
	EXPECT=0 r "set compression top" zfs set compression=zstd tp
	EXPECT=0 r "inherit -r compression" zfs inherit -r compression tp
	EXPECT=0 r "set user prop top" zfs set com.example:tag=changed tp
	EXPECT=0 r "inherit -r user prop" zfs inherit -r com.example:tag tp
	EXPECT=0 r "unmount -a" zfs unmount -a
	EXPECT=0 r "mount -a" zfs mount -a
	j "mount -j" zfs mount -j
	EXPECT=0 r "mount" zfs mount
	EXPECT=0 r "snapshot -r" zfs snapshot -r tp@s1
	EXPECT=0 r "list -t snapshot" zfs list -t snapshot -o name,used,refer,creation -s creation -r tp
	j "list -t snapshot -j" zfs list -t snapshot -j -r tp
	EXPECT=0 r "hold -r" zfs hold -r keep tp@s1
	EXPECT=0 r "holds -r" zfs holds -r tp@s1
	EXPECT=0 r "release -r" zfs release -r keep tp@s1
	EXPECT=0 r "rename -r snap" zfs rename -r tp@s1 tp@s2
	EXPECT=0 r "bookmark -r" zfs bookmark -r tp@s2 tp#b2
	EXPECT=0 r "list -t bookmark" zfs list -t bookmark -r tp
	EXPECT=0 r "send -R -nvP" zfs send -R -nvP tp/flat@s2
	EXPECT=0 rs "send -R | zstream dump" "zfs send -R tp/mnt@s2 | zstream dump | tail -5"
	EXPECT=0 rs "send -R | recv" "zfs send -R tp/mnt@s2 | zfs recv -u tp/copy"
	EXPECT=0 r "list copy" zfs list -r -o name,used tp/copy
	EXPECT=0 r "rename tree" zfs rename tp/mnt tp/mnt2
	EXPECT=0 r "rename tree back" zfs rename tp/mnt2 tp/mnt
	EXPECT=0 r "allow" zfs allow -u nobody create,mount,snapshot tp/flat
	EXPECT=0 r "allow show" zfs allow tp/flat/f1
	EXPECT=0 r "upgrade -r" zfs upgrade -r tp
	EXPECT=0 r "upgrade -v" zfs upgrade -v
	EXPECT=0 r "userspace" zfs userspace tp/mnt/m1
	EXPECT=0 r "destroy -r snaps" zfs destroy -r tp@s2
	EXPECT=0 r "destroy -nv -r flat" zfs destroy -nvr tp/flat
	EXPECT=0 r "history" zpool history -il tp
	EXPECT=0 r "destroy -r mnt" zfs destroy -r tp/mnt
	EXPECT=0 r "destroy -r flat" zfs destroy -r tp/flat
	EXPECT=0 r "export" zpool export tp
	EXPECT=0 r "import" zpool import -d "$W" tp
}

g_snapshots() {
	local N=$((50000 * SCALE)) B=1000 b i args
	mkpool tp $(vdevs "$W/d" 2 16G)
	zfs create tp/s
	say "create $N snapshots in batches of $B"
	local t0=$SECONDS
	# zfs snapshot takes one snapshot per file system: use a channel program
	cat > "$W/snaps.lua" <<'LUA'
argv = (...)["argv"]
for i = tonumber(argv[2]), tonumber(argv[3]) do
	local err = zfs.sync.snapshot(argv[1] .. "@s" .. i)
	if err ~= 0 then
		error("snapshot " .. i .. ": " .. err)
	end
end
LUA
	for b in $(seq 0 $((N / B - 1))); do
		dd if=/dev/urandom of="$W/mnt/tp/s/file" bs=128k count=1 seek=$b conv=notrunc status=none
		zfs program -t 100000000 -m 100000000 tp "$W/snaps.lua" tp/s $((b * B + 1)) $((b * B + B)) > /dev/null ||
			{ say "snapshot batch $b failed"; break; }
	done
	say "created in $((SECONDS - t0)) s"
	EXPECT=0 r "list -t snapshot" zfs list -t snapshot -r tp/s
	EXPECT=0 r "list snap -s creation cols" zfs list -t snapshot -o name,used,refer,written,creation,guid -s creation tp/s
	EXPECT=0 r "list snap -S used" zfs list -t snapshot -S used tp/s
	EXPECT=0 r "list snap -Hp -o name" zfs list -t snapshot -Hp -o name tp/s
	j "list snap -j" zfs list -t snapshot -j tp/s
	EXPECT=0 r "get all snaps" zfs get -t snapshot all tp/s
	j "get -j snaps" zfs get -j -t snapshot used,written tp/s
	EXPECT=0 r "get written@" zfs get written@s1 tp/s
	EXPECT=0 r "destroy -nv range all" zfs destroy -nv "tp/s@s1%s$N"
	EXPECT=0 r "destroy -nv range open" zfs destroy -nv "tp/s@%s100"
	EXPECT=0 r "destroy -nv list" zfs destroy -nv "tp/s@s1,s3,s5%s9"
	EXPECT=0 r "destroy range 100-2000" zfs destroy "tp/s@s100%s2000"
	r "destroy reversed range" zfs destroy -nv "tp/s@s5000%s4000"
	r "destroy range missing start" zfs destroy -nv "tp/s@s150%s3000"
	EXPECT=0 r "hold 1000 tags" bash -c 'for i in $(seq 1 1000); do echo t$i; done | xargs -n100 sh -c "for t; do zfs hold \$t tp/s@s1 || exit 1; done" _'
	EXPECT=0 r "holds -H" zfs holds -H tp/s@s1
	j "holds -j?" zfs holds -p tp/s@s1
	EXPECT=0 r "holds many snaps" bash -c "zfs holds \$(zfs list -H -o name -t snapshot tp/s | head -5000)"
	EXPECT=0 r "bookmarks 2000" bash -c 'for i in $(seq 2001 4000); do zfs bookmark tp/s@s$i tp/s#b$i || exit 1; done'
	EXPECT=0 r "list -t bookmark" zfs list -t bookmark -o name,guid,createtxg,creation tp/s
	j "list -t bookmark -j" zfs list -t bookmark -j tp/s
	EXPECT=0 r "bookmark copy" zfs bookmark tp/s#b2001 tp/s#copy
	EXPECT=0 rs "send -I big | zstream dump" "zfs send -I tp/s@s2001 tp/s@s$N | zstream dump | tail -20"
	EXPECT=0 rs "send -i bookmark" "zfs send -i tp/s#b2001 tp/s@s$N | zstream dump | tail -5"
	EXPECT=0 r "send -nvP -I" zfs send -nvP -I tp/s@s2001 "tp/s@s$N"
	EXPECT=0 r "diff first last" zfs diff tp/s@s2001 "tp/s@s$N"
	EXPECT=0 r "rename snap" zfs rename tp/s@s1 tp/s@first
	EXPECT=0 r "ls .zfs/snapshot" ls "$W/mnt/tp/s/.zfs/snapshot"
	EXPECT=0 r "history" zpool history tp
	EXPECT=0 r "release all tags" bash -c 'for i in $(seq 1 1000); do zfs release t$i tp/s@first || exit 1; done'
	EXPECT=0 r "rollback -r to old" zfs rollback -r tp/s@s3000
	EXPECT=0 r "destroy all snaps" zfs destroy "tp/s@%"
}

g_names() {
	mkpool tp $(vdevs "$W/d" 1 4G)
	local f252 f253
	f252=$(rep a 252); f253=$(rep a 253)
	EXPECT=0 r "fs name 255" zfs create "tp/$f252"
	EXPECT=1 r "fs name 256" zfs create "tp/$f253"
	EXPECT=0 r "list 255" zfs list "tp/$f252"
	j "list -j 255" zfs list -j "tp/$f252"
	zfs create "tp/$(rep b 200)"
	EXPECT=0 r "snap total 255" zfs snapshot "tp/$(rep b 200)@$(rep c 51)"
	EXPECT=1 r "snap total 256" zfs snapshot "tp/$(rep b 200)@$(rep c 52)"
	EXPECT=1 r "snap -r name too long below" zfs snapshot -r "tp@$(rep d 250)"
	EXPECT=0 r "bookmark 255" zfs bookmark "tp/$(rep b 200)@$(rep c 51)" "tp/$(rep b 200)#$(rep e 51)"
	EXPECT=1 r "bookmark 256" zfs bookmark "tp/$(rep b 200)@$(rep c 51)" "tp/$(rep b 200)#$(rep e 52)"
	EXPECT=1 r "rename to 256" zfs rename "tp/$f252" "tp/${f252}x"
	EXPECT=1 r "rename snap to 256" zfs rename "tp/$(rep b 200)@$(rep c 51)" "tp/$(rep b 200)@$(rep c 52)"
	EXPECT=1 r "clone to 256" zfs clone "tp/$(rep b 200)@$(rep c 51)" "tp/$f253"
	EXPECT=1 r "hold tag 257" zfs hold "$(rep t 257)" "tp/$(rep b 200)@$(rep c 51)"
	EXPECT=0 r "hold tag 255" zfs hold "$(rep t 255)" "tp/$(rep b 200)@$(rep c 51)"
	EXPECT=0 r "holds long tag" zfs holds "tp/$(rep b 200)@$(rep c 51)"
	EXPECT=0 r "list -t all" zfs list -t all -r tp
	EXPECT=0 r "deep create -p 49" zfs create -p "tp$(for i in $(seq 1 48); do printf /d; done)"
	r "deep create -p 60" zfs create -p "tp$(for i in $(seq 1 60); do printf /e; done)"
	EXPECT=0 r "list deep" zfs list -r tp
	for nm in "a b" "a:b.c-d_e" "-o" "x y z" "." ".." "a//b" "a@" "%" "é" "a#b" "a/" " lead" "trail "; do
		r "create name [$nm]" zfs create "tp/$nm"
	done
	j "list -j special names" zfs list -j -r tp
	EXPECT=0 r "snapshot with space" zfs snapshot "tp/a b@s p"
	j "list -j snap with space" zfs list -j -t snapshot -r tp
	# user properties
	EXPECT=0 r "uprop value 8191" zfs set "com.x:v=$(rep v 8191)" tp
	r "uprop value 8192" zfs set "com.x:v=$(rep v 8192)" tp
	EXPECT=1 r "uprop value 8193" zfs set "com.x:v=$(rep v 8193)" tp
	r "uprop name 255" zfs set "com.x:$(rep n 250)=1" tp
	r "uprop name 256" zfs set "com.x:$(rep n 251)=1" tp
	EXPECT=1 r "uprop name 300" zfs set "com.x:$(rep n 300)=1" tp
	EXPECT=0 r "get long uprop" zfs get all tp
	local v
	for v in $'tab\there' $'new\nline' 'quote"q' 'back\slash' $'ctl\x01\x1f' '日本語' $'\xff\xfe' '{"a":1}' '-' ''; do
		zfs set "com.x:w=$v" tp/a:b.c-d_e 2>/dev/null
		j "get -j uprop [$(printf %q "$v")]" zfs get -j com.x:w tp/a:b.c-d_e
		j "list -j uprop [$(printf %q "$v")]" zfs list -j -o name,com.x:w tp/a:b.c-d_e
		EXPECT=0 r "get -H uprop [$(printf %q "$v")]" zfs get -H -o value com.x:w tp/a:b.c-d_e
	done
	EXPECT=0 r "1000 uprops" bash -c 'a=(); for i in $(seq 1 1000); do a+=("com.y:p$i=value$i"); done; zfs set "${a[@]}" tp/x\ y\ z'
	EXPECT=0 r "get all 1000 uprops" zfs get all "tp/x y z"
	j "get -j all 1000 uprops" zfs get -j all "tp/x y z"
	EXPECT=0 r "list 200 uprop columns" bash -c 'c=name; for i in $(seq 1 200); do c=$c,com.y:p$i; done; zfs list -o $c "tp/x y z"'
	EXPECT=0 r "create with 500 -o" bash -c 'a=(); for i in $(seq 1 500); do a+=(-o "com.z:p$i=v$i"); done; zfs create "${a[@]}" tp/many'
	# pool user props, comment
	EXPECT=0 r "pool uprop" zpool set "org.x:p=$(rep p 100)" tp
	r "pool uprop 8192" zpool set "org.x:q=$(rep q 8192)" tp
	r "pool uprop name 256" zpool set "org.x:$(rep n 251)=1" tp
	for v in $'tab\there' 'quote"q' 'back\slash' '日本語' $'\xff'; do
		zpool set "org.x:w=$v" tp 2>/dev/null
		j "zpool get -j uprop [$(printf %q "$v")]" zpool get -j org.x:w tp
	done
	EXPECT=0 r "comment 32" zpool set "comment=$(rep c 32)" tp
	EXPECT=1 r "comment 33" zpool set "comment=$(rep c 33)" tp
	r "comment ctl" zpool set $'comment=a\x01b' tp
	r "comment utf8" zpool set 'comment=日本語' tp
	j "zpool get -j all" zpool get -j all tp
	EXPECT=0 r "zpool get all" zpool get all tp
	local vd
	vd=$(zpool list -vHP tp | awk 'NR==2{print $1}')
	r "vdev uprop" zpool set "org.v:p=hello world" tp "$vd"
	r "vdev uprop long" zpool set "org.v:q=$(rep q 8000)" tp "$vd"
	EXPECT=0 r "zpool get all vdev" zpool get all tp "$vd"
	j "zpool get -j all-vdevs" zpool get -j all tp all-vdevs
	EXPECT=0 r "zpool list -v -o uprop" zpool list -v -o name,size,org.v:p tp
	j "zpool status -j" zpool status -j tp
	j "zpool list -j -v" zpool list -j -v tp
	# long pool name
	r "pool name 255" mkpool "$(rep P 200)" $(vdevs "$W/q" 1 128M)
	r "pool name 256+" zpool create -f "$(rep Q 256)" "$W/q1"
	EXPECT=0 r "zpool list long" zpool list
	j "zpool status -j long" zpool status -j
	EXPECT=0 r "zpool status long" zpool status -v
	EXPECT=0 r "zfs list long pool" zfs list
}

g_vdevs() {
	local ZL=$W/zed.log
	zed -F -v -p "$W/zed.pid" -s "$W/zed.state" > "$ZL" 2>&1 &
	local zedpid=$!
	EXPECT=0 r "create 200-vdev stripe" mkpool wide $(vdevs "$W/w" 200 128M)
	EXPECT=0 r "create raidz3 60" mkpool rz raidz3 $(vdevs "$W/r" 60 128M)
	EXPECT=0 r "create draid" mkpool dr draid2:4d:2s:40c $(vdevs "$W/dr" 40 256M)
	EXPECT=0 r "create mixed" mkpool mx mirror $(vdevs "$W/m1" 8 256M) mirror $(vdevs "$W/m2" 8 256M) \
		special mirror $(vdevs "$W/sp" 2 256M) log mirror $(vdevs "$W/lg" 2 256M) \
		cache $(vdevs "$W/ca" 3 256M) spare $(vdevs "$W/sr" 3 256M) dedup mirror $(vdevs "$W/dd" 2 256M)
	local long="$W/long"
	local i
	for i in $(seq 1 30); do long="$long/$(rep d 100)"; done
	mkdir -p "$long" "$W/sp ace"
	EXPECT=0 r "create long path vdev" mkpool lp $(vdevs "$long/f" 2 128M)
	EXPECT=0 r "create vdev with space" mkpool spc mirror "$(vdevs "$W/sp ace/a" 1 128M)" "$(vdevs "$W/sp ace/b" 1 128M)"
	for p in wide rz dr mx lp; do dd if=/dev/urandom of="$W/mnt/$p/f" bs=1M count=64 status=none; done
	EXPECT=0 r "zpool sync" zpool sync
	for o in "" -v -vv -P -L -g -s -t -i -e -x -D -p -d "-vPLgstipeD"; do
		EXPECT=0 r "status $o" zpool status $o
	done
	EXPECT=0 r "status -c all scripts" bash -c 'zpool status -c "$(ls /etc/zfs/zpool.d /usr/lib/zfs-linux/zpool.d /usr/libexec/zfs/zpool.d 2>/dev/null | grep -v : | sort -u | paste -sd,)" mx'
	EXPECT=0 r "status -c upath" zpool status -c upath,size mx
	for o in "" --json-flat-vdevs --json-int --json-pool-key-guid "--json-flat-vdevs --json-int -v -s -t -D -e"; do
		j "status -j $o" zpool status -j $o
	done
	EXPECT=0 r "status interval" zpool status -T d mx 1 2
	for o in "" -v -l -q -r -w -vl -vq -vr -vw "-v -L -P -g -p -H -y" "-c upath"; do
		EXPECT=0 r "iostat $o" zpool iostat $o 1 2
	done
	EXPECT=0 r "iostat -v pool vdev" zpool iostat -v mx "$W/m11" "$W/m21" 1 2
	EXPECT=0 r "iostat -n" zpool iostat -n 1 2
	for o in "" -v -vgP -vLp -vH; do EXPECT=0 r "list $o" zpool list $o; done
	j "list -j -v" zpool list -j -v
	j "list -j --json-int" zpool list -j --json-int -v
	j "get -j all all-vdevs" zpool get -j all mx all-vdevs
	EXPECT=0 r "get all all-vdevs" zpool get all mx all-vdevs
	EXPECT=0 r "get all mixed" zpool get all mx
	EXPECT=0 r "events -v" zpool events -v
	EXPECT=0 r "history -il" zpool history -il
	EXPECT=0 r "offline" zpool offline mx "$W/m11"
	EXPECT=0 r "status after offline" zpool status -x
	j "status -j degraded" zpool status -j mx
	EXPECT=0 r "online" zpool online mx "$W/m11"
	EXPECT=0 r "replace" zpool replace -w mx "$W/m12" "$(vdevs "$W/rep" 1 256M)"
	EXPECT=0 r "attach" zpool attach -w mx "$W/m13" "$(vdevs "$W/att" 1 256M)"
	EXPECT=0 r "detach" zpool detach mx "$W/att1"
	EXPECT=0 r "spare replace" zpool replace mx "$W/m14" "$W/sr1"
	EXPECT=0 r "status with spare" zpool status -v mx
	j "status -j with spare" zpool status -j mx
	EXPECT=0 r "remove cache" zpool remove mx "$W/ca1"
	EXPECT=0 r "add cache" zpool add mx cache "$(vdevs "$W/ca9" 1 256M)"
	EXPECT=0 r "scrub -w" zpool scrub -w mx
	EXPECT=0 r "initialize -w" zpool initialize -w mx
	EXPECT=0 r "trim -w" zpool trim -w mx
	EXPECT=0 r "status -t" zpool status -t mx
	EXPECT=0 r "raidz expand" zpool attach -w rz raidz3-0 "$(vdevs "$W/rx" 1 128M)"
	EXPECT=0 r "status after expand" zpool status rz
	j "status -j after expand" zpool status -j rz
	EXPECT=0 r "draid offline+spare" bash -c "zpool offline dr $W/dr1 && zpool replace -w dr $W/dr1 draid2-0-0"
	EXPECT=0 r "status draid" zpool status -v dr
	j "status -j draid" zpool status -j dr
	EXPECT=0 r "remove top-level" zpool remove -w wide "$W/w200"
	EXPECT=0 r "status after removal" zpool status wide
	j "status -j removal" zpool status -j wide
	EXPECT=0 r "checkpoint" zpool checkpoint mx
	EXPECT=0 r "status checkpoint" zpool status mx
	EXPECT=0 r "checkpoint -d" zpool checkpoint -d -w mx
	EXPECT=0 r "split mirror" bash -c "zpool detach mx $W/sr1; zpool split mx mxs"
	EXPECT=0 r "import split" zpool import -d "$W" mxs
	EXPECT=0 r "status split" zpool status mxs
	EXPECT=0 r "reguid" zpool reguid mx
	EXPECT=0 r "upgrade" zpool upgrade
	EXPECT=0 r "upgrade -v" zpool upgrade -v
	EXPECT=0 r "wait -t" zpool wait -t scrub,trim,initialize mx
	EXPECT=0 r "condense --types" zpool condense --types
	EXPECT=0 r "prefetch" zpool prefetch -t ddt mx
	EXPECT=0 r "export long path" zpool export lp
	EXPECT=0 r "import long path" zpool import -d "$long" lp
	EXPECT=0 r "status long path" zpool status -P lp
	EXPECT=0 r "export all" zpool export -a
	EXPECT=0 r "import -d all" zpool import -d "$W" -d "$long" -d "$W/sp ace"
	EXPECT=0 r "import -a" zpool import -a -d "$W" -d "$long" -d "$W/sp ace"
	EXPECT=0 r "status all" zpool status
	sleep 5
	kill "$zedpid"; wait "$zedpid"
	n=$((n + 1))
	if grep -q -E "$SANRE" "$ZL"; then
		row "$n" "zed log" - - - "SAN $(grep -m1 -E "$SANRE" "$ZL" | cut -c1-150)"
		echo "| $n | zed log | - | SAN |" >> "$FLAGS"
	else
		row "$n" "zed log" - - - "$(wc -l < "$ZL") lines, no sanitizer report"
	fi
	cp "$ZL" "$LOGDIR/zed.log"
}

g_import() {
	local P=$((64 * SCALE)) i
	mkdir -p "$W/imp"
	for i in $(seq 1 "$P"); do
		truncate -s 128M "$W/imp/p$i-a" "$W/imp/p$i-b"
		zpool create -f -O mountpoint=none "p$i" mirror "$W/imp/p$i-a" "$W/imp/p$i-b" || say "create p$i failed"
	done
	zpool export -a
	EXPECT=0 r "import -d list $P pools" zpool import -d "$W/imp"
	EXPECT=0 r "import -a $P" zpool import -a -d "$W/imp"
	EXPECT=0 r "list" zpool list
	j "status -j $P pools" zpool status -j
	EXPECT=0 r "export -a" zpool export -a
	# junk files next to the pools
	mkdir -p "$W/junk"
	for i in $(seq 1 1000); do : > "$W/junk/empty$i"; done
	for i in $(seq 1 500); do truncate -s $((i * 4096)) "$W/junk/zero$i"; done
	for i in $(seq 1 200); do head -c 300000 /dev/urandom > "$W/junk/rand$i"; done
	ln -s /nonexistent "$W/junk/dangling"
	mkfifo "$W/junk/fifo"
	mkdir "$W/junk/sub dir"
	touch "$W/junk/name with space" "$W/junk/"$'\x01ctl'
	cp "$W/imp/p1-a" "$W/junk/name with space"
	EXPECT=0 r "import -d junk dir" zpool import -d "$W/junk"
	r "import -d imp+junk" zpool import -d "$W/imp" -d "$W/junk"
	EXPECT=0 r "import -d 200 files" bash -c "zpool import \$(ls $W/imp/* | head -200 | sed 's/^/-d /')"
	# duplicate names
	truncate -s 128M "$W/dupA" "$W/dupB"
	zpool create -f -O mountpoint=none dup "$W/dupA"; zpool export dup
	zpool create -f -O mountpoint=none dup "$W/dupB"; zpool export dup
	mkdir -p "$W/dups"; mv "$W/dupA" "$W/dupB" "$W/dups/"
	EXPECT=0 r "import list dups" zpool import -d "$W/dups"
	EXPECT=1 r "import ambiguous name" zpool import -d "$W/dups" dup
	local id
	id=$(zpool import -d "$W/dups" 2>/dev/null | awk '/id:/{print $2; exit}')
	EXPECT=0 r "import by id newname" zpool import -d "$W/dups" "$id" dupnew
	EXPECT=0 r "destroy dupnew" zpool destroy dupnew
	EXPECT=0 r "import -D list" zpool import -D -d "$W/dups"
	EXPECT=0 r "import -D by id" zpool import -D -d "$W/dups" "$id"
	EXPECT=0 r "import -o readonly newname" bash -c "zpool export dup; zpool import -d $W/imp -o readonly=on p1 ro1"
	EXPECT=0 r "status ro" zpool status ro1
	j "get -j ro" zpool get -j all ro1
	EXPECT=0 r "import -N -R" zpool import -N -R /altroot -d "$W/imp" p2
	EXPECT=0 r "cachefile" bash -c "for p in \$(zpool list -H -o name); do zpool set cachefile=$W/cache \$p; done"
	cp "$W/cache" "$W/cache.saved"
	zpool export -a
	EXPECT=0 r "import -c cachefile" zpool import -c "$W/cache.saved"
	EXPECT=0 r "import -c -a" zpool import -c "$W/cache.saved" -a
	zpool export -a
	EXPECT=0 r "zdb -e -C" zdb -e -p "$W/imp" -C p3
	EXPECT=0 r "zdb -e" zdb -e -p "$W/imp" p3
	EXPECT=0 r "zdb -l -uuu" zdb -l -uuu "$W/imp/p3-a"
	EXPECT=0 r "zdb -l -q" zdb -l -q "$W/imp/p3-a"
	r "zdb -l empty" zdb -l "$W/junk/empty1"
	r "zdb -l zero" zdb -l "$W/junk/zero100"
	# one pool, 300 devices
	mkdir -p "$W/big"
	zpool create -f -O mountpoint=none big $(vdevs "$W/big/v" 300 80M)
	zpool export big
	EXPECT=0 r "import -d 300-device pool" zpool import -d "$W/big" big
	EXPECT=0 r "status 300" zpool status big
	j "status -j 300" zpool status -j big
	EXPECT=0 r "labelclear exported" bash -c "zpool export big; zpool labelclear -f $W/big/v1"
	r "import missing device" zpool import -d "$W/big" big
	r "import -m missing" zpool import -m -d "$W/big" big
	EXPECT=0 r "status missing" zpool status -v
	j "status -j missing" zpool status -j
}

mkdata() { # mkdata <dataset>: files of varied shape in its mountpoint
	local d i
	d=$(zfs get -H -o value mountpoint "$1")
	for i in $(seq 1 40); do head -c $((i * i * 1500)) /dev/urandom > "$d/r$i"; done
	for i in $(seq 1 20); do yes "line $i compressible text" | head -c $((i * 100000)) > "$d/t$i"; done
	truncate -s 1G "$d/sparse"; dd if=/dev/urandom of="$d/sparse" bs=64k count=3 seek=5000 conv=notrunc status=none
	for i in $(seq 1 10); do printf 'x%.0s' $(seq 1 $i) > "$d/tiny$i"; done
	mkdir -p "$d/dir"; for i in $(seq 1 2000); do : > "$d/dir/e$i"; done
	for i in $(seq 1 50); do setfattr -n "user.a$i" -v "$(rep v $((i * 20)))" "$d/r1"; done
	ln -s r1 "$d/link"; ln "$d/r2" "$d/hard"
}

g_send() {
	mkpool tp $(vdevs "$W/d" 2 8G)
	mkpool rp $(vdevs "$W/e" 2 8G)
	zfs create -o recordsize=1M -o compression=lz4 -o xattr=sa tp/src
	mkdata tp/src
	zfs snapshot tp/src@a
	rm "$W/mnt/tp/src/r3"; head -c 5000000 /dev/urandom >> "$W/mnt/tp/src/r4"; truncate -s 10 "$W/mnt/tp/src/r5"
	zfs snapshot tp/src@b
	zfs create -o compression=gzip-9 tp/src/gz; mkdata tp/src/gz
	zfs create -o compression=zstd-19 -o recordsize=16M tp/src/zs; mkdata tp/src/zs
	echo passphrase-passphrase > "$W/key"
	zfs create -o encryption=on -o keyformat=passphrase -o keylocation="file://$W/key" tp/enc; mkdata tp/enc
	zfs snapshot tp/enc@c
	zfs create -V 256M -o volblocksize=16k tp/src/vol
	udevadm settle; sleep 2
	dd if=/dev/urandom of=/dev/zvol/tp/src/vol bs=1M count=64 status=none || say "no /dev/zvol link"; sync
	zfs snapshot -r tp/src@c
	zfs clone tp/src@c tp/clone; echo changed > "$W/mnt/tp/clone/r1"; zfs snapshot tp/clone@c1
	zfs bookmark tp/src@a tp/src#a
	local S=$W/streams; mkdir -p "$S"
	EXPECT=0 r "send full" bash -c "zfs send tp/src@a > $S/full"
	EXPECT=0 r "send incr -i" bash -c "zfs send -i @a tp/src@b > $S/incr"
	EXPECT=0 r "send -I bookmark" bash -c "zfs send -i tp/src#a tp/src@c > $S/bm"
	EXPECT=0 r "send -R" bash -c "zfs send -R tp/src@c > $S/rep"
	EXPECT=0 r "send -R -I" bash -c "zfs send -R -I @a tp/src@c > $S/repinc"
	EXPECT=0 r "send -c" bash -c "zfs send -c tp/src/gz@c > $S/comp"
	EXPECT=0 r "send -L -e -c" bash -c "zfs send -Lec tp/src/zs@c > $S/lec"
	EXPECT=0 r "send -w raw" bash -c "zfs send -w tp/enc@c > $S/raw"
	EXPECT=0 r "send -p" bash -c "zfs send -p tp/src@c > $S/props"
	EXPECT=0 r "send -b" bash -c "zfs send -b tp/src@c > $S/backup"
	EXPECT=0 r "send vol" bash -c "zfs send tp/src/vol@c > $S/vol"
	EXPECT=0 r "send clone -i origin" bash -c "zfs send -i tp/src@c tp/clone@c1 > $S/clone"
	EXPECT=0 r "redact" zfs redact tp/src@c red tp/clone@c1
	EXPECT=0 r "send --redact" bash -c "zfs send --redact red tp/src@c > $S/redact"
	EXPECT=0 r "send -nvP -R" zfs send -nvP -R tp/src@c
	local s
	for s in full incr bm rep repinc comp lec raw props backup vol clone redact; do
		EXPECT=0 r "dump $s" zstream dump "$S/$s"
		EXPECT=0 r "dump -v $s" zstream dump -v "$S/$s"
		EXPECT=0 r "dump -vd $s" zstream dump -vd "$S/$s"
		EXPECT=0 r "dump -C $s" zstream dump -C "$S/$s"
		EXPECT=0 rs "dump stdin $s" "zstream dump < $S/$s | tail -3"
		EXPECT=0 r "redup $s" zstream redup -v "$S/$s"
	done
	EXPECT=0 r "dump -v rep stdin" bash -c "cat $S/rep | zstream dump -v > /dev/null"
	# recompress / decompress round trips through zfs receive
	local c
	for c in off lz4 gzip-1 gzip-9 zstd zstd-19 zle lzjb; do
		EXPECT=0 rs "recompress $c full" "zstream recompress $c $S/full > $S/re-$c"
		EXPECT=0 r "dump recompressed $c" zstream dump -v "$S/re-$c"
		EXPECT=0 rs "recv recompressed $c" "zfs recv -o compression=$c rp/re-$c < $S/re-$c"
		EXPECT=0 r "diff recompressed $c" diff -r "$W/mnt/tp/src/.zfs/snapshot/a" "$W/mnt/rp/re-$c"
	done
	EXPECT=0 rs "recompress -c stream gzip" "zstream recompress gzip-9 $S/comp > $S/re-comp"
	EXPECT=0 rs "recv recompress -c" "zfs recv rp/re-comp < $S/re-comp"
	EXPECT=0 r "diff recompress -c" diff -r "$W/mnt/tp/src/gz/.zfs/snapshot/c" "$W/mnt/rp/re-comp"
	EXPECT=0 rs "recompress -t 1" "zstream recompress -t 1 zstd $S/rep > $S/re-t1"
	EXPECT=0 rs "recompress -t 16" "zstream recompress -t 16 zstd $S/rep > $S/re-t16"
	EXPECT=0 r "cmp -t1 -t16" cmp "$S/re-t1" "$S/re-t16"
	zfs create rp/rr
	EXPECT=0 rs "recv recompressed -R" "zfs recv -d rp/rr < $S/re-t16"
	EXPECT=0 r "diff -R" diff -r "$W/mnt/tp/src/.zfs/snapshot/c" "$W/mnt/rp/rr/src"
	EXPECT=0 rs "recompress lec" "zstream recompress lz4 $S/lec > $S/re-lec"
	EXPECT=0 rs "recv recompress lec" "zfs recv rp/re-lec < $S/re-lec"
	EXPECT=0 r "diff lec" diff -r "$W/mnt/tp/src/zs/.zfs/snapshot/c" "$W/mnt/rp/re-lec"
	r "recompress raw stream" bash -c "zstream recompress lz4 $S/raw > $S/re-raw"
	EXPECT=0 rs "decompress comp" "zstream decompress $S/comp > $S/dec"
	EXPECT=0 r "dump decompressed" zstream dump -v "$S/dec"
	EXPECT=0 rs "decompress obj,off" "zstream decompress -v 2,0 3,0,lz4 $S/comp > $S/dec2"
	EXPECT=0 rs "recv decompressed" "zfs recv rp/dec < $S/dec"
	EXPECT=0 r "diff decompressed" diff -r "$W/mnt/tp/src/gz/.zfs/snapshot/c" "$W/mnt/rp/dec"
	EXPECT=0 rs "drop_records" "zstream drop_records -v 2,0 $S/full > $S/drop"
	EXPECT=0 r "dump dropped" zstream dump "$S/drop"
	EXPECT=0 rs "raw vol image" "truncate -s 256M $W/img; zstream raw -v $W/img $S/vol"
	EXPECT=0 r "cmp raw image" cmp -n $((64 << 20)) "$W/img" /dev/zvol/tp/src/vol@c
	r "raw non-vol stream" bash -c "truncate -s 64M $W/img2; zstream raw $W/img2 $S/full"
	# resumable receive and tokens
	rs "partial recv -s" "head -c 3000000 $S/full | zfs recv -s rp/part"
	local tok
	tok=$(zfs get -H -o value receive_resume_token rp/part)
	EXPECT=0 r "zstream token" zstream token "$tok"
	EXPECT=0 r "send -nvP -t" zfs send -nvP -t "$tok"
	EXPECT=0 rs "send -t resume" "zfs send -t $tok | zfs recv -s rp/part"
	EXPECT=0 r "diff resumed" diff -r "$W/mnt/tp/src/.zfs/snapshot/a" "$W/mnt/rp/part"
	r "token garbage" zstream token "1-abc-def-ghi"
	r "token truncated" zstream token "${tok:0:40}"
	EXPECT=0 r "send --saved" bash -c "head -c 3000000 $S/full | zfs recv -s rp/sv; zfs send --saved -nvP rp/sv"
	EXPECT=0 r "selftest" zstream selftest
	EXPECT=0 r "zstreamdump alias" zstreamdump -v "$S/incr"
}

g_zdb() {
	mkpool tp $(vdevs "$W/d" 2 4G)
	zfs create -o compression=zstd -o dedup=on tp/fs
	mkdata tp/fs
	echo passphrase-passphrase > "$W/key"
	zfs create -o encryption=on -o keyformat=passphrase -o keylocation="file://$W/key" tp/enc; mkdata tp/enc
	zfs create -V 64M tp/vol
	zfs snapshot -r tp@s
	zpool sync
	local o
	for o in -C -CC -d -dd -dddd -ddddd -h -i -ii -b -bb -bbcsv -c -cc -D -DD -DDD -S -m -mmm -M -MM -s -u -uuu -L -AAA -G -y -T -Z -B; do
		[ "$o" = -B ] && continue
		EXPECT=0 r "zdb $o tp" zdb $o tp
	done
	EXPECT=0 r "zdb -ddddd fs" zdb -ddddd tp/fs
	EXPECT=0 r "zdb -f fs file" zdb -f tp/fs "$(stat -c %i "$W/mnt/tp/fs/r30")"
	EXPECT=0 r "zdb -f -H fs" zdb -f -H tp/fs
	EXPECT=0 r "zdb --errlog" zdb --errlog -v tp
	r "zdb --anyraid-map" zdb --anyraid-map tp
	EXPECT=0 r "zdb -bb --bin=asize" zdb -bb --bin=asize tp
	EXPECT=0 r "zdb -bb --class" zdb -bb --class=normal,dedup tp
	r "zdb --bin bad" zdb -bb --bin=bogus tp
	r "zdb --class bad" zdb -bb --class=bogus,, tp
	EXPECT=0 r "zdb bookmark" bash -c "zfs bookmark tp/fs@s tp/fs#bm && zdb -v tp/fs#bm"
	EXPECT=0 r "zdb -dddddd fs obj 2" zdb -dddddd tp/fs 2
	EXPECT=0 r "zdb -dddd fs range" zdb -dddd tp/fs 0:100
	EXPECT=0 r "zdb -dddd fs type" zdb -dddd tp/fs 0:-1:A
	r "zdb -dd fs bad range" zdb -dd tp/fs 100:1
	r "zdb -dd fs huge obj" zdb -dd tp/fs 99999999999999999999
	r "zdb -dd fs neg" zdb -dd tp/fs -- -5
	EXPECT=0 r "zdb -d enc" zdb -dddd tp/enc
	EXPECT=0 r "zdb -K key" zdb -K "$(cat "$W/key")" -dddd tp/enc 2
	EXPECT=0 r "zdb -dddd snapshot" zdb -dddd tp/fs@s
	EXPECT=0 r "zdb -dddd vol" zdb -dddd tp/vol
	EXPECT=0 r "zdb -O path" zdb -O tp/fs r1
	EXPECT=0 r "zdb -O dir/file" zdb -O tp/fs dir/e1
	r "zdb -O missing" zdb -O tp/fs nonexistent
	r "zdb -O empty" zdb -O tp/fs ""
	r "zdb -O slashes" zdb -O tp/fs ///dir//e1
	r "zdb -O long" zdb -O tp/fs "$(rep a 5000)"
	r "zdb -O dotdot" zdb -O tp/fs ../../..
	EXPECT=0 r "zdb -r copy" zdb -r tp/fs r10 "$W/r10.copy"
	EXPECT=0 r "cmp zdb -r" cmp "$W/r10.copy" "$W/mnt/tp/fs/r10"
	EXPECT=0 r "zdb -r sparse" zdb -r tp/fs sparse "$W/sparse.copy"
	EXPECT=0 r "cmp zdb -r sparse" cmp "$W/sparse.copy" "$W/mnt/tp/fs/sparse"
	EXPECT=0 r "zdb -r enc with -K" zdb -K "$(cat "$W/key")" -r tp/enc r10 "$W/enc.copy"
	EXPECT=0 r "cmp zdb -r enc" cmp "$W/enc.copy" "$W/mnt/tp/enc/r10"
	EXPECT=0 r "zdb -B backup" bash -c "zdb -B tp/\$(zfs get -H -o value objsetid tp/fs) > $W/zdbB"
	EXPECT=0 r "dump zdb -B" zstream dump -v "$W/zdbB"
	# -R from a real block pointer
	local dva vd off size
	dva=$(zdb -ddddd tp/fs "$(stat -c %i "$W/mnt/tp/fs/r30")" 2>/dev/null | grep -m1 -o 'DVA\[0\]=<[0-9]*:[0-9a-f]*:[0-9a-f]*>' | sed 's/.*<//;s/>//')
	say "r30 first DVA: $dva"
	if [ -n "$dva" ]; then
		vd=${dva%%:*}; off=$(echo "$dva" | cut -d: -f2); size=$(echo "$dva" | cut -d: -f3)
		for o in "" :r :d :b :e :g ":d,lsize" ":dr" ":v"; do
			EXPECT=0 r "zdb -R $o" zdb -R tp "$vd:$off:$size$o"
		done
		r "zdb -R bad vdev" zdb -R tp "99:$off:$size"
		r "zdb -R zero size" zdb -R tp "$vd:$off:0"
		r "zdb -R huge size" zdb -R tp "$vd:$off:ffffffffffff"
		r "zdb -R bad flags" zdb -R tp "$vd:$off:$size:zzz"
		r "zdb -R missing" zdb -R tp "$vd"
	fi
	local bp
	bp=$(zdb -ddddd tp/fs "$(stat -c %i "$W/mnt/tp/fs/tiny5")" 2>/dev/null | grep -m1 -o 'EMBEDDED.*' | head -1)
	say "tiny5 bp: $bp"
	r "zdb -E garbage" zdb -E "1:2:3"
	r "zdb -E empty" zdb -E ""
	EXPECT=0 r "zdb -l vdev" zdb -l "$W/d1"
	EXPECT=0 r "zdb -lll vdev" zdb -lll -uuu "$W/d1"
	EXPECT=0 r "zdb -k" zdb -k tp
	EXPECT=0 r "zdb -X" zdb -X tp
	EXPECT=0 r "zdb -U" zdb -U /etc/zfs/zpool.cache -C tp
	EXPECT=0 r "zdb -e exported" bash -c "zpool export tp && zdb -e -p $W -bb tp"
	EXPECT=0 r "zdb -e -dddd" zdb -e -p "$W" -dddd tp/fs
	EXPECT=0 r "zdb -e -O" zdb -e -p "$W" -O tp/fs dir/e2
	EXPECT=0 r "zdb -e -ccc" zdb -e -p "$W" -ccc tp
	r "zdb -e -AAA -F" zdb -e -p "$W" -AAA -F tp
	EXPECT=0 r "import back" zpool import -d "$W" tp
}

g_args() {
	mkpool tp $(vdevs "$W/d" 1 2G)
	zfs create tp/fs
	local v
	for v in 1 1K 1.5K 1k 1KB 1KiB 1kb 0x10 010 " 1K" "1K " 1E 15E 16E 17E 18446744073709551615 18446744073709551616 \
		99999999999999999999 1e400 -1 -0 0.0000001 1.9999999999999999999999G 8E 7.99E 1.0E 1Z 1Y 1P 1T 1b 1B \
		"" "  " none NONE None nan inf; do
		r "quota [$v]" zfs set "quota=$v" tp/fs
		r "refreservation [$v]" zfs set "refreservation=$v" tp/fs
		r "recordsize [$v]" zfs set "recordsize=$v" tp/fs
		r "create -V [$v]" zfs create -n -V "$v" tp/v
	done
	zfs set quota=none tp/fs; zfs set refreservation=none tp/fs; zfs inherit recordsize tp/fs
	for v in 0 1 8 9 12 13 16 17 64 -1 99999999999 abc; do
		r "create ashift=$v" zpool create -n -o "ashift=$v" tq "$W/d1"
	done
	for v in "" 0 1 2 -1 0.5 abc 99999999999 4294967296 18446744073709551616 1e3; do
		r "iostat interval [$v]" zpool iostat tp "$v" 1
		r "iostat count [$v]" zpool iostat tp 1 "$v"
		r "status interval [$v]" zpool status tp "$v" 1
		r "list interval [$v]" zpool list tp "$v" 1
		r "get -d [$v]" zfs get -d "$v" name tp
		r "list -d [$v]" zfs list -d "$v" tp
		r "trim -r [$v]" zpool trim -n -r "$v" tp
		r "program -t [$v]" zfs program -n -t "$v" tp /dev/null
		r "program -m [$v]" zfs program -n -m "$v" tp /dev/null
		r "reguid -g [$v]" zpool reguid -g "$v" tp
		r "ddtprune -d [$v]" zpool ddtprune -d "$v" tp
		r "ddtprune -p [$v]" zpool ddtprune -p "$v" tp
		r "upgrade -V [$v]" zpool upgrade -V "$v" tp
		r "zfs upgrade -V [$v]" zfs upgrade -V "$v" tp/fs
		r "wait interval [$v]" zpool wait tp "$v"
	done
	for o in "-o" "-o name,name,name" "-o ,," "-o name," "-o ,name" "-o nonexist" "-s nonexist" "-S used -s used" "-t foo" "-t all,all" "-t ,"; do
		r "zfs list $o" zfs list $o -r tp
		r "zfs get $o" zfs get $o all tp
	done
	r "zfs get -o all ''" zfs get -o all "" tp
	r "zfs get ,," zfs get ,, tp
	r "zfs get all,name" zfs get all,name tp
	r "zfs get name,all" zfs get name,all tp
	r "zfs get -s bogus" zfs get -s bogus all tp
	r "zfs get -s ," zfs get -s , all tp
	r "zfs get -t ," zfs get -t , all tp
	r "zfs get -o value,value" zfs get -o value,value,name,name name tp
	r "zfs get 50 -o fields" zfs get -o "$(for i in $(seq 1 50); do printf value,; done)name" name tp
	for o in "-o" "-o name,name" "-o ,," "-o nonexist" "-o all" "-o name,all"; do
		r "zpool list $o" zpool list $o
		r "zpool get $o" zpool get $o all tp
	done
	r "zpool get all,name" zpool get all,name tp
	r "zpool get name,all" zpool get size,all tp
	r "zpool get vdev prop on pool" zpool get all tp root
	r "zpool get bogus vdev" zpool get all tp nonexist
	for o in "-o all" "-o used,used" "-o bogus" "-s bogus" "-t bogus" "-t all" "-t posixuser,smbuser" "-i -n -p -H" "-S used -s name" "-o ,"; do
		r "userspace $o" zfs userspace $o tp/fs
		r "groupspace $o" zfs groupspace $o tp/fs
		r "projectspace $o" zfs projectspace $o tp/fs
	done
	r "userspace on path" zfs userspace "$W/mnt/tp/fs"
	r "userspace on file" zfs userspace /etc/passwd
	for o in "-r 0" "-T x" "-T" "-c" "-c nonexist" "-c ,," "-c a,b,c" "-c $(rep a 300)" "-j --json-int -v" "-vvv" "--power" "-x -v"; do
		r "status $o" zpool status $o tp
	done
	for o in "-c nonexist" "-l -r" "-q -w" "-n" "-T u" "-T q" "-H -p -y" "-c ,"; do
		r "iostat $o" zpool iostat $o tp 1 1
	done
	r "zfs allow weird" zfs allow -u "$(rep u 300)" create tp/fs
	r "zfs allow perm long" zfs allow -u root "$(rep p 300)" tp/fs
	r "zfs allow set" zfs allow -s @"$(rep s 300)" create tp/fs
	r "zfs allow set name 64" zfs allow -s @"$(rep s 64)" create,mount tp/fs
	r "zfs allow e" zfs allow -e create tp/fs
	r "zfs allow -c" zfs allow -c create,destroy,mount tp/fs
	r "zfs allow many users" zfs allow -u "$(seq 1 200 | sed 's/^/u/' | paste -sd,)" create tp/fs
	r "zfs allow many gids" zfs allow -g "$(seq 1000 1200 | paste -sd,)" create tp/fs
	r "zfs allow numeric users" zfs allow -u "$(seq 2000 2300 | paste -sd,)" snapshot,mount tp/fs
	EXPECT=0 r "zfs allow show" zfs allow tp/fs
	r "zfs unallow -r" zfs unallow -r -u "$(seq 2000 2300 | paste -sd,)" tp/fs
	r "zfs diff not snap" zfs diff tp/fs tp/fs
	r "zfs diff -FHth" bash -c "zfs snapshot tp/fs@a; touch $W/mnt/tp/fs/'with space' $W/mnt/tp/fs/$'nl\nx' $W/mnt/tp/fs/$'tab\tx' $W/mnt/tp/fs/'bs\\\\x'; zfs diff -FHth tp/fs@a"
	EXPECT=0 r "zfs diff -F" zfs diff -F tp/fs@a
	r "zfs rewrite bad" zfs rewrite -o -1 -l 99999999999999999999 "$W/mnt/tp/fs"
	r "zfs rewrite" zfs rewrite -r -v "$W/mnt/tp/fs"
	r "zfs project bad id" zfs project -p 4294967296 -s "$W/mnt/tp/fs"
	r "zfs project -p -1" zfs project -p -1 -s "$W/mnt/tp/fs"
	r "zfs project -c -r" zfs project -c -r "$W/mnt/tp/fs"
	r "zfs version -j" zfs version -j
	r "zpool version -j" zpool version -j
	r "zfs mount -o long" zfs mount -o "$(rep o 5000)" tp/fs
	r "zfs mount -o many" zfs mount -O -o "$(seq 1 500 | sed 's/^/x/' | paste -sd,)" tp/fs
	r "mount.zfs long opts" mount -t zfs -o "zfsutil,$(seq 1 800 | sed 's/^/o/' | paste -sd,)" tp/fs /mnt
	r "mount.zfs bad" mount.zfs -o "$(rep o 9000)" tp/fs /mnt
	r "mount.zfs no args" mount.zfs
	r "zfs hold no tag" zfs hold "" tp/fs@a
	r "zfs snapshot -o props" zfs snapshot -o com.x:a=1 -o com.x:b=2 tp/fs@b
	r "zfs snapshot dup names" zfs snapshot tp/fs@c tp/fs@c
	r "zfs snapshot two pools" zfs snapshot tp/fs@d tp@d
	r "zfs destroy weird range" zfs destroy -nv "tp/fs@%%"
	r "zfs destroy comma" zfs destroy -nv "tp/fs@a,,b"
	r "zfs destroy many commas" zfs destroy -nv "tp/fs@$(seq 1 3000 | sed 's/^/x/' | paste -sd,)"
	r "zfs inherit -S name" zfs inherit -S name tp/fs
	r "zfs inherit readonly prop" zfs inherit used tp/fs
	r "zfs set multiple same" zfs set compression=lz4 compression=off tp/fs
	r "zfs set no value" zfs set compression tp/fs
	r "zfs set =" zfs set = tp/fs
	r "zfs set =x" zfs set =x tp/fs
	r "zpool set =" zpool set = tp
	r "zpool set vdev missing" zpool set org.x:a=b tp nonexistent
	r "zfs create -o dup" zfs create -o compression=on -o compression=off tp/dup
	r "zfs create -o readonly prop" zfs create -o used=1 tp/ro
	r "zfs create -b" zfs create -b 3k -V 1M tp/vb
	r "zfs create -b huge" zfs create -b 99999999999999 -V 1M tp/vb
	r "zfs program long arg" zfs program -n tp /dev/null "$(rep a 100000)"
	r "zfs program many args" zfs program -n tp /dev/null $(seq 1 20000)
	printf 'args = ...\nreturn args\n' > "$W/echo.lua"
	r "zfs program -j echo" zfs program -j -n tp "$W/echo.lua" a b "c d" '"q"' $'n\nl'
	r "zfs program echo" zfs program -n tp "$W/echo.lua" a b
	printf 'return {a={b={c={d={e={1,2,3}}}}}, s=string.rep("x", 100000)}\n' > "$W/nest.lua"
	r "zfs program nested return" zfs program -n tp "$W/nest.lua"
	r "zfs program -j nested" zfs program -j -n tp "$W/nest.lua"
	printf 'local t = {}\nfor i=1,10000 do t[i] = i end\nreturn t\n' > "$W/big.lua"
	r "zfs program big table" zfs program -n tp "$W/big.lua"
	printf 'local t = {}\nt[1.5] = 1\nt[true] = 2\nt[-1] = 3\nreturn t\n' > "$W/keys.lua"
	r "zfs program odd keys" zfs program -n tp "$W/keys.lua"
	printf 'error("boom")\n' > "$W/err.lua"
	r "zfs program error" zfs program -n tp "$W/err.lua"
	r "zfs program missing file" zfs program -n tp "$W/nope.lua"
	r "zfs program directory" zfs program -n tp "$W"
	r "zpool events -c" zpool events -c
	r "zpool events bad pool" zpool events nonexist
	r "zpool history bad" zpool history nonexist
	r "zpool wait bad activity" zpool wait -t bogus tp
	r "zpool wait many activities" zpool wait -t discard,free,initialize,replace,remove,resilver,scrub,trim,raidz_expand tp
	r "zpool scrub date bad" zpool scrub -S 2026-13-45 tp
	r "zpool scrub dates" zpool scrub -w -S 2020-01-01 -E 2030-01-01 tp
	r "zpool scrub date junk" zpool scrub -S "$(rep 9 400)" tp
	r "zpool initialize -a" zpool initialize -a -w
	r "zpool create -n dry" zpool create -n tq mirror "$W/d1" "$W/d1"
	r "zpool create dup vdev" zpool create -n tq "$W/d1" "$W/d1"
	r "zpool create -o many" zpool create -n -o comment=x -o autotrim=on -o "feature@async_destroy=enabled" -O compression=on -O com.x:a=b tq "$W/d1"
	r "zpool create bad feature" zpool create -n -o feature@nonexist=enabled tq "$W/d1"
	r "zpool create compat" zpool create -n -o compatibility=openzfs-2.0-linux,grub2 tq "$W/d1"
	r "zpool create compat bad" zpool create -n -o "compatibility=$(rep c 300)" tq "$W/d1"
	r "zpool create compat many" zpool create -n -o "compatibility=$(ls /usr/share/zfs/compatibility.d | paste -sd,)" tq "$W/d1"
	r "zpool create draid bad" zpool create -n tq draid9:99d:99s:3c "$W/d1"
	r "zpool create draid overflow" zpool create -n tq draid1:4294967297d "$W/d1"
	r "zpool create raidz4" zpool create -n tq raidz4 "$W/d1" "$W/d1"
	r "zpool create relative path" bash -c "cd $W && zpool create -n tq d1"
	r "zpool create path long" zpool create -n tq "/dev/$(rep x 5000)"
	r "zpool labelclear long" zpool labelclear "/dev/$(rep x 5000)"
	r "zpool import -d long" zpool import -d "/$(rep x 5000)"
	r "zpool import -d many" zpool import $(for i in $(seq 1 2000); do echo -d /tmp; done)
	r "zpool import bad id" zpool import 99999999999999999999999
	r "zpool status long name" zpool status "$(rep x 5000)"
	r "zfs list long name" zfs list "$(rep x 5000)"
	r "zfs list long name @" zfs list "tp@$(rep x 5000)"
	r "zfs get long prop" zfs get "$(rep x 5000)" tp
	r "zfs get long user prop" zfs get "a:$(rep x 5000)" tp
	r "zfs set long user prop" zfs set "a:$(rep x 5000)=1" tp
	r "zfs snapshot long" zfs snapshot "tp@$(rep x 5000)"
	r "zfs destroy long range" zfs destroy -nv "tp/fs@$(rep x 3000)%$(rep y 3000)"
	r "zfs rename long" zfs rename tp/fs "tp/$(rep x 5000)"
	r "zfs send long" zfs send "tp@$(rep x 5000)"
	r "zfs send -i long" zfs send -i "@$(rep x 5000)" tp/fs@a
	r "zfs bookmark long" zfs bookmark tp/fs@a "tp/fs#$(rep x 5000)"
	r "zfs bookmark short form long" zfs bookmark tp/fs@a "#$(rep x 5000)"
	r "zfs clone long" zfs clone tp/fs@a "tp/$(rep x 5000)"
	r "zfs hold long" zfs hold "$(rep x 5000)" tp/fs@a
	r "zfs holds long" zfs holds "tp/fs@$(rep x 5000)"
	r "zfs recv long" bash -c "zfs send tp/fs@a | zfs recv tp/$(rep x 5000)"
	r "zfs recv -o long" bash -c "zfs send tp/fs@a | zfs recv -o a:$(rep x 5000)=1 tp/r1"
	r "zfs recv -x long" bash -c "zfs send tp/fs@a | zfs recv -x $(rep x 5000) tp/r2"
	r "zfs recv -d long" bash -c "zfs send tp/fs@a | zfs recv -d tp/$(rep x 300)"
	r "zfs recv -e" bash -c "zfs send tp/fs@a | zfs recv -e tp/fs"
	r "zfs wait long" zfs wait "tp/$(rep x 5000)"
	r "zfs load-key -L long" zfs load-key -n -L "file:///$(rep x 5000)" tp/fs
	r "zfs create keylocation long" zfs create -o encryption=on -o keyformat=passphrase -o "keylocation=file:///$(rep x 5000)" tp/e
	r "zfs create keylocation https" zfs create -o encryption=on -o keyformat=hex -o "keylocation=https://127.0.0.1:1/x" tp/e2
	r "zfs create pbkdf2iters" zfs create -o encryption=on -o keyformat=passphrase -o keylocation=prompt -o pbkdf2iters=1 tp/e3 < /dev/null
	r "zfs change-key bogus" zfs change-key -o keyformat=bogus tp/fs
	r "zfs jail" zfs jail 1 tp/fs
	r "zfs zone missing" zfs zone /proc/self/ns/nope tp/fs
	r "zfs zone long" zfs zone "/$(rep x 5000)" tp/fs
	r "zfs_ids_to_path" zfs_ids_to_path tp 0 0
	r "zfs_ids_to_path big" zfs_ids_to_path -v tp 99999999999999999999 1
	r "zfs_ids_to_path neg" zfs_ids_to_path tp -1 -1
	r "zfs_ids_to_path ok" zfs_ids_to_path -v tp "$(zfs get -H -o value objsetid tp/fs)" 2
	r "zfs no args" zfs
	r "zpool no args" zpool
	r "zfs ? " zfs '?'
	r "zpool help all" zpool help
	r "zfs help -l" zfs help -l
	r "zpool help -l" zpool help -l
	r "zfs bogus" zfs bogus
	r "zpool unknown flag" zpool status -Z
	r "zfs -?" zfs list -?
	r "zfs get with = in prop" zfs get compression=on tp
	r "zfs list -s twice 100" zfs list $(for i in $(seq 1 100); do printf -- '-s name '; done) tp
	r "zfs list -o 300 cols" zfs list -o "$(for i in $(seq 1 300); do printf name,; done)name" tp
	r "zpool list -o 300 cols" zpool list -o "$(for i in $(seq 1 300); do printf name,; done)name" tp
	r "zpool get 300 props" zpool get "$(for i in $(seq 1 300); do printf size,; done)size" tp
	r "zfs get 300 props" zfs get "$(for i in $(seq 1 300); do printf used,; done)used" tp
}

g_tools() {
	mkpool tp $(vdevs "$W/d" 2 2G)
	zfs create tp/fs; mkdata tp/fs
	zfs create -V 64M tp/vol
	local o
	for o in "" -a "-f time,hits,miss,read,hit%,miss%,arcsz,c" "-f bogus" "-f ," "-f time,time" "-o $W/arcstat.out" "-s :" "-v" "-x" 1 "1 2" "-p 1 1" "-z 1 1" "0" "-1" "abc"; do
		r "zarcstat $o" zarcstat $o 1 1
	done
	for o in "" -a -d -g -r "-s arc" "-s bogus" "-s l2arc" "-s spl" "-s tunables" "-p 1" "-p 99" -x; do
		r "zarcsummary $o" zarcsummary $o
	done
	for o in "" -b -d -t "-x" "-f pool,objset" "-f bogus" "-F" "-v" "-i $W/nonexist" "-s : -b"; do
		r "dbufstat $o" dbufstat $o
	done
	for o in "" "-a" "-p tp" "-p nonexist" "-f bogus" "-s :" "1 2" "-v"; do
		r "zilstat $o" zilstat $o 1 1
	done
	r "zpool_influxdb" /usr/libexec/zfs/zpool_influxdb
	r "zpool_influxdb -e" /usr/libexec/zfs/zpool_influxdb -e
	r "zpool_influxdb -t" /usr/libexec/zfs/zpool_influxdb -t "a=b,c=$(rep d 5000)"
	r "zpool_influxdb pool" /usr/libexec/zfs/zpool_influxdb tp
	r "zpool_influxdb bad pool" /usr/libexec/zfs/zpool_influxdb nonexist
	r "zpool_influxdb -s" /usr/libexec/zfs/zpool_influxdb -s -n
	r "zgenhostid" zgenhostid -f -o "$W/hostid" deadbeef
	r "zgenhostid long" zgenhostid -o "$W/hostid2" "$(rep f 100)"
	r "zgenhostid 0" zgenhostid -o "$W/hostid3" 0
	r "zgenhostid neg" zgenhostid -o "$W/hostid4" -- -1
	r "zgenhostid 0x" zgenhostid -o "$W/hostid5" 0x
	r "zgenhostid ffffffff" zgenhostid -f -o "$W/hostid6" ffffffff
	r "zgenhostid 100000000" zgenhostid -f -o "$W/hostid7" 100000000
	r "zvol_wait" timeout 60 zvol_wait
	r "zvol_id" /usr/lib/udev/zvol_id /dev/zd0
	r "zvol_id bad" /usr/lib/udev/zvol_id /dev/null
	r "zvol_id long" /usr/lib/udev/zvol_id "/$(rep x 5000)"
	r "vdev_id" /usr/lib/udev/vdev_id -d sda
	r "fsck.zfs" fsck.zfs tp/fs
	r "zhack feature stat" zhack feature stat tp
	r "zhack -c cache feature stat" zhack -c /etc/zfs/zpool.cache feature stat tp
	r "zhack label repair" bash -c "cp $W/d1 $W/d1.copy && zhack label repair -cu $W/d1.copy"
	r "zhack label repair long" zhack label repair "/$(rep x 5000)"
	r "zhack action idle" zhack action idle tp
	r "zhack metaslab leak" zhack metaslab leak -f tp
	r "zhack bogus" zhack bogus
	r "zhack -d long" zhack -d "/$(rep x 5000)" feature stat tp
	r "raidz_test" raidz_test -S -t 60
	r "raidz_test -B" raidz_test -B
	r "raidz_test -a 9 -o 13" raidz_test -a 9 -o 13 -d 8 -s 17
	r "raidz_test odd" raidz_test -a 99 -o 99 -d 99 -s 99
	r "raidz_test -e" raidz_test -e -r 2 -T
	r "zstream selftest" zstream selftest
	r "zstream no args" zstream
	r "zstream dump empty" zstream dump /dev/null
	r "zstream dump missing" zstream dump "$W/nonexist"
	r "zstream dump dir" zstream dump "$W"
	r "zstream bogus" zstream bogus
	r "zstream recompress bad type" zstream recompress bogus /dev/null
	r "zstream recompress -t 0" zstream recompress -t 0 lz4 /dev/null
	r "zstream recompress -t huge" zstream recompress -t 99999999999 lz4 /dev/null
	r "zstream recompress -t -1" zstream recompress -t -1 lz4 /dev/null
	r "zstream decompress bad arg" zstream decompress 1,2,bogus /dev/null
	r "zstream decompress junk arg" zstream decompress abc /dev/null
	r "zstream decompress huge" zstream decompress 99999999999999999999999,1 /dev/null
	r "zstream drop_records bad" zstream drop_records x,y /dev/null
	r "zstream raw no image" zstream raw
	r "zstream raw -b 0" zstream raw -b 0 "$W/img" /dev/null
	r "zstream raw -b huge" zstream raw -b 99999999999999 "$W/img" /dev/null
	r "zstream raw -g bad" zstream raw -g zz "$W/img" /dev/null
	r "zstream token empty" zstream token ""
	r "zstream redup stdin" bash -c "zstream redup < /dev/null"
	r "zinject list" zinject
	r "zinject bad" zinject -d nonexist -e io tp
	r "zinject -t data" zinject -t data -e checksum -f 50 "$W/mnt/tp/fs/r1"
	r "zinject list after" zinject
	r "zinject -c all" zinject -c all
	r "zinject -b junk" zinject -b 1:2:3:4 tp
	r "zinject -b long" zinject -b "$(rep 1 500)" tp
	r "zinject -E" zinject -E 1000 -d "$W/d1" tp
	r "zinject -D" zinject -D 10:1 -d "$W/d1" tp
	r "zinject -D bad" zinject -D 99999999999:99999 -d "$W/d1" tp
	r "zinject -c all again" zinject -c all
	r "zinject -P" zinject -P export tp
	r "zinject -I" zinject -I -s 1 tp
	r "zfs_prepare_disk" /usr/libexec/zfs/zfs_prepare_disk
	r "zpool.d scripts" bash -c 'for s in /etc/zfs/zpool.d/*; do echo "== $s"; VDEV_PATH=/dev/null VDEV_UPATH=/dev/null VDEV_ENC_SYSFS_PATH= "$s"; done'
}

# JSON output of string values that are not plain ASCII, per locale: is the
# output valid JSON, does the value come back unchanged, and the exit status
g_json() {
	mkpool tp $(vdevs "$W/d" 1 1G)
	zfs create tp/fs
	cat > "$W/jcheck.py" <<'PY'
import json, sys
want = sys.argv[1].encode("utf-8", "surrogateescape").decode("utf-8", "surrogateescape")
data = sys.stdin.buffer.read()
try:
    doc = json.loads(data)
except Exception as e:
    print("INVALID JSON (%s), output ends %r" % (type(e).__name__, data[-60:]))
    sys.exit(1)
vals = []
def walk(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "value" and isinstance(v, str):
                vals.append(v)
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(doc)
print("valid; value %s" % ("unchanged" if want in vals else "CHANGED: %r" % vals[:3]))
PY
	local name v loc
	for name in ascii utf8 emoji latin1 ctl; do
		case $name in
		ascii) v='plain' ;;
		utf8) v='日本語' ;;
		emoji) v='a😀b' ;;
		latin1) v=$'caf\xe9' ;;
		ctl) v=$'a\x01b' ;;
		esac
		zfs set "com.x:$name=$v" tp/fs
		zpool set "org.x:$name=$v" tp
		for loc in C.UTF-8 C POSIX; do
			for cmd in "zfs get -j com.x:$name tp/fs" "zfs list -j -o name,com.x:$name tp/fs" "zpool get -j org.x:$name tp"; do
				LC_ALL=$loc $cmd > "$W/j.out" 2> "$W/j.err"
				local rc=$?
				local res
				res=$(python3 "$W/jcheck.py" "$v" < "$W/j.out")
				n=$((n + 1))
				row "$n" "LC_ALL=$loc $cmd [$name]" "$rc" - - "$res"
				case $res in valid*unchanged) ;; *) echo "| $n | LC_ALL=$loc $cmd [$name] | $rc | $res |" >> "$FLAGS" ;; esac
			done
		done
	done
	# a dataset with one bad value: is the rest of the output lost?
	zfs create tp/fs2
	zfs set com.x:z=ok tp/fs2
	LC_ALL=C.UTF-8 zfs get -j -r com.x:latin1,com.x:z tp > "$W/j.out"
	n=$((n + 1))
	row "$n" "zfs get -j -r two datasets, one bad value" "$?" - - "$(wc -c < "$W/j.out") bytes, tp/fs2 in output: $(grep -c 'tp/fs2' "$W/j.out")"
	cp "$W/j.out" "$LOGDIR/json-two-datasets.out"
	printf 'return {s="caf\\233"}\n' > "$W/s.lua"
	LC_ALL=C.UTF-8 zfs program -j -n tp "$W/s.lua" > "$W/j.out" 2>&1
	n=$((n + 1))
	row "$n" "zfs program -j returning invalid UTF-8" "$?" - - "$(python3 -c 'import json,sys; json.load(sys.stdin); print("valid")' < "$W/j.out" 2>&1 | tail -1 | cut -c1-80)"
}
