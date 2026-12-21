#!/usr/bin/env bash
# =============================================================================
#  linux-setup.sh — post-install setup for Fedora, Debian and Arch Linux
#  - System update (dnf / rpm-ostree / apt / pacman, Flatpak, firmware)
#  - Repositories:
#      Fedora: RPM Fusion (free + nonfree), OpenH264, Flathub only
#      Debian: contrib, non-free, non-free-firmware, Flathub
#              (+ i386 architecture for 32-bit graphics libraries, in Video drivers)
#      Arch:   multilib, Flathub
#  - Multimedia codecs (full ffmpeg, GStreamer)
#  - Video drivers / hardware acceleration (Intel, AMD, NVIDIA)
#  - Desktop: Microsoft core fonts, GNOME Tweaks, Extension Manager, dark theme,
#    minimize/maximize buttons
#  - System: zram, SSD TRIM, Bluetooth, printing (CUPS), power profiles
#  - Firewall: firewalld (Fedora) or ufw blocking all incoming (Debian, Arch)
#  Requires Fedora 41+, Debian 12+ or Arch Linux.
#
#  Usage:  ./linux-setup.sh          interactive menu
#          ./linux-setup.sh --all    run every step without the menu
#          ./linux-setup.sh --help   this help
#  Run as your normal user; sudo is requested when a step needs it.
# =============================================================================
set -uo pipefail

# ---------- colors / output --------------------------------------------------
if [[ -t 1 ]]; then
    RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BLUE=$'\e[34m'
    BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; BOLD=""; DIM=""; RESET=""
fi

info()  { echo "${BLUE}==>${RESET} ${BOLD}$*${RESET}"; }
ok()    { echo "${GREEN}  ✓${RESET} $*"; }
warn()  { echo "${YELLOW}  !${RESET} $*"; }
err()   { echo "${RED}  ✗${RESET} $*" >&2; }
pause() { read -rp "${DIM}Press Enter to continue...${RESET}" _; }

confirm() {   # confirm "Question" [default y|n]
    local def="${2:-y}" ans prompt="[Y/n]"
    [[ $def == n ]] && prompt="[y/N]"
    [[ ${AUTO:-0} -eq 1 ]] && { [[ $def == y ]]; return; }
    read -rp "$1 $prompt " ans
    ans="${ans:-$def}"
    [[ ${ans,,} == y* ]]
}

# ---------- globals ----------------------------------------------------------
DISTRO=""          # fedora | debian | arch
DISTRO_NAME=""     # Fedora | Debian | Arch
FEDORA_VER=""
ATOMIC=0
REBOOT_NEEDED=0
AUTO=0
SUDO_KEEPALIVE_PID=""
RF_URL="https://mirrors.rpmfusion.org"
FLATHUB_URL="https://dl.flathub.org/repo/flathub.flatpakrepo"

FAILED=()
fail() { err "$*"; FAILED+=("$*"); }

# ---------- checks -----------------------------------------------------------
check_system() {
    if [[ $EUID -eq 0 ]]; then
        err "Run this script as your normal user, not as root (sudo is used when needed)."
        exit 1
    fi
    # shellcheck disable=SC1091
    source /etc/os-release 2>/dev/null || { err "Cannot read /etc/os-release."; exit 1; }
    local like=" ${ID_LIKE:-} "

    if [[ ${ID:-} == ubuntu || $like == *" ubuntu "* ]]; then
        err "Ubuntu and its derivatives are not supported (Fedora, Debian and Arch only)."
        exit 1
    elif [[ ${ID:-} == fedora ]]; then
        DISTRO=fedora; DISTRO_NAME=Fedora
        FEDORA_VER="$(rpm -E %fedora)"
        if [[ -e /run/ostree-booted ]]; then
            ATOMIC=1
            command -v rpm-ostree &>/dev/null || { err "rpm-ostree not found."; exit 1; }
        elif ! dnf --version 2>/dev/null | grep -qi dnf5; then
            err "dnf5 is required (Fedora 41 or newer)."
            exit 1
        fi
    elif [[ ${ID:-} == debian ]]; then
        DISTRO=debian; DISTRO_NAME=Debian
        # testing/sid have no VERSION_ID: treat them as new enough
        if [[ -n ${VERSION_ID:-} ]] && (( ${VERSION_ID%%.*} < 12 )); then
            err "Debian 12 (bookworm) or newer is required."
            exit 1
        fi
    elif [[ ${ID:-} == arch || $like == *" arch "* ]]; then
        if [[ ${ID:-} == manjaro ]]; then
            err "Manjaro has its own driver tools (mhwd); it is not supported."
            exit 1
        fi
        DISTRO=arch; DISTRO_NAME=Arch
        if [[ ${ID:-} != arch ]]; then
            warn "Arch-based system (${NAME:-$ID}): made for Arch Linux, check each step."
        fi
    else
        err "Unsupported system: ${PRETTY_NAME:-${ID:-unknown}} (Fedora, Debian and Arch only)."
        exit 1
    fi
}

sudo_start() {
    if ! command -v sudo &>/dev/null; then
        err "sudo is not installed. As root, run:  apt install sudo && usermod -aG sudo $USER"
        err "then log out and back in."
        exit 1
    fi
    info "Administrator privileges are needed."
    if ! sudo -v; then
        err "sudo authentication failed."
        [[ $DISTRO == debian ]] && err "If your user is not in the sudo group, as root run:  usermod -aG sudo $USER"
        exit 1
    fi
    ( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
    SUDO_KEEPALIVE_PID=$!
}

cleanup() { [[ -n $SUDO_KEEPALIVE_PID ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null; }
trap cleanup EXIT

# Tools the script itself needs (minimal Debian/Arch installs may lack them)
ensure_tools() {
    local -a need=()
    command -v lspci &>/dev/null || need+=(pciutils)
    command -v curl  &>/dev/null || need+=(curl)
    [[ ${#need[@]} -eq 0 ]] && return 0
    [[ $ATOMIC -eq 1 ]] && return 0   # both ship with Fedora Atomic
    info "Installing tools needed by the script: ${need[*]}"
    pkg_install "${need[@]}" >/dev/null
}

# ---------- package-manager abstraction --------------------------------------
# noninteractive + keep local config files: apt never stops at a dpkg prompt
apt_get() {
    sudo DEBIAN_FRONTEND=noninteractive apt-get -y \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

is_installed() {
    case $DISTRO in
        fedora) rpm -q "$1" &>/dev/null ;;   # on Atomic: booted deployment
        debian) dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed' ;;
        arch)   pacman -Q "$1" &>/dev/null ;;
    esac
}

pkg_available() {
    case $DISTRO in
        fedora) dnf -q repoquery --available "$1" 2>/dev/null | grep -q . ;;
        debian) [[ -n $(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ && $2 != "(none)"') ]] ;;
        arch)   pacman -Si "$1" &>/dev/null ;;
    esac
}

# Debian: refresh the package lists once per run before installing.
# Arch: never install after only syncing the database (partial upgrade, which
# Arch does not support): the first install of a run does a full -Syu.
PKG_SYNCED=0
pkg_sync_once() {
    [[ $PKG_SYNCED -eq 1 ]] && return 0
    case $DISTRO in
        debian) apt_get update >/dev/null || return 1 ;;
        arch)   info "Synchronizing and upgrading packages (Arch needs a full upgrade before installing)"
                sudo pacman -Syu --noconfirm || return 1 ;;
    esac
    PKG_SYNCED=1
}

pkg_install() {
    [[ $DISTRO != fedora ]] && { pkg_sync_once || return 1; }
    case $DISTRO in
        fedora)
            if [[ $ATOMIC -eq 1 && $ATOMIC_BATCH -eq 1 ]]; then
                queue_add BATCH_INSTALL "$@"; REBOOT_NEEDED=1
            elif [[ $ATOMIC -eq 1 ]]; then
                sudo rpm-ostree install --idempotent --allow-inactive "$@" && REBOOT_NEEDED=1
            else
                sudo dnf install -y --skip-unavailable "$@"
            fi ;;
        debian) apt_get install "$@" ;;
        arch)   sudo pacman -S --needed --noconfirm "$@" ;;
    esac
}

