#!/bin/sh
# =============================================================================
# wifibox-kernel-upgrade.sh
#
# Installs and customizes pgj/freebsd-wifibox (https://github.com/pgj/freebsd-wifibox)
# on a FreeBSD host, and re-points its bhyve-hosted Alpine Linux guest at a
# bleeding-edge (>= 7.1, latest stable mainline by default) Linux kernel so
# newer upstream Wi-Fi drivers (iwlwifi, mt76/mt7921e, ath11k/ath12k,
# rtw88/rtw89, brcmfmac, ...) can be used.
#
# -----------------------------------------------------------------------------
# GROUND TRUTH THIS SCRIPT IS BUILT ON (verified against upstream docs/source):
#
#   * wifibox ships as three FreeBSD ports: net/wifibox (metaport),
#     net/wifibox-core (the bhyve/GRUB launcher, from the freebsd-wifibox
#     repo) and net/wifibox-alpine (the guest image builder, from the
#     freebsd-wifibox-alpine repo). The guest is a REAL Alpine Linux install
#     (currently booting Alpine's `linux-lts` kernel package), not a fully
#     bespoke in-repo kernel build system.
#   * net/wifibox-core installs into PREFIX (default /usr/local), reads
#     guest artifacts (esp.img and root.img) from GUEST_ROOT, and its
#     wifibox(8) rc-script uses CONFDIR=${PREFIX}/etc/wifibox and logs to
#     /var/log/wifibox.log. The current guest boots the EFI-stub kernel from
#     esp.img and uses root.img as the SquashFS guest root.
#   * net/wifibox-alpine's Makefile accepts PREFIX, LOCALBASE, MINIROOTFS,
#     PACKAGES (a set of *local* .apk files -- the guest image is rebuilt from
#     real Alpine packages), BOOT_SERVICES, DEFAULT_SERVICES, SYSINIT_SERVICES,
#     ETC_SRCS, EXTRA_VIRTFS_MOUNTS, FIRMWARE_FILES and SQUASHFS_COMP. The
#     current FreeBSD port also supplies the exact Alpine userland package set
#     and firmware staging needed by the appliance, so the final rebuild uses
#     that port as the authoritative image recipe and replaces only its
#     kernel package with our custom .apk.
#   * bhyve PCI passthrough is configured via /boot/loader.conf:
#       vmm_load="YES"
#       pptdevs="BUS/SLOT/FUNC"
#       hw.vmm.iommu.enable="1"   (Intel VT-d)   or
#       hw.vmm.amdvi.enable="1"  (AMD-Vi)
#     and needs a REBOOT to take effect. IOMMU (VT-d/AMD-Vi) must be enabled
#     in firmware, and the passed-through device must support MSI.
#
# WHAT THIS SCRIPT DELIBERATELY DOES **NOT** FAKE:
#
#   Building a real Linux kernel .apk the "Alpine way" requires `abuild` and
#   Alpine's own musl toolchain -- a full kernel compile is a much bigger ask
#   of the Linuxulator than the single `apk` invocation the wifibox-alpine
#   port itself relies on, and there is no solid basis for claiming that
#   works reliably. So the actual kernel *compilation* is delegated to a
#   real or virtual Alpine Linux box via a generated companion script
#   (see generate_alpine_builder_script / build-kernel-on-alpine.sh). This
#   script automates everything else: package installation, loader.conf,
#   PCI device discovery, resolving/downloading/verifying the kernel.org
#   source, staging the base Alpine package set, rebuilding the guest image
#   once you hand back a custom kernel .apk, backups, and verification.
#
#   The current upstream Makefiles explicitly agree on GUEST_ROOT =
#   ${PREFIX}/share/wifibox. The script still re-discovers and validates the
#   path from the installed wifibox core script before rebuilding so a custom
#   install is not silently overwritten at the wrong location.
#
# USAGE
#   ./wifibox-kernel-upgrade.sh <command> [args]
#   ./wifibox-kernel-upgrade.sh help
#
# Run as root. Every destructive step backs up what it is about to change
# to <path>.bak.<timestamp> first, and no reboot is ever performed without
# an explicit interactive "yes" (or WIFIBOX_ASSUME_YES=1).
# =============================================================================

set -eu

# --------------------------------------------------------------------------
# Globals (override any of these via the environment)
# --------------------------------------------------------------------------
SCRIPT_NAME=$(basename "$0")
TS=$(date +%Y%m%d-%H%M%S)

PREFIX="${PREFIX:-/usr/local}"
LOCALBASE="${LOCALBASE:-/usr/local}"
GUEST_ROOT_OVERRIDE="${GUEST_ROOT:-}"

LOG_DIR="/var/log"
LOG_FILE="${LOG_DIR}/wifibox-kernel-upgrade.log"
WIFIBOX_LOG_PATH="/var/log/wifibox.log"

WORKDIR="${WIFIBOX_UPGRADE_WORKDIR:-/root/wifibox-kernel-upgrade}"
TARGET_KERNEL_VERSION="${TARGET_KERNEL_VERSION:-}"   # blank == auto-detect latest stable
WIFIBOX_ASSUME_YES="${WIFIBOX_ASSUME_YES:-0}"
WIFIBOX_PORTS_DIR="${WIFIBOX_PORTS_DIR:-/usr/ports/net/wifibox-alpine}"
WIFIBOX_KERNEL_PACKAGE="${WIFIBOX_KERNEL_PACKAGE:-linux-wifibox}"
WIFIBOX_KERNEL_LOCALVERSION="${WIFIBOX_KERNEL_LOCALVERSION:--wifibox}"
WIFIBOX_WIFI_DRIVERS="${WIFIBOX_WIFI_DRIVERS:-IWLWIFI IWLMVM MT76_CORE MT7921E MT7925E ATH10K ATH10K_PCI ATH11K ATH11K_PCI ATH12K ATH12K_PCI RTW88 RTW89 RTW89_PCI BRCMFMAC BRCMFMAC_PCIE}"
ALPINE_WIFI_FIRMWARE_PACKAGE="${ALPINE_WIFI_FIRMWARE_PACKAGE:-}"

LOADER_CONF="/boot/loader.conf"

# --------------------------------------------------------------------------
# Logging helpers -- ALWAYS write to stderr + the log file, never stdout,
# so functions that "return" a value via command substitution stay clean.
# --------------------------------------------------------------------------
log() {
    # $1 = level, $2 = message
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" | tee -a "$LOG_FILE" >&2
}
info() { log INFO  "$1"; }
warn() { log WARN  "$1"; }
err()  { log ERROR "$1"; }
die()  { err "$1"; exit 1; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# --------------------------------------------------------------------------
# Small safety utilities
# --------------------------------------------------------------------------
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "This script must run as root (e.g.: sudo $0 $*)."
    fi
}

