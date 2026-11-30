#!/usr/bin/env bash
set -euo pipefail

CLEANUP_ARMED=0
cleanup() {
    if [[ "$CLEANUP_ARMED" -eq 1 ]]; then
        echo "[!] Cleaning up mounts and LUKS mapping..." >&2
        umount -R /mnt 2>/dev/null || true
        cryptsetup close cryptroot 2>/dev/null || true
    fi
}
trap cleanup EXIT

gen_passphrase() {
  local length="${1:-${PASS_LENGTH:-30}}"
  local group_size="${2:-${PASS_GROUPSIZE:-5}}"
  local delimiter="${3:-${PASS_DELIMITER:--}}"

  LC_ALL=C tr -dc 'A-Z0-9' < /dev/urandom \
    | head -c "$length" \
    | fold -w "$group_size" \
    | paste -sd "$delimiter" -
}

# --- 1. SAFETY & PRE-FLIGHT CHECKS ---
if [[ $EUID -ne 0 ]]; then
    echo "[-] Error: Run this script as root from the Arch live ISO." >&2
    exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]]; then
    echo "[-] Error: System is not booted in UEFI mode." >&2
    exit 1
fi

if mountpoint -q /mnt; then
    echo "[-] Error: /mnt is already mounted. Unmount it first." >&2
    exit 1
fi

if [[ -e /dev/mapper/cryptroot ]]; then
    echo "[-] Error: /dev/mapper/cryptroot is already open. Run 'cryptsetup close cryptroot' first." >&2
    exit 1
fi

if ! ping -c1 -W3 archlinux.org >/dev/null 2>&1; then
    echo "[-] Error: No network connectivity (cannot reach archlinux.org)." >&2
    exit 1
fi
timedatectl set-ntp true || true

# --- 2. USER INPUT & VALIDATION ---
echo "=== Arch Linux LUKS Installer ==="
lsblk -d -o NAME,SIZE,MODEL,TRAN
read -rp "[?] Enter target disk (e.g., nvme0n1, sda, or /dev/nvme0n1): " RAW_DISK

DISK="${RAW_DISK#/dev/}"
TARGET="/dev/${DISK}"

if [[ -z "$DISK" || ! -b "$TARGET" ]]; then
    echo "[-] Error: Block device '$TARGET' does not exist." >&2
    exit 1
fi

# Refuse disks with mounted partitions (this also protects the live ISO medium)
if lsblk -nrpo MOUNTPOINTS "$TARGET" | grep -q .; then
    echo "[-] Error: $TARGET (or a partition on it) is mounted; refusing to wipe it." >&2
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "$TARGET" >&2
    exit 1
fi

