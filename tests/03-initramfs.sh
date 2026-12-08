#!/usr/bin/env bash
# Build real initramfs images with the hook and assert on their contents.
#
# By default the hook files are taken straight from the working tree via
# mkinitcpio's -D flag, so this needs nothing installed and is fast to iterate
# on. Pass --installed to test /usr/lib/initcpio/{install,hooks}/tailscale as
# laid down by the built package instead.
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/fixtures.sh"

USE_INSTALLED=0
[[ ${1:-} == --installed ]] && USE_INSTALLED=1

need_root
need_cmd mkinitcpio lsinitcpio depmod openssl objcopy chroot script

# The install hook copies tailscaled into every image it builds.
need_cmd tailscaled

WORK=$(mktemp -d)
BUILD_N=0

# Simulating "tailscaled is not installed" cannot be done with a PATH shim:
# mkinitcpio hard-resets PATH to /usr/bin:/bin at startup (mkinitcpio:39), so
# add_binary always finds the real binary. Moving /usr/bin/tailscaled itself
# aside is the only thing that works, which is safe here because fixtures_init
# already refuses to run outside a container.
TAILSCALED_SHIMMED=0

shim_tailscaled() {
	mv /usr/bin/tailscaled /usr/bin/tailscaled.hidden || die 'could not move tailscaled aside'
	TAILSCALED_SHIMMED=1
}

unshim_tailscaled() {
	((TAILSCALED_SHIMMED)) || return 0
	mv /usr/bin/tailscaled.hidden /usr/bin/tailscaled
	TAILSCALED_SHIMMED=0
}

# fixtures_init installs its own EXIT trap; chain ours so both run.
cleanup_all() {
	local rc=$?
	unshim_tailscaled
	rm -rf "$WORK"
	fixtures_cleanup
	return $rc
}

fixtures_init
trap cleanup_all EXIT

# --- kernel ---------------------------------------------------------------
# The container's `uname -r` is the runner's kernel, for which no module tree
# exists, so take the version from whichever tree a kernel package installed.
KVER=''
for d in /usr/lib/modules/*/; do
	[[ -f ${d}pkgbase ]] && KVER=$(basename "$d")
done
[[ -n $KVER ]] || die 'no kernel module tree found; install the linux package'
[[ -f /usr/lib/modules/$KVER/modules.dep ]] || depmod -a "$KVER" ||
	die "depmod failed for $KVER"
info "building against kernel $KVER"

# --- where mkinitcpio looks for the hook ----------------------------------
MKI_HOOKDIR_ARGS=()
if ((USE_INSTALLED)); then
	[[ -f /usr/lib/initcpio/install/tailscale ]] ||
		die '--installed given but /usr/lib/initcpio/install/tailscale is missing'
	info 'testing the installed hook'
else
	HOOKDIR="$WORK/hookdir"
	install -d "$HOOKDIR/install" "$HOOKDIR/hooks"
	install -m644 "$REPO_ROOT/initcpio-install-tailscale" "$HOOKDIR/install/tailscale"
	install -m644 "$REPO_ROOT/initcpio-hooks-tailscale" "$HOOKDIR/hooks/tailscale"
	# -D replaces the entire search path rather than prepending to it, so the
	# stock directory has to be named explicitly or `base`/`systemd` disappear.
	MKI_HOOKDIR_ARGS=(-D "$HOOKDIR" -D /usr/lib/initcpio)
	info 'testing the hook files from the working tree'
fi

# --- helpers --------------------------------------------------------------

# build_image <hooks> -> sets IMG, LOG, LIST, ROOT; returns mkinitcpio's status
build_image() {
	local hooks=$1 conf
	BUILD_N=$((BUILD_N + 1))
	conf="$WORK/mkinitcpio.$BUILD_N.conf"
	IMG="$WORK/image.$BUILD_N.img"
	LOG="$WORK/build.$BUILD_N.log"
	ROOT="$WORK/root.$BUILD_N"

	# COMPRESSION=cat keeps everything in a single cpio. Compressed images get
	# their *.zst kernel modules moved into a separate early cpio, which
	# duplicates directory entries and makes exact-match assertions ambiguous.
	cat >"$conf" <<-EOF
		MODULES=()
		BINARIES=()
		FILES=()
		HOOKS=($hooks)
		COMPRESSION="cat"
	EOF

	# -n disables colour so the negative tests can grep the log reliably.
	mkinitcpio -n "${MKI_HOOKDIR_ARGS[@]}" -c "$conf" -k "$KVER" -g "$IMG" \
		>"$LOG" 2>&1
}

# snapshot — list and extract the image just built
snapshot() {
	LIST="$WORK/list.$BUILD_N"
	lsinitcpio -l "$IMG" >"$LIST" || die 'lsinitcpio -l failed'
	install -d "$ROOT"
	(cd "$ROOT" && lsinitcpio -x "$IMG" >/dev/null) || die 'lsinitcpio -x failed'
}

in_list() { grep -qxF -- "$1" "$LIST"; }

# in_image [--tty] [--user <uid>] <cmd...> — run a command chrooted into the
# extracted image, with the image's own busybox as the shell. --tty puts it
# behind a pseudo-terminal, which is what an ssh login has and a pipe has not.
# Prints everything the command wrote and returns its status.
in_image() {
	local tty=0 spec=0:0 cmd
	while :; do
		case $1 in
		--tty) tty=1 ;;
		--user) spec=$2:$2 && shift ;;
		*) break ;;
		esac
		shift
	done
	if ((tty)); then
		printf -v cmd '%q ' chroot --userspec="$spec" "$ROOT" "$@"
		script -qec "$cmd" /dev/null </dev/null
	else
		chroot --userspec="$spec" "$ROOT" "$@" </dev/null
	fi
}

# unlock_says <label> <want-status> <regex> <in_image args...>
unlock_says() {
	local label=$1 want=$2 re=$3 out rc
	shift 3
	out=$(in_image "$@" 2>&1)
	rc=$?
	if [[ $rc == "$want" ]] && grep -Eq -- "$re" <<<"$out"; then
		pass "$label"
	else
		fail "$label" "$(printf 'want status %s and /%s/, got status %s:\n%s' \
			"$want" "$re" "$rc" "$out")"
	fi
}

# Shared expectations for the unlock command and the profile that offers it.
assert_unlock_files() {
	local label=$1
	img_has "$ROOT" usr/bin/unlock
	check "$label: unlock is executable" test -x "$ROOT/usr/bin/unlock"
	img_grep "$ROOT" etc/profile '^\[ -t 0 \] && /usr/bin/unlock --login$'
	if bb=$(initcpio_busybox); then
		check "$label: unlock parses under busybox ash" "$bb" ash -n "$ROOT/usr/bin/unlock"
		check "$label: the profile parses under busybox ash" "$bb" ash -n "$ROOT/etc/profile"
	fi
}

# stub_in_image <relpath> <name> — a stand-in program that only reports how it
# was called, for the things the unlock command hands the terminal to.
stub_in_image() {
	# shellcheck disable=SC2016 # $* belongs to the stub, not to this script
	printf '#!/bin/sh\necho "%s $*"\n' "$2" >"$ROOT/$1"
	chmod 755 "$ROOT/$1"
}

# What a sealed build promises: the node key and every host key arrive as
# their sealed copies, byte for byte and root-only, and not one byte of the
# plain files is anywhere in the image -- searched for by content, not by
# path, so a copy under any name fails too.
assert_sealed() {
	local label=$1 f rel name
	img_lacks "$ROOT" var/lib/tailscale/tailscaled.state
	img_lacks "$ROOT" var/lib/tailscale/ssh
	for f in "$FIXTURE_SRC/tailscaled.state.enc" "$FIXTURE_SRC"/ssh/ssh_host_*_key.enc; do
		[[ -e $f ]] || continue
		rel=${f#"$FIXTURE_SRC"/}
		name=${rel##*/}
		name=${name%.enc}
		[[ $name == tailscaled.state ]] || name=tailscaled.$name
		img_same "$ROOT" "etc/credstore.encrypted/$name" "$f"
		check "$label: sealed $name is mode 600 in the image" \
			test "$(stat -c %a "$ROOT/etc/credstore.encrypted/$name" 2>/dev/null)" = 600
	done
	check_fails "$label: the plain node key is nowhere in the image" \
		grep -rqF -- "$(cat "$FIXTURE_SRC/tailscaled.state")" "$ROOT"
	if [[ -d $FIXTURE_SRC/ssh ]]; then
		check_fails "$label: no private key is anywhere in the image" \
			grep -rqF -- '-----BEGIN PRIVATE KEY-----' "$ROOT"
	fi
	# The TPM driver has to be there to unseal with: as a module, or built
	# into the kernel, as Arch's own tpm_tis and tpm_crb are.
	if grep -qE '/drivers/char/tpm/tpm_(tis|crb)\.ko' "/usr/lib/modules/$KVER/modules.builtin"; then
		pass "$label: the TPM driver is built into this kernel"
	else
		img_has_glob "$ROOT" "usr/lib/modules/$KVER/kernel/drivers/char/tpm/*" \
			"$label: TPM driver modules in the image"
	fi
}

