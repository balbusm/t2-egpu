#!/usr/bin/env bash
# egpu-lib.sh - shared topology discovery. Source this; do not run it.
#
# WHY THIS EXISTS
#
# Everything this package does depends on four addresses that differ per
# machine, per Thunderbolt port, and even per hot-plug (bus numbers behind a
# TB tunnel shift when hpbussize changes or another device is attached):
#
#   GPU          the display controller behind the tunnel
#   BRIDGE       its immediate parent - the port whose link speed we cap
#   ROOT_PORT    the CPU root port at the top of the chain - the window we move
#   TB_UPSTREAM  the first device below the root port - what we remove/rescan
#
# Hardcoding them makes the package work on exactly one machine on exactly one
# port. Everything below derives them from sysfs instead.
#
# DISCOVERY RULES
#
#   GPU          PCI class 0x03xx (display controller) that has at least one
#                ancestor whose lspci description says Thunderbolt or USB4.
#                Vendor-agnostic: NVIDIA, AMD and Intel are all recognised.
#   BRIDGE       parent directory in the sysfs device tree.
#   ROOT_PORT    walk up until the parent directory is the host bridge
#                (pci0000:00); the last PCI device seen is the root port.
#   TB_UPSTREAM  the only real child of the root port (":pcieNNN" pseudo
#                devices are filtered out).
#   rescan path  /sys/bus/pci/devices/<ROOT_PORT>/pci_bus/<secondary>/rescan
#                where <secondary> comes from the root port's pci_bus/ entry.
#                Never devices/<ROOT_PORT>/rescan - that rescans the bus the
#                root port SITS ON (bus 00) and hangs the machine.

# ---------------------------------------------------------------------------
# WHERE THE PACKAGE LIVES
#
# Derived from THIS file's own location, so no script has to reason about how
# deep it sits. run.sh is in the package root, the numbered scripts are one
# level down in scripts/, and lib/ is directly under the root - which is the one
# fact this needs to know.
#
# A script only has to find the library; everything else comes from here. That
# is the whole reason this exists: before scripts/ was a directory, "$SELFDIR"
# meant both "where I am" and "where the package is", and those are now
# different things in nine files out of eleven.
EGPU_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EGPU_ROOT="$(cd "$EGPU_LIB_DIR/.." && pwd)"
EGPU_SCRIPTS="$EGPU_ROOT/scripts"
EGPU_LOGS="$EGPU_ROOT/logs"
EGPU_MODULE="$EGPU_ROOT/module"
EGPU_BUILD="$EGPU_ROOT/build/module"
export EGPU_ROOT EGPU_SCRIPTS EGPU_LOGS EGPU_MODULE EGPU_BUILD

PCI_DEVICES=${PCI_DEVICES:-/sys/bus/pci/devices}

# Known GPU vendors. Extend here if needed.
egpu_vendor_name() {
    case "${1,,}" in
        0x10de) echo NVIDIA ;;
        0x1002|0x1022) echo AMD ;;
        0x8086) echo Intel ;;
        *)      echo "vendor ${1}" ;;
    esac
}

# True if the device is a PCI display controller (VGA 0x0300 or 3D 0x0302).
egpu_is_display() {
    local cls; cls=$(cat "$PCI_DEVICES/$1/class" 2>/dev/null) || return 1
    [[ $cls == 0x03* ]]
}

