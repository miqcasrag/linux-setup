# Linux Setup

A single Bash script to get a fresh **Fedora, Debian or Arch** desktop
install ready: updates, extra repositories, multimedia codecs, video
drivers, desktop tweaks and firewall, from one menu (or one command).

## Requirements

- Fedora 41 or newer (Workstation, Spins or Atomic desktops such as
  Silverblue and Kinoite), Debian 12 or newer, or Arch Linux
- A normal user with `sudo` (do not run it as root)

Ubuntu and its derivatives are not supported.

## Installation

```bash
git clone https://github.com/miqcasrag/linux-setup.git
cd linux-setup
chmod +x linux-setup.sh
./linux-setup.sh
```

Then choose **Full setup** to run everything, or each section on its own.

## Usage

```bash
./linux-setup.sh            # main menu
./linux-setup.sh --all      # full setup, without the menu
./linux-setup.sh --help     # help
```

## Features

### 1. Full setup
- Runs every section in the right order for each distribution.
- Asks before optional steps, and lists anything that failed at the end.

### 2. Update
- System packages: `dnf`, `rpm-ostree`, `apt` or `pacman` (plus AUR
  packages if `yay` or `paru` is installed).
- Flatpak apps, system and user.
- Firmware through `fwupd`, when installed.

### 3. Repositories
- **Fedora** — RPM Fusion (free and nonfree) and OpenH264. Flathub becomes
  the only Flatpak source: apps from Fedora's own Flatpak remote are moved
  to Flathub.
- **Debian** — `contrib`, `non-free` and `non-free-firmware` on the
  official sources only, plus Flathub.
- **Arch** — `multilib`, plus Flathub.

### 4. Codecs
- Full `ffmpeg` and the GStreamer plugins (`libav`, `bad`, `ugly`).
- Optional `libdvdcss` for encrypted DVDs.

### 5. Video drivers
- **Intel** — VA-API drivers for hardware video decoding.
- **AMD** — Mesa with full hardware decoding (H.264 / H.265) and Vulkan.
- **NVIDIA** — asks for the proprietary driver (recommended: best
  performance and gaming support) or the open-source one (nouveau + NVK).
  The proprietary driver is picked from the GPU model:
  - Turing (GTX 16xx, RTX 20xx) and newer: current driver.
  - Maxwell, Pascal and Volta (GTX 9xx, 10xx): legacy 580xx driver
    (from the AUR on Arch).
  - Older GPUs keep the open-source `nouveau` driver.
- Secure Boot: signing key enrolled on Fedora and Debian.
- 32-bit graphics libraries for Steam, Wine and Proton (`i386` on Debian,
  `multilib` on Arch).
- Skipped in virtual machines.

### 6. Desktop
- **Microsoft fonts** — Arial, Times New Roman, Verdana and more, plus
  Carlito and Caladea (Calibri and Cambria compatible).
- **GNOME Tweaks**
- **Extension Manager** (from Flathub)
- **Dark theme** — dark mode for every GTK app (`adw-gtk3-dark`),
  Flatpak apps included.
- **Window buttons** — minimize and maximize next to close, on the right
  or on the left.

The GNOME options appear only on GNOME.

### 7. System
What Fedora ships ready and Debian or Arch may not. Each step checks first
and changes nothing if it is already working.
- **zram** — compressed swap in RAM (up to 8 GB, like Fedora).
- **SSD TRIM** — weekly `fstrim.timer`.
- **Bluetooth** — `bluez` and its service (only if there is an adapter).
- **Printing** — CUPS, with network printers found automatically.
- **Power profiles** — Power Saver / Balanced / Performance from the
  desktop (`tuned-ppd` on Fedora, `power-profiles-daemon` on Debian and
  Arch; skipped if TLP is installed).

### 8. Firewall
- **Fedora** — keeps `firewalld` with Fedora's default zone and makes
  sure it is running.
- **Debian and Arch** — `ufw`: all incoming connections blocked, outgoing
  allowed. SSH (when the server is running, on its configured port) and
  KDE Connect or GSConnect (when installed) stay reachable.

## Notes

- On Fedora Atomic desktops the changes are applied after a reboot; run
  the script again after rebooting if it asks you to.
- Files the script edits are backed up to `/var/backups/linux-setup/`.
- The script asks for your `sudo` password only when an action needs it.

## Disclaimer

This script was written with the help of an AI assistant. Review it
before running it on your system and use it at your own risk.
