#!/usr/bin/env bash
# End-to-end boot test.
#
# Stands up a throwaway headscale control server, runs the real
# setup-initcpio-tailscale against it to produce genuine node keys and Tailscale
# SSH host keys, builds an initramfs with the hook, boots it under QEMU, and
# then asserts from outside the guest that the initrd node registered, came
# online, and answers an SSH session whose host key is the one setup generated.
#
# That chain is the only thing that proves what the package actually claims:
# state copied into the image -> tailscaled started inside the initramfs ->
# network up -> node reachable on the tailnet -> reachable *as the same host*
# a client already knows. It also gives setup-initcpio-tailscale its only
# coverage, via the non-interactive --authkey path.
#
# One boot per branch of the install hook, since the two produce genuinely
# different images and the runtime hook only runs in the second -- plus one for
# the --no-ssh path:
#
#   systemd    HOOKS=(base systemd ... tailscale)   tailscaled.service
#   busybox    HOOKS=(base udev ... tailscale)      initcpio-hooks-tailscale
#   dropbear   busybox again, registered --no-ssh, with a dropbear standing in
#              for the user's own early ssh daemon
#   kerneltun  busybox again, registered --tun: the kernel TUN opt-in, which
#              must put the tun module back in the image and still serve a
#              Tailscale SSH session over the tailscale0 device
#   dropbeartun  --no-ssh and --tun together: the remedy the docs offer a
#              user whose own daemon cannot live behind the loopback proxy,
#              so it has to be more than advice
#   luks       systemd with sd-encrypt and a LUKS disk: a root login is taken
#              straight to the passphrase prompt, and answering it unlocks
#              the volume. Root logins come from dropbear, registered --no-ssh,
#              since headscale cannot grant one over Tailscale SSH; every
#              Tailscale SSH scenario proves that path reads /etc/profile
#   sealed     systemd, with the node key and host keys sealed to a software
#              TPM (swtpm) by --seal: the image carries only the sealed
#              copies, and the node still comes online as itself
#   sealedbb   the same on busybox, where the runtime hook unseals
#   sealedpcr  systemd, sealed against PCR 7 before the firmware measured
#              into it: the boot changes the PCR, so the keys must stay shut
#              and the node offline -- the PCR binding is real, not advice
#   sealedpcr7 systemd, sealed to PCR 7 from inside the guest, where the PCR
#              already holds what the firmware measures: a first boot seals
#              (tests/initcpio/install/testseal), a second on the same TPM
#              has to unseal and come online -- the default binding, working
#
# The first two register with Tailscale SSH, which is what the setup helper
# does when left alone. The dropbear scenario is what proves the --no-ssh
# promise: tailscaled runs on userspace networking, so inbound tailnet TCP
# only reaches another daemon through its loopback proxy, and that path is
# worthless untested. The images also carry test-only hooks from
# tests/initcpio -- testnet for an address on QEMU's user-mode network,
# testuser for the login the ssh assertions use, testdropbear for the daemon.
#
# This is the most environment-sensitive script in the suite; every external
# moving part is parameterised below.
#
#   --installed         test /usr/lib/initcpio/... and /usr/bin/setup-initcpio-tailscale
#                       from the built package instead of the working tree
#   systemd | busybox | dropbear | kerneltun | dropbeartun | luks |
#   sealed | sealedbb | sealedpcr | sealedpcr7
#                       boot only the named scenarios (or set BOOT_SCENARIOS)
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/fixtures.sh"

# Pinned headscale release, with the sha256 of its linux_amd64 asset taken from
# the checksums.txt published alongside it. Bumping the version means updating
# the hash; overriding HEADSCALE_VERSION without also passing HEADSCALE_SHA256
# skips verification and warns.
HEADSCALE_PINNED_VERSION=0.29.3
HEADSCALE_PINNED_SHA256=8dc183758024ed7095cf610fedea0790233613c71353bc8be2715d82ba29b92c
HEADSCALE_VERSION=${HEADSCALE_VERSION:-$HEADSCALE_PINNED_VERSION}
if [[ -z ${HEADSCALE_SHA256:-} && $HEADSCALE_VERSION == "$HEADSCALE_PINNED_VERSION" ]]; then
	HEADSCALE_SHA256=$HEADSCALE_PINNED_SHA256
fi

BOOT_TIMEOUT=${BOOT_TIMEOUT:-300}
# tailscaled reads as online before its SSH listener is necessarily up, so the
# first ssh attempt is retried rather than asserted on the spot.
SSH_TIMEOUT=${SSH_TIMEOUT:-90}
TS_NODE_NAME=${TS_NODE_NAME:-ci-initrd}
# The login the session is opened as. Not root, and not a free choice: see
# tests/initcpio/install/testuser, which adds it to the image and explains why
# headscale cannot authorise a root session. Keep the two in step.
SSH_USER=${SSH_USER:-citest}

# --- scenarios ------------------------------------------------------------
# The bogus root UUID doubles as the marker that proves an ssh session landed
# in the guest this scenario booted, so it differs per scenario.
# testuser comes after tailscale: it appends to whatever user database the image
# already has, and on the busybox side that database is written by the tailscale
# hook itself.
declare -A SC_HOOKS=(
	[systemd]='base systemd testnet tailscale testuser'
	[busybox]='base udev testnet tailscale testuser'
	[dropbear]='base udev testnet tailscale testuser testdropbear'
	[kerneltun]='base udev testnet tailscale testuser'
	[dropbeartun]='base udev testnet tailscale testuser testdropbear'
	[luks]='base systemd testnet tailscale testdropbear sd-encrypt'
	[sealed]='base systemd testnet tailscale testuser'
	[sealedbb]='base udev testnet tailscale testuser'
	[sealedpcr]='base systemd testnet tailscale testuser'
	[sealedpcr7]='base systemd testnet tailscale testuser'
)
declare -A SC_SUFFIX=([systemd]=sd [busybox]=bb [dropbear]=db [kerneltun]=kt [dropbeartun]=dt [luks]=lk
	[sealed]=se [sealedbb]=sb [sealedpcr]=sp [sealedpcr7]=s7)
declare -A SC_ROOT=(
	[systemd]=deadbeef-0000-0000-0000-000000000001
	[busybox]=deadbeef-0000-0000-0000-000000000002
	[dropbear]=deadbeef-0000-0000-0000-000000000003
	[kerneltun]=deadbeef-0000-0000-0000-000000000004
	[dropbeartun]=deadbeef-0000-0000-0000-000000000005
	# The LUKS header's UUID, named on the command line by rd.luks.name=.
	[luks]=deadbeef-0000-0000-0000-000000000006
	[sealed]=deadbeef-0000-0000-0000-000000000007
	[sealedbb]=deadbeef-0000-0000-0000-000000000008
	[sealedpcr]=deadbeef-0000-0000-0000-000000000009
	[sealedpcr7]=deadbeef-0000-0000-0000-00000000000a
)
# Where root= points when it is not the bogus UUID: the luks scenario mounts
# the mapping its volume unlocks to, which systemd-cryptsetup exempts from the
# 90s device timeout -- so the prompt waits for the test however slow the boot.
declare -A SC_ROOTDEV=([luks]=/dev/mapper/cryptci)
# Extra setup-helper arguments per scenario: the dropbear one registers the
# way a user bringing their own ssh daemon would.
declare -A SC_SETUP_ARGS=(
	[systemd]=''
	[busybox]=''
	[dropbear]='--no-ssh'
	[kerneltun]='--tun'
	# The explicit netfilter mode is the default's own value, so the boot is
	# unchanged; it is here to show the helper leaves tailscale's warning
	# about it alone when the user chose it.
	[dropbeartun]='--no-ssh --tun --netfilter-mode=off'
	[luks]='--no-ssh'
	[sealed]=''
	[sealedbb]=''
	[sealedpcr]=''
	[sealedpcr7]=''
)
# Scenarios sealed with --seal=<value> once registered, each against its own
# swtpm. Empty binds to the TPM alone: the guest's firmware measures into the
# PCRs as it boots, so a PCR list sealed from out here could never match --
# which is exactly what sealedpcr is for.
declare -A SC_SEAL=(
	[sealed]=''
	[sealedbb]=''
	[sealedpcr]=7
)
# Scenarios sealed to this PCR list from inside their own guest instead, by a
# first boot that exists only to seal (seal_in_guest): the one place a PCR
# list can be sealed against the values the next boot will have.
declare -A SC_GUEST_SEAL=(
	[sealedpcr7]=7
)
# Scenarios whose node must never come online.
declare -A SC_OFFLINE=(
	[sealedpcr]=1
)
# Scenarios registered with the tagged pre-auth key. Only one that runs its own
# ssh server: the Tailscale SSH policy above grants logins to ci@'s nodes, and
# a tagged node is no longer one of them. Network access still reaches it,
# since the acls rule's destination is everything.
declare -A SC_TAGGED=(
	[dropbeartun]=1
)
# Scenarios whose setup runs without jq, which is only an optional dependency:
# the helper cannot ask the node about its tags then, and has to say so.
declare -A SC_NO_JQ=(
	[busybox]=1
)
# default.env leaves PORT commented out, so most scenarios boot with the port
# left to tailscaled, the busybox kernel-TUN one like the machine an empty PORT
# was first reported from. These set a fixed one instead, as someone with a
# port forward would: one image per init.
declare -A SC_FIXED_PORT=(
	[systemd]=1
	[kerneltun]=1
)
# Evidence from inside the guest that the hook ran, per branch: the unit on one
# side, the runtime hook's own first line on the other.
declare -A SC_CONSOLE=(
	[systemd]='Started Tailscale node agent|tailscaled'
	[busybox]='Starting Tailscale'
	[dropbear]='Starting Tailscale'
	[kerneltun]='Starting Tailscale'
	[dropbeartun]='Starting Tailscale'
	# The passphrase prompt holds the console, and systemd prints no further
	# status lines under it -- so only the start of the job ever shows here.
	[luks]='Starting Tailscale node agent'
	[sealed]='Started Tailscale node agent|tailscaled'
	[sealedbb]='Starting Tailscale'
	# The refusal itself, which the journal only shows on the console when
	# forwarded there (SC_APPEND below).
	[sealedpcr]='tailscaled.service: TPM policy does not match current system state'
	[sealedpcr7]='Started Tailscale node agent|tailscaled'
)