# Walk the parent chain, printing each ancestor BDF from the device upwards.
egpu_ancestors() {
    local cur="$PCI_DEVICES/$1" par pb depth=0
    while (( depth++ < 12 )); do
        par=$(dirname "$(readlink -f "$cur" 2>/dev/null)" 2>/dev/null) || return
        pb=$(basename "$par")
        [[ $pb =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || return 0
        # A caller that stops reading early ("| head -1") closes the pipe; that is
        # not an error worth a "Broken pipe" line in every log.
        printf '%s\n' "$pb" 2>/dev/null || return 0
        cur=$par
    done
}

# True if any ancestor is a Thunderbolt/USB4 bridge. Matching the lspci text is
# deliberate: the controller VID:DID list grows every chip generation, and the
# kernel's pci_dev->is_thunderbolt flag is not exposed through sysfs.
egpu_is_tunneled() {
    local a
    while read -r a; do
        [[ -z $a ]] && continue
        lspci -s "${a#*:}" 2>/dev/null | grep -qiE 'thunderbolt|usb4' && return 0
    done < <(egpu_ancestors "$1")
    return 1
}

# Candidate eGPUs, one per line: BDF|vendor_id|vendor_name|description
egpu_candidates() {
    local d bdf vid
    for d in "$PCI_DEVICES"/*; do
        bdf=$(basename "$d")
        egpu_is_display "$bdf" || continue
        egpu_is_tunneled "$bdf" || continue
        vid=$(cat "$d/vendor" 2>/dev/null)
        printf '%s|%s|%s|%s\n' "$bdf" "$vid" "$(egpu_vendor_name "$vid")" \
            "$(lspci -s "${bdf#*:}" 2>/dev/null | cut -d' ' -f2- | sed 's/^[^:]*: //')"
    done
}

# Every display controller, tunneled or not - used by the lister to explain
# why a locally attached card was skipped.
egpu_all_display() {
    local d bdf vid
    for d in "$PCI_DEVICES"/*; do
        bdf=$(basename "$d")
        egpu_is_display "$bdf" || continue
        vid=$(cat "$d/vendor" 2>/dev/null)
        printf '%s|%s|%s|%s|%s\n' "$bdf" "$vid" "$(egpu_vendor_name "$vid")" \
            "$(egpu_is_tunneled "$bdf" && echo tunneled || echo local)" \
            "$(lspci -s "${bdf#*:}" 2>/dev/null | cut -d' ' -f2- | sed 's/^[^:]*: //')"
    done
}

egpu_parent_bridge() {
    local p; p=$(egpu_ancestors "$1" | head -1)
    [[ -n $p ]] && printf '%s\n' "$p"
}

# Last PCI device before the host bridge = the CPU root port.
egpu_root_port() { egpu_ancestors "$1" | tail -1; }

# Secondary bus of a bridge, as sysfs names it (e.g. "0000:02").
egpu_secondary_bus() {
    local b; b=$(ls -d "$PCI_DEVICES/$1"/pci_bus/* 2>/dev/null | head -1)
    [[ -n $b ]] && basename "$b"
}

# The single real child of a bridge; ":pcieNNN" port services are skipped.
egpu_first_child() {
    local c
    for c in "$PCI_DEVICES/$1"/[0-9a-f]*:*; do
        [[ -e $c ]] || continue
        c=$(basename "$c")
        [[ $c =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || continue
        printf '%s\n' "$c"; return 0
    done
    return 1
}

# BAR size as lspci spells it ("256M"), for ONE device.
#
# The guard and the "head -1" are load-bearing: with an empty BDF "lspci -s"
# matches EVERY device on the bus, and the caller then compares a multi-line
# string against "256M" and reports a failure that is not there.
egpu_bar_size() {
    [[ -n ${1:-} ]] || return 1
    lspci -vv -s "${1#*:}" 2>/dev/null \
        | grep -oP "Region $2:.*\[size=\K[^]]+" | head -1
}

# Resolve the whole topology into EGPU_* variables.
#
#   $1  optional GPU BDF. Empty means auto-detect.
#
# Exits non-zero with a message on stderr when the choice is ambiguous, so
# callers never guess. Sets: EGPU_GPU EGPU_VENDOR EGPU_VENDOR_NAME EGPU_DESC
# EGPU_BRIDGE EGPU_ROOT_PORT EGPU_TB_UPSTREAM EGPU_SECONDARY_BUS
# EGPU_RP_BUS EGPU_RP_DEV EGPU_RP_FN
egpu_resolve() {
    local want=${1:-} cands n line
    if [[ -n $want ]]; then
        [[ -d $PCI_DEVICES/$want ]] || { echo "egpu-lib: no such PCI device: $want" >&2; return 1; }
        egpu_is_display "$want" || { echo "egpu-lib: $want is not a display controller" >&2; return 1; }
        line="$want|$(cat "$PCI_DEVICES/$want/vendor")|$(egpu_vendor_name "$(cat "$PCI_DEVICES/$want/vendor")")|$(lspci -s "${want#*:}" | cut -d' ' -f2- | sed 's/^[^:]*: //')"
        egpu_is_tunneled "$want" \
            || echo "egpu-lib: warning: $want is not behind a Thunderbolt/USB4 tunnel" >&2
    else
        cands=$(egpu_candidates)
        n=$(grep -c . <<<"${cands:-}")
        if [[ -z $cands ]]; then
            echo "egpu-lib: no display controller found behind a Thunderbolt/USB4 tunnel" >&2
            return 1
        elif (( n > 1 )); then
            echo "egpu-lib: $n candidates found - pick one with GPU=<bdf>" >&2
            sed 's/^/  /' <<<"$cands" >&2
            return 1
        fi
        line=$cands
    fi

    IFS='|' read -r EGPU_GPU EGPU_VENDOR EGPU_VENDOR_NAME EGPU_DESC <<<"$line"
    # Fail loudly on an empty result. An empty BDF is worse than no answer:
    # "lspci -s ''" matches every device and "[[ -d /sys/bus/pci/devices/ ]]"
    # is true, so callers silently operate on the whole bus.
    [[ -n $EGPU_GPU ]] || { echo "egpu-lib: internal error, empty GPU address" >&2; return 1; }
    EGPU_BRIDGE=$(egpu_parent_bridge "$EGPU_GPU")
    EGPU_ROOT_PORT=$(egpu_root_port "$EGPU_GPU")
    [[ -n $EGPU_BRIDGE && -n $EGPU_ROOT_PORT ]] \
        || { echo "egpu-lib: cannot resolve topology for $EGPU_GPU" >&2; return 1; }
    EGPU_SECONDARY_BUS=$(egpu_secondary_bus "$EGPU_ROOT_PORT")
    EGPU_TB_UPSTREAM=$(egpu_first_child "$EGPU_ROOT_PORT")
    local bdf=${EGPU_ROOT_PORT#*:}
    EGPU_RP_BUS=$((16#${bdf%%:*}))
    bdf=${bdf#*:}
    EGPU_RP_DEV=$((16#${bdf%%.*}))
    EGPU_RP_FN=${bdf#*.}
    export EGPU_GPU EGPU_VENDOR EGPU_VENDOR_NAME EGPU_DESC EGPU_BRIDGE \
           EGPU_ROOT_PORT EGPU_TB_UPSTREAM EGPU_SECONDARY_BUS \
           EGPU_RP_BUS EGPU_RP_DEV EGPU_RP_FN
}

egpu_print_topology() {
    printf '  %-14s %s  %s\n' "GPU"         "$EGPU_GPU"        "$EGPU_VENDOR_NAME"
    printf '  %-14s %s\n'     "bridge"      "$EGPU_BRIDGE"
    printf '  %-14s %s\n'     "root port"   "$EGPU_ROOT_PORT"
    printf '  %-14s %s\n'     "TB upstream" "${EGPU_TB_UPSTREAM:-<none>}"
    printf '  %-14s %s\n'     "rescan bus"  "${EGPU_SECONDARY_BUS:-<none>}"
    printf '  %-14s bus=0x%02x dev=0x%02x fn=%s\n' "module args" \
        "$EGPU_RP_BUS" "$EGPU_RP_DEV" "$EGPU_RP_FN"
}

# ===========================================================================
# SHARED SHELL PLUMBING
#
# Everything below used to be copy-pasted across the numbered scripts - up to
# five copies of the same eight lines, and in several cases only some of the
# copies carried a fix. One definition here means a fix lands everywhere.
#
# Scripts that need a different dialect define their own AFTER sourcing this
# file, and theirs wins: 01-check.sh counts pass/fail and honours --quiet, so it
# keeps its own reporters on purpose.
# ===========================================================================

# ---------------------------------------------------------------- reporting
ok()   { printf '  \033[32m+\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mx\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m=== %s ===\033[0m\n' "$*"; }
# "info" MUST be defined. It is also a real binary (/usr/bin/info, the GNU
# documentation reader), so a missing definition does not fail loudly - bash
# silently runs the reader and the intended message is lost.
info() { printf '    %s\n' "$*"; }

egpu_require_root() {
    [[ $EUID -eq 0 ]] && return 0
    echo "Run with sudo: sudo $0 ${*:-}" >&2
    exit 1
}

# Print a script's header comment block as its --help text.
egpu_usage() { awk 'NR>1 && !/^#/{exit} NR>1{sub(/^# ?/,""); print}' "$1"; }

# ---------------------------------------------------------------- udev rule
#
# Shared by 05-load-driver.sh (every bring-up) and setup.sh (once, with no card
# attached), so the rule has ONE definition. Needs root. Does not reload udev.
EGPU_UDEV_RULE=/etc/udev/rules.d/71-nvidia.rules

# This OVERWRITES a file under /etc, and the content below is Ubuntu-specific
# (ub-device-create, nvidia-persistenced). Keep one backup of whatever was there
# before, once, so an existing hand-edited rule is recoverable. Not on every run:
# it is called on every bring-up and would otherwise bury the original under
# copies of its own output.
egpu_write_udev_rule() {
    local rule=${1:-$EGPU_UDEV_RULE}
    if [[ -f $rule && ! -f $rule.orig ]]; then
        cp -a "$rule" "$rule.orig" \
            && echo "  kept the previous file as $rule.orig"
    fi
    egpu_udev_rule_text > "$rule"
}

# The rule's text alone, so a caller can compare it with what is installed
# (cmp -s <(egpu_udev_rule_text) "$EGPU_UDEV_RULE") and leave a correct file
# untouched.
egpu_udev_rule_text() {
    cat <<'EOF'
# Shadows /lib/udev/rules.d/71-nvidia.rules for a Thunderbolt eGPU.
#
# REMOVED relative to the original:
#   RUN+="/sbin/modprobe nvidia-modeset"   - hangs during initialisation
#   RUN+="/sbin/modprobe nvidia-drm"       - "[nvidia-drm] Loading driver" = hang
#   RUN+="/sbin/modprobe nvidia-uvm"       - not needed for nvidia-smi
#
# CHANGED: power/control "auto" -> "on". Runtime PM puts the eGPU into D3cold,
# which over Thunderbolt is a known source of hangs.

# Tag for logind (LP: #1365336)
SUBSYSTEM=="pci", ATTRS{vendor}=="0x10de", DRIVERS=="nvidia", TAG+="seat", TAG+="master-of-seat"

# nvidia-persistenced
ACTION=="add", DEVPATH=="/bus/pci/drivers/nvidia", TAG+="systemd", ENV{SYSTEMD_WANTS}="nvidia-persistenced.service"

# /dev/nvidia* nodes
ACTION=="add", DEVPATH=="/bus/pci/drivers/nvidia", RUN+="/sbin/ub-device-create"
ACTION=="add", DEVPATH=="/module/nvidia_uvm", SUBSYSTEM=="module", RUN+="/sbin/ub-device-create"

# Runtime PM DISABLED for NVIDIA devices (the original set "auto")
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x03[0-9]*", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", TEST=="power/control", ATTR{power/control}="on"
EOF
}

# ------------------------------------------------------- modprobe.d canon
#
# The one file this package owns in /etc/modprobe.d. Shared by 01-check.sh --fix
# and setup.sh. The NAME is part of the contract: modprobe concatenates the
# directory alphabetically and the kernel takes the last repeated parameter, so
# it has to sort after everything else.
EGPU_MODPROBE_D=/etc/modprobe.d
EGPU_MODPROBE_CANON=$EGPU_MODPROBE_D/zzzz-egpu-package.conf

egpu_modprobe_canon_text() {
    cat <<'EOF'
# Written by 01-check.sh --fix / setup.sh. Do not rename to something that sorts
# earlier: modprobe concatenates /etc/modprobe.d alphabetically and the kernel
# takes the LAST repeated parameter, so this file has to come after everything
# else.
#
# The card is hot-plugged. The driver MUST NOT bind before the BARs are
# assigned and before the PCIe link-speed cap is applied - that combination
# resets the machine.
#
#   blacklist          closes the modalias path (udev matching on PCI ID)
#   install /bin/false also closes loading by name and as a dependency
#                      (NOT if the module carries a softdep - kmod then skips
#                      the install command. setup/01-patch-nvidia-softdep.sh
#                      removes the one nvidia 620.x ships.)
#
# Deliberate load: modprobe --ignore-install <module>
blacklist nvidia
blacklist nvidia_drm
blacklist nvidia_modeset
blacklist nvidia_uvm
install nvidia /bin/false
install nvidia_drm /bin/false
install nvidia_modeset /bin/false

# KMS on - required for output from the card's own connectors. fbdev is stated
# too, even though 1 is the driver default: modprobe.d is concatenated and the
# kernel takes the last repeated value, so being explicit here is what makes the
# effective configuration deterministic on a system with older leftovers.
options nvidia_drm modeset=1 fbdev=1

# No D3cold over the tunnel: it is a known way to get "fallen off the bus".
# This does not block P-states; the card still idles at P8 once GSP runs.
options nvidia NVreg_DynamicPowerManagement=0

# ReBAR off - resizing fails when bridge windows are tight.
options nvidia NVreg_EnableResizableBar=0
EOF
}

# Comment out "options nvidia_drm ... modeset=0 / fbdev=0" in every OTHER file.
# Matches fbdev=0 as well as modeset=0: the old pattern caught only modeset, so
# "options nvidia_drm fbdev=0" survived --fix and kept the framebuffer device
# off with nothing reporting it. Delimiter is @ and the expression is ERE, both
# on purpose: as BRE with a | delimiter the alternation collides with the
# delimiter and the substitution silently matches nothing - it looks like it
# worked. Prints the basename of each file it changed.
egpu_neutralise_modprobe_conflicts() {
    local f
    while read -r f; do
        [[ -z $f || $f == "$EGPU_MODPROBE_CANON" ]] && continue
        cp -a "$f" "$f.bak-$(date +%Y%m%d-%H%M%S)"
        sed -E -i 's@^(options nvidia_drm .*(modeset|fbdev)=0.*)$@# disabled by egpu-setup: conflicted with the canonical file\n#\1@' "$f"
        basename "$f"
    done < <(grep -lsE '^options nvidia_drm .*(modeset|fbdev)=0' "$EGPU_MODPROBE_D"/*.conf 2>/dev/null)   # ^ : same anchor as the sed, so a line already commented out is not matched again
}

# ---------------------------------------------------------------- logging
#
# ONE timestamp per RUN, not per script. run.sh exports EGPU_STAMP, so a single
# bring-up lands under one stamp instead of five unrelated ones - previously
# every script in the chain called date(1) for itself, which made correlating
# run-*.log with the script-*.log and kernel-*.log of the same run guesswork.
egpu_stamp() { printf '%s' "${EGPU_STAMP:-$(date +%Y%m%d-%H%M%S)}"; }

# NOT plain "EGPU_LOG=" - it must survive being inherited. Sourcing this file
# in a child would otherwise wipe the parent's exported value, and the nesting
# rule below (adopt the parent's log) would never fire.
EGPU_LOG=${EGPU_LOG:-}
EGPU_TEE_PID=

# ---------------------------------------------------------------- rotation
#
# One bring-up writes one log and nothing ever removed them, so the directory
# grew without limit. Ten is what these are actually used for: comparing a
# failure against the last few runs that worked. 0 disables rotation.
EGPU_LOG_KEEP=${EGPU_LOG_KEEP:-10}

# Delete all but the newest $2 logs of one prefix. Sets EGPU_LOG_PRUNED to how
# many went, so the caller can say so INSIDE the new log rather than before it.
#
# PER PREFIX, not per directory: run.sh writes run-*.log while a standalone
# 04-window writes script-*.log, and pruning them as one pool would let a burst
# of either kind evict the entire history of the other.
#
# ORDERED BY NAME, NOT BY MTIME. The stamp is YYYYmmdd-HHMMSS and zero-padded,
# so a plain glob already expands oldest-first - and unlike mtime that cannot be
# perturbed by anything touching the files afterwards. Same reasoning as the
# zero-padded script numbers.
EGPU_LOG_PRUNED=0
egpu_log_prune() {
    local dir=$1 keep=$2 prefix=$3 f i
    local -a old=()
    EGPU_LOG_PRUNED=0
    (( keep > 0 )) || return 0
    # "[[ -f ]]" also covers the no-match case, where the glob stays literal.
    for f in "$dir/$prefix"-*.log; do [[ -f $f ]] && old+=( "$f" ); done
    (( ${#old[@]} > keep )) || return 0
    for (( i = 0; i < ${#old[@]} - keep; i++ )); do
        rm -f "${old[i]}" && (( EGPU_LOG_PRUNED++ ))
    done
    return 0
}

# egpu_log_open <logdir> <prefix> [stamp]  -> sets EGPU_LOG, redirects output.
#
# MUST NOT be called inside a command substitution: the "exec" redirect would
# then apply to the subshell only and the script's own output would be
# untouched.
#
# NESTING IS THE TRAP HERE, and it is why EGPU_LOG is exported.
#
# run.sh calls 03-build-module, which calls 04-window and then execs
# 05-load-driver, which calls 06-bar-fallback. Every one of them used
# to open its own tee - and a nested tee does not replace the outer one, it
# stacks on top of it: the inner script's stdout goes to the inner tee, whose
# own stdout is still the OUTER tee's pipe. So each line was written once per
# level of nesting. That was survivable only because every script generated its
# own timestamp and therefore its own filename; the moment they share a stamp,
# the duplicates land in one file.
#
# So: if a parent already redirected, adopt its log and do not redirect again.
# One bring-up then produces exactly one script log, which was the point of
# sharing the stamp. Run any of these scripts on its own and it opens its own.
egpu_log_open() {
    local dir=$1 prefix=$2 stamp=${3:-}
    if [[ -n ${EGPU_LOG:-} ]]; then
        # Inherited from a parent that is already teeing into it.
        export EGPU_LOG
        return 0
    fi
    [[ -n $stamp ]] || stamp=$(egpu_stamp)
    EGPU_LOG=$dir/$prefix-$stamp.log
    mkdir -p "$dir"
    # This runs under sudo, so hand the directory back to the invoking user;
    # otherwise the next non-root run cannot write to it.
    chown "${SUDO_USER:-root}:" "$dir" 2>/dev/null || true
    # BEFORE the redirect, and keeping one fewer than the limit, so that the
    # file about to be created makes the count exactly EGPU_LOG_KEEP. Pruning
    # afterwards would race the tee that creates it: the new log could still be
    # missing from the glob, and the oldest kept file would be deleted instead.
    #
    # Only reachable here, never in the inherited branch above - a nested script
    # adopts the parent's log and must not rotate anything.
    egpu_log_prune "$dir" $(( EGPU_LOG_KEEP - 1 )) "$prefix"
    exec > >(tee -a "$EGPU_LOG") 2>&1
    # NOT exported: a child must never try to wait on its parent's tee.
    EGPU_TEE_PID=$!
    export EGPU_LOG
    (( EGPU_LOG_PRUNED )) && printf 'rotation: removed %d old %s log(s), keeping %d\n' \
        "$EGPU_LOG_PRUNED" "$prefix" "$EGPU_LOG_KEEP"
    return 0
}

# tee runs in a subprocess. Without closing our descriptors and waiting for it,
# a fast "bad ...; exit 1" returns the shell to the prompt before tee has
# written anything: the message vanishes from the SCREEN although it survives in
# the log. Four scripts carried this fix and three did not - including run.sh,
# which has the most early-exit paths of any of them.
egpu_log_flush() {
    [[ -n ${EGPU_TEE_PID:-} ]] || return 0
    exec 1>&- 2>&-
    # Empty argument would make "wait" block on every child, not this one.
    wait "$EGPU_TEE_PID" 2>/dev/null || true
    EGPU_TEE_PID=
}

# ---------------------------------------------------------------- progress
#
# This used to also append the marker to a captured kernel log. THE CAPTURE IS
# GONE. It ran "dmesg -w" into a file with a sync every 0.2 s so evidence would
# survive a hard reset, which mattered while the reset was the thing being
# diagnosed. It is not any more - cap plus GSP is verified working - and it cost
# a permanent background job per script, a nesting rule so a nested script would
# not start a second "dmesg -w" over the same file, and an EXIT trap whose
# ordering had to be right or tee would never flush. For a post-mortem, dmesg
# and "journalctl -k" hold the same messages.
mark() { echo ">>> $1"; }

# ---------------------------------------------------------------- the window
#
# ONE source of truth for the root-port window and the BAR1 size code. These
# used to be stated in three places with two different values: a setup wrapper
# that has since been removed exported 0x4010000000/1024/8 while 04-window.sh
# defaulted to 0xf0000000/192/7,
# and 03-build-module.sh printed a third copy as a message. Running 04-window.sh
# the way its own header documents therefore produced a 128 MB BAR1, which
# run.sh then rejected as a failure.
# WIN_MB describes how much prefetchable space to claim, not where - it is the
# one number here that really is a policy choice, so it keeps a written-down
# default. 1 GB is comfortably more than BAR1+BAR3 of any current card.
EGPU_WIN_MB_DEFAULT=1024

# THE WINDOW BASE IS NOT A BARE DEFAULT ANY MORE - IT IS CHECKED, THEN SEARCHED.
#
# It used to be this constant and nothing else: a free hole in the host address
# map of the machine this was developed on. That address is not a property of
# the card or of Thunderbolt, it is a property of one firmware's memory layout -
# so on another Mac it can be occupied, and it was the last thing in the package
# that made the answer machine-specific rather than discovered.
#
# It is still tried FIRST, and that is deliberate rather than lazy. It is the
# only base with a bring-up behind it on this hardware, and the failure mode
# here is an instant machine reset with no kernel output - so "verified in
# practice" outranks "also unoccupied" when both are available. The search only
# decides where to go on a machine where this address does not fit, which is
# exactly the case it was written for.
#
# Blind use is the last resort, when the layout cannot be read at all
# (/proc/iomem unreadable, or its addresses zeroed because we are not root).
EGPU_WIN_BASE_PREFERRED=0x4010000000

# 1 MiB. A bridge's prefetchable window registers carry address bits 31:20 only
# (bits 19:0 are implicitly 0 in the base and 1 in the limit), so 1 MiB is the
# hardware granularity - see egpu_program_window in module/egpu_rp_window.c.
EGPU_WIN_ALIGN=1048576
EGPU_FOUR_GB=4294967296

# /proc/iomem's name for the bus the root port sits on, e.g. "PCI Bus 0000:00".
# Derived from sysfs rather than assumed, because that name is the search space
# below and a wrong one silently finds nothing.
egpu_root_bus_name() {
    local p
    p=$(basename "$(dirname "$(readlink -f "$PCI_DEVICES/$1" 2>/dev/null)")" 2>/dev/null)
    [[ $p == pci[0-9]* ]] || return 1
    printf 'PCI Bus %s\n' "${p#pci}"
}

# Find a free hole for the root-port window and print its base as 0x...
#
#   $1  size wanted, in MB    $2  root port BDF    $3  layout file
#   $4  preferred base - returned as-is if it fits in any free gap, so a value
#       already proven on this hardware wins over an equally free but untried
#       one. Empty means "no preference, take the lowest that fits".
#
# WHERE IT IS ALLOWED TO LOOK, AND WHY THAT IS NARROW
#
# Not "anywhere unoccupied". The module ends in pci_claim_resource(), which
# needs the window to have a parent in the root bus resource tree - so the only
# legal homes are the host bridge's own _CRS apertures, which is what the
# "PCI Bus 0000:00" entries in /proc/iomem are. A base outside every one of them
# cannot be claimed however free it looks. On the machine this was developed on
# the relevant aperture is [mem 0x4000000000-0x7fffffffff], 256 GB, essentially
# empty - which is why there was a hole to write down in the first place.
#
# Above 4 GB only, which is the entire point of moving the window: firmware puts
# it below 4 GB where it cannot grow, and pci_bus_alloc_resource() would have
# preferred the high region for a 64-bit window had it ever been asked.
#
# WHY THE ROOT PORT'S OWN WINDOW IS NOT AN OBSTACLE
#
# Its current prefetchable window shows up as a child of the aperture, named
# after the root port - and we are about to release it, so counting it as
# occupied would make the search skip past the very space it is meant to reuse
# (and pick a different answer on a second run). It is excluded by name.
#
# Excluding every child with that name is safe rather than approximate: a
# bridge's OTHER memory window is architecturally 32-bit - PCI_MEMORY_BASE and
# PCI_MEMORY_LIMIT have no upper-32 companions - so inside an aperture above
# 4 GB the root port cannot own anything except the window we are moving.
egpu_find_free_window() {
    local want_mb=${1:-$EGPU_WIN_MB_DEFAULT} rp=${2:-} f=${3:-/proc/iomem} prefer=${4:-}
    local want=$(( want_mb * 1024 * 1024 ))
    local busname line body lead range name
    local -a dep=() beg=() end=() nam=()

    [[ -r $f ]] || return 1
    # Derived where possible, assumed only as a fallback. A root port sits on
    # the host bridge's own bus, which is 0000:00 on every x86 machine - so the
    # assumption is safe, but deriving it is still better than trusting that.
    # An empty $rp fails the derivation cleanly and lands here too.
    busname=$(egpu_root_bus_name "${rp:-}") || busname="PCI Bus 0000:00"

    # Depth comes from the indentation: /proc/iomem nests a child two spaces
    # deeper than its parent, and that nesting IS the containment information -
    # a child's range is inside its parent's.
    while IFS= read -r line; do
        body=${line#"${line%%[![:space:]]*}"}
        lead=$(( ${#line} - ${#body} ))
        [[ $body == *" : "* ]] || continue
        range=${body%% : *}; name=${body#* : }
        # Validate as hex BEFORE the arithmetic below. "$((16#$x))" on anything
        # that is not clean hex splits into a second word, which under "set -u"
        # aborts the caller with "unbound variable" - so one unexpected line in
        # this file would take the whole bring-up down instead of being skipped.
        [[ $range =~ ^[0-9a-fA-F]+-[0-9a-fA-F]+$ ]] || continue
        dep+=( $(( lead / 2 )) )
        beg+=( $((16#${range%%-*})) )
        end+=( $((16#${range##*-})) )
        nam+=( "$name" )
    done < "$f"

    # Every free gap above 4 GB, collected before anything is chosen: the
    # preferred base has to be checked against ALL of them, and it may well sit
    # in a later aperture than the first gap that would merely fit.
    local n=${#dep[@]} i j cursor
    local -a gap_lo=() gap_hi=()
    for (( i = 0; i < n; i++ )); do
        [[ ${nam[i]} == "$busname" ]] || continue
        # Zeroed addresses mean we are not root and every range reads 0-0. That
        # is not "no space", it is "no information" - refuse to answer.
        (( end[i] > beg[i] )) || continue
        (( end[i] >= EGPU_FOUR_GB )) || continue

        cursor=$(( beg[i] > EGPU_FOUR_GB ? beg[i] : EGPU_FOUR_GB ))
        cursor=$(( (cursor + EGPU_WIN_ALIGN - 1) / EGPU_WIN_ALIGN * EGPU_WIN_ALIGN ))

        # Direct children only. Anything deeper sits inside one of them and is
        # already accounted for by its parent's range.
        for (( j = i + 1; j < n; j++ )); do
            (( dep[j] > dep[i] )) || break           # left this aperture
            (( dep[j] == dep[i] + 1 )) || continue
            [[ ${nam[j]} == "$rp" ]] && continue     # the window we are moving
            (( end[j] < cursor )) && continue
            (( beg[j] > cursor )) && { gap_lo+=( "$cursor" ); gap_hi+=( $(( beg[j] - 1 )) ); }
            cursor=$(( (end[j] + EGPU_WIN_ALIGN) / EGPU_WIN_ALIGN * EGPU_WIN_ALIGN ))
        done

        # The tail of the aperture, after the last child.
        (( end[i] >= cursor )) && { gap_lo+=( "$cursor" ); gap_hi+=( "${end[i]}" ); }
    done

    local k g=${#gap_lo[@]}
    # The preferred base wins wherever it fits. Alignment is re-checked rather
    # than assumed: this value can come from a human via WIN_BASE.
    if [[ -n $prefer ]]; then
        local p=$(( prefer ))
        if (( p % EGPU_WIN_ALIGN == 0 )); then
            for (( k = 0; k < g; k++ )); do
                (( p >= gap_lo[k] && p + want - 1 <= gap_hi[k] )) \
                    && { printf '0x%x\n' "$p"; return 0; }
            done
        fi
    fi
    for (( k = 0; k < g; k++ )); do
        (( gap_hi[k] + 1 - gap_lo[k] >= want )) \
            && { printf '0x%x\n' "${gap_lo[k]}"; return 0; }
    done
    return 1
}

# THE BAR1 SIZE IS NOT A DEFAULT ANY MORE - IT IS READ FROM THE CARD.
#
# It used to be a written-down 8 (2^8 = 256 MB), which is simply what this
# particular Ada card powers up with. So the ReBAR write was a no-op dressed as
# a decision, and on a card with a different native BAR1 it would have been an
# unrequested resize. Reading the control register instead means the default is
# "leave the card at the size it asks for", and REBAR_SIZE becomes a pure
# override - which is the only way it was ever really used: 06-bar-fallback
# SHRINKS BAR1 when the window cannot fit it.
#
# The fallback below is reached only when the card cannot be asked at all - no
# root, no card, or no ReBAR capability.
EGPU_REBAR_SIZE_FALLBACK=8

# Size code the card currently reports for a BAR - its own default until
# something writes the control register. Needs root: this is config space.
egpu_rebar_current() {
    local off
    off=$(egpu_rebar_entry "$1" "${2:-1}") || return 1
    egpu_rebar_get "$1" "$off"
}

# Fill in and export WIN_BASE / WIN_MB / REBAR_SIZE.
#
# CALL THIS AFTER egpu_resolve AND AFTER THE ROOT CHECK: the BAR1 size comes
# from the card's config space and the window base from /proc/iomem, whose
# addresses read as zero to a non-root reader. Both need root, and both have a
# fallback, so a caller that gets the order wrong gets a silent written-down
# answer rather than an error. EGPU_WIN_BASE_SOURCE says which happened.
# NOT plain "EGPU_WIN_BASE_SOURCE=" - it must survive being inherited, for the
# same reason EGPU_LOG must: this file gets sourced afresh in every child
# process, and a bare assignment would wipe the value the parent exported.
EGPU_WIN_BASE_SOURCE=${EGPU_WIN_BASE_SOURCE:-}
egpu_window_defaults() {
    WIN_MB=${WIN_MB:-$EGPU_WIN_MB_DEFAULT}
    # WIN_MB first: the search needs to know how much space to look for.
    #
    # INHERITANCE IS THE TRAP HERE, and it is why the source is exported too.
    #
    # This function EXPORTS WIN_BASE, and it runs more than once per bring-up:
    # run.sh resolves it, then 03-build-module and 04-window each call this
    # again in a child process. Testing WIN_BASE alone cannot tell "the user
    # asked for this address" from "my parent already worked it out" - so every
    # child relabelled a searched base as "override", and 04-window, the only
    # place that PRINTS the label, could therefore never show the truth or fire
    # the "blind" warning. A decided source travelling with the value fixes it.
    if [[ -n ${WIN_BASE:-} && -n ${EGPU_WIN_BASE_SOURCE:-} ]]; then
        : # inherited from a parent that already decided - keep its verdict
    elif [[ -n ${WIN_BASE:-} ]]; then
        EGPU_WIN_BASE_SOURCE=override
    elif WIN_BASE=$(egpu_find_free_window "$WIN_MB" "${EGPU_ROOT_PORT:-}" \
                        /proc/iomem "$EGPU_WIN_BASE_PREFERRED"); then
        # Same answer as the constant means the machine matches the one this was
        # developed on; a different one means the search actually did something.
        [[ $(( WIN_BASE )) -eq $(( EGPU_WIN_BASE_PREFERRED )) ]] \
            && EGPU_WIN_BASE_SOURCE=preferred || EGPU_WIN_BASE_SOURCE=discovered
    else
        WIN_BASE=$EGPU_WIN_BASE_PREFERRED
        EGPU_WIN_BASE_SOURCE=blind
    fi
    if [[ -z ${REBAR_SIZE:-} ]]; then
        REBAR_SIZE=$(egpu_rebar_current "${EGPU_GPU:-}" 1) \
            || REBAR_SIZE=$EGPU_REBAR_SIZE_FALLBACK
    fi
    export WIN_BASE WIN_MB REBAR_SIZE EGPU_WIN_BASE_SOURCE
}

# The BAR1 size we expect once the window is in place, spelled the way lspci
# spells it ("256M"). Read from the ReBAR control register rather than from the
# assigned BAR, because an unassigned BAR has no size to report - which is
# exactly the state run.sh is testing for.
egpu_bar1_expected() { printf '%dM' $(( 2 ** ${REBAR_SIZE:-$EGPU_REBAR_SIZE_FALLBACK} )); }

# ---------------------------------------------------------------- BARs
#
# There were FIVE different ways of reading BAR1 in this package. These are the
# two that are actually different questions: how big is it, and is it assigned.

# Raw base address of a BAR from sysfs. 0x0 means unassigned.
egpu_bar_base() {
    local r=$PCI_DEVICES/$1/resource
    [[ -f $r ]] || return 1
    awk -v n="$2" 'NR == n + 1 { print $1 }' "$r"
}

egpu_bar_assigned() {
    local v
    v=$(egpu_bar_base "$1" "$2") || return 1
    [[ -n $v && $v != 0x0000000000000000 ]]
}

# ---------------------------------------------------------------- topology
#
# Six scripts opened with the same four lines. This EXITS rather than returning:
# every caller treated the failure as fatal. The two places that tolerate a
# missing card - 01-check, and run.sh --off - call egpu_resolve directly.
egpu_resolve_or_die() {
    if ! egpu_resolve "${GPU:-}"; then
        echo "Cannot resolve eGPU topology. Run $EGPU_SCRIPTS/02-devices.sh to see what is present." >&2
        exit 1
    fi
    # Adopt what discovery found. Leaving GPU empty is worse than no answer:
    # "lspci -s ''" matches EVERY device instead of one, which silently turns
    # any BAR check into a multi-line answer.
    GPU=$EGPU_GPU
    BRIDGE=${BRIDGE:-$EGPU_BRIDGE}
}

# ---------------------------------------------------------------- the module
#
# module/Makefile owns the build path; ask make for it so it is stated in
# exactly one place. Sets EGPU_BUILDDIR and EGPU_KO.
# Polling instead of fixed sleeps. Each takes the OLD sleep length as its limit,
# so the worst case is the same as before and the common case is much shorter.
#
# egpu_wait_until SECS CMD...   poll CMD every 0.1 s until it succeeds.
#                               Returns CMD's last status (0 = condition met).
egpu_wait_until() {
    local n=$(( $1 * 10 )) i
    shift
    for (( i = 0; i < n; i++ )); do
        "$@" 2>/dev/null && return 0
        sleep 0.1
    done
    "$@" 2>/dev/null
}

# egpu_wait_pci_quiet SECS TENTHS   wait until the number of PCI devices has not
#                               changed for TENTHS x 0.1 s, at most SECS in all.
#                               Enumeration behind a Thunderbolt tunnel arrives in
#                               pieces; this is "has it stopped arriving".
egpu_wait_pci_quiet() {
    local max=$(( $1 * 10 )) need=$2 i last cur same=0
    last=$(ls "$PCI_DEVICES" | wc -l)
    for (( i = 0; i < max; i++ )); do
        sleep 0.1
        cur=$(ls "$PCI_DEVICES" | wc -l)
        if [[ $cur == "$last" ]]; then
            (( ++same >= need )) && return 0
        else
            same=0; last=$cur
        fi
    done
    return 1
}

egpu_module_ko() {
    local d
    d=$(make --no-print-directory -C "$EGPU_MODULE" -s print-builddir 2>/dev/null)
    EGPU_BUILDDIR=${d:-$EGPU_BUILD}
    EGPU_KO=$EGPU_BUILDDIR/egpu_rp_window.ko
}

# ---------------------------------------------------------------- GSP switch
#
# The kill switch, written as a safety net whenever the driver might bind before
# the link cap is in place and moved aside once it is. The name sorts late in
# modprobe.d on purpose.
EGPU_GSPOFF=/etc/modprobe.d/zzzz-egpu-gsp-off.conf

egpu_gsp_block() { printf 'options nvidia NVreg_EnableGpuFirmware=0\n' > "$EGPU_GSPOFF"; }

# DELETED, not renamed to .disabled-<stamp>.
#
# It used to be moved aside "so you can see it existed", and only run.sh --off
# ever cleaned the copies up - so every successful bring-up left one more behind.
# Fifteen of them had piled up in /etc/modprobe.d in two days. Nothing ever read
# one: egpu_gsp_block recreates the file from a single printf, so there was never
# anything in it to preserve.
#
# Non-zero when there was no block to remove.
egpu_gsp_unblock() {
    [[ -f $EGPU_GSPOFF ]] || return 1
    rm -f "$EGPU_GSPOFF"
}

# Sweep up the .disabled-<stamp> copies left by the version that renamed instead
# of deleting. Kept so an existing install cleans itself; delete this once no
# machine has any.
egpu_gsp_clean() {
    local f
    for f in "$EGPU_GSPOFF".disabled-*; do
        [[ -e $f ]] || continue
        rm -f "$f" && ok "removed stale $(basename "$f")"
    done
    return 0
}

# ---------------------------------------------------------------- the driver
EGPU_NV_MODULES=(nvidia_drm nvidia_modeset nvidia_uvm nvidia)

# Unload the stack top-down. On failure the module that would not go is left in
# EGPU_UNLOAD_FAILED, so the caller can explain the specific reason - which
# differs: nvidia_drm held by the compositor is expected and needs a session
# restart, anything else needs lsof.
EGPU_UNLOAD_FAILED=
egpu_unload_stack() {
    local m
    EGPU_UNLOAD_FAILED=
    for m in "${EGPU_NV_MODULES[@]}"; do
        [[ -d /sys/module/$m ]] || continue
        if modprobe -r "$m" 2>/dev/null; then
            ok "$m unloaded"
        else
            bad "$m NOT unloaded (refcnt=$(cat /sys/module/$m/refcnt 2>/dev/null))"
            EGPU_UNLOAD_FAILED=$m
            return 1
        fi
    done
    return 0
}

egpu_loaded_modules() {
    local m out=
    for m in nvidia nvidia_uvm nvidia_modeset nvidia_drm egpu_rp_window; do
        [[ -d /sys/module/$m ]] && out+="$m "
    done
    printf '%s' "$out"
}

# Proof that GSP is running is a non-empty firmware version from nvidia-smi.
# The requested mode in /proc/driver/nvidia/params is NOT proof: 18 = 0x12 =
# MODE_DEFAULT|POLICY_ALLOW_UNSIGNED only means "the driver decides".
egpu_gsp_version() {
    local v
    v=$(nvidia-smi -q 2>/dev/null | grep -i 'GSP Firmware Version' | sed 's/.*: *//')
    [[ -n $v && $v != N/A ]] || return 1
    printf '%s\n' "$v"
}

# The DRM card owned by the nvidia driver, plus its PCI IDs. Discovered, never
# hardcoded: card numbering moves on a machine with a USB display and a
# hot-plugged eGPU.
#
# NOTE the EGPU_CARD_* names. EGPU_VENDOR is already taken by egpu_resolve for
# the vendor of the resolved PCI device, and 10-/11- used to call this one
# EGPU_VENDOR too - harmless only as long as they did not source this file.
EGPU_CARD=; EGPU_CARD_BDF=; EGPU_CARD_VENDOR=; EGPU_CARD_DEVICE=
egpu_nv_card() {
    local c drv
    EGPU_CARD=; EGPU_CARD_BDF=; EGPU_CARD_VENDOR=; EGPU_CARD_DEVICE=
    for c in /sys/class/drm/card[0-9]*; do
        [[ -e $c/device/driver ]] || continue
        drv=$(basename "$(readlink -f "$c/device/driver")")
        [[ $drv == nvidia ]] || continue
        EGPU_CARD=$(basename "$c")
        EGPU_CARD_BDF=$(basename "$(readlink -f "$c/device")")
        EGPU_CARD_VENDOR=$(cat "$c/device/vendor" 2>/dev/null)
        EGPU_CARD_DEVICE=$(cat "$c/device/device" 2>/dev/null)
        return 0
    done
    return 1
}

# Load the KMS half of the stack, and make sure /dev/nvidia-modeset exists.
#
# WHY THE NODE NEEDS HELP. Ubuntu creates the /dev/nvidia* nodes with
# /sbin/ub-device-create, fired by a udev rule when nvidia BINDS to the PCI
# device. At that moment nvidia_modeset is not loaded - it is loaded here, by
# hand, and our own 71-nvidia.rules has the "RUN+=modprobe nvidia-modeset" line
# removed on purpose, because auto-loading it hung the machine during bring-up.
#
# So nothing ever created /dev/nvidia-modeset, and NOTHING VISIBLE BROKE:
# compute, CUDA, rendering and KMS all use other nodes. Only Vulkan opens this
# one. It got ENOENT, the driver answered VK_ERROR_UNKNOWN, and vulkaninfo did
# not even error - it segfaulted. That cost a full day of chasing a phantom
# driver bug, which is why the sequence lives here once instead of twice.
egpu_load_display_stack() {
    local m
    for m in nvidia_uvm nvidia_modeset; do
        modprobe --ignore-install "$m" && ok "$m" || warn "$m failed"
    done
    # Idempotent, so calling it unconditionally is safe.
    [[ -x /sbin/ub-device-create ]] && /sbin/ub-device-create 2>/dev/null || true
    if [[ -e /dev/nvidia-modeset ]]; then
        ok "/dev/nvidia-modeset present (Vulkan presentation needs it)"
    elif mknod /dev/nvidia-modeset c 195 254 2>/dev/null && chmod 666 /dev/nvidia-modeset 2>/dev/null; then
        # Major 195 is shared by nvidia, nvidia-modeset and nvidiactl (see
        # /proc/devices): nvidiactl is minor 255, GPUs are 0..N, modeset is 254.
        ok "/dev/nvidia-modeset created by hand"
    else
        bad "/dev/nvidia-modeset MISSING - Vulkan presentation will fail with VK_ERROR_UNKNOWN"
    fi
    # fbdev is stated even though 1 is the driver's own default: modprobe.d is
    # concatenated and the kernel takes the last repeated parameter, so being
    # explicit is what makes the effective configuration deterministic no matter
    # what an older install left behind.
    modprobe --ignore-install nvidia_drm modeset=1 fbdev=1 \
        && ok "nvidia_drm modeset=1 fbdev=1" || warn "nvidia_drm failed"
}

# The udev rule that hands mutter a tag for the card. 08-primary-gpu and
# 09-teardown wrote byte-identical matcher lines differing only in the tag.
#
# egpu_nv_card must have run.  $1 file, $2 tag, $3.. extra comment lines.
egpu_write_mutter_tag_rule() {
    local file=$1 tag=$2
    shift 2
    mkdir -p "$(dirname "$file")" || return 1
    {
        printf '# Written by %s\n#\n' "${0##*/}"
        printf '# %s\n' "$@"
        printf '#\n'
        printf '# Matching is on PCI vendor:device, not /dev/dri/cardN: card numbering\n'
        printf '# moves here - a USB display can take card0 and the eGPU is hot-plugged.\n'
        printf '# It matches nothing at boot, because the card is absent until run.sh has\n'
        printf '# set up the tunnel, so a normal boot is unaffected.\n'
        printf 'SUBSYSTEM=="drm", ENV{DEVTYPE}=="drm_minor", ENV{DEVNAME}=="/dev/dri/card[0-9]", SUBSYSTEMS=="pci", ATTRS{vendor}=="%s", ATTRS{device}=="%s", TAG+="%s"\n' \
            "$EGPU_CARD_VENDOR" "$EGPU_CARD_DEVICE" "$tag"
    } > "$file"
}

# ---------------------------------------------------------------- release state
#
# --release has TWO parts, and the second one is what makes it real:
#
#   1. mutter-device-ignore   the compositor stops opening the card
#   2. hide the device nodes  nothing ELSE can open it either
#
# Part 2 exists because of 2026-12-05: with only part 1, every program started
# after the session restart - the terminal (GTK4), VS Code (Electron) - still
# loaded the NVIDIA GL/Vulkan stack, opened /dev/nvidia0 and the render node,
# and pinned the module. mutter-device-ignore says nothing to them: they find
# the GPU through the Vulkan/EGL vendor libraries, which open /dev/nvidia*
# by themselves. Taking away the permission makes those libraries find no
# device and fall back to the Radeon/Intel, so new windows never land on it.
#
# Both are teardown STATE, not configuration: in /run (tmpfs), cleared by
# egpu_clear_ignore_tag, which every run.sh calls first - otherwise a replug
# without reboot would bring the card back ignored AND unreadable.
EGPU_IGNORE_RULE=/run/udev/rules.d/63-egpu-ignore.rules
EGPU_HIDE_RULE=/run/udev/rules.d/72-egpu-hide.rules   # < 73-seat-late, which applies uaccess

# Every device node a client needs to use the card, as they exist right now.
egpu_card_nodes() {
    local n
    for n in /dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-modeset /dev/nvidia-uvm /dev/nvidia-uvm-tools; do
        [[ -c $n ]] && printf '%s\n' "$n"
    done
    [[ -n ${EGPU_CARD:-} ]] || return 0
    for n in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
        [[ $n != *-* && -e $n/device ]] || continue
        if [[ $(readlink -f "$n/device") == $(readlink -f "/sys/class/drm/$EGPU_CARD/device") ]]; then
            printf '/dev/dri/%s\n' "${n##*/}"
        fi
    done
}

# Make the card unusable for everyone but root. egpu_nv_card must have run.
egpu_hide_card() {
    local n
    mkdir -p "$(dirname "$EGPU_HIDE_RULE")" || return 1
    {
        printf '# Written by %s --release. Teardown state, /run only, removed by run.sh.\n#\n' "${0##*/}"
        printf '# Keeps every program except root away from the external GPU DRM nodes, so\n'
        printf '# nothing started after the session restart can open it. Without this the\n'
        printf '# uaccess ACL hands the render node back to the logged-in user on every\n'
        printf '# udev change event (for example a monitor hotplug).\n'
        printf 'SUBSYSTEM=="drm", ENV{DEVTYPE}=="drm_minor", SUBSYSTEMS=="pci", ATTRS{vendor}=="%s", ATTRS{device}=="%s", TAG-="uaccess", OWNER="root", GROUP="root", MODE="0600"\n' \
            "$EGPU_CARD_VENDOR" "$EGPU_CARD_DEVICE"
    } > "$EGPU_HIDE_RULE" || return 1
    udevadm control --reload 2>/dev/null
    udevadm trigger --subsystem-match=drm 2>/dev/null
    udevadm settle 2>/dev/null
    # udev will not strip an ACL it granted earlier, and /dev/nvidia* are not
    # udev's at all (created by ub-device-create / nvidia-modprobe).
    for n in $(egpu_card_nodes); do
        setfacl -b "$n" 2>/dev/null
        chown root:root "$n" && chmod 0600 "$n" || return 1
    done
    return 0
}

# Undo egpu_hide_card and the ignore tag. Returns 0 if either was in place.
egpu_clear_ignore_tag() {
    local had=1 n
    if [[ -f $EGPU_IGNORE_RULE ]]; then
        rm -f "$EGPU_IGNORE_RULE" && ok "removed $EGPU_IGNORE_RULE"
        had=0
    fi
    if [[ -f $EGPU_HIDE_RULE ]]; then
        rm -f "$EGPU_HIDE_RULE" && ok "removed $EGPU_HIDE_RULE"
        had=0
    fi
    (( had == 0 )) || return 1
    udevadm control --reload 2>/dev/null && ok "udev rules reloaded"
    # A reload only affects future events; the retrigger puts the change on a
    # DRM node that already exists (the card-already-up case), so the next
    # session start no longer sees mutter-device-ignore on it, and uaccess
    # hands the render node back.
    udevadm trigger --subsystem-match=drm 2>/dev/null && ok "drm devices retriggered"
    udevadm settle 2>/dev/null
    # The nvidia nodes were chmod'ed by hand, so they are restored by hand to
    # what the driver creates them as. This also covers nodes that outlived an
    # --unload with mode 0600: the next bring-up would otherwise inherit it.
    for n in /dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-modeset /dev/nvidia-uvm /dev/nvidia-uvm-tools; do
        [[ -c $n ]] && chmod 0666 "$n"
    done
    ok "device nodes accessible again"
    return 0
}

# One row per connector of a card: name, status, EDID size, first mode.
# Returns non-zero when no connector reports "connected".
egpu_print_connectors() {
    local card=$1 conn st ed live=0
    [[ -n $card ]] || return 1
    printf '      %-12s %-14s %-8s %s\n' CONNECTOR STATUS EDID MODE
    for conn in /sys/class/drm/"$card"-*; do
        [[ -e $conn/status ]] || continue
        st=$(cat "$conn/status")
        ed=$(wc -c < "$conn/edid" 2>/dev/null || echo 0)
        [[ $st == connected ]] && live=1
        printf '      %-12s %-14s %-8s %s\n' "${conn##*/$card-}" "$st" "${ed}B" \
            "$(head -1 "$conn/modes" 2>/dev/null || echo '-')"
    done
    (( live ))
}

# ---------------------------------------------------------------- PCIe link
EGPU_LNKCTL2=CAP_EXP+30.w          # Link Control 2
EGPU_LNKCTL=CAP_EXP+10.w           # Link Control
EGPU_LNKSTA=CAP_EXP+12.w           # Link Status

egpu_speed_name() {
    case $(( $1 & 0xf )) in
        1) echo "Gen1 2.5GT/s" ;; 2) echo "Gen2 5GT/s"  ;; 3) echo "Gen3 8GT/s"  ;;
        4) echo "Gen4 16GT/s" ;; 5) echo "Gen5 32GT/s" ;; *) echo "?($1)" ;;
    esac
}

