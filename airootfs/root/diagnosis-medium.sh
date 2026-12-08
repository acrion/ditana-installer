# shellcheck shell=bash
# Copyright (c) 2026 acrion innovations GmbH
# Authors: Stefan Zipproth, s.zipproth@acrion.ch
#
# This file is part of Ditana Installer, see
# https://github.com/acrion/ditana-installer and https://ditana.org/installer.
#
# Ditana Installer is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# Ditana Installer is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Ditana Installer. If not, see <https://www.gnu.org/licenses/>.

# The diagnosis medium: a FAT partition labelled DITANA_DIAG that the live
# system writes its reports to, so that they can be read on another computer
# after the machine that wrote them has been switched off.
#
# Sourced, not executed: by rescue.sh, which keeps the boot diagnosis there,
# and by ditana-report, which keeps the state of a machine nobody is watching
# there. Nothing in here runs at load time.
#
# A partition with that label is used wherever it is, so a second stick
# prepared with `mkfs.vfat -n DITANA_DIAG` serves as well as the boot stick.
# Where there is none, one is appended to the boot stick -- if the caller
# allows it and the stick was written with dd.

: "${DIAG_LABEL:=DITANA_DIAG}"
: "${DIAG_MOUNT:=/run/ditana-diagnosis}"
: "${DIAG_PARTITION_MB:=512}"
: "${BOOT_CMDLINE:=/proc/cmdline}"

# The disk from which this medium was booted, provided it is a USB disk capable
# of being written to. A DVD, an image file contained within another medium
# (Ventoy, for example), and any entity that is not a whole disk do not meet
# the criteria.
#
# archiso unmounts the medium after transferring the system into RAM, an
# action performed whenever sufficient RAM is available. The medium is
# subsequently located using the UUID that archiso was told to look for.
boot_medium_disk() {
    local source disk uuid
    source="$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null)"
    if [[ -z $source ]]; then
        uuid="$(tr ' ' '\n' < "$BOOT_CMDLINE" | sed -n 's/^archisosearchuuid=//p')"
        [[ -n $uuid ]] && source="$(blkid -U "$uuid" 2>/dev/null)"
    fi
    [[ -n $source ]] || return 1
    if [[ "$(lsblk -dnro TYPE "$source")" == part ]]; then
        disk="/dev/$(lsblk -dnro PKNAME "$source")"
    else
        disk="$source"
    fi
    [[ "$(lsblk -dnro TYPE "$disk")" == disk && "$(lsblk -dnro TRAN "$disk")" == usb \
       && "$(lsblk -dnro RO "$disk")" == 0 ]] || return 1
    echo "$disk"
}

# A stick created using dd holds the image's two partitions and nothing beyond
# them, regardless of the stick's total size. A third partition within that
# free space takes the reports. It is formatted as FAT, enabling any computer
# to read it, while the image's native partitions and its boot code remain
# untouched. A stick with any alternative layout is preserved exactly as it
# is.
add_diagnosis_partition() {
    local disk dump end total start size part
    disk="$(boot_medium_disk)" || return 1
    dump="$(sfdisk -d "$disk" 2>/dev/null)" || return 1
    [[ $dump == *"label: dos"* && $dump == *"sector-size: 512"* ]] || return 1
    (( $(grep -c ' : start=' <<<"$dump") == 2 )) || return 1
    end="$(sed -n 's/.*start= *\([0-9]*\), size= *\([0-9]*\).*/\1 \2/p' <<<"$dump" \
           | awk '{ e = $1 + $2; if (e > m) m = e } END { print m + 0 }')"
    total="$(blockdev --getsz "$disk")" || return 1
    # The image concludes slightly after its last partition: xorriso fills the
    # gap with padding and places the image's GPT backup in that space. A
    # distance of one MiB ensures separation from both.
    start=$(( (end + 2048 + 2047) / 2048 * 2048 ))
    size=$(( DIAG_PARTITION_MB * 2048 ))
    (( start + size <= total )) || size=$(( total - start ))
    (( size >= 64 * 2048 )) || return 1
    # The disk is currently in use, so the kernel is unable to read its
    # partition table once more. partx adds just the new partition instead.
    printf 'start=%s, size=%s, type=c\n' "$start" "$size" \
        | sfdisk --append --no-reread --no-tell-kernel --wipe never "$disk" >/dev/null 2>&1 || return 1
    partx --add --nr 3 "$disk" 2>/dev/null || return 1
    udevadm settle 2>/dev/null
    part="${disk}3"
    wipefs -aq "$part" >/dev/null 2>&1 && mkfs.vfat -n "$DIAG_LABEL" "$part" >/dev/null 2>&1 || return 1
    echo "$part"
}

# Mount the diagnosis medium at DIAG_MOUNT and print that path, or fail if there
# is none. With "extend", a stick written with dd gets the partition appended
# when no medium labelled DITANA_DIAG exists yet; without it, only a medium that
# is already there is used. Rescue mode extends: somebody asked it for a
# diagnosis. A report the live system writes of its own accord extends only
# when the machine runs headless, which is for its caller to decide.
mount_diagnosis_medium() {
    local extend="${1:-}" dev
    dev="$(blkid -L "$DIAG_LABEL" 2>/dev/null)" || dev=""
    if [[ -z $dev && $extend == extend ]]; then
        dev="$(add_diagnosis_partition)" || dev=""
    fi
    [[ -n $dev ]] || return 1
    mkdir -p "$DIAG_MOUNT"
    mountpoint -q "$DIAG_MOUNT" || mount "$dev" "$DIAG_MOUNT" 2>/dev/null || return 1
    echo "$DIAG_MOUNT"
}
