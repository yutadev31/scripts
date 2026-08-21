#!/bin/sh
set -eu

if [ "$(id -u)" -ne 0 ]; then
  echo "Error: this script must be run as root." >&2
  exit 1
fi

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <disk> <hostname>" >&2
  exit 1
fi
disk="$1"
hostname="$2"

case "$hostname" in
  ''|*[!A-Za-z0-9.-]*)
    echo "Error: invalid hostname: $hostname" >&2
    exit 1 ;;
esac

cpu_vendor=$(awk -F ': ' '/^vendor_id/ { print $2; exit }' /proc/cpuinfo)
case "$cpu_vendor" in
  GenuineIntel)
    ucode_package="intel-ucode" ;;
  AuthenticAMD)
    ucode_package="amd-ucode" ;;
  *)
    ucode_package="" ;;
esac

printf 'Do you want to continue with the installation? [y/N] '
read -r answer
if [ "$answer" != "y" ] && [ "$answer" != "Y" ]; then
  echo "Installation cancelled."
  exit 0
fi

time_zone="Asia/Tokyo"
keymap="jp106"
username="yuta"

echo "Installing..."

parted --script $disk \
  mklabel gpt \
  mkpart ESP fat32 1MiB 512MiB \
  set 1 esp on \
  mkpart root ext4 512MiB 100%

count=$(lsblk -n -o PATH "$disk" | wc -l)
if [ "$count" -ne 3 ]; then
  echo "Error: expected exactly 2 partitions on $disk." >&2
  exit 1
fi

set -- $(lsblk -n -o PATH "$disk")
boot_part="$2"
root_part="$3"

mkfs.fat -F 32 $boot_part
mkfs.ext4 $root_part

mount $root_part /mnt
mount $boot_part /mnt/boot --mkdir

pacstrap -K /mnt base linux linux-firmware $ucode_package \
  efibootmgr sudo networkmanager openssh

genfstab -U /mnt >> /mnt/etc/fstab

ln -sf "/usr/share/zoneinfo/$time_zone" /mnt/etc/localtime
arch-chroot /mnt hwclock --systohc

echo 'LANG=en_US.UTF-8' > /mnt/etc/locale.conf
sed  -i \
  -e 's/^#en_US.UTF-8 UTF-8$/en_US.UTF-8 UTF-8/' \
  -e 's/^#ja_JP.UTF-8 UTF-8$/ja_JP.UTF-8 UTF-8/' \
  /mnt/etc/locale.gen
arch-chroot /mnt locale-gen

echo 'KEYMAP=jp106' > /mnt/etc/vconsole.conf

printf '%s\n' "$hostname" > /mnt/etc/hostname
cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $hostname.localdomain $hostname
EOF

arch-chroot /mnt bootctl install
cat > /mnt/boot/loader/loader.conf <<EOF
default arch.conf
timeout 3
console-mode keep
editor no
EOF
root_uuid=$(blkid -s UUID -o value "$root_part")
cat > /mnt/boot/loader/entries/arch.conf <<EOF
title   Arch Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=UUID=$root_uuid rw
EOF

arch-chroot /mnt useradd -m -G wheel -s /bin/bash $username

echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/wheel
chmod 440 /mnt/etc/sudoers.d/wheel

arch-chroot /mnt systemctl enable NetworkManager
arch-chroot /mnt systemctl enable sshd

cat > "/mnt/home/$username/setup-dns.sh" <<'EOF'
#!/bin/sh
set -eu

device=$(ip route show default | awk '{print $5; exit}')

if [ -z "$device" ]; then
    echo "Error: no default network interface found." >&2
    exit 1
fi

connection=$(nmcli -g GENERAL.CONNECTION device show "$device")

if [ -z "$connection" ]; then
    echo "Error: no NetworkManager connection found for $device." >&2
    exit 1
fi

echo "Configuring: $connection ($device)"

nmcli connection modify "$connection" \
    ipv4.ignore-auto-dns yes \
    ipv4.dns "1.1.1.2 1.0.0.2"

nmcli connection modify "$connection" \
    ipv6.ignore-auto-dns yes \
    ipv6.dns "2606:4700:4700::1112 2606:4700:4700::1002"

nmcli connection up "$connection"

echo "DNS configuration updated."
EOF

chmod +x "/mnt/home/$username/setup-dns.sh"
arch-chroot /mnt chown "$username:$username" "/home/$username/setup-dns.sh"

arch-chroot /mnt passwd
arch-chroot /mnt passwd "$username"