# mkinitcpio's init drops into an interactive rescue shell once it gives up on
# the root device. With -serial file: that shell reads EOF, exits as PID 1 and
# panics the guest, so the busybox scenario parks in poll_device instead --
# rootdelay outlives the test, which is the busybox analogue of systemd waiting
# forever on a device that never appears.
declare -A SC_APPEND=(
	[systemd]=''
	[busybox]="rootdelay=$((BOOT_TIMEOUT + 120))"
	[dropbear]="rootdelay=$((BOOT_TIMEOUT + 120))"
	[kerneltun]="rootdelay=$((BOOT_TIMEOUT + 120))"
	[dropbeartun]="rootdelay=$((BOOT_TIMEOUT + 120))"
	[luks]="rd.luks.name=deadbeef-0000-0000-0000-000000000006=cryptci"
	[sealed]=''
	[sealedbb]="rootdelay=$((BOOT_TIMEOUT + 120))"
	[sealedpcr]='systemd.journald.forward_to_console=1'
	[sealedpcr7]=''
)

USE_INSTALLED=0
SCENARIOS=()
for arg in "$@"; do
	case $arg in
	--installed) USE_INSTALLED=1 ;;
	systemd | busybox | dropbear | kerneltun | dropbeartun | luks | sealed | sealedbb | sealedpcr | sealedpcr7) SCENARIOS+=("$arg") ;;
	*) die "unknown argument: $arg (expected --installed, systemd, busybox, dropbear, kerneltun, dropbeartun, luks, sealed, sealedbb, sealedpcr or sealedpcr7)" ;;
	esac
