#!/usr/bin/env bash
# egpu-boot.sh - bring the card up at boot, BEFORE the login screen, IF one is
# connected. Run by egpu-boot.service (installed by setup.sh); `sudo egpu-boot`
# runs the same thing by hand.
#
# "Cold-hot" start: the enclosure is connected at power-on, but the card is
# brought up the hot-plug way - by run.sh, a few seconds into userspace - because
# the BAR/window setup and the link cap have to happen before the driver binds.
# The unit is ordered Before=display-manager.service, so by the time the login
# screen appears the card is up and already the primary GPU: no session restart.
#
# NO CARD, NO DELAY: the display manager waits for this script, so it must be
# quick when there is nothing to wait for. It recognises the enclosure by its
# Thunderbolt unique_id, which is in sysfs from the first second of the boot,
# long before the PCIe tunnel exists:
#
#   no learned/configured id is present   -> exit at once (cable out, enclosure
#                                            off, or only a dock connected)
#   the id is present                     -> wait up to EGPU_BOOT_WAIT s for the
#                                            card to appear, then run.sh
#   nothing learned yet (first boot)      -> wait for any card, as above; the id of
#                                            the enclosure is learned from where
#                                            the card is found
#
# The learned ids live in /var/lib/egpu-boot/tb-uuids. EGPU_TB_UUID in the config
# overrides them. Managing the learned id:
#   sudo egpu-boot --refresh   the enclosure is connected and the card is on the
#                              bus: REPLACE the learned id with this enclosure's.
#                              Error (exit 1) if no card is found, or nothing
#                              identifiable sits behind it. Does not bring the
#                              card up. Use it after changing the enclosure.
#   sudo egpu-boot --clean     forget the learned id. The next boot with a card
#                              learns it again (and waits up to EGPU_BOOT_WAIT s
#                              once, for any card).
#   sudo egpu-boot --check-link  read-only: print the link status of the card and
#                              of every bridge up to the root port, then wait up to
#                              5 s for it to hold still for 1 s. Exit 0 = steady,
#                              1 = not steady / no card. Loads nothing. This is the
#                              same test run.sh makes right before loading the driver.
#
# What it does, in order:
#   1. kill switch        "egpu.skip" on the kernel command line -> do nothing
#   2. already up         driver loaded and nvidia-smi answers -> do nothing
#   3. is the enclosure here?  see above
#   4. wait for the card  a display controller behind a Thunderbolt/USB4 tunnel
#                         (it appears when bolt authorises the enclosure)
#   5. run.sh $EGPU_BOOT_ARGS
#
# A failure never keeps the machine from booting: the unit is ordered, not
# required, by the display manager, and has a time limit.
#
# CONFIGURATION (optional) - /etc/default/egpu-boot, sourced as shell:
#   EGPU_BOOT_ARGS="--primary-gpu"   run.sh flags. The default makes the card the
#                                    compositor's primary GPU (no session restart
#                                    is needed: nothing is running yet). "--plain"
#                                    = only bring the card up. Do not add
#                                    --restart-ui, there is nothing to restart.
#   EGPU_BOOT_WAIT=30                seconds to wait for the card to appear
#   EGPU_TB_UUID="..."               Thunderbolt unique_id(s) of the enclosure
#                                    (see /sys/bus/thunderbolt/devices/*/unique_id)
#   GPU=0000:0a:00.0                 pin the card when there are several
#
# IF A BOOT EVER HANGS HERE: at the GRUB menu press e and append egpu.skip to the
# linux line (this boot only), or:  sudo systemctl disable egpu-boot.service
#
# USAGE:  sudo egpu-boot            # same as the boot service, by hand
#         sudo egpu-boot --refresh  # replace the learned enclosure with the connected one
#         sudo egpu-boot --clean    # forget the learned enclosure
#         sudo egpu-boot --check-link  # is the link to the card steady? (read-only)

set -uo pipefail
SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/egpu-lib.sh
source "$SELFDIR/../lib/egpu-lib.sh"

MODE=boot
case ${1:-} in
    "")        ;;
    -h|--help) egpu_usage "$0"; exit 0 ;;
    --refresh) MODE=refresh ;;
    --clean)   MODE=clean ;;
    --check-link) MODE=check-link ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