check_freebsd() {
    if [ "$(uname -s)" != "FreeBSD" ]; then
        die "This script targets a FreeBSD host only (found: $(uname -s))."
    fi
    info "Host: $(uname -sr)"
}

backup_path() {
    # Copies file or directory $1 to $1.bak.<timestamp> if it exists.
    src="$1"
    if [ -e "$src" ]; then
        dst="${src}.bak.${TS}"
        if [ -d "$src" ]; then
            cp -a "$src" "$dst" || die "Backup of directory $src failed; aborting before making changes."
        else
            cp -p "$src" "$dst" || die "Backup of $src failed; aborting before making changes."
        fi
        info "Backed up $src -> $dst"
        printf '%s\n' "$dst"
    else
        info "Nothing to back up at $src yet (does not exist)."
        printf '\n'
    fi
}

confirm() {
    # $1 = prompt. Returns 0 (yes) or 1 (no). WIFIBOX_ASSUME_YES=1 skips the prompt.
    if [ "$WIFIBOX_ASSUME_YES" = "1" ]; then
        return 0
    fi
    printf '%s [y/N] ' "$1" >&2
    read -r reply
    case "$reply" in
        [Yy]*) return 0 ;;
        *) return 1 ;;
    esac
}

check_disk_space() {
    # $1 = path, $2 = minimum required MB
    path="$1"; min_mb="$2"
    avail_kb=$(df -Pk "$path" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "${avail_kb:-}" ]; then
        avail_mb=$((avail_kb / 1024))
        if [ "$avail_mb" -lt "$min_mb" ]; then
            warn "Only ${avail_mb}MB free under $path; a kernel source tree + guest image rebuild wants a few GB. Consider freeing space."
        fi
    fi
}

# ==========================================================================
# STEP 1: Host-side installation
# ==========================================================================

detect_cpu_vendor() {
    # Prints "intel", "amd" or "unknown" on stdout.
    model=$(sysctl -n hw.model 2>/dev/null) || model=""
    case "$model" in
        *Intel*) printf 'intel\n'; return ;;
        *AMD*)   printf 'amd\n'; return ;;
    esac
    if dmesg 2>/dev/null | grep -q "AuthenticAMD"; then
        printf 'amd\n'
    elif dmesg 2>/dev/null | grep -q "GenuineIntel"; then
        printf 'intel\n'
    else
        printf 'unknown\n'
    fi
}

enable_linuxulator() {
    info "Enabling the Linuxulator (needed to build net/wifibox-alpine, which runs Linux's apk tool on the host)..."
    sysrc linux_enable="YES" >/dev/null 2>&1 || warn "Could not set linux_enable in rc.conf via sysrc."
    if kldstat -q -m linux64 || kldstat -q -m linux; then
        info "Linux compatibility module already loaded."
    else
        if kldload linux64 2>/dev/null || kldload linux 2>/dev/null; then
            info "Linux compatibility module loaded."
        else
            warn "Could not load a Linux compatibility kernel module (linux64/linux). Building wifibox-alpine from ports will likely fail without it."
        fi
    fi
}

install_wifibox_from_ports() {
    info "=== Falling back to the Ports Collection for wifibox ==="
    if [ ! -d /usr/ports/net/wifibox ]; then
        warn "/usr/ports/net/wifibox not found."
        if have_cmd git; then
            warn "Fetch a ports tree first, e.g.: git clone --depth 1 https://git.FreeBSD.org/ports.git /usr/ports"
        fi
        die "Ports Collection missing/incomplete; install or refresh it and re-run 'install'."
    fi

    # Confirmed build dependencies for net/wifibox-alpine per upstream docs.
    pkg install -y gtar patchelf squashfs-tools-ng mtools \
        || die "Failed to install wifibox-alpine build dependencies."
    enable_linuxulator

    ( cd /usr/ports/net/wifibox-alpine && make install clean ) \
        || die "Building net/wifibox-alpine from ports failed."
    ( cd /usr/ports/net/wifibox-core && make install clean ) \
        || die "Building net/wifibox-core from ports failed."
    ( cd /usr/ports/net/wifibox && make install clean ) \
        || die "Building the net/wifibox metaport failed."
}

install_prerequisites() {
    info "=== Installing host-side prerequisites ==="
    if ! have_cmd pkg; then
        die "pkg(8) not found. Bootstrap it first: /usr/sbin/pkg bootstrap"
    fi

    info "Refreshing the pkg catalogue..."
    pkg update -q || warn "pkg update reported a problem; continuing with the existing catalogue."

    # shellcheck disable=SC2086
    PKG_LIST="sysutils/bhyve-firmware sysutils/grub2-bhyve net/socat"
    info "Installing prerequisites: $PKG_LIST"
    # shellcheck disable=SC2086
    pkg install -y $PKG_LIST || die "Failed to install prerequisite packages."

    info "Installing the wifibox metaport (pulls in wifibox-core + wifibox-alpine)..."
    if pkg install -y wifibox; then
        info "wifibox installed from binary packages."
    else
        warn "No binary package for wifibox (common for small/niche ports, or if firmware licensing blocks redistribution). Falling back to the Ports Collection."
        install_wifibox_from_ports
    fi

    enable_linuxulator

    info "Prerequisite installation complete."
    warn "wifibox is not started automatically here. It needs the loader.conf"
    warn "passthrough configuration (see 'configure-loader') and a reboot"
    warn "before 'service wifibox start' can actually claim the wireless card."
}

# ==========================================================================
# STEP 1b: Host bhyve PCI-passthrough configuration (interactive, safe)
# ==========================================================================

list_candidate_wifi_devices() {
    have_cmd pciconf || { warn "pciconf(8) not found."; return 0; }
    pciconf -lv 2>/dev/null | grep -B4 -E 'class[[:space:]]*=[[:space:]]*network' || true
}

check_iommu_capability() {
    info "Checking IOMMU capability (required for PCI passthrough)..."
    if have_cmd acpidump; then
        if acpidump -t 2>/dev/null | grep -q DMAR; then
            info "DMAR ACPI table present (Intel VT-d hardware support looks OK)."
        else
            warn "No DMAR ACPI table found. On Intel systems this usually means VT-d"
            warn "is disabled in firmware (or unsupported); enable it in the BIOS/UEFI."
            warn "AMD systems use AMD-Vi/IOMMU instead and won't show a DMAR table."
        fi
    else
        warn "acpidump(8) not available; skipping the IOMMU table check."
    fi
}

