#!/usr/bin/env bash
# setup.sh - one-time setup of everything 01-check.sh looks at. Run it once on a
# new install, and again when 01-check asks for it (typically after a driver
# update that brings back the nvidia softdep). Safe to repeat: every step first
# looks at the current state and touches nothing that is already correct.
#
# WHY IT EXISTS
#
# The blocks that keep the NVIDIA driver from binding before the link-speed cap
# live outside this directory (/etc/modprobe.d, /etc/udev, the kernel command
# line, the driver's own DKMS source). A missing one does not show up as an
# error, it shows up as a machine RESET. 01-check.sh reports them; this script
# fixes them. It does NOT need the card to be plugged in.
#
# WHAT IT DOES
#
#   1. tools, kernel headers, driver   report only - prints the apt line
#   2. /etc/modprobe.d                 the canonical zzzz-egpu-package.conf, and
#                                      any conflicting modeset=0/fbdev=0 line in
#                                      other files commented out (with a .bak)
#   3. /etc/udev                       71-nvidia.rules, shadowing the one that
#                                      loads the driver by name
#   4. kernel command line             missing pcie_*/thunderbolt.*/pci= words
#                                      added to GRUB_CMDLINE_LINUX_DEFAULT, then
#                                      update-grub. ASKS FIRST. Needs a reboot.
#   5. flatpak NVIDIA extensions       setup/extras/flatpak-nvidia-sync ->
#                                      /usr/local/bin, plus its systemd unit,
#                                      enabled. Runs at boot, keeps the Flatpak
#                                      GL/GL32 extensions on the host's driver
#                                      version. Also STARTED once here, so a
#                                      new driver is matched without a reboot
#                                      (installs the missing extensions, removes
#                                      the old ones).
#   6. commands                        /usr/local/bin/egpu-run and egpu-setup
#   7. permissions                     execute bit on the package's own scripts
#   8. nvidia softdep                  setup/01-patch-nvidia-softdep.sh. nvidia
#                                      620.x declares a softdep, which makes
#                                      kmod ignore "install nvidia /bin/false".
#                                      Re-applied after every driver update.
#                                      Last because it is the slow one (DKMS).
#   9. 01-check.sh                     the verdict
#
# WHAT IT NEVER DOES: load or unload a module, touch the card, restart the
# session, reboot, or install packages.
#
# USAGE
#
#   sudo ./setup.sh                  # or: sudo egpu-setup
#   sudo ./setup.sh --yes            # do not ask before editing GRUB
#   sudo ./setup.sh --skip-grub      # leave the kernel command line alone
#   sudo ./setup.sh --skip-flatpak   # do not install the flatpak sync service
#
# EXIT CODE: that of the final 01-check.sh (0 = ready). A pending reboot is
# reported but does not change it.

set -uo pipefail

SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/egpu-lib.sh
source "$SELFDIR/lib/egpu-lib.sh"

YES=0; SKIP_GRUB=0; SKIP_FLATPAK=0
for a in "$@"; do case $a in
    -y|--yes)        YES=1 ;;
    --skip-grub)     SKIP_GRUB=1 ;;
    --skip-flatpak)  SKIP_FLATPAK=1 ;;
    -h|--help) egpu_usage "$0"; exit 0 ;;
    *) echo "Unknown argument: $a" >&2; exit 1 ;;
esac; done

egpu_require_root "$@"

ROOT=$SELFDIR
SCRIPTS=$ROOT/scripts
SETUPDIR=$ROOT/setup
EXTRAS=$ROOT/setup/extras
KVER=$(uname -r)
REBOOT=0        # a change that only takes effect after a reboot
PROBLEMS=0      # something the script could not do itself
problem() { PROBLEMS=$((PROBLEMS+1)); bad "$@"; }

echo "==================================================================="
echo " egpu-setup"
echo " package: $ROOT"
echo " kernel:  $KVER"
echo "==================================================================="

# ---------------------------------------------------------------- 1
hdr "1. Tools, kernel headers, driver (report only)"
# command -> package. Reported, never installed: a package manager run from
# inside a setup script is a surprise nobody asked for.
declare -A PKG=([lspci]=pciutils [setpci]=pciutils [modprobe]=kmod [modinfo]=kmod
                [make]=build-essential [gcc]=build-essential [awk]=gawk [dkms]=dkms)
need_pkgs=()
for t in lspci setpci modprobe modinfo make gcc awk dkms; do
    if command -v "$t" >/dev/null; then ok "$t"
    else bad "$t"; need_pkgs+=("${PKG[$t]}"); fi
