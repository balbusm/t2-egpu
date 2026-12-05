#!/usr/bin/env bash
# 09-teardown.sh - let go of the card so the cable can be pulled while the
# machine keeps running.
#
# Keep to the ordering below: pulling the cable while the driver is still loaded
# gave Xid 79 and a module that could not be unloaded until reboot.
#
# WHY --release ALSO LOCKS THE DEVICE NODES
#
# mutter-device-ignore only stops the compositor. Programs started afterwards
# (a GTK4 terminal, VS Code) found the GPU on their own through the Vulkan/EGL
# vendor libraries, opened /dev/nvidia0 and pinned the module. So --release also
# makes the card's nodes root-only (egpu_hide_card), and run.sh undoes that on the
# next bring-up. Anything that was ALREADY running with the card open keeps it;
# --unload ends such programs (SIGTERM, then SIGKILL) before unloading.
#
# WHY THIS IS NOT ONE COMMAND
#
# The compositor holds the card open. Measured with primary = Radeon, i.e. the
# cheapest case:
#
#     nvidia_drm refcnt = 14
#     gnome-shell fds   = 4x dri/card2 (Radeon), 1x dri/card3 (RTX), 2x renderD130
#
# mutter opens every DRM device it finds, so it holds the eGPU even when it is
# not compositing on it. While that fd is open nvidia_drm cannot be unloaded,
# and pulling the cable is a surprise removal of a device whose driver does not
# even know it is external: RmCheckForExternalGpu() does not recognise TB5
# bridges.
#
# The only supported way to make mutter let go is the mutter-device-ignore udev
# tag, and udev tags are read when mutter STARTS. There is no live mechanism.
# Hence two phases with a session restart between them:
#
#     --release   drop the GPU-selection layers, tag the card as ignored,
#                 restart the session. After this mutter no longer holds it.
#                 THE CABLE IS NOT SAFE TO PULL YET - the driver is still
#                 loaded and still bound to the device.
#
#     --unload    unload the nvidia stack, which unbinds the driver, and check
#                 that nothing is left holding the card. AFTER THIS the cable
#                 can come out.
#
# WHAT --unload DOES NOT DO - three different meanings of "driver"
#
#     installed   the nvidia-driver-610 packages on disk   NEVER touched
#     loaded      the modules in the kernel                 removed
#     bound       driver attached to the PCI device         released
#
# So this is "unload from memory", not "uninstall". The next run.sh loads it
# all again.
#
# BARs AND THE ROOT-PORT WINDOW ARE NOT UNDONE HERE
#
# BAR assignment is a property of the device in the kernel's PCI tree, not of
# whichever driver is bound, so it survives --unload untouched (Region 1 stays
# 256M @ 0x4010000000). What removes it is PULLING THE CABLE: the device leaves
# the PCI tree and takes its resources with it. No script does that.
#
# egpu_rp_window is deliberately LEFT LOADED. Its own exit path says why:
#
#     pci_warn(rp, "egpu_rp_window: rmmod does NOT restore the old window.\n");
#     pci_warn(rp, "egpu_rp_window: returning to the firmware state = reboot.\n");
#
# Removing it restores nothing and only throws away the record of what state
# the root port is in. The moved window lives until reboot either way.
#
# PLUGGING THE CARD BACK IN, SAME BOOT - NO EXTRA STEPS
#
# Plug the cable in and run:   sudo ./run.sh
#
# egpu_rp_window stays loaded, so 04-window.sh is never needed again: the kernel
# assigns the card's BARs inside the window that is still in place (BAR1 256M
# came back by itself - verified), and run.sh sees that and skips the window
# setup. If a kernel ever fails to, run.sh stops and says reboot.
#
# The one thing that used to bite: --release leaves 63-egpu-ignore.rules in /run,
# which matches the card again the moment it returns, so mutter ignored it and
# the monitor stayed black. run.sh now removes that rule on every start
# (egpu_clear_ignore_tag), before it brings the card up or restarts the session.
#
# WHAT THIS ACTUALLY BUYS YOU
#
# Not your GUI windows - --release restarts the session, so those are lost
# either way. What survives is everything OUTSIDE the graphical session: tmux,
# builds, downloads. If you have nothing like that running, powering the
# machine off is simpler and faster overall.
#
# USAGE
#
#   sudo ./scripts/09-teardown.sh --release    # phase 1, restarts the session
#   sudo ./scripts/09-teardown.sh --unload     # phase 2, after logging back in
#   sudo ./scripts/09-teardown.sh --off        # undo --release without unloading:
#                                      # the card comes back at the next
#                                      # session restart
#   ./scripts/09-teardown.sh --status          # who still holds the card
#
# Also reachable as: sudo ./run.sh --release | --unload

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$DIR/$(basename "${BASH_SOURCE[0]}")"
# shellcheck source=lib/egpu-lib.sh
source "$DIR/../lib/egpu-lib.sh"          # reporters, egpu_nv_card, EGPU_NV_MODULES