configure_loader_conf() {
    info "=== Configuring /boot/loader.conf for bhyve PCI passthrough ==="
    backup_path "$LOADER_CONF" >/dev/null

    check_iommu_capability

    printf '\nCandidate PCI network controllers:\n\n' >&2
    list_candidate_wifi_devices
    printf '\n' >&2

    printf 'Enter your wireless card as BUS/SLOT/FUNC (e.g. 3/0/0), or leave blank to skip: ' >&2
    read -r pptid
    if [ -z "$pptid" ]; then
        warn "Skipping pptdevs configuration. Set it manually in $LOADER_CONF later, e.g.: pptdevs=\"3/0/0\""
        return 0
    fi

    bus=$(printf '%s' "$pptid" | cut -d/ -f1)
    slot=$(printf '%s' "$pptid" | cut -d/ -f2)
    func=$(printf '%s' "$pptid" | cut -d/ -f3)
    if have_cmd pciconf; then
        msi_info=""
        msi_info=$(pciconf -lc "pci0:${bus}:${slot}:${func}" 2>/dev/null | grep -i MSI) || true
        if [ -z "$msi_info" ]; then
            warn "Could not confirm MSI/MSI-X capability on pci0:${bus}:${slot}:${func}."
            warn "bhyve passthrough REQUIRES the device to support MSI; double-check with:"
            warn "  pciconf -lc pci0:${bus}:${slot}:${func}"
        else
            info "MSI capability confirmed: $msi_info"
        fi
    fi

    vendor=$(detect_cpu_vendor)
    iommu_line=""
    case "$vendor" in
        intel) iommu_line='hw.vmm.iommu.enable="1"' ;;
        amd)   iommu_line='hw.vmm.amdvi.enable="1"' ;;
        *)
            warn "Could not auto-detect CPU vendor. Add ONE of the following to"
            warn "$LOADER_CONF by hand: hw.vmm.iommu.enable=\"1\" (Intel) or"
            warn "hw.vmm.amdvi.enable=\"1\" (AMD)."
            ;;
    esac

    {
        printf '\n# --- added by %s on %s for wifibox PCI passthrough ---\n' "$SCRIPT_NAME" "$(date)"
        printf 'vmm_load="YES"\n'
        [ -n "$iommu_line" ] && printf '%s\n' "$iommu_line"
        printf 'pptdevs="%s"\n' "$pptid"
        printf '# --- end wifibox block ---\n'
    } >> "$LOADER_CONF"

    info "Wrote passthrough settings to $LOADER_CONF."
    warn "A REBOOT is required before this takes effect."
    warn "Known issue to watch for: some 14.3-RELEASE Intel hosts hit a VMM IOMMU"
    warn "init regression (upstream PR 290155) where ppt attaches but the VMM"
    warn "IOMMU subsystem fails to come up; check FreeBSD errata if bhyve start fails."

    if confirm "Reboot now to apply the loader.conf changes?"; then
        info "Rebooting..."
        reboot
    else
        info "Remember to reboot before the first 'service wifibox start'."
    fi
}

# ==========================================================================
# STEP 2: Locating the installed wifibox guest files
# ==========================================================================

locate_wifibox_paths() {
    CONFDIR="${PREFIX}/etc/wifibox"
    GUEST_ROOT="$GUEST_ROOT_OVERRIDE"

    # Prefer the value compiled into the installed wifibox(8) launcher. This
    # is the same value that net/wifibox-core uses when it starts bhyve.
    if [ -z "$GUEST_ROOT" ] && [ -f "$PREFIX/sbin/wifibox" ]; then
        f=$(sed -n 's/^GUEST_ROOT=\(.*\)$/\1/p' "$PREFIX/sbin/wifibox" | head -n1) || true
        if [ -n "$f" ]; then
            f=$(printf '%s' "$f" | sed 's/^"//; s/"$//') || true
            [ -n "$f" ] && GUEST_ROOT="$f"
        fi
    fi

    if [ -z "$GUEST_ROOT" ] && have_cmd pkg; then
        f=$(pkg info -l wifibox-alpine 2>/dev/null | grep -m1 -E '/(esp\.img|root\.img)$') || true
        [ -n "$f" ] && GUEST_ROOT=$(dirname "$f")
    fi
    if [ -z "$GUEST_ROOT" ]; then
        f=$(find "$PREFIX" -maxdepth 8 \( -iname 'esp.img' -o -iname 'root.img' \) 2>/dev/null | head -n1) || true
        [ -n "$f" ] && GUEST_ROOT=$(dirname "$f")
    fi

    if [ -z "$GUEST_ROOT" ]; then
        warn "Could not automatically locate the wifibox guest files."
        warn "Set GUEST_ROOT=/path/to/guest/dir in the environment and re-run."
    elif [ ! -f "$GUEST_ROOT/esp.img" ] || [ ! -f "$GUEST_ROOT/root.img" ]; then
        warn "Located GUEST_ROOT=$GUEST_ROOT, but esp.img and/or root.img are missing."
        warn "Check the installation or set GUEST_ROOT explicitly before rebuilding."
    else
        info "Guest files located at: $GUEST_ROOT"
        info "Guest EFI image: $GUEST_ROOT/esp.img"
        info "Guest root image: $GUEST_ROOT/root.img"
    fi
    export GUEST_ROOT CONFDIR
}

# ==========================================================================
# STEP 3: Resolve the target kernel version (>= 7.1, "latest stable mainline")
# ==========================================================================

http_get() {
    # $1 = URL. Prints body to stdout, empty on failure. Never trips set -e.
    url="$1"
    if have_cmd fetch; then
        fetch -qo - "$url" 2>/dev/null || true
    elif have_cmd curl; then
        curl -fsSL "$url" 2>/dev/null || true
    else
        printf ''
    fi
}

http_download() {
    # $1 = URL, $2 = destination path.
    url="$1"; dest="$2"
    if have_cmd fetch; then
        fetch -o "$dest" "$url"
    elif have_cmd curl; then
        curl -fL -o "$dest" "$url"
    else
        die "Neither fetch(1) nor curl(1) is available to download $url"
    fi
}

