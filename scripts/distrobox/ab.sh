#!/bin/bash
# distrobox same-runner A/B probe (scan8 distro).
#
# usage: ab.sh <label> <distrobox-binary> <image> <podman|docker> <outdir> [parts]
#
# Runs the same set of real operations with one distrobox build and writes, per
# probe, <outdir>/<probe>.out / .err / .meta (rc and wall time). Run it once per
# version on the same runner with different labels, then compare with report.py.
# Container / path names contain the label so the two runs never share state;
# report.py normalises them away.
set -u

L="$1" DBX="$2" IMG="$3" CM="$4" OUT="$5"
PARTS="${6:-basic enter signals export list variants dryrun assemble ephemeral root}"
mkdir -p "$OUT"
DBXE="$(dirname "$DBX")/distrobox-enter"
export DBX_CONTAINER_MANAGER="$CM" DBX_NON_INTERACTIVE=1 DBX DBXE L IMG CM OUT
slug="$(printf '%s' "$IMG" | sed 's|^.*/||; s/[^a-zA-Z0-9]/-/g')"
N="ab${L}-${slug}"
export N
mkdir -p "$HOME/.local/bin"

has() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }

# probe <name> <bash snippet>: stdin is /dev/null unless the snippet redirects it
probe()
{
	local name="$1" snippet="$2" t0 t1 rc
	t0=$(date +%s.%N)
	timeout -k 15 "${PT:-420}" bash -c "$snippet" > "$OUT/$name.out" 2> "$OUT/$name.err" < /dev/null
	rc=$?
	t1=$(date +%s.%N)
	printf 'rc=%s\nsecs=%s\n' "$rc" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')" > "$OUT/$name.meta"
	printf '%-28s rc=%-4s %ss\n' "$name" "$rc" "$(sed -n 's/^secs=//p' "$OUT/$name.meta")"
}

inspect()
{
	"$CM" inspect --type container "$1" > "$OUT/$2.inspect.json" 2> /dev/null || true
}

# ---------------------------------------------------------------- base box
if has basic; then
	probe create "\$DBX create --yes --no-entry --image \"\$IMG\" --name \"\$N\""
	inspect "$N" create
	probe first_enter "\$DBX enter \"\$N\" -- true"
fi

# ---------------------------------------------------------------- enter
if has enter; then
	probe e_identity "\$DBX enter \"\$N\" -- sh -c 'id -un; id -u; id -gn; echo HOME=\$HOME; echo SHELL=\$SHELL; echo USER=\$USER LOGNAME=\$LOGNAME; pwd; hostname'"
	probe e_args "\$DBX enter \"\$N\" -- printf '[%s]\n' 'a b' 'c\"d' \"e'f\" '\$HOME' '' '*' 'x
y' -- -n '	tab' '\\\\back'"
	probe e_rc0 "\$DBX enter \"\$N\" -- true"
	probe e_rc1 "\$DBX enter \"\$N\" -- false"
	probe e_rc42 "\$DBX enter \"\$N\" -- sh -c 'exit 42'"
	probe e_rc_notfound "\$DBX enter \"\$N\" -- ab-no-such-command"
	probe e_rc_grep_nomatch "\$DBX enter \"\$N\" -- grep -q zzz-not-there /etc/hostname"
	probe e_dashenter_rc42 "\$DBXE \"\$N\" -- sh -c 'exit 42'"
	probe e_rc_signal "\$DBX enter \"\$N\" -- sh -c 'kill -TERM \$\$'"
	probe e_stdin "printf 'l1\nl2\nl3\n' | \$DBX enter \"\$N\" -- cat"
	probe e_stdin_T "printf 'l1\nl2\n' | \$DBX enter -T \"\$N\" -- wc -l"
	probe e_stderr "\$DBX enter \"\$N\" -- sh -c 'echo to-out; echo to-err >&2'"
	probe e_env "env AB_SIMPLE=hello AB_SPACE='a b' AB_QUOTE='x\"y' AB_DOLLAR='\$HOME' AB_SEMI='a;b' AB_EQ='k=v=w' AB_EMPTY= AB_GLOB='*' AB_UNI='中文' AB_NL='l1