# Install only the packages the repositories actually have (apt and pacman
# abort the whole transaction on an unknown name).
pkg_install_some() {
    local -a ok_pkgs=() p
    if [[ $DISTRO == fedora ]]; then pkg_install "$@"; return; fi
    pkg_sync_once || return 1
    for p in "$@"; do pkg_available "$p" && ok_pkgs+=("$p"); done
    [[ ${#ok_pkgs[@]} -eq 0 ]] && return 1
    pkg_install "${ok_pkgs[@]}"
}

# ---------- GPU detection ----------------------------------------------------
# GPUs are matched by PCI vendor ID (text matching is unreliable: "Corporation"
# and "compatible" both contain "ati").
# lspci runs once per run (gpu_scan at start-up); the result is reused by every
# check. Before the scan (or inside a subshell) it is simply computed.
GPU_LIST=""
GPU_SCANNED=0
gpu_scan()  {
    GPU_LIST="$(lspci -nn 2>/dev/null | grep -Ei 'vga compatible|3d controller|display controller')"
    GPU_SCANNED=1
}
gpu_list()  {
    [[ $GPU_SCANNED -eq 1 ]] || gpu_scan
    [[ -n $GPU_LIST ]] && printf '%s\n' "$GPU_LIST"
}
has_intel() { gpu_list | grep -q '\[8086:'; }
has_amd()   { gpu_list | grep -q '\[1002:'; }
has_nvidia(){ gpu_list | grep -q '\[10de:'; }

# NVIDIA generation from the chip code lspci shows (e.g. "GP106 [GeForce GTX 1060]")
#   legacy    → Maxwell / Pascal / Volta (GM, GP, GV)
#   kepler    → GK (no longer supported by packaged drivers)
#   blackwell → GB (RTX 50xx)
#   current   → Turing, Ampere, Ada (TU, GA, AD)
nvidia_gen() {
    local line; line="$(gpu_list | grep '\[10de:' | head -n1)"
    if   grep -qE '\bG(M|P|V)[0-9]{3}' <<<"$line"; then echo legacy
    elif grep -qE '\bGK[0-9]{3}'       <<<"$line"; then echo kepler
    elif grep -qE '\bGB[0-9]{3}'       <<<"$line"; then echo blackwell
    else echo current; fi
}

detect_gpus() {
    local g=()
    has_intel  && g+=("Intel")
    has_amd    && g+=("AMD")
    has_nvidia && g+=("NVIDIA")
    [[ ${#g[@]} -eq 0 ]] && g+=("unknown")
    echo "${g[*]}"
}

in_vm() {
    local virt; virt="$(systemd-detect-virt 2>/dev/null || true)"
    [[ -n $virt && $virt != none ]]
}

secureboot_on() { command -v mokutil &>/dev/null && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; }

# enroll_mok key.der — ask the firmware to trust a module-signing key
enroll_mok() {
    local key=$1
    if mokutil --test-key "$key" 2>/dev/null | grep -qi 'already enrolled'; then
        ok "Signing key already enrolled"
        return 0
    fi
    echo
    warn "Choose a one-time password now. After rebooting, the blue MOK screen will ask for it:"
    warn "Enroll MOK → Continue → Yes → type the password → Reboot."
    sudo mokutil --import "$key"
}

# ---------- NVIDIA: proprietary or open-source driver ------------------------
# Asks which driver to use and marks the recommended one for this GPU.
#   Proprietary: best performance and full gaming support (CUDA, DLSS, NVENC).
#   Open source: nouveau + NVK (Mesa's Vulkan driver), nothing extra from
#   NVIDIA; fine on recent GPUs for desktop use, slower in games.
# Result in NV_CHOICE: proprietary | open | skip
NV_CHOICE=""

nvidia_in_use() {   # which kernel driver drives the card right now
    if   lsmod 2>/dev/null | grep -q '^nvidia '; then echo proprietary
    elif lsmod 2>/dev/null | grep -q '^nouveau '; then echo open
    else echo none; fi
}

nvidia_choose() {
    local gen name supported=1 why="" def c
    gen="$(nvidia_gen)"
    name="$(gpu_list | grep '\[10de:' | head -n1 | sed -E 's/^.*\[([^]]+)\] \[10de:.*$/\1/')"
    case $gen in
        kepler) supported=0; why="Kepler GPUs (GTX 6xx/7xx) no longer get a packaged proprietary driver" ;;
        blackwell)
            if [[ $DISTRO == debian ]]; then
                supported=0; why="Debian's repositories have no proprietary driver for RTX 50xx yet"
            fi ;;
    esac

    echo
    info "NVIDIA GPU: ${name:-unknown}"
    case "$(nvidia_in_use)" in
        proprietary) echo "    Currently using: proprietary driver" ;;
        open)        echo "    Currently using: open-source driver (nouveau)" ;;
    esac
    if [[ $supported -eq 1 ]]; then
        def=1
        echo "  1) Proprietary driver    Best performance, full gaming support (Recommended)"
        echo "  2) Open-source driver    nouveau + NVK Vulkan; good for desktop, slower in games"
    else
        def=2
        warn "$why."
        echo "  2) Open-source driver    nouveau + NVK Vulkan (Recommended: the only option)"
    fi
    echo "  0) Skip"
    if [[ $AUTO -eq 1 ]]; then c=$def; else read -rp "Choice [$def]: " c; c="${c:-$def}"; fi
    case $c in
        1) if [[ $supported -eq 1 ]]; then NV_CHOICE=proprietary; else NV_CHOICE=open; fi ;;
        2) NV_CHOICE=open ;;
        *) NV_CHOICE=skip ;;
    esac
}

# Open-source NVIDIA: nouveau is in the kernel; add Mesa's Vulkan driver (NVK)
nvidia_open_driver() {
    info "NVIDIA: open-source driver (nouveau + NVK)"
    local -a p
    case $DISTRO in
        fedora) p=(mesa-vulkan-drivers) ;;
        debian) p=(mesa-vulkan-drivers) ;;
        arch)   p=(vulkan-nouveau); multilib_on && p+=(lib32-vulkan-nouveau) ;;
    esac
    if [[ $DISTRO == fedora && $ATOMIC -eq 1 ]]; then
        ok "Mesa (nouveau + NVK) is part of the system image"
    else
        pkg_install_some "${p[@]}" >/dev/null || { fail "NVK Vulkan driver"; return 1; }
        ok "Open-source driver ready (nouveau + NVK)"
    fi
    if [[ $(nvidia_in_use) == proprietary ]]; then
        warn "The proprietary driver is still installed and in use."
        warn "To switch, uninstall it with your package manager and reboot."
    fi
}

# Shared step for the three distributions: ask, then run the right installer
nvidia_step() {   # nvidia_step <distro-proprietary-function>
    nvidia_choose
    case $NV_CHOICE in
        proprietary) "$1" ;;
        open)        nvidia_open_driver ;;
        *)           warn "NVIDIA driver skipped" ;;
    esac
}

# =============================================================================
#  FEDORA
# =============================================================================
# Repo files: /etc/yum.repos.d up to Fedora 44; Fedora 45 packages them in
# /usr/share/dnf5/repos.d (RPM Fusion's release package included).
REPO_DIRS=(/etc/yum.repos.d /usr/share/dnf5/repos.d /etc/distro.repos.d)
repo_file() {   # repo_file name.repo → path of the first match
    local d
    for d in "${REPO_DIRS[@]}"; do [[ -f $d/$1 ]] && { echo "$d/$1"; return 0; }; done
    return 1
}
rpmfusion_on() { repo_file rpmfusion-free.repo >/dev/null && repo_file rpmfusion-nonfree.repo >/dev/null; }
ffmpeg_full()  { is_installed ffmpeg && ! is_installed ffmpeg-free; }

# Cisco OpenH264 repository (H.264 for Firefox and GStreamer).
# Already enabled on recent installs; otherwise: dnf config-manager on dnf
# systems, or the editable repo file in /etc on Atomic.
openh264_on() {
    local f; f="$(repo_file fedora-cisco-openh264.repo)" || return 1
    awk '/^\[fedora-cisco-openh264\]/{s=1; next} /^\[/{s=0} s && /^enabled *= *1/{e=1} END{exit !e}' "$f" \
        || grep -qs '^enabled *= *1' /etc/dnf/repos.override.d/*.repo
}

fedora_openh264() {
    info "Enabling Cisco OpenH264 repository"
    if openh264_on; then ok "OpenH264 repo already enabled"; return 0; fi
    local f; f="$(repo_file fedora-cisco-openh264.repo)" || { warn "OpenH264 repo not found"; return 0; }
    if [[ $ATOMIC -eq 0 ]]; then
        is_installed dnf5-plugins || sudo dnf install -y dnf5-plugins >/dev/null
        if sudo dnf config-manager setopt fedora-cisco-openh264.enabled=1 >/dev/null; then
            ok "OpenH264 repo enabled"
        else
            warn "Could not enable the OpenH264 repo"
        fi
    elif [[ $f == /etc/* ]]; then
        sudo sed -i '/^\[fedora-cisco-openh264\]/,/^\[/ s/^enabled *=.*/enabled=1/' "$f" \
            && ok "OpenH264 repo enabled"
    else
        warn "OpenH264 repo is disabled in the system image; it cannot be changed here."
    fi
}

# On Atomic every change goes to a new deployment, applied on the next reboot.
# rpm-ostree commands stack on the pending deployment, so they can be chained.
pending_deployment() {   # true if a newer deployment waits for a reboot
    # the first entry under "Deployments:" is the newest; ● marks the booted one
    [[ $ATOMIC -eq 1 ]] && ! rpm-ostree status 2>/dev/null \
        | sed -n '/^Deployments:/{n;p;q}' | grep -q '●'
}

newest_deployment() {   # text block of the newest deployment (pending or booted)
    rpm-ostree status 2>/dev/null | awk '/^Deployments:/{f=1; next} f && /^$/{exit} f'
}

# Full setup on Atomic: every rpm-ostree change builds a whole new deployment
# (30-90 s each). While ATOMIC_BATCH=1, packages to layer, base packages to
# remove and kernel arguments are queued, then applied together by
# atomic_flush. Menu actions run alone and apply their change right away.
ATOMIC_BATCH=0
BATCH_INSTALL=()
BATCH_REMOVE=()
BATCH_KARGS=()

queue_add() {   # queue_add <array-name> items... (no duplicates)
    local -n q=$1; shift
    local x
    for x in "$@"; do [[ " ${q[*]} " == *" $x "* ]] || q+=("$x"); done
}

layered() {     # wording for messages about layered packages
    if [[ $ATOMIC_BATCH -eq 1 ]]; then echo "queued, applied at the end"; else echo "active after reboot"; fi
}