egpu_show_link() {
    local dev c2 st
    for dev in "$@"; do
        [[ -n $dev ]] || continue
        c2=$(setpci -s "$dev" "$EGPU_LNKCTL2" 2>/dev/null) \
            || { printf '      %s: no read\n' "$dev"; continue; }
        st=$(setpci -s "$dev" "$EGPU_LNKSTA" 2>/dev/null) || st=0000
        printf '      %s  Target=%s  HW-Auto-Speed-Disable=%s  LnkSta=%s\n' "$dev" \
            "$(egpu_speed_name $((0x$c2)))" \
            "$([[ $((0x$c2 & 0x20)) -ne 0 ]] && echo SET || echo unset)" \
            "$(egpu_speed_name $((0x$st)))"
    done
}

# ---------------------------------------------------------------- readiness
#
# "Is the card up?" answered from config space alone: no BAR is touched and nothing
# is loaded, so it is safe to ask at any point and as often as needed. Needs root
# (setpci cannot see the PCIe capability otherwise).
#
# What it can say: every device from the card up to the root port answers, no link
# on the path is training, and the link status (speed, width, flags) of every one of
# them stopped changing. What it cannot say: whether the driver's GSP boot will
# succeed - only the load itself shows that.

# One sample of a list of devices (card first, then its ancestors up to the root
# port). Prints "<bdf>=<LnkSta> ..." and returns 1 if a device does not answer (no
# read, vendor ID 0xffff) or a link is training. A bridge whose PCIe capability
# cannot be read counts as "none" instead of failing.
egpu_path_sample() {
    local d id st
    for d in "$@"; do
        id=$(setpci -s "$d" VENDOR_ID 2>/dev/null) || return 1
        [[ -n $id && $id != ffff ]] || return 1
        st=$(setpci -s "$d" "$EGPU_LNKSTA" 2>/dev/null) || st=none
        [[ $st == none ]] || (( ! (0x$st & 0x0800) )) || return 1   # Link Training
        printf '%s=%s ' "$d" "$st"
    done
}

