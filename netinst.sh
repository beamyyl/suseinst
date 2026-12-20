#!/bin/bash
# openSUSE installer using Zypper
#
# Usage: ./netinst.sh [release]     (default: tumbleweed)
#
# Optional environment overrides:
#   MIRROR=https://download.opensuse.org
#   LOCALE=en_US.UTF-8
#   TIMEZONE=Europe/Berlin            (default: taken from the live system, else UTC)
set -Eeuo pipefail
set +x

# Hosts like Arch have no /usr/sbin in PATH, but openSUSE keeps useradd, chpasswd
# etc. there; chroot inherits this PATH, so make sure the sbin dirs are present.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()   { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }
ask()   { echo -e "${CYAN}[INPUT]${NC} $*"; }
trap 'echo -e "${RED}[FAIL]${NC}  Command failed (line $LINENO): $BASH_COMMAND" >&2' ERR

RELEASE="${1:-tumbleweed}"
TARGET="/mnt"
MIRROR="${MIRROR:-https://download.opensuse.org}"
LEAP_VERSION="${LEAP_VERSION:-16.0}"
RESUME="false"
PREVIEW="false"
STAGE=""
LOCALE="${LOCALE:-en_US.UTF-8}"
if [[ -z "${TIMEZONE:-}" ]]; then
    TIMEZONE="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|^/usr/share/zoneinfo/||p' || true)"
    TIMEZONE="${TIMEZONE:-UTC}"
fi

case "$RELEASE" in
    -h|--help)
        echo "Usage: ./netinst.sh [--preview] [tumbleweed|slowroll|leap]"
        echo "       ./netinst.sh --resume | --fix-repos"
        echo "Mount root at /mnt and the EFI System Partition at /mnt/boot/efi."
        exit 0 ;;
    --preview) PREVIEW="true"; shift; RELEASE="${1:-tumbleweed}" ;;
    --resume|--fix-repos) RESUME="true" ;;