resolve_target_kernel_version() {
    if [ -n "$TARGET_KERNEL_VERSION" ]; then
        info "Using operator-specified kernel version: $TARGET_KERNEL_VERSION"
        return 0
    fi

    info "Querying kernel.org for the latest stable mainline release..."
    json=$(http_get "https://www.kernel.org/releases.json")

    if [ -n "$json" ] && have_cmd jq; then
        TARGET_KERNEL_VERSION=$(printf '%s' "$json" | jq -r '.releases[] | select(.moniker=="stable") | .version' 2>/dev/null | sort -V | tail -n1) || true
    fi
    if [ -z "$TARGET_KERNEL_VERSION" ] && [ -n "$json" ]; then
        # Dependency-free fallback parser: split the JSON on commas and look
        # for a "version" key following a "moniker":"stable" key.
        TARGET_KERNEL_VERSION=$(printf '%s' "$json" | tr ',' '\n' | \
            awk -F'"' '/"moniker"/{m=$4} /"version"/{if (m=="stable") {print $4; exit}}') || true
    fi

    if [ -z "$TARGET_KERNEL_VERSION" ]; then
        die "Could not auto-detect the latest stable kernel from kernel.org. Set TARGET_KERNEL_VERSION=X.Y.Z (>= 7.1) and re-run."
    fi

    info "Resolved latest stable mainline kernel: $TARGET_KERNEL_VERSION"

    if ! printf '%s' "$TARGET_KERNEL_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        die "Resolved kernel version '$TARGET_KERNEL_VERSION' is not a plain X.Y.Z release."
    fi

    kmajor=$(printf '%s' "$TARGET_KERNEL_VERSION" | cut -d. -f1)
    kminor=$(printf '%s' "$TARGET_KERNEL_VERSION" | cut -d. -f2)
    if [ "$kmajor" -lt 7 ] || { [ "$kmajor" -eq 7 ] && [ "$kminor" -lt 1 ]; }; then
        die "Target kernel $TARGET_KERNEL_VERSION is below the requested Linux 7.1 baseline."
    fi
}

fetch_kernel_source() {
    resolve_target_kernel_version
    mkdir -p "$WORKDIR/kernel-src"
    check_disk_space "$WORKDIR" 4000

    kmajor=$(printf '%s' "$TARGET_KERNEL_VERSION" | cut -d. -f1)
    tarball="linux-${TARGET_KERNEL_VERSION}.tar.xz"
    url="https://cdn.kernel.org/pub/linux/kernel/v${kmajor}.x/${tarball}"
    dest="$WORKDIR/kernel-src/$tarball"

    if [ -f "$dest" ]; then
        info "$tarball already present, skipping download."
    else
        info "Downloading $url"
        http_download "$url" "$dest" || die "Download failed: $url"
    fi

    # kernel.org tarballs ship with a detached PGP signature rather than a
    # plain checksum file. Best-effort: fetch the .sign file so it is at
    # least available for a manual `gpg --verify` before anything as
    # privileged as a kernel build trusts this tree.
    sig_url="https://cdn.kernel.org/pub/linux/kernel/v${kmajor}.x/linux-${TARGET_KERNEL_VERSION}.tar.sign"
    sig_dest="$WORKDIR/kernel-src/linux-${TARGET_KERNEL_VERSION}.tar.sign"
    if http_download "$sig_url" "$sig_dest" 2>/dev/null; then
        info "Detached signature saved to $sig_dest."
        info "Verify with: xz -dk $tarball && gpg --verify $(basename "$sig_dest") linux-${TARGET_KERNEL_VERSION}.tar"
        info "(import the kernel.org release-signing keys first if you have not already)"
    else
        warn "Could not fetch the detached signature; verify $tarball manually before trusting it."
    fi

    if have_cmd sha256; then
        info "sha256 of $tarball: $(sha256 -q "$dest" 2>/dev/null || true)"
    fi
}

# ==========================================================================
# STEP 4: Generate the companion Alpine-side kernel build script
#
# abuild needs Alpine's own musl toolchain and a real Linux kernel build
# environment; that is a much larger ask of the Linuxulator than the single
# `apk` invocation wifibox-alpine's own port build relies on, so this part
# is intentionally NOT run on the FreeBSD host. Run the generated script on
# a spare Alpine machine, an Alpine VM/container, or a throwaway bhyve/qemu
# Alpine guest -- anywhere with a genuine Alpine userland.
# ==========================================================================

generate_alpine_builder_script() {
    resolve_target_kernel_version
    mkdir -p "$WORKDIR"
    out="$WORKDIR/build-kernel-on-alpine.sh"
    kmajor=$(printf '%s' "$TARGET_KERNEL_VERSION" | cut -d. -f1)

    cat > "$out" <<'EOF_BUILDER'
#!/bin/sh
# ---------------------------------------------------------------------------
# build-kernel-on-alpine.sh  (generated by wifibox-kernel-upgrade.sh)
#
# RUN THIS ON A REAL ALPINE LINUX SYSTEM -- a spare box, an Alpine VM/
# container, or a throwaway bhyve/qemu Alpine guest. Do NOT run it on the
# FreeBSD host: it needs Alpine's own musl toolchain and abuild.
#
# It builds a self-contained Alpine .apk kernel package from a vanilla
# kernel.org tarball (Linux @@KERNEL_VERSION@@) and installs the kernel as:
#
#   /boot/vmlinuz-wifibox
#   /lib/modules/<kernel-release>/
#
# That layout is deliberate: wifibox-alpine only needs a bootable EFI-stub
# kernel plus a matching module tree. The FreeBSD-side rebuild then inserts
# this .apk into the guest image in place of linux-lts/linux-edge.
# ---------------------------------------------------------------------------
set -eu

KERNEL_VERSION="@@KERNEL_VERSION@@"
KMAJOR="@@KMAJOR@@"
KERNEL_PACKAGE="@@KERNEL_PACKAGE@@"
KERNEL_LOCALVERSION="@@KERNEL_LOCALVERSION@@"
BUILD_ROOT="${WIFIBOX_KERNEL_BUILD_ROOT:-$HOME/wifibox-kernel-build}"
DRIVER_LIST="${WIFIBOX_WIFI_DRIVERS:-@@DRIVER_LIST@@}"

run_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v doas >/dev/null 2>&1; then
        doas "$@"
    else
        sudo "$@"
    fi
}

echo "==> Installing Alpine kernel build dependencies"
run_root apk add --no-cache \
    alpine-sdk abuild build-base bc bison flex \
    elfutils-dev openssl-dev perl \
    linux-headers ncurses-dev cpio tar xz \
    kmod git wget
echo "==> Checking for an abuild signing key"
if [ ! -f "$HOME/.abuild/abuild.conf" ]; then
    abuild-keygen -a -i -n
fi

mkdir -p "$BUILD_ROOT"
cd "$BUILD_ROOT"