l2' \$DBX enter \"\$N\" -- sh -c 'env | grep ^AB_ | sort'"
	probe e_envnames "\$DBX enter \"\$N\" -- sh -c 'env | cut -d= -f1 | sort -u'"
	probe e_path "PATH=\"\$HOME/.local/bin:/opt/ab/bin:\$PATH\" \$DBX enter \"\$N\" -- sh -c 'echo \$PATH'"
	probe e_xdg "XDG_DATA_DIRS=/opt/ab/share:/usr/share XDG_CONFIG_DIRS=/opt/ab/xdg \$DBX enter \"\$N\" -- sh -c 'echo D=\$XDG_DATA_DIRS; echo C=\$XDG_CONFIG_DIRS; echo R=\$XDG_RUNTIME_DIR'"
	mkdir -p "$HOME/ab dir $L/sub" "/tmp/abtmp$L"
	probe e_wd_space "cd \"\$HOME/ab dir \$L/sub\" && \$DBX enter \"\$N\" -- pwd"
	probe e_wd_tmp "cd /tmp/abtmp\$L && \$DBX enter \"\$N\" -- pwd"
	probe e_wd_etc "cd /etc && \$DBX enter \"\$N\" -- pwd"
	sudo mkdir -p "/opt/ab-hostonly-$L"
	probe e_wd_hostonly "cd /opt/ab-hostonly-\$L && \$DBX enter \"\$N\" -- pwd"
	probe e_nowd "cd /tmp && \$DBX enter --no-workdir \"\$N\" -- pwd"
	probe e_addflags "\$DBX enter --additional-flags '--env AB_X=1 --env AB_Y=two' \"\$N\" -- sh -c 'echo \$AB_X \$AB_Y'"
	probe e_addflags_space "\$DBX enter --additional-flags '--env AB_Z=\"a b\"' \"\$N\" -- sh -c 'echo \"[\$AB_Z]\"'"
	probe e_sudo "\$DBX enter \"\$N\" -- sudo -n id -u"
	probe e_tty "script -qec \"\$DBX enter \$N -- sh -c 'tty >/dev/null && echo has-tty; echo TERM=\\\$TERM; exit 7'\" /dev/null; echo script_rc=\$?"
	probe e_tty_shell_exit "(sleep 3; printf 'false\\n'; sleep 1; printf 'exit\\n'; sleep 2) | script -qec \"\$DBX enter \$N\" /dev/null | tail -3; echo script_rc=\${PIPESTATUS[1]}"
	probe e_name_flag "\$DBX enter --name \"\$N\" -- echo named"
fi

# ---------------------------------------------------------------- signals
if has signals; then
	# SIGTERM / SIGHUP / SIGINT sent only to the distrobox process (timeout(1),
	# systemd stop, a supervisor, a closed terminal), as with an exec wrapper.
	# Afterwards count "sleep 40" processes still alive inside the container.
	count_sleep='for p in /proc/[0-9]*; do tr "\\0" " " < $p/cmdline 2>/dev/null; echo; done | grep -c "^sleep 40" || true'
	kill_sleep='for p in /proc/[0-9]*; do case "$(tr "\\0" " " < $p/cmdline 2>/dev/null)" in "sleep 40 ") kill -9 ${p#/proc/} ;; esac; done'
	export count_sleep
	for sig in TERM HUP INT; do
		probe "s_timeout_$sig" "s=\$(date +%s); timeout -s $sig 5 \$DBX enter \"\$N\" -- sleep 40; rc=\$?; e=\$(date +%s); echo rc=\$rc elapsed=\$((e-s)); sleep 2; echo left=\$(\"\$CM\" exec \"\$N\" sh -c \"\$count_sleep\")"
		"$CM" exec "$N" sh -c "$kill_sleep" > /dev/null 2>&1
		probe "s_dashenter_$sig" "s=\$(date +%s); timeout -s $sig 5 \$DBXE \"\$N\" -- sleep 40; rc=\$?; e=\$(date +%s); echo rc=\$rc elapsed=\$((e-s)); sleep 2; echo left=\$(\"\$CM\" exec \"\$N\" sh -c \"\$count_sleep\")"
		"$CM" exec "$N" sh -c "$kill_sleep" > /dev/null 2>&1
	done
	# SIGTERM to the distrobox pid only (a supervisor / IDE / KillMode=process)
	for sig in TERM HUP; do
		probe "s_kill_$sig" "s=\$(date +%s); \$DBX enter \"\$N\" -- sleep 40 & pid=\$!; sleep 6; kill -$sig \$pid; wait \$pid; rc=\$?; e=\$(date +%s); echo rc=\$rc elapsed=\$((e-s)); sleep 2; echo left=\$(\"\$CM\" exec \"\$N\" sh -c \"\$count_sleep\")"
		"$CM" exec "$N" sh -c "$kill_sleep" > /dev/null 2>&1
		probe "s_kill_dashenter_$sig" "s=\$(date +%s); \$DBXE \"\$N\" -- sleep 40 & pid=\$!; sleep 6; kill -$sig \$pid; wait \$pid; rc=\$?; e=\$(date +%s); echo rc=\$rc elapsed=\$((e-s)); sleep 2; echo left=\$(\"\$CM\" exec \"\$N\" sh -c \"\$count_sleep\")"
		"$CM" exec "$N" sh -c "$kill_sleep" > /dev/null 2>&1
	done
	probe s_timeout_TERM_tty "s=\$(date +%s); timeout -s TERM 5 script -qec \"\$DBX enter \$N -- sleep 40\" /dev/null; rc=\$?; e=\$(date +%s); echo rc=\$rc elapsed=\$((e-s)); sleep 2; echo left=\$(\"\$CM\" exec \"\$N\" sh -c \"\$count_sleep\")"
	"$CM" exec "$N" sh -c "$kill_sleep" > /dev/null 2>&1