esac
(( $# <= 1 )) || die "Too many arguments."
[[ "$MIRROR" =~ ^https://[a-zA-Z0-9._:/-]+$ ]] || die "Invalid HTTPS mirror."
MIRROR="${MIRROR%/}"
non_oss_repo() {
    cat <<REPO
[repo-non-oss]
name=openSUSE $EDITION (repo-non-oss)
baseurl=${1%/oss}/non-oss/
enabled=1
priority=99
autorefresh=1
gpgcheck=1

REPO
}

# Render the same repository definitions for preview and installation.
repositories() {
    local path alias priority
    for path in "${REPOS[@]}"; do
        alias=repo-oss
        priority=99
        if [[ $path == update/* ]]; then alias=repo-update; fi
        # Slowroll overlays its own release and branding on a Tumbleweed snapshot.
        if [[ $path == update/slowroll/* ]]; then priority=80; fi
        cat <<REPO
[$alias]
name=openSUSE $EDITION ($alias)
baseurl=$MIRROR/$path/
enabled=1
priority=$priority
autorefresh=1
gpgcheck=1

REPO
        if [[ "$alias" == repo-oss ]]; then non_oss_repo "$MIRROR/$path"; fi
    done
}

if [[ "$RESUME" == "false" ]]; then
    case ${RELEASE,,} in
        1|tumbleweed|'')
            EDITION=Tumbleweed
            REPOS=(tumbleweed/repo/oss update/tumbleweed)
            RELEASE_PKG=openSUSE-release ;;
        2|slowroll)
            EDITION=Slowroll
            REPOS=(slowroll/repo/oss update/slowroll/repo/oss)
            RELEASE_PKG=openSUSE-release ;;
        3|leap)
            [[ $LEAP_VERSION =~ ^16\.[0-9]+$ ]] || die "Expected a Leap 16.x version."
            EDITION="Leap $LEAP_VERSION"
            REPOS=("distribution/leap/$LEAP_VERSION/repo/oss")
            RELEASE_PKG=Leap-release ;;
        *) die "Choose tumbleweed, slowroll or leap." ;;
    esac
    if [[ "$PREVIEW" == "true" ]]; then repositories; exit 0; fi
fi

# ---------------------------------------------------------------------------
# Pre-flight checks (fail fast, before asking anything)
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run this script as root."
[[ "$(uname -m)" == "x86_64" ]] || die "Only amd64 (x86_64) hosts are supported."
mountpoint -q "$TARGET" || die "$TARGET is not a mountpoint. Please mount your root partition."
for cmd in chroot blkid findmnt mount umount unshare; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command missing: $cmd"
done
[[ ! -L "$TARGET" && ! "$TARGET" -ef / ]] || die "Unsafe root mount."
# Keep all temporary mounts private, including on an interrupted install.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec unshare --mount --propagation private bash -c 'script=$1; shift; source "$script"' netinst "$(realpath "$0")" "$@"
fi
check_empty() {
    local dir=$1 entry
    for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [[ -e $entry || -L $entry ]] || continue
        [[ -d $entry && ! -L $entry ]] || die "Target contains $entry."
        case $entry in
            "$TARGET/lost+found"|"$TARGET/boot/lost+found") ;;
            "$TARGET/boot") check_empty "$entry" ;;
            "$TARGET/home"|"$TARGET/boot/efi")
                mountpoint -q "$entry" || die "Mount a partition at $entry or remove the empty directory." ;;
            *) die "Use a fresh filesystem. Found $entry." ;;
        esac
    done
}

# Older installs only had OSS. Preserve their mirror and update repository.
REPO_FILE="$TARGET/etc/zypp/repos.d/netinst.repo"
configure_repos() {
    local oss_url tmp
    if ! grep -Fxq '[repo-non-oss]' "$REPO_FILE"; then
        oss_url="$(sed -n '/^\[repo-oss\]$/,/^\[/s|^baseurl=\(https://.*/repo/oss\)/$|\1|p' "$REPO_FILE")"
        [[ -n "$oss_url" ]] || die "Missing OSS repository URL."
        tmp="$(mktemp "$REPO_FILE.XXXXXXXX")"
        cp -p "$REPO_FILE" "$tmp"
        non_oss_repo "$oss_url" >> "$tmp"
        mv -f "$tmp" "$REPO_FILE"
        info "Enabled openSUSE Non-OSS."
    fi
    # A plain chroot has no running NetworkManager to populate resolv.conf.
    if ! chroot "$TARGET" /bin/sh -c 'test -s /etc/resolv.conf'; then
        [[ -s /etc/resolv.conf ]] || die "Missing live system DNS configuration."
        tmp="$(mktemp "$TARGET/etc/resolv.conf.XXXXXXXX")"
        install -m 0644 /etc/resolv.conf "$tmp"
        mv -fT "$tmp" "$TARGET/etc/resolv.conf"
        info "Copied DNS settings from the live system."
    fi
}

if [[ "$RESUME" == "true" ]]; then
    [[ -s "$REPO_FILE" ]] || die "Missing $REPO_FILE."
    EDITION="$(sed -n 's/^name=openSUSE \(.*\) (repo-oss)$/\1/p' "$REPO_FILE")"
    [[ -n "$EDITION" ]] || die "Missing openSUSE edition."
    if [[ "$RELEASE" == "--fix-repos" ]]; then
        configure_repos
        exit 0
    fi
    [[ -s "$TARGET/etc/sudoers.d/90-local-admin" ]] ||
        die "No interrupted netinst configuration found at $TARGET."
    NEW_HOSTNAME="$(<"$TARGET/etc/hostname")"
    LOCALE="$(sed -n 's/^LANG=//p' "$TARGET/etc/locale.conf")"
    TIMEZONE="$(readlink "$TARGET/etc/localtime")"
    TIMEZONE="${TIMEZONE#/usr/share/zoneinfo/}"
    read -r NEW_USER _ < "$TARGET/etc/sudoers.d/90-local-admin"
    [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]*$ && "$NEW_USER" != root ]] || die "Invalid saved user."
    awk -F: -v user="$NEW_USER" '$1 == user && $3 >= 1000 && $3 < 65534 {found=1} END {exit !found}' \
        "$TARGET/etc/passwd" || die "Missing local account $NEW_USER."
    INSTALL_DESKTOP="false"
    [[ -e "$TARGET/usr/lib/systemd/system/gdm.service" ]] && INSTALL_DESKTOP="true"
    info "Resuming openSUSE $EDITION for $NEW_USER@$NEW_HOSTNAME. Packages are already installed."
else
    if [[ -f "$TARGET/etc/sudoers.d/90-local-admin" && -f "$TARGET/etc/zypp/repos.d/netinst.repo" ]]; then
        die "Existing installation found. Use ./netinst.sh --resume to finish configuration."
    fi
    check_empty "$TARGET"
    echo "Installing openSUSE '$EDITION'. To pick another release: ./netinst.sh slowroll | leap"
fi
echo

# ---------------------------------------------------------------------------
# Collect ALL input up front, so the rest runs unattended
# ---------------------------------------------------------------------------
if [[ -d /sys/firmware/efi ]]; then DEFAULT_BOOT=1; else DEFAULT_BOOT=2; fi
ask "Boot mode (live system was booted in $([[ $DEFAULT_BOOT == 1 ]] && echo UEFI || echo BIOS) mode):"
ask "  1) UEFI (modern, GPT disk)"
ask "  2) BIOS (legacy, MBR/GPT disk)"
read -rp "  Choice [$DEFAULT_BOOT]: " BOOT_CHOICE
BOOT_CHOICE="${BOOT_CHOICE:-$DEFAULT_BOOT}"

GRUB_DISK=""
case "$BOOT_CHOICE" in
    1)
        BOOT_MODE="uefi"
        [[ -d /sys/firmware/efi/efivars ]] || die "Boot the live system in UEFI mode."
        SECURE_BOOT=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d0-aa0d-00e098032b8c
        if [[ -r "$SECURE_BOOT" && $(od -An -tu1 -j4 -N1 "$SECURE_BOOT") =~ 1 ]]; then
            die "This installer uses unsigned GRUB and requires Secure Boot off."
        fi
        BOOT_PKGS=(grub2-x86_64-efi efibootmgr)
        mountpoint -q "$TARGET/boot/efi" ||
            die "$TARGET/boot/efi is not a mountpoint. Mount your EFI System Partition there."
        ;;
    2)
        BOOT_MODE="bios"
        ask "Disk to install GRUB to (e.g. /dev/sda):"
        lsblk -dno PATH,SIZE,MODEL 2>/dev/null | sed 's/^/    /' || true
        read -rp "  Install disk: " GRUB_DISK
        [[ -n "$GRUB_DISK" ]] || die "Disk cannot be empty."
        [[ -b "$GRUB_DISK" ]] || die "$GRUB_DISK is not a block device."
        [[ "$(lsblk -dnro TYPE "$GRUB_DISK")" == disk ]] || die "Choose a whole disk."
        GRUB_DISK="$(realpath "$GRUB_DISK")"
        BOOT_PKGS=(grub2-i386-pc)
        ;;
    *) die "Invalid boot mode choice." ;;