tarball="linux-${KERNEL_VERSION}.tar.xz"
url="https://cdn.kernel.org/pub/linux/kernel/v${KMAJOR}.x/${tarball}"
distfile="$BUILD_ROOT/$tarball"

if [ ! -f "$distfile" ]; then
    echo "==> Downloading $url"
    wget -O "$distfile" "$url"
fi

echo "==> Extracting Linux $KERNEL_VERSION"
rm -rf "linux-${KERNEL_VERSION}"
tar -xf "$distfile"

SRC="$BUILD_ROOT/linux-${KERNEL_VERSION}"
PKGROOT="$BUILD_ROOT/package-root"
PKGDIR="$BUILD_ROOT/aports"
rm -rf "$PKGROOT" "$PKGDIR"
mkdir -p "$PKGROOT" "$PKGDIR"
cd "$SRC"

echo "==> Selecting a baseline kernel configuration"
if [ -f /boot/config-lts ]; then
    cp /boot/config-lts "$SRC/.config"
elif [ -f /boot/config-virt ]; then
    cp /boot/config-virt "$SRC/.config"
else
    make defconfig
fi

echo "==> Applying wifibox/bhyve requirements"
./scripts/config --enable CONFIG_EFI
./scripts/config --enable CONFIG_EFI_STUB
./scripts/config --enable CONFIG_MODULES
./scripts/config --enable CONFIG_DEVTMPFS
./scripts/config --enable CONFIG_DEVTMPFS_MOUNT
./scripts/config --enable CONFIG_SQUASHFS
./scripts/config --enable CONFIG_VIRTIO
./scripts/config --enable CONFIG_VIRTIO_PCI
./scripts/config --enable CONFIG_VIRTIO_BLK
./scripts/config --enable CONFIG_VIRTIO_NET
./scripts/config --enable CONFIG_NET_9P
./scripts/config --enable CONFIG_NET_9P_VIRTIO
./scripts/config --enable CONFIG_SERIAL_8250
./scripts/config --enable CONFIG_SERIAL_8250_CONSOLE
./scripts/config --enable CONFIG_PROC_FS
./scripts/config --enable CONFIG_SYSFS
./scripts/config --enable CONFIG_TMPFS
./scripts/config --enable CONFIG_FW_LOADER
./scripts/config --module CONFIG_CFG80211
./scripts/config --module CONFIG_MAC80211
./scripts/config --set-str CONFIG_LOCALVERSION "$KERNEL_LOCALVERSION"

# Avoid making pahole/BTF a hard dependency for this appliance build.
./scripts/config --disable CONFIG_DEBUG_INFO_BTF
./scripts/config --disable CONFIG_DEBUG_INFO_BTF_MODULES
./scripts/config --disable CONFIG_DEBUG_INFO

for driver in $DRIVER_LIST; do
    symbol="CONFIG_${driver}"
    if grep -Rqs --exclude-dir=.git --exclude='*.o' --exclude='*.cmd' "^[[:space:]]*config[[:space:]]${driver}[[:space:]]*$" drivers sound net fs 2>/dev/null; then
        echo "==> Enabling module $symbol"
        ./scripts/config --module "$symbol"
    else
        echo "==> WARNING: $symbol is not present in Linux $KERNEL_VERSION; skipping"
    fi
done

echo "==> Resolving dependent Kconfig changes"
make olddefconfig

echo "==> Building Linux $KERNEL_VERSION"
make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)" bzImage modules

release="$(make -s kernelrelease)"
echo "==> Kernel release: $release"

echo "==> Installing kernel and modules into the package root"
mkdir -p "$PKGROOT/boot" "$PKGROOT/lib"
install -m 0644 arch/x86/boot/bzImage "$PKGROOT/boot/vmlinuz-wifibox"
make modules_install INSTALL_MOD_PATH="$PKGROOT"
if [ ! -d "$PKGROOT/lib/modules/$release" ]; then
    echo "ERROR: modules_install did not create $PKGROOT/lib/modules/$release" >&2
    exit 1
fi

# Ensure the kernel package contains the matching dependency metadata even
# when modules_install was run without the distro's normal kernel packaging
# helpers.
depmod -b "$PKGROOT" "$release"

echo "==> Creating a minimal Alpine APKBUILD"
cd "$PKGDIR"
cat > APKBUILD <<EOF_APKBUILD
pkgname=$KERNEL_PACKAGE
pkgver=$KERNEL_VERSION
pkgrel=0
pkgdesc="Linux kernel for FreeBSD wifibox"
url="https://www.kernel.org/"
arch="x86_64"
license="GPL-2.0-only"
options="!check"
source=""

package() {
    mkdir -p "\$pkgdir"
    cp -a "$PKGROOT/boot" "\$pkgdir/"
    cp -a "$PKGROOT/lib" "\$pkgdir/"
}
EOF_APKBUILD

echo "==> Building $KERNEL_PACKAGE-$KERNEL_VERSION-r0.apk"
abuild checksum
abuild -r

apk_file=$(find "$HOME/packages" -type f -name "${KERNEL_PACKAGE}-${KERNEL_VERSION}-r0.apk" 2>/dev/null | head -n1)
if [ -z "$apk_file" ]; then
    echo "ERROR: abuild completed but no ${KERNEL_PACKAGE}-${KERNEL_VERSION}-r0.apk was found under \$HOME/packages" >&2
    exit 1
fi

echo "==> Built kernel package:"
echo "$apk_file"
echo "==> Copy this .apk to the FreeBSD host package staging directory"
echo "    and run: wifibox-kernel-upgrade.sh build-guest"
EOF_BUILDER

    sed -i '' \
        -e "s/@@KERNEL_VERSION@@/${TARGET_KERNEL_VERSION}/g" \
        -e "s/@@KMAJOR@@/${kmajor}/g" \
        -e "s/@@KERNEL_PACKAGE@@/${WIFIBOX_KERNEL_PACKAGE}/g" \
        -e "s/@@KERNEL_LOCALVERSION@@/${WIFIBOX_KERNEL_LOCALVERSION}/g" \
        -e "s/@@DRIVER_LIST@@/${WIFIBOX_WIFI_DRIVERS}/g" \
        "$out"
    chmod +x "$out"

    info "Alpine kernel builder script written: $out"
    info "It now builds the complete ${WIFIBOX_KERNEL_PACKAGE}-${TARGET_KERNEL_VERSION}.apk automatically on Alpine."
    info "Copy that .apk to $WORKDIR/packages and run '$SCRIPT_NAME build-guest'."
}

