#!/usr/bin/env bash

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

# Before anything else. Whatever the installer and the programs it starts
# create without stating a mode gets its mode from the umask: pacstrap leaves
# the directories on the way to its own to it, and so do the chroot scripts in
# chroot-install.sh and ditana-config, and the rescue system below. The
# login.defs of the medium also specifies 022, but the installation must not
# depend on a file from the medium. The tmux session below sets 022 once more
# for the installer: a tmux server that is already running would not pass
# this one on.
umask 022

# Apply the Ditana VT palette. OSC P sequences are interpreted only by
# the Linux console driver — on graphical terminals (xterm, kitty, foot,
# serial consoles) they would surface as visible garbage, so we gate on
# TERM=linux. DIALOGRC is exported unconditionally: dialog honours it
# regardless of which terminal type it runs in.
apply_vt_palette() {
    if [[ "$TERM" == "linux" ]]; then
        printf '\e]P00d1117\e]P1f85149\e]P23fb950\e]P3ffbb00\e]P458a6ff\e]P5d2a8ff\e]P639c5cf\e]P7e6edf3\e]P8484f58\e]P9ff7b72\e]PA56d364\e]PBffd966\e]PC79c0ff\e]PDd2a8ff\e]PE56d4dd\e]PFe6edf3'
    fi
}
export DIALOGRC=/root/installer.dialogrc
apply_vt_palette  # (A) Before the rescue-mode dialog further down.

# The rescue prompt below is the one dialog the installer draws before Raku
# starts, so the answer file's own gate cannot reach it. It would wait forever
# on a machine that already carries a Ditana installation -- exactly the case
# a nightly test loop reinstalling over yesterday's run produces. An answer
# file means somebody wants an installation, not a rescue system, so this
# repeats just enough of Autoinstall's search to know one is there.
# --- BEGIN answer-file-present ------------------------------------------------
# Lifted by tests/airootfs/root/run-ditana-installer-test, which cuts between
# BEGIN and END.
#
# A config drive (DITANA_AUTO) counts only when it carries autoinstall.kdl. One
# with nothing but ssh keys on it means that somebody wants to get in, not
# that an installation is wanted, so the rescue prompt stays where it was.
CMDLINE_FILE="${CMDLINE_FILE:-/proc/cmdline}"
CONFIG_DEVICE="${CONFIG_DEVICE:-/dev/disk/by-label/DITANA_AUTO}"
ROOT_ANSWER_FILE="${ROOT_ANSWER_FILE:-/root/autoinstall.kdl}"
config_drive_has_answer_file() {
    local mnt found=1
    [[ -e $CONFIG_DEVICE ]] || return 1
    mnt="$(mktemp -d)" || return 1
    if mount -o ro "$CONFIG_DEVICE" "$mnt" 2>/dev/null; then
        [[ -f $mnt/autoinstall.kdl ]] && found=0
        umount "$mnt"
    fi
    rmdir "$mnt" 2>/dev/null
    return $found
}
answer_file_present() {
    grep -q 'ditana\.autoinstall=' "$CMDLINE_FILE" 2>/dev/null && return 0
    config_drive_has_answer_file && return 0
    [[ -f $ROOT_ANSWER_FILE ]] && return 0
    return 1
}
# --- END answer-file-present --------------------------------------------------

if [[ "$(whoami)" == "root" ]] && [[ ! -f /tmp/ditana-set-font.sh ]] \
   && ! answer_file_present && blkid -L "ditana-root"; then
    if dialog --yesno "Detected Ditana installation. Enter rescue system?" 5 56; then
        source ./rescue.sh
        exit 0
    else
        UNEXPECTED_MOUNTS=""
        while IFS= read -r MOUNT; do
            [[ -z "$MOUNT" ]] && continue
            [[ "$MOUNT" =~ ^/run/archiso/ ]] && continue
            UNEXPECTED_MOUNTS="${UNEXPECTED_MOUNTS}${MOUNT}\n"
        done < <(lsblk -no MOUNTPOINTS)

        if [[ -n "$UNEXPECTED_MOUNTS" ]]; then
            # The shell of a restore may still be open on another console, with
            # Timeshift's flag live still set, which rescue.sh clears only on
            # leaving it. Set while the clock was ahead, the flag would survive
            # the reboot, and the next restore in the installed system would
            # delete the very system it runs from (timeshift-live-flags.sh).
            # Cleared before the message, as whoever reads it may switch off
            # instead.
            DEVICE_NAME=$(blkid -L "ditana-root")
            FSTYPE=$(lsblk -no FSTYPE "$DEVICE_NAME")
            # shellcheck source=timeshift-live-flags.sh
            source ./timeshift-live-flags.sh
            clear_live_flags

            dialog --msgbox "Error: Unexpected filesystems are mounted.

The following mounts were detected:
$(echo -e "$UNEXPECTED_MOUNTS")
This typically happens when rescue mode was previously
entered but not properly exited.

The system will now reboot to ensure a clean state
for installation." 15 60

            reboot
        fi
    fi
fi

if [[ $TERM == "linux" ]]; then
    setfont ter-112n
    export TERMINAL_COLUMNS=$(tput cols)
    export TERMINAL_LINES=$(tput lines)
    setfont ter-118b
    apply_vt_palette  # (B) setfont can drop the palette on some kernels.
fi

export PARENT_TERM=$TERM
source ditana-version.sh

while true; do
    apply_vt_palette  # (C) Safety net: the font-change loop sources a
                      # script that runs setfont again before re-entry.
    tmux kill-session -t ditana 2>/dev/null || true

    # A new session gets the umask of the tmux server, not that of the client
    # that asks for it. The umask set at the top reaches the installer only
    # through a server this wrapper starts itself; one that is already
    # running, from an SSH session for instance, passes on its own. Hence the
    # session sets it once more.
    tmux new-session -s ditana -d -c "$(pwd)" sh -c '
        umask 022
        dialog --infobox "Loading Ditana GNU/Linux Installer..." 3 50
        ./main.raku
    '

    tmux attach -t ditana

    if [[ -f /tmp/ditana-set-font.sh ]]; then
        source /tmp/ditana-set-font.sh
    else
        break
    fi
done

if [[ -f /mnt/var/log/install_ditana.log ]]; then
    # Error during or after chroot-install.sh
    tail -n 100 /mnt/var/log/install_ditana.log
elif  [[ -f /root/folders/var/log/install_ditana.log ]]; then
    # Error before chroot-install.sh
    tail -n 100 /root/folders/var/log/install_ditana.log
fi

