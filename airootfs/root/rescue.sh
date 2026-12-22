# Copyright (c) 2024, 2025, 2026 acrion innovations GmbH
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

find_crypto_luks_partition() {
    local BOOTIMAGE_PARTITION=$(blkid -L "ditana-boot")

    if [[ -z "$BOOTIMAGE_PARTITION" ]]; then
        echo ""
        return
    fi

    local PARENT_DEVICE="/dev/$(lsblk -no PKNAME "$BOOTIMAGE_PARTITION")"

    if [[ -z "$PARENT_DEVICE" ]]; then
        echo ""
        return
    fi

    while IFS= read -r PARTITION; do
        if [[ "$PARTITION" != "$BOOTIMAGE_PARTITION" ]]; then
            local FSTYPE=$(blkid -o value -s TYPE "$PARTITION")

            if [[ "$FSTYPE" == "crypto_LUKS" ]]; then
                echo "$PARTITION"
                return
            fi
        fi
    done < <(lsblk -ln -o NAME,TYPE "$PARENT_DEVICE" | awk '$2 == "part" {print "/dev/" $1}')

    echo ""
}


echo -e "\033[32m--- Ditana GNU/Linux rescue system ---\033[0m"

CRYPTO_LUKS_PARTITION=$(find_crypto_luks_partition)
if [[ -n "$CRYPTO_LUKS_PARTITION" ]]; then
    while true; do
        echo -e "\033[32m--- Note: \033[33mKeyboard Layout is US\033[0m"
        cryptsetup open "$CRYPTO_LUKS_PARTITION" root
        exit_code=$?
        if [[ $exit_code -eq 0 ]] || [[ $exit_code -eq 5 ]]; then
            break; # correct passphrase or already mounted
        elif [[ $exit_code -ne 2 ]]; then # not bad passphrase (2)
            echo -e "\033[33m--- Unable to open root partition with command:\033[0m"
            echo -e "\033[33m--- cryptsetup open $CRYPTO_LUKS_PARTITION root\033[0m"
            exit 1
        fi
    done
fi

DEVICE_NAME=$(blkid -L "ditana-root")
FSTYPE=$(lsblk -no FSTYPE "$DEVICE_NAME")

echo -e "\033[32m--- Device name of root partition:\033[0m      $DEVICE_NAME"
echo -e "\033[32m--- File System Type of root partition:\033[0m $FSTYPE"

if [[ -z "$DEVICE_NAME" ]] || [[ -z "$FSTYPE" ]]; then
    lsblk -f
    echo -e "\033[33mCould not determine device name and/or file system type of root partition\033[0m"
    exit 1
fi

if [[ "$FSTYPE" == "zfs_member" ]] && ! zpool list ditana-root; then
    echo -e "\033[33m--- ZFSBootMenu malfunction! It failed to import the Ditana ZFS pool. Importing (Keyboard Layout is US!)... ---\033[0m"
    if ! zpool import -f -d /dev/disk/by-id -R /mnt ditana-root -N; then
        echo -e "\033[31m--- Failed to import the zfs pool ditana-root! ---\033[0m"
        exit 1
    fi
    
    LOAD_ENCRYPTION_KEY=""
    if [[ $(zpool get -H -o value feature@encryption ditana-root) == "active" ]]; then
       LOAD_ENCRYPTION_KEY="-l"
    fi
    
    zfs mount $LOAD_ENCRYPTION_KEY ditana-root/ROOT/default
    zfs mount $LOAD_ENCRYPTION_KEY -a
fi