# ==========================================================================
# STEP 5: Stage the base Alpine package set the guest image needs
#
# This is a best-effort MINIMUM starter set fetched with apk/apk.static
# under the Linuxulator. It is not a guaranteed-complete replacement for
# whatever your current wifibox-alpine build already bundles (wpa_supplicant
# vs hostapd, a DHCP client, iproute2, the firmware set for your chipset,
# etc.) -- compare and extend it before rebuilding the guest image.
# ==========================================================================

stage_base_alpine_packages() {
    info "=== Staging the current wifibox Alpine package set ==="
    pkgdir="$WORKDIR/packages"
    mkdir -p "$pkgdir"

    enable_linuxulator

    if [ -f "$WIFIBOX_PORTS_DIR/Makefile" ]; then
        info "Using the current FreeBSD wifibox-alpine port as the package-set authority: $WIFIBOX_PORTS_DIR"

        ( cd "$WIFIBOX_PORTS_DIR" && make fetch ) \
            || die "Could not fetch the current wifibox-alpine package set."

        distdir=$(make -C "$WIFIBOX_PORTS_DIR" -V DISTDIR 2>/dev/null) \
            || die "Could not determine the wifibox-alpine DISTDIR."

        apk_files=$(make -C "$WIFIBOX_PORTS_DIR" -V _APK_FILES 2>/dev/null) \
            || die "Could not determine the wifibox-alpine Alpine package file list."

        staged=0
        for apk in $apk_files; do
            [ -f "$apk" ] || continue
            base=$(basename "$apk")
            case "$base" in
                linux-lts-*.apk|linux-edge-*.apk|\
                rtw88-*.apk|rtw88-edge-*.apk|\
                rtw89-*.apk|rtw89-edge-*.apk|\
                rtl8821ce-*.apk|rtl8821ce-edge-*.apk|\
                broadcom-wl-*.apk|broadcom-wl-edge-*.apk)
                    info "Skipping kernel-coupled package $base; the custom 7.x kernel replaces it."
                    ;;
                *)
                    cp -p "$apk" "$pkgdir/$base"
                    staged=$((staged + 1))
                    ;;
            esac
        done

        if [ "$staged" -eq 0 ]; then
            die "The current wifibox-alpine port did not yield any usable Alpine .apk files in $distdir."
        fi

        info "Staged $staged Alpine userland package(s) from the current wifibox-alpine port."
        warn "Kernel-coupled out-of-tree packages were intentionally omitted because their ABI must match the new kernel."
        warn "The port's own firmware sources and guest configuration will be applied during 'build-guest'."

        if [ -n "$ALPINE_WIFI_FIRMWARE_PACKAGE" ]; then
            warn "ALPINE_WIFI_FIRMWARE_PACKAGE is set to '$ALPINE_WIFI_FIRMWARE_PACKAGE', but the current wifibox-alpine port manages firmware itself; no extra APK is forced."
        fi
        return 0
    fi

    warn "$WIFIBOX_PORTS_DIR is not present; falling back to the minimal bootstrap package set."
    apk_bin=""
    if have_cmd apk.static; then
        apk_bin="apk.static"
    elif have_cmd apk; then
        apk_bin="apk"
    fi

    if [ -z "$apk_bin" ]; then
        warn "No apk/apk.static binary on this host."
        warn "The full current wifibox-alpine port is required for a production guest rebuild."
        warn "Install/refresh /usr/ports first, then re-run 'prepare-kernel'."
        return 0
    fi

    mirror="https://dl-cdn.alpinelinux.org/alpine/latest-stable"
    base_packages="alpine-baselayout busybox openrc"
    info "Fetching a minimal base set with $apk_bin (runs under the Linuxulator)..."
    # shellcheck disable=SC2086
    "$apk_bin" fetch \
        --repository "${mirror}/main" \
        --repository "${mirror}/community" \
        --allow-untrusted \
        --output "$pkgdir" \
        $base_packages || warn "apk fetch reported problems; inspect $pkgdir by hand."

    info "Base packages staged in: $pkgdir"
    warn "This fallback set is not sufficient to replace a production wifibox image."
}

fetch_alpine_minirootfs() {
    # Prints the path to a verified minirootfs tarball on stdout.
    mirror="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/x86_64"
    dest_dir="$WORKDIR/alpine"
    mkdir -p "$dest_dir"

    yaml=$(http_get "${mirror}/latest-releases.yaml")
    fname=""
    if [ -n "$yaml" ]; then
        fname=$(printf '%s\n' "$yaml" | awk '/file:/ && /minirootfs/ {print $2; exit}') || true
    fi
    if [ -z "$fname" ]; then
        warn "Could not parse latest-releases.yaml; falling back to a directory listing."
        listing=$(http_get "${mirror}/")
        fname=$(printf '%s\n' "$listing" | grep -o 'alpine-minirootfs-[0-9.]*-x86_64\.tar\.gz' | sort -V | tail -n1) || true
    fi
    if [ -z "$fname" ]; then
        err "Unable to determine the current Alpine minirootfs filename."
        return 1
    fi

    dest="$dest_dir/$fname"
    if [ ! -f "$dest" ]; then
        info "Downloading Alpine minirootfs: $fname"
        http_download "${mirror}/${fname}" "$dest" || { err "minirootfs download failed"; return 1; }
    fi

    sumfile="$dest_dir/${fname}.sha512"
    http_download "${mirror}/${fname}.sha512" "$sumfile" 2>/dev/null || true
    if [ -s "$sumfile" ] && have_cmd sha512; then
        expected=$(awk '{print $1}' "$sumfile")
        actual=$(sha512 -q "$dest" 2>/dev/null) || true
        if [ "$expected" != "$actual" ]; then
            err "Checksum mismatch on $fname -- refusing to use a corrupted/tampered download."
            return 1
        fi
        info "Checksum verified for $fname."
    else
        warn "Could not verify the minirootfs checksum; proceeding anyway."
    fi

    printf '%s\n' "$dest"
}

# ==========================================================================
# STEP 6: Rebuild the guest image with the custom package set
# ==========================================================================