# Shared expectations for every successful build. The optional second
# argument holds space-separated opt-ins the build enabled: 'tun' for a
# TUN="..." build, which must carry the module, 'cli' for a CLI="yes" build,
# which must carry the tailscale CLI; defaults must carry neither.
assert_common() {
	local label=$1 opts=" ${2:-} "

	# A runtime hook whose shebang names an interpreter the image does not ship
	# makes mkinitcpio warn on every rebuild the user runs. Cheap to keep quiet,
	# and the warning is exactly the kind of noise that trains people to ignore
	# mkinitcpio's output.
	check_fails "$label: the build logs no missing-interpreter warning" \
		grep -q 'Possibly missing' "$LOG"
	check "$label: tailscaled binary" in_list usr/bin/tailscaled
	check "$label: getent" in_list usr/bin/getent
	# The CLI is a debugging opt-in (CLI="yes" in default.env); nothing in the
	# boot path executes it, and by default its 22MB stays out of the image.
	if [[ $opts == *' cli '* ]]; then
		check "$label: tailscale CLI present for the opt-in" in_list usr/bin/tailscale
	else
		check_fails "$label: no tailscale CLI in the image" in_list usr/bin/tailscale
	fi
	# tailscaled runs with userspace networking by default, so not even the
	# tun module belongs in the image -- unless default.env opts into a kernel
	# device, and then it must be there. The netfilter userland and modules
	# are always absent since the node registers with --netfilter-mode=off.
	if [[ $opts == *' tun '* ]]; then
		img_has_glob "$ROOT" "usr/lib/modules/$KVER/kernel/drivers/net/tun.ko*" \
			"$label: tun module present for the kernel TUN opt-in"
	else
		check_fails "$label: no tun module in the image" \
			bash -c "compgen -G '$ROOT/usr/lib/modules/$KVER/kernel/drivers/net/tun.ko*'"
	fi
	check_fails "$label: no iptables in the image" in_list usr/bin/iptables
	check_fails "$label: no xtables plugins in the image" test -d "$ROOT/usr/lib/xtables"
	local nf
	nf=$(grep -cE 'kernel/net/netfilter/.*\.ko' "$LIST")
	if ((nf == 0)); then
		pass "$label: no netfilter modules in the image"
	else
		fail "$label: no netfilter modules in the image" "$nf present"
	fi

	# The configuration copied off the host must arrive intact at the paths the
	# runtime hook and tailscaled read.
	img_same "$ROOT" etc/default/tailscaled "$FIXTURE_SRC/default.env"
	if [[ $opts == *' sealed '* ]]; then
		assert_sealed "$label"
	else
		img_same "$ROOT" var/lib/tailscale/tailscaled.state "$FIXTURE_SRC/tailscaled.state"
		# The node key, in an image whose Tailscale SSH may admit unprivileged
		# logins. Nothing but root has any business reading it.
		check "$label: the node key is mode 600 in the image" \
			test "$(stat -c %a "$ROOT/var/lib/tailscale/tailscaled.state" 2>/dev/null)" = 600
		img_lacks "$ROOT" etc/credstore.encrypted
	fi

	# Both the runtime hook and Arch's tailscaled.service invoke
	# /usr/sbin/tailscaled. mkinitcpio creates usr/sbin as a *relative* symlink
	# to bin, so this resolves inside the extracted image rather than leaking
	# out to the host.
	img_symlink "$ROOT" usr/sbin bin
	check "$label: /usr/sbin/tailscaled resolves in-image" test -x "$ROOT/usr/sbin/tailscaled"
}

