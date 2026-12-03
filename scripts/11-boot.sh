#!/usr/bin/env bash
# 11-boot.sh - bring the card up at boot, IF one is connected. Run by
# egpu-boot.service (installed by setup.sh); `sudo egpu-boot` runs the same
# thing by hand.
#
# "Cold-hot" mode: the card is cold-plugged (enclosure connected at power-on),
# but still brought up the hot-plug way - a moment after the system is up, by
# run.sh, because the BAR/window setup and the link cap have to happen before
# the driver binds. Nothing here touches PCI before that.
#
# NO CARD, NO HARM: if no external GPU shows up within EGPU_BOOT_WAIT seconds the
# script says so and exits 0. It never delays the boot: the unit does not block
# multi-user.target or the display manager, it only waits in the background.
#
# What it does, in order:
#   1. kill switch        "egpu.skip" on the kernel command line -> do nothing
#   2. already up         driver loaded and nvidia-smi answers -> do nothing
#   3. wait for the card  a display controller behind a Thunderbolt/USB4 tunnel
#                         (the tunnel appears when bolt authorises the enclosure,
#                         a few seconds after boot)
#   4. run.sh $EGPU_BOOT_ARGS
#
# CONFIGURATION (optional) - /etc/default/egpu-boot, sourced as shell:
#   EGPU_BOOT_ARGS="--primary-gpu"   run.sh flags. The default installs the udev
#                                    tag that makes the card the compositor's
#                                    primary GPU; it does NOT restart the session
#                                    (any flag suppresses run.sh's defaults), so
#                                    the next login picks it up. Use "--plain" to
#                                    only bring the card up. Do NOT put
#                                    --restart-ui here unless nobody can be logged
#                                    in: it would kill a session on a slow boot.
#   EGPU_BOOT_WAIT=30                seconds to wait for the card to appear
#   GPU=0000:0a:00.0                 pin the card when there are several
#
# IF A BOOT EVER HANGS HERE: at the GRUB menu press e and append egpu.skip to the
# linux line (this boot only), or:  sudo systemctl disable egpu-boot.service
#
# USAGE:  sudo egpu-boot            # same as the boot service, by hand

set -uo pipefail
SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/egpu-lib.sh
source "$SELFDIR/../lib/egpu-lib.sh"

case ${1:-} in -h|--help) egpu_usage "$0"; exit 0 ;; esac

egpu_require_root "$@"

EGPU_BOOT_ARGS=${EGPU_BOOT_ARGS:---primary-gpu}
EGPU_BOOT_WAIT=${EGPU_BOOT_WAIT:-30}
CONF=/etc/default/egpu-boot
# shellcheck disable=SC1090
[[ -r $CONF ]] && source "$CONF"
export GPU   # pinned card, if the config sets one

say() { echo "egpu-boot: $*"; }

if grep -qw 'egpu\.skip' /proc/cmdline; then
    say "egpu.skip on the kernel command line - doing nothing"
    exit 0
fi

if [[ -d /sys/module/nvidia ]] && nvidia-smi >/dev/null 2>&1; then
    say "the card is already up - nothing to do"
    exit 0
fi

deadline=$(( SECONDS + EGPU_BOOT_WAIT ))
while :; do
    cand=$(egpu_candidates)
    [[ -n $cand ]] && break
    if (( SECONDS >= deadline )); then
        say "no external GPU within ${EGPU_BOOT_WAIT}s - nothing to do"
        exit 0
    fi
    sleep 1
done

say "found: $(head -1 <<<"$cand" | cut -d'|' -f1,3 | tr '|' ' ')"
# Let the tunnel finish enumerating before the subtree is removed and rescanned.
sleep 3

say "run.sh $EGPU_BOOT_ARGS"
# shellcheck disable=SC2086
exec "$EGPU_ROOT/run.sh" $EGPU_BOOT_ARGS
