#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
config_file="$script_dir/config.sh"

# --- Preconditions ---
if [ "$(id -u)" -ne 0 ]; then
  echo "Error: this script must be run as root." >&2
  exit 1
fi

if [ ! -d /sys/firmware/efi ]; then
  echo "Error: this installer requires a UEFI booted environment." >&2
  exit 1
fi

if ! command -v efibootmgr >/dev/null 2>&1 || ! efibootmgr >/dev/null 2>&1; then
  echo "Error: EFI variables are not accessible; boot the installer in UEFI mode." >&2
  exit 1
fi

if [ "$(uname -m)" != "x86_64" ]; then
  echo "Error: this installer currently supports x86_64 UEFI systems only." >&2
  exit 1
fi

for command in pacstrap parted partprobe mkfs.fat mkfs.ext4; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Error: required command is not available: $command" >&2
    exit 1
  fi
done

if [ ! -r /etc/os-release ]; then
  echo "Error: cannot determine the Arch Linux release from /etc/os-release." >&2
  exit 1
fi

# shellcheck disable=SC1091
. /etc/os-release
if [ "${ID:-}" != "arch" ]; then
  echo "Error: this installer must be run on Arch Linux." >&2
  exit 1
fi

# --- Installer configuration ---
if [ ! -r "$config_file" ]; then
  echo "Error: configuration file not found: $config_file" >&2
  echo "Copy $script_dir/config.example.sh to $config_file and customize it." >&2
  exit 1
fi

time_zone=""
keymap=""
username=""
full_name=""
lang=""
dns_ipv4=""
dns_ipv6=""
# shellcheck disable=SC1090
. "$config_file"

if [ -z "${time_zone:-}" ] || [ ! -f "/usr/share/zoneinfo/$time_zone" ]; then
  echo "Error: invalid time_zone in $config_file: ${time_zone:-}" >&2
  exit 1
fi

if [ -z "${keymap:-}" ]; then
  echo "Error: keymap must be set in $config_file." >&2
  exit 1
fi

case "${lang:-}" in
  ''|*[!A-Za-z0-9_.@-]*)
    echo "Error: invalid lang in $config_file: ${lang:-}" >&2
    exit 1 ;;
esac

case "${dns_ipv4:-}" in
  ''|*[!0-9.\ ]*)
    echo "Error: invalid dns_ipv4 in $config_file: ${dns_ipv4:-}" >&2
    exit 1 ;;
esac

case "${dns_ipv6:-}" in
  ''|*[!0-9A-Fa-f:\ ]*)
    echo "Error: invalid dns_ipv6 in $config_file: ${dns_ipv6:-}" >&2
    exit 1 ;;
esac

case "${username:-}" in
  ''|[!a-z_]*|*[!a-z0-9_-]*)
    echo "Error: invalid username in $config_file: ${username:-}" >&2
    exit 1 ;;
esac

if [ "${#username}" -gt 32 ]; then
  echo "Error: username must not exceed 32 characters: $username" >&2
  exit 1
fi

case "${full_name:-}" in
  ''|*:*)
    echo "Error: full_name must be set and must not contain a colon in $config_file." >&2
    exit 1 ;;
esac

# --- Input validation ---
if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <disk> <hostname>" >&2
  exit 1
fi
requested_disk="$1"
hostname="$2"

# --- Target disk validation ---
# Resolve symlinks such as /dev/disk/by-id/* before checking the device and
# before showing it in the destructive-operation confirmation.
disk=$(readlink -f -- "$requested_disk" 2>/dev/null || true)
if [ -z "$disk" ] || [ ! -b "$disk" ]; then
  echo "Error: disk must be an existing block device: $requested_disk" >&2
  exit 1
fi

if [ "$(lsblk -dn -o TYPE "$disk" 2>/dev/null)" != "disk" ]; then
  echo "Error: target must be a whole disk, not a partition: $disk" >&2
  exit 1
fi

# A mounted child means this disk backs the running system or installation
# media (or otherwise contains live data), so it must never be repartitioned.
mounted_devices=$(lsblk -nrpo NAME,MOUNTPOINT "$disk" | awk 'NF >= 2 && $2 != "" { print $1 }')
if [ -n "$mounted_devices" ]; then
  echo "Error: refusing to erase $disk because it or one of its partitions is mounted:" >&2
  printf '%s\n' "$mounted_devices" >&2
  exit 1
fi

# --- Hostname validation ---
# Use a single DNS hostname label so the value can also be used safely in
# /etc/hosts as "$hostname.localdomain".
case "$hostname" in
  ''|-*|*-|*[!A-Za-z0-9-]*)
    echo "Error: hostname must contain only letters, digits, and internal hyphens: $hostname" >&2
    exit 1 ;;
esac

if [ "${#hostname}" -gt 63 ]; then
  echo "Error: hostname must not exceed 63 characters: $hostname" >&2
  exit 1
fi

# --- CPU microcode selection ---
cpu_vendor=$(awk -F ': ' '/^vendor_id/ { print $2; exit }' /proc/cpuinfo)
case "$cpu_vendor" in
  GenuineIntel)
    ucode_package="intel-ucode" ;;
  AuthenticAMD)
    ucode_package="amd-ucode" ;;
  *)
    ucode_package="" ;;
esac

# --- Destructive operation confirmation ---
echo "WARNING: all data on the following disk will be permanently erased:"
echo "  $disk"
printf 'Type the exact disk path to continue: '
read -r answer
if [ "$answer" != "$disk" ]; then
  echo "Installation cancelled."
  exit 0
fi