# --- variant A: systemd ---------------------------------------------------
group 'variant A: systemd initramfs'
fixtures_write
if build_image 'base systemd tailscale'; then
	pass 'A: mkinitcpio builds'
	snapshot
	assert_common A

	img_has "$ROOT" usr/lib/systemd/system/tailscaled.service
	img_has "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf '^DefaultDependencies=no$'
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf '^After=network-online\.target$'
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf '^Wants=network-online\.target$'
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf \
		'^ExecStart=.* --tun=userspace-networking '
	# The fixture's PORT="41641", baked in at build time.
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf \
		'^ExecStart=.* --port=41641 '
	# An absolute symlink target, so compare the link text -- following it would
	# resolve against the host and pass even with the unit missing.
	img_symlink "$ROOT" etc/systemd/system/sysinit.target.wants/tailscaled.service \
		/usr/lib/systemd/system/tailscaled.service

	img_lacks "$ROOT" hooks/tailscale
	img_lacks "$ROOT" var/lib/tailscale/ssh

	# The hook writes a user database only where nothing else has. mkinitcpio's
	# systemd hook writes a much richer /etc/group than the single root line the
	# busybox branch falls back to, so a surviving 'wheel' is what proves the
	# fallback kept its hands off.
	img_grep "$ROOT" etc/group '^wheel:'

	# unlock, run inside the image itself. A stand-in /run plays the state a
	# booted systemd initramfs would show it, and a stub plays the password
	# agent, which only sd-encrypt brings into the image.
	assert_unlock_files A
	install -d "$ROOT/run/systemd/system" "$ROOT/run/systemd/ask-password"
	unlock_says 'A: a login with nothing pending is only told about unlock' \
		0 "^Run 'unlock'" --tty /usr/bin/unlock --login
	: >"$ROOT/run/systemd/ask-password/ask.test"
	unlock_says 'A: unlock without a terminal says to use ssh -t' \
		1 "ssh -t" /usr/bin/unlock
	unlock_says 'A: an unprivileged login is only told about unlock' \
		0 "^Run 'unlock'" --tty --user 1042 /usr/bin/unlock --login
	unlock_says 'A: unlock refuses an unprivileged user' \
		1 'only root' --tty --user 1042 /usr/bin/unlock
	unlock_says 'A: without sd-encrypt unlock says what is missing' \
		1 'is sd-encrypt in HOOKS' --tty /usr/bin/unlock
	stub_in_image usr/bin/systemd-tty-ask-password-agent agent
	unlock_says 'A: unlock hands the terminal to the password agent' \
		0 '^agent --watch' --tty /usr/bin/unlock
	unlock_says 'A: a root login with a prompt pending goes straight to it' \
		0 '^agent --watch' --tty /bin/sh -l -c true
	rm "$ROOT/run/systemd/ask-password/ask.test"
	unlock_says 'A: a root login with nothing pending gets a shell' \
		0 "^Run 'unlock'" --tty /bin/sh -l -c true
	check 'A: a login without a terminal is left alone' \
		test -z "$(in_image /bin/sh -l -c true 2>&1)"
else
	fail 'A: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

# --- variant B: busybox ---------------------------------------------------
group 'variant B: busybox initramfs'
fixtures_write
if build_image 'base udev tailscale'; then
	pass 'B: mkinitcpio builds'
	snapshot
	assert_common B

	img_has "$ROOT" hooks/tailscale
	check 'B: runscript is executable' test -x "$ROOT/hooks/tailscale"
	img_grep "$ROOT" hooks/tailscale '^run_hook\(\)'
	img_grep "$ROOT" hooks/tailscale '^run_cleanuphook\(\)'
	# mkinitcpio records which hooks /init should call; a runscript that is
	# present but unregistered would never run.
	img_grep "$ROOT" config '^HOOKS=.*\btailscale\b'
	img_grep "$ROOT" config '^CLEANUPHOOKS=.*\btailscale\b'
	if bb=$(initcpio_busybox); then
		check 'B: runscript parses under busybox ash' "$bb" ash -n "$ROOT/hooks/tailscale"
	fi

	img_lacks "$ROOT" usr/lib/systemd/system/tailscaled.service
	img_lacks "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf

	# No stock busybox-side hook writes a user database, so the hook supplies
	# one: tailscaled resolves the SSH login through it, and so does any dropbear
	# or tinyssh running alongside. The shell has to be one the image actually
	# contains, which is what makes /bin/sh the only sane choice here.
	img_grep "$ROOT" etc/passwd '^root:x:0:0:root:/root:/bin/sh$'
	img_grep "$ROOT" etc/group '^root:x:0:$'
	img_has "$ROOT" etc/shadow
	img_grep "$ROOT" etc/nsswitch.conf '^passwd: files$'
	check 'B: the root shell exists in the image' test -x "$ROOT/bin/sh"
	check 'B: /etc/shadow is not world readable' \
		test "$(stat -c %a "$ROOT/etc/shadow" 2>/dev/null)" = 400

	# The busybox side of unlock: the stock 'encrypt' hook asks on the console
	# alone, so without encryptssh's cryptsetup_shell there is nothing to hand
	# the terminal to, and unlock has to say so rather than hang.
	assert_unlock_files B
	unlock_says 'B: a login is told about unlock' \
		0 "^Run 'unlock'" --tty /usr/bin/unlock --login
	unlock_says 'B: unlock without encryptssh points at it' \
		1 'encryptssh' --tty /usr/bin/unlock
	stub_in_image usr/bin/cryptsetup_shell cryptsetup_shell
	unlock_says "B: unlock hands over to encryptssh's cryptsetup_shell" \
		0 '^cryptsetup_shell' --tty /usr/bin/unlock
else
	fail 'B: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

# --- variant C: systemd with Tailscale SSH host keys ----------------------
group 'variant C: systemd initramfs with ssh host keys'
fixtures_write --ssh
if build_image 'base systemd tailscale'; then
	pass 'C: mkinitcpio builds'
	snapshot
	assert_common C

	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_ecdsa_key
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_rsa_key
	img_same "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key \
		"$FIXTURE_SRC/ssh/ssh_host_ed25519_key"
	# add_file preserves mode, so a host key must not become world-readable on
	# its way into the image.
	if [[ -f $ROOT/var/lib/tailscale/ssh/ssh_host_ed25519_key ]]; then
		check 'C: private host key stays mode 600' \
			test "$(stat -c %a "$ROOT/var/lib/tailscale/ssh/ssh_host_ed25519_key")" = 600
	fi
else
	fail 'C: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