esac

if [[ "$RESUME" == "false" ]]; then
    ask "Hostname for the new system:"
    read -rp "  Hostname [opensuse]: " NEW_HOSTNAME
    NEW_HOSTNAME="${NEW_HOSTNAME:-opensuse}"
    [[ "$NEW_HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || die "Invalid hostname."

    ask "Install the GNOME desktop environment (patterns-gnome-gnome)? [y/N]:"
    read -rp "  Choice: " DESKTOP_CHOICE
    [[ "$DESKTOP_CHOICE" =~ ^[Yy]$ ]] && INSTALL_DESKTOP="true" || INSTALL_DESKTOP="false"

    ask "Username for the new user:"
    read -rp "  Username: " NEW_USER
    while [[ -z "$NEW_USER" ]]; do
        read -rp "  Username cannot be empty. Enter username: " NEW_USER
    done
    [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid username."
    [[ "$NEW_USER" != "root" ]] || die "Pick a username other than root."
fi
[[ "$TIMEZONE" != *..* && ( -f "$TARGET/usr/share/zoneinfo/$TIMEZONE" || -f "/usr/share/zoneinfo/$TIMEZONE" ) ]] || die "Invalid timezone."
[[ "$LOCALE" =~ ^[a-zA-Z0-9_@.-]+$ ]] || die "Invalid locale."

# ---------------------------------------------------------------------------
# fstab — check mounted filesystems before installing packages
# ---------------------------------------------------------------------------
mounts=$(findmnt -Rrn -o TARGET,SOURCE,FSTYPE,FSROOT -M "$TARGET")
FS_PKGS=()
FSTAB=''
while read -r path source type root; do
    path=${path#"$TARGET"}
    path=${path:-/}
    case $path in
        /|/boot|/home) ;;
        /boot/efi) [[ $BOOT_MODE == uefi && $type == vfat ]] || die "Expected a FAT EFI partition in UEFI mode." ;;
        *) die "Unexpected mount under /mnt at $path." ;;
    esac
    source=${source%%\[*}
    [[ -b $source ]] || die "Expected a block device at $path."
    uuid=$(blkid -s UUID -o value "$source") || die "Missing UUID on $source."
    options=defaults
    pass=0
    [[ $type == btrfs || $root == / ]] || die "Unsupported bind mount at $path."
    case $type in
        ext[234])
            pass=2
            if [[ $path == / ]]; then pass=1; fi
            FS_PKGS+=(e2fsprogs) ;;
        btrfs)
            [[ $root =~ ^[a-zA-Z0-9@_./+-]+$ ]] || die "Unsupported subvolume name $root."
            options="subvol=$root"
            FS_PKGS+=(btrfsprogs) ;;
        xfs) FS_PKGS+=(xfsprogs) ;;
        vfat)
            [[ $path == /boot/efi ]] || die "FAT is only supported for the ESP."
            options=umask=0077
            pass=2
            FS_PKGS+=(dosfstools) ;;
        *) die "Unsupported filesystem $type." ;;
    esac
    FSTAB+="UUID=$uuid $path $type $options 0 $pass"$'\n'