IGNORE_RULE=$EGPU_IGNORE_RULE   # /run: dies on reboot; run.sh also clears it on every bring-up

MODE=status
for a in "$@"; do case $a in
    --release) MODE=release ;;
    --unload)  MODE=unload ;;
    --off)     MODE=off ;;
    --status)  MODE=status ;;
    -h|--help) egpu_usage "$0"; exit 0 ;;
    *) echo "Unknown argument: $a" >&2; exit 1 ;;
esac; done


# Is pid $1 this script or one of its ancestors? (ending it would end us)
is_ancestor() {
    local want=$1 p=$$
    while [[ -n $p && $p -gt 1 ]]; do
        [[ $p == "$want" ]] && return 0
        p=$(awk '{sub(/.*\) /,""); print $2}' "/proc/$p/stat" 2>/dev/null)
    done
    return 1
}

# Who has the card's DRM nodes open. This is the question that decides whether
# unloading can work at all, so it is worth answering by name and not just as a
# refcount. Needs root to see other processes' fds.
#
# NO PIPE INTO grep -q HERE, DELIBERATELY. With "set -o pipefail" a "ls | grep
# -q" pipeline returns 141: grep exits at the first match, ls gets EPIPE, and
# pipefail promotes that to the pipeline's status - so a MATCH reads as a
# failure. It bites exactly the processes that matter, because the ones holding
# the card tend to have many fds and lose the race reliably: gnome-shell was
# silently missing from this list until this was rewritten. The same trap is
# documented at the preflight in 04-window.sh and at section 4 of
# 07-check-outputs.sh - three times in one package. readlink on each fd has no
# pipeline at all.
holders() {
    local card=${1:-__none__} p n fd t rnode="" found
    # With no DRM card (it already fell off the bus) only /dev/nvidiaN is
    # checked - which is exactly what pins the module in that state.
    # The render node belonging to the same PCI device as the card.
    for n in /sys/class/drm/renderD*; do
        [[ $card != __none__ ]] || break
        [[ -e $n/device ]] || continue
        [[ $(readlink -f "$n/device") == $(readlink -f "/sys/class/drm/$card/device") ]] \
            && rnode=$(basename "$n")
    done
    for p in /proc/[0-9]*; do
        [[ -r $p/comm ]] || continue
        found=0
        for fd in "$p"/fd/*; do
            t=$(readlink "$fd" 2>/dev/null) || continue
            case $t in
                "/dev/dri/$card")             found=1; break ;;
                "/dev/dri/${rnode:-__none__}") found=1; break ;;
                # Not only DRM nodes. GTK4/EGL apps (a terminal emulator, a
                # browser) open /dev/nvidiaN straight from the GL vendor library,
                # and mutter-device-ignore does not touch that. These pin the
                # nvidia module just as well. nvidia-persistenced is excluded:
                # it is stopped by --unload itself.
                /dev/nvidia[0-9]*)
                    [[ $(cat "$p/comm" 2>/dev/null) == nvidia-persiste* ]] || { found=1; break; } ;;
            esac
        done
        (( found )) && printf '      %-8s %s\n' "${p#/proc/}" "$(cat "$p/comm" 2>/dev/null)"
    done
}

show_state() {
    hdr "Modules"
    local m
    for m in "${EGPU_NV_MODULES[@]}" egpu_rp_window; do
        if [[ -d /sys/module/$m ]]; then
            printf "      %-16s loaded   refcnt=%s\n" "$m" "$(cat /sys/module/$m/refcnt 2>/dev/null)"
        else
            printf "      %-16s not loaded\n" "$m"
        fi
    done

    hdr "The card"
    if egpu_nv_card; then
        ok "$EGPU_CARD  $EGPU_CARD_BDF"
        lspci -k -s "${EGPU_CARD_BDF#*:}" 2>/dev/null | sed 's/^/      /'
    else
        info "no DRM card owned by the nvidia driver"
        info "(driver unloaded, or the card is gone)"
    fi

    hdr "The ignore tag"
    if [[ -f $IGNORE_RULE ]]; then
        ok "installed: $IGNORE_RULE  (this boot only)"
        info "mutter leaves the card alone in sessions started from now on"
        [[ -f $EGPU_HIDE_RULE ]] && info "device nodes are root-only: $EGPU_HIDE_RULE"
    else
        info "not installed - mutter will open the card"
    fi

    hdr "Who is holding the card"
    h=$(holders "${EGPU_CARD:-}")
    if [[ -n $h ]]; then
        echo "$h"
        [[ $EUID -eq 0 ]] || info "(run with sudo to see processes other than your own)"
    else
        ok "nothing holds it"
    fi
}

if [[ $MODE == status ]]; then show_state; exit 0; fi

egpu_require_root "--$MODE"

# ---------- OFF: undo --release, keep the driver ----------
if [[ $MODE == off ]]; then
    hdr "Removing the ignore tag"
    egpu_clear_ignore_tag || info "was not installed"
    echo
    info "mutter picks the card up again at the next session restart:"
    info "    sudo $EGPU_ROOT/run.sh --restart-ui"
    exit 0
fi

# ---------- UNLOAD: phase 2 ----------
if [[ $MODE == unload ]]; then
    hdr "Phase 2 - unloading the driver"
    egpu_nv_card || warn "no nvidia-owned DRM card - the driver may already be gone"

    # Preflight. Unloading while something holds the card cannot work. What can
    # be done about it depends on who holds it:
    #
    #   gnome-shell / Xwayland  cannot be ended - that is --release's job
    #   anything else           a terminal emulator, browser, game, CUDA job:
    #                           these are ended here (SIGTERM, then SIGKILL)
    #
    # Pulling the cable instead is not an option: it was tried on 2026-12-05
    # with ptyxis holding /dev/nvidia0 - no reset, but Xid 79, and the module
    # stayed wedged until the holder was gone.
    held=$(holders "${EGPU_CARD:-}")
    if [[ -n $held ]]; then
        bad "something still holds the card:"
        echo "$held"
        if [[ $held == *gnome-shell* || $held == *Xwayland* || $held == *gdm* ]]; then
            echo
            bad "the compositor still has it - that needs phase 1 first:"
            info "    sudo $SELF --release"
            info "(the ignore tag only works in a session started after it exists)."
            exit 1
        fi
        pids=$(holders "${EGPU_CARD:-}" | awk '{print $1}')

        # If one of the holders is the terminal this script runs in, ending it
        # kills the script too. Hand the whole phase over to systemd first.
        if [[ -z ${EGPU_DETACHED:-} ]]; then
            for t in $pids; do
                if is_ancestor "$t"; then
                    warn "your own terminal (pid $t) holds the card - continuing detached"
                    info "this window will close; the result is in $EGPU_LOGS/unload-*.log"
                    exec systemd-run --pipe --wait --collect --quiet \
                        --unit="egpu-unload-$$" --setenv=EGPU_DETACHED=1 \
                        --setenv=EGPU_NO_COUNTDOWN=1 "$SELF" --unload
                fi
            done
        fi
        if [[ -n ${EGPU_DETACHED:-} ]]; then
            mkdir -p "$EGPU_LOGS"
            trap '' PIPE
            exec > >(tee -p -a "$EGPU_LOGS/unload-$(date +%Y%m%d-%H%M%S).log") 2>&1
        fi

        echo
        warn "ending these programs so the driver can be unloaded"
        if [[ -z ${EGPU_NO_COUNTDOWN:-} ]]; then
            warn "in 5 s - press Ctrl+C to cancel"
            sleep 5
        fi
        for t in $pids; do kill -TERM "$t" 2>/dev/null; done
        sleep 3
        for t in $pids; do
            [[ -d /proc/$t ]] && { warn "pid $t ignored SIGTERM - killing"; kill -KILL "$t" 2>/dev/null; }
        done
        sleep 1
        held=$(holders "${EGPU_CARD:-}")
        if [[ -n $held ]]; then
            bad "still held after ending them:"
            echo "$held"
            bad "DO NOT PULL THE CABLE - the driver is still loaded and bound."
            exit 1
        fi
    fi
    ok "nothing holds the card"

    systemctl stop nvidia-persistenced 2>/dev/null && ok "stopped nvidia-persistenced" || true
    # The loop is egpu_unload_stack; only the advice on failure is ours, which
    # is what EGPU_UNLOAD_FAILED exists for.
    if ! egpu_unload_stack; then
        bad "DO NOT PULL THE CABLE - the driver is still loaded."
        info "${EGPU_UNLOAD_FAILED:-something} would not unload. Who holds it:  sudo lsof /dev/nvidia*"
        info "Close those programs (terminal emulators and browsers count), then --unload again."
        exit 1
    fi

    hdr "Verification"
    left=$(compgen -G "/sys/module/nvidia*" 2>/dev/null | sed 's|.*/||' | tr '\n' ' ')
    if [[ -n $left ]]; then
        bad "still loaded: $left"; exit 1
    fi
    ok "no nvidia modules loaded"
    # Command substitution, not a pipe: see the note on holders() above.
    if [[ -n $EGPU_CARD_BDF && $(lspci -k -s "${EGPU_CARD_BDF#*:}" 2>/dev/null) == *"Kernel driver in use"* ]]; then
        warn "a driver is still bound to $EGPU_CARD_BDF"
        lspci -k -s "${EGPU_CARD_BDF#*:}" 2>/dev/null | sed 's/^/      /'
    else
        ok "no driver bound to the card"
    fi

    hdr "THE CABLE CAN COME OUT NOW"
    echo "  What is still in place, on purpose:"
    echo "    - the nvidia-driver-610 packages: untouched. This was an unload,"
    echo "      not an uninstall. The next run.sh loads them again."
    echo "    - egpu_rp_window: still loaded. Removing it restores nothing"
    echo "      (its own exit path says so) and the moved root-port window"
    echo "      lives until reboot regardless."
    echo "    - the card's BARs: still assigned. They go away when the device"
    echo "      leaves the PCI tree, i.e. when you pull the cable."
    echo
    echo "  To use the card again in this boot, plug the cable back in and run:"
    echo "      sudo $EGPU_ROOT/run.sh"
    echo "  No reboot and no other step: it clears the ignore tag itself."
    exit 0
fi

# ---------- RELEASE: phase 1 ----------
hdr "Phase 1 - making the compositor let go"
if ! egpu_nv_card; then
    bad "no DRM card owned by the nvidia driver"
    info "Nothing to release. If the driver is already unloaded you are done;"
    info "if the card is gone, use: sudo $EGPU_ROOT/run.sh --reset"
    exit 1
fi
ok "$EGPU_CARD  $EGPU_CARD_BDF  vendor=$EGPU_CARD_VENDOR device=$EGPU_CARD_DEVICE"
[[ -n $EGPU_CARD_VENDOR && -n $EGPU_CARD_DEVICE ]] || { bad "could not read PCI IDs"; exit 1; }

hdr "Dropping the primary-GPU override"
# Pointless once the card is going away, and leaving it in place would point a
# fresh session at a device that is about to vanish.
if [[ -x $EGPU_SCRIPTS/08-primary-gpu.sh ]]; then
    "$EGPU_SCRIPTS/08-primary-gpu.sh" --off | sed 's/^/  /' || warn "could not clear the primary-GPU override"
else
    warn "missing $EGPU_SCRIPTS/08-primary-gpu.sh"
fi

hdr "Tagging the card as ignored"

egpu_write_mutter_tag_rule "$IGNORE_RULE" mutter-device-ignore \
    "Make mutter ignore the external GPU entirely, so it stops holding its DRM" \
    "node and the driver can be unloaded." \
    "" \
    "In /run deliberately: this is a teardown state, not a configuration. /run" \
    "is tmpfs, so a reboot removes it and the card is usable again with no undo." \
    || { bad "cannot write $IGNORE_RULE"; exit 1; }
ok "wrote $IGNORE_RULE"
udevadm control --reload 2>/dev/null && ok "udev rules reloaded"
udevadm trigger --subsystem-match=drm 2>/dev/null && ok "drm devices retriggered"
if [[ $(udevadm info "/sys/class/drm/$EGPU_CARD" 2>/dev/null) == *mutter-device-ignore* ]]; then
    ok "the card now carries mutter-device-ignore"
else
    warn "the tag is not visible on $EGPU_CARD"
    info "mutter reads tags when it starts, so this may still be fine."
fi

hdr "Hiding the card from everything else"
# mutter-device-ignore only stops the compositor. Programs started after the
# restart (terminal, VS Code, browsers) would still open /dev/nvidia0 and pin
# the module. See the comment above egpu_hide_card in the library.
if egpu_hide_card; then
    ok "device nodes are root-only now (nothing started from here on can open the card)"
else
    bad "could not restrict the device nodes - new programs may grab the card again"
fi

hdr "RESTARTING THE SESSION"
warn "every open window will be lost - that is unavoidable here"
info "udev tags are read when mutter starts; there is no live way to make it"
info "release a device. Anything outside the graphical session survives."
if [[ -n $EGPU_CARD ]]; then
    for x in /sys/class/drm/$EGPU_CARD-*; do
        [[ -e $x/status ]] || continue
        [[ $(cat "$x/status") == connected ]] || continue
        warn "the monitor on ${x##*/$EGPU_CARD-} will go dark - mutter is about to ignore this card"
    done
fi
DM=$(systemctl show display-manager.service -p Id --value 2>/dev/null); DM=${DM:-gdm.service}
printf "      %-12s %s\n" "unit" "$DM"
warn "restarting in 5 s - press Ctrl+C to cancel"
sleep 5
# MUST be detached: restarting the display manager kills the session this
# script runs in. A transient unit outlives it. Same approach as run.sh.
if systemd-run --collect --unit=egpu-teardown-restart \
        systemctl restart "$DM" >/dev/null 2>&1; then
    ok "restart handed off to systemd"
    echo
    echo "  AFTER YOU LOG BACK IN, phase 2:"
    echo "      sudo $SELF --unload"
    echo "  Only then is the cable safe to pull."
    echo
    echo "  Changed your mind? sudo $SELF --off  then restart the session again."
    echo "  Replugging later needs only: sudo $EGPU_ROOT/run.sh"
    exit 0
fi
bad "could not hand off the restart"
info "do it by hand: sudo systemctl restart $DM"
exit 1
