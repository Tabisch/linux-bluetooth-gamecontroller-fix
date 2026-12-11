#!/bin/bash
# Make sure the patched bluetooth.ko is built, installed and preferred for a
# kernel, and (with --reload) actually loaded.
#
# install.sh runs this once; bt-l2cap-encrypt-fix.service runs it on every
# boot after the network is up. That catches kernel updates where the DKMS
# build could not run or failed while dnf installed the kernel, for example
# GNOME Software offline updates (no network, so no kernel source download)
# or a kernel-devel package that wasn't installed with the new kernel.
#
# Usage: ensure.sh [--reload] [--kernel <release>]
set -uo pipefail

NAME=bt-l2cap-encrypt-fix
DEPMOD_CONF=/etc/depmod.d/$NAME.conf
KVER=$(uname -r)
RELOAD=0

while (($#)); do
	case $1 in
	--reload) RELOAD=1 ;;
	--kernel) KVER=${2:?}; shift ;;
	*) echo "usage: $0 [--reload] [--kernel <release>]" >&2; exit 2 ;;
	esac
	shift
done

log() { echo "$NAME: $*"; }

src=$(ls -d /usr/src/"$NAME"-* 2>/dev/null | sort -V | tail -n1)
if [[ -z $src ]]; then
	log "not registered with DKMS (run install.sh); nothing to do"
	exit 0
fi
VERSION=${src##*/"$NAME"-}

installed() {
	dkms status "$NAME/$VERSION" -k "$KVER" 2>/dev/null | grep -q ': installed'
}

if ! installed; then
	log "patched module not installed for $KVER, building it now"
	if [[ ! -e /lib/modules/$KVER/build ]]; then
		log "kernel-devel for $KVER is missing, installing it"
		dnf install -y "kernel-devel-$KVER" ||
			{ log "could not install kernel-devel-$KVER"; exit 1; }
	fi
	if ! dkms build "$NAME/$VERSION" -k "$KVER"; then
		log "build failed; see /var/lib/dkms/$NAME/$VERSION/build/make.log"
		exit 1
	fi
	dkms install "$NAME/$VERSION" -k "$KVER" --force || exit 1
fi

# Make sure depmod prefers the DKMS copy over the stock module, whatever
# directory this DKMS version installs into.
path=$(find "/lib/modules/$KVER" -path "*/kernel/net/bluetooth" -prune -o \
	-name 'bluetooth.ko*' -print 2>/dev/null | head -n1)
if [[ -z $path ]]; then
	log "DKMS reports the module installed, but no patched bluetooth.ko was found for $KVER"
	exit 1
fi
dir=$(dirname "${path#/lib/modules/$KVER/}")
want="override bluetooth * ${dir%%/*}"
if [[ $(cat "$DEPMOD_CONF" 2>/dev/null) != "$want" ]]; then
	echo "$want" >"$DEPMOD_CONF"
fi
if [[ $(modinfo -k "$KVER" -n bluetooth 2>/dev/null) != "$path" ]]; then
	depmod -a "$KVER"
fi
log "using $(modinfo -k "$KVER" -n bluetooth)"

# Only the running kernel can be reloaded.
[[ $RELOAD == 1 && $KVER == "$(uname -r)" ]] || exit 0
[[ -r /sys/module/bluetooth/srcversion ]] || exit 0
if [[ $(cat /sys/module/bluetooth/srcversion) == "$(modinfo -k "$KVER" -F srcversion bluetooth)" ]]; then
	exit 0
fi

log "the stock module is loaded, swapping in the patched one"
mods=()
collect() {
	local m=$1 h
	for h in /sys/module/"$m"/holders/*; do
		[[ -e $h ]] && collect "$(basename "$h")"
	done
	mods+=("$m")
}
collect bluetooth
systemctl stop bluetooth.service 2>/dev/null || true
for m in "${mods[@]}"; do
	modprobe -r "$m" 2>/dev/null || rmmod "$m" 2>/dev/null || true
done
if [[ -d /sys/module/bluetooth ]]; then
	log "could not unload the old bluetooth module (still in use); it will be used after the next reboot"
fi
for m in "${mods[@]}"; do modprobe "$m" 2>/dev/null || true; done
modprobe btusb 2>/dev/null || true
systemctl start bluetooth.service 2>/dev/null || true
log "loaded srcversion $(cat /sys/module/bluetooth/srcversion 2>/dev/null || echo none)"
