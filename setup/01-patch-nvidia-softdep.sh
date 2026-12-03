#!/usr/bin/env bash
# 01-patch-nvidia-softdep.sh - make "install nvidia /bin/false" effective again
# by removing the driver's own MODULE_SOFTDEP from the DKMS source and
# rebuilding.
#
# WHY
#
# nvidia 620.x declares, in nvidia/libspdm_internal_crypt_lib.c,
#     MODULE_SOFTDEP("pre: ecdh_generic ecdsa_generic hmac ...");
# kmod 34.x skips a module's "install" command whenever that module has a
# softdep (pre or post, from modules.softdep or from modprobe.d). So
# "modprobe nvidia" then runs insmod nvidia.ko instead of /bin/false, and
# nothing in modprobe.d can undo that - only removing the softdep can.
# 01-check.sh section 4a reports this as "nvidia autoload is NOT blocked".
#
# WHAT THE SOFTDEP WAS FOR
#
# It only preloads the kernel crypto modules used by LKCA/SPDM (attestation on
# confidential-compute datacenter GPUs). A GeForce does not use it.
#
# WHAT THIS DOES (idempotent)
#
#   1. finds the DKMS source of the installed nvidia version under /usr/src
#   2. keeps a .orig copy and deletes the MODULE_SOFTDEP statement
#   3. dkms build + install --force for the running kernel (--all-kernels: for
#      every kernel dkms has the module for)
#   4. verifies: modinfo shows no softdep, and a dry-run modprobe now resolves
#      to "install /bin/false"
#
# A driver package update brings back a fresh /usr/src tree: run this again.
#
# With the source already patched AND the installed module free of a softdep
# there is nothing to do and nothing is rebuilt (--force rebuilds anyway). That
# makes it cheap to call from setup.sh every time.
#
# LIVES IN setup/, NOT scripts/: the numbered scripts in scripts/ are run.sh's
# pipeline and run.sh never calls this. The numbers here are setup.sh's own
# order. Its one caller is setup.sh.
#
# Usage: sudo ./setup/01-patch-nvidia-softdep.sh [--all-kernels] [--force]

set -uo pipefail

SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/egpu-lib.sh
source "$SELFDIR/../lib/egpu-lib.sh"

ALL=0; FORCE=0
for a in "$@"; do case $a in
    --all-kernels) ALL=1 ;;
    --force)       FORCE=1 ;;
    -h|--help) sed -n '2,/^set -/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "Unknown argument: $a" >&2; exit 1 ;;
esac; done

(( EUID == 0 )) || { echo "run as root: sudo $0 $*" >&2; exit 1; }
command -v dkms >/dev/null || { echo "dkms not installed" >&2; exit 1; }

# The version dkms tracks for the running kernel (modinfo would say the same,
# but dkms is the thing we are about to drive).
RUN=$(uname -r)
VER=$(dkms status nvidia 2>/dev/null | sed -n "s|^nvidia/\([^,]*\), $RUN,.*installed.*|\1|p" | head -1)
[[ -n $VER ]] || { echo "dkms has no installed nvidia module for $RUN" >&2; exit 1; }
SRC=/usr/src/nvidia-$VER
F=$SRC/nvidia/libspdm_internal_crypt_lib.c
[[ -f $F ]] || { echo "missing $F" >&2; exit 1; }

if (( ! FORCE )) && ! grep -q 'MODULE_SOFTDEP(' "$F" \
   && [[ -z $(modinfo -k "$RUN" -F softdep nvidia 2>/dev/null) ]]; then
    ok "nvidia $VER: source patched and the module for $RUN has no softdep - nothing to do"
    exit 0
fi

hdr "1. Patch $F"
if grep -q 'MODULE_SOFTDEP' "$F"; then
    [[ -e $F.orig ]] || cp -p "$F" "$F.orig"
    # The statement spans two lines: MODULE_SOFTDEP("..."\n "...");
    perl -0pi -e 's/MODULE_SOFTDEP\(.*?\);\n/\/* egpu: MODULE_SOFTDEP removed - it makes kmod ignore "install nvidia \/bin\/false" *\/\n/s' "$F"
    grep -q 'MODULE_SOFTDEP(' "$F" && { echo "patch did not apply" >&2; exit 1; }
    ok "MODULE_SOFTDEP removed (original kept as $F.orig)"
else
    ok "already patched"
fi

hdr "2. Rebuild with dkms"
if (( ALL )); then
    mapfile -t KERNELS < <(dkms status nvidia/"$VER" | sed -n 's|^nvidia/[^,]*, \([^,]*\),.*|\1|p' | sort -u)
else
    KERNELS=("$RUN")
fi
rc=0
for k in "${KERNELS[@]}"; do
    info "kernel $k"
    if dkms build -m nvidia -v "$VER" -k "$k" --force && dkms install -m nvidia -v "$VER" -k "$k" --force; then
        ok "built and installed for $k"
    else
        bad "dkms failed for $k"; rc=1
    fi
done
depmod -a "$RUN"

hdr "3. Verify"
if [[ -n $(modinfo -k "$RUN" -F softdep nvidia 2>/dev/null) ]]; then
    bad "installed nvidia.ko still declares a softdep"; rc=1
else
    ok "nvidia.ko for $RUN declares no softdep"
fi
if modprobe -n -v nvidia 2>&1 | grep -q '^install /bin/false'; then
    ok "modprobe nvidia now resolves to install /bin/false"
else
    bad "modprobe nvidia still resolves to insmod:"
    modprobe -n -v nvidia 2>&1 | cut -c1-120 | sed 's/^/      /'
    rc=1
fi
info "nothing was loaded; 'lsmod | grep nvidia' should still be empty"
exit $rc