done
if [[ -d /lib/modules/$KVER/build ]]; then ok "kernel headers for $KVER"
else bad "kernel headers for $KVER"; need_pkgs+=("<headers matching $KVER>"); fi
if (( ${#need_pkgs[@]} )); then
    mapfile -t uniq < <(printf '%s\n' "${need_pkgs[@]}" | sort -u)
    warn "install first, then run this again:  sudo apt install ${uniq[*]}"
    PROBLEMS=$((PROBLEMS+1))
fi
if ver=$(modinfo -k "$KVER" -F version nvidia 2>/dev/null) && [[ -n $ver ]]; then
    ok "nvidia $ver built for $KVER"
    HAVE_DRIVER=1
else
    warn "no nvidia module for $KVER - step 2 is skipped"
    info "install the NVIDIA driver (it must be built by DKMS), then run this again"
    HAVE_DRIVER=0
fi

# ---------------------------------------------------------------- 2
hdr "2. $EGPU_MODPROBE_D"
while read -r name; do
    [[ -n $name ]] && ok "commented out conflicting modeset=0/fbdev=0 in $name (backup kept)"
done < <(egpu_neutralise_modprobe_conflicts)
if cmp -s <(egpu_modprobe_canon_text) "$EGPU_MODPROBE_CANON" 2>/dev/null; then
    ok "$EGPU_MODPROBE_CANON is up to date"
else
    egpu_modprobe_canon_text > "$EGPU_MODPROBE_CANON" \
        && ok "wrote $EGPU_MODPROBE_CANON" \
        || problem "could not write $EGPU_MODPROBE_CANON"
fi

# ---------------------------------------------------------------- 3
hdr "3. udev: $EGPU_UDEV_RULE"
if cmp -s <(egpu_udev_rule_text) "$EGPU_UDEV_RULE" 2>/dev/null; then
    ok "up to date"
else
    egpu_write_udev_rule \
        && ok "wrote $EGPU_UDEV_RULE" \
        || problem "could not write $EGPU_UDEV_RULE"
    udevadm control --reload && info "udev reloaded"
fi

# ---------------------------------------------------------------- 4
hdr "4. Kernel command line"
GRUB=/etc/default/grub
# Same words 01-check.sh section 6 requires. Critical ones first.
WANT=(pcie_ports=native pcie_aspm=off pcie_port_pm=off
      thunderbolt.host_reset=0 thunderbolt.clx=0)
PCI_WANT="pci=assign-busses,hpbussize=0x33,realloc,hpmmiosize=32M,hpmmioprefsize=1M,hpiosize=0"

if (( SKIP_GRUB )); then
    info "skipped (--skip-grub)"
elif [[ ! -f $GRUB ]] || ! command -v update-grub >/dev/null; then
    warn "no $GRUB / update-grub - this is not a GRUB system, edit the boot loader by hand:"
    info "${WANT[*]} $PCI_WANT"
elif ! line=$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT="[^"]*"[[:space:]]*$' "$GRUB" | tail -1) || [[ -z $line ]]; then
    warn "cannot parse GRUB_CMDLINE_LINUX_DEFAULT in $GRUB (not in double quotes?) - add by hand:"
    info "${WANT[*]} $PCI_WANT"
else
    cur=${line#GRUB_CMDLINE_LINUX_DEFAULT=\"}; cur=${cur%%\"*}
    # Words from the other GRUB variable count too: they end up on the same line.
    other=$(sed -nE 's/^GRUB_CMDLINE_LINUX="([^"]*)".*/\1/p' "$GRUB" | tail -1)
    have=" $cur $other "
    add=(); conflict=()
    for w in "${WANT[@]}"; do
        key=${w%%=*}
        if [[ $have == *" $w "* ]]; then continue
        elif [[ $have == *" $key="* ]]; then conflict+=("$key (wanted $w)")
        else add+=("$w"); fi
    done
    if [[ $have == *" pci="* ]]; then
        [[ $have == *hpbussize* ]] || conflict+=("pci= (an existing pci= lacks hpbussize; wanted $PCI_WANT)")
    else add+=("$PCI_WANT"); fi

    for c in "${conflict[@]}"; do
        warn "GRUB sets a different value for $c - not touched, fix by hand"
        PROBLEMS=$((PROBLEMS+1))
    done

    if (( ${#add[@]} == 0 )); then
        ok "$GRUB already carries every required word"
        # The file can be right while the running kernel booted without it.
        miss_run=()
        for w in "${WANT[@]}"; do grep -qw -- "$w" /proc/cmdline || miss_run+=("$w"); done
        if (( ${#miss_run[@]} )); then
            warn "but the RUNNING kernel lacks: ${miss_run[*]}  -> reboot"
            REBOOT=1
        fi
    else
        new="$cur ${add[*]}"; new=${new# }
        echo "  missing: ${add[*]}"
        echo "  GRUB_CMDLINE_LINUX_DEFAULT=\"$new\""
        go=0
        if (( YES )); then go=1
        elif [[ -t 0 ]]; then
            read -r -p "  Write this to $GRUB and run update-grub? [y/N] " ans
            [[ $ans == [yYtT]* ]] && go=1
        else
            warn "not a terminal and no --yes: leaving $GRUB alone"
        fi
        if (( go )); then
            bak=$GRUB.bak-egpu-$(date +%Y%m%d-%H%M%S)
            cp -a "$GRUB" "$bak" && NEW="$new" perl -pi -e \
                's/^GRUB_CMDLINE_LINUX_DEFAULT=.*$/GRUB_CMDLINE_LINUX_DEFAULT="$ENV{NEW}"/' "$GRUB" \
                && ok "edited $GRUB (backup: $bak)" \
                || problem "could not edit $GRUB"
            if update-grub >/dev/null 2>&1; then ok "update-grub"; REBOOT=1
            else problem "update-grub failed - restore with: sudo cp $bak $GRUB"; fi
        else
            PROBLEMS=$((PROBLEMS+1))
            info "skipped - the kernel will lack the words above until you add them"
        fi
    fi
fi

# ---------------------------------------------------------------- 5
hdr "5. Flatpak NVIDIA extensions (flatpak-nvidia-sync)"
# A Flatpak app renders with org.freedesktop.Platform.GL.nvidia-<version>, and
# that has to be the HOST's driver version or the app falls back to software
# rendering. Every driver update therefore needs the matching extension, and
# the sync script installs it at boot. This step installs the script and its
# unit, enables it, and starts it once so that a fresh driver is matched now.
BIN=/usr/local/bin/flatpak-nvidia-sync
UNIT=/etc/systemd/system/flatpak-nvidia-sync.service
if (( SKIP_FLATPAK )); then
    info "skipped (--skip-flatpak)"
elif ! command -v flatpak >/dev/null; then
    info "flatpak is not installed - nothing to sync"
elif [[ ! -f $EXTRAS/flatpak-nvidia-sync || ! -f $EXTRAS/flatpak-nvidia-sync.service ]]; then
    problem "setup/extras/flatpak-nvidia-sync(.service) missing from the package"
else
    # Root-owned and outside any home directory on purpose: systemd runs it as
    # root, so it must not be a file an unprivileged user can rewrite.
    if cmp -s "$EXTRAS/flatpak-nvidia-sync" "$BIN" 2>/dev/null; then ok "$BIN is up to date"
    else install -m 0755 -o root -g root "$EXTRAS/flatpak-nvidia-sync" "$BIN" \
            && ok "installed $BIN" || problem "could not install $BIN"; fi

    changed=0
    if cmp -s "$EXTRAS/flatpak-nvidia-sync.service" "$UNIT" 2>/dev/null; then ok "$UNIT is up to date"
    else
        [[ -f $UNIT && ! -e $UNIT.orig ]] && cp -a "$UNIT" "$UNIT.orig" && info "kept the previous unit as $UNIT.orig"
        install -m 0644 -o root -g root "$EXTRAS/flatpak-nvidia-sync.service" "$UNIT" \
            && { ok "installed $UNIT"; changed=1; } || problem "could not install $UNIT"
    fi
    (( changed )) && systemctl daemon-reload
    if systemctl is-enabled --quiet flatpak-nvidia-sync.service 2>/dev/null; then
        ok "service enabled (runs at boot)"
    else
        systemctl enable flatpak-nvidia-sync.service >/dev/null 2>&1 \
            && ok "service enabled (runs at boot)" || problem "could not enable the service"
    fi

    # Run it now, through the unit (one code path, and the journal keeps the
    # output). The unit is Type=oneshot, so "start" returns when the sync is done.
    # It can fail for reasons that are not ours - Flathub lagging behind a new
    # driver, no network - so that is a warning, not a problem: the same unit
    # runs again at every boot. The time limit covers a slow download.
    echo "  syncing the Flatpak extensions with the host driver (this downloads)..."
    since=$(date '+%Y-%m-%d %H:%M:%S')
    if timeout 900 systemctl start flatpak-nvidia-sync.service; then
        journalctl -u flatpak-nvidia-sync.service --since "$since" --no-pager -o cat 2>/dev/null \
            | sed 's/^/    /'
        ok "flatpak extensions match the host driver"
    else
        journalctl -u flatpak-nvidia-sync.service --since "$since" --no-pager -o cat 2>/dev/null \
            | sed 's/^/    /'
        warn "the sync failed (see above) - the unit runs again at every boot,"
        info "or by hand: sudo systemctl start flatpak-nvidia-sync"
    fi
fi

# ---------------------------------------------------------------- 6
hdr "6. Commands: egpu-run, egpu-setup"
# Wrappers, not symlinks: run.sh and setup.sh locate their siblings through
# BASH_SOURCE's directory, and through a symlink that would be the link's
# directory. The path is written in from where THIS copy of the package lives,
# so moving the package and running setup.sh again repoints them.
#
# /usr/local/bin, not ~/.local/bin: both scripts need root, and sudo's
# secure_path (Ubuntu) does not include a home directory, so "sudo egpu-run"
# would not find a wrapper there.
CMDDIR=/usr/local/bin
wrapper_text() {
    printf '#!/usr/bin/env bash\n'
    printf '# Written by egpu-setup. Re-run setup.sh to repoint it if the package moves.\n'
    printf 'exec %q "$@"\n' "$1"
}
for pair in egpu-run:run.sh egpu-setup:setup.sh; do
    name=${pair%%:*}; dest=$CMDDIR/$name; target=$ROOT/${pair#*:}
    if cmp -s <(wrapper_text "$target") "$dest" 2>/dev/null; then
        ok "$dest -> $target"
    else
        [[ -e $dest && ! -e $dest.orig ]] && cp -a "$dest" "$dest.orig" && info "kept the previous $name as $dest.orig"
        wrapper_text "$target" > "$dest" && chmod 0755 "$dest" \
            && ok "wrote $dest -> $target" || problem "could not write $dest"
    fi
done
if [[ -n ${SUDO_USER:-} ]]; then
    uhome=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    for name in egpu-run egpu-setup; do
        [[ -n $uhome && -e $uhome/.local/bin/$name ]] \
            && info "$uhome/.local/bin/$name is now redundant (it wins in your PATH, same target)"
    done
fi

# ---------------------------------------------------------------- 7
hdr "7. Permissions"
n=0
for f in "$ROOT/run.sh" "$ROOT/setup.sh" "$SCRIPTS"/[0-9]*-*.sh "$SETUPDIR"/[0-9]*-*.sh \
         "$EXTRAS/flatpak-nvidia-sync"; do
    [[ -f $f && ! -x $f ]] && chmod +x "$f" && { info "chmod +x ${f#$ROOT/}"; n=$((n+1)); }
done
(( n )) && ok "$n file(s) made executable" || ok "all scripts executable"

# ---------------------------------------------------------------- 8
hdr "8. nvidia softdep (so that 'install nvidia /bin/false' is effective)"
# LAST of the changes on purpose: it is the one slow step (a DKMS rebuild), so
# everything cheap - the blocks in /etc - is already in place if it fails, and
# the one question this script asks (GRUB) has been answered before a long
# unattended build begins. The verdict follows directly and checks its result.
if (( HAVE_DRIVER )) && command -v dkms >/dev/null; then
    if "$SETUPDIR/01-patch-nvidia-softdep.sh"; then :
    else problem "setup/01-patch-nvidia-softdep.sh failed - nvidia is NOT blocked from loading by name"; fi
else
    info "skipped (no driver or no dkms)"
fi

# ---------------------------------------------------------------- 9
hdr "9. Verdict (01-check.sh)"
"$SCRIPTS/01-check.sh" --from-setup; check_rc=$?

echo
echo "==================================================================="
if (( REBOOT )); then
    echo " REBOOT REQUIRED - the kernel command line changed (or the running"
    echo " kernel booted without it). The card cannot be brought up before that."
fi
if (( PROBLEMS )); then
    echo " $PROBLEMS item(s) above need your hand."
fi
if (( check_rc == 0 && ! REBOOT && ! PROBLEMS )); then
    echo " Done. Next: sudo egpu-run"
fi
echo "==================================================================="
exit $check_rc
