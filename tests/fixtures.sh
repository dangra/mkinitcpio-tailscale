#!/usr/bin/env bash
# Fixture management for tests that exercise the install hook.
#
# The install hook hardcodes /etc/initcpio/tailscale with no override, so tests
# have to write there for real. On a developer machine that directory holds a
# live Tailscale node key, so `fixtures_init` refuses to run outside a container
# unless ALLOW_UNSAFE=1, and always moves any pre-existing directory aside and
# restores it on exit.
#
# shellcheck shell=bash

TS_SETUPDIR=/etc/initcpio/tailscale
FIXTURE_BACKUP=''
FIXTURE_SRC=''

in_container() {
	[[ -e /run/.containerenv || -e /.dockerenv ]] && return 0
	[[ -n ${GITHUB_ACTIONS:-} && -n ${container:-} ]] && return 0
	local virt
	virt=$(systemd-detect-virt -c 2>/dev/null) && [[ $virt != none ]]
}

# The mkinitcpio configuration is host state too: these tests fabricate HOOKS=
# arrays to drive the hook and the doctor, and on a real host (ALLOW_UNSAFE=1)
# what was there has to come back -- drop-ins included, since that is where a
# modern install keeps HOOKS=.
CONF_BACKUP=''

conf_stash() {
	CONF_BACKUP=$(mktemp -d)
	[[ -e /etc/mkinitcpio.conf ]] && cp -a /etc/mkinitcpio.conf "$CONF_BACKUP/conf"
	[[ -d /etc/mkinitcpio.conf.d ]] && cp -a /etc/mkinitcpio.conf.d "$CONF_BACKUP/conf.d"
	return 0
}

# Idempotent, so a test can put the configuration back mid-run and the exit
# path can do it again without a second stash.
conf_restore() {
	[[ -n $CONF_BACKUP ]] || return 0
	rm -rf /etc/mkinitcpio.conf.d
	if [[ -e $CONF_BACKUP/conf ]]; then
		cp -a "$CONF_BACKUP/conf" /etc/mkinitcpio.conf
	else
		rm -f /etc/mkinitcpio.conf
	fi
	[[ -d $CONF_BACKUP/conf.d ]] && cp -a "$CONF_BACKUP/conf.d" /etc/mkinitcpio.conf.d
	return 0
}

fixtures_init() {
	if [[ ${ALLOW_UNSAFE:-0} != 1 ]] && ! in_container; then
		die "refusing to run outside a container: this would clobber $TS_SETUPDIR (your real node key).
       Use tests/container.sh, or set ALLOW_UNSAFE=1 if you really mean it."
	fi
	[[ $(id -u) == 0 ]] || die 'fixtures require root'

	# Stash any real configuration and put it back however we exit.
	if [[ -e $TS_SETUPDIR ]]; then
		FIXTURE_BACKUP=$(mktemp -d)
		mv "$TS_SETUPDIR" "$FIXTURE_BACKUP/tailscale"
		warn "moved existing $TS_SETUPDIR aside; it will be restored on exit"
	fi
	FIXTURE_SRC=$(mktemp -d)
	conf_stash
	trap fixtures_cleanup EXIT
}

fixtures_cleanup() {
	local rc=$?
	rm -rf "$TS_SETUPDIR"
	if [[ -n $FIXTURE_BACKUP ]]; then
		mv "$FIXTURE_BACKUP/tailscale" "$TS_SETUPDIR"
		rm -rf "$FIXTURE_BACKUP"
	fi
	[[ -n $FIXTURE_SRC ]] && rm -rf "$FIXTURE_SRC"
	conf_restore
	[[ -n $CONF_BACKUP ]] && rm -rf "$CONF_BACKUP"
	CONF_BACKUP=''
	return $rc
}

# fixtures_write [--ssh]
#
# Populates $TS_SETUPDIR the way setup-initcpio-tailscale would, and keeps a
# pristine copy under $FIXTURE_SRC so tests can byte-compare what ended up in
# the image against what went in.
fixtures_write() {
	local with_ssh=0
	[[ ${1:-} == --ssh ]] && with_ssh=1

	rm -rf "$TS_SETUPDIR" "${FIXTURE_SRC:?}"/*
	install -dm700 "$TS_SETUPDIR"

	# Shape mimics a real tailscaled state file; the hook only requires that it
	# be readable and non-empty, but using plausible content keeps failures legible.
	printf '{"_machinekey":"privkey:%064d","_profiles":"[]"}\n' 1 >"$FIXTURE_SRC/tailscaled.state"
	printf 'PORT="41641"\nFLAGS=""\n' >"$FIXTURE_SRC/default.env"
	# Same modes setup-initcpio-tailscale installs: the node key to root only,
	# the settings file readable.
	install -m600 -t "$TS_SETUPDIR" "$FIXTURE_SRC/tailscaled.state"
	install -m644 -t "$TS_SETUPDIR" "$FIXTURE_SRC/default.env"

	if ((with_ssh)); then
		# The same three keys the setup helper's tailscaled generates, in the
		# same PKCS#8 PEM format (ssh/tailssh/hostkeys.go upstream), private
		# halves only: tailscaled derives the public keys itself.
		install -dm700 "$FIXTURE_SRC/ssh"
		openssl genpkey -quiet -algorithm ed25519 \
			-out "$FIXTURE_SRC/ssh/ssh_host_ed25519_key"
		openssl genpkey -quiet -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
			-out "$FIXTURE_SRC/ssh/ssh_host_ecdsa_key"
		openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
			-out "$FIXTURE_SRC/ssh/ssh_host_rsa_key"
		install -dm700 "$TS_SETUPDIR/ssh"
		install -m600 -t "$TS_SETUPDIR/ssh" "$FIXTURE_SRC/ssh/"ssh_host_*_key
	fi
}

# fixtures_seal
#
# Turns the fixture into a sealed setup, the way 'setup-initcpio-tailscale
# --seal' leaves one: SEAL= in default.env and a <file>.enc next to the node
# key and every host key. The install hook only copies sealed files, so they
# stand in as random bytes here; tests/04-boot.sh seals for real, against a
# software TPM. Pristine copies go to $FIXTURE_SRC as with the plain files.
fixtures_seal() {
	local f rel
	printf 'SEAL="yes"\nSEAL_PCRS="7"\n' >>"$FIXTURE_SRC/default.env"
	printf 'SEAL="yes"\nSEAL_PCRS="7"\n' >>"$TS_SETUPDIR/default.env"
	for f in "$TS_SETUPDIR/tailscaled.state" "$TS_SETUPDIR"/ssh/ssh_host_*_key; do
		[[ -e $f ]] || continue
		rel=${f#"$TS_SETUPDIR"/}
		head -c 512 /dev/urandom >"$FIXTURE_SRC/$rel.enc"
		install -m600 "$FIXTURE_SRC/$rel.enc" "$f.enc"
	done
}