done <<< "$mounts"
[[ $FSTAB == *' / '* ]] || die "Missing root filesystem."
if [[ "$RESUME" == "true" ]]; then
    [[ "$(sort "$TARGET/etc/fstab")" == "$(printf '%s' "$FSTAB" | sort)" ]] ||
        die "Mount the same filesystems as in $TARGET/etc/fstab before resuming."
fi
findmnt -R -M "$TARGET" -o TARGET,SOURCE,FSTYPE
info "GRUB will write to ${GRUB_DISK:-/mnt/boot/efi and UEFI boot entries}."
ask "Continue installing openSUSE $EDITION? [y/N]:"
read -rp "  Choice: " CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "Aborted."

read_password() { # $1 = label, result in REPLY_PW
    local a b
    while true; do
        read -s -rp "  Enter password for $1: " a; echo
        [[ -n "$a" ]] || { warn "Password cannot be empty."; continue; }
        read -s -rp "  Confirm password for $1: " b; echo
        [[ "$a" == "$b" ]] && break
        warn "Passwords do not match, try again."
    done
    REPLY_PW="$a"
}
read_password "$NEW_USER"; USER_PASSWORD="$REPLY_PW"
read_password "root";      ROOT_PASSWORD="$REPLY_PW"
unset REPLY_PW

info "Locale: $LOCALE   Timezone: $TIMEZONE   Mirror: $MIRROR"
info "All input collected — the rest runs unattended."

# ---------------------------------------------------------------------------
# Host preparation
# ---------------------------------------------------------------------------
arch_iso_tools() {
    command -v pacstrap >/dev/null && command -v arch-chroot >/dev/null
}

cleanup_stage() {
    # Never recurse into a live bind of the installation target.
    [[ $STAGE == "$TARGET"/.suseinst.???????? ]] || return 1
    local mounts bind=$STAGE/bundle/rootfs/mnt
    if mountpoint -q "$bind"; then
        umount -R "$bind" || return 1
    fi
    mounts=$(findmnt -rn -o TARGET) || return 1
    if [[ $mounts == *"$STAGE/"* || $mounts$'\n' == *"$STAGE"$'\n'* ]]; then
        info "Temporary mounts still active. Leaving $STAGE in place."
        return 1
    fi
    rm -rf --one-file-system -- "$STAGE"
}

