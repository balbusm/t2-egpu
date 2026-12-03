# External GPU bring-up over Thunderbolt / USB4

A small, **portable** set of scripts that brings an external GPU up behind a
Thunderbolt or USB4 tunnel on Linux.

Developed on a MacBook Pro 15,1 (T2, 2018) with an AOOSTAR AG03 enclosure and
an RTX 4080, but nothing is tied to that machine, that enclosure, that
Thunderbolt port, or this directory. Addresses are discovered, not written
down.


---

## Start

```bash
cd <package-directory>

sudo ./setup.sh            # ONCE, and again whenever 01-check asks for it (typically
                           # after a driver update): put in place every block
                           # 01-check looks at. Needs no card.
sudo ./scripts/01-check.sh          # what is in place, what is missing (read-only)
sudo ./run.sh              # bring the card up, make it primary, restart session
```

`setup.sh` is idempotent - it looks at the current state first and touches
nothing that is already right. `--skip-flatpak` leaves the Flatpak step out. It
never loads a module, restarts the session, reboots or installs a package, and
**it does not touch the bootloader**: no kernel command line parameters are
needed, and cold start with the enclosure plugged in works on a stock command
line. Do not add `pci=assign-busses,hpbussize=...` - it hangs the boot right
after GRUB when the tunnel is up at power-on (see FINDINGS.md).

**Not after every driver update - only when the check says so.** The NVIDIA
620.x source carries a `softdep` (610.43.02 does not) that makes `kmod` ignore
`install nvidia /bin/false`, so the block that keeps the driver from binding
before the link-speed cap silently stops working. A new driver package unpacks a
fresh source tree and the patch is gone; whether a later version still ships the
`softdep` is up to NVIDIA. `run.sh` does not start in that case: its `01-check`
gate fails with *nvidia autoload is NOT blocked* and names `egpu-setup` as the
fix, which removes the softdep and rebuilds (`setup/01-patch-nvidia-softdep.sh`).

Note that the bare `run.sh` is the *most* consequential form, not the safest:
with no arguments it applies `--restart-ui` and `--primary-gpu`. It prints that
and waits 5 s. For a plain bring-up that touches neither:

```bash
sudo ./run.sh --plain
```

Any flag suppresses the two defaults, but `--plain` is the one that asks for
nothing else.

## Start with the enclosure plugged in ("cold-hot")

Connect the enclosure and reboot - nothing else. `setup.sh` installs and enables
`egpu-boot.service` (`--skip-boot-service` leaves it out). It is ordered
**before the display manager**: if the enclosure is connected it waits for the
card, brings it up with `run.sh --primary-gpu`, and only then does the login
screen start. So the login screen already runs with the card as the primary GPU
and no session has to be restarted.

The card is still brought up the hot-plug way - a few seconds into userspace -
not by the kernel's PCI scan.

**Without the enclosure the boot is not delayed.** The enclosure is recognised by
its Thunderbolt `unique_id`, which is in sysfs from the first second; if it is not
there the unit exits at once. The id is learned on the first boot with the card
(`/var/lib/egpu-boot/tb-uuids`; or pin it by hand, see below). After changing the
enclosure: connect it and run `sudo egpu-boot --refresh` (replaces the learned id,
errors out if no card / no identifiable enclosure is found, does not bring the card
up). `sudo egpu-boot --clean` forgets the id.

**Another way to recognise the enclosure: by name.** Instead of the learned id you
can match the Thunderbolt `device_name` in `/etc/default/egpu-boot`:

```bash
cat /sys/bus/thunderbolt/devices/*/device_name   # or: boltctl list
# /etc/default/egpu-boot
EGPU_TB_NAME="TBT5"        # exact name, or a shell pattern such as "TBT*"
```

`EGPU_TB_NAME` (and `EGPU_TB_UUID`, which pins the id by hand) override the learned
id; nothing is learned while either is set, and if both are set, matching either one
counts. The name is set by the enclosure's firmware and is *not* unique: every unit
of the same model matches, which is the point if you swap the enclosure for the same
model (its id changes, its name does not), and a drawback if two such enclosures can
be connected at once. The dock's name is of no use here - it is never a card.

A failing or hanging bring-up cannot keep the login screen away: the unit only
orders before the display manager, and times out after 300 s.

```bash
journalctl -b -u egpu-boot        # what it did this boot
sudo egpu-boot                    # the same thing by hand
sudoedit /etc/default/egpu-boot   # EGPU_BOOT_ARGS, EGPU_BOOT_WAIT, EGPU_TB_UUID, GPU
```