case "$disk" in
  *[0-9])
    boot_part="${disk}p1"
    root_part="${disk}p2" ;;
  *)
    boot_part="${disk}1"
    root_part="${disk}2" ;;
esac

# --- Partition and cleanup helpers ---
wait_for_partition() {
  partition="$1"
  number="$2"
  disk_name=${disk##*/}
  attempts=0

  while [ "$attempts" -lt 10 ]; do
    if [ -b "$partition" ] && \
       [ "$(lsblk -dn -o TYPE "$partition" 2>/dev/null)" = "part" ] && \
       [ "$(lsblk -dn -o PKNAME "$partition" 2>/dev/null)" = "$disk_name" ] && \
       [ "$(lsblk -dn -o PARTN "$partition" 2>/dev/null)" = "$number" ]; then
      return 0
    fi

    attempts=$((attempts + 1))
    sleep 1
  done

  echo "Error: partition $number was not created on $disk: $partition" >&2
  exit 1
}

root_mounted=0
boot_mounted=0

cleanup() {
  status=$?
  trap - 0 HUP INT TERM

  if [ "$boot_mounted" -eq 1 ] && ! umount /mnt/boot; then
    echo "Error: failed to unmount /mnt/boot during cleanup." >&2
    status=1
  fi

  if [ "$root_mounted" -eq 1 ] && ! umount /mnt; then
    echo "Error: failed to unmount /mnt during cleanup." >&2
    status=1
  fi

  exit "$status"
}

trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Disk partitioning and formatting ---
echo "Installing..."

parted --script "$disk" \
  mklabel gpt \
  mkpart ESP fat32 1MiB 512MiB \
  set 1 esp on \
  mkpart root ext4 512MiB 100%

partprobe "$disk"
wait_for_partition "$boot_part" 1
wait_for_partition "$root_part" 2

mkfs.fat -F 32 "$boot_part"
mkfs.ext4 "$root_part"

mount "$root_part" /mnt
root_mounted=1
mount "$boot_part" /mnt/boot --mkdir
boot_mounted=1

# --- Base system installation ---
if [ -n "$ucode_package" ]; then
  pacstrap -K /mnt base linux linux-firmware "$ucode_package" \
    efibootmgr sudo networkmanager openssh
else
  pacstrap -K /mnt base linux linux-firmware \
    efibootmgr sudo networkmanager openssh
fi

genfstab -U /mnt >> /mnt/etc/fstab

# --- System configuration ---
ln -sf "/usr/share/zoneinfo/$time_zone" /mnt/etc/localtime
arch-chroot /mnt hwclock --systohc

if ! grep -Fq "#$lang UTF-8" /mnt/etc/locale.gen; then
  echo "Error: locale is not available in /etc/locale.gen: $lang" >&2
  exit 1
fi
printf 'LANG=%s\n' "$lang" > /mnt/etc/locale.conf
sed -i "s/^#${lang} UTF-8[[:space:]]*$/${lang} UTF-8/" /mnt/etc/locale.gen
arch-chroot /mnt locale-gen

printf 'KEYMAP=%s\n' "$keymap" > /mnt/etc/vconsole.conf

printf '%s\n' "$hostname" > /mnt/etc/hostname
cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $hostname.localdomain $hostname
EOF

# --- Bootloader configuration ---
arch-chroot /mnt bootctl install
cat > /mnt/boot/loader/loader.conf <<EOF
default arch.conf
timeout 3
console-mode keep
editor no
EOF
root_uuid=$(blkid -s UUID -o value "$root_part")
# Current Arch Linux mkinitcpio uses the microcode hook to embed CPU
# microcode in initramfs, so no separate intel-ucode.img or amd-ucode.img
# entry is required before the main initramfs.
cat > /mnt/boot/loader/entries/arch.conf <<EOF
title   Arch Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=UUID=$root_uuid rw
EOF

# --- User and privilege configuration ---
arch-chroot /mnt useradd -m -G wheel -s /bin/bash -c "$full_name" "$username"

echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/wheel
chmod 440 /mnt/etc/sudoers.d/wheel

# --- Service configuration ---
arch-chroot /mnt systemctl enable NetworkManager
arch-chroot /mnt systemctl enable sshd

# --- User DNS setup script ---
cat > "/mnt/home/$username/setup-dns.sh" <<'EOF'
#!/bin/sh
set -eu

device=$(ip route show default | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

if [ -z "$device" ]; then
    echo "Error: no default network interface found." >&2
    exit 1
fi

connection=$(nmcli -g GENERAL.CONNECTION device show "$device")

if [ -z "$connection" ] || [ "$connection" = "--" ]; then
    echo "Error: no NetworkManager connection found for $device." >&2
    exit 1
fi

echo "Configuring: $connection ($device)"

nmcli connection modify "$connection" \
    ipv4.ignore-auto-dns yes \
    ipv4.dns "__DNS_IPV4__"

nmcli connection modify "$connection" \
    ipv6.ignore-auto-dns yes \
    ipv6.dns "__DNS_IPV6__"

nmcli connection up "$connection"

echo "DNS configuration updated."
EOF

sed -i \
  -e "s/__DNS_IPV4__/$dns_ipv4/" \
  -e "s/__DNS_IPV6__/$dns_ipv6/" \
  "/mnt/home/$username/setup-dns.sh"

# --- DNS script permissions ---
chmod +x "/mnt/home/$username/setup-dns.sh"
arch-chroot /mnt chown "$username:$username" "/home/$username/setup-dns.sh"

# --- Final credential setup ---
arch-chroot /mnt passwd
arch-chroot /mnt passwd "$username"