esac
(( $# <= 1 )) || { echo "Too many arguments" >&2; exit 2; }

egpu_require_root "$@"

EGPU_BOOT_ARGS=${EGPU_BOOT_ARGS:---primary-gpu}
EGPU_BOOT_WAIT=${EGPU_BOOT_WAIT:-30}
EGPU_TB_UUID=${EGPU_TB_UUID:-}
CONF=/etc/default/egpu-boot
STATE_DIR=${EGPU_BOOT_STATE_DIR:-/var/lib/egpu-boot}
LEARNED=$STATE_DIR/tb-uuids
TB=/sys/bus/thunderbolt/devices
# shellcheck disable=SC1090
[[ -r $CONF ]] && source "$CONF"
export GPU   # pinned card, if the config sets one

say() { echo "egpu-boot: $*"; }

# unique_ids of every Thunderbolt device present right now
tb_present() { cat "$TB"/*/unique_id 2>/dev/null; }

# unique_ids of the peripherals in the Thunderbolt domain behind the card's
# root port (the host router, N-0, is not one of them).
tb_behind_card() {
    local rp dom n d
    rp=$(readlink -f "/sys/bus/pci/devices/$EGPU_ROOT_PORT" 2>/dev/null) || return 0
    for dom in "$TB"/domain*; do
        [[ -e $dom ]] || continue
        [[ $(readlink -f "$dom") == "$rp"/* ]] || continue
        n=${dom##*/domain}
        for d in "$TB/$n"-*; do
            [[ -e $d && $d != "$TB/$n-0" ]] && cat "$d/unique_id" 2>/dev/null
        done
    done
}

# The enclosure behind the card that is on the bus now: prints its ids, or an
# error to stderr and returns 1.
enclosure_ids() {
    local ids
    if [[ -z $(egpu_candidates) ]] || ! egpu_resolve "${GPU:-}" >/dev/null 2>&1; then
        echo "egpu-boot: no external GPU found - connect and power on the enclosure first" >&2
        return 1
    fi
    ids=$(tb_behind_card | sort -u | tr '\n' ' ')
    ids=${ids% }
    if [[ -z $ids ]]; then
        echo "egpu-boot: found the card ($EGPU_GPU), but no Thunderbolt device behind it to identify" >&2
        echo "           (is it on a Thunderbolt/USB4 port? see /sys/bus/thunderbolt/devices)" >&2
        return 1
    fi
    printf '%s\n' "$ids"
}

case $MODE in
check-link)
    if [[ -z $(egpu_candidates) ]] || ! egpu_resolve "${GPU:-}" >/dev/null 2>&1; then
        echo "egpu-boot: no external GPU found - connect and power on the enclosure first" >&2
        exit 1
    fi
    say "link from $EGPU_GPU up to the root port:"
    egpu_check_link "$EGPU_GPU"
    t0=$EPOCHREALTIME
    if egpu_card_ready "$EGPU_GPU" 5 10; then
        say "steady for 1 s (reached after $(printf '%.1f' "$(bc -l <<<"$EPOCHREALTIME - $t0")") s) - ready"
        exit 0
    fi
    say "NOT steady within 5 s - a driver load now is not safe. Current state:"
    egpu_check_link "$EGPU_GPU"
    exit 1
    ;;
clean)
    if [[ -e $LEARNED ]]; then
        old=$(cat "$LEARNED" 2>/dev/null)
        rm -f "$LEARNED" && say "forgot the enclosure ($old)"
    else
        say "nothing learned - nothing to remove"
    fi
    [[ -n $EGPU_TB_UUID ]] && say "note: EGPU_TB_UUID=\"$EGPU_TB_UUID\" is set in $CONF and still applies"
    exit 0
    ;;
refresh)
    new=$(enclosure_ids) || exit 1
    old=$(tr -s ' \n' ' ' < "$LEARNED" 2>/dev/null || true); old=${old% }
    if [[ $old == "$new" ]]; then
        say "already learned: $new - unchanged"
    else
        mkdir -p "$STATE_DIR" && echo "$new" > "$LEARNED" \
            || { echo "egpu-boot: could not write $LEARNED" >&2; exit 1; }
        if [[ -n $old ]]; then say "replaced $old -> $new"; else say "learned: $new"; fi
    fi
    [[ -n $EGPU_TB_UUID ]] && say "note: EGPU_TB_UUID is set in $CONF and overrides the learned id"
    exit 0
    ;;
esac

if grep -qw 'egpu\.skip' /proc/cmdline; then
    say "egpu.skip on the kernel command line - doing nothing"
    exit 0
fi

if [[ -d /sys/module/nvidia ]] && nvidia-smi >/dev/null 2>&1; then
    say "the card is already up - nothing to do"
    exit 0
fi

# Is the enclosure connected? Decided from sysfs alone, so a boot without it
# costs nothing.
want=$EGPU_TB_UUID
[[ -z $want && -r $LEARNED ]] && want=$(cat "$LEARNED")
if [[ -n $want ]]; then
    present=$(tb_present)
    found=0
    for u in $want; do grep -qxF "$u" <<<"$present" && found=1; done
    if (( ! found )); then
        say "the enclosure ($want) is not connected - nothing to do"
        exit 0
    fi
    say "the enclosure is connected - waiting for the card"
elif [[ -z $(ls "$TB" 2>/dev/null | grep -E '^[0-9]+-[1-9]') ]]; then
    say "no Thunderbolt peripheral connected - nothing to do"
    exit 0
else
    say "no enclosure learned yet - waiting for any external GPU"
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

# Learn which enclosure this is, so later boots without it exit at once.
if [[ -z $EGPU_TB_UUID && ! -s $LEARNED ]] && ids=$(enclosure_ids 2>/dev/null); then
    mkdir -p "$STATE_DIR" && echo "$ids" > "$LEARNED" && say "learned the enclosure: $ids"
fi

# Let the tunnel finish enumerating before the subtree is removed and rescanned:
# until the PCI device count has been stable for 0.5 s (3 s at most - the old
# fixed delay).
egpu_wait_pci_quiet 3 5

say "run.sh $EGPU_BOOT_ARGS"
# shellcheck disable=SC2086
exec "$EGPU_ROOT/run.sh" $EGPU_BOOT_ARGS