If a boot ever hangs there: at GRUB press `e` and append `egpu.skip` to the
`linux` line (this boot only), or `sudo systemctl disable egpu-boot.service`.

To let go of the card again without rebooting:

```bash
sudo ./run.sh --release    # compositor lets go, session restarts
                           # THE CABLE IS NOT SAFE TO PULL YET
sudo ./run.sh --unload     # after logging back in - now it is
```

On a new machine, or after reinstalling, **always start with `setup.sh`**.
Missing files under `/etc` do not show up as a script error — they show up as
a machine **reset**. That is why `run.sh` runs the check as a gate and
aborts before touching hardware.

If the card is not found, or several are:

```bash
./scripts/02-devices.sh     # candidates and the topology behind each
./scripts/02-devices.sh --all   # every display controller, internal ones included
sudo GPU=0000:07:00.0 ./run.sh
```

The whole allocation lives in memory. It is lost on reboot and when the
enclosure loses power: power-cycle the enclosure, then `sudo ./run.sh`.

---

## Layout

```
run.sh              the entry point for a bring-up
setup.sh            one-time setup, again after a driver update
scripts/            the numbered steps of a bring-up, in execution order
setup/              the numbered steps setup.sh calls, in its own order
extras/             files setup.sh installs (flatpak-nvidia-sync + unit)
boot/               the boot-time bring-up (egpu-boot.sh + egpu-boot.service)
lib/egpu-lib.sh     topology discovery and shared plumbing. Sourced, not run
module/             source of the window module plus its Makefile
logs/               run logs, one file per bring-up. Newest 10 kept
build/              module build output, regenerated
```

Only `run.sh` and `setup.sh` sit in the root: the first is the one script you
invoke in a normal bring-up, the second you run once and after a driver update.
Everything under `scripts/` is either something `run.sh` calls for you or a
diagnostic you reach for when it goes wrong; everything under `setup/` is called
by `setup.sh`.

Paths are derived, not assumed: `lib/egpu-lib.sh` works out the package root
from its own location and exports `EGPU_ROOT` / `EGPU_SCRIPTS` / `EGPU_LOGS` /
`EGPU_MODULE`. A script only has to find the library. The package still works
from any path and under any directory name.

## Files, in execution order