fi

# ---------------------------------------------------------------- export
if has export; then
	probe x_bin "\$DBX enter \"\$N\" -- distrobox-export --bin /bin/sh --export-path \"\$HOME/.local/ab-bin-\$L\""
	cp "$HOME/.local/ab-bin-$L/sh" "$OUT/x_bin.wrapper" 2> /dev/null || true
	probe x_bin_run_ok "\"\$HOME/.local/ab-bin-\$L/sh\" -c 'echo exported-ok'"
	probe x_bin_run_rc5 "\"\$HOME/.local/ab-bin-\$L/sh\" -c 'exit 5'"
	probe x_bin_run_args "\"\$HOME/.local/ab-bin-\$L/sh\" -c 'printf \"[%s]\n\" \"\$@\"' _ 'a b' '' 'c\"d'"
	probe x_bin_run_stdin "printf 'in1\nin2\n' | \"\$HOME/.local/ab-bin-\$L/sh\" -c 'wc -l'"
	# the same wrapper and a command substitution right after the box was stopped
	# (first use after a reboot): the box is started on the way
	"$DBX" stop --yes "$N" > /dev/null 2>&1
	probe x_bin_after_stop "\"\$HOME/.local/ab-bin-\$L/sh\" -c 'echo out; exit 3'"
	"$DBX" stop --yes "$N" > /dev/null 2>&1
	probe e_subst_after_stop "v=\$(\$DBX enter \"\$N\" -- echo hello); echo \"[\$v]\""
	probe x_bin_delete "\$DBX enter \"\$N\" -- distrobox-export --bin /bin/sh --export-path \"\$HOME/.local/ab-bin-\$L\" --delete; ls \"\$HOME/.local/ab-bin-\$L\""
	probe g_entry "\$DBX generate-entry \"\$N\"; cat \"\$HOME/.local/share/applications/\$N.desktop\""
	probe g_entry_delete "\$DBX generate-entry --delete \"\$N\"; ls \"\$HOME/.local/share/applications/\$N.desktop\""
fi

# ---------------------------------------------------------------- list / stop
if has list; then
	probe l_list "\$DBX list --no-color | grep -E \"NAME|\$N\""
	probe st_stop "\$DBX stop --yes \"\$N\"; \"\$CM\" inspect -f '{{.State.Status}}' \"\$N\""
	probe l_list_stopped "\$DBX list --no-color | grep -E \"NAME|\$N\""
	probe st_reenter "\$DBX enter \"\$N\" -- echo back"
	probe st_stop_missing "\$DBX stop --yes ab-no-such-box-\$L"
	probe e_missing "printf 'n\\n' | DBX_NON_INTERACTIVE=0 \$DBX enter ab-no-such-box-\$L -- true; echo rc=\$?; \"\$CM\" ps -a --format '{{.Names}}' | grep -c ab-no-such-box || true"
	probe rm_missing "\$DBX rm --force ab-no-such-box-\$L"
fi