# egpu_card_ready DEV [SECS=5] [HOLD_TENTHS=10]
# 0 once the path answers and the link status of EVERY device on it has been
# identical and non-training for HOLD_TENTHS x 0.1 s of wall-clock time. 1 if that
# did not happen within SECS. A retrain or a speed change restarts the window: that
# is what "the link is still moving" looks like (the Gen3<->Gen4 oscillation,
# below). The path is worked out once; each sample then costs only the setpci reads.
egpu_card_ready() {
    local dev=$1 secs=${2:-5} hold=$(( ${3:-10} * 100 )) path cur last= t0 since now
    path="$dev $(egpu_ancestors "$dev")"
    t0=$(( ${EPOCHREALTIME/./} / 1000 )); since=$t0
    while :; do
        now=$(( ${EPOCHREALTIME/./} / 1000 ))
        # shellcheck disable=SC2086
        if cur=$(egpu_path_sample $path) && [[ -n $cur && $cur == "$last" ]]; then
            (( now - since >= hold )) && return 0
        else
            since=$now
        fi
        last=$cur
        (( now - t0 >= secs * 1000 )) && return 1
        sleep 0.05
    done
}

# Human-readable version of one sample, for logs and for "egpu-boot --check-link".
egpu_check_link() {
    local d id st
    for d in "$1" $(egpu_ancestors "$1"); do
        if ! id=$(setpci -s "$d" VENDOR_ID 2>/dev/null) || [[ -z $id ]]; then
            printf '      %s  no config read\n' "$d"; continue
        fi
        if ! st=$(setpci -s "$d" "$EGPU_LNKSTA" 2>/dev/null); then
            printf '      %s  id=%s  (no PCIe capability)\n' "$d" "$id"; continue
        fi
        printf '      %s  id=%s  LnkSta=%s x%d  %s  %s\n' "$d" "$id" \
            "$(egpu_speed_name $((0x$st)))" $(( (0x$st >> 4) & 0x3f )) \
            "$([[ $((0x$st & 0x0800)) -ne 0 ]] && echo 'TRAINING' || echo 'Train-')" \
            "$([[ $((0x$st & 0x2000)) -ne 0 ]] && echo 'DLActive+' || echo 'DLActive-')"
    done
}