| file | role |
|---|---|
| `setup.sh` | **one-time setup, repeated after a driver update.** Writes the canonical `modprobe.d` file and the udev rule, installs the Flatpak NVIDIA sync service **and runs it once** (downloads the extensions for the host driver, removes the old ones), installs the commands, fixes execute bits, removes the nvidia `softdep` (`setup/01-patch-nvidia-softdep.sh`), then runs `01-check.sh`. Needs no card. Also installs the `egpu-run` and `egpu-setup` commands into `/usr/local/bin` (exec wrappers, not symlinks, and not in `~/.local/bin` - `sudo` does not search a home directory). The softdep rebuild is deliberately the last step before the verdict |
| `run.sh` | **entry point.** Check gate → window and BARs → link cap → GSP → driver stack → report. With NO arguments it also applies `--restart-ui` and `--primary-gpu`, so the bare command restarts your session and makes the card the compositor's primary GPU — it says so and waits 5 s first. Any flag suppresses both. Teardown lives here too: `--reset`, `--off`, `--release`, `--unload` - all four are handled before topology discovery, so they work with the card already gone |
| `scripts/01-check.sh` | prerequisites: tools, kernel, headers, driver, **effective** modprobe configuration, udev, hardware, package integrity. `--fix` writes the canonical modprobe.d file (also for a wrong D3cold / ReBAR setting), `--quiet` returns only an exit code |
| `scripts/02-devices.sh` | list external GPU candidates and their topology. Read-only, no root needed |
| `scripts/03-build-module.sh` | root-port window and BARs: rebuild the window module for the running kernel → `04` → `05`. `run.sh` calls it with `--configure-only`, so nothing is loaded; `--no-load` stops even earlier |
| `scripts/04-window.sh` | move the prefetchable window above 4 GB, remove and rescan the tunnel subtree |
| `scripts/05-load-driver.sh` | write the `modprobe.d`/udev blocks, prove they are effective, confirm BAR1, pin runtime PM — then load `nvidia` and check `nvidia-smi`. `--configure-only` does everything except the load, which is what `run.sh` wants: the cap has to come first |
| `scripts/06-bar-fallback.sh` | **fallback** — `05` calls it only if BAR1 came out unassigned |
| `scripts/07-link-cap-gsp.sh` | the cautious way in, for a risky experiment. Detaches into a transient systemd unit and drops to `multi-user.target`, so no compositor is holding the card and a hang cannot take a session with unsaved work — then calls `run.sh --plain`. It does **not** implement the bring-up; there is one implementation of that. `--off` hands off to `run.sh --off` |
| `scripts/08-check-outputs.sh` | card outputs and whether GSP really started. Read-only |
| `scripts/09-primary-gpu.sh` | **opt-in, verified working.** Make the card the compositor's *primary* GPU via a udev tag, so the monitor on it needs no tunnel round trip. Measured: external **137.9 → 230 fps**, internal **181.1 → ~150** — the cost moves, it does not vanish. Applications then land on the card with no offload variables at all. `--on` is this-boot-only, `--on --persist` survives reboot, `--off` clears both. `run.sh` runs it as *its own* step 10, only with `--primary-gpu` — that number is run.sh's internal step, not this file's position |
| `scripts/10-teardown.sh` | **untested.** Let go of the card so the cable can be pulled with the machine running. `--release` (drop GPU selection, tag the card `mutter-device-ignore`, restart the session — the cable is *not* safe yet), then `--unload` (unload the stack, verify nothing holds it — now it is). `--off` undoes `--release`, `--status` shows who holds the card. Reachable as `run.sh --release` / `--unload` |
| `boot/egpu-boot.sh` | **boot-time bring-up ("cold-hot" start).** Run by `egpu-boot.service`, or by hand as `sudo egpu-boot`. Ordered before the display manager. Kill switch, "already up" check, recognises the enclosure by its Thunderbolt id (no enclosure: exits at once), waits up to 30 s for the card, then `run.sh --primary-gpu`. `--refresh` / `--clean` manage the learned enclosure id; `egpu-boot.service` sits next to it in `boot/`. Configured by the optional `/etc/default/egpu-boot` |
| `setup/01-patch-nvidia-softdep.sh` | **called by `setup.sh`, never by `run.sh`.** Remove `MODULE_SOFTDEP` from the nvidia DKMS source and rebuild, so `install nvidia /bin/false` works again. Does nothing when already right; `--force` rebuilds anyway, `--all-kernels` covers every kernel dkms has the module for. `setup.sh` calls it |
| `extras/` | `flatpak-nvidia-sync` and its systemd unit. Installs the Flatpak `org.freedesktop.Platform.GL/GL32.nvidia-<version>` extensions that match the host driver, at boot, and removes old ones - a Flatpak app needs the extension for exactly the host's driver version. `setup.sh` copies them to `/usr/local/bin` and `/etc/systemd/system` (root-owned, because systemd runs the script as root), enables the unit and starts it once |
| `lib/egpu-lib.sh` | shared topology discovery **and shared plumbing** — reporters, logging with a guaranteed flush, the GSP kill switch, the KMS load sequence, the mutter udev-rule writer, link-cap and ReBAR register access. Sourced, not run |
| `module/` | source of the window module plus its Makefile. Rebuilt on every run |
| `logs/` | run logs, the last 10 per kind (`EGPU_LOG_KEEP` changes it, `0` keeps everything) |

`run.sh` is what you invoke; the rest live in `scripts/`. The numbers are the
position in the pipeline:
`01`–`06` execute in order, `07`–`08` are variants and diagnostics, `09`–`10`
decide what *uses* the card once it is up — who composites, and how to let go
of it again. The numbers are zero-padded so the shell sorts them in execution
order; `ls` and the table above agree. `setup/` has its own numbering, in the
order `setup.sh` runs its steps.

---

## Three ordering constraints

The structure of `run.sh` follows from these, and they must not be mixed up:

1. **the cap comes AFTER step 5** — `remove`+`rescan` destroys and recreates
   the device, so a cap applied earlier is lost
2. **the cap comes BEFORE `nvidia.ko` binds** — otherwise the driver retrains
   the link to Gen4 inside the GSP handshake window and the card falls off the
   bus (instant reset, no kernel output)
3. **GSP only together with the cap** — never GSP without it

That is why `run.sh` inserts `NVreg_EnableGpuFirmware=0` as a safety net for
the duration of the window setup and removes it only once the cap is in place.
Nothing in that phase loads the driver deliberately — `05-load-driver` is called
with `--configure-only` — but `04-window` issues a PCI `remove`+`rescan`, and a
rescan generates add events. An autoload that slipped past the blocks must not
come up with GSP on.