prepare_arch_iso() {
    info "Preparing temporary openSUSE tools on the target disk..."
    STAGE=$(mktemp -d "$TARGET/.suseinst.XXXXXXXX")
    trap cleanup_stage EXIT
    local root=$STAGE/bundle/rootfs
    # Use the ISO's pacman keyring and a separate package database and cache.
    pacstrap -GM "$STAGE" bash ca-certificates skopeo umoci
    touch "$STAGE/etc/resolv.conf"
    arch-chroot "$STAGE" skopeo copy --retry-times 3 \
        docker://registry.opensuse.org/opensuse/tumbleweed:latest oci:/image:bootstrap
    arch-chroot "$STAGE" umoci unpack --image /image:bootstrap /bundle
    [[ -x $root/usr/bin/zypper ]] || die "Missing Zypper in bootstrap image."
    mkdir -p "$root"/{dev,proc,sys,run,tmp,mnt}
    rm -f "$root/etc/resolv.conf"
    touch "$root/etc/resolv.conf"
    # A plain bind excludes the staging tree's mounts. Include separate /boot
    # and EFI filesystems so the kernel lands on the correct partition.
    mount --bind "$TARGET" "$root/mnt"
    if mountpoint -q "$TARGET/boot"; then
        mount --rbind "$TARGET/boot" "$root/mnt/boot"
    elif mountpoint -q "$TARGET/boot/efi"; then
        mount --bind "$TARGET/boot/efi" "$root/mnt/boot/efi"
    fi
    RUNNER=(arch-chroot "$root" /bin/bash)
}

if [[ "$RESUME" == "false" ]]; then
    info "Preparing host tools..."
    if command -v zypper >/dev/null; then
        RUNNER=(bash)
    elif arch_iso_tools; then
        prepare_arch_iso
    else
        if ! command -v podman >/dev/null; then
            info "Installing Podman on the live system..."
            if command -v pacman >/dev/null; then
                pacman -Sy --needed --noconfirm podman
            elif command -v apt-get >/dev/null; then
                apt-get update
                apt-get install -y podman
            else
                die "Install Podman or Zypper on the live system."
            fi
        fi
        RUNNER=(podman run --rm -i --privileged --network=host
            --mount "type=bind,src=$TARGET,dst=$TARGET"
            registry.opensuse.org/opensuse/tumbleweed:latest /bin/bash)
    fi
fi

# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------
if [[ "$RESUME" == "false" ]]; then
    info "Bootstrapping openSUSE $EDITION into $TARGET..."
    mkdir -p "$TARGET/etc/zypp/repos.d"
    repositories > "$REPO_FILE"
    printf '%s' "$FSTAB" > "$TARGET/etc/fstab"
    PACKAGES=(patterns-base-base kernel-default kernel-firmware-all dracut
        systemd NetworkManager zypper sudo shadow timezone gzip
        glibc-locale grub2 "${BOOT_PKGS[@]}" "${FS_PKGS[@]}")
    if [[ $INSTALL_DESKTOP == true ]]; then PACKAGES+=(patterns-gnome-gnome gdm); fi

    "${RUNNER[@]}" -seu -- "$TARGET" "$RELEASE_PKG" "${PACKAGES[@]}" <<'ZYPPER'
root=$1
release=$2
shift 2
zypp=(zypper --root "$root" --non-interactive --gpg-auto-import-keys)
"${zypp[@]}" refresh
"${zypp[@]}" --no-refresh install --auto-agree-with-licenses "$release" "$@"
ZYPPER
    if [[ -n "$STAGE" ]]; then
        cleanup_stage
        trap - EXIT
    fi
fi

# ---------------------------------------------------------------------------
# Virtual filesystems
# ---------------------------------------------------------------------------
info "Mounting virtual filesystems..."
for dir in dev proc sys; do
    mkdir -p "$TARGET/$dir"
    mount --rbind "/$dir" "$TARGET/$dir"
    mount --make-rslave "$TARGET/$dir"
done
mkdir -p "$TARGET/run"
mount -t tmpfs tmpfs "$TARGET/run"
configure_repos