# --- variant D: busybox with Tailscale SSH host keys ----------------------
# The host keys are copied by the part of build() that runs before the init
# system is branched on, so they have to arrive in a busybox image too.
group 'variant D: busybox initramfs with ssh host keys'
fixtures_write --ssh
if build_image 'base udev tailscale'; then
	pass 'D: mkinitcpio builds'
	snapshot
	assert_common D

	img_has "$ROOT" hooks/tailscale
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_ecdsa_key
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_rsa_key
	img_same "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key \
		"$FIXTURE_SRC/ssh/ssh_host_ed25519_key"
	if [[ -f $ROOT/var/lib/tailscale/ssh/ssh_host_ed25519_key ]]; then
		check 'D: private host key stays mode 600' \
			test "$(stat -c %a "$ROOT/var/lib/tailscale/ssh/ssh_host_ed25519_key")" = 600
	fi

	# The keys are useless without someone to log in as, so the user database
	# from the busybox branch has to be here too. tests/04-boot.sh proves the
	# combination end to end by opening a session against a real control server.
	img_grep "$ROOT" etc/passwd '^root:x:0:0:root:/root:/bin/sh$'
else
	fail 'D: mkinitcpio builds' "$(tail -30 "$LOG")"
fi

# ... and none of that may depend on this test's minimal HOOKS line. Rechecked
# against the stock default list, minus autodetect and microcode -- both inspect
# the build host, which a container cannot stand in for.
if build_image 'base udev modconf kms keyboard keymap consolefont block filesystems fsck tailscale'; then
	pass 'D: mkinitcpio builds with the stock default hooks'
	snapshot
	img_has "$ROOT" hooks/tailscale
	img_grep "$ROOT" etc/passwd '^root:x:0:0:root:/root:/bin/sh$'
else
	fail 'D: mkinitcpio builds with the stock default hooks' "$(tail -30 "$LOG")"
fi
endgroup

# --- variant D2: the kernel TUN opt-in ------------------------------------
# TUN= in default.env (setup-initcpio-tailscale --tun) must put the module
# back and reach the daemon's command line on both branches.
group 'variant D2: kernel TUN opt-in'
fixtures_write
printf 'TUN="tailscale0"\n' >>"$FIXTURE_SRC/default.env"
printf 'TUN="tailscale0"\n' >>"$TS_SETUPDIR/default.env"
if build_image 'base systemd tailscale'; then
	pass 'D2: systemd build with TUN=tailscale0'
	snapshot
	assert_common D2 tun
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf \
		'^ExecStart=.* --tun=tailscale0 '
else
	fail 'D2: systemd build with TUN=tailscale0' "$(tail -30 "$LOG")"
fi
if build_image 'base udev tailscale'; then
	pass 'D2: busybox build with TUN=tailscale0'
	snapshot
	assert_common D2-bb tun
else
	fail 'D2: busybox build with TUN=tailscale0' "$(tail -30 "$LOG")"
fi
endgroup

# PORT left empty, or commented out as here, lets tailscaled choose its port.
# The daemon refuses an empty --port=, so the flag has to disappear on both
# branches rather than be passed blank; the boot test proves the result runs.
group 'variant D4: PORT left empty'
fixtures_write
printf '#PORT="41641"\nTUN="tailscale0"\nFLAGS=""\n' >"$TS_SETUPDIR/default.env"
if build_image 'base systemd tailscale'; then
	pass 'D4: systemd build with PORT commented out'
	snapshot
	check_fails 'D4: the systemd unit passes no --port' \
		grep -q -- '--port' "$ROOT/etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf"
	# shellcheck disable=SC2016 # a literal $FLAGS, which systemd expands
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf \
		'^ExecStart=.* --tun=tailscale0 \$FLAGS$'
else
	fail 'D4: systemd build with PORT commented out' "$(tail -30 "$LOG")"
fi
if build_image 'base udev tailscale'; then
	pass 'D4: busybox build with PORT commented out'
else
	fail 'D4: busybox build with PORT commented out' "$(tail -30 "$LOG")"
fi
endgroup

# add_systemd_unit copies the host's tailscaled drop-ins into the image, and
# `systemctl edit tailscaled` names one override.conf. Had the hook's drop-in
# the same name, mkinitcpio's add_file would cmp the piped text against the
# host's copy before installing it, drain the pipe, and leave an empty file:
# tailscaled then waits for sysinit.target, which waits for the unlock.
group 'variant D5: a host drop-in named override.conf'
fixtures_write
HOST_DROPIN=/etc/systemd/system/tailscaled.service.d/override.conf
[[ -e $HOST_DROPIN ]] && mv "$HOST_DROPIN" "$WORK/host-override.conf"
install -Dm644 /dev/stdin "$HOST_DROPIN" <<<$'[Service]\nEnvironment=TS_DEBUG_FIREWALL_MODE=nftables'
if build_image 'base systemd tailscale'; then
	pass 'D5: systemd build with a host override.conf'
	snapshot
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf '^DefaultDependencies=no$'
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/override.conf '^Environment=TS_DEBUG_FIREWALL_MODE=nftables$'
else
	fail 'D5: systemd build with a host override.conf' "$(tail -30 "$LOG")"
fi
rm -f "$HOST_DROPIN"
[[ -e $WORK/host-override.conf ]] && mv "$WORK/host-override.conf" "$HOST_DROPIN"
endgroup
# --- variant D3: the CLI opt-in ---------------------------------------------
group 'variant D3: CLI="yes" puts the tailscale CLI back'
fixtures_write
printf 'CLI="yes"\n' >>"$FIXTURE_SRC/default.env"
printf 'CLI="yes"\n' >>"$TS_SETUPDIR/default.env"
if build_image 'base systemd tailscale'; then
	pass 'D3: systemd build with CLI=yes'
	snapshot
	assert_common D3 cli
else
	fail 'D3: systemd build with CLI=yes' "$(tail -30 "$LOG")"
fi
endgroup