It is also why the driver is loaded exactly **once**, in step 7. It used to be
loaded during the window setup and unloaded again in step 4 to make room for the
cap: a whole cycle for nothing, and a bind with no cap in place.

---

## What not to remove

The blocks in `/etc/modprobe.d` (`blacklist nvidia*`, `install nvidia
/bin/false`) look like leftovers but they enforce constraint 2. Without them
udev, or any by-name loader, can bind the driver before the cap.

`blacklist` and `install` are not interchangeable: `blacklist` only closes the
modalias path, `install /bin/false` also closes loading by name and as a
dependency. Both are needed.

Modules **must** be loaded one at a time (`nvidia` → `nvidia_uvm` →
`nvidia_modeset` → `nvidia_drm modeset=1`), because `--ignore-install` does not
apply to dependencies — a single `modprobe nvidia_drm` would hit `/bin/false`.

One trap worth watching: **no file in `modprobe.d` may set `options nvidia_drm
modeset=0` alphabetically AFTER the one that sets `modeset=1`** — the kernel
takes the last repeated parameter. `01-check.sh` therefore tests the effect of
the concatenation, not file names.

---

## Portability

- Scripts are self-locating. Each one finds `lib/egpu-lib.sh` relative to
  itself, and the library derives the package root from its own location — so
  the package works from any path and under any directory name, with the
  numbered scripts one level down in `scripts/`.
- No absolute path into a home directory and no user name anywhere. Logs are
  chowned to `$SUDO_USER`.
- **Nothing about the topology is hardcoded.** `lib/egpu-lib.sh` derives the
  card, the bridge above it, the CPU root port, the device to remove and the
  rescan bus from sysfs, and passes the root port to the kernel module. It
  works regardless of Thunderbolt port, controller, or bus numbering, and it
  recognises NVIDIA, AMD and Intel display controllers.
- Machine-specific values go through the environment: `GPU`, `BRIDGE`,
  `WIN_BASE`, `WIN_MB`, `REBAR_SIZE`, `CAP_SPEED`.
- **`WIN_BASE` is checked against the live memory map, then searched for.** It
  used to be a written-down `0x4010000000` — a free hole in *this* machine's
  address map, which is a property of one firmware rather than of the card or of
  Thunderbolt. `egpu_find_free_window` now reads `/proc/iomem` and picks a free,
  1 MiB-aligned hole above 4 GB inside one of the host bridge's own apertures —
  the only place `pci_claim_resource()` can attach the window.

  That constant is still *tried first*, and deliberately so: it is the only base
  with a bring-up behind it here, and the failure mode on this platform is an
  instant reset with no kernel output, so "verified in practice" outranks "also
  unoccupied". The search decides only when it does not fit. `04-window.sh`
  reports which of the two you got (`preferred`, `discovered`, `override`, or
  `blind` when the map could not be read — the last one warns).
- **`REBAR_SIZE` has no default — the BAR1 size is read from the card.** It used
  to be a written-down `8` (256 MB), which is simply what this particular Ada
  card powers up with, so the ReBAR write was a no-op dressed as a decision.
  The size now comes from the card's ReBAR control register, and `REBAR_SIZE`
  is a pure override — which is the only way it was ever really used:
  `06-bar-fallback` *shrinks* BAR1 when the window cannot fit it.
- The Resizable BAR capability offset is discovered by walking the extended
  capability list, not hardcoded.
- One run produces one log. `run.sh` opens it and every script in the chain
  adopts it, because a nested `tee` stacks on the outer one rather than
  replacing it.
- **Logs rotate: the newest 10 of each kind are kept**, pruned as a new one is
  opened. Per kind rather than per directory, so a burst of standalone
  `script-*.log` runs cannot evict the `run-*.log` history. Ordered by name,
  which is chronological because the stamp is zero-padded, and unlike mtime
  cannot be perturbed afterwards. `EGPU_LOG_KEEP=0` disables it.
- No reference monitor or captured EDID is needed; any display works.

The package needs no kernel parameters and does not edit the bootloader.

udev rules it *does* carry, and that is worth knowing: `05-load-driver.sh`
writes `/etc/udev/rules.d/71-nvidia.rules` on every run, shadowing the
distribution's copy in `/lib` in order to drop the `RUN+=modprobe` lines that
would load the driver before the cap. The content is Ubuntu-specific
(`ub-device-create`, `nvidia-persistenced`). Anything that was there before is
kept once as `71-nvidia.rules.orig`; `01-check.sh` §5 checks the effect either
way.