# ---------------------------------------------------------------- variants
variant()
{ # variant <tag> <create flags> <check snippet>
	local tag="$1" flags="$2" check="$3"
	export VN="${N}-${tag}"
	probe "v_${tag}_create" "\$DBX create --yes --no-entry --image \"\$IMG\" --name \"\$VN\" $flags"
	inspect "$VN" "v_${tag}_create"
	probe "v_${tag}_check" "\$DBX enter \"\$VN\" -- sh -c '$check'"
	probe "v_${tag}_rm" "\$DBX rm --force \"\$VN\" $4; \"\$CM\" ps -a --format '{{.Names}}' | grep -c -- \"\$VN\$\" || true"
}
if has variants; then
	sudo mkdir -p /opt/abvol && echo volfile | sudo tee /opt/abvol/f > /dev/null
	variant home "--home \"\$HOME/abhome-\$L\"" 'echo HOME=$HOME; pwd; ls -A ~ | sort | head -20' "--rm-home"
	echo "after rm --rm-home: $(ls -d "$HOME/abhome-$L" 2>&1)" > "$OUT/v_home_rmhome.out"
	variant hooks "--pre-init-hooks 'echo pre > /etc/ab-pre' --init-hooks 'echo h1 > /etc/ab-h1; echo \"q u o t e\" > /etc/ab-h2 && echo h3 > /etc/ab-h3'" 'cat /etc/ab-pre /etc/ab-h1 /etc/ab-h2 /etc/ab-h3' ""
	variant pkgs "--additional-packages 'tree git'" 'command -v tree git' ""
	variant volume "--volume /opt/abvol:/abvol:ro" 'cat /abvol/f; touch /abvol/x 2>&1 | head -1' ""
	variant hostname "--hostname ab-host" 'hostname; cat /etc/hostname' ""
	variant unshare "--unshare-netns --unshare-ipc --unshare-process" 'ls /proc | grep -c "^[0-9]" ; grep -c : /proc/net/dev; ipcs -m 2>/dev/null | head -3; hostname' ""
	variant cflags "--additional-flags '--env AB_C=1 --label ab.lbl=yes'" 'echo AB_C=$AB_C' ""
	variant init "--init --additional-packages systemd" 'ps -p 1 -o comm=; (systemctl is-system-running --wait 2>&1 || true) | tail -1' ""
fi

# ---------------------------------------------------------------- dry-run
if has dryrun; then
	probe d_create_plain "\$DBX create --dry-run --image \"\$IMG\" --name \"\$N-dry\""
	probe d_create_flags "\$DBX create --dry-run --image \"\$IMG\" --name \"\$N-dry\" --home /tmp/h --volume /opt/abvol:/abvol:ro --hostname hh --unshare-netns --additional-flags '--env A=1' --init-hooks 'echo a; echo b' --pre-init-hooks 'echo p' --additional-packages 'tree git'"
	probe d_enter "cd /tmp && \$DBX enter --dry-run \"\$N\" -- echo hi"
fi

# ---------------------------------------------------------------- assemble
if has assemble; then
	export AN="${N}-asm"
	cat > "$OUT/assemble.ini" <<EOF
[$AN]
image=$IMG
pull=false
additional_packages="tree"
additional_packages="git"
init_hooks="echo a1 > /etc/ab-a1"
init_hooks="echo a2 > /etc/ab-a2"
pre_init_hooks="echo ap > /etc/ab-ap"
volume="/opt/abvol:/abvol:ro"
start_now=true
exported_bins="/bin/sh"
exported_bins_path="$HOME/.local/ab-asm-bin-$L"
entry=false
EOF
	probe a_dry "\$DBX assemble create --file \"\$OUT/assemble.ini\" --dry-run"
	probe a_create "\$DBX assemble create --file \"\$OUT/assemble.ini\""
	inspect "$AN" a_create
	probe a_check "\$DBX enter \"\$AN\" -- sh -c 'cat /etc/ab-a1 /etc/ab-a2 /etc/ab-ap /abvol/f; command -v tree git'; ls \"\$HOME/.local/ab-asm-bin-\$L\""
	probe a_rm "\$DBX assemble rm --file \"\$OUT/assemble.ini\"; \"\$CM\" ps -a --format '{{.Names}}' | grep -c -- \"\$AN\$\" || true"
fi

# ---------------------------------------------------------------- ephemeral
if has ephemeral; then
	probe eph_rc3 "b=\$(\"\$CM\" ps -a -q | wc -l); \$DBX ephemeral --image \"\$IMG\" -- sh -c 'echo eph; exit 3'; rc=\$?; a=\$(\"\$CM\" ps -a -q | wc -l); echo rc=\$rc leftover=\$((a-b))"
fi

# ---------------------------------------------------------------- rootful
if has root; then
	export RN="${N}-root"
	probe r_create "\$DBX create --root --yes --no-entry --image \"\$IMG\" --name \"\$RN\""
	probe r_enter "\$DBX enter --root \"\$RN\" -- sh -c 'id -un; echo HOME=\$HOME'"
	probe r_rc "\$DBX enter --root \"\$RN\" -- sh -c 'exit 9'"
	probe r_list "\$DBX list --root --no-color | grep -E \"NAME|\$RN\""
	probe r_rm "\$DBX rm --root --force \"\$RN\""
fi

if has basic; then
	probe rm_base "\$DBX rm --force \"\$N\"; \"\$CM\" ps -a --format '{{.Names}}' | grep -c -- \"\$N\$\" || true"
fi