# --- variants S: keys sealed to the TPM -------------------------------------
# SEAL= in default.env switches the hook to the sealed copies: the image must
# carry those and nothing of the plain files, on both branches, and a systemd
# image must hand them to tailscaled through LoadCredentialEncrypted=.
group 'variant S1: sealed keys on a systemd initramfs'
fixtures_write --ssh
fixtures_seal
if build_image 'base systemd tailscale'; then
	pass 'S1: mkinitcpio builds'
	snapshot
	assert_common S1 sealed
	SEAL_DROPIN=etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale-seal.conf
	img_grep "$ROOT" "$SEAL_DROPIN" '^Wants=dev-tpmrm0\.device$'
	img_grep "$ROOT" "$SEAL_DROPIN" '^After=dev-tpmrm0\.device$'
	img_grep "$ROOT" "$SEAL_DROPIN" \
		'^LoadCredentialEncrypted=tailscaled\.state:/etc/credstore\.encrypted/tailscaled\.state$'
	for t in ed25519 ecdsa rsa; do
		img_grep "$ROOT" "$SEAL_DROPIN" \
			"^LoadCredentialEncrypted=tailscaled\.ssh_host_${t}_key:/etc/credstore\.encrypted/tailscaled\.ssh_host_${t}_key$"
		img_grep "$ROOT" usr/lib/mkinitcpio-tailscale/unseal.conf \
			"^f\^ /var/lib/tailscale/ssh/ssh_host_${t}_key 0600 root root - tailscaled\.ssh_host_${t}_key$"
	done
	img_grep "$ROOT" "$SEAL_DROPIN" \
		'^ExecStartPre=/usr/bin/systemd-tmpfiles --create /usr/lib/mkinitcpio-tailscale/unseal\.conf$'
	img_grep "$ROOT" usr/lib/mkinitcpio-tailscale/unseal.conf \
		'^f\^ /var/lib/tailscale/tailscaled\.state 0600 root root - tailscaled\.state$'
	check 'S1: systemd-tmpfiles is in the image' in_list usr/bin/systemd-tmpfiles
	# The unsealing itself is systemd's job here, so the CLI stays out.
	check_fails 'S1: no systemd-creds in a systemd image' in_list usr/bin/systemd-creds
	# The unit's own drop-in is untouched by sealing.
	img_grep "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale.conf \
		'^ExecStart=/usr/sbin/tailscaled --state=/var/lib/tailscale/tailscaled\.state '
else
	fail 'S1: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

group 'variant S2: sealed keys on a busybox initramfs'
fixtures_write --ssh
fixtures_seal
if build_image 'base udev tailscale'; then
	pass 'S2: mkinitcpio builds'
	snapshot
	assert_common S2 sealed
	img_lacks "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale-seal.conf
	check 'S2: systemd-creds is in the image' in_list usr/bin/systemd-creds
	# dlopen()ed by systemd-creds, so add_binary never saw them.
	check 'S2: libtss2-esys is in the image' in_list usr/lib/libtss2-esys.so.0
	check 'S2: libtss2-tcti-device is in the image' in_list usr/lib/libtss2-tcti-device.so.0
	# systemd-creds loads libcrypto at run time as well. Nothing names it: it
	# rides in as a dependency of libtss2-esys, and this is what notices if a
	# release of either stops making that true.
	img_has_glob "$ROOT" 'usr/lib/libcrypto.so.*' 'S2: libcrypto is in the image'
	img_grep "$ROOT" hooks/tailscale '^_tailscale_unseal\(\)'
else
	fail 'S2: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

# Without SEAL=, sealed copies left in place are not this image's business:
# it is built exactly as before, and none of them leak in under ssh/.
group 'variant S3: sealed copies present but SEAL= unset'
fixtures_write --ssh
fixtures_seal
sed -i 's/^SEAL=.*/SEAL=""/' "$FIXTURE_SRC/default.env" "$TS_SETUPDIR/default.env"
if build_image 'base systemd tailscale'; then
	pass 'S3: mkinitcpio builds'
	snapshot
	assert_common S3
	img_has "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key
	img_lacks "$ROOT" var/lib/tailscale/ssh/ssh_host_ed25519_key.enc
	img_lacks "$ROOT" etc/systemd/system/tailscaled.service.d/mkinitcpio-tailscale-seal.conf
else
	fail 'S3: mkinitcpio builds' "$(tail -30 "$LOG")"
fi
endgroup

# --- variants E-G: the guard clauses --------------------------------------
#
# mkinitcpio's run_build_hook deliberately discards build()'s return value
# ("Hooks can do their own error catching"), and only failures inside add_*
# functions bump the internal _builderrors counter. A guard clause that just
# calls error() and returns 1 therefore prints a message while mkinitcpio still
# exits 0 and writes an image -- which is why the hook bumps _builderrors
# itself. These tests are what hold that behaviour in place.
group 'variants E-G: guard clauses reject bad configuration'

# assert_guard <label> <error regex> — the build must be refused outright
assert_guard() {
	local label=$1 re=$2 rc=0
	build_image 'base systemd tailscale' || rc=$?

	check "$label: the hook reports the problem" grep -qE "$re" "$LOG"

	if ((rc != 0)); then
		pass "$label: mkinitcpio exits non-zero"
	else
		fail "$label: mkinitcpio exits non-zero" \
			'the hook reported the problem but the build was allowed to succeed'
	fi

	# Nothing half-configured should be left behind either way.
	if [[ -f $IMG ]]; then
		snapshot
		img_lacks "$ROOT" etc/default/tailscaled
		img_lacks "$ROOT" var/lib/tailscale/tailscaled.state
		img_lacks "$ROOT" usr/bin/tailscaled
	else
		pass "$label: no image was written"
	fi
}

fixtures_write
: >"$TS_SETUPDIR/tailscaled.state"
assert_guard 'E: empty tailscaled.state' 'setup-initcpio-tailscale'

fixtures_write
rm -f "$TS_SETUPDIR/default.env"
assert_guard 'F: missing default.env' 'default\.env'

# Sealed mode never falls back to the plain files: without a sealed node key
# there is nothing to build, and a plain file newer than its sealed copy means
# the sealed one belongs to a node that was since registered again.
fixtures_write --ssh
fixtures_seal
rm -f "$TS_SETUPDIR/tailscaled.state.enc"
assert_guard 'E2: SEAL= without a sealed node key' 'setup-initcpio-tailscale --seal'
fixtures_write --ssh
fixtures_seal
touch -d '+1 minute' "$TS_SETUPDIR/tailscaled.state"
assert_guard 'E3: a node key changed after sealing' 'changed after it was sealed'
fixtures_write --ssh
fixtures_seal
rm -f "$TS_SETUPDIR/ssh/ssh_host_rsa_key.enc"
assert_guard 'E4: a host key that was never sealed' 'ssh_host_rsa_key has no sealed copy'