# --- BEGIN restore-reboot -----------------------------------------------------
# Lifted by tests/airootfs/root/rescue-test, which cuts between BEGIN and END.
#
# Once Timeshift has restored a btrfs snapshot, the rescue system is not entered
# again before a reboot: only then does the restored snapshot become active. A
# restore moves the subvolume @ into a snapshot "Before restoring ..." and puts
# a new @ in its place, and as long as that snapshot is marked live, Timeshift
# takes it for the running system: another restore deletes the new @ first. In
# the shell the restore ran in that is right, as it still runs in the old @. A
# second entry mounts the new one, though, and there Timeshift would delete the
# system it runs in, lose its own mounts with it, put nothing in its place, and
# the disk would no longer boot.
#
# Whether a restore took place is read from what is mounted at /mnt, because the
# mount follows the old @ into the snapshot. That holds for a restore started by
# hand in the shell as well, and for one in a rescue system that is still open
# on another console. ext4, xfs and ZFS are mounted from their root, which never
# looks like that.
#
# RESTORED keeps the answer until the reboot, for whoever unmounts /mnt by hand
# before entering again: the restored snapshot waits for the reboot, and
# Timeshift goes by the time of the last boot, whatever is mounted.
#
# By the time of the last boot as the clock tells it, though. Timeshift sets
# the flag "live" in the info.json of that snapshot, and clears it once the
# snapshot is older than the last boot. Made while the clock was an hour ahead,
# the snapshot keeps it through a reboot within that hour, and the next restore
# deletes @ all the same, in the installed system the very @ it runs from: a
# hardware clock on local time does that, beside Windows, on a medium without
# network. So the flag is cleared here, in the info.json of every snapshot, by
# clear_live_flags from timeshift-live-flags.sh: on entry when nothing was
# restored since this medium started, as no system runs from a snapshot then;
# on leaving after a restore; and when an entry is refused, before the
# question. The shell of the restore may still be open on another console, and
# whoever is refused may take the reboot, or decline it and switch off later.
# Without the flag, a restore in that shell moves the new @ into a snapshot of
# its own instead of deleting it. run-ditana-installer.sh clears the flag as
# well, before the reboot it forces while something is still mounted.
#
# Should that fail, say because the files look different one day, the rescue
# system goes on regardless, and the refusal and the question on leaving warn
# that another restore before the reboot would delete the system on the disk.
#
# Before the system is mounted, what an earlier entry left mounted at /mnt is
# unmounted: mounted a second time on top of the first, @ cannot be moved, and
# Timeshift gives up the restore with "Device or resource busy". That comes
# after the check for a restore, which may have nothing but the mount to go by.
# It is left alone while a process has its working directory in there, as every
# process in the shell of a rescue system still open on another console has,
# and on ZFS, whose root dataset is mounted right after the pool is imported and
# not by zfs mount -a, which is all a later entry runs.
RESTORED="${RESTORED:-/run/ditana-restored}"
PROC_DIR="${PROC_DIR:-/proc}"
# Beside this script in /root, as run-ditana-installer.sh needs it as well.
TIMESHIFT_LIVE_FLAGS="${TIMESHIFT_LIVE_FLAGS:-${BASH_SOURCE[0]%/*}/timeshift-live-flags.sh}"
# shellcheck source=timeshift-live-flags.sh
source "$TIMESHIFT_LIVE_FLAGS"