# Target Link Speed = Gen<n>, plus bit 5 (Hardware Autonomous Speed Disable).
# Both are what stop the Gen3<->Gen4 oscillation behind the tunnel from
# retraining inside the GSP handshake window.
egpu_cap_apply() {
    local speed=$1 dev tgt
    shift
    tgt=$(printf '%04x' "$speed")
    for dev in "$@"; do
        [[ -n $dev ]] || continue
        setpci -s "$dev" "$EGPU_LNKCTL2"="$tgt":000f \
            || { bad "writing Target Link Speed on $dev failed"; return 1; }
        setpci -s "$dev" "$EGPU_LNKCTL2"=0020:0020 \
            || { bad "writing bit 5 on $dev failed"; return 1; }
        ok "$dev -> Target Gen$speed + bit5"
    done
}

egpu_cap_clear() {
    local dev
    for dev in "$@"; do
        [[ -n $dev ]] || continue
        setpci -s "$dev" "$EGPU_LNKCTL2"=0004:000f 2>/dev/null
        setpci -s "$dev" "$EGPU_LNKCTL2"=0000:0020 2>/dev/null
    done
    return 0
}

# ---------------------------------------------------------------- ReBAR
#
# The Resizable BAR extended capability. Its offset used to be written down as
# 0xbb0 in two scripts - the value on the machine this was developed on, and the
# last hardware-specific constant in a package whose whole selling point is that
# nothing about the topology is. Walk the extended capability list instead: it
# starts at 0x100 and every header carries the offset of the next one in bits
# [31:20].
EGPU_REBAR_CAP_ID=0x0015