# A PORT tailscaled would refuse stops the build, not the boot.
fixtures_write
printf 'PORT="41641x"\nFLAGS=""\n' >"$TS_SETUPDIR/default.env"
assert_guard 'F2: a PORT that is not a number' 'PORT="41641x".* is not a port number'
fixtures_write
printf 'PORT="65536"\nFLAGS=""\n' >"$TS_SETUPDIR/default.env"
assert_guard 'F3: a PORT out of range' 'PORT="65536".* is not a port number'

# The hook carries no guard of its own for tailscaled: the package depends on
# tailscale, and mkinitcpio's add_binary errors and bumps _builderrors when the
# binary is missing all the same. This is what holds that fallback in place --
# a build without tailscaled must still fail, not quietly ship an image that
# boots to a passphrase prompt no one can reach.
fixtures_write
shim_tailscaled
rc=0
build_image 'base systemd tailscale' || rc=$?
check 'G: mkinitcpio reports the missing binary' \
	grep -qE "binary not found:.*tailscaled" "$LOG"
if ((rc != 0)); then
	pass 'G: mkinitcpio exits non-zero without tailscaled'
else
	fail 'G: mkinitcpio exits non-zero without tailscaled' \
		'the build succeeded with tailscaled missing'
fi
unshim_tailscaled
endgroup

# --- the libalpm hook script -----------------------------------------------
# Not an image build: what matters is the guard logic -- rebuild exactly when
# the hook is enabled and configured. mkinitcpio is shimmed through PATH (the
# script, unlike mkinitcpio, does not reset it) so no real rebuild happens.
group 'variant H: libalpm hook script rebuilds only when it should'

if ((USE_INSTALLED)); then
	ALPM_SCRIPT=/usr/share/libalpm/scripts/mkinitcpio-tailscale
else
	ALPM_SCRIPT="$REPO_ROOT/libalpm-script-tailscale"
fi
[[ -f $ALPM_SCRIPT ]] || die "libalpm script not found: $ALPM_SCRIPT"

ALPM_SHIM="$WORK/alpm-shim"
ALPM_CALLS="$WORK/alpm-mkinitcpio.calls"
install -d "$ALPM_SHIM"
cat >"$ALPM_SHIM/mkinitcpio" <<-EOF
	#!/usr/bin/env bash
	printf '%s\n' "\$*" >>"$ALPM_CALLS"
EOF
chmod 755 "$ALPM_SHIM/mkinitcpio"
run_alpm() { PATH="$ALPM_SHIM:$PATH" bash "$ALPM_SCRIPT"; }

# This group owns /etc/mkinitcpio.conf for its duration; put back whatever the
# container had. $TS_SETUPDIR needs no such care -- fixtures_cleanup covers it.
# fixtures_init stashed the real configuration, drop-ins included, and
# fixtures_cleanup puts it back however this script exits; restoring mid-run
# is the same call.
restore_conf() { conf_restore; }

: >"$ALPM_CALLS"
printf 'HOOKS=(base udev block filesystems)\n' >/etc/mkinitcpio.conf
rm -rf /etc/mkinitcpio.conf.d
check 'H: exits 0 when the hook is not enabled' run_alpm
check_fails 'H: no rebuild when the hook is not enabled' test -s "$ALPM_CALLS"

printf 'HOOKS=(base udev tailscale filesystems)\n' >/etc/mkinitcpio.conf
rm -rf "$TS_SETUPDIR"
if run_alpm >"$WORK/alpm-out.log" 2>&1; then
	pass 'H: exits 0 when enabled but not configured'
else
	fail 'H: exits 0 when enabled but not configured' "$(cat "$WORK/alpm-out.log")"
fi
check_fails 'H: no rebuild when not configured' test -s "$ALPM_CALLS"
check 'H: tells the user what to run instead' \
	grep -q 'setup-initcpio-tailscale' "$WORK/alpm-out.log"

# default.env is required by the install hook just as much as the key.
fixtures_write
rm -f "$TS_SETUPDIR/default.env"
check 'H: exits 0 when default.env is missing' run_alpm
check_fails 'H: no rebuild when default.env is missing' test -s "$ALPM_CALLS"

fixtures_write
check 'H: exits 0 when enabled and configured' run_alpm
check 'H: rebuilds every preset' grep -qx -- '-P' "$ALPM_CALLS"

# HOOKS= may live in a conf.d drop-in rather than the main file.
: >"$ALPM_CALLS"
printf 'HOOKS=(base udev block filesystems)\n' >/etc/mkinitcpio.conf
install -d /etc/mkinitcpio.conf.d
printf 'HOOKS=(base udev tailscale filesystems)\n' >/etc/mkinitcpio.conf.d/tailscale.conf
check 'H: honours HOOKS= from a conf.d drop-in' run_alpm
check 'H: rebuilds for the drop-in too' grep -qx -- '-P' "$ALPM_CALLS"

restore_conf
endgroup

# --- setup-initcpio-tailscale --check --------------------------------------
# Same fabricated-configuration approach as variant H. The image inspection
# arm is exercised implicitly as its "nothing to inspect" warning: the
# container has no /boot images, which must not fail the check on its own.
group 'variant I: --check verifies a setup without touching it'

if ((USE_INSTALLED)); then
	SETUP_HELPER=/usr/bin/setup-initcpio-tailscale
else
	SETUP_HELPER="$REPO_ROOT/setup-initcpio-tailscale"
fi
[[ -f $SETUP_HELPER ]] || die "setup helper not found: $SETUP_HELPER"

run_doctor() { bash "$SETUP_HELPER" --check >"$WORK/doctor.log" 2>&1; }

fixtures_write --ssh
printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
rm -rf /etc/mkinitcpio.conf.d
check 'I: a correct setup passes' run_doctor

printf 'HOOKS=(base tailscale systemd sd-network sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
check_fails 'I: tailscale before systemd fails' run_doctor
check 'I: and the report names systemd' grep -q "before 'systemd'" "$WORK/doctor.log"

printf 'HOOKS=(base systemd sd-network sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
check_fails 'I: tailscale missing from HOOKS= fails' run_doctor

printf 'HOOKS=(base systemd sd-network sd-encrypt tailscale filesystems)\n' \
	>/etc/mkinitcpio.conf
check_fails 'I: tailscale after sd-encrypt fails' run_doctor
check 'I: and the report names the encrypt hook' \
	grep -q "after 'sd-encrypt'" "$WORK/doctor.log"

printf 'HOOKS=(base systemd tailscale sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
check 'I: a missing network hook is not fatal' run_doctor
check 'I: but is warned about' grep -q 'WARN .*network hook' "$WORK/doctor.log"