restore_awaits_reboot() {
    if [[ $(findmnt -rno FSROOT --mountpoint /mnt) == */timeshift-btrfs/snapshots/* ]]; then
        : > "$RESTORED"
        return 0
    fi
    [[ -e $RESTORED ]]
}

unmount_earlier_entry() {
    [[ $FSTYPE != zfs_member ]] || return 0
    [[ -z $(find "$PROC_DIR" -mindepth 2 -maxdepth 2 -name cwd \( -lname /mnt -o -lname '/mnt/*' \) \
                 -print -quit 2> /dev/null) ]] || return 0
    if mountpoint -q /mnt; then
        umount -R /mnt || :
    fi
}

# Returns 0 when the rescue system must not be entered, whatever the answer, so
# there is nothing left to do; 1 when nothing was restored.
refuse_entry_until_reboot() {
    local reason="only then does the restored snapshot become active"
    restore_awaits_reboot || return 1
    clear_live_flags || reason="without it, another restore would delete the system on the disk"
    if dialog --yesno "A Timeshift snapshot was restored since this medium was started. Before the rescue system can be entered again, a reboot is needed: $reason.

Reboot now?" 10 64; then
        reboot
    fi
    return 0
}

# The shell in the chroot has taken the terminal for a process group of its own,
# and arch-chroot runs it in a PID namespace, from where it cannot give the
# terminal back to the group of this script. dialog would be in the background
# and stopped before it shows anything. Under set -m, bash hands the terminal to
# each program it runs and takes it back afterwards.
#
# The flags are cleared before the question, as its answer may be a reboot.
offer_reboot_after_restore() {
    local warning="" height=9
    restore_awaits_reboot || return 0
    if ! clear_live_flags; then
        warning=" Another restore before the reboot would delete the system on the disk."
        height=10
    fi
    set -m
    if dialog --yesno "A Timeshift snapshot was restored. It becomes active with the next reboot, which is also needed before the rescue system can be entered again.$warning

Remove the medium and reboot now?" "$height" 64; then
        reboot
    fi
    set +m
}
# --- END restore-reboot -------------------------------------------------------

if refuse_entry_until_reboot; then
    return 0 2>/dev/null || exit 0
fi
unmount_earlier_entry
clear_live_flags

set -e

echo -e "\033[32m--- Mounting... ---\033[0m"

if [[ "$FSTYPE" == "btrfs" ]]; then
    mount -o subvol=@,compress=zstd "$DEVICE_NAME" /mnt
    mount -o subvol=@home,compress=zstd "$DEVICE_NAME" /mnt/home
elif [[ "$FSTYPE" == "zfs_member" ]]; then
    zfs mount -a
else
    mount "$DEVICE_NAME" /mnt
fi

if [[ ! -d /mnt/root ]]; then
    echo -e "\033[31m--- Mounting failed! ---\033[0m"
    exit 1
fi

# Mount boot partition if present (non-ZFS systems use a separate boot partition)
BOOT_PARTITION=$(blkid -L "ditana-boot" 2>/dev/null || true)
if [[ -n "$BOOT_PARTITION" ]]; then
    mkdir -p /mnt/boot
    mount "$BOOT_PARTITION" /mnt/boot
fi

# Mount EFI partition if present
EFI_PARTITION=$(blkid -L "ditana-efi" 2>/dev/null || true)
if [[ -n "$EFI_PARTITION" ]]; then
    mkdir -p /mnt/boot/efi
    mount "$EFI_PARTITION" /mnt/boot/efi
fi

# --- BEGIN boot-repair --------------------------------------------------------
# Lifted by tests/airootfs/root/rescue-test, which cuts between BEGIN and END.
#
# Before the shell, diagnose-boot.sh is asked whether this system fails to boot
# for a reason it can repair. That is the common reason to be here at all: an
# update interrupted while it rebuilt the kernel's modules or its initramfs.
# Until then it took leaving the shell again and knowing the script existed.
# It runs on every filesystem, and checks ZFS where the system is on ZFS.
#
# Its report is kept in /var/log of the installed system and, where the medium
# allows it, on the medium as well (see diagnosis_dir). A repair that does not
# make the system boot can then be traced afterwards, on another computer,
# from the reports of every attempt.
#
# offer_boot_repair returns 0 when the system was repaired and unmounted, so
# there is nothing left to enter; 1 when the shell should follow, because
# nothing was found, the repair was declined, or it failed and left the system
# mounted for work by hand.
DIAGNOSE_BOOT="${DIAGNOSE_BOOT:-${BASH_SOURCE[0]%/*}/diagnose-boot.sh}"
# All four are read by diagnosis-medium.sh.
# shellcheck disable=SC2034
DIAG_LABEL=DITANA_DIAG
# shellcheck disable=SC2034
DIAG_MOUNT=/run/ditana-diagnosis
# shellcheck disable=SC2034
DIAG_PARTITION_MB=512
# shellcheck disable=SC2034
BOOT_CMDLINE=/proc/cmdline

# Finding, appending and mounting the medium is shared with ditana-report,
# which keeps the state of a machine nobody watches in the same place.
# Beside this script in /root, so that a quick rebuild of /root carries it.
DIAGNOSIS_MEDIUM="${DIAGNOSIS_MEDIUM:-${BASH_SOURCE[0]%/*}/diagnosis-medium.sh}"
# shellcheck source=diagnosis-medium.sh
source "$DIAGNOSIS_MEDIUM"

# The directory designated for this machine's reports on the medium, or
# failure if there is no place for it. Rescue mode was asked for a diagnosis,
# so a stick written with dd gets the partition appended if it has none.
diagnosis_dir() {
    local mnt host id
    mnt="$(mount_diagnosis_medium extend)" || return 1
    host="$(cat /mnt/etc/hostname 2>/dev/null)"
    id="$(head -c 8 /mnt/etc/machine-id 2>/dev/null)"
    mkdir -p "$mnt/${host:-ditana}-${id:-unknown}" || return 1
    echo "$mnt/${host:-ditana}-${id:-unknown}"
}

# The lines belonging to one section of the diagnosis ("Problems",
# "Cause"), excluding its heading and indentation.
section() {
    sed -n "/^$1:\$/,/^\$/p" | sed '1d;/^$/d;s/^ *//'
}

offer_boot_repair() {
    local output status problems cause plan diag="" notice=""
    local -a to=(--to /mnt/var/log) earlier=()
    [[ -f $DIAGNOSE_BOOT ]] || return 1

    if diag="$(diagnosis_dir)"; then
        to+=(--to "$diag")
        earlier=("$diag"/ditana-diagnosis-*.tar.gz)
        [[ -e ${earlier[0]} ]] || earlier=()
        echo -e "\033[32m--- Diagnostic data is also written to this medium, partition $DIAG_LABEL, folder ${diag##*/} ---\033[0m"
    else
        diag=""
    fi

    echo -e "\033[32m--- Checking why this system might not boot... ---\033[0m"
    mkdir -p /mnt/var/log
    output="$(bash "$DIAGNOSE_BOOT" --root /mnt --repair --dry-run "${to[@]}" 2>&1)"
    status=$?
    problems="$(section Problems <<<"$output")"
    cause="$(section Cause <<<"$output")"
    if (( status != 3 )); then
        [[ -n $problems ]] && printf '%s\n' "$problems"
        echo -e "\033[32m--- Boot diagnosis: nothing it could repair. The report is in /var/log of the installed system${diag:+ and on this medium}. ---\033[0m"
        return 1
    fi

    plan="$(sed -n '/^Repair plan/,/^$/p' <<<"$output")"
    if (( ${#earlier[@]} )); then
        notice="This medium holds ${#earlier[@]} earlier report(s) of this machine, the latest from $(basename "${earlier[-1]}" .tar.gz | sed 's/^ditana-diagnosis-//')."
    fi
    if ! dialog --title "This system does not boot, and it can be repaired" \
                --yes-label "Repair" --no-label "Shell" --cr-wrap --no-collapse \
                --yesno "$problems
${cause:+
Cause:
$cause
}
$plan

${notice:+$notice

}Repair, or open a shell in the installed system instead?" 0 0; then
        return 1
    fi

    if bash "$DIAGNOSE_BOOT" --root /mnt --repair "${to[@]}"; then
        umount -R /mnt 2>/dev/null
        [[ $FSTYPE == zfs_member ]] && zpool export ditana-root 2>/dev/null
        [[ -n $diag ]] && umount "$DIAG_MOUNT" 2>/dev/null
        if dialog --yesno "Repaired. Remove the medium and reboot now?" 6 50; then
            reboot
        fi
        return 0
    fi
    sync
    echo -e "\033[33m--- The repair did not succeed. The report is in /var/log of the installed system${diag:+ and on this medium}. The shell that follows is inside the installed system. ---\033[0m"
    return 1
}
# --- END boot-repair ----------------------------------------------------------

if offer_boot_repair; then
    return 0 2>/dev/null || exit 0
fi

echo -e "\033[32m--- Mounting succeeded, entering chroot ---\033[0m"
touch /mnt/root/rescue-chroot.sh
mount --bind /root/rescue-chroot.sh /mnt/root/rescue-chroot.sh
# set -e would end the script at a shell left with an error, before the question.
status=0
arch-chroot /mnt /bin/bash /root/rescue-chroot.sh || status=$?
offer_reboot_after_restore
return "$status" 2>/dev/null || exit "$status"