rebuild_guest_image() {
    packages_dir="${1:-$WORKDIR/packages}"

    if [ ! -d "$packages_dir" ]; then
        die "Package directory '$packages_dir' does not exist. Run 'prepare-kernel' first."
    fi

    kernel_apk=$(find "$packages_dir" -maxdepth 1 -type f -name "${WIFIBOX_KERNEL_PACKAGE}-*.apk" 2>/dev/null | sort -V | tail -n1) || true
    if [ -z "$kernel_apk" ]; then
        die "No ${WIFIBOX_KERNEL_PACKAGE}-*.apk kernel package found in $packages_dir. Build one with the generated Alpine builder first."
    fi

    info "Custom kernel package selected: $kernel_apk"

    kernel_pkg_version=$(tar -xOf "$kernel_apk" .PKGINFO 2>/dev/null | sed -n 's/^pkgver = //p' | head -n1) || true
    [ -n "$kernel_pkg_version" ] || warn "Could not read pkgver from $kernel_apk; continuing because the package filename identifies the artifact."

    info "Checking that the custom APK contains both the EFI-stub kernel and a matching module tree..."
    if ! tar -tf "$kernel_apk" 2>/dev/null | grep -q '^boot/vmlinuz-wifibox$'; then
        die "The custom kernel APK does not contain boot/vmlinuz-wifibox."
    fi
    module_path=$(tar -tf "$kernel_apk" 2>/dev/null | sed -n 's#^lib/modules/\([^/]*/\).*#\1#p' | head -n1) || true
    if [ -z "$module_path" ]; then
        die "The custom kernel APK contains no /lib/modules/<release>/ tree."
    fi
    info "Custom kernel module release: $module_path"

    locate_wifibox_paths
    old_guest_root="$GUEST_ROOT"
    if [ -z "$old_guest_root" ] || [ ! -d "$old_guest_root" ]; then
        die "Could not validate the current wifibox guest root. Set GUEST_ROOT explicitly before running 'build-guest'."
    fi
    if [ ! -f "$old_guest_root/esp.img" ] || [ ! -f "$old_guest_root/root.img" ]; then
        die "Expected current guest files $old_guest_root/esp.img and $old_guest_root/root.img were not both found."
    fi

    # Back up the complete guest directory before the port replaces either
    # image. This keeps esp.img/root.img as a matched rollback pair.
    backup_path "$old_guest_root" >/dev/null

    check_disk_space "$WORKDIR" 4000
    check_disk_space "$old_guest_root" 2000

    if [ ! -f "$WIFIBOX_PORTS_DIR/Makefile" ]; then
        die "The current FreeBSD wifibox-alpine port is required for the final guest rebuild: $WIFIBOX_PORTS_DIR"
    fi

    info "Refreshing the current wifibox-alpine port sources and package distfiles..."
    ( cd "$WIFIBOX_PORTS_DIR" && make fetch ) \
        || die "Fetching wifibox-alpine distfiles failed."

    apk_files=$(make -C "$WIFIBOX_PORTS_DIR" -V _APK_FILES 2>/dev/null) \
        || die "Could not determine the wifibox-alpine package file list."

    filtered_apks=""
    for apk in $apk_files; do
        [ -f "$apk" ] || die "Required Alpine package is missing after fetch: $apk"
        base=$(basename "$apk")
        case "$base" in
            linux-lts-*.apk|linux-edge-*.apk|\
            rtw88-*.apk|rtw88-edge-*.apk|\
            rtw89-*.apk|rtw89-edge-*.apk|\
            rtl8821ce-*.apk|rtl8821ce-edge-*.apk|\
            broadcom-wl-*.apk|broadcom-wl-edge-*.apk)
                info "Replacing kernel-coupled package $base with $kernel_apk"
                ;;
            *)
                filtered_apks="${filtered_apks}${filtered_apks:+
}$apk"
                ;;
        esac
    done

    filtered_apks="${filtered_apks} ${kernel_apk}"

    info "Rebuilding the guest with the current wifibox-alpine port recipe."
    info "The operation replaces the stock kernel package, but preserves the current"
    info "wpa_supplicant/hostapd, networking, UDS passthrough, firmware, and service layout."

    # shellcheck disable=SC2086
    if ( cd "$WIFIBOX_PORTS_DIR" && \
        make install _APK_FILES="$filtered_apks" \
            PREFIX="$PREFIX" \
            LOCALBASE="$LOCALBASE" \
            ${FIRMWARE_FILES:+FIRMWARE_FILES="$FIRMWARE_FILES"} \
            ${BRCM_FWCONF_FILES:+BRCM_FWCONF_FILES="$BRCM_FWCONF_FILES"} ); then
        info "Guest image rebuild succeeded."
    else
        err "Guest image rebuild FAILED."
        err "Your previous guest image is preserved at ${old_guest_root}.bak.${TS}; nothing else was touched after that backup."
        die "Aborting after failed guest rebuild."
    fi

    locate_wifibox_paths
    if [ -z "$GUEST_ROOT" ] || [ ! -f "$GUEST_ROOT/esp.img" ] || [ ! -f "$GUEST_ROOT/root.img" ]; then
        die "Guest rebuild reported success, but the resulting esp.img/root.img pair could not be found."
    fi

    verify_guest_kernel_artifacts "$GUEST_ROOT" "$module_path"

    info "New guest files at: $GUEST_ROOT"
    info "New kernel package: $kernel_apk"
    info "Kernel release expected in guest: $module_path"
    info "The custom kernel is now baked into both:"
    info "  EFI image:  $GUEST_ROOT/esp.img"
    info "  root image: $GUEST_ROOT/root.img (matching /lib/modules/$module_path)"
    info "Restart the appliance to boot the new kernel: service wifibox restart"
}

verify_guest_kernel_artifacts() {
    guest_root="$1"
    expected_release="$2"

    [ -f "$guest_root/esp.img" ] || die "EFI guest image missing: $guest_root/esp.img"
    [ -f "$guest_root/root.img" ] || die "root guest image missing: $guest_root/root.img"

    have_cmd mcopy || die "mtools/mcopy is required to inspect the rebuilt EFI image."
    have_cmd sqfs2tar || die "squashfs-tools-ng/sqfs2tar is required to inspect the rebuilt root image."

    efi_tmp="$WORKDIR/verify-bootx64-${TS}.efi"
    rm -f "$efi_tmp"
    mcopy -i "$guest_root/esp.img" ::EFI/BOOT/bootx64.efi "$efi_tmp" \
        || die "Could not extract EFI/BOOT/bootx64.efi from $guest_root/esp.img."

    if ! strings "$efi_tmp" 2>/dev/null | grep -Eq "Linux version ${expected_release}([[:space:]]|$)|Linux version ${TARGET_KERNEL_VERSION}"; then
        warn "Could not positively match the kernel release string inside bootx64.efi."
        warn "The EFI payload exists, but a runtime boot check is still required."
    else
        info "EFI image contains the expected Linux $TARGET_KERNEL_VERSION kernel payload."
    fi
    rm -f "$efi_tmp"

    module_line=$(sqfs2tar "$guest_root/root.img" 2>/dev/null | \
        tar -tf - 2>/dev/null | \
        grep -m1 "^lib/modules/${expected_release}/modules.dep$") || true
    if [ -z "$module_line" ]; then
        die "Rebuilt root.img does not contain lib/modules/${expected_release}/modules.dep."
    fi
    info "root.img contains the matching module dependency tree for $expected_release."

    driver_hits=$(sqfs2tar "$guest_root/root.img" 2>/dev/null | \
        tar -tf - 2>/dev/null | \
        grep -E '/lib/modules/'"$expected_release"'/kernel/(drivers/net/wireless|drivers/net/wireless/realtek|drivers/net/wireless/mediatek|drivers/net/wireless/ath)/' | \
        head -n10) || true
    if [ -n "$driver_hits" ]; then
        info "Wireless module payload detected in root.img:"
        printf '%s\n' "$driver_hits" | while IFS= read -r p; do info "  $p"; done
    else
        warn "Could not enumerate wireless modules inside root.img; check the guest console if wlan0 does not attach."
    fi
}
# ==========================================================================
# STEP 7: Verification
# ==========================================================================