# ---------------------------------------------------------------------------
# Chroot stage
# ---------------------------------------------------------------------------
info "Configuring openSUSE inside the target system..."
chroot "$TARGET" /usr/bin/env -i HOME=/root TERM="${TERM:-linux}" \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash -s -- "$NEW_HOSTNAME" "$LOCALE" "$TIMEZONE" "$INSTALL_DESKTOP" <<'CHROOT_EOF'
set -Eeuo pipefail
trap 'echo "[FAIL] chroot: command failed (line $LINENO): $BASH_COMMAND" >&2' ERR
NEW_HOSTNAME="$1"; LOCALE="$2"; TIMEZONE="$3"
INSTALL_DESKTOP="$4"

# --- Locale & timezone ------------------------------------------------------
if [[ ! -e /sbin/init ]]; then
    [[ -x /usr/lib/systemd/systemd ]]
    ln -s /usr/lib/systemd/systemd /sbin/init
fi
printf '%s\n' "$NEW_HOSTNAME" > /etc/hostname
printf '127.0.0.1 localhost\n127.0.1.1 %s\n::1 localhost\n' "$NEW_HOSTNAME" > /etc/hosts
printf 'LANG=%s\n' "$LOCALE" > /etc/locale.conf
[[ -f /usr/share/zoneinfo/$TIMEZONE ]]
ln -sfn "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime

# --- Services ---------------------------------------------------------------
systemctl enable NetworkManager.service
if [[ "$INSTALL_DESKTOP" == "true" ]]; then
    systemctl enable --force gdm.service
    systemctl set-default graphical.target
else
    systemctl set-default multi-user.target
fi

CHROOT_EOF

# ---------------------------------------------------------------------------
# Users (passwords are piped straight in, never written to disk)
# ---------------------------------------------------------------------------
if [[ "$RESUME" == "false" ]]; then
    info "Creating users..."
    chroot "$TARGET" useradd -m -s /bin/bash "$NEW_USER"
fi

info "Configuring sudo..."
chroot "$TARGET" /bin/bash -seu -- "$NEW_USER" <<'SUDO_EOF'
# Tumbleweed can ship the vendor file as 0444. visudo requires 0440.
for file in /usr/etc/sudoers /etc/sudoers; do
    if [[ -f "$file" ]]; then chmod 0440 "$file"; fi
done
install -d -m 0750 /etc/sudoers.d
printf '%s ALL=(ALL:ALL) ALL\n' "$1" > /etc/sudoers.d/90-local-admin
chmod 0440 /etc/sudoers.d/90-local-admin
visudo -c
SUDO_EOF

# ---------------------------------------------------------------------------
# Bootloader
# ---------------------------------------------------------------------------
info "Generating initramfs and installing GRUB..."
chroot "$TARGET" /bin/bash -s -- "$BOOT_MODE" "$GRUB_DISK" <<'BOOT_EOF'
set -Eeuo pipefail
trap 'echo "[FAIL] chroot: command failed (line $LINENO): $BASH_COMMAND" >&2' ERR
BOOT_MODE="$1"; GRUB_DISK="$2"
mkdir -p /etc/sysconfig /boot/grub2
loader=grub2
if [[ "$BOOT_MODE" == "uefi" ]]; then loader=grub2-efi; fi
printf 'LOADER_TYPE="%s"\nSECURE_BOOT="no"\n' "$loader" > /etc/sysconfig/bootloader
for kernel in /boot/vmlinuz-*; do
    [[ -f $kernel ]]
    version=${kernel#/boot/vmlinuz-}
    dracut --force --no-hostonly "/boot/initrd-$version" "$version"
done
if [[ "$BOOT_MODE" == "uefi" ]]; then
    grub2-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=opensuse
else
    grub2-install --target=i386-pc "$GRUB_DISK"
fi
grub2-mkconfig -o /boot/grub2/grub.cfg
grep -q 'vmlinuz-' /boot/grub2/grub.cfg
BOOT_EOF

info "Setting passwords..."
printf '%s:%s\n' "$NEW_USER" "$USER_PASSWORD" root "$ROOT_PASSWORD" | chroot "$TARGET" chpasswd
unset USER_PASSWORD ROOT_PASSWORD
sync

echo
info "openSUSE $EDITION has been installed to ${TARGET}."
echo "You can now unmount ${TARGET} and reboot."
