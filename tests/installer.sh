#!/bin/sh
# Tests marder-install on a loop device. Needs root, no other disk is touched.
#
#   tests/installer.sh REPOSITORY PUBLIC_KEY
set -u

stop() { echo "error: $*" >&2; exit 1; }

[ $# = 2 ] || { echo "usage: installer.sh REPOSITORY PUBLIC_KEY" >&2; exit 1; }
[ "$(id -u)" = 0 ] || stop "this needs root rights"
top=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$1/index" ] || stop "no index in $1"
[ -f "$2" ] || stop "cannot read $2"
repo=$(cd "$1" && pwd)
for tool in bash blkid chroot cryptsetup curl e2fsck flock losetup lsblk mke2fs mkfs.fat mountpoint openssl perl \
	sfdisk sha256sum truncate wipefs zstd; do
	command -v "$tool" >/dev/null || stop "$tool is missing"
done
[ -f /usr/share/zoneinfo/Europe/Berlin ] || stop "the time zones are missing"

disk=
passed=0
failed=0
password='Marder: test 1234'
dir=$(mktemp -d "${TMPDIR:-/var/tmp}/marder-installer.XXXXXX") || exit 1
dir=$(cd "$dir" && pwd -P)
mnt=$dir/mnt

mounts() { awk -v d="$disk" '$1 == d || index($1, d "p") == 1 { print $2 }' /proc/mounts; }

cleanup() {
	trap '' HUP INT TERM
	if [ -n "$disk" ]; then
		mounts | sort -r | while read -r place; do
			umount -R "$place" || umount -l "$place"
			case $place in /run/marder-install.*) rmdir "$place" 2>/dev/null ;; esac
		done
		cryptsetup close marder-test 2>/dev/null
		losetup -d "$disk"
	fi
	if grep -q " $dir/" /proc/mounts; then echo "error: $dir is still in use" >&2
	else rm -rf "$dir"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

result() {
	if [ "$1" = 0 ]; then passed=$((passed + 1)); echo "ok      $2"
	else failed=$((failed + 1)); echo "FAILED  $2"; sed 's/^/        /' "$dir/out"; fi
}
ok() { text=$1; shift; "$@"; result $? "$text"; }
no() { text=$1; shift; if "$@"; then result 1 "$text"; else result 0 "$text"; fi; }
says() { grep -q -- "$1" "$dir/out"; }

mkdir "$mnt"
: > "$dir/out"
cp "$2" "$dir/test.pem"
truncate -s 6G "$dir/disk" || exit 1
disk=$(losetup -P --find --show "$dir/disk") || { disk=; stop "no loop device"; }
channel=stable

# The device must still belong to the file of this test
own_disk() {
	case $disk in /dev/loop[0-9]*) ;; *) return 1 ;; esac
	[ "$(cat "/sys/block/${disk##*/}/loop/backing_file")" = "$dir/disk" ]
}

# try NAME=VALUE... installs with the usual answers, the last value of a name counts
try() {
	own_disk || stop "$disk is not the disk of this test"
	(
		umask 077
		printf '%s\n' "disk=$disk" "confirm=$disk" hostname=test user=tester "password=$password" \
			locale=en_US.UTF-8 keymap=us timezone=UTC "channel=$channel" ssh=no "$@" > "$dir/answers"
	)
	bash "$top/installer/marder-install" --answers "$dir/answers" --repository "$repo" \
		--key "$dir/test.pem" > "$dir/out" 2>&1 < /dev/null
}

# Start and end of the disk, where every partition table is written
state() {
	{
		dd if="$disk" bs=1M count=16
		dd if="$disk" bs=1M skip=6128
	} 2>/dev/null | sha256sum
}
unchanged() { [ "$(state)" = "$before" ] && [ -z "$(mounts)" ]; }

# refused TEXT MESSAGE NAME=VALUE...
refused() {
	what=$1 message=$2
	shift 2
	no "$what is refused" try "$@"
	ok "$what is named" says "$message"
	ok "$what changes nothing" unchanged
}

id_of() { blkid -c /dev/null -s PARTUUID -o value "$1"; }
type_of() { blkid -c /dev/null -s TYPE -o value "$1"; }
source_of() { awk -v p="$1" '$1 !~ /^#/ && $2 == p { print $1 }' "$mnt/etc/fstab"; }
# The same library checks the password at the login
crypted() {
	python3 - "$@" <<'EOF'
import ctypes, sys
crypt = ctypes.CDLL("libcrypt.so.2").crypt
crypt.restype = ctypes.c_char_p
print((crypt(sys.argv[1].encode(), sys.argv[2].encode()) or b"").decode())
EOF
}
hash_of() { awk -F : -v n="$1" '$1 == n { print $2 }' "$mnt/etc/shadow"; }
root_locked() { case $(hash_of root) in '!'*|'*'*) ;; *) return 1 ;; esac; }
has_password() { case $(hash_of "$1") in '$'*) ;; *) return 1 ;; esac; }
in_wheel() { grep -Eq "^wheel:[^:]*:[^:]*:(.*,)?$1(,.*)?\$" "$mnt/etc/group"; }
same_kernel() {
	for kernel in "$mnt"/usr/lib/modules/*/vmlinuz; do
		cmp -s "$kernel" "$mnt/boot/marder/linux.efi" && return
	done
	return 1
}

active_at() { od -An -t x1 -j 446 -N 1 "$1" | tr -d ' '; }
bios_disk() {
	rm -f "$dir/bios"
	truncate -s 4M "$dir/bios"
	bash -euc '. "$1/installer/setup.sh"; root=$2; install_bios_loader "$3" "$4"' sh "$top" "$mnt" "$dir/bios" "$1" > "$dir/out" 2>&1
}
number_at() { od -An -t u8 -j "$1" -N 8 "$disk" | tr -d ' '; }
same_boot() {
	[ "$(number_at 92)" = 2048 ] && cmp -s -n 92 "$disk" "$mnt/usr/lib/grub/i386-pc/boot.img" &&
		cmp -s -i 100 -n 340 "$disk" "$mnt/usr/lib/grub/i386-pc/boot.img"
}
same_core() {
	core=$mnt/usr/lib/grub/i386-pc/core.img
	[ "$(number_at $((2048 * 512 + 500)))" = 2049 ] &&
		cmp -s -i $((2048 * 512 + 512)):512 -n $(($(wc -c < "$core") - 512)) "$disk" "$core"
}

# check_system HOSTNAME USER LOCALE KEYMAP TIMEZONE SSH
check_system() {
	ok "nothing stays mounted" [ -z "$(mounts)" ]
	no "the password is not shown" grep -qF -- "$password" "$dir/out"

	sfdisk -d "$disk" > "$dir/out" 2>&1
	ok "GPT" says "^label: gpt"
	ok "three partitions" [ "$(grep -c '^/dev/.* : start=' "$dir/out")" = 3 ]
	ok "type of the EFI partition" says "^${disk}p1 :.*type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
	ok "type of the system partition" says "^${disk}p2 :.*type=0FC63DAF-8483-4772-8E79-3D69D8477DE4"
	ok "type of the BIOS partition" says "^${disk}p3 : start= *2048, size= *2048, type=21686148-6449-6E6F-744E-656564454649"
	ok "EFI partition has FAT" [ "$(type_of "${disk}p1")" = vfat ]
	ok "system partition has ext4" [ "$(type_of "${disk}p2")" = ext4 ]
	e2fsck -fn "${disk}p2" > "$dir/out" 2>&1
	result $? "file system has no errors"

	efi_id=$(id_of "${disk}p1")
	root_id=$(id_of "${disk}p2")
	mount -t ext4 -o ro "${disk}p2" "$mnt" > "$dir/out" 2>&1 &&
		mount -t vfat -o ro "${disk}p1" "$mnt/boot" >> "$dir/out" 2>&1
	result $? "mount the new system"
	mountpoint -q "$mnt/boot" || { ! mountpoint -q "$mnt" || umount "$mnt"; return; }

	ok "ids are different" [ "$root_id" != "$efi_id" ]
	ok "the home directory is private" [ "$(stat -c %a "$mnt/home/$2")" = 700 ]
	cat "$mnt/etc/fstab" > "$dir/out"
	ok "fstab names the system partition" [ "$(source_of /)" = "PARTUUID=${root_id:-none}" ]
	ok "fstab names the EFI partition" [ "$(source_of /boot)" = "PARTUUID=${efi_id:-none}" ]
	cat "$mnt/boot/loader/entries/marder.conf" > "$dir/out"
	ok "loader starts the system partition" says "^options root=PARTUUID=${root_id:-none} "
	ok "loader starts the kernel" says "^linux /marder/linux.efi\$"
	ok "loader uses this entry" grep -q '^default marder.conf$' "$mnt/boot/loader/loader.conf"
	ok "loader is installed" [ -s "$mnt/boot/EFI/BOOT/BOOTX64.EFI" ]
	ok "loader for the BIOS has its settings" grep -q '^blscfg$' "$mnt/boot/grub/grub.cfg"
	ok "loader for the BIOS is in the first sector" same_boot
	ok "it finds its second part" same_core
	if [ -d /sys/firmware/efi ]; then active=00; else active=80; fi
	ok "only old computers see an active partition" [ "$(active_at "$disk")" = $active ]
	ok "disk for a computer without UEFI" bios_disk /none
	ok "has an active partition" [ "$(active_at "$dir/bios")" = 80 ]
	ok "disk for a computer with UEFI" bios_disk /sys
	ok "has no active partition" [ "$(active_at "$dir/bios")" = 00 ]
	ok "kernel is the installed one" same_kernel

	: > "$dir/out"
	ok "host name" [ "$(cat "$mnt/etc/hostname")" = "$1" ]
	ok "locale" [ "$(cat "$mnt/etc/locale.conf")" = "LANG=$3" ]
	ok "keyboard" [ "$(head -n 1 "$mnt/etc/vconsole.conf")" = "KEYMAP=$4" ]
	ok "keyboard of the login window" grep -qx "XKBLAYOUT=${4%%-*}" "$mnt/etc/vconsole.conf"
	ok "time zone" [ "$(readlink "$mnt/etc/localtime")" = "../usr/share/zoneinfo/$5" ]
	ok "time zone exists" [ -f "$mnt/usr/share/zoneinfo/$5" ]
	ok "channel" [ "$(sed -n 's/^channel=//p' "$mnt/etc/emperor/emperor.conf")" = "$channel" ]
	ok "address of the updates" grep -qx 'server=https://github.com/MarderLinux/packages/releases/download/{channel}-{arch}' "$mnt/etc/emperor/emperor.conf"
	ok "keys of the distribution" [ -s "$mnt/etc/emperor/keys/marder.pem" -a -s "$mnt/etc/emperor/keys/marder-spare.pem" ]
	no "no setting is there twice" ls "$mnt"/etc/emperor/keys/*.new "$mnt"/etc/emperor/*.new
	ok "machine-id exists" [ -f "$mnt/etc/machine-id" ]
	no "machine-id is empty" [ -s "$mnt/etc/machine-id" ]
	ok "user is in wheel" in_wheel "$2"
	ok "user has a password" has_password "$2"
	ok "user has a home directory" [ -d "$mnt/home/$2" ]
	ok "it belongs to the user" [ "$(stat -c %u:%g "$mnt/home/$2")" = "$(awk -F : -v n="$2" '$1 == n { print $3 ":" $4 }' "$mnt/etc/passwd")" ]
	hash=$(hash_of "$2")
	ok "it is the right password" [ "$(crypted "$password" "${hash:-none}")" = "$hash" ]
	ok "root is locked" root_locked
	no "the password is not stored" grep -rqF -- "$password" "$mnt/etc" "$mnt/var/log"
	link=$mnt/etc/systemd/system/multi-user.target.wants/sshd.service
	if [ "$6" = yes ]; then ok "sshd is on" [ -L "$link" ]
	else no "sshd is off" [ -L "$link" ]; fi

	umount "$mnt/boot"
	umount "$mnt"
}

firmware_for() { sh -c '. "$1/installer/setup.sh"; firmware_packages "$2"' sh "$top" "$dir/drivers"; }
mkdir -p "$dir/drivers/bnx2" "$dir/drivers/e1000e/0000:03:00.0"
ok "no firmware for other network cards" [ -z "$(firmware_for)" ]
mkdir "$dir/drivers/bnx2/0000:02:00.0" "$dir/drivers/bnx2/0000:02:00.1"
ok "firmware for Broadcom network cards" [ "$(firmware_for)" = firmware-network ]
rm -r "$dir/drivers/bnx2"
mkdir -p "$dir/drivers/r8169/0000:04:00.0"
ok "firmware for Realtek network cards" [ "$(firmware_for)" = firmware-network ]

# The answers of modprobe and modinfo do not depend on the kernel of this computer
usb_for() {
	sh -c '. "$1/installer/setup.sh"
		modprobe() { case $2 in *p5370*) echo rt2800usb ;; sdio:*dB723*) echo r8723bs ;; usb:*icE0*) echo btusb ;; *) echo usbhid ;; esac; }
		modinfo() { case $3 in rt2800usb) d=net/wireless ;; r8723bs) d=staging/rtl8723bs ;; btusb) d=bluetooth ;; *) d=hid ;; esac; echo "/kernel/drivers/$d/$3.ko"; }
		usb_packages "$2"' sh "$top" "$dir/usb"
}
mkdir -p "$dir/usb/1-1:1.0" "$dir/usb/1-2:1.0" "$dir/usb/usb1"
echo usb:v046DpC31Cd0110dc00dsc00dp00ic03isc01ip01in00 > "$dir/usb/1-1:1.0/modalias"
echo usb:v8087p0A2Bd0010dcE0dsc01dp01icE0isc01ip01in00 > "$dir/usb/1-2:1.0/modalias"
ok "no firmware for a keyboard and Bluetooth of Intel" [ -z "$(usb_for)" ]
mkdir "$dir/usb/1-3:1.0"
echo usb:v148Fp5370d0101dc00dsc00dp00icFFiscFFipFFin00 > "$dir/usb/1-3:1.0/modalias"
ok "firmware for a WiFi stick" [ "$(usb_for)" = firmware-wireless ]
rm -rf "$dir/usb/1-3:1.0"
mkdir "$dir/usb/mmc0:0001:1"
echo sdio:c07v024CdB723 > "$dir/usb/mmc0:0001:1/modalias"
ok "firmware for the WiFi of a tablet" [ "$(usb_for)" = firmware-wireless ]

tablet_for() { sh -c '. "$1/installer/setup.sh"; tablet_packages "$2"' sh "$top" "$dir/acpi" | tr '\n' ' '; }
mkdir -p "$dir/acpi/PNP0C0A:00"
ok "no firmware for the sound of other computers" [ -z "$(tablet_for)" ]
mkdir "$dir/acpi/80860F28:00"
ok "firmware for the sound of a tablet" [ "$(tablet_for)" = "firmware-sound firmware-sound-intel " ]
# device NUMBER CLASS VENDOR
device() {
	mkdir -p "$dir/devices/$1"
	echo "$2" > "$dir/devices/$1/class"
	echo "$3" > "$dir/devices/$1/vendor"
}
hardware_for() { sh -c '. "$1/installer/setup.sh"; hardware_packages "$2"' sh "$top" "$dir/devices" | tr '\n' ' '; }
device 1 0x030000 0x1234
ok "no firmware for the graphics of a virtual machine" [ -z "$(hardware_for)" ]
device 1 0x030000 0x1002
device 2 0x028000 0x8086
device 3 0x040300 0x8086
device 4 0x028000 0x14c3
ok "firmware for the devices of a laptop" [ "$(hardware_for)" = \
	"firmware-graphics firmware-sound firmware-sound-intel firmware-wireless firmware-wireless-intel " ]
device 1 0x030200 0x10de
ok "firmware for graphics from NVIDIA" sh -c 'case $1 in *firmware-nvidia*) ;; *) exit 1 ;; esac' sh "$(hardware_for)"

processor_for() { sh -c '. "$1/installer/setup.sh"; processor_packages "$2"' sh "$top" "$dir/cpuinfo"; }
printf 'vendor_id\t: GenuineIntel\nflags\t\t: fpu vme\nvendor_id\t: GenuineIntel\n' > "$dir/cpuinfo"
ok "updates for processors from Intel" [ "$(processor_for)" = microcode-intel ]
printf 'vendor_id\t: AuthenticAMD\nflags\t\t: fpu vme\n' > "$dir/cpuinfo"
ok "updates for processors from AMD" [ "$(processor_for)" = microcode-amd ]
printf 'vendor_id\t: AuthenticAMD\nflags\t\t: fpu hypervisor vme\n' > "$dir/cpuinfo"
ok "no updates in a virtual machine" [ -z "$(processor_for)" ]

# The start menu of the firmware, in a directory instead of the real one
menu=$dir/menu
vendor=8be4df61-93ca-11d2-aa0d-00e098032b8c
mkdir -p "$menu/part" "$menu/vars"
echo 1 > "$menu/part/partition"
echo 4096 > "$menu/part/start"
echo 2097152 > "$menu/part/size"
printf '\007\0\0\0\001\040\002\040' > "$menu/vars/BootOrder-$vendor"
echo other > "$menu/vars/Boot0000-$vendor"
menu_entry() {
	bash -euc '. "$1/installer/setup.sh"; boot_entry Test 512 00112233-4455-6677-8899-aabbccddeeff "$2/part" "\\A" "$2/vars"' sh "$top" "$menu" > "$dir/out" 2>&1
}
hex() { od -An -v -tx1 "$menu/vars/$1-$vendor" | tr -d ' \n'; }
ok "entry for the start menu" menu_entry
ok "names the partition and the loader" [ "$(hex Boot0001)" = "0700000001000000380054006500730074000000$(
	)04012a00010000000010000000000000000020000000000033221100554477668899aabbccddeeff0202$(
	)04040a005c00410000007fff0400" ]
ok "the entry is the first one" [ "$(hex BootOrder)" = 07000000010001200220 ]
ok "the same entry again" menu_entry
no "needs no second one" [ -e "$menu/vars/Boot0002-$vendor" ]
ok "the order stays" [ "$(hex BootOrder)" = 07000000010001200220 ]
# Computers from HP look for the name that Windows uses
hp=$dir/hp
hp_boot() {
	rm -rf "$hp"
	mkdir -p "$hp/EFI/BOOT" "$hp/loader"
	echo 64 > "$hp/EFI/BOOT/BOOTX64.EFI"
	echo 32 > "$hp/EFI/BOOT/BOOTIA32.EFI"
	printf 'default marder.conf\ntimeout 3\n' > "$hp/loader/loader.conf"
	echo "$1" > "$hp/vendor"
	[ -z "$2" ] || echo "$2" > "$hp/size"
	bash -euc '. "$1/installer/setup.sh"; hp_loader "$2" "$2/vendor" "$2/size"' sh "$top" "$hp" > "$dir/out" 2>&1
}
windows=$hp/EFI/Microsoft/Boot/bootmgfw.efi
ok "HP with 32-bit firmware" hp_boot Hewlett-Packard 32
ok "gets the loader with 32 bits" cmp -s "$windows" "$hp/EFI/BOOT/BOOTIA32.EFI"
ok "the copy is not in the menu" grep -q '^auto-entries no$' "$hp/loader/loader.conf"
ok "HP with 64-bit firmware" hp_boot HP 64
ok "gets the loader with 64 bits" cmp -s "$windows" "$hp/EFI/BOOT/BOOTX64.EFI"
ok "HP that started with the BIOS" hp_boot HP ""
no "needs no copy" [ -e "$hp/EFI/Microsoft" ]
ok "computer from somebody else" hp_boot "HPE Example" 64
no "gets no copy" [ -e "$hp/EFI/Microsoft" ]
no "keeps its menu" grep -q auto-entries "$hp/loader/loader.conf"
code=$dir/microcode
microcode() { bash "$top/installer/marder-microcode" "$code/boot" "$code/root" > "$dir/out" 2>&1; }
mkdir -p "$code/boot" "$code/root/usr/lib/firmware/intel-ucode" "$code/root/usr/lib/firmware/amd-ucode"
ok "without a boot loader nothing happens" microcode
no "no image yet" [ -e "$code/boot/marder" ]
mkdir -p "$code/boot/marder" "$code/boot/loader/entries"
printf 'title Test\nlinux /marder/linux.efi\ninitrd /marder/initramfs.img\noptions quiet\n' > "$code/boot/loader/entries/marder.conf"
ok "without updates nothing changes" microcode
no "no entry for a missing image" grep -q microcode "$code/boot/loader/entries/marder.conf"
printf one > "$code/root/usr/lib/firmware/intel-ucode/06-01-01"
printf three > "$code/root/usr/lib/firmware/intel-ucode/06-01-02"
printf amd > "$code/root/usr/lib/firmware/amd-ucode/microcode_amd.bin"
ok "the image with the updates is made" microcode
ok "a second time too" microcode
cat "$code/boot/loader/entries/marder.conf" > "$dir/out"
ok "it is loaded once and first" [ "$(grep '^initrd' "$dir/out" | tr '\n' ' ')" = "initrd /marder/microcode.img initrd /marder/initramfs.img " ]
mkdir "$code/files"
python3 - "$code/boot/marder/microcode.img" "$code/files" > "$dir/out" 2>&1 <<'EOF'
import os, sys
data, place = open(sys.argv[1], "rb").read(), 0
while True:
    size, length = int(data[place + 54:place + 62], 16), int(data[place + 94:place + 102], 16)
    name = data[place + 110:place + 109 + length].decode()
    if name == "TRAILER!!!":
        break
    start = (place + 110 + length + 3) // 4 * 4
    place = (start + size + 3) // 4 * 4
    if size:
        file = os.path.join(sys.argv[2], name)
        os.makedirs(os.path.dirname(file), exist_ok=True)
        open(file, "wb").write(data[start:start + size])
EOF
ok "updates for Intel are in it" [ "$(cat "$code/files/kernel/x86/microcode/GenuineIntel.bin")" = onethree ]
ok "updates for AMD are in it" [ "$(cat "$code/files/kernel/x86/microcode/AuthenticAMD.bin")" = amd ]

mke2fs -q -F -t ext4 -L old "$disk" || exit 1
mount -t ext4 "$disk" "$mnt" || exit 1
no "a mounted disk is refused" try
ok "a mounted disk is named" says "in use"
umount "$mnt" || exit 1
ok "the old file system is still there" [ "$(type_of "$disk")" = ext4 ]

before=$(state)
refused "a wrong confirmation" "Nothing was changed" confirm=/dev/null
refused "a missing confirmation" "Nothing was changed" confirm=
refused "a missing disk" "answer for disk" disk= confirm=
refused "a short password" "at least 8 characters" password=1234567
refused "a password that is too long" "longer than 512 characters" "password=$(printf %0513d 0)"
# A device below a driver that is a module, and one below a driver of the kernel
eval "$(sed -n '/^built_in() {/,/^}/p' "$top/installer/marder-install")"
if [ -s /proc/modules ]; then
	read -r module _ < /proc/modules
	mkdir -p "$dir/device/reader/card" "$dir/module/$module" "$dir/module/not_a_module" "$dir/device/reader/driver"
	ln -s "$dir/module/$module" "$dir/device/reader/driver/module"
	no "a driver that is a module is found" built_in "$dir/device/reader/card"
	ln -sfn "$dir/module/not_a_module" "$dir/device/reader/driver/module"
	ok "a driver of the kernel is good" built_in "$dir/device/reader/card"
fi
refused "a bad host name" "answer for hostname" hostname=Bad_Name
refused "a host name with a hyphen at the end" "answer for hostname" hostname=marder-
refused "the user name root" "answer for user" user=root
refused "a user name that a package needs" "This name is reserved" user=postgres
refused "an unknown time zone" "answer for timezone" timezone=Nowhere/None
if grep -Eq '^marder-(desktop|plasma)[[:space:]]' "$repo/index"; then
	refused "the desktop on a small disk" "smaller than 16 GB" system=desktop
else
	refused "a desktop without its packages" "no packages for the desktop" system=desktop
fi
if grep -q '^marder-light[[:space:]]' "$repo/index"; then
	refused "the light desktop on a small disk" "smaller than 16 GB" system=light
else
	refused "the light desktop without its packages" "no packages for the" system=light
fi
refused "a package that is not there" "not on this medium, nothing was changed: not-there" "packages=server not-there"
refused "an unknown keyboard" "answer for keymap" keymap=de-latin
good=$repo
repo=$dir/incomplete
mkdir "$repo" && ln -s "$good"/* "$repo/" && rm "$repo/index" "$repo/index.sig" || exit 1
cp "$good/index.sig" "$repo/"
awk -F "\t" 'BEGIN { OFS = FS } NR > 1 && $1 == "bash" { $6 = $6 " not-there" } { print }' "$good/index" > "$repo/index"
missing=$(awk '/^missing=/, /repository\/index/' "$top/installer/marder-install")
ok "a missing dependency is found" [ "$(packages=bash repository=$repo sh -c "$missing"'; echo $missing')" = not-there ]
ok "a complete medium has all dependencies" [ -z "$(packages=server repository=$good sh -c "$missing"'; echo $missing')" ]
repo=$dir/damaged
first=$(cd "$good" && ls ./*.emperor.tar.zst | head -n 1)
mkdir "$repo" && ln -s "$good"/* "$repo/" && rm "$repo/$first" && echo damaged > "$repo/$first" || exit 1
refused "a damaged package" "damaged packages on this medium"
repo=$good
# Names that packages create must not be free for users
sed -n '/^is_user()/,/^}/p' "$top/installer/marder-install" > "$dir/check"
name_ok() { bash -c 'bad() { return 1; }; . "$1"; is_user "$2"' - "$dir/check" "$1" > "$dir/out" 2>&1; }
ok "an ordinary name is free" name_ok tester
names=$({ sed -n 's/^[ug]!* *\([^ ]*\) .*/\1/p' /usr/lib/sysusers.d/*.conf
	sed -n "s/^\(echo\|printf\) 'u!* \([^ ]*\) .*/\2/p" "$top"/recipes/*/build; } | sort -u)
ok "there are names to check" [ -n "$names" ]
for name in $names; do
	case $name in systemd*) continue ;; esac
	no "the name $name is reserved" name_ok "$name"
done
if [ ! -d /sys/firmware/efi ] && losetup --sector-size 4096 "$disk" 2>/dev/null; then
	refused "a disk that the BIOS cannot start" "the BIOS cannot start $disk"
	losetup --sector-size 512 "$disk"
else echo "SKIPPED a disk that the BIOS cannot start"
fi

try hostname=marder-one user=first locale=de_DE.UTF-8 keymap=de-latin1 timezone=Europe/Berlin ssh=yes
r=$?
result $r "install over an old file system"
[ $r != 0 ] || check_system marder-one first de_DE.UTF-8 de-latin1 Europe/Berlin yes

before=$(state)
[ $r != 0 ] || refused "a partition" "is not a disk" "disk=${disk}p2" "confirm=${disk}p2"

old_id=${root_id:-}
try hostname=two user=second
r=$?
result $r "install over an old system"
[ $r != 0 ] || check_system two second en_US.UTF-8 us UTC no
[ $r != 0 ] || ok "the new system has new ids" [ "$root_id" != "$old_id" ]

# Encrypted system
passphrase='Marder: secret 5678'
before=$(state)
refused "a short passphrase" "the passphrase needs at least 8 characters" encrypt=yes passphrase=1234567
try encrypt=yes "passphrase=$passphrase"
r=$?
result $r "install with encryption"
if [ $r = 0 ]; then
	ok "nothing stays mounted" [ -z "$(mounts)" ]
	no "nothing stays open" ls /dev/mapper/marder-install-*
	no "the passphrase is not shown" grep -qF -- "$passphrase" "$dir/out"
	ok "the system partition is encrypted" [ "$(type_of "${disk}p2")" = crypto_LUKS ]
	no "a wrong passphrase does not open it" sh -c "echo wrong | cryptsetup open --type luks --key-file - ${disk}p2 marder-test 2>/dev/null"
	printf %s "$passphrase" | cryptsetup open --type luks --key-file - "${disk}p2" marder-test > "$dir/out" 2>&1
	result $? "the passphrase opens it"
	mount -o ro /dev/mapper/marder-test "$mnt" && mount -o ro "${disk}p1" "$mnt/boot"
	cat "$mnt/boot/loader/entries/marder.conf" > "$dir/out"
	ok "loader names the encrypted partition" says "^options root=/dev/mapper/marder-root marder.crypt=$(cryptsetup luksUUID "${disk}p2") "
	ok "loader starts the initramfs" says "^initrd /marder/initramfs.img\$"
	ok "fstab names the opened disk" [ "$(source_of /)" = /dev/mapper/marder-root ]
	zstd -dc "$mnt/boot/marder/initramfs.img" | cpio -t > "$dir/out" 2>&1 || python3 - "$mnt/boot/marder/initramfs.img" > "$dir/out" <<'EOF'
import subprocess, sys
data = subprocess.run(["zstd", "-dc", sys.argv[1]], stdout=subprocess.PIPE, check=True).stdout
place = 0
while True:
    size, length = int(data[place + 54:place + 62], 16), int(data[place + 94:place + 102], 16)
    name = data[place + 110:place + 109 + length].decode()
    if name == "TRAILER!!!":
        break
    print(name)
    place = (place + 110 + length + 3) // 4 * 4
    place = (place + size + 3) // 4 * 4
EOF
	for file in init usr/bin/cryptsetup usr/bin/switch_root usr/lib/ld-linux-x86-64.so.2 dev/console; do
		ok "initramfs contains $file" grep -qx "$file" "$dir/out"
	done
	no "the passphrase is not stored" grep -rqF -- "$passphrase" "$mnt/etc" "$mnt/boot"
	umount "$mnt/boot"
	umount "$mnt"
	cryptsetup close marder-test
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
