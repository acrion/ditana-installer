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

# The flag "live" in the info.json of Timeshift's btrfs snapshots. A restore
# sets it in the snapshot it moved @ into, and while a snapshot has it, the
# next restore deletes @ first: right as long as the system runs from that
# snapshot, fatal once it runs from @. Timeshift clears it once the snapshot is
# older than the last boot by the clock, so a snapshot made while the clock was
# ahead keeps it through a reboot. Why and when it is cleared is told in
# rescue.sh, at the block restore-reboot.
#
# Sourced, not executed: by rescue.sh, and by run-ditana-installer.sh before
# the reboot it forces while something is still mounted, as that may be the
# shell of a restore still open on another console. Nothing in here runs at
# load time. FSTYPE and DEVICE_NAME are those of the root partition.

: "${BTRFS_TOP:=/run/ditana-btrfs-top}"

# Sets "live" to "false" wherever it is "true". The snapshots lie in the top
# level of the filesystem, beside @.
#
# Returns 1 when a snapshot may still be marked live afterwards: the top level
# could not be mounted, or an info.json could not be rewritten, or not read, or
# it holds the mark in a form other than Timeshift's own, which is left as it
# is. A mark is any true for live, in quotes or not, in any case, also with key
# and value on lines of their own. Returns 0 otherwise, also where there is
# nothing to clear, and when the top level cannot be unmounted again: the flags
# are cleared all the same then, and it stays mounted until the reboot. Under
# set -e, nothing in here ends the caller; its status does, unless the caller
# tests it.
clear_live_flags() {
    local info status failed=0
    [[ $FSTYPE == btrfs ]] || return 0
    mount --mkdir -o subvolid=5 "$DEVICE_NAME" "$BTRFS_TOP" || return 1
    for info in "$BTRFS_TOP"/timeshift-btrfs/snapshots/*/info.json; do
        [[ -e $info ]] || continue
        if grep -q '"live"[[:space:]]*:[[:space:]]*"true"' "$info" 2> /dev/null; then
            sed -i 's/"live"\([[:space:]]*:[[:space:]]*\)"true"/"live"\1"false"/' "$info" || :
        fi
        status=0
        grep -qizE '"live"[[:space:]]*:[[:space:]]*"?true' "$info" 2> /dev/null || status=$?
        (( status == 1 )) || failed=1
    done
    umount "$BTRFS_TOP" || :
    return "$failed"
}