egpu_pci_dword() { setpci -s "$1" "$(printf '%x' "$2").L" 2>/dev/null; }

egpu_rebar_cap() {
    local dev=$1 off=0x100 raw h id depth=0
    off=$((off))
    while (( off >= 0x100 && depth++ < 64 )); do
        raw=$(egpu_pci_dword "$dev" "$off") || return 1
        [[ -n $raw ]] || return 1
        h=$((16#$raw))
        (( h == 0 || h == 0xffffffff )) && return 1
        id=$(( h & 0xffff ))
        (( id == EGPU_REBAR_CAP_ID )) && { printf '%d\n' "$off"; return 0; }
        off=$(( (h >> 20) & 0xfff ))
    done
    return 1
}

# Offset of the ReBAR *control* register for one BAR index. Layout per the spec:
# capability header at +0x00, then for each resizable BAR a capability register
# at +0x04+8i and a control register at +0x08+8i. The control register holds the
# BAR index in bits [2:0] and the size code in bits [13:8].
egpu_rebar_entry() {
    local dev=$1 bar=$2 cap n i off v
    cap=$(egpu_rebar_cap "$dev") || return 1
    v=$(egpu_pci_dword "$dev" $((cap + 8))) || return 1
    n=$(( ( $((16#$v)) >> 5 ) & 0x7 ))
    for ((i = 0; i < n; i++)); do
        off=$(( cap + 8 + 8 * i ))
        v=$(egpu_pci_dword "$dev" "$off") || continue
        (( ( $((16#$v)) & 0x7 ) == bar )) && { printf '%d\n' "$off"; return 0; }
    done
    return 1
}

# Current size code at a control-register offset. 2^code MB.
egpu_rebar_get() {
    local v
    v=$(egpu_pci_dword "$1" "$2") || return 1
    printf '%d\n' $(( ( $((16#$v)) >> 8 ) & 0x3f ))
}

# Write a size code and verify the card accepted it. A bridge reset can restore
# the previous size, so callers re-apply before every attempt rather than once.
egpu_rebar_set() {
    local dev=$1 off=$2 want=$3 old new got
    old=$(egpu_pci_dword "$dev" "$off") || return 1
    new=$(( ( $((16#$old)) & ~0x00003f00 ) | (want << 8) ))
    setpci -s "$dev" "$(printf '%x' "$off").L=$(printf '%08x' "$new")" || return 1
    got=$(egpu_rebar_get "$dev" "$off") || return 1
    (( got == want ))
}