while true; do
    read -rp "[?] Enter hostname (lowercase letters, digits, hyphens): " NEW_HOSTNAME
    if [[ "$NEW_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        break
    fi
    echo "[-] Invalid hostname. Use 1-63 lowercase alphanumeric characters or hyphens." >&2
done

while true; do
    read -rp "[?] Timezone [UTC]: " TIMEZONE
    TIMEZONE="${TIMEZONE:-UTC}"
    [[ "$TIMEZONE" != *..* && -f "/usr/share/zoneinfo/$TIMEZONE" ]] && break
    echo "[-] Unknown timezone '$TIMEZONE' (e.g., Europe/Berlin)." >&2
done

while true; do
    read -rp "[?] Console keymap [us]: " KEYMAP
    KEYMAP="${KEYMAP:-us}"
    localectl list-keymaps 2>/dev/null | grep -qxF -- "$KEYMAP" && break
    echo "[-] Unknown keymap '$KEYMAP' (see: localectl list-keymaps)." >&2
done

LUKS_PASSWORD=gen_passphrase()
ROOT_PASSWORD=gen_passphrase()

lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$TARGET"
echo "[!] WARNING: All partitions and data on $TARGET will be permanently erased."
read -rp "[?] Type 'WIPE' to confirm destructive partitioning on $TARGET: " CONFIRM
if [[ "$CONFIRM" != "WIPE" ]]; then
    echo "Aborted."
    exit 0
fi

# --- 3. DISK PARTITIONING ---
echo "[+] Wiping partition tables and signatures on $TARGET..."
wipefs -af "$TARGET"
sgdisk --zap-all "$TARGET"

sgdisk -n 1:0:+1G -t 1:ef00 "$TARGET"
sgdisk -n 2:0:0 -t 2:8300 "$TARGET"
partprobe "$TARGET" || true
udevadm settle

# Devices whose name ends in a digit (nvme0n1, mmcblk0, loop0) use a 'p' separator
if [[ "$TARGET" =~ [0-9]$ ]]; then
    EFI_PART="${TARGET}p1"
    ROOT_PART="${TARGET}p2"
else
    EFI_PART="${TARGET}1"
    ROOT_PART="${TARGET}2"
fi

# --- 4. LUKS ENCRYPTION & MOUNTING ---
echo "[+] Formatting $ROOT_PART with LUKS2..."
CLEANUP_ARMED=1
printf '%s' "$LUKS_PASSWORD" | cryptsetup luksFormat --batch-mode --type luks2 --pbkdf argon2id --key-file=- "$ROOT_PART"
printf '%s' "$LUKS_PASSWORD" | cryptsetup open --key-file=- "$ROOT_PART" cryptroot

# Drop the passphrase from the shell's variables (does not guarantee memory is wiped)
unset LUKS_PASSWORD LUKS_PASSWORD_CONFIRM

echo "[+] Formatting filesystems..."
mkfs.fat -F32 -n EFI "$EFI_PART"
mkfs.ext4 -F -L root /dev/mapper/cryptroot

echo "[+] Mounting target filesystems under /mnt..."
mount /dev/mapper/cryptroot /mnt
mkdir -p /mnt/boot
# umask=0077 keeps the ESP (and the systemd-boot random seed) root-only; genfstab persists it
mount -o umask=0077 "$EFI_PART" /mnt/boot

# --- 5. MICROCODE & BASE SYSTEM INSTALLATION ---
PKGS=(base git linux linux-firmware networkmanager)

echo "[+] Installing base system with pacstrap..."
pacstrap -K /mnt "${PKGS[@]}"

echo "[+] Generating /etc/fstab..."
genfstab -U /mnt > /mnt/etc/fstab

# --- 6. CHROOT CONFIGURATION ---
echo "[+] Configuring system inside chroot..."
LUKS_UUID="$(blkid -s UUID -o value "$ROOT_PART")"

if [[ -z "$LUKS_UUID" ]]; then
    echo "[-] Error: Failed to read UUID from $ROOT_PART." >&2
    exit 1
fi

# The root password goes via stdin, never via argv (visible in /proc/*/cmdline)
printf 'root:%s\n' "$ROOT_PASSWORD" | arch-chroot /mnt chpasswd
unset ROOT_PASSWORD ROOT_PASSWORD_CONFIRM

arch-chroot /mnt /bin/bash -s -- "$NEW_HOSTNAME" "$LUKS_UUID" "$UCODE_PKG" "$TIMEZONE" "$KEYMAP" << 'EOF'
set -euo pipefail

CHROOT_HOSTNAME="$1"
CHROOT_LUKS_UUID="$2"
CHROOT_UCODE_PKG="$3"
CHROOT_TZ="$4"
CHROOT_KEYMAP="$5"

# Timezone & Localization
ln -sf "/usr/share/zoneinfo/${CHROOT_TZ}" /etc/localtime
hwclock --systohc

sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf
printf 'KEYMAP=%s\n' "$CHROOT_KEYMAP" > /etc/vconsole.conf

# Hostname & Hosts
printf '%s\n' "$CHROOT_HOSTNAME" > /etc/hostname
cat << EOT > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${CHROOT_HOSTNAME}.localdomain   ${CHROOT_HOSTNAME}
EOT

systemctl enable NetworkManager

# Insert the encryption hook after 'block' (systemd or udev based initramfs)
if grep -qE '^HOOKS=.*\<systemd\>' /etc/mkinitcpio.conf; then
    sed -i -E 's/^HOOKS=\((.*)\b(block)\b(.*)\)/HOOKS=(\1\2 sd-encrypt\3)/' /etc/mkinitcpio.conf
    sed -i -E '/^HOOKS=/{s/\bkeymap\b/sd-vconsole/; s/ ?\bconsolefont\b//}' /etc/mkinitcpio.conf
    ENCRYPT_HOOK="sd-encrypt"
    ENCRYPT_OPTS="rd.luks.name=${CHROOT_LUKS_UUID}=cryptroot"
else
    sed -i -E 's/^HOOKS=\((.*)\b(block)\b(.*)\)/HOOKS=(\1\2 encrypt\3)/' /etc/mkinitcpio.conf
    ENCRYPT_HOOK="encrypt"
    ENCRYPT_OPTS="cryptdevice=UUID=${CHROOT_LUKS_UUID}:cryptroot"
fi

if ! grep -qE "^HOOKS=.*\<${ENCRYPT_HOOK}\>" /etc/mkinitcpio.conf; then
    echo "[-] Error: failed to add '${ENCRYPT_HOOK}' to mkinitcpio HOOKS; aborting." >&2
    exit 1
fi

mkinitcpio -P

bootctl install

cat << EOT > /boot/loader/loader.conf
default arch.conf
timeout 3
editor no
EOT

{
    printf 'title   Arch Linux\n'
    printf 'linux   /vmlinuz-linux\n'
    if [[ -n "$CHROOT_UCODE_PKG" ]]; then
        printf 'initrd  /%s.img\n' "$CHROOT_UCODE_PKG"
    fi
    printf 'initrd  /initramfs-linux.img\n'
    printf 'options %s root=/dev/mapper/cryptroot rw\n' "$ENCRYPT_OPTS"
} > /boot/loader/entries/arch.conf
EOF

# --- 7. CLEANUP ---
echo "[+] Unmounting /mnt and closing LUKS volume..."
umount -R /mnt
cryptsetup close cryptroot
CLEANUP_ARMED=0

echo "[*] Done. You can now reboot."
echo "[!] Note: /boot (kernel + initramfs) is not encrypted. Consider Secure Boot/UKIs."
echo "[!] LUKS unlock password: $LUKS_PASSWORD"
echo "[!] root password: $ROOT_PASSWORD"