done
if ((${#SCENARIOS[@]} == 0)); then
	# shellcheck disable=SC2206 # a space separated override is the point
	SCENARIOS=(${BOOT_SCENARIOS:-systemd busybox dropbear kerneltun dropbeartun luks sealed sealedbb sealedpcr sealedpcr7})
fi

has_scenario() {
	local s
	for s in "${SCENARIOS[@]}"; do [[ $s == "$1" ]] && return 0; done
	return 1
}

# Scenarios that put a dropbear in the image, however they network it.
uses_dropbear() {
	local s
	for s in "${SCENARIOS[@]}"; do
		[[ ${SC_HOOKS[$s]} == *testdropbear* ]] && return 0
	done
	return 1
}
is_dropbear_sc() { [[ ${SC_HOOKS[$1]} == *testdropbear* ]]; }
is_sealed_sc() { [[ -v SC_SEAL[$1] || -v SC_GUEST_SEAL[$1] ]]; }
uses_tpm() {
	local s
	for s in "${SCENARIOS[@]}"; do is_sealed_sc "$s" && return 0; done
	return 1
}

need_root
need_cmd mkinitcpio qemu-system-x86_64 curl jq depmod ssh ssh-keygen
uses_dropbear && need_cmd dropbearkey
has_scenario luks && need_cmd cryptsetup
uses_tpm && need_cmd swtpm systemd-creds
need_pkg tailscale

WORK=$(mktemp -d)
QEMU_PID=''
HEADSCALE_PID=''
CLIENT_PID=''
CLIENT_SOCK="$WORK/client.sock"
CLIENT_NAME=${CLIENT_NAME:-ci-client}

# Undo the escalation group's host changes: a leftover account that can
# become root without a password is not something to leave on a workstation,
# and fixtures.sh documents running this suite on one (ALLOW_UNSAFE=1).
ESC_USER=escuser
ESC_SETUP_DONE=0
ESC_DOAS_BACKUP=''

esc_cleanup() {
	((ESC_SETUP_DONE)) || return 0
	rm -f "/etc/sudoers.d/$ESC_USER"
	if [[ -n $ESC_DOAS_BACKUP && -e $ESC_DOAS_BACKUP ]]; then
		cp -a "$ESC_DOAS_BACKUP" /etc/doas.conf
		rm -f "$ESC_DOAS_BACKUP"
	else
		rm -f /etc/doas.conf
	fi
	userdel -r "$ESC_USER" 2>/dev/null
	ESC_SETUP_DONE=0
	return 0
}

cleanup_all() {
	local rc=$?
	esc_cleanup
	[[ -n $QEMU_PID ]] && kill "$QEMU_PID" 2>/dev/null
	tpm_stop_all
	[[ -n $CLIENT_PID ]] && kill "$CLIENT_PID" 2>/dev/null
	[[ -n $HEADSCALE_PID ]] && kill "$HEADSCALE_PID" 2>/dev/null
	if [[ -n ${ARTIFACT_DIR:-} ]]; then
		install -d "$ARTIFACT_DIR"
		cp "$WORK"/*.log "$WORK"/*.txt "$ARTIFACT_DIR/" 2>/dev/null || true
	fi
	rm -rf "$WORK"
	fixtures_cleanup
	return $rc
}

# --- software TPMs ----------------------------------------------------------
# One swtpm state directory per sealed scenario, which is that guest's TPM: its
# seeds survive between the two ways it is run. tpm_start_host serves it to
# systemd-creds on this host, for --seal; tpm_start_qemu hands it to QEMU,
# and swtpm exits on its own when the guest goes away.
tpm_dir() { printf '%s/tpm.%s' "$WORK" "$1"; }

tpm_start_host() {
	local d
	d=$(tpm_dir "$1")
	install -d "$d"
	swtpm socket --tpm2 --tpmstate dir="$d" \
		--server type=unixio,path="$d/sock" --ctrl type=unixio,path="$d/sock.ctrl" \
		--flags startup-clear --pid file="$d/host.pid" --daemon ||
		return 1
	# swtpm's own transport in tpm2-tss finds the control socket by
	# appending .ctrl, hence the naming above.
	export SYSTEMD_TPM2_DEVICE="swtpm:path=$d/sock"
}

tpm_start_qemu() {
	local d
	d=$(tpm_dir "$1")
	# A guest-sealed scenario's TPM is first started here, not by --seal.
	install -d "$d"
	swtpm socket --tpm2 --tpmstate dir="$d" \
		--ctrl type=unixio,path="$d/qemu.ctrl" --pid file="$d/qemu.pid" --daemon
}

tpm_stop() {
	local pidfile=$1 pid
	[[ -s $pidfile ]] || return 0
	pid=$(cat "$pidfile")
	kill "$pid" 2>/dev/null
	for _ in $(seq 50); do
		kill -0 "$pid" 2>/dev/null || break
		sleep 0.1
	done
	rm -f "$pidfile"
	unset SYSTEMD_TPM2_DEVICE
}

tpm_stop_all() {
	local f
	for f in "$WORK"/tpm.*/*.pid; do
		[[ -e $f ]] && tpm_stop "$f"
	done
	return 0
}

# unseals_to <credential name> <plain file> — the sealed copy next to the
# file opens, with the TPM in $SYSTEMD_TPM2_DEVICE, to exactly that file.
unseals_to() {
	systemd-creds decrypt --name="$1" "$2.enc" - 2>/dev/null | cmp -s - "$2"
}

# seal_scenario <scenario> — run --seal against the scenario's TPM and check
# what it left behind, by unsealing every file again with that same TPM.
seal_scenario() {
	local sc=$1 pcrs=${SC_SEAL[$1]} f name
	if ! tpm_start_host "$sc"; then
		fail "$sc: a software TPM starts" 'swtpm did not start'
		return 0
	fi
	if "$SETUP_HELPER" --seal="$pcrs" >"$WORK/seal.$sc.log" 2>&1; then
		pass "$sc: --seal=$pcrs seals the setup"
	else
		fail "$sc: --seal=$pcrs seals the setup" "$(cat "$WORK/seal.$sc.log")"
	fi
	check "$sc: default.env now has SEAL=\"yes\"" \
		grep -qx 'SEAL="yes"' "$TS_SETUPDIR/default.env"
	check "$sc: default.env records the PCRs" \
		grep -qx "SEAL_PCRS=\"$pcrs\"" "$TS_SETUPDIR/default.env"
	for f in "$TS_SETUPDIR/tailscaled.state" "$TS_SETUPDIR"/ssh/ssh_host_*_key; do
		[[ -e $f ]] || continue
		name=${f##*/}
		[[ $name == tailscaled.state ]] || name=tailscaled.$name
		check "$sc: ${f#"$TS_SETUPDIR"/}.enc is mode 600" \
			test "$(stat -c %a "$f.enc" 2>/dev/null)" = 600
		check "$sc: ${f#"$TS_SETUPDIR"/}.enc unseals to the plain file" \
			unseals_to "$name" "$f"
	done
	tpm_stop "$(tpm_dir "$sc")/host.pid"
}

fixtures_init
trap cleanup_all EXIT

# --- what is under test ---------------------------------------------------
if ((USE_INSTALLED)); then
	[[ -f /usr/lib/initcpio/install/tailscale ]] ||
		die '--installed given but the package is not installed'
	SETUP_HELPER=/usr/bin/setup-initcpio-tailscale
	HOOKDIR="$REPO_ROOT/tests/initcpio"
	info 'testing the installed package'
else
	HOOKDIR="$WORK/hookdir"
	install -d "$HOOKDIR/install" "$HOOKDIR/hooks"
	install -m644 "$REPO_ROOT/initcpio-install-tailscale" "$HOOKDIR/install/tailscale"
	install -m644 "$REPO_ROOT/initcpio-hooks-tailscale" "$HOOKDIR/hooks/tailscale"
	install -m644 "$REPO_ROOT/tests/initcpio/install/testnet" "$HOOKDIR/install/testnet"
	install -m644 "$REPO_ROOT/tests/initcpio/install/testuser" "$HOOKDIR/install/testuser"
	install -m644 "$REPO_ROOT/tests/initcpio/install/testdropbear" "$HOOKDIR/install/testdropbear"
	install -m644 "$REPO_ROOT/tests/initcpio/install/testseal" "$HOOKDIR/install/testseal"
	install -m644 "$REPO_ROOT/tests/initcpio/hooks/testseal" "$HOOKDIR/hooks/testseal"
	install -m644 "$REPO_ROOT/tests/initcpio/hooks/testnet" "$HOOKDIR/hooks/testnet"
	install -m644 "$REPO_ROOT/tests/initcpio/hooks/testdropbear" "$HOOKDIR/hooks/testdropbear"
	SETUP_HELPER="$REPO_ROOT/setup-initcpio-tailscale"
	info 'testing the working tree'
fi
[[ -x $SETUP_HELPER ]] || die "setup helper not executable: $SETUP_HELPER"
info "scenarios: ${SCENARIOS[*]}"

# --- kernel ---------------------------------------------------------------
KVER=''
for d in /usr/lib/modules/*/; do
	[[ -f ${d}pkgbase ]] && KVER=$(basename "$d")
done
[[ -n $KVER ]] || die 'no kernel module tree found; install the linux package'
KERNEL="/usr/lib/modules/$KVER/vmlinuz"
[[ -f $KERNEL ]] || die "kernel image not found at $KERNEL"
[[ -f /usr/lib/modules/$KVER/modules.dep ]] || depmod -a "$KVER"

# --- control server -------------------------------------------------------
# The guest reaches the container through QEMU's user-mode NAT, so the control
# server has to be advertised on an address valid from both sides. The
# container's own routable address satisfies that; 127.0.0.1 would not.
HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
[[ -n $HOST_IP ]] || die 'could not determine the container IP address'
SERVER_URL="http://${HOST_IP}:8080"
info "control server will be advertised at $SERVER_URL"

group 'start headscale'
HEADSCALE=${HEADSCALE_BIN:-$WORK/headscale}
if [[ ! -x $HEADSCALE ]]; then
	url="https://github.com/juanfont/headscale/releases/download/v${HEADSCALE_VERSION}/headscale_${HEADSCALE_VERSION}_linux_amd64"
	info "downloading headscale $HEADSCALE_VERSION"
	# The one thing in this test that depends on somebody else's uptime, and a
	# single 503 from the release CDN has already failed a run on master.
	# --retry alone covers the 5xx and timeout cases; --retry-all-errors extends
	# it to a connection dropped mid-transfer, which is the other way a CDN
	# fails. The download is checksummed below either way.
	curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
		-o "$HEADSCALE" "$url" || die "failed to download $url"

	if [[ -n ${HEADSCALE_SHA256:-} ]]; then
		got=$(sha256sum "$HEADSCALE" | cut -d' ' -f1)
		[[ $got == "$HEADSCALE_SHA256" ]] ||
			die "headscale checksum mismatch
       expected $HEADSCALE_SHA256
       got      $got"
		pass 'the headscale download matches its pinned checksum'
	else
		warn "no checksum pinned for headscale $HEADSCALE_VERSION; skipping verification"
	fi

	chmod 755 "$HEADSCALE"
fi

CFG="$WORK/headscale.yaml"
cat >"$CFG" <<-EOF
	server_url: ${SERVER_URL}
	listen_addr: 0.0.0.0:8080
	metrics_listen_addr: 127.0.0.1:9090
	grpc_listen_addr: 127.0.0.1:50443
	grpc_allow_insecure: false
	noise:
	  private_key_path: ${WORK}/noise_private.key
	prefixes:
	  v4: 100.64.0.0/10
	  v6: fd7a:115c:a1e0::/48
	database:
	  type: sqlite
	  sqlite:
	    path: ${WORK}/db.sqlite
	# headscale refuses to start with an empty DERP map, so run its embedded
	# relay rather than pointing at Tailscale's public one -- that keeps the
	# test self-contained and off the internet.
	derp:
	  server:
	    enabled: true
	    region_id: 999
	    region_code: ci
	    region_name: CI
	    stun_listen_addr: 0.0.0.0:3478
	    private_key_path: ${WORK}/derp_server_private.key
	    automatically_add_embedded_derp_region: true
	  urls: []
	  auto_update_enabled: false
	  update_frequency: 24h
	dns:
	  magic_dns: false
	  override_local_dns: false
	  base_domain: ci.test
	  nameservers:
	    global: []
	log:
	  level: info
	policy:
	  mode: database
EOF

"$HEADSCALE" -c "$CFG" serve >"$WORK/headscale.log" 2>&1 &
HEADSCALE_PID=$!

for _ in $(seq 30); do
	curl -fsS -o /dev/null "${SERVER_URL}/health" 2>/dev/null && break
	kill -0 "$HEADSCALE_PID" 2>/dev/null || break
	sleep 1
done
if curl -fsS -o /dev/null "${SERVER_URL}/health" 2>/dev/null; then
	pass 'headscale is serving'
else
	fail 'headscale is serving' "$(tail -30 "$WORK/headscale.log")"
	summary
	exit 1
fi

hs() { "$HEADSCALE" -c "$CFG" "$@"; }

hs users create ci >"$WORK/user.log" 2>&1 ||
	die "headscale users create failed: $(cat "$WORK/user.log")"
USER_ID=$(hs users list -o json 2>/dev/null | jq -r '.[] | select(.name=="ci") | .id')
[[ -n $USER_ID ]] || die 'could not resolve the headscale user id'

# The --user flag switched from name to id across headscale releases; try the
# id first and fall back so a version bump does not silently break the test.
AUTHKEY=$(hs preauthkeys create --user "$USER_ID" --reusable --expiration 24h 2>/dev/null | tail -1)
if [[ -z $AUTHKEY || $AUTHKEY == *rror* ]]; then
	AUTHKEY=$(hs preauthkeys create --user ci --reusable --expiration 24h 2>/dev/null | tail -1)
fi
[[ -n $AUTHKEY ]] || die 'could not create a headscale pre-auth key'
pass 'headscale issued a pre-auth key'

# The README's example policy, with its placeholder login swapped for this
# server's user, has to be one headscale accepts: the README says so.
awk '/^## Security considerations/ { f = 1 } f && /^```json/ { g = 1; next } g && /^```/ { exit } g' \
	"$REPO_ROOT/README.md" | sed 's/alice@example\.com/ci@/' >"$WORK/readme-policy.json"
check "headscale accepts the README's example policy" \
	hs policy set -f "$WORK/readme-policy.json"

# Tailscale SSH is authorised by policy, not by keys, so without an ssh rule the
# node would refuse every session no matter how healthy it is. Everything here
# belongs to the single user 'ci', hence the user@ form on both sides; the login
# the rule grants is the unprivileged one tests/initcpio/install/testuser adds,
# which is also where the reason it cannot be root is written down.
cat >"$WORK/policy.json" <<-EOF
	{
	  "tagOwners": {
	    "tag:initrd": ["ci@"]
	  },
	  "acls": [
	    { "action": "accept", "src": ["ci@"], "dst": ["*:*"] }
	  ],
	  "ssh": [
	    {
	      "action": "accept",
	      "src": ["ci@"],
	      "dst": ["ci@"],
	      "users": ["${SSH_USER}"]
	    }
	  ]
	}
EOF
if hs policy set -f "$WORK/policy.json" >"$WORK/policy.log" 2>&1; then
	pass 'headscale accepted the ssh policy'
else
	fail 'headscale accepted the ssh policy' "$(cat "$WORK/policy.log")"
fi

# A second key that tags whatever registers with it. headscale applies tags
# only this way -- it refuses --advertise-tags at registration -- so this is
# how a scenario gets the quarantined initrd node the README recommends. Created
# after the policy, whose tagOwners entry is what permits the tag.
TAGGED_AUTHKEY=$(hs preauthkeys create --user "$USER_ID" --reusable --expiration 24h \
	--tags tag:initrd 2>/dev/null | tail -1)
if [[ -z $TAGGED_AUTHKEY || $TAGGED_AUTHKEY == *rror* ]]; then
	TAGGED_AUTHKEY=$(hs preauthkeys create --user ci --reusable --expiration 24h \
		--tags tag:initrd 2>/dev/null | tail -1)
fi
[[ -n $TAGGED_AUTHKEY ]] || die 'could not create a tagged headscale pre-auth key'
endgroup

node_known() {
	hs nodes list -o json 2>/dev/null |
		jq -e --arg n "$1" '.[] | select(.given_name==$n)' >/dev/null
}

node_online() {
	hs nodes list -o json 2>/dev/null |
		jq -e --arg n "$1" '.[] | select(.given_name==$n) | select(.online==true)' >/dev/null
}

node_ip() {
	hs nodes list -o json 2>/dev/null |
		jq -r --arg n "$1" '.[] | select(.given_name==$n) | .ip_addresses[]' 2>/dev/null |
		grep -m1 -E '^100\.'
}

# --- the real setup helper ------------------------------------------------
# Every scenario is registered before any image is built, so the setup-time
# sessions of the later scenarios expire while the first one boots rather than
# stalling each boot in turn.
group 'setup-initcpio-tailscale against headscale'
# A deliberate trap for the setup helper's privilege drop: give this host a
# real /etc/ssh identity. A tailscaled running as root prefers these keys over
# generating its own, so if the helper ever runs its daemon privileged again,
# the identity assertion below sees the borrowed key instead of a fresh one.
[[ -s /etc/ssh/ssh_host_ed25519_key ]] || ssh-keygen -q -A
for sc in "${SCENARIOS[@]}"; do
	node="${TS_NODE_NAME}-${SC_SUFFIX[$sc]}"

	# Tailscale SSH is the default and most scenarios rely on it, so the host
	# key assertions below are what prove the default took effect; the dropbear
	# scenario registers --no-ssh instead, via SC_SETUP_ARGS.
	rm -rf "$TS_SETUPDIR"
	# A private TMPDIR, so the helper's scratch directory -- which holds the
	# node key while it works -- can be seen to be gone afterwards. Under /tmp
	# and 0755 because the daemon inside runs as nobody and has to reach it.
	setup_tmp=$(mktemp -d /tmp/setup-tmp.XXXXXX)
	chmod 755 "$setup_tmp"
	sc_key=$AUTHKEY
	[[ -n ${SC_TAGGED[$sc]:-} ]] && sc_key=$TAGGED_AUTHKEY
	# Moved aside: jq sits in /usr/bin with everything else the helper needs,
	# so no PATH can hide it alone. Safe in the throwaway container this runs in.
	[[ -n ${SC_NO_JQ[$sc]:-} ]] && mv /usr/bin/jq /usr/bin/jq.hidden
	# shellcheck disable=SC2086 # SC_SETUP_ARGS is meant to word-split
	if TMPDIR="$setup_tmp" "$SETUP_HELPER" \
		--hostname="$node" \
		--login-server="$SERVER_URL" \
		--authkey="$sc_key" ${SC_SETUP_ARGS[$sc]} >"$WORK/setup.$sc.log" 2>&1; then
		pass "$sc: setup-initcpio-tailscale registers $node"
	else
		fail "$sc: setup-initcpio-tailscale registers $node" "$(cat "$WORK/setup.$sc.log")"
		summary
		exit 1
	fi

	[[ -e /usr/bin/jq.hidden ]] && mv /usr/bin/jq.hidden /usr/bin/jq
	check "$sc: setup left no scratch directory behind" \
		test -z "$(ls -A "$setup_tmp")"
	check_fails "$sc: setup left no tailscaled running" \
		pgrep -f -- "-statedir=$setup_tmp/"
	rm -rf "$setup_tmp"

	# tailscale up warns about netfilter=off on every run. The helper drops the
	# line when it chose the mode itself, and passes it on when the user did.
	if [[ ${SC_SETUP_ARGS[$sc]} == *--netfilter-mode* ]]; then
		check "$sc: an explicit --netfilter-mode=off keeps tailscale's warning" \
			grep -q 'netfilter=off; configure iptables yourself' "$WORK/setup.$sc.log"
	else
		check_fails "$sc: the default netfilter mode prints no warning" \
			grep -q 'netfilter=off; configure iptables yourself' "$WORK/setup.$sc.log"
	fi

	# The next steps ask the node itself whether it came out tagged: here the
	# tag comes from the auth key, with no --advertise-tags anywhere.
	if [[ -n ${SC_TAGGED[$sc]:-} ]]; then
		check "$sc: setup reports the node as tagged" \
			grep -q "'$node' is tagged tag:initrd" "$WORK/setup.$sc.log"
		check_fails "$sc: and does not ask to disable key expiry" \
			grep -q 'Disable key expiry' "$WORK/setup.$sc.log"
	elif [[ -n ${SC_NO_JQ[$sc]:-} ]]; then
		check "$sc: without jq setup says it cannot tell whether the node is tagged" \
			grep -q "If '$node' is not tagged, consider tagging it" "$WORK/setup.$sc.log"
	else
		check "$sc: setup suggests tagging the untagged node" \
			grep -q "Consider tagging '$node'" "$WORK/setup.$sc.log"
	fi

	check "$sc: setup wrote tailscaled.state" test -s "$TS_SETUPDIR/tailscaled.state"
	check "$sc: the node key is mode 600 on the host" \
		test "$(stat -c %a "$TS_SETUPDIR/tailscaled.state" 2>/dev/null)" = 600
	check "$sc: setup wrote default.env" test -s "$TS_SETUPDIR/default.env"
	if [[ ${SC_SETUP_ARGS[$sc]} == *--no-ssh* ]]; then
		check_fails "$sc: --no-ssh left no host keys" test -e "$TS_SETUPDIR/ssh"
	else
		check "$sc: setup wrote an ed25519 host key" \
			test -s "$TS_SETUPDIR/ssh/ssh_host_ed25519_key"
		check "$sc: the private host key is mode 600" \
			test "$(stat -c %a "$TS_SETUPDIR/ssh/ssh_host_ed25519_key" 2>/dev/null)" = 600
		# tailscaled writes PKCS#8 PEM; ssh-keygen would have left an OPENSSH
		# block instead, so the header doubles as a provenance check.
		check "$sc: the host key is tailscaled-generated PKCS#8" \
			grep -q -- '-----BEGIN PRIVATE KEY-----' "$TS_SETUPDIR/ssh/ssh_host_ed25519_key"
		# The setup dir carries private keys only; the public half, derived
		# here, is what the ssh assertions later compare the offered host key
		# against.
		if ssh-keygen -y -f "$TS_SETUPDIR/ssh/ssh_host_ed25519_key" \
			>"$WORK/hostkey.$sc.pub" 2>"$WORK/derive.$sc.log" &&
			[[ -s $WORK/hostkey.$sc.pub ]]; then
			pass "$sc: the public host key derives from the private key"
		else
			fail "$sc: the public host key derives from the private key" \
				"$(cat "$WORK/derive.$sc.log")"
		fi
		# The daemon runs unprivileged exactly so it cannot adopt the /etc/ssh
		# identity planted above the loop.
		check "$sc: the host key is not this machine's /etc/ssh identity" \
			test "$(awk '{print $1, $2}' "$WORK/hostkey.$sc.pub")" != \
			"$(awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub)"
	fi
	if [[ ${SC_SETUP_ARGS[$sc]} == *--tun* ]]; then
		check "$sc: default.env carries TUN=tailscale0" \
			grep -qx 'TUN="tailscale0"' "$TS_SETUPDIR/default.env"
	fi
	check "$sc: the node is registered with headscale" node_known "$node"

	check "$sc: setup leaves PORT commented out" \
		grep -qx '#PORT="41641"' "$TS_SETUPDIR/default.env"
	if [[ -n ${SC_FIXED_PORT[$sc]:-} ]]; then
		sed -i 's/^#PORT=/PORT=/' "$TS_SETUPDIR/default.env"
		check "$sc: default.env now sets a fixed PORT" \
			grep -qx 'PORT="41641"' "$TS_SETUPDIR/default.env"
	fi

	# A guest-sealed scenario stays plain here: run_scenario seals it, once
	# there is a guest to seal it in.
	[[ -v SC_SEAL[$sc] ]] && seal_scenario "$sc"

	# Keep this scenario's configuration; $TS_SETUPDIR is shared, so it is put
	# back immediately before the image that needs it is built.
	cp -a "$TS_SETUPDIR" "$WORK/state.$sc"
done
endgroup

# --- the opt-out ----------------------------------------------------------
# Deliberately run over a directory that holds host keys: --no-ssh has to
# clear them, or every image built afterwards would still carry keys for an
# ssh server this node no longer runs. The loop above cannot be relied on for
# that state -- its last scenario may itself be a --no-ssh one -- so restore a
# Tailscale SSH scenario's state, or fabricate a stale key if none was run.
group 'setup-initcpio-tailscale --no-ssh'
restored=''
for sc in "${SCENARIOS[@]}"; do
	if [[ -d $WORK/state.$sc/ssh ]]; then
		rm -rf "$TS_SETUPDIR"
		cp -a "$WORK/state.$sc" "$TS_SETUPDIR"
		restored=$sc
		break
	fi
done
if [[ -z $restored ]]; then
	install -dm700 "$TS_SETUPDIR/ssh"
	printf 'stale\n' >"$TS_SETUPDIR/ssh/ssh_host_ed25519_key"
fi
# Plain, whichever state that was: a sealed one would make each re-run below
# reseal, and this host has no TPM outside the sealed scenarios' own.
sed -i 's/^SEAL=.*/SEAL=""/' "$TS_SETUPDIR/default.env" 2>/dev/null
check 'host keys are in place before the re-run' test -d "$TS_SETUPDIR/ssh"
# A re-run must keep the user's default.env tuning; the marker proves the file
# survived rather than being rewritten with identical content.
echo '# user tuning marker' >>"$TS_SETUPDIR/default.env"
if "$SETUP_HELPER" \
	--hostname="${TS_NODE_NAME}-nossh" \
	--login-server="$SERVER_URL" \
	--authkey="$AUTHKEY" \
	--no-ssh >"$WORK/setup.nossh.log" 2>&1; then
	pass '--no-ssh registers the node'
else
	fail '--no-ssh registers the node' "$(cat "$WORK/setup.nossh.log")"
fi
check '--no-ssh still wrote tailscaled.state' test -s "$TS_SETUPDIR/tailscaled.state"
check 'a re-run keeps an edited default.env' \
	grep -q 'user tuning marker' "$TS_SETUPDIR/default.env"
check_fails '--no-ssh leaves no host keys behind' test -e "$TS_SETUPDIR/ssh"
# 'tailscale up' has no --no-ssh flag, so a pass-through would have failed the
# registration above with "flag provided but not defined".
check_fails '--no-ssh never reached tailscale up' \
	grep -q 'not defined' "$WORK/setup.nossh.log"

# An explicit --tun must update the default.env the run above kept, replacing
# its TUN= line while leaving the user's own edits alone.
if "$SETUP_HELPER" \
	--hostname="${TS_NODE_NAME}-nossh" \
	--login-server="$SERVER_URL" \
	--authkey="$AUTHKEY" \
	--no-ssh --tun >"$WORK/setup.tun.log" 2>&1; then
	pass '--tun re-registers the node'
else
	fail '--tun re-registers the node' "$(cat "$WORK/setup.tun.log")"
fi
check '--tun landed in the kept default.env' \
	grep -qx 'TUN="tailscale0"' "$TS_SETUPDIR/default.env"
check 'the user tuning survived alongside it' \
	grep -q 'user tuning marker' "$TS_SETUPDIR/default.env"
check_fails '--tun never reached tailscale up' \
	grep -q 'not defined' "$WORK/setup.tun.log"
endgroup

# --- sealing a setup that predates sealing -----------------------------------
# A default.env written before sealing existed has no SEAL_PCRS line, and that
# is the file most people run their first --seal against. A bare --seal there
# has to bind to PCR 7, the documented default, and record it.
if has_scenario sealed; then
	group 'a bare --seal on an older default.env binds to PCR 7'
	rm -rf "$TS_SETUPDIR"
	cp -a "$WORK/state.sealed" "$TS_SETUPDIR"
	sed -i '/^SEAL=/d; /^SEAL_PCRS=/d' "$TS_SETUPDIR/default.env"
	rm -f "$TS_SETUPDIR/tailscaled.state.enc" "$TS_SETUPDIR"/ssh/*.enc
	if tpm_start_host sealed; then
		if "$SETUP_HELPER" --seal >"$WORK/seal.bare.log" 2>&1; then
			pass 'a bare --seal seals the older setup'
		else
			fail 'a bare --seal seals the older setup' "$(cat "$WORK/seal.bare.log")"
		fi
		check 'and says which PCRs it bound to' 			grep -q 'sealed to the TPM and PCRs 7' "$WORK/seal.bare.log"
		check 'default.env records PCR 7' 			grep -qx 'SEAL_PCRS="7"' "$TS_SETUPDIR/default.env"
		check 'default.env has SEAL="yes"' 			grep -qx 'SEAL="yes"' "$TS_SETUPDIR/default.env"
		check 'the sealed node key opens with the TPM it was sealed to' 			unseals_to tailscaled.state "$TS_SETUPDIR/tailscaled.state"
		# --check opens the sealed copies, which is how a PCR change since
		# sealing is found before the reboot that would lose the node. The
		# rest of its output is about images and presets this host does not
		# have; only the sealing lines matter here.
		"$SETUP_HELPER" --check >"$WORK/check.sealed.log" 2>&1 || true
		check '--check opens the sealed copies with the TPM' \
			grep -q 'OK .*the sealed copies unseal with the TPM in its current state' "$WORK/check.sealed.log"
		tpm_stop "$(tpm_dir sealed)/host.pid"
		SYSTEMD_TPM2_DEVICE="swtpm:path=$WORK/no-such-tpm" \
			"$SETUP_HELPER" --check >"$WORK/check.shut.log" 2>&1 || true
		check '--check fails when the TPM would not open them' \
			grep -q 'FAIL.*tailscaled.state.enc does not unseal' "$WORK/check.shut.log"
		check_fails 'and does not call them good' \
			grep -q 'the sealed copies unseal' "$WORK/check.shut.log"
		check '--check finds the plain node key where it is' \
			grep -q "OK .*node key present at $TS_SETUPDIR/tailscaled.state\$" "$WORK/check.shut.log"
		mv "$TS_SETUPDIR/tailscaled.state" "$WORK/state.aside"
		"$SETUP_HELPER" --check >"$WORK/check.enconly.log" 2>&1 || true
		mv "$WORK/state.aside" "$TS_SETUPDIR/tailscaled.state"
		check '--check names the sealed copy when that is all there is' \
			grep -q "OK .*as its sealed copy only, at $TS_SETUPDIR/tailscaled.state.enc" "$WORK/check.enconly.log"
	else
		fail 'a software TPM starts for the bare --seal' 'swtpm did not start'
	fi

	# A reseal the TPM refuses must not cost the setup the sealed copies it
	# had: they still open at boot, and the next image build needs them.
	enc_sums() { (cd "$TS_SETUPDIR" && sha256sum tailscaled.state.enc ssh/*.enc); }
	enc_sums >"$WORK/enc.before"
	if SYSTEMD_TPM2_DEVICE="swtpm:path=$WORK/no-such-tpm" \
		"$SETUP_HELPER" --seal >"$WORK/seal.notpm.log" 2>&1; then
		fail 'without a TPM --seal fails' 'it reported success'
	else
		pass 'without a TPM --seal fails'
	fi
	enc_sums >"$WORK/enc.after"
	check 'and leaves every sealed copy as it was' \
		cmp "$WORK/enc.before" "$WORK/enc.after"
	check 'four sealed copies are still there' \
		test "$(wc -l <"$WORK/enc.after")" = 4
	check_fails 'with nothing half-written beside them' \
		bash -c "compgen -G '$TS_SETUPDIR/*.new' || compgen -G '$TS_SETUPDIR/ssh/*.new'"
	endgroup
fi

# --- resealing --------------------------------------------------------------
# A sealed setup that registers again gets a new node key, and the sealed copy
# of the old one must not outlive it: the helper reseals in the same run. Its
# privileged half is driven directly with fresh key material, standing in for
# what a registration would hand it -- the reseal is what is under test, not
# headscale. And when the TPM is gone, the run has to say so and fail rather
# than leave a sealed copy older than the key it should hold.
if has_scenario sealed; then
	group 'a sealed setup reseals what it installs'
	rm -rf "$TS_SETUPDIR"
	cp -a "$WORK/state.sealed" "$TS_SETUPDIR"
	fresh="$WORK/fresh-setup"
	install -dm700 "$fresh/ssh"
	printf '{"fresh":"%s"}\n' "$RANDOM$RANDOM" >"$fresh/tailscaled.state"
	for t in ed25519 ecdsa rsa; do
		cp "$TS_SETUPDIR/ssh/ssh_host_${t}_key" "$fresh/ssh/"
	done
	openssl genpkey -quiet -algorithm ed25519 -out "$fresh/ssh/ssh_host_ed25519_key"
	if tpm_start_host sealed; then
		if "$SETUP_HELPER" --internal-install "$fresh" yes '' >"$WORK/reseal.log" 2>&1; then
			pass 'the privileged install succeeds on a sealed setup'
		else
			fail 'the privileged install succeeds on a sealed setup' "$(cat "$WORK/reseal.log")"
		fi
		check 'the plain node key is the new one' \
			cmp -s "$fresh/tailscaled.state" "$TS_SETUPDIR/tailscaled.state"
		check 'the sealed node key is the new one' \
			unseals_to tailscaled.state "$TS_SETUPDIR/tailscaled.state"
		check 'the sealed host key is the new one' \
			unseals_to tailscaled.ssh_host_ed25519_key "$TS_SETUPDIR/ssh/ssh_host_ed25519_key"
		check 'resealing kept the PCRs from default.env' \
			grep -qx 'SEAL_PCRS=""' "$TS_SETUPDIR/default.env"
		tpm_stop "$(tpm_dir sealed)/host.pid"
	else
		fail 'a software TPM starts for the reseal' 'swtpm did not start'
	fi
	printf '{"fresh":"%s"}\n' "$RANDOM$RANDOM" >"$fresh/tailscaled.state"
	if SYSTEMD_TPM2_DEVICE="swtpm:path=$WORK/no-such-tpm" \
		"$SETUP_HELPER" --internal-install "$fresh" yes '' >"$WORK/reseal-notpm.log" 2>&1; then
		fail 'without a TPM the install fails' 'it reported success'
	else
		pass 'without a TPM the install fails'
	fi
	check 'and says how to recover' \
		grep -q "could not be sealed.*--seal" "$WORK/reseal-notpm.log"
	endgroup
fi

# --- escalation ------------------------------------------------------------
# Everything above runs the helper as root, where xsu_pick returns nothing and
# every escalated call runs bare -- so the sudo and doas paths would otherwise
# ship untested. Register twice as an unprivileged user: once letting the
# helper pick (sudo, present in this container), once forced onto doas via the
# XSU override, which covers that mechanism too. Both must leave root-owned
# state behind and a node registered.
group 'escalation from an unprivileged user'
useradd -m "$ESC_USER" 2>/dev/null || true
if [[ -e /etc/doas.conf ]]; then
	ESC_DOAS_BACKUP=$(mktemp)
	cp -a /etc/doas.conf "$ESC_DOAS_BACKUP"
fi
ESC_SETUP_DONE=1
printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$ESC_USER" >"/etc/sudoers.d/$ESC_USER"
printf 'permit nopass %s as root\n' "$ESC_USER" >>/etc/doas.conf

esc_register() { # label extra-env node
	local label=$1 envs=$2 node=$3
	rm -rf "$TS_SETUPDIR"
	# shellcheck disable=SC2086 # envs is meant to word-split
	if runuser -u "$ESC_USER" -- env $envs "$SETUP_HELPER" \
		--hostname="$node" \
		--login-server="$SERVER_URL" \
		--authkey="$AUTHKEY" \
		--no-ssh >"$WORK/setup.$label.log" 2>&1; then
		pass "$label: the helper succeeds unprivileged"
	else
		fail "$label: the helper succeeds unprivileged" "$(cat "$WORK/setup.$label.log")"
		return 0
	fi
	check "$label: the state landed root-owned" \
		test "$(stat -c %u "$TS_SETUPDIR/tailscaled.state" 2>/dev/null)" = 0
	check "$label: the state directory is root-owned and private" \
		test "$(stat -c %u:%a "$TS_SETUPDIR" 2>/dev/null)" = 0:700
	check "$label: the node registered" node_known "$node"
}

esc_register sudo-pick '' "${TS_NODE_NAME}-esudo"
esc_register doas-forced 'XSU=doas' "${TS_NODE_NAME}-edoas"

# --check is where escalation matters most: the state directory is root-only,
# so an unprivileged run sees nothing except through the same prefix. A valid
# HOOKS= is fabricated the way tests/03-initramfs.sh does, since the
# container's stock configuration knows nothing of the hook; the scenario
# builds below use their own -c configs and never read this file.
# fixtures_init stashed the real configuration; conf_restore below puts it
# back, and fixtures_cleanup does it again on the way out.
printf 'HOOKS=(base systemd sd-network tailscale sd-encrypt filesystems)\n' \
	>/etc/mkinitcpio.conf
rm -rf /etc/mkinitcpio.conf.d
# The elevated half must not be reachable except through escalation.
check_fails 'the internal install flag refuses unprivileged callers' \
	runuser -u "$ESC_USER" -- "$SETUP_HELPER" --internal-install /tmp yes ''
check 'sudo-pick: --check passes unprivileged' \
	runuser -u "$ESC_USER" -- "$SETUP_HELPER" --check
check 'doas-forced: --check passes unprivileged' \
	runuser -u "$ESC_USER" -- env XSU=doas "$SETUP_HELPER" --check
# The elevated re-exec must carry --hostname with it; without that the child
# silently checks the machine's default name instead of the one asked for.
check 'the unprivileged --check keeps an explicit --hostname' \
	bash -c "runuser -u '$ESC_USER' -- '$SETUP_HELPER' --check --hostname=zzz-initrd 2>&1 |
		grep -q zzz-initrd"
esc_cleanup
conf_restore
endgroup

# --- a client on the tailnet ----------------------------------------------
# Userspace networking keeps this working in an unprivileged container: no
# /dev/net/tun, no NET_ADMIN, and reachability comes from `tailscale nc` used as
# an ssh ProxyCommand. Same shape setup-initcpio-tailscale itself uses.
group 'join a client to the tailnet'
tailscaled \
	-state="$WORK/client.state" \
	-socket="$CLIENT_SOCK" \
	-no-logs-no-support \
	-tun=userspace-networking \
	>"$WORK/client.log" 2>&1 &
CLIENT_PID=$!

for _ in $(seq 30); do
	[[ -S $CLIENT_SOCK ]] && break
	kill -0 "$CLIENT_PID" 2>/dev/null || break
	sleep 1
done

# --accept-risk=lose-ssh for the same reason the setup helper passes it: this is
# an isolated daemon with its own socket and state, so it cannot disturb the
# session the suite may be running under.
if tailscale --socket="$CLIENT_SOCK" up \
	--login-server="$SERVER_URL" \
	--authkey="$AUTHKEY" \
	--hostname="$CLIENT_NAME" \
	--accept-risk=lose-ssh >"$WORK/client-up.log" 2>&1; then
	pass 'the ssh client node joined the tailnet'
else
	fail 'the ssh client node joined the tailnet' \
		"$(printf '%s\n%s' "$(cat "$WORK/client-up.log")" "$(tail -20 "$WORK/client.log")")"
fi
endgroup

# --- --check reading the tailnet --------------------------------------------
# --check asks the booted system's tailscale about the initrd node, through the
# default socket. The client above is that system here: pointing the default
# socket at it gives the check a real tailnet with real tags from headscale.
group '--check reads tags and key expiry from the tailnet'
install -d /run/tailscale
ln -sfn "$CLIENT_SOCK" /run/tailscale/tailscaled.sock
for sc in "${SCENARIOS[@]}"; do
	node="${TS_NODE_NAME}-${SC_SUFFIX[$sc]}"
	# The rest of the check looks at this host's configuration, which belongs
	# to whichever scenario ran last; only the tailnet lines matter here.
	"$SETUP_HELPER" --check --hostname="$node" >"$WORK/check-tailnet.$sc.log" 2>&1 || true
	if [[ -n ${SC_TAGGED[$sc]:-} ]]; then
		check "$sc: --check sees the tag" \
			grep -q "OK .*'$node' is tagged tag:initrd" "$WORK/check-tailnet.$sc.log"
		check "$sc: --check sees key expiry disabled for the tagged node" \
			grep -q "OK .*key expiry is disabled for '$node'" "$WORK/check-tailnet.$sc.log"
	else
		check "$sc: --check warns that the node is untagged" \
			grep -q "WARN .*'$node' carries no tag" "$WORK/check-tailnet.$sc.log"
	fi
done
"$SETUP_HELPER" --check --hostname=no-such-initrd >"$WORK/check-tailnet.missing.log" 2>&1 || true
check '--check says when the node is not among the peers' \
	grep -q "WARN .*'no-such-initrd' is not among this tailnet's peers" "$WORK/check-tailnet.missing.log"
rm -f /run/tailscale/tailscaled.sock
endgroup

# --- assertions that need a booted guest ----------------------------------
#
# Set by run_scenario before the ssh assertions run, because `check` takes a
# command rather than a closure.
SSH_SC=''
SSH_IP=''
SSH_KNOWN=''
SSH_MARKER=''
SSH_LOGIN=''
SSH_OPTS=()

# The guest answers ssh, and it is the guest this scenario booted: /proc/cmdline
# carries the bogus root= UUID handed to this QEMU invocation and no other.
ssh_runs_a_command() {
	local deadline=$((SECONDS + SSH_TIMEOUT)) out rc
	while :; do
		out=$(ssh "${SSH_OPTS[@]}" "$SSH_LOGIN@$SSH_IP" cat /proc/cmdline 2>&1)
		rc=$?
		((rc == 0)) && break
		if ((SECONDS >= deadline)); then
			printf '%s\n' "$out"
			return "$rc"
		fi
		sleep 5
	done
	printf '%s\n' "$out"
	[[ $out == *"$SSH_MARKER"* ]]
}

# The whole point of controlling the host key that goes into the image: the
# initrd node is not a stranger to a client that already knows the machine.
# The expected key comes from $WORK/hostkey.<scenario>.pub -- written by the
# registration loop for Tailscale SSH scenarios, and by the dropbear key
# generation for the --no-ssh one. OpenSSH records the offered key during the
# handshake, before authentication, so this stays meaningful even when the
# session itself is refused.
hostkey_is_the_expected_one() {
	local want got
	want=$(ssh-keygen -lf "$WORK/hostkey.$SSH_SC.pub" 2>/dev/null |
		awk '{print $2}')
	got=$(ssh-keygen -lf "$SSH_KNOWN" 2>/dev/null |
		awk '$NF == "(ED25519)" {print $2; exit}')
	printf 'expected %s\nguest offered %s\n' "$want" "${got:-<nothing recorded>}"
	[[ -n $want && $got == "$want" ]]
}

run_scenario() {
	local sc=$1
	local node="${TS_NODE_NAME}-${SC_SUFFIX[$sc]}"
	local img="$WORK/initrd.$sc.img" conf="$WORK/mkinitcpio.$sc.conf"
	local console="$WORK/console.$sc.log" text="$WORK/console.$sc.txt"
	local root=${SC_ROOTDEV[$sc]:-/dev/disk/by-uuid/${SC_ROOT[$sc]}}
	local disk=() tpm=()
	[[ $sc == luks ]] && disk=(-drive "file=$LUKS_IMG,format=raw,if=virtio")
	if is_sealed_sc "$sc"; then
		# shellcheck disable=SC2054 # the commas are QEMU's option syntax
		tpm=(-chardev "socket,id=chrtpm,path=$(tpm_dir "$sc")/qemu.ctrl"
			-tpmdev emulator,id=tpm0,chardev=chrtpm
			-device tpm-tis,tpmdev=tpm0)
	fi

	if [[ -v SC_GUEST_SEAL[$sc] ]]; then
		seal_in_guest "$sc" || return 1
	fi

	group "build the $sc boot image"
	rm -rf "$TS_SETUPDIR"
	cp -a "$WORK/state.$sc" "$TS_SETUPDIR"

	cat >"$conf" <<-EOF
		# The virtio drivers are for the QEMU NIC and the luks scenario's disk;
		# listing them in MODULES both includes and autoloads them. No tun:
		# tailscaled runs with userspace networking, and its absence here is
		# what proves that path needs no kernel module.
		MODULES=(virtio_net virtio_pci virtio_blk)
		BINARIES=()
		FILES=()
		HOOKS=(${SC_HOOKS[$sc]})
		COMPRESSION="cat"
	EOF

	# -D replaces the whole search path, so the stock directory must be named too.
	if mkinitcpio -n -D "$HOOKDIR" -D /usr/lib/initcpio \
		-c "$conf" -k "$KVER" -g "$img" >"$WORK/mkinitcpio.$sc.log" 2>&1; then
		pass "$sc: mkinitcpio builds the boot image"
	else
		fail "$sc: mkinitcpio builds the boot image" "$(tail -40 "$WORK/mkinitcpio.$sc.log")"
		endgroup
		return 1
	fi
	is_sealed_sc "$sc" && assert_image_sealed "$sc" "$img"
	endgroup

	group "boot $sc under QEMU"

	# setup-initcpio-tailscale ran a tailscaled of its own to register the node,
	# and headscale takes a moment to notice that session ending. Waiting for the
	# node to read as offline first is what makes the assertion below meaningful:
	# once it has, coming back online can only be the VM.
	info "waiting for the setup-time session of $node to drop"
	for _ in $(seq 24); do
		node_online "$node" || break
		sleep 5
	done
	if node_online "$node"; then
		fail "$sc: the node is offline before boot" \
			'it still reads online, so the boot assertion would be vacuous'
	else
		pass "$sc: the node is offline before boot"
	fi

	if is_sealed_sc "$sc" && ! tpm_start_qemu "$sc"; then
		fail "$sc: the guest's software TPM starts" 'swtpm did not start'
		endgroup
		return 1
	fi

	info "booting $sc with accel=$ACCEL"

	# No usable root device is provided on purpose. The guest reaches the point
	# where the hook has run and the network is up, and then waits for a root
	# filesystem that never appears -- long enough to observe the node from the
	# control server and log into it.
	qemu-system-x86_64 \
		-accel "$ACCEL" \
		-m 1G -smp 2 \
		-display none -no-reboot \
		-kernel "$KERNEL" \
		-initrd "$img" \
		-append "console=ttyS0 root=$root rw systemd.log_level=info ${SC_APPEND[$sc]}" \
		-netdev user,id=n0 \
		-device virtio-net-pci,netdev=n0 \
		"${disk[@]}" \
		"${tpm[@]}" \
		-serial "file:$console" \
		>"$WORK/qemu.$sc.log" 2>&1 &
	QEMU_PID=$!

	if [[ -n ${SC_OFFLINE[$sc]:-} ]]; then
		assert_stays_offline "$sc" "$node" "$console" "$text"
		kill "$QEMU_PID" 2>/dev/null
		wait "$QEMU_PID" 2>/dev/null
		QEMU_PID=''
		endgroup
		return 0
	fi

	local started=$SECONDS deadline=$((SECONDS + BOOT_TIMEOUT)) online=0
	while ((SECONDS < deadline)); do
		if node_online "$node"; then
			online=1
			break
		fi
		if ! kill -0 "$QEMU_PID" 2>/dev/null; then
			warn "QEMU exited before $node came online"
			break
		fi
		sleep 5
	done

	if ((online)); then
		pass "$sc: the initrd node came online after $((SECONDS - started))s"
	else
		fail "$sc: the initrd node came online" \
			"$(printf 'last 40 lines of console:\n%s' "$(tail -40 "$console" 2>/dev/null)")"
	fi

	# Corroborating evidence from inside the guest, useful when the assertion
	# above fails and the question is how far the boot actually got. systemd
	# colours its console output, and the escape sequences land between "Started"
	# and the unit description, so they have to come out before matching.
	sed -r 's/\x1B\[[0-9;?]*[a-zA-Z]//g; s/\x1B\][^\x07]*(\x07|\x1B\\)//g' \
		"$console" >"$text" 2>/dev/null

	if grep -qE "${SC_CONSOLE[$sc]}" "$text"; then
		pass "$sc: the guest started tailscaled"
	else
		fail "$sc: the guest started tailscaled" \
			"$(printf 'console is %s bytes; last 40 lines (de-escaped):\n%s' \
				"$(stat -c %s "$console" 2>/dev/null || echo missing)" \
				"$(tail -40 "$text" 2>/dev/null)")"
	fi

	if ((online)); then
		assert_ssh "$sc" "$node"
		[[ $sc == systemd ]] && assert_survives_emergency "$sc" "$node" "$console" "$text"
		[[ $sc == luks ]] && assert_unlocks "$sc" "$console" "$text"
	else
		warn "$sc: skipping the ssh assertions; the node never came online"
	fi

	kill "$QEMU_PID" 2>/dev/null
	wait "$QEMU_PID" 2>/dev/null
	QEMU_PID=''
	endgroup
}

# seal_in_guest <scenario> -- the first of a guest-sealed scenario's two boots.
#
# The helper's --seal runs on the machine whose TPM and PCRs the keys are bound
# to, and here that machine is the guest, which has no helper, no root
# filesystem and nobody logged in. So the same systemd-creds call --seal makes
# is made by a hook in a throwaway image (testseal) that holds the plain keys,
# with the PCRs as this guest's firmware leaves them, and the sealed copies come
# back over the console. They are installed into the scenario's state the way
# --seal leaves one, and the image the scenario then boots is built from that
# by the shipped hook, on the same software TPM: if it comes online, a key
# sealed to PCR 7 opened at the next boot.
seal_in_guest() {
	local sc=$1 pcrs=${SC_GUEST_SEAL[$1]} state="$WORK/state.$1"
	local keys="$WORK/testseal.$1" img="$WORK/initrd.$1.seal.img"
	local conf="$WORK/mkinitcpio.$1.seal.conf" console="$WORK/console.$1.seal.log"
	local f name deadline ok=1

	group "seal $sc to PCR $pcrs inside its guest"
	install -dm700 "$keys"
	for f in "$state/tailscaled.state" "$state"/ssh/ssh_host_*_key; do
		[[ -e $f ]] || continue
		name=${f##*/}
		[[ $name == tailscaled.state ]] || name=tailscaled.$name
		install -m600 "$f" "$keys/$name"
	done

	cat >"$conf" <<-EOF
		MODULES=()
		BINARIES=()
		FILES=()
		HOOKS=(base udev testseal)
		COMPRESSION="cat"
	EOF
	if TESTSEAL_DIR="$keys" TESTSEAL_PCRS="$pcrs" mkinitcpio -n -D "$HOOKDIR" -D /usr/lib/initcpio \
		-c "$conf" -k "$KVER" -g "$img" >"$WORK/mkinitcpio.$sc.seal.log" 2>&1; then
		pass "$sc: mkinitcpio builds the sealing image"
	else
		fail "$sc: mkinitcpio builds the sealing image" "$(tail -40 "$WORK/mkinitcpio.$sc.seal.log")"
		endgroup
		return 1
	fi
	rm -rf "$keys"

	if ! tpm_start_qemu "$sc"; then
		fail "$sc: the guest's software TPM starts" 'swtpm did not start'
		endgroup
		return 1
	fi

	# Quiet, so no kernel message lands in the middle of a sealed copy. The
	# root device never appears, which keeps the guest waiting after the hook
	# has printed everything, until it is killed below.
	# shellcheck disable=SC2054 # the commas are QEMU's option syntax
	qemu-system-x86_64 \
		-accel "$ACCEL" \
		-m 1G -smp 2 \
		-display none -no-reboot \
		-kernel "$KERNEL" \
		-initrd "$img" \
		-append "console=ttyS0 quiet loglevel=0 root=/dev/disk/by-uuid/${SC_ROOT[$sc]} rootdelay=$((BOOT_TIMEOUT + 120))" \
		-chardev "socket,id=chrtpm,path=$(tpm_dir "$sc")/qemu.ctrl" \
		-tpmdev emulator,id=tpm0,chardev=chrtpm \
		-device tpm-tis,tpmdev=tpm0 \
		-serial "file:$console" \
		>"$WORK/qemu.$sc.seal.log" 2>&1 &
	QEMU_PID=$!
	deadline=$((SECONDS + BOOT_TIMEOUT))
	while ((SECONDS < deadline)); do
		grep -q '^TESTSEAL-DONE' "$console" 2>/dev/null && break
		kill -0 "$QEMU_PID" 2>/dev/null || break
		sleep 2
	done
	kill "$QEMU_PID" 2>/dev/null
	wait "$QEMU_PID" 2>/dev/null
	QEMU_PID=''
	# swtpm goes when its guest does; the second boot starts it again on the
	# same state, and must not find the first still holding it.
	tpm_stop "$(tpm_dir "$sc")/qemu.pid"

	if grep -q '^TESTSEAL-DONE' "$console" 2>/dev/null; then
		pass "$sc: the guest sealed the keys with its own TPM"
	else
		fail "$sc: the guest sealed the keys with its own TPM" \
			"$(printf 'last 40 lines of console:\n%s' "$(tail -40 "$console" 2>/dev/null)")"
		endgroup
		return 1
	fi
	check_fails "$sc: no key was refused by the guest's TPM" grep '^TESTSEAL-FAILED' "$console"
	# All zeroes would mean nothing measured into the PCR, and a seal against
	# it would prove as little as one against no PCR at all.
	check "$sc: the guest's PCR 7 holds a measurement" \
		grep -Eq '^TESTSEAL-PCR7 [0-9A-Fa-f]*[1-9A-Fa-f][0-9A-Fa-f]*' "$console"

	for f in "$state/tailscaled.state" "$state"/ssh/ssh_host_*_key; do
		[[ -e $f ]] || continue
		name=${f##*/}
		[[ $name == tailscaled.state ]] || name=tailscaled.$name
		(umask 077 && tr -d '\r' <"$console" | sed -n "s/^TESTSEAL $name: //p" >"$f.enc")
		if [[ -s $f.enc ]]; then
			pass "$sc: the console carried a sealed ${f#"$state"/}"
		else
			fail "$sc: the console carried a sealed ${f#"$state"/}" "nothing printed for $name"
			ok=0
		fi
	done
	sed -i '/^SEAL=/d; /^SEAL_PCRS=/d' "$state/default.env"
	printf 'SEAL="yes"\nSEAL_PCRS="%s"\n' "$pcrs" >>"$state/default.env"
	endgroup
	((ok))
}

# The real keys this time, sealed by the real helper: the image built from
# them has to carry the sealed copies and not one plain byte. Every regular
# file in it is compared against the plain node key and host keys.
assert_image_sealed() {
	local sc=$1 img=$2 root="$WORK/root.$1" list f plain leaked=''
	list=$(lsinitcpio -l "$img")
	if grep -qx 'etc/credstore.encrypted/tailscaled.state' <<<"$list"; then
		pass "$sc: the image carries the sealed node key"
	else
		fail "$sc: the image carries the sealed node key" "$(grep -E 'tailscale|credstore' <<<"$list")"
	fi
	install -d "$root"
	(cd "$root" && lsinitcpio -x "$img" >/dev/null)
	while IFS= read -r -d '' f; do
		for plain in "$TS_SETUPDIR/tailscaled.state" "$TS_SETUPDIR"/ssh/ssh_host_*_key; do
			[[ -e $plain ]] || continue
			cmp -s "$f" "$plain" && leaked+="${f#"$root"/} is ${plain##*/}"$'\n'
		done
	done < <(find "$root" -type f -print0)
	if [[ -z $leaked ]]; then
		pass "$sc: no file in the image is a plain key"
	else
		fail "$sc: no file in the image is a plain key" "$leaked"
	fi
	check_fails "$sc: no private key in PEM form anywhere in the image" \
		grep -rqF -- '-----BEGIN PRIVATE KEY-----' "$root"
	rm -rf "$root"
}

# sealedpcr: the keys were sealed against a PCR value the boot has since
# changed, so unsealing has to be refused -- visibly, on the console -- and
# the node must never reach the tailnet. Given the time a good boot takes to
# come online, and some, to prove a negative.
assert_stays_offline() {
	local sc=$1 node=$2 console=$3 text=$4 deadline=$((SECONDS + BOOT_TIMEOUT)) refused=0
	while ((SECONDS < deadline)); do
		sed -r 's/\x1B\[[0-9;?]*[a-zA-Z]//g; s/\x1B\][^\x07]*(\x07|\x1B\\)//g' \
			"$console" >"$text" 2>/dev/null
		if grep -qE "${SC_CONSOLE[$sc]}" "$text"; then
			refused=1
			break
		fi
		kill -0 "$QEMU_PID" 2>/dev/null || break
		sleep 5
	done
	if ((refused)); then
		pass "$sc: the guest refused to unseal with the PCRs changed"
	else
		fail "$sc: the guest refused to unseal with the PCRs changed" \
			"$(printf 'last 40 lines of console:\n%s' "$(tail -40 "$text" 2>/dev/null)")"
	fi
	# A boot that can unseal is online within seconds of this point, so half a
	# minute of watching is ample, and it ends the moment the node shows up.
	local watch=$((SECONDS + 30))
	while ((SECONDS < watch)); do
		node_online "$node" && break
		sleep 5
	done
	check_fails "$sc: the node stays offline" node_online "$node"
	check_fails "$sc: tailscaled never logged in" grep -q 'Switching ipn state Starting -> Running' "$text"
}

# The systemd scenario boots without rootflags=x-systemd.device-timeout=0, so
# it reaches the very failure the README warns about: systemd gives up on the
# root device after 90s and drops the initramfs into emergency mode. Whether
# tailscaled survives that decides whether a user whose boot timed out can
# still get in and rescue it by hand, and the README says which -- so this
# measures it rather than assuming.
assert_survives_emergency() {
	local sc=$1 node=$2 console=$3 text=$4
	local deadline=$((SECONDS + 150)) reached=0

	info "$sc: waiting for the root-device timeout to drop the guest into emergency mode"
	while ((SECONDS < deadline)); do
		sed -r 's/\x1B\[[0-9;?]*[a-zA-Z]//g; s/\x1B\][^\x07]*(\x07|\x1B\\)//g' \
			"$console" >"$text" 2>/dev/null
		if grep -qE 'Reached target Emergency Mode|You are in emergency mode' "$text"; then
			reached=1
			break
		fi
		kill -0 "$QEMU_PID" 2>/dev/null || break
		sleep 5
	done

	if ((!reached)); then
		warn "$sc: the guest never reported emergency mode; skipping the survival assertions"
		return 0
	fi
	pass "$sc: the boot reached emergency mode, as an un-tuned systemd initramfs does"

	# tailscaled is wanted by sysinit.target with DefaultDependencies=no, and
	# emergency.target is started rather than isolated, so the expectation is
	# that it keeps running -- which is only worth stating because the whole
	# point is to find out.
	if node_online "$node"; then
		pass "$sc: the node is still online in emergency mode"
	else
		fail "$sc: the node is still online in emergency mode" \
			"$(printf 'the initrd node dropped off the tailnet when the boot failed:\n%s' \
				"$(tail -20 "$text" 2>/dev/null)")"
		return 0
	fi
	check "$sc: ssh still works in emergency mode" ssh_runs_a_command
}

# Runs a command on the guest over the session assert_ssh set up.
ssh_guest() {
	# shellcheck disable=SC2029 # the arguments are the remote command line
	ssh "${SSH_OPTS[@]}" "$SSH_LOGIN@$SSH_IP" "$@"
}

# An interactive login, fed the given input with pauses in between: each
# argument is either 'sleep:<seconds>' or text typed at the terminal. It is
# what a person at an ssh prompt does, so it gets a pseudo-terminal (-tt) and
# the login shell that comes with one. Prints everything the session wrote.
ssh_login() {
	local o opts=() a
	for o in "${SSH_OPTS[@]}"; do
		[[ $o == -n ]] || opts+=("$o")
	done
	for a; do
		case $a in
		sleep:*) sleep "${a#sleep:}" ;;
		*) printf '%s' "$a" ;;
		esac
	done | timeout 120 ssh -tt "${opts[@]}" "$SSH_LOGIN@$SSH_IP" 2>&1
}

# Tailscale SSH starts an interactive session as a login shell, which is what
# lets /etc/profile point the user at unlock. Unprivileged here (see
# testuser), so the profile only prints its hint -- which is the evidence.
login_mentions_unlock() {
	local out
	out=$(ssh_login sleep:5 $'exit\n')
	printf '%s\n' "$out"
	[[ $out == *"Run 'unlock' to enter the disk passphrase."* ]]
}

# The luks scenario: the volume waits for a passphrase, a root login lands on
# the prompt without being asked, and what it types unlocks the volume.
assert_unlocks() {
	local sc=$1 console=$2 text=$3 out deadline
	local ask=/run/systemd/ask-password

	deadline=$((SECONDS + 90))
	until ssh_guest "ls $ask/ask.*" >/dev/null 2>&1 || ((SECONDS >= deadline)); do
		sleep 5
	done
	check "$sc: a passphrase prompt is pending" ssh_guest "ls $ask/ask.*"
	check_fails "$sc: the volume is still locked" ssh_guest 'test -e /dev/mapper/cryptci'

	# Typed after the prompt is up, then Ctrl-C back to the shell and out --
	# the same keystrokes a person would use.
	out=$(ssh_login sleep:15 "$LUKS_PASS"$'\n' sleep:15 $'\003' sleep:2 $'exit\n')
	printf '%s\n' "$out" >"$WORK/unlock.$sc.txt"
	if [[ $out == *'Answering passphrase prompts'* ]]; then
		pass "$sc: a root login goes straight to unlock"
	else
		fail "$sc: a root login goes straight to unlock" "$out"
	fi
	if [[ $out == *'passphrase for disk'* ]]; then
		pass "$sc: unlock shows the volume's passphrase prompt"
	else
		fail "$sc: unlock shows the volume's passphrase prompt" "$out"
	fi

	deadline=$((SECONDS + 60))
	until ssh_guest 'test -b /dev/mapper/cryptci' 2>/dev/null || ((SECONDS >= deadline)); do
		sleep 5
	done
	if ssh_guest 'test -b /dev/mapper/cryptci' 2>/dev/null; then
		pass "$sc: the passphrase typed over ssh unlocked the volume"
	else
		sed -r 's/\x1B\[[0-9;?]*[a-zA-Z]//g; s/\x1B\][^\x07]*(\x07|\x1B\\)//g' \
			"$console" >"$text" 2>/dev/null
		fail "$sc: the passphrase typed over ssh unlocked the volume" \
			"$(printf 'session:\n%s\nlast 30 lines of console:\n%s' "$out" "$(tail -30 "$text")")"
	fi
}

assert_ssh() {
	local sc=$1 node=$2 ip
	ip=$(node_ip "$node")
	if [[ -z $ip ]]; then
		fail "$sc: headscale reports a tailnet address for $node" \
			"$(hs nodes list 2>&1 | tail -10)"
		return 0
	fi

	SSH_SC=$sc
	SSH_IP=$ip
	SSH_KNOWN="$WORK/known_hosts.$sc"
	SSH_MARKER=${SC_ROOT[$sc]}
	# Nothing here may consult the caller's ssh configuration, agent or keys.
	# Tailscale SSH authorises by tailnet identity, so those scenarios shut
	# pubkey auth off entirely; the dropbear scenario is the opposite -- it
	# authorises by exactly one key, the throwaway one this run generated.
	SSH_OPTS=(
		-n
		-F /dev/null
		-o BatchMode=yes
		-o IdentityAgent=none
		-o StrictHostKeyChecking=accept-new
		-o UserKnownHostsFile="$SSH_KNOWN"
		-o GlobalKnownHostsFile=/dev/null
		-o ConnectTimeout=20
		-o "ProxyCommand=tailscale --socket=$CLIENT_SOCK nc %h %p"
	)
	if is_dropbear_sc "$sc"; then
		# Root, not $SSH_USER: dropbear requires the authorized_keys path to be
		# owned by the login user, and mkinitcpio squashes image files to uid 0.
		# See tests/initcpio/install/testdropbear.
		SSH_LOGIN=root
		SSH_OPTS+=(
			-o PubkeyAuthentication=yes
			-o IdentitiesOnly=yes
			-i "$WORK/dropbear_client_key"
		)
	else
		SSH_LOGIN=$SSH_USER
		SSH_OPTS+=(-o PubkeyAuthentication=no)
	fi
	info "$sc: reaching $node at $ip over the tailnet"

	check "$sc: ssh runs a command inside the initramfs" ssh_runs_a_command
	check "$sc: the ssh host key is the expected one" \
		hostkey_is_the_expected_one
	is_dropbear_sc "$sc" ||
		check "$sc: a Tailscale SSH login is told about unlock" login_mentions_unlock
}

# --- boot -----------------------------------------------------------------
ACCEL=tcg
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
	ACCEL=kvm
else
	warn 'no usable /dev/kvm; falling back to TCG emulation (slower)'
fi

# Kept in $WORK and handed to the hook via TESTNET_CONFIG rather than written
# to /etc/systemd/network: with ALLOW_UNSAFE=1 this script can be run on a real
# host, where leaving a DHCP .network file behind would persistently affect
# systemd-networkd.
TESTNET_CONFIG="$WORK/10-ci.network"
export TESTNET_CONFIG
cat >"$TESTNET_CONFIG" <<-'EOF'
	[Match]
	Name=en* eth*

	[Network]
	DHCP=yes
EOF

# Throwaway key material for the dropbear scenario: a dropbear-format host key
# the testdropbear hook copies into the image, and an OpenSSH client keypair
# whose public half becomes the image's authorized_keys. Both exist only for
# this run; the host key's public half is what the ssh assertions compare the
# offered key against, same as the Tailscale SSH scenarios.
if uses_dropbear; then
	dropbearkey -t ed25519 -f "$WORK/dropbear_host_key" >/dev/null 2>&1
	dropbearkey -y -f "$WORK/dropbear_host_key" 2>/dev/null |
		grep '^ssh-ed25519' >"$WORK/dropbear_host_key.pub"
	[[ -s $WORK/dropbear_host_key.pub ]] || die 'could not derive the dropbear host public key'
	ssh-keygen -q -t ed25519 -N '' -f "$WORK/dropbear_client_key"
	export TESTDROPBEAR_HOSTKEY="$WORK/dropbear_host_key"
	export TESTDROPBEAR_AUTHKEYS="$WORK/dropbear_client_key.pub"
	# Every dropbear scenario bakes the same throwaway host key into its image.
	for sc in "${SCENARIOS[@]}"; do
		is_dropbear_sc "$sc" && cp "$WORK/dropbear_host_key.pub" "$WORK/hostkey.$sc.pub"
	done
fi

# The luks scenario's disk: a LUKS2 header and nothing else, since the test
# only needs the volume to unlock. PBKDF2 at its floor keeps the key derivation
# instant under TCG, where argon2's default memory cost would not be.
LUKS_PASS='initrd-unlock-test'
LUKS_IMG="$WORK/luks.img"
if has_scenario luks; then
	truncate -s 32M "$LUKS_IMG"
	if printf '%s' "$LUKS_PASS" | cryptsetup luksFormat -q --type luks2 \
		--uuid "${SC_ROOT[luks]}" --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
		--key-file - "$LUKS_IMG" >"$WORK/luksformat.log" 2>&1; then
		pass 'luks: the test volume is formatted'
	else
		fail 'luks: the test volume is formatted' "$(cat "$WORK/luksformat.log")"
	fi
fi

for sc in "${SCENARIOS[@]}"; do
	run_scenario "$sc"
done

summary