# HOOKS= as a plain string, which mkinitcpio accepts (arrayize_config) and
# Arch shipped for years. Read as an array it is a single hook whose name is
# the whole line, and --check would report a correct machine as misconfigured.
printf 'HOOKS="base systemd sd-network tailscale sd-encrypt filesystems"\n' \
	>/etc/mkinitcpio.conf
check 'I: a scalar HOOKS= string is understood' run_doctor

printf 'HOOKS="base systemd sd-network sd-encrypt filesystems"\n' \
	>/etc/mkinitcpio.conf
check_fails 'I: and a scalar HOOKS= without tailscale still fails' run_doctor

printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
rm -rf "$TS_SETUPDIR"
check_fails 'I: missing configuration fails' run_doctor
check 'I: and points at this helper' grep -q 'run setup-initcpio-tailscale' "$WORK/doctor.log"

restore_conf
endgroup

# --- the install scriptlet --------------------------------------------------
# post_upgrade pins TUN="tailscale0" into an existing default.env exactly when
# the old version predates 2.0.0 and the user has not chosen a TUN themselves,
# preserving the kernel-TUN behaviour such machines were set up with.
group 'variant K: install scriptlet pins TUN across the 2.0.0 boundary'

# shellcheck source=/dev/null
. "$REPO_ROOT/mkinitcpio-tailscale.install"

fixtures_write
check 'K: fixture has no TUN line' bash -c "! grep -q '^TUN=' $TS_SETUPDIR/default.env"
post_upgrade 2.1.0 1.5.0 >"$WORK/scriptlet.log"
check 'K: upgrade from 1.5.0 pins TUN=tailscale0' \
	grep -qx 'TUN="tailscale0"' "$TS_SETUPDIR/default.env"
check 'K: and says so' grep -q 'userspace networking' "$WORK/scriptlet.log"

post_upgrade 2.2.0 2.0.0 >"$WORK/scriptlet2.log" || true
check 'K: idempotent for later upgrades' \
	test "$(grep -c '^TUN=' "$TS_SETUPDIR/default.env")" = 1

fixtures_write
printf 'TUN=""\n' >>"$TS_SETUPDIR/default.env"
post_upgrade 2.1.0 1.5.0 >/dev/null || true
check 'K: an existing TUN choice is respected' \
	grep -qx 'TUN=""' "$TS_SETUPDIR/default.env"

fixtures_write
post_upgrade 2.1.0 2.0.0 >/dev/null || true
check_fails 'K: upgrades from 2.0.0 are not touched' \
	grep -q '^TUN=' "$TS_SETUPDIR/default.env"

# A default.env the user edited without a trailing newline: the pin must not
# land on the last line, where it would source as one assignment and leave
# TUN unset.
fixtures_write
printf 'PORT="41641"\nFLAGS=""' >"$TS_SETUPDIR/default.env"
post_upgrade 2.1.0 1.5.0 >/dev/null || true
check 'K: a file without a trailing newline still gets a TUN line' \
	grep -qx 'TUN="tailscale0"' "$TS_SETUPDIR/default.env"
check 'K: and the line before it survives intact' \
	grep -qx 'FLAGS=""' "$TS_SETUPDIR/default.env"
# Sourced in a subshell, the way the install hook and the runtime hook read it.
tun_sourced_is() {
	local want=$1 got
	# shellcheck source=/dev/null
	got=$(. "$TS_SETUPDIR/default.env" >/dev/null 2>&1; printf '%s' "${TUN:-}")
	[[ $got == "$want" ]]
}
check 'K: sourcing it yields the pinned TUN' tun_sourced_is tailscale0

rm -rf "$TS_SETUPDIR"
post_upgrade 2.1.0 1.5.0 >/dev/null || true
check_fails 'K: nothing is created where setup never ran' test -e "$TS_SETUPDIR/default.env"
endgroup

# --- variant L: --check notices a stale image -------------------------------
# The pacman hook rebuilds when tailscale is upgraded, so an image older than
# the installed daemon means that did not happen. The container has no /boot
# images, so one built above stands in as one.
group 'variant L: --check reports an image older than tailscaled'

fixtures_write
if build_image 'base systemd tailscale' >/dev/null 2>&1; then
	snapshot
	printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' \
		>/etc/mkinitcpio.conf
	rm -rf /etc/mkinitcpio.conf.d
	install -d /boot
	cp "$IMG" /boot/initramfs-staletest.img

	# --check inspects what the presets build, so a preset has to name the
	# stand-in. MKINITCPIO_PRESETS is mkinitcpio's own override, which the
	# helper honours for the same reason.
	install -d "$WORK/presets.L"
	cat >"$WORK/presets.L/stale.preset" <<-EOF
		ALL_kver="/usr/lib/modules/$KVER/vmlinuz"
		PRESETS=('default')
		default_image="/boot/initramfs-staletest.img"
	EOF
	export MKINITCPIO_PRESETS="$WORK/presets.L"

	touch -d '2020-01-01' /boot/initramfs-staletest.img
	bash "$REPO_ROOT/setup-initcpio-tailscale" --check >"$WORK/check.stale.log" 2>&1 || true
	check 'L: an image older than tailscaled is reported' \
		grep -q 'predates the installed tailscaled' "$WORK/check.stale.log"

	touch /boot/initramfs-staletest.img
	bash "$REPO_ROOT/setup-initcpio-tailscale" --check >"$WORK/check.fresh.log" 2>&1 || true
	check_fails 'L: a current image is not' \
		grep -q 'predates the installed tailscaled' "$WORK/check.fresh.log"
	check 'L: and it is still recognised as carrying tailscaled' \
		grep -q 'contains tailscaled' "$WORK/check.fresh.log"

	# CLI configured but the image predates the opt-in: the same configured-
	# but-not-rebuilt break the tun check catches.
	printf 'CLI="yes"\n' >>"$TS_SETUPDIR/default.env"
	bash "$REPO_ROOT/setup-initcpio-tailscale" --check >"$WORK/check.cli.log" 2>&1 || true
	check 'L: a configured CLI missing from the image fails' \
		grep -q 'lacks the tailscale CLI' "$WORK/check.cli.log"

	# With no usable preset at all, /boot/initramfs-*.img is what is left to
	# look at.
	install -d "$WORK/presets.none"
	MKINITCPIO_PRESETS="$WORK/presets.none" bash "$REPO_ROOT/setup-initcpio-tailscale" --check \
		>"$WORK/check.nopreset.log" 2>&1 || true
	check 'L: without presets, /boot images are still inspected' \
		grep -q 'initramfs-staletest.img contains tailscaled' "$WORK/check.nopreset.log"

	unset MKINITCPIO_PRESETS
	rm -f /boot/initramfs-staletest.img
	restore_conf