---

## When the monitor stays black

A connector can be `connected` with a valid EDID and still show nothing.
Reading EDID and driving a display are different things: driving it is the
compositor's job, and the compositor has to know the output exists.

`run.sh` reports this explicitly as `connected but not driven`. Remedies, in
order of cost:

1. **unplug and replug the monitor cable.** This generates a connector hotplug
   event. If the monitor was already attached when the driver loaded, the
   compositor may have enumerated connectors before the driver finished
   detecting them, and it will not re-probe on its own.
2. **restart the session** - `sudo ./run.sh --restart-ui`, which hands the
   restart to a transient systemd unit so it survives the session it kills.
   Costs every open window.

   `--restart-ui` is a modifier, not a separate action:

   | state | what it does |
   |---|---|
   | card already up | restarts the session only, skips the bring-up |
   | card not up yet | brings the card up first, then restarts the session |

   The first case has to skip the bring-up: while a session is running the
   compositor holds `/dev/dri/card0` open, so `nvidia_drm` cannot be unloaded
   and the pipeline would abort before reaching the restart. The second case
   has to bring the card up first, because restarting a session that still has
   no GPU to find achieves nothing.

On this machine mutter 50.1 on Wayland does pick up a hot-plugged GPU; its log
says `Added device '/dev/dri/card0' (nvidia-drm) using atomic mode setting`.
So a session restart is the fallback, not the first move.

## Vulkan / games via Proton

Once the card is up, Vulkan enumerates it alongside every other GPU in the
machine (integrated GPU, any other discrete GPU). Enumeration order is not
guaranteed to stay stable across reboots or driver updates, and most games do
not let you pick a GPU — they take whichever the loader hands them first. If
that happens to be the wrong one, presentation fails outright: a swapchain
cannot be created on a surface driven by a different GPU, which shows up as a
crash (in Unreal Engine 4/5 titles, typically `CreateSwapChainResult failed`).

To force a game onto the eGPU regardless of enumeration order, add this as a
Steam launch option (or export it before running any other Vulkan app):

```
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/nvidia_icd.json %command%
```

This restricts the Vulkan loader to the NVIDIA ICD alone, so the eGPU is the
only device the game ever sees. Adjust the path if your distribution installs
the ICD file elsewhere (`vulkaninfo --summary` prints the ICD path it used).

Do **not** set this globally in the session environment: with the card
unplugged, every Vulkan application would then have no GPU to enumerate at
all. Keep it scoped to the launch option of the games that need it.

If that alone does not fix presentation, select the card by name instead (below).

### Alternative: pick the card by name

Instead of restricting the loader to one ICD file, you can select the card by its
**name**. That is handy when the ICD path differs between systems, or when two GPUs
share one driver (two NVIDIA cards, say) and `VK_DRIVER_FILES` cannot tell them
apart. The name is the `deviceName` Vulkan reports:

```
vulkaninfo --summary | grep deviceName
# deviceName = NVIDIA GeForce RTX 4080
```

Then, as a Steam launch option (or exported before the app). For DX9/10/11 games
(DXVK):

```
DXVK_FILTER_DEVICE_NAME="RTX 4080" %command%
```

and for DX12 games (vkd3d-proton) add its variable as well:

```
DXVK_FILTER_DEVICE_NAME="RTX 4080" VKD3D_FILTER_DEVICE_NAME="RTX 4080" %command%
```

The value is matched as a **substring** of the device name, so a short, distinctive
part ("RTX 4080") is enough and survives driver-string changes. Both variables are
read by the Proton components, not by the Vulkan loader, so they only affect
Proton/Wine games - a native Vulkan application ignores them (use `VK_DRIVER_FILES`
there). Unlike `VK_DRIVER_FILES`, nothing is hidden from the rest of the system: the other
ICDs stay loaded, and only the filtered game's D3D layer is narrowed to the matching
device. The same caveat applies, though: with the card unplugged nothing matches, so
the game finds no adapter at all and will not start. Keep it in the launch option of
the games that need it, not in the session environment. The two approaches can be
combined.

## Confirmed 2026-08-21

- `nvidia-smi` works, RTX 4080, 16376 MiB
- GSP running — `GSP Firmware Version: 610.43.02`
- **display output from the card's own HDMI port**, 3840x2160, 256-byte EDID
- P8, 22 W at idle; fans at 0 % / 47 °C is zero-RPM mode, not a fault
