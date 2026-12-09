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

use v6.d;
use RunAndLog;

# The subs below create directories and files that a step generates within
# the new system -- neither those installed by pacman, nor those provided by
# the configuration -- according to the mode they specify. If left to the
# umask, a directory would emerge as 0750 and a file as 0640 under 027, and an
# ordinary user reads some of them afterwards. pacman does not fix a directory
# it finds: it only issues a warning. run-ditana-installer.sh starts the
# installer with a umask of 022, but nothing here relies on that, and
# tests/installer/target-modes.t runs the steps under 027.
#
# Not everything a step generates there goes through them: partition-drive
# creates the ZFS key and the btrfs subvolumes, and HeadlessAccess creates
# ~/.ssh, each with a mode it sets itself.
#
# Most steps that use these subs take the root of the new system as :$target,
# and the root of the live system from which they copy as :$live, enabling
# target-modes.t to execute them against directories of its own;
# copy-files-into-chroot-after-pacstrap copies from $HOME/folders instead.
# mount-bootimage-partition, configure-bind-mounts and the ZFS branch of
# partition-drive still have /mnt written into them.

#| The command responsible for generating $dir and every missing directory
#| above it, as the argument list to run.
#|
#| As in before-pacstrap-rsync, the mode is stated rather than left to the
#| umask. `mkdir -p` assigns to every directory it creates the mode
#| remaining after the umask is applied, and its --mode reaches only the
#| final directory in the chain: the intermediate ones still get the umask's
#| setting. Thus, each missing directory is named, from the top down, and
#| each is assigned 0755. A directory that already exists is not named, and
#| retains its current mode.
sub target-mkdir(Str $dir) is export {
    my @missing;
    my $path = $dir.IO;
    until $path.d {
        @missing.unshift(~$path);
        $path .= parent;
    }
    'mkdir', '--mode=0755', |@missing;
}

#| Create $dir in the new system, together with every directory missing above
#| it, each set to 0755. A directory that already exists remains unchanged:
#| /root, which the filesystem package creates with 0750, must not be made
#| accessible to all because a step places something beneath it.
sub create-target-directory(IO() $dir) is export {
    run-and-echo(|target-mkdir(~$dir)) unless $dir.d;
}

#| Write $content to $file in the new system, constructing directories along the
#| path as create-target-directory does. The file is assigned $mode, 0644 unless
#| the step specifies a different one, regardless of the umask, and also when it
#| was present previously.
sub write-target-file(IO() $file, Str() $content, Int :$mode = 0o644) is export {
    create-target-directory($file.parent);
    $file.spurt($content);
    $file.chmod($mode);
}

#| Copy $source to $file within the new system, in identical fashion. A copy
#| keeps the mode of its source, and a file on the medium got its mode from
#| the umask of the entity that created it: zgenhostid, for instance, writes
#| /etc/hostid with mode 0640 under umask 027.
sub copy-target-file(IO() $source, IO() $file, Int :$mode = 0o644) is export {
    create-target-directory($file.parent);
    $source.copy($file);
    $file.chmod($mode);
}