post_install_checks() {
    info "=== Verification ==="

    if have_cmd pkg; then
        pkg info wifibox wifibox-core wifibox-alpine 2>/dev/null \
            || warn "wifibox package(s) not registered with pkg (expected if installed straight from ports without 'make install' registering them, or not installed yet)."
    fi

    if grep -q '^vmm_load=' "$LOADER_CONF" 2>/dev/null; then
        info "vmm_load is present in $LOADER_CONF."
    else
        warn "vmm_load not set in $LOADER_CONF -- run 'configure-loader'."
    fi
    if grep -q '^pptdevs=' "$LOADER_CONF" 2>/dev/null; then
        info "pptdevs is present in $LOADER_CONF."
    else
        warn "pptdevs not set in $LOADER_CONF -- PCI passthrough will not work yet."
    fi

    if have_cmd service; then
        if service wifibox status >>"$LOG_FILE" 2>&1; then
            info "wifibox service reports running."
        else
            warn "wifibox service not running (it may simply not be started yet)."
        fi
    fi

    locate_wifibox_paths
    if [ -n "$GUEST_ROOT" ] && [ -f "$GUEST_ROOT/esp.img" ] && [ -f "$GUEST_ROOT/root.img" ]; then
        info "Guest image pair present: $GUEST_ROOT/esp.img + $GUEST_ROOT/root.img"
    fi

    if [ -f "$WIFIBOX_LOG_PATH" ]; then
        kv=$(grep -m1 -o 'Linux version [0-9][^ ]*' "$WIFIBOX_LOG_PATH" 2>/dev/null) || true
        if [ -n "$kv" ]; then
            info "Guest kernel banner seen in $WIFIBOX_LOG_PATH: $kv"
        else
            warn "No 'Linux version' banner in $WIFIBOX_LOG_PATH yet. If wifibox was"
            warn "just (re)started, wait a few seconds and re-run 'verify', or attach"
            warn "to the guest console to confirm the running kernel directly."
        fi
    else
        warn "$WIFIBOX_LOG_PATH does not exist yet; has wifibox ever been started?"
    fi

    last_loader_bak=$(find "$(dirname "$LOADER_CONF")" -maxdepth 1 -name "$(basename "$LOADER_CONF").bak.*" 2>/dev/null | sort | tail -n1) || true
    [ -n "$last_loader_bak" ] && info "Most recent loader.conf backup: $last_loader_bak"
}

# ==========================================================================
# CLI
# ==========================================================================

usage() {
    cat <<USAGE >&2
Usage: $SCRIPT_NAME <command> [args]

Commands:
  install              Install host prerequisites + the wifibox package
                        (pkg, falling back to the Ports Collection).
  configure-loader      Interactively configure /boot/loader.conf for bhyve
                        PCI passthrough. Backs up loader.conf first. Only
                        reboots if you explicitly confirm it.
  prepare-kernel         Resolve the latest stable mainline Linux version
                        (>= 7.1 by default; override with
                        TARGET_KERNEL_VERSION=X.Y.Z), download + best-effort
                        verify the kernel.org source, stage the current
                        wifibox-alpine userland package set, and write a
                        companion build-kernel-on-alpine.sh to run on a
                        real/virtual Alpine Linux system.
  build-guest [dir]      Replace the stock LTS/edge kernel package in the
                        current wifibox-alpine port build with the custom
                        ${WIFIBOX_KERNEL_PACKAGE}-*.apk in [dir] (default
                        \$WORKDIR/packages), then rebuild esp.img + root.img
                        transactionally. Backs up the current guest image first.
  verify                Run post-install sanity checks.
  all                   install + configure-loader + prepare-kernel + verify.
                        Does NOT run build-guest -- that step needs an
                        artifact built on a separate Alpine system first.
  help                  Show this message.

Environment overrides:
  PREFIX, LOCALBASE, GUEST_ROOT, TARGET_KERNEL_VERSION, FIRMWARE_FILES,
  BRCM_FWCONF_FILES, WIFIBOX_UPGRADE_WORKDIR, WIFIBOX_PORTS_DIR,
  WIFIBOX_KERNEL_PACKAGE, WIFIBOX_KERNEL_LOCALVERSION,
  WIFIBOX_WIFI_DRIVERS, ALPINE_WIFI_FIRMWARE_PACKAGE,
  WIFIBOX_ASSUME_YES=1
USAGE
}

main() {
    require_root "$@"
    check_freebsd
    mkdir -p "$WORKDIR"
    : > /dev/null # no-op, keeps shellcheck quiet about unused group
    touch "$LOG_FILE"

    cmd="${1:-help}"
    [ $# -gt 0 ] && shift

    case "$cmd" in
        install)          install_prerequisites ;;
        configure-loader)  configure_loader_conf ;;
        prepare-kernel)
            resolve_target_kernel_version
            fetch_kernel_source
            stage_base_alpine_packages
            generate_alpine_builder_script
            info "Next: run $WORKDIR/build-kernel-on-alpine.sh on a real/virtual Alpine system, then copy the resulting .apk into $WORKDIR/packages and run '$SCRIPT_NAME build-guest'."
            ;;
        build-guest)       rebuild_guest_image "$@" ;;
        verify)            post_install_checks ;;
        all)
            install_prerequisites
            configure_loader_conf
            resolve_target_kernel_version
            fetch_kernel_source
            stage_base_alpine_packages
            generate_alpine_builder_script
            post_install_checks
            ;;
        help|-h|--help)    usage ;;
        *)                 err "Unknown command: $cmd"; usage; exit 1 ;;
    esac
}

main "$@"