atomic_flush() {
    [[ ${#BATCH_INSTALL[@]} -eq 0 && ${#BATCH_REMOVE[@]} -eq 0 && ${#BATCH_KARGS[@]} -eq 0 ]] && return 0
    info "Applying the queued changes in a single rpm-ostree transaction"
    [[ ${#BATCH_REMOVE[@]}  -gt 0 ]] && echo "    remove from base: ${BATCH_REMOVE[*]}"
    [[ ${#BATCH_INSTALL[@]} -gt 0 ]] && echo "    layer:            ${BATCH_INSTALL[*]}"
    local applied=1 p
    local -a args=()
    if [[ ${#BATCH_REMOVE[@]} -gt 0 ]]; then
        for p in "${BATCH_INSTALL[@]}"; do is_installed "$p" || args+=(--install "$p"); done
        sudo rpm-ostree override remove "${BATCH_REMOVE[@]}" "${args[@]}" || applied=0
    elif [[ ${#BATCH_INSTALL[@]} -gt 0 ]]; then
        sudo rpm-ostree install --idempotent --allow-inactive "${BATCH_INSTALL[@]}" || applied=0
    fi
    if [[ $applied -eq 1 ]]; then
        ok "Packages layered (active after reboot)"
    else
        fail "Layered packages (run Codecs, Video drivers and Desktop from the menu to retry)"
    fi
    if [[ ${#BATCH_KARGS[@]} -gt 0 ]]; then
        sudo rpm-ostree kargs "${BATCH_KARGS[@]}" && ok "Kernel arguments set"
    fi
    BATCH_INSTALL=(); BATCH_REMOVE=(); BATCH_KARGS=()
    REBOOT_NEEDED=1
}

# Layer packages and try to make them usable without a reboot.
# --apply-live is refused when the pending deployment changes the base image
# (e.g. after rpm-ostree upgrade); then the packages are layered normally.
# Returns 0 if usable now, 2 if a reboot is needed first, 1 on error.
atomic_layer_live() {
    if sudo rpm-ostree install --apply-live --idempotent "$@" 2>/dev/null; then
        REBOOT_NEEDED=1; return 0
    fi
    warn "Live apply not possible (an update is pending); layering for next boot."
    sudo rpm-ostree install --idempotent "$@" || return 1
    REBOOT_NEEDED=1; return 2
}

# pkg_replace "old1 old2..." "new1 new2..." — replace Fedora base packages
pkg_replace() {
    local -a old new present=() args=()
    read -ra old <<<"$1"; read -ra new <<<"$2"
    local p
    for p in "${old[@]}"; do is_installed "$p" && present+=("$p"); done

    if [[ $ATOMIC -eq 1 ]]; then
        if [[ ${#present[@]} -eq 0 ]]; then
            pkg_install "${new[@]}"; return
        fi
        if [[ $ATOMIC_BATCH -eq 1 ]]; then
            queue_add BATCH_REMOVE "${present[@]}"
            for p in "${new[@]}"; do is_installed "$p" || queue_add BATCH_INSTALL "$p"; done
            REBOOT_NEEDED=1; return 0
        fi
        for p in "${new[@]}"; do is_installed "$p" || args+=(--install "$p"); done
        if sudo rpm-ostree override remove "${present[@]}" "${args[@]}"; then
            REBOOT_NEEDED=1
        else
            warn "If the change is already pending, reboot and run the script again."
            return 1
        fi
    else
        if [[ ${#present[@]} -eq 1 && ${#new[@]} -eq 1 ]]; then
            sudo dnf swap -y "${present[0]}" "${new[0]}" --allowerasing
        else
            sudo dnf install -y --allowerasing "${new[@]}"
        fi
    fi
}

fedora_tune_dnf() {
    local conf=/etc/dnf/dnf.conf
    if ! grep -q '^max_parallel_downloads' "$conf" 2>/dev/null; then
        info "Setting dnf to 10 parallel downloads"
        if grep -q '^\[main\]' "$conf" 2>/dev/null; then
            sudo sed -i '/^\[main\]/a max_parallel_downloads=10' "$conf"
        else
            printf '[main]\nmax_parallel_downloads=10\n' | sudo tee -a "$conf" >/dev/null
        fi
        ok "dnf tuned"
    fi
}

fedora_update() {
    if [[ $ATOMIC -eq 1 ]]; then
        info "Updating the system image (rpm-ostree)"
        sudo rpm-ostree upgrade || { err "rpm-ostree upgrade failed"; return 1; }
        ok "New deployment ready (applied on reboot)"
    else
        fedora_tune_dnf
        info "Updating system packages"
        sudo dnf upgrade -y --refresh || { err "dnf upgrade failed"; return 1; }
        ok "Packages updated"
    fi
    REBOOT_NEEDED=1
}

fedora_rpmfusion_atomic() {
    # Step 1: layer the release RPMs from URL, applied live so the repo files
    #         are usable right away.
    if ! rpmfusion_on; then
        atomic_layer_live \
            "$RF_URL/free/fedora/rpmfusion-free-release-${FEDORA_VER}.noarch.rpm" \
            "$RF_URL/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VER}.noarch.rpm"
        [[ $? -eq 1 ]] && { fail "Could not layer RPM Fusion"; return 1; }
    fi
    if ! rpmfusion_on; then
        warn "RPM Fusion is layered but not active yet. Reboot and run the script again."
        return 1
    fi
    # Step 2: replace the URL-pinned RPMs with repo-tracked ones, so they
    #         update themselves and survive major upgrades. Only the newest
    #         deployment counts (the booted one may still show the old state).
    if newest_deployment | grep -E 'LocalPackages:' | grep -q 'rpmfusion-'; then
        info "Switching RPM Fusion release packages to self-updating ones"
        sudo rpm-ostree update \
            --uninstall rpmfusion-free-release --uninstall rpmfusion-nonfree-release \
            --install rpmfusion-free-release --install rpmfusion-nonfree-release \
            && REBOOT_NEEDED=1
    fi
}

fedora_rpmfusion() {
    info "Enabling RPM Fusion (free + nonfree) for Fedora $FEDORA_VER"
    if [[ $ATOMIC -eq 1 ]]; then
        fedora_rpmfusion_atomic || return 1
        ok "RPM Fusion enabled"
    else
        if rpmfusion_on; then
            ok "RPM Fusion already enabled"
        else
            sudo dnf install -y \
                "$RF_URL/free/fedora/rpmfusion-free-release-${FEDORA_VER}.noarch.rpm" \
                "$RF_URL/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VER}.noarch.rpm" \
                || { fail "Could not install RPM Fusion"; return 1; }
            ok "RPM Fusion enabled"
        fi
        info "Installing RPM Fusion AppStream data (apps visible in GNOME Software / Discover)"
        sudo dnf install -y rpmfusion-free-appstream-data rpmfusion-nonfree-appstream-data \
            && ok "AppStream data installed"
    fi

    fedora_openh264
}

# Move every Flatpak installed from Fedora's own remotes to Flathub, then
# delete those remotes so Flathub is the only source.
fedora_remove_flatpak_remotes() {
    local scope remote app
    local -a run apps missing
    for scope in --system --user; do
        run=(flatpak); [[ $scope == --system ]] && run=(sudo flatpak)
        for remote in fedora fedora-testing; do
            flatpak remotes "$scope" --columns=name 2>/dev/null | grep -qx "$remote" || continue
            info "Migrating Flatpaks from '$remote' (${scope#--}) to Flathub"
            # the replacement apps must come from Flathub in the same installation
            "${run[@]}" remote-add "$scope" --if-not-exists flathub "$FLATHUB_URL"
            "${run[@]}" remote-modify "$scope" --no-filter --enable flathub

            mapfile -t apps < <(flatpak list "$scope" --app --columns=application,origin 2>/dev/null \
                                | awk -v r="$remote" '$2==r {print $1}')
            missing=()
            for app in "${apps[@]}"; do
                if flatpak remote-info "$scope" flathub "$app" &>/dev/null; then
                    # --reinstall changes the origin; app data in ~/.var/app is kept
                    "${run[@]}" install "$scope" -y --noninteractive --reinstall flathub "$app" \
                        && ok "$app → Flathub"
                else
                    missing+=("$app")
                fi
            done

            if [[ ${#missing[@]} -gt 0 ]]; then
                warn "Not available on Flathub: ${missing[*]}"
                if ! confirm "Uninstall them and remove '$remote' anyway?" n; then
                    warn "'$remote' kept"; continue
                fi
                "${run[@]}" uninstall "$scope" -y --noninteractive "${missing[@]}"
            fi

            "${run[@]}" uninstall "$scope" -y --noninteractive --unused >/dev/null 2>&1
            "${run[@]}" remote-delete "$scope" --force "$remote" && ok "Remote '$remote' removed"
        done
    done
}

fedora_codecs_atomic() {
    # Every *-free ffmpeg library in the base image conflicts with RPM Fusion's
    # ffmpeg; the list changes between releases, so build it from what's installed.
    local -a free_pkgs
    mapfile -t free_pkgs < <(rpm -qa --qf '%{NAME}\n' \
        | grep -Ex '(ffmpeg|libav[a-z]+|libpostproc|libsw[a-z]+|fdk-aac)-free' | sort -u)
    is_installed noopenh264 && free_pkgs+=(noopenh264)

    local -a extra=(ffmpeg openh264 mozilla-openh264 gstreamer1-plugin-openh264
                    gstreamer1-plugin-libav gstreamer1-plugins-bad-freeworld
                    gstreamer1-plugins-ugly)

    info "Replacing base ffmpeg-free libraries with RPM Fusion's ffmpeg"
    if [[ ${#free_pkgs[@]} -gt 0 ]]; then
        echo "    removing from base: ${free_pkgs[*]}"
        pkg_replace "${free_pkgs[*]}" "${extra[*]}" || return 1
    else
        pkg_install "${extra[@]}" || return 1
    fi
    ok "Codecs layered ($(layered))"
}

fedora_codecs_dnf() {
    info "Switching to RPM Fusion's full ffmpeg"
    if is_installed ffmpeg-free; then
        sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing && ok "ffmpeg-free → ffmpeg"
    elif is_installed ffmpeg; then
        ok "Full ffmpeg already installed"
    else
        sudo dnf install -y ffmpeg --allowerasing && ok "ffmpeg installed"
    fi

    info "Installing GStreamer multimedia group"
    local opts=(--setopt=install_weak_deps=False --exclude=PackageKit-gstreamer-plugin --allowerasing)
    sudo dnf group install -y multimedia "${opts[@]}" \
        || sudo dnf group upgrade -y multimedia "${opts[@]}"
    sudo dnf group install -y sound-and-video --allowerasing \
        || sudo dnf group upgrade -y sound-and-video --allowerasing
    ok "Multimedia groups installed"

    info "Installing extra codecs (OpenH264, GStreamer freeworld plugins)"
    sudo dnf install -y --skip-unavailable --allowerasing \
        openh264 gstreamer1-plugin-openh264 mozilla-openh264 \
        gstreamer1-plugins-bad-freeworld gstreamer1-plugins-ugly gstreamer1-plugin-libav \
        lame lame-libs \
        && ok "Extra codecs installed"
}

fedora_codecs() {
    rpmfusion_on || { warn "RPM Fusion is not enabled; enabling it first."; fedora_rpmfusion || return 1; }
    if [[ $ATOMIC -eq 1 ]]; then fedora_codecs_atomic; else fedora_codecs_dnf; fi

    if confirm "Install libdvdcss (play encrypted DVDs, RPM Fusion tainted repo)?" n; then
        if [[ $ATOMIC -eq 1 ]]; then
            atomic_layer_live rpmfusion-free-release-tainted
            case $? in
                0) pkg_install libdvdcss && ok "libdvdcss layered" ;;
                2) warn "Tainted repo active after reboot; run Codecs again to add libdvdcss." ;;
                *) fail "Could not enable the RPM Fusion tainted repo" ;;
            esac
        else
            sudo dnf install -y rpmfusion-free-release-tainted && sudo dnf install -y libdvdcss \
                && ok "libdvdcss installed"
        fi
    fi
}

fedora_driver_intel() {
    info "Intel: VA-API hardware acceleration"
    pkg_replace "libva-intel-media-driver" "intel-media-driver" || return 1
    [[ $ATOMIC -eq 0 ]] && sudo dnf install -y --skip-unavailable libva-intel-driver   # pre-Broadwell iGPUs
    ok "Intel media driver installed"
}

fedora_driver_amd() {
    info "AMD: Mesa freeworld (H.264/H.265/VC-1 VA-API)"
    if (( FEDORA_VER >= 44 )); then
        # F44+: VA-API lives in mesa-dri-drivers; freeworld installs alongside (no swap)
        pkg_install mesa-va-drivers-freeworld || return 1
        [[ $ATOMIC -eq 0 ]] && is_installed mesa-dri-drivers.i686 && \
            sudo dnf install -y mesa-va-drivers-freeworld.i686
    else
        pkg_replace "mesa-va-drivers" "mesa-va-drivers-freeworld" || return 1
        is_installed mesa-vdpau-drivers && \
            pkg_replace "mesa-vdpau-drivers" "mesa-vdpau-drivers-freeworld"
        [[ $ATOMIC -eq 0 ]] && is_installed mesa-va-drivers.i686 && \
            sudo dnf swap -y mesa-va-drivers.i686 mesa-va-drivers-freeworld.i686 --allowerasing
    fi
    ok "AMD freeworld drivers installed"
}

fedora_nvidia_secureboot() {
    is_installed mokutil || sudo dnf install -y mokutil
    secureboot_on || return 0
    warn "Secure Boot is enabled: the NVIDIA module must be signed."
    sudo dnf install -y akmods kmodtool openssl
    [[ -f /etc/pki/akmods/certs/public_key.der ]] || sudo kmodgenca -a
    enroll_mok /etc/pki/akmods/certs/public_key.der
}

fedora_driver_nvidia() {
    info "NVIDIA: proprietary driver (akmod)"
    local pkg cuda
    # driver series from the GPU generation (NVIDIA 590+ dropped Maxwell/Pascal/Volta)
    case "$(nvidia_gen)" in
        legacy) pkg=akmod-nvidia-580xx; cuda=xorg-x11-drv-nvidia-580xx-cuda
                echo "    Maxwell/Pascal/Volta GPU → legacy 580xx driver." ;;
        kepler) warn "Kepler GPU (GTX 6xx/7xx): not supported by current RPM Fusion drivers."
                return 0 ;;
        *)      pkg=akmod-nvidia; cuda=xorg-x11-drv-nvidia-cuda
                echo "    Current driver series." ;;
    esac

    if [[ $ATOMIC -eq 1 ]]; then
        if secureboot_on; then
            warn "Secure Boot is enabled. On Atomic desktops the akmod signing key has to be"
            warn "baked into the image (see the RPM Fusion Secure Boot / OSTree howtos)."
            warn "Without it the NVIDIA module will not load while Secure Boot is on."
            confirm "Continue anyway?" n || return 0
        fi
        pkg_install "$pkg" "$cuda" libva-nvidia-driver || { fail "NVIDIA layering failed"; return 1; }
        local -a kargs=(--append-if-missing=rd.driver.blacklist=nouveau
                        --append-if-missing=modprobe.blacklist=nouveau
                        --append-if-missing=nvidia-drm.modeset=1)
        info "Blacklisting nouveau (kernel arguments)"
        if [[ $ATOMIC_BATCH -eq 1 ]]; then
            queue_add BATCH_KARGS "${kargs[@]}"
        else
            sudo rpm-ostree kargs "${kargs[@]}" && ok "Kernel arguments set"
        fi
        ok "NVIDIA driver layered ($(layered))"
    else
        fedora_nvidia_secureboot
        sudo dnf install -y "$pkg" "$cuda" libva-nvidia-driver \
            || { fail "NVIDIA driver installation failed"; return 1; }
        info "Building the kernel module (may take a few minutes)"
        sudo akmods --force &>/dev/null
        local _
        for _ in {1..30}; do
            modinfo -F version nvidia &>/dev/null && break
            sleep 10
        done
        if modinfo -F version nvidia &>/dev/null; then
            ok "NVIDIA module built (version $(modinfo -F version nvidia))"
        else
            warn "Module not ready yet; it will finish in the background. Wait a few minutes before rebooting."
        fi
    fi
    REBOOT_NEEDED=1
}

fedora_drivers() {
    rpmfusion_on || { warn "RPM Fusion is not enabled; enabling it first."; fedora_rpmfusion || return 1; }
    pkg_install libva-utils >/dev/null
    if has_intel; then fedora_driver_intel || fail "Intel media driver"; fi
    if has_amd;   then fedora_driver_amd   || fail "AMD freeworld drivers"; fi
    if has_nvidia; then nvidia_step fedora_driver_nvidia; fi
}

# =============================================================================
#  DEBIAN
# =============================================================================
DEB_COMPONENTS=(contrib non-free non-free-firmware)
# Official Debian archives: any *.debian.org host, or a mirror whose path is
# exactly /debian or /debian-security (third-party repos such as
# download.docker.com/linux/debian are left alone).
DEB_OFFICIAL='debian\.org|://[^/[:space:]]+/debian(-security)?/?([[:space:]]|$)'

debian_nonfree_on() {
    local pol; pol="$(apt-cache policy 2>/dev/null)"
    grep -q 'o=Debian,.*c=contrib,'  <<<"$pol" && grep -q 'o=Debian,.*c=non-free,' <<<"$pol"
}

debian_update() {
    info "Updating system packages"
    apt_get update >/dev/null || { err "apt update failed"; return 1; }
    PKG_SYNCED=1
    apt_get full-upgrade || { err "apt full-upgrade failed"; return 1; }
    apt_get autoremove >/dev/null
    ok "Packages updated"
    REBOOT_NEEDED=1
}

# rewrite_file FILE CMD... — replace FILE with CMD's output (CMD reads FILE).
# Written to a temp file first: FILE is never left empty or half-written.
rewrite_file() {
    local file=$1 tmp; shift
    tmp="$(mktemp)" || return 1
    if "$@" "$file" >"$tmp" && [[ -s $tmp ]]; then
        sudo cp "$tmp" "$file" && rm -f "$tmp" && return 0
    fi
    rm -f "$tmp"; return 1
}

# Add contrib, non-free and non-free-firmware to the official Debian sources,
# in both formats: deb822 (debian.sources, default since Debian 13) and the
# classic one-line sources.list.
debian_nonfree() {
    info "Enabling contrib, non-free and non-free-firmware"
    if debian_nonfree_on; then ok "Already enabled"; return 0; fi
    local f stamp changed=0
    stamp="$(date +%Y%m%d-%H%M%S)"
    # backups go outside sources.list.d (apt warns about unknown files there)
    local bak="/var/backups/linux-setup/apt-$stamp"
    sudo mkdir -p "$bak"

    for f in /etc/apt/sources.list.d/*.sources; do
        if [[ ! -f $f ]] || ! grep -qE "^URIs:.*($DEB_OFFICIAL)" "$f"; then continue; fi
        sudo cp -a "$f" "$bak/"
        # only stanzas whose URIs are official Debian (a stanza ends at a blank line)
        # shellcheck disable=SC2016  # awk program, not shell
        rewrite_file "$f" awk -v add="${DEB_COMPONENTS[*]}" -v official="$DEB_OFFICIAL" '
            /^[[:space:]]*$/ { off = 0 }
            /^URIs:/ { off = ($0 ~ official) }
            /^Components:/ && off {
                n = split(add, extra, " ")
                for (i = 1; i <= n; i++) if ($0 !~ ("[[:space:]]" extra[i] "([[:space:]]|$)")) $0 = $0 " " extra[i]
            }
            { print }' || { fail "Could not update $f"; return 1; }
        changed=1
    done

    f=/etc/apt/sources.list
    if [[ -f $f ]] && grep -qE "^deb(-src)?[[:space:]].*($DEB_OFFICIAL)" "$f"; then
        sudo cp -a "$f" "$bak/"
        # shellcheck disable=SC2016  # awk program, not shell
        rewrite_file "$f" awk -v add="${DEB_COMPONENTS[*]}" -v official="$DEB_OFFICIAL" '
            /^deb[[:space:]]+cdrom:/ { print "# " $0; next }        # installer DVD entry
            /^deb(-src)?[[:space:]]/ && $0 ~ official {
                n = split(add, extra, " ")
                for (i = 1; i <= n; i++) if ($0 !~ ("[[:space:]]" extra[i] "([[:space:]]|$)")) $0 = $0 " " extra[i]
            }
            { print }' || { fail "Could not update $f"; return 1; }
        changed=1
    fi

    [[ $changed -eq 1 ]] || { fail "No official Debian sources found to modify"; return 1; }
    apt_get update >/dev/null || { fail "apt update failed after enabling non-free"; return 1; }
    PKG_SYNCED=1
    ok "contrib, non-free and non-free-firmware enabled (backup in $bak)"
}

require_nonfree_debian() {
    debian_nonfree_on && return 0
    warn "non-free repositories are not enabled; enabling them first."
    debian_nonfree
}

debian_codecs() {
    info "Installing codecs (ffmpeg, GStreamer plugins)"
    pkg_install_some ffmpeg libavcodec-extra \
        gstreamer1.0-libav gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
        gstreamer1.0-plugins-ugly gstreamer1.0-vaapi \
        || { fail "Codec installation failed"; return 1; }
    ok "Codecs installed"

    if confirm "Install libdvdcss (play encrypted DVDs, contrib)?" n; then
        require_nonfree_debian || return 1
        # libdvd-pkg downloads and builds libdvdcss; preseed so it runs unattended
        echo 'libdvd-pkg libdvd-pkg/build boolean true' | sudo debconf-set-selections
        apt_get install libdvd-pkg && sudo DEBIAN_FRONTEND=noninteractive dpkg-reconfigure libdvd-pkg \
            && ok "libdvdcss installed"
    fi
}

debian_driver_intel() {
    info "Intel: VA-API hardware acceleration"
    # full (non-free) media driver for Broadwell+, shader-enabled driver for older iGPUs
    pkg_install_some intel-media-va-driver-non-free i965-va-driver-shaders \
        || pkg_install_some intel-media-va-driver i965-va-driver || return 1
    ok "Intel media drivers installed"
}

debian_driver_amd() {
    info "AMD: firmware, VA-API and Vulkan"
    # Debian's Mesa already includes H.264/H.265 decoding; the firmware is non-free
    pkg_install_some firmware-amd-graphics mesa-va-drivers mesa-vulkan-drivers || return 1
    ok "AMD drivers installed"
}

debian_driver_nvidia() {
    info "NVIDIA: proprietary driver (DKMS)"
    case "$(nvidia_gen)" in
        kepler)
            warn "Kepler GPU (GTX 6xx/7xx): not supported by Debian's current driver. Keeping nouveau."
            return 0 ;;
        blackwell)
            warn "RTX 50xx (Blackwell) is not supported by the driver in Debian's repositories."
            warn "Keeping nouveau; a newer driver is needed (NVIDIA's own Debian repository)."
            return 0 ;;
    esac

    # DKMS needs the headers of the running kernel and of future kernels
    pkg_install_some "linux-headers-$(dpkg --print-architecture)" "linux-headers-$(uname -r)" >/dev/null
    is_installed mokutil || pkg_install mokutil >/dev/null

    pkg_install nvidia-kernel-dkms nvidia-driver firmware-misc-nonfree \
        || { fail "NVIDIA driver installation failed"; return 1; }
    pkg_install_some nvidia-vaapi-driver >/dev/null
    ok "NVIDIA driver installed (nouveau is disabled automatically)"

    if secureboot_on; then
        warn "Secure Boot is enabled: the DKMS module must be signed with Debian's DKMS key."
        if [[ -f /var/lib/dkms/mok.pub ]]; then
            enroll_mok /var/lib/dkms/mok.pub
        else
            fail "DKMS signing key (/var/lib/dkms/mok.pub) not found: the module won't load with Secure Boot"
        fi
    fi
    REBOOT_NEEDED=1
}

# 32-bit graphics libraries: Steam, Wine and Proton run 32-bit code and need
# the i386 architecture plus the 32-bit OpenGL/Vulkan driver of the GPU.
i386_on() { dpkg --print-foreign-architectures 2>/dev/null | grep -qx i386; }

debian_32bit_graphics() {
    info "32-bit graphics libraries (Steam, Wine, Proton)"
    if ! i386_on; then
        sudo dpkg --add-architecture i386 || { fail "Could not enable the i386 architecture"; return 1; }
        PKG_SYNCED=0                      # new architecture: refresh package lists
        ok "i386 architecture enabled"
    fi

    local -a p=()
    # Mesa: Intel / AMD, and NVIDIA cards still on the open nouveau driver
    if has_intel || has_amd || ! is_installed nvidia-driver; then
        p+=(libgl1-mesa-dri:i386 libglx-mesa0:i386 mesa-vulkan-drivers:i386)
    fi
    # NVIDIA proprietary driver, only if it is installed
    if is_installed nvidia-driver; then
        p+=(nvidia-driver-libs:i386 nvidia-vulkan-icd:i386)
    fi
    p+=(libvulkan1:i386)

    pkg_install_some "${p[@]}" >/dev/null || { fail "32-bit graphics libraries"; return 1; }
    ok "32-bit OpenGL and Vulkan libraries installed"
}

debian_drivers() {
    require_nonfree_debian || return 1
    pkg_install_some vainfo >/dev/null
    if has_intel; then debian_driver_intel || fail "Intel media driver"; fi
    if has_amd;   then debian_driver_amd   || fail "AMD drivers"; fi
    if has_nvidia; then nvidia_step debian_driver_nvidia; fi
    if confirm "Install 32-bit graphics libraries (needed by Steam, Wine and Proton)?" y; then
        debian_32bit_graphics
    fi
    return 0
}

# =============================================================================
#  ARCH
# =============================================================================
multilib_on()  { grep -q '^\[multilib\]' /etc/pacman.conf 2>/dev/null; }
aur_helper()   { command -v paru &>/dev/null && { echo paru; return; }; command -v yay &>/dev/null && echo yay; }

arch_update() {
    if has_nvidia && [[ $(nvidia_gen) == legacy ]] && { is_installed nvidia-open || is_installed nvidia-open-dkms; }; then
        warn "Your NVIDIA GPU (Maxwell/Pascal/Volta) is not supported by nvidia-open:"
        warn "run 'Video drivers' to switch to the legacy 580xx driver."
    fi
    info "Updating system packages"
    sudo pacman -Syu --noconfirm || { err "pacman -Syu failed"; return 1; }
    PKG_SYNCED=1
    ok "Packages updated"
    local helper; helper="$(aur_helper)"
    if [[ -n $helper ]]; then
        info "Updating AUR packages ($helper)"
        "$helper" -Sua --noconfirm && ok "AUR packages updated"
    fi
    REBOOT_NEEDED=1
}

# multilib: 32-bit libraries (Steam, Wine, 32-bit Vulkan/VA-API drivers)
arch_multilib() {
    info "Enabling the multilib repository"
    if multilib_on; then ok "multilib already enabled"; return 0; fi
    sudo mkdir -p /var/backups/linux-setup
    sudo cp -a /etc/pacman.conf "/var/backups/linux-setup/pacman.conf-$(date +%Y%m%d-%H%M%S)"
    sudo sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
    multilib_on || { fail "Could not enable multilib in /etc/pacman.conf"; return 1; }
    ok "multilib enabled"
    PKG_SYNCED=0; pkg_sync_once   # full upgrade, now including multilib
}

# Install yay (AUR helper) after asking: AUR packages are community maintained
ensure_aur_helper() {
    [[ -n $(aur_helper) ]] && return 0
    warn "This needs the AUR (community-maintained packages), through an AUR helper."
    confirm "Install the AUR helper 'yay'?" y || return 1
    pkg_install base-devel git >/dev/null || return 1
    local tmp; tmp="$(mktemp -d)" || { fail "Could not create a temp folder"; return 1; }
    if git clone --depth 1 https://aur.archlinux.org/yay-bin.git "$tmp/yay-bin" >/dev/null 2>&1 \
       && (cd "$tmp/yay-bin" && makepkg -si --noconfirm >/dev/null); then
        ok "yay installed"
        rm -rf "$tmp"
    else
        rm -rf "$tmp"; fail "Could not install yay"; return 1
    fi
}

arch_codecs() {
    info "Installing codecs (ffmpeg, GStreamer plugins)"
    pkg_install_some ffmpeg gst-libav gst-plugins-good gst-plugins-bad gst-plugins-ugly \
        || { fail "Codec installation failed"; return 1; }
    ok "Codecs installed"
    if confirm "Install libdvdcss (play encrypted DVDs)?" n; then
        pkg_install libdvdcss && ok "libdvdcss installed"
    fi
}

arch_driver_intel() {
    info "Intel: VA-API and Vulkan"
    local -a p=(intel-media-driver libva-intel-driver vulkan-intel)
    multilib_on && p+=(lib32-vulkan-intel)
    pkg_install_some "${p[@]}" || return 1
    ok "Intel drivers installed"
}

arch_driver_amd() {
    info "AMD: Mesa (VA-API included) and Vulkan"
    local -a p=(mesa vulkan-radeon)
    multilib_on && p+=(lib32-mesa lib32-vulkan-radeon)
    pkg_install_some "${p[@]}" || return 1
    ok "AMD drivers installed"
}

arch_kernel_headers() {   # headers for every installed kernel (needed by DKMS)
    local f; local -a h=()
    for f in /usr/lib/modules/*/pkgbase; do
        [[ -f $f ]] && h+=("$(<"$f")-headers")
    done
    [[ ${#h[@]} -gt 0 ]] && pkg_install_some "${h[@]}" >/dev/null
}

arch_driver_nvidia() {
    info "NVIDIA: proprietary driver"
    local gen; gen="$(nvidia_gen)"
    local -a p
    if [[ $gen == kepler ]]; then
        warn "Kepler GPU (GTX 6xx/7xx): no maintained driver. Keeping nouveau."
        return 0
    fi
    secureboot_on && warn "Secure Boot is enabled: this script does not sign modules on Arch; disable Secure Boot or sign them yourself."

    arch_kernel_headers
    if [[ $gen == legacy ]]; then
        echo "    Maxwell/Pascal/Volta GPU: NVIDIA 590+ dropped it → legacy 580xx driver from the AUR."
        ensure_aur_helper || { warn "NVIDIA driver skipped"; return 0; }
        # the official packages conflict with the legacy ones
        local -a old=()
        for p in nvidia nvidia-dkms nvidia-lts nvidia-open nvidia-open-dkms nvidia-utils lib32-nvidia-utils; do
            is_installed "$p" && old+=("$p")
        done
        [[ ${#old[@]} -gt 0 ]] && sudo pacman -Rdd --noconfirm "${old[@]}"
        p=(nvidia-580xx-dkms nvidia-580xx-utils)
        multilib_on && p+=(lib32-nvidia-580xx-utils)
        if ! "$(aur_helper)" -S --needed --noconfirm "${p[@]}"; then
            # never leave the system without the driver it had
            [[ ${#old[@]} -gt 0 ]] && sudo pacman -S --noconfirm "${old[@]}" >/dev/null \
                && warn "Previous NVIDIA packages restored: ${old[*]}"
            fail "NVIDIA 580xx installation failed"; return 1
        fi
    else
        p=(nvidia-open-dkms nvidia-utils libva-nvidia-driver)
        multilib_on && p+=(lib32-nvidia-utils)
        pkg_install "${p[@]}" || { fail "NVIDIA driver installation failed"; return 1; }
    fi

    # keep nouveau out of the initramfs (Arch wiki: drop the kms hook)
    if grep -qE '^HOOKS=.*\bkms\b' /etc/mkinitcpio.conf 2>/dev/null; then
        sudo sed -i -E '/^HOOKS=/ s/ kms\b//' /etc/mkinitcpio.conf
        sudo mkinitcpio -P >/dev/null && ok "initramfs rebuilt without nouveau"
    fi
    ok "NVIDIA driver installed"
    REBOOT_NEEDED=1
}

arch_drivers() {
    if ! multilib_on && confirm "Enable multilib for 32-bit graphics libraries (Steam, Wine, Proton)?" y; then
        arch_multilib
    fi
    pkg_install_some libva-utils >/dev/null
    if has_intel; then arch_driver_intel || fail "Intel drivers"; fi
    if has_amd;   then arch_driver_amd   || fail "AMD drivers"; fi
    if has_nvidia; then nvidia_step arch_driver_nvidia; fi
}

# =============================================================================
#  COMMON STEPS (dispatch per distribution)
# =============================================================================
flathub_on() { command -v flatpak &>/dev/null && flatpak remotes --columns=name 2>/dev/null | grep -qx flathub; }

setup_flathub() {
    info "Enabling Flathub"
    if ! command -v flatpak &>/dev/null; then
        [[ $ATOMIC -eq 1 ]] && { fail "flatpak not found"; return 1; }
        pkg_install flatpak >/dev/null || { fail "Could not install flatpak"; return 1; }
        # app-store integration where the store is installed
        if [[ $DISTRO == debian ]]; then
            is_installed gnome-software && pkg_install_some gnome-software-plugin-flatpak >/dev/null
            is_installed plasma-discover && pkg_install_some plasma-discover-backend-flatpak >/dev/null
        fi
        warn "Flatpak apps appear in the app menu after logging out and back in."
    fi
    sudo flatpak remote-add --if-not-exists flathub "$FLATHUB_URL" \
        || { fail "Could not add Flathub"; return 1; }
    # Fedora may ship Flathub filtered/disabled: switch to the full catalog
    sudo flatpak remote-modify --no-filter --enable flathub && ok "Flathub enabled (full catalog)"
}

update_system() {
    case $DISTRO in
        fedora) fedora_update ;;
        debian) debian_update ;;
        arch)   arch_update ;;
    esac || return 1

    if command -v flatpak &>/dev/null; then
        info "Updating Flatpak apps"
        sudo flatpak update --system -y --noninteractive && ok "System Flatpak apps updated"
        flatpak update --user -y --noninteractive &>/dev/null && ok "User Flatpak apps updated"
    fi

    if command -v fwupdmgr &>/dev/null; then
        info "Checking firmware updates (fwupd)"
        sudo fwupdmgr refresh --force &>/dev/null
        if sudo fwupdmgr get-updates &>/dev/null; then
            sudo fwupdmgr update -y --no-reboot-check && ok "Firmware updated (applied on reboot if required)"
        else
            ok "No firmware updates"
        fi
    fi
}

setup_repos() {
    case $DISTRO in
        fedora) fedora_rpmfusion; setup_flathub && fedora_remove_flatpak_remotes ;;
        debian) debian_nonfree;   setup_flathub ;;
        arch)   arch_multilib;    setup_flathub ;;
    esac
}

setup_codecs() {
    case $DISTRO in
        fedora) fedora_codecs ;;
        debian) debian_codecs ;;
        arch)   arch_codecs ;;
    esac
}

setup_drivers() {
    if in_vm; then
        warn "Virtual machine detected ($(systemd-detect-virt)): skipping GPU drivers."
        return 0
    fi
    info "Detected GPU(s): $(detect_gpus)"
    gpu_list | sed 's/^/    /'
    case $DISTRO in
        fedora) fedora_drivers ;;
        debian) debian_drivers ;;
        arch)   arch_drivers ;;
    esac || return 1
    ok "Video drivers step finished (check after reboot with: vainfo)"
}

# ---------- desktop ----------------------------------------------------------
MSFONTS_DIR=/usr/local/share/fonts/mscorefonts
MSFONTS=(andale32 arial32 arialb32 comic32 courie32 georgi32 impact32 times32 trebuc32 verdan32 webdin32)

msfonts_on() { [[ -n $(find "$MSFONTS_DIR" -name '*.ttf' 2>/dev/null | head -n1) ]]; }
is_gnome()   { command -v gnome-shell &>/dev/null; }
# gsettings only saves when run inside the desktop session (D-Bus); over SSH
# or a TTY it silently writes to memory and nothing changes
desktop_session() {
    [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] && return 0
    warn "No desktop session (run from a terminal inside GNOME): skipping GNOME settings."
    return 1
}

# Same method on every distro: download Microsoft's original installers
# (corefonts project) and extract only the .ttf files.
install_msfonts() {
    info "Installing Microsoft core fonts (Arial, Times New Roman, Verdana, Georgia...)"
    if msfonts_on; then ok "Microsoft fonts already installed"; return 0; fi

    if ! command -v cabextract &>/dev/null; then
        if [[ $ATOMIC -eq 1 ]]; then
            atomic_layer_live cabextract
            case $? in
                0) ;;
                2) warn "cabextract available after reboot; run Desktop again for the fonts."; return 0 ;;
                *) fail "Could not install cabextract"; return 1 ;;
            esac
        else
            pkg_install cabextract >/dev/null || { fail "Could not install cabextract"; return 1; }
        fi
    fi

    local tmp f; tmp="$(mktemp -d)" || { fail "Could not create a temp folder"; return 1; }
    for f in "${MSFONTS[@]}"; do
        echo "    downloading $f.exe"
        if ! curl -fsSL --retry 3 -o "$tmp/$f.exe" "https://downloads.sourceforge.net/corefonts/$f.exe"; then
            fail "Microsoft fonts: download failed ($f.exe)"; rm -rf "$tmp"; return 1
        fi
        # only .ttf files are extracted; the .exe installers are never run
        cabextract -q -L -F '*.ttf' -d "$tmp/ttf" "$tmp/$f.exe" >/dev/null || warn "Could not extract $f.exe"
    done

    if ! compgen -G "$tmp/ttf/*.ttf" >/dev/null; then
        fail "Microsoft fonts: nothing extracted"; rm -rf "$tmp"; return 1
    fi
    sudo mkdir -p "$MSFONTS_DIR"
    sudo install -m 644 "$tmp"/ttf/*.ttf "$MSFONTS_DIR"/
    rm -rf "$tmp"
    sudo fc-cache -f >/dev/null
    ok "Microsoft fonts installed in $MSFONTS_DIR"

    # metric-compatible replacements for Calibri / Cambria (not in corefonts)
    local -a alt=()
    case $DISTRO in
        fedora) [[ $ATOMIC -eq 0 ]] && alt=(google-carlito-fonts google-crosextra-caladea-fonts) ;;
        debian) alt=(fonts-crosextra-carlito fonts-crosextra-caladea) ;;
        arch)   alt=(ttf-carlito ttf-caladea) ;;
    esac
    [[ ${#alt[@]} -gt 0 ]] && pkg_install_some "${alt[@]}" >/dev/null \
        && ok "Carlito / Caladea installed (Calibri / Cambria compatible)"
}

install_gnome_tweaks() {
    if ! is_gnome; then
        warn "GNOME not detected: GNOME Tweaks is only for GNOME."
        return 0
    fi
    info "Installing GNOME Tweaks"
    pkg_install gnome-tweaks >/dev/null || { fail "Could not install GNOME Tweaks"; return 1; }
    ok "GNOME Tweaks installed"
    [[ $ATOMIC -eq 1 ]] && warn "GNOME Tweaks is layered ($(layered))."
    return 0
}

install_extension_manager() {
    if ! is_gnome; then
        warn "GNOME not detected: Extension Manager is only for GNOME."
        return 0
    fi
    info "Installing Extension Manager (Flathub)"
    flathub_on || setup_flathub || return 1
    sudo flatpak install -y --noninteractive flathub com.mattjakeman.ExtensionManager >/dev/null \
        || { fail "Could not install Extension Manager"; return 1; }
    ok "Extension Manager installed"
}

# Debian has no adw-gtk3 package: install the latest release from GitHub
install_adw_gtk3_release() {
    local url tmp
    url="$(curl -fsSL https://api.github.com/repos/lassekongo83/adw-gtk3/releases/latest 2>/dev/null \
           | grep -oE '"browser_download_url": *"[^"]+\.tar\.xz"' | head -n1 | cut -d'"' -f4)"
    [[ -n $url ]] || return 1
    tmp="$(mktemp -d)" || return 1
    if curl -fsSL -o "$tmp/adw.tar.xz" "$url" && tar -xJf "$tmp/adw.tar.xz" -C "$tmp" \
       && [[ -d $tmp/adw-gtk3-dark ]]; then
        sudo mkdir -p /usr/local/share/themes
        sudo rm -rf /usr/local/share/themes/adw-gtk3 /usr/local/share/themes/adw-gtk3-dark
        sudo cp -r "$tmp"/adw-gtk3* /usr/local/share/themes/
        rm -rf "$tmp"; return 0
    fi
    rm -rf "$tmp"; return 1
}

# Dark mode for every GTK app:
#  - GTK4/libadwaita apps follow the GNOME color-scheme setting
#  - GTK3 (and plain GTK4) apps need adw-gtk3-dark, the libadwaita look for GTK3
#  - Flatpak apps get the same theme from Flathub
setup_dark_theme() {
    if ! is_gnome; then
        warn "GNOME not detected: skipping dark theme (your desktop manages GTK themes)."
        return 0
    fi
    info "Enabling dark theme for GTK apps"
    local theme=adw-gtk3-dark
    case $DISTRO in
        fedora)
            if [[ $ATOMIC -eq 1 && $ATOMIC_BATCH -eq 1 ]]; then
                pkg_install adw-gtk3-theme
            elif [[ $ATOMIC -eq 1 ]]; then
                atomic_layer_live adw-gtk3-theme
                [[ $? -eq 1 ]] && { fail "Could not install adw-gtk3-theme"; return 1; }
            else
                sudo dnf install -y adw-gtk3-theme >/dev/null || { fail "Could not install adw-gtk3-theme"; return 1; }
            fi ;;
        arch)
            pkg_install adw-gtk-theme >/dev/null || { fail "Could not install adw-gtk-theme"; return 1; } ;;
        debian)
            if ! install_adw_gtk3_release; then
                warn "Could not download adw-gtk3: using GTK3's built-in Adwaita-dark instead."
                theme=Adwaita-dark
            fi ;;
    esac

    if desktop_session; then
        gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark'
        gsettings set org.gnome.desktop.interface gtk-theme "$theme"
        ok "Dark mode on (GTK4/libadwaita + GTK3 via $theme)"
    fi

    if [[ $theme == adw-gtk3-dark ]] && command -v flatpak &>/dev/null && { flathub_on || setup_flathub; }; then
        sudo flatpak install -y --noninteractive flathub \
            org.gtk.Gtk3theme.adw-gtk3 org.gtk.Gtk3theme.adw-gtk3-dark >/dev/null \
            && ok "adw-gtk3 theme installed for Flatpak apps"
    fi
}

# Minimize / maximize / close buttons in window title bars (GNOME shows only close)
setup_window_buttons() {
    if ! is_gnome; then
        warn "GNOME not detected: skipping window buttons (your desktop already shows them)."
        return 0
    fi
    desktop_session || return 0
    local c layout
    echo "  1) Right side   (Windows style)"
    echo "  2) Left side    (macOS style)"
    if [[ $AUTO -eq 1 ]]; then c=1; else read -rp "Button position [1]: " c; c="${c:-1}"; fi
    case $c in
        2) layout='close,minimize,maximize:appmenu' ;;
        *) layout='appmenu:minimize,maximize,close' ;;
    esac
    gsettings set org.gnome.desktop.wm.preferences button-layout "$layout" \
        && ok "Minimize, maximize and close buttons enabled"
}

# Full setup runs every desktop step (asking before each one)
setup_desktop() {
    confirm "Install Microsoft core fonts?" y && install_msfonts
    confirm "Install GNOME Tweaks?" y && install_gnome_tweaks
    confirm "Install Extension Manager?" y && install_extension_manager
    confirm "Enable dark theme for GTK apps?" y && setup_dark_theme
    confirm "Show minimize and maximize buttons on windows?" y && setup_window_buttons
}

# ---------- desktop submenu --------------------------------------------------
tweaks_on()  { command -v gnome-tweaks &>/dev/null; }
extmgr_on()  { flatpak info com.mattjakeman.ExtensionManager &>/dev/null; }
dark_on()    { [[ $(gsettings get org.gnome.desktop.interface color-scheme 2>/dev/null) == "'prefer-dark'" ]]; }
buttons_on() { gsettings get org.gnome.desktop.wm.preferences button-layout 2>/dev/null | grep -q minimize; }

desktop_menu() {
    local opt
    while true; do
        clear
        show_header
        echo "${BOLD}${DISTRO_NAME} Setup › Desktop${RESET}"
        echo
        status_line "MS fonts"       msfonts_on installed "not installed"
        if is_gnome; then
            status_line "GNOME Tweaks"   tweaks_on  installed "not installed"
            status_line "Ext. Manager"   extmgr_on  installed "not installed"
            status_line "Dark theme"     dark_on
            status_line "Win. buttons"   buttons_on
        else
            printf "  %-14s %s\n" "Desktop" "${XDG_CURRENT_DESKTOP:-unknown} ${DIM}(GNOME-only options hidden)${RESET}"
        fi
        echo
        echo "  1) Microsoft fonts       Arial, Times New Roman, Verdana... (+ Calibri/Cambria-compatible)"
        if is_gnome; then
            echo "  2) GNOME Tweaks          Extra GNOME settings (fonts, windows, startup apps)"
            echo "  3) Extension Manager     Install and manage GNOME extensions"
            echo "  4) Dark theme            Dark mode for every GTK app (adw-gtk3-dark)"
            echo "  5) Window buttons        Minimize and maximize next to close"
        fi
        echo
        echo "  0) Back"
        echo
        read -rp "Option: " opt
        echo
        case $opt in
            1) install_msfonts; pause ;;
            2) is_gnome && { install_gnome_tweaks; pause; } ;;
            3) is_gnome && { install_extension_manager; pause; } ;;
            4) is_gnome && { setup_dark_theme; pause; } ;;
            5) is_gnome && { setup_window_buttons; pause; } ;;
            0|q|"") return 0 ;;
            *) ;;
        esac
    done
}

# ---------- system -----------------------------------------------------------
# Things Fedora ships ready and Debian / Arch don't: zram swap, weekly SSD
# TRIM, Bluetooth, printing (CUPS) and power profiles. Each step checks first
# and does nothing if it is already working.

# --- zram: compressed swap in RAM (same size rule as Fedora: RAM, max 8 GB)
zram_on() { swapon --show=NAME --noheadings 2>/dev/null | grep -q zram; }

setup_zram() {
    info "zram (compressed swap in RAM)"
    if zram_on; then ok "zram already active"; return 0; fi
    local pkg
    case $DISTRO in
        fedora) pkg=zram-generator-defaults ;;
        debian) pkg=systemd-zram-generator ;;
        arch)   pkg=zram-generator ;;
    esac
    if [[ $DISTRO == debian ]] && is_installed zram-tools; then
        warn "zram-tools is installed and manages zram (zramswap): not adding a second setup."
        return 0
    fi
    if [[ $ATOMIC -eq 0 ]]; then
        pkg_install "$pkg" >/dev/null || { fail "Could not install $pkg"; return 1; }
    fi
    if [[ ! -f /etc/systemd/zram-generator.conf && ! -f /usr/lib/systemd/zram-generator.conf ]]; then
        printf '[zram0]\nzram-size = min(ram, 8192)\ncompression-algorithm = zstd\n' \
            | sudo tee /etc/systemd/zram-generator.conf >/dev/null
    fi
    sudo systemctl daemon-reload
    sudo systemctl start systemd-zram-setup@zram0.service 2>/dev/null
    if zram_on; then ok "zram active ($(swapon --show=SIZE --noheadings 2>/dev/null | head -n1 | tr -d ' '))"
    else ok "zram configured (active after reboot)"; REBOOT_NEEDED=1; fi
}

# --- SSD TRIM, once a week
trim_on() { systemctl is-enabled --quiet fstrim.timer 2>/dev/null; }

setup_trim() {
    info "SSD TRIM (weekly)"
    if trim_on; then ok "fstrim.timer already enabled"; return 0; fi
    sudo systemctl enable --now fstrim.timer >/dev/null 2>&1 || { fail "Could not enable fstrim.timer"; return 1; }
    ok "fstrim.timer enabled"
}

# --- Bluetooth
bt_adapter() { compgen -G "/sys/class/bluetooth/hci*" >/dev/null; }
bt_on()      { systemctl is-active --quiet bluetooth 2>/dev/null; }

setup_bluetooth() {
    info "Bluetooth"
    if bt_on; then ok "Bluetooth already active"; return 0; fi
    if ! bt_adapter; then warn "No Bluetooth adapter found: skipped."; return 0; fi
    local -a p=(bluez)
    [[ $DISTRO == arch ]] && p+=(bluez-utils)
    if [[ $ATOMIC -eq 0 ]]; then
        pkg_install "${p[@]}" >/dev/null || { fail "Could not install Bluetooth packages"; return 1; }
    fi
    sudo systemctl enable --now bluetooth >/dev/null 2>&1 || { fail "Could not start Bluetooth"; return 1; }
    ok "Bluetooth active"
}

# --- Printing: CUPS, plus Avahi so network printers are found automatically
cups_on() { systemctl is-active --quiet cups 2>/dev/null || systemctl is-active --quiet cups.socket 2>/dev/null; }

setup_printing() {
    info "Printing (CUPS)"
    if cups_on; then ok "Printing already active"; return 0; fi
    local -a p=(cups)
    [[ $DISTRO == arch ]] && p+=(avahi nss-mdns)
    # printer settings panel on KDE (GNOME has it built in)
    [[ ${XDG_CURRENT_DESKTOP:-} == *KDE* ]] && p+=(print-manager)
    if [[ $ATOMIC -eq 0 ]]; then
        pkg_install_some "${p[@]}" >/dev/null || { fail "Could not install CUPS"; return 1; }
    fi
    sudo systemctl enable --now cups >/dev/null 2>&1 || { fail "Could not start CUPS"; return 1; }
    if [[ $DISTRO == arch ]]; then
        sudo systemctl enable --now avahi-daemon >/dev/null 2>&1
        # resolve printer.local names (Arch wiki: mdns_minimal before resolve/dns)
        if ! grep -qE '^hosts:.*mdns' /etc/nsswitch.conf; then
            sudo mkdir -p /var/backups/linux-setup
            sudo cp -a /etc/nsswitch.conf "/var/backups/linux-setup/nsswitch.conf-$(date +%Y%m%d-%H%M%S)"
            # shellcheck disable=SC2016  # awk program, not shell
            rewrite_file /etc/nsswitch.conf awk '
                /^hosts:/ && !done {
                    if (sub(/ resolve/, " mdns_minimal [NOTFOUND=return] resolve")) done = 1
                    else if (sub(/ dns/, " mdns_minimal [NOTFOUND=return] dns")) done = 1
                }
                { print }' || warn "Could not add mDNS to /etc/nsswitch.conf"
        fi
    fi
    ok "Printing active (add printers from the system settings)"
}

# --- Power profiles: Power Saver / Balanced / Performance in the desktop.
# Fedora 41+ ships tuned-ppd (a drop-in that conflicts with
# power-profiles-daemon); Debian and Arch use power-profiles-daemon.
ppd_service() { [[ $DISTRO == fedora ]] && echo tuned-ppd || echo power-profiles-daemon; }
ppd_on() {
    systemctl is-active --quiet tuned-ppd 2>/dev/null \
        || systemctl is-active --quiet power-profiles-daemon 2>/dev/null
}

setup_power_profiles() {
    info "Power profiles"
    if ppd_on; then ok "Power profiles already available"; return 0; fi
    if command -v tlp &>/dev/null; then
        warn "TLP is installed and conflicts with power profiles: keeping TLP."
        return 0
    fi
    local svc; svc="$(ppd_service)"
    if [[ $ATOMIC -eq 0 ]]; then
        pkg_install "$svc" >/dev/null || { fail "Could not install $svc"; return 1; }
    fi
    sudo systemctl enable --now "$svc" >/dev/null 2>&1 || { fail "Could not start $svc"; return 1; }
    ok "Power profiles available (Power Saver / Balanced / Performance)"
}

# Full setup runs every system step (asking before each one)
setup_system() {
    confirm "Enable zram (compressed swap in RAM)?" y && setup_zram
    confirm "Enable weekly SSD TRIM?" y && setup_trim
    confirm "Enable Bluetooth?" y && setup_bluetooth
    confirm "Enable printing (CUPS)?" y && setup_printing
    confirm "Enable power profiles?" y && setup_power_profiles
    return 0
}

system_menu() {
    local opt
    while true; do
        clear
        show_header
        echo "${BOLD}${DISTRO_NAME} Setup › System${RESET}"
        echo
        status_line "zram"           zram_on
        status_line "SSD TRIM"       trim_on
        if bt_adapter; then status_line "Bluetooth" bt_on
        else printf "  %-14s %s\n" "Bluetooth" "${DIM}no adapter${RESET}"; fi
        status_line "Printing"       cups_on
        status_line "Power profiles" ppd_on
        echo
        echo "  1) zram                  Compressed swap in RAM: smoother when memory runs low"
        echo "  2) SSD TRIM              Weekly TRIM keeps SSDs fast"
        echo "  3) Bluetooth             Controllers, headphones, mice"
        echo "  4) Printing              CUPS, network printers found automatically"
        echo "  5) Power profiles        Power Saver / Balanced / Performance"
        echo
        echo "  0) Back"
        echo
        read -rp "Option: " opt
        echo
        case $opt in
            1) setup_zram; pause ;;
            2) setup_trim; pause ;;
            3) setup_bluetooth; pause ;;
            4) setup_printing; pause ;;
            5) setup_power_profiles; pause ;;
            0|q|"") return 0 ;;
            *) ;;
        esac
    done
}

# ---------- firewall ---------------------------------------------------------
# Fedora: firewalld, which it ships and enables with its own desktop zone.
# Debian / Arch: ufw, everything incoming blocked and outgoing allowed. Only
# SSH (if the server is running, on its real port) and KDE Connect / GSConnect
# (if installed) are opened.
# ufw's stock rules already let mDNS through, so printers are still found.
firewall_on() {
    if [[ $DISTRO == fedora ]]; then
        systemctl is-active --quiet firewalld 2>/dev/null
    else
        grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf && systemctl is-active --quiet ufw 2>/dev/null
    fi
}

gsconnect_installed() {   # GSConnect: the KDE Connect extension for GNOME
    compgen -G "/usr/share/gnome-shell/extensions/gsconnect@*" >/dev/null \
        || compgen -G "$HOME/.local/share/gnome-shell/extensions/gsconnect@*" >/dev/null
}

firewall_fedora() {
    info "Firewall (firewalld)"
    if ! command -v firewall-cmd &>/dev/null; then
        [[ $ATOMIC -eq 1 ]] && { fail "firewalld not found"; return 1; }
        pkg_install firewalld >/dev/null || { fail "Could not install firewalld"; return 1; }
    fi
    sudo systemctl enable --now firewalld >/dev/null 2>&1 || { fail "Could not start firewalld"; return 1; }
    ok "firewalld active (zone: $(sudo firewall-cmd --get-default-zone 2>/dev/null))"
}

firewall_ufw() {
    info "Firewall (ufw)"
    pkg_install ufw >/dev/null || { fail "Could not install ufw"; return 1; }

    # two firewalls fight over the same rules: switch firewalld off if it was in use
    if systemctl is-active --quiet firewalld 2>/dev/null || systemctl is-enabled --quiet firewalld 2>/dev/null; then
        sudo systemctl disable --now firewalld >/dev/null 2>&1
        ok "firewalld disabled (replaced by ufw)"
    fi

    sudo ufw default deny incoming  >/dev/null
    sudo ufw default allow outgoing >/dev/null

    # don't lock out remote access or break services already in use
    if systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; then
        local port ports
        # the port(s) sshd really listens on (not always 22)
        ports="$(sudo sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -u)"
        [[ -n $ports ]] || ports=22
        for port in $ports; do sudo ufw allow "$port/tcp" >/dev/null; done
        ok "SSH allowed (port $(echo "$ports" | paste -sd, -))"
    fi
    if command -v kdeconnect-cli &>/dev/null || gsconnect_installed; then
        sudo ufw allow 1714:1764/tcp >/dev/null && sudo ufw allow 1714:1764/udp >/dev/null \
            && ok "KDE Connect / GSConnect allowed"
    fi

    sudo ufw --force enable >/dev/null || { fail "Could not enable ufw"; return 1; }
    sudo systemctl enable --now ufw >/dev/null 2>&1
    ok "ufw active: incoming connections blocked, outgoing allowed"
    if command -v docker &>/dev/null; then
        warn "Docker publishes container ports bypassing ufw: those ports stay reachable."
    fi
    return 0
}

setup_firewall() {
    if [[ $DISTRO == fedora ]]; then firewall_fedora; else firewall_ufw; fi
}

# ---------- full run ---------------------------------------------------------
run_all() {
    if [[ $DISTRO == fedora && $ATOMIC -eq 1 ]]; then
        # Repos first: RPM Fusion can only be applied live before an image
        # upgrade is staged. Package changes are queued and applied in one
        # transaction; the upgrade at the end keeps everything layered.
        setup_repos
        ATOMIC_BATCH=1
        if rpmfusion_on; then
            setup_codecs  || fail "Codecs"
            setup_drivers || fail "Video drivers"
        fi
        setup_desktop
        setup_system
        setup_firewall
        ATOMIC_BATCH=0
        atomic_flush
        update_system || fail "System update"
    elif [[ $DISTRO == fedora ]]; then
        update_system || fail "System update"
        setup_repos
        sudo dnf upgrade -y --refresh   # updates from the new repos
        setup_codecs  || fail "Codecs"
        setup_drivers || fail "Video drivers"
        setup_desktop
        setup_system
        setup_firewall
    else
        # Debian/Arch: enable repositories first so the update covers them
        setup_repos
        update_system || fail "System update"
        setup_codecs  || fail "Codecs"
        setup_drivers || fail "Video drivers"
        setup_desktop
        setup_system
        setup_firewall
    fi
    finish
}

finish() {
    echo
    if [[ ${#FAILED[@]} -gt 0 ]]; then
        warn "${BOLD}Finished with problems:${RESET}"
        printf '      - %s\n' "${FAILED[@]}"
        FAILED=()
    else
        ok "${BOLD}Done.${RESET}"
    fi
    if [[ $ATOMIC -eq 1 ]] && ! rpmfusion_on && [[ $REBOOT_NEEDED -eq 1 ]]; then
        warn "RPM Fusion becomes active after rebooting: run the script again to finish codecs/drivers."
    fi
    [[ $ATOMIC -eq 1 && $REBOOT_NEEDED -eq 1 ]] && \
        warn "Atomic desktop: changes are in a new deployment and apply after rebooting."
    if [[ $REBOOT_NEEDED -eq 1 ]] && confirm "A reboot is recommended. Reboot now?" n; then
        sudo systemctl reboot
    fi
}

# ---------- menu -------------------------------------------------------------
status_line() {   # status_line "Label" condition-function [on-text] [off-text]
    if "$2"; then printf "  %-14s %s\n" "$1" "${GREEN}${3:-enabled}${RESET}"
    else          printf "  %-14s %s\n" "$1" "${RED}${4:-disabled}${RESET}"; fi
}

codecs_on() {
    case $DISTRO in
        fedora) ffmpeg_full ;;
        debian) is_installed gstreamer1.0-libav && is_installed gstreamer1.0-plugins-ugly ;;
        arch)   is_installed gst-libav && is_installed gst-plugins-ugly ;;
    esac
}

# Header in the style of fastfetch, pure Bash (no extra packages): the
# distribution name in blue block letters, system details on the right.
declare -A FONT=(
    [A]=" ███ |█   █|█████|█   █|█   █"
    [B]="████ |█   █|████ |█   █|████ "
    [C]=" ████|█    |█    |█    | ████"
    [D]="████ |█   █|█   █|█   █|████ "
    [E]="█████|█    |████ |█    |█████"
    [F]="█████|█    |████ |█    |█    "
    [H]="█   █|█   █|█████|█   █|█   █"
    [I]="█████|  █  |  █  |  █  |█████"
    [N]="█   █|██  █|█ █ █|█  ██|█   █"
    [O]=" ███ |█   █|█   █|█   █| ███ "
    [R]="████ |█   █|████ |█  █ |█   █"
)
BANNER=()
BANNER_WIDTH=0
SYSINFO=()

build_banner() {   # build_banner WORD → BANNER rows (letters 5 wide, 1 space apart)
    local word=${1^^} row i line
    local -a rows
    BANNER=()
    for row in 0 1 2 3 4; do
        line=""
        for (( i = 0; i < ${#word}; i++ )); do
            IFS='|' read -ra rows <<<"${FONT[${word:i:1}]}"
            line+="${rows[row]}"
            (( i < ${#word} - 1 )) && line+=" "
        done
        BANNER+=("$line")
    done
    BANNER_WIDTH=$(( ${#word} * 6 - 1 ))
}

gpu_names() {   # "GeForce RTX 4070, Iris Xe Graphics"
    gpu_list | sed -E \
        -e 's/^.*\[([^]]+)\] \[[0-9a-f]{4}:[0-9a-f]{4}\].*$/\1/' \
        -e 's/^[^:]*: //; s/ \[[0-9a-f]{4}:[0-9a-f]{4}\].*$//' \
        | paste -sd ',' - | sed 's/,/, /g'
}

collect_sysinfo() {   # static details, gathered once
    local mode cpu de
    case $DISTRO in
        fedora) mode=dnf; [[ $ATOMIC -eq 1 ]] && mode=rpm-ostree ;;
        debian) mode=apt ;;
        arch)   mode=pacman ;;
    esac
    cpu="$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -n1 | tr -s ' ')"
    de="${XDG_CURRENT_DESKTOP:-${DESKTOP_SESSION:-unknown}}"
    SYSINFO=(
        "${BOLD}${BLUE}${USER:-$(id -un)}${RESET}@${BOLD}${BLUE}${HOSTNAME:-$(uname -n)}${RESET}"
        "${DIM}──────────────────────────${RESET}"
        "${BOLD}${BLUE}OS${RESET}      ${PRETTY_NAME:-$DISTRO_NAME} ($mode)"
        "${BOLD}${BLUE}Kernel${RESET}  $(uname -r)"
        "${BOLD}${BLUE}Desktop${RESET} ${de//:/ \/ }"
        "${BOLD}${BLUE}CPU${RESET}     ${cpu:-unknown}"
        "${BOLD}${BLUE}GPU${RESET}     $(gpu_names)"
    )
}

show_header() {
    [[ ${#BANNER[@]} -eq 0 ]] && build_banner "$DISTRO_NAME"
    [[ ${#SYSINFO[@]} -eq 0 ]] && collect_sysinfo
    local mem i rows blank
    printf -v blank "%${BANNER_WIDTH}s" ""
    mem="$(free -m 2>/dev/null | awk '/^Mem:/ {printf "%.1f GiB / %.1f GiB", $3/1024, $2/1024}')"
    local -a info=("${SYSINFO[@]}" "${BOLD}${BLUE}Memory${RESET}  ${mem:-unknown}")
    rows=${#info[@]}
    (( ${#BANNER[@]} > rows )) && rows=${#BANNER[@]}
    echo
    for (( i = 0; i < rows; i++ )); do
        # pad by hand: printf widths count bytes, and █ is 3 bytes
        printf '  %s%s%s   %s\n' "${BOLD}${BLUE}" "${BANNER[i]:-$blank}" "$RESET" "${info[i]:-}"
    done
    echo
}

show_menu() {
    clear
    show_header
    echo "${BOLD}${DISTRO_NAME} Setup${RESET}"
    echo
    case $DISTRO in
        fedora) status_line "RPM Fusion" rpmfusion_on ;;
        debian) status_line "non-free"   debian_nonfree_on ;;
        arch)   status_line "multilib"   multilib_on ;;
    esac
    status_line "Flathub"  flathub_on
    status_line "Codecs"   codecs_on
    status_line "MS fonts" msfonts_on
    status_line "Firewall" firewall_on
    printf "  %-14s %s\n" "GPU" "$(detect_gpus)"
    [[ $REBOOT_NEEDED -eq 1 ]] && printf "  %-14s %s\n" "Reboot" "${YELLOW}pending${RESET}"
    echo
    echo "  1) Full setup"
    echo "  2) Update"
    echo
    echo "  3) Repositories"
    echo "  4) Codecs"
    echo "  5) Video drivers"
    echo "  6) Desktop"
    echo "  7) System"
    echo "  8) Firewall"
    echo
    echo "  0) Exit"
    echo
}

main_menu() {
    local opt
    while true; do
        show_menu
        read -rp "Option: " opt
        echo
        case $opt in
            1) run_all; pause ;;
            2) update_system; pause ;;
            3) setup_repos; pause ;;
            4) setup_codecs; pause ;;
            5) setup_drivers; pause ;;
            6) desktop_menu ;;
            7) system_menu ;;
            8) setup_firewall; pause ;;
            0|q) [[ $REBOOT_NEEDED -eq 1 ]] && finish; exit 0 ;;
            *) ;;
        esac
    done
}

# ---------- entry point ------------------------------------------------------
usage() { awk '/^# ====/{n++; next} n==1' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --all|-a|"") ;;
    *) err "Unknown option: $1 (use --help)"; exit 1 ;;
esac

check_system
pending_deployment && REBOOT_NEEDED=1   # Atomic: a deployment already waits
sudo_start
ensure_tools
gpu_scan
if [[ ${1:-} == --all || ${1:-} == -a ]]; then
    AUTO=1; run_all
else
    main_menu
fi