else
	fail 'L: mkinitcpio builds the image to stand in for /boot' "$(tail -20 "$LOG")"
fi
endgroup

# --- variant M: presets with their own configuration, and UKIs -----------
# `mkinitcpio -P` builds what the presets say, from whichever configuration
# each names. Both the libalpm script and --check have to follow them there,
# and --check has to open a UKI as readily as a plain image. The preset
# directory is a fixture, through the MKINITCPIO_PRESETS override mkinitcpio
# and lib-presets.sh both honour.
group 'variant M: presets, custom configurations and UKIs'

PRESET_DIR="$WORK/presets.M"
TS_CONF=/etc/mkinitcpio-tailscale-test.conf
# write_preset <name> <body>: the preset directory holds just this one.
write_preset() {
	rm -rf "$PRESET_DIR"
	install -d "$PRESET_DIR"
	printf 'ALL_kver="/usr/lib/modules/%s/vmlinuz"\n%s\n' "$KVER" "$2" \
		>"$PRESET_DIR/$1.preset"
}
m_alpm() { MKINITCPIO_PRESETS="$PRESET_DIR" run_alpm >/dev/null 2>&1; }
m_check() { MKINITCPIO_PRESETS="$PRESET_DIR" run_doctor; }

fixtures_write --ssh
rm -rf /etc/mkinitcpio.conf.d
printf 'HOOKS=(base systemd sd-network sd-encrypt filesystems)\n' >/etc/mkinitcpio.conf
printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' >"$TS_CONF"

# A preset naming its own configuration: the default file says nothing.
write_preset remote "PRESETS=('default')
default_config=\"$TS_CONF\"
default_image=\"$WORK/remote.img\""
: >"$ALPM_CALLS"
check 'M: exits 0 for a preset with its own configuration' m_alpm
check "M: rebuilds when only a preset's configuration lists tailscale" \
	grep -qx -- '-P' "$ALPM_CALLS"
check "M: --check passes when only a preset's configuration lists tailscale" m_check
check 'M: and warns the image has not been built yet' \
	grep -q 'remote.img has not been built yet' "$WORK/doctor.log"

# Two presets, only one of them with tailscale: a fallback without it is a
# choice worth a warning, not a failure.
write_preset remote "PRESETS=('default' 'plain')
default_config=\"$TS_CONF\"
default_image=\"$WORK/remote.img\"
plain_image=\"$WORK/plain.img\""
check 'M: a second configuration without tailscale passes' m_check
check 'M: but is warned about by path' \
	grep -q "WARN .*/etc/mkinitcpio.conf: 'tailscale' is not in HOOKS=" "$WORK/doctor.log"

# The preset's own configuration misordered: the message names that file.
printf 'HOOKS=(base tailscale systemd sd-network sd-encrypt filesystems)\n' >"$TS_CONF"
write_preset remote "PRESETS=('default')
default_config=\"$TS_CONF\"
default_image=\"$WORK/remote.img\""
check_fails "M: a misordered preset configuration fails" m_check
check 'M: and the report names that configuration' \
	grep -q "$TS_CONF: 'tailscale' is listed before 'systemd'" "$WORK/doctor.log"

# Naming a configuration, even the default file, turns the drop-ins off in
# mkinitcpio; a tailscale that only a drop-in adds does not reach the image.
install -d /etc/mkinitcpio.conf.d
printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf.d/tailscale.conf
write_preset linux "PRESETS=('default')
ALL_config=\"/etc/mkinitcpio.conf\"
default_image=\"$WORK/linux.img\""
: >"$ALPM_CALLS"
check 'M: exits 0 when an explicit configuration skips the drop-ins' m_alpm
check_fails 'M: no rebuild for a tailscale only the ignored drop-in lists' \
	test -s "$ALPM_CALLS"
check_fails 'M: --check fails the same configuration' m_check

# The same drop-in counts when the preset names no configuration.
write_preset linux "PRESETS=('default')
default_image=\"$WORK/linux.img\""
check 'M: drop-ins count for a preset without a configuration' m_alpm
check 'M: and the rebuild runs' grep -qx -- '-P' "$ALPM_CALLS"
rm -rf /etc/mkinitcpio.conf.d

# A real UKI, built by mkinitcpio itself, is opened and inspected.
printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' >"$TS_CONF"
if build_image 'base systemd tailscale' >/dev/null 2>&1 &&
	mkinitcpio -n "${MKI_HOOKDIR_ARGS[@]}" -c "$WORK/mkinitcpio.$BUILD_N.conf" -k "$KVER" \
		-U "$WORK/arch.efi" >"$WORK/build.uki.log" 2>&1; then
	pass 'M: mkinitcpio builds a UKI with the hook'
	write_preset uki "PRESETS=('default')
default_config=\"$TS_CONF\"
default_uki=\"$WORK/arch.efi\""
	check 'M: --check passes for a UKI preset' m_check
	check 'M: and finds tailscaled inside the UKI' \
		grep -q 'arch.efi contains tailscaled' "$WORK/doctor.log"

	# Without objcopy the UKI cannot be opened. Moving the binary aside is
	# safe for the same reason the tailscaled shim is: container only.
	objcopy_bin=$(command -v objcopy)
	mv "$objcopy_bin" "$objcopy_bin.hidden"
	m_check || true
	mv "$objcopy_bin.hidden" "$objcopy_bin"
	check 'M: without objcopy the UKI is reported as not inspectable' \
		grep -q 'arch.efi is a UKI and objcopy (binutils) is not installed' "$WORK/doctor.log"
else
	fail 'M: mkinitcpio builds a UKI with the hook' "$(tail -20 "$WORK/build.uki.log" 2>/dev/null || tail -20 "$LOG")"
fi

rm -f "$TS_CONF"
restore_conf
endgroup

if ((TESTS_FAILED)) && [[ -n ${ARTIFACT_DIR:-} ]]; then
	install -d "$ARTIFACT_DIR"
	cp "$WORK"/build.*.log "$ARTIFACT_DIR/" 2>/dev/null || true
	info "copied build logs to $ARTIFACT_DIR"
fi

summary
