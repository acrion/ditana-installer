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

use v6.d;
use AskForYesNo;
use Dialogs;
use JSON::Fast;
use Logging;
use RunAndLog;
use Settings;
use TargetFiles;

sub is-secure-password(
    Str $passphrase,
    Int $min-score = 67
    --> Str) {

    my $proc = shell "pwscore <<< $passphrase", :merge;
    my $score = $proc.out.slurp: :close;

    return $score if $proc.exitcode != 0; # pwscore prints an explanation in this case

    # We expect pwscore to only output a number if it is successful.
    # If this property of pwscore has been changed or is not reliable,
    # we will only perform the above basic check.
    return '' if not $score.Num.defined;

    # Check if score is below minimum
    if $score < $min-score {
        return "Your password is {$min-score - $score} % below the minimum security requirements.
For a stronger password, use a mix of uppercase and lowercase letters, numbers, and special characters."
    }

    return '';
}

sub encrypt-luks(Str $partition) {
    Logging.echo("Encrypting partition $partition");

    loop {
        my $passphrase = ask-for-passphrase('Please enter a passphrase for the encrypted root partition');

        unless $passphrase {
            show-dialog-raw('--msgbox', 'Please specify a passphrase.', '10', '50');
            next;
        }

        my $pw-check = is-secure-password($passphrase);
        if $pw-check {
            show-dialog-raw('--msgbox', $pw-check, '7', '80');
            next;
        }

        my $confirm-passphrase = ask-for-passphrase('Please confirm the passphrase');

        if $confirm-passphrase {
            if $confirm-passphrase eq $passphrase {
                $confirm-passphrase = Nil;
                my $luks-key-file = qx{mktemp}.chomp; # has 0600
                $luks-key-file.IO.spurt($passphrase);
                $passphrase = Nil;

                run-and-echo("cryptsetup", "luksFormat", $partition, "--key-file", $luks-key-file, "--batch-mode");
                run-and-echo("cryptsetup", "open", $partition, "root", "--key-file", $luks-key-file);
                run-and-echo("shred", "-u", $luks-key-file);

                last;
            } else {
                $confirm-passphrase = Nil;
                show-dialog-raw('--msgbox', 'Passphrases do not match. Please try again.', '10','50');
            }
        }
    }

    shell q{clear};
}


my $zfs-key-file = "";

sub create-zfs-pool(Str $partition) {
    my $s = Settings.instance;
    my @encryption-options;

    # Sector size detection
    my $sector-size = query-blockdevices("-o PHY-SEC $partition")[0]<phy-sec>; # this also works for NVMEs
    Logging.echo("Detected physical sector size $sector-size of $partition");

    my $ashift = $sector-size == 4096 ?? 12 !! 9;

    Logging.echo("Creating ZFS pool ditana-root");
    my @base-options = (
        '-f',
        '-o', "ashift=$ashift",
        '-O', 'acltype=posixacl',
        '-O', 'xattr=sa',
        '-O', 'dnodesize=legacy',
        '-O', 'normalization=formD',
        '-O', 'mountpoint=none',
        '-O', 'canmount=off',
        '-O', 'devices=off',
        '-O', 'compression=zstd',
        '-R', '/mnt'
    );

    if $s.get('disable-atimes') {
        @base-options.append: '-O', 'atime=off';
    } else {
        @base-options.append: '-O', 'atime=on'; # and relatime=off (default)
    }

    if $s.get('encrypt-root-partition') {
        my $passphrase;
        my $confirm-passphrase;

        loop {
            my $passphrase = ask-for-passphrase('Please enter a passphrase for the encrypted root partition');

            unless $passphrase {
                show-dialog-raw('--msgbox', 'Please specify a passphrase.', '10', '50');
                next;
            }

            my $pw-check = is-secure-password($passphrase);
            if $pw-check {
                show-dialog-raw('--msgbox', $pw-check, '7', '80');
                next;
            }

            my $confirm-passphrase = ask-for-passphrase('Please confirm the passphrase');

            if $confirm-passphrase {
                if $passphrase eq $confirm-passphrase {
                    $confirm-passphrase = Nil;
                    $zfs-key-file = qx{mktemp}.chomp; # has 0600
                    spurt $zfs-key-file, $passphrase;
                    $passphrase = Nil;

                    @encryption-options = (
                        '-O', 'encryption=aes-256-gcm',
                        '-O', 'keyformat=passphrase',
                        '-O', "keylocation=file://$zfs-key-file"
                    );
                    last;
                } else {
                    $confirm-passphrase = Nil;
                    show-dialog-raw('--msgbox', 'Passphrases do not match. Please try again.', '10', '50');
                }
            }
        }

        shell q{clear};
    }

    my $part-uuid = run-and-echo('blkid', '-s', 'PARTUUID', '-o', 'value', $partition).trim;
    Logging.echo("PART_UUID of $partition: $part-uuid");

    run-and-echo('udevadm', 'settle');

    run-and-echo(
        'zpool', 'create',
        |@base-options,
        |@encryption-options,
        'ditana-root',
        "/dev/disk/by-partuuid/$part-uuid",
    );
}

#| Free the install disk of whatever the live system has built on top of it,
#| so that wiping and partitioning it can succeed.
#|
#| A disk that comes out of a NAS or out of another server carries md RAID
#| superblocks, and the live system assembles such arrays by itself as soon as
#| it sees them -- incomplete ones too, which then sit inactive and hold their
#| members all the same. LVM on top of an array (Synology's SHR is exactly
#| that) is activated in turn. A partition held that way cannot be wiped, and
#| the kernel cannot re-read the partition table of its disk: partitioning
#| fails with "Device or resource busy". The ZFS pools of an earlier
#| installation are a case of their own (cleanup-existing-zfs).
#|
#| The holders are read from sysfs and released from the top down: whatever
#| holds a holder goes first, then the holder itself. A device-mapper target
#| (LVM, dm-crypt, multipath) is removed, an md array stopped, and the md
#| superblocks on the install disk are cleared at once, before udev can
#| assemble the array again from the next event on its members. A member on
#| another disk is not touched. Some holders can only go after others (an
#| IMSM or DDF container after its volumes), so the pass is repeated; what is
#| still held after that stops the installation by name, because wiping a
#| disk that something else still writes to is not a risk worth taking.
#|
#| $sys is the sysfs tree of block devices; release-holders.t hands in a tree
#| of its own.
sub release-disk-holders(Str $install-disk, IO::Path :$sys = '/sys/class/block'.IO) is export {
    my @devices = $install-disk, |partitions-of($install-disk, $sys);
    for ^3 {
        last unless @devices.map({ |holders-of($_, $sys) });
        release-holders-of($_, $sys, @devices) for @devices;
    }
    my @still = @devices.map({ |holders-of($_, $sys) }).unique;
    die "The install disk /dev/$install-disk is still held by "
      ~ @still.map({ "/dev/$_" }).join(', ')
      ~ ", and the installer could not release it. Stop or remove it by hand, then start the installation again."
        if @still;
}

sub partitions-of(Str $disk, IO::Path $sys) {
    my $dir = $sys.child($disk);
    $dir.d ?? $dir.dir.grep({ .d && .child('partition').e }).map(*.basename).sort.List !! ();
}

sub holders-of(Str $dev, IO::Path $sys) {
    my $dir = $sys.child($dev).child('holders');
    $dir.d ?? $dir.dir.map(*.basename).sort.List !! ();
}

sub release-holders-of(Str $dev, IO::Path $sys, @install-devices) {
    for holders-of($dev, $sys) -> $holder {
        release-holders-of($holder, $sys, @install-devices);
        release-device($holder, $sys, @install-devices);
    }
}

sub release-device(Str $dev, IO::Path $sys, @install-devices) {
    my $node = "/dev/$dev";
    if '/proc/swaps'.IO.e && '/proc/swaps'.IO.lines.first(*.starts-with("$node ")) {
        run-and-echo-allow-fail('swapoff', $node);
    }
    if run-and-echo-allow-fail('findmnt', '-rno', 'TARGET', '-S', $node).trim {
        run-and-echo-allow-fail('umount', '-A', $node);
    }
    if $dev.starts-with('md') {
        my $slaves = $sys.child($dev).child('slaves');
        my @members = ($slaves.d ?? $slaves.dir.map(*.basename) !! ()).grep(* ∈ @install-devices);
        Logging.echo("Stopping md array $node, which holds part of the install disk");
        run-and-echo-allow-fail('mdadm', '--stop', $node);
        for @members -> $member {
            run-and-echo-allow-fail('mdadm', '--zero-superblock', "/dev/$member");
        }
    } elsif $dev.starts-with('dm-') {
        my $name-file = $sys.child($dev).child('dm').child('name');
        my $name = $name-file.e ?? $name-file.slurp.trim !! $dev;
        Logging.echo("Removing device-mapper target $name ($node), which holds part of the install disk");
        run-and-echo-allow-fail('dmsetup', 'remove', '--retry', $name);
    } else {
        Logging.echo("$node holds part of the install disk, and the installer does not know how to release it");
    }
}

sub cleanup-existing-zfs(Str $install-disk) {
    # ZFS labels survive repartitioning and the live ISO may auto-import a pool
    # found on the disk, which then holds device handles on its partitions and
    # makes the kernel re-read of the new partition table fail with EBUSY. We
    # therefore export every imported pool before touching the disk.
    Logging.echo("Removing any existing ZFS pools, as ZFS can persist even after repartitioning and cause conflicts with the current installation:");

    # The live ISO ships zfs-dkms, but the module is absent whenever DKMS could
    # not build it for the ISO's kernel - an upstream timing issue between a
    # kernel release and OpenZFS supporting it. That must never abort an
    # installation onto a different file system, so loading it is best-effort.
    #
    # Skipping the rest is safe: a pool cannot be imported without the module,
    # so there are no device handles to release, and the residual on-disk ZFS
    # labels this routine would clear are removed by the wipefs pass in
    # wipe-disk() anyway.
    run-and-echo-allow-fail('modprobe', 'zfs');

    # .e rather than .d: on a missing path .d returns a Failure that throws the
    # moment it is evaluated as a condition, which would crash in exactly the
    # situation this check exists for.
    unless '/sys/module/zfs'.IO.e {
        Logging.echo("The ZFS kernel module is unavailable, so no pool can be imported. Skipping ZFS cleanup - residual labels are removed when the disk is wiped.");
        return;
    }

    # List imported pools. If the kernel module is loaded but no pool is
    # imported, `zpool list` prints "no pools available" to stderr and exits 0,
    # so this is safe to call unconditionally.
    my $pools-output = run-and-echo-allow-fail('zpool', 'list', '-H', '-o', 'name');

    for $pools-output.lines -> $pool {
        my $name = $pool.trim;
        next unless $name;
        Logging.echo("Exporting existing ZFS pool '$name' to release device handles");
        run-and-echo-allow-fail('zpool', 'export', '-f', $name);
    }

    # Clear any residual ZFS labels on each partition. ZFS labels live on the
    # partitions (e.g. sda3), not on the disk itself, so iterating partitions
    # is required. Each call may fail harmlessly when the partition contains
    # no ZFS label.
    my @partitions = query-blockdevices("-lpo NAME /dev/$install-disk")
        .map(*<name>)
        .grep(* ne "/dev/$install-disk");

    for @partitions -> $part {
        Logging.echo("Clearing potential ZFS label on $part");
        run-and-echo-allow-fail('zpool', 'labelclear', '-f', $part);
    }
}

sub wipe-disk(Str $install-disk) {
    # Wipe filesystem signatures on each partition first. Without this, signals
    # like vfat/zfs_member/swap can confuse later tooling, even after a new
    # GPT has been written.
    my @partitions = query-blockdevices("-lpo NAME /dev/$install-disk")
        .map(*<name>)
        .grep(* ne "/dev/$install-disk");

    for @partitions -> $part {
        # Best-effort umount in case a previous installer attempt left mounts
        # behind; failures are expected and acceptable.
        run-and-echo-allow-fail('umount', $part);
        Logging.echo("Wiping filesystem signatures on $part");
        run-and-echo-allow-fail('wipefs', '-a', $part);
    }

    Logging.echo("Wiping filesystem signatures on /dev/$install-disk");
    run-and-echo-allow-fail('wipefs', '-a', "/dev/$install-disk");

    # sgdisk --zap-all destroys both the primary GPT header at the start of the
    # disk and the backup GPT header at the end. Plain `fdisk --wipe always`
    # only handles the primary header at write time, which is one of the
    # contributing factors to flaky behavior when re-installing.
    Logging.echo("Zapping GPT structures on /dev/$install-disk");
    run-and-echo('sgdisk', '--zap-all', "/dev/$install-disk");

    run-and-echo('partprobe', "/dev/$install-disk");
    run-and-echo('udevadm', 'settle');
}

sub get-filesystem-as-string() is export {
    my $s = Settings.instance;

    return do {
            if $s.get('btrfs-filesystem') { 'btrfs' }
            elsif $s.get('xfs-filesystem') { 'xfs' }
            elsif $s.get('ext4-filesystem') { 'ext4' }
            elsif $s.get('zfs-filesystem') { 'zfs' }
            else { die "get-filesystem-as-string: Unknown filesystem!" }
        };
}


sub format-and-mount-root-partition(Str $partition) {
    my $s = Settings.instance;

    Logging.echo("Formatting $partition");

    if $s.get('zfs-filesystem') {
        create-zfs-pool($partition);

        my $load-encryption-key = $s.get('encrypt-root-partition') ?? '-l' !! '';

        run-and-echo('zpool', 'export', 'ditana-root');
        run-and-echo(|"zpool import $load-encryption-key -R /mnt ditana-root".words, :retry(6));

        Logging.echo("Creating ZFS datasets");
        run-and-echo('zfs', 'create', '-o', 'mountpoint=none', 'ditana-root/ROOT');
        run-and-echo('zfs', 'create', '-o', 'mountpoint=none', 'ditana-root/HOME');
        run-and-echo('zfs', 'create', '-o', 'canmount=noauto', '-o', 'mountpoint=/', 'ditana-root/ROOT/default');
        run-and-echo('zfs', 'create', '-o', 'mountpoint=/home', 'ditana-root/HOME/default');

        run-and-echo('zpool', 'export', 'ditana-root');

        run-and-echo('zpool', 'import', '-d', '/dev/disk/by-id', '-R', '/mnt', 'ditana-root', '-N', :retry(6));
        run-and-echo(|"zfs mount $load-encryption-key ditana-root/ROOT/default".words);
        run-and-echo(|"zfs mount $load-encryption-key -a".words);

        if $s.get('encrypt-root-partition') {
            # Store the key file on the encrypted root dataset itself. This is
            # safe because the key file is protected by the very encryption it
            # unlocks: an attacker would need the passphrase to access the
            # dataset containing the key. The key file will be embedded into
            # the system initramfs (via FILES in mkinitcpio.conf), allowing
            # the boot process to require only a single passphrase prompt in
            # ZFSBootMenu rather than a second prompt from the initramfs.
            # See: https://docs.zfsbootmenu.org/en/latest/general/native-encryption.html
            create-target-directory('/mnt/etc/zfs');
            run-and-echo('cp', $zfs-key-file, '/mnt/etc/zfs/ditana-root.key');
            run-and-echo('chmod', '000', '/mnt/etc/zfs/ditana-root.key');
            run-and-echo('zfs', 'set', 'keylocation=file:///etc/zfs/ditana-root.key', 'ditana-root');
            run-and-echo('shred', '-u', $zfs-key-file);
        }

        run-and-echo('zpool', 'set', 'bootfs=ditana-root/ROOT/default', 'ditana-root');
        run-and-echo('zpool', 'set', 'cachefile=/etc/zfs/zpool.cache', 'ditana-root');

        copy-target-file('/etc/zfs/zpool.cache', '/mnt/etc/zfs/zpool.cache');

        run-and-echo('zpool', 'sync');

        Logging.echo("ZFS Dataset status after mounting (outside arch-chroot)");
        run-and-echo('zfs', 'get', 'mounted,mountpoint,canmount',
            'ditana-root/ROOT/default', 'ditana-root/HOME/default');

        Logging.echo("Current ZFS mounts (outside arch-chroot)");
        Logging.echo(shell("mount | grep zfs",:out).out.slurp);
    } else {
        my $target-partition = $partition;
        if $s.get('encrypt-root-partition') {
            encrypt-luks($partition);
            $target-partition = "/dev/mapper/root";
        }

        my $filesystem = get-filesystem-as-string();
        my @mkfs-options = ('-L', 'ditana-root');

        if $s.get('ext4-filesystem') {
            my $rotational = slurp("/sys/block/{$s.get('install-disk')}/queue/rotational").trim;
            if $rotational != 0 {
                @mkfs-options.append: '-E', 'nodiscard';
            }
        }

        if $s.get('xfs-filesystem') || $s.get('btrfs-filesystem') {
            # Force filesystem creation. Without this option, the command fails with an error if remnants of a previous filesystem are detected
            # (e.g., "mkfs.xfs: /dev/sda3 appears to contain an existing filesystem (zfs_member)"),
            # even if a new GPT table was created on the volume beforehand.
            @mkfs-options.append: '-f';
        }

        run-and-echo('mkfs.' ~ $filesystem, |@mkfs-options, $target-partition);

        my $mount-opts = $s.get('disable-atimes') ?? 'noatime' !! '';

        Logging.echo("Mounting the root partition $target-partition");
        run-and-echo('mount', '-t', $filesystem, '-o', $mount-opts, $target-partition, '/mnt');

        create-btrfs-subvolumes($target-partition, $mount-opts) if $s.get('btrfs-filesystem');
    }
}

#| Create the subvolumes of a btrfs root file system mounted at $target -- @,
#| which serves as / in the new system, and @home, which serves as its /home
#| -- and mount them in place of the file system itself.
sub create-btrfs-subvolumes(Str $partition, Str $mount-opts, IO::Path :$target = '/mnt'.IO) is export {
    my $options = $mount-opts ?? ",$mount-opts" !! '';
    my $root = $target.add('@');
    my $home = $target.add('@home');

    run-and-echo('btrfs', 'subvolume', 'create', ~$root);
    run-and-echo('btrfs', 'subvolume', 'create', ~$home);
    # The kernel gives the top directory of a new subvolume 0777 minus the
    # umask set by the creator. With 027, /home would then be 0750, and an
    # ordinary user would be unable to reach their own home directory. / would
    # not stay that way: the rsync in copy-files-into-chroot-before-pacstrap
    # later sets the mode of /mnt itself, to that of its source with a+rx
    # added. @ is set here all the same, so that / does not depend on that copy.
    run-and-echo('chmod', '0755', ~$root, ~$home);
    run-and-echo('umount', ~$target);

    run-and-echo('mount', '-t', 'btrfs', '-o', "subvol=@,compress=zstd$options", $partition, ~$target);
    create-target-directory($target.add('home'));
    run-and-echo('mount', '-t', 'btrfs', '-o', "subvol=@home,compress=zstd$options", $partition, ~$target.add('home'));
}

sub partition-with-sgdisk(Str $install-disk) {
    my $s = Settings.instance;
    my $disk = "/dev/$install-disk";

    # Partition type GUIDs / sgdisk shortcodes:
    #   EF00 = EFI System
    #   8300 = Linux filesystem
    #   8200 = Linux swap
    #   BF00 = Solaris root (used for ZFS on Linux)
    #   EF02 = BIOS boot partition (used for syslinux/zfsbootmenu on BIOS+ZFS)

    my Int $next-partnum = 1;

    # Step 1: create a fresh empty GPT.
    run-and-echo('sgdisk', '--clear', $disk);

    my $create-efi-partition = False;
    my $create-bios-zfs-partition = False;
    my $create-bios-grub-partition = False;

    if $s.get('uefi') {
        if $s.get('bootloader-partition') eq 'new' {
            $create-efi-partition = True;
            Logging.log("EFI Partition will be created on $install-disk");
        } else {
            Logging.log("Won’t create an EFI partition, because '{$s.get('bootloader-partition')}' on other disk will be used");
        }
    } else {
        Logging.log("Not an EFI system. Determining correct BIOS bootloader partition type...");
        if $s.get('zfs-filesystem') {
            $create-bios-zfs-partition = True;
        } else {
            $create-bios-grub-partition = True;
        }
    }

    # Step 2: bootloader partition (EFI, BIOS-Syslinux, oder BIOS-GRUB)
    if $create-efi-partition {
        my $n = $next-partnum++;
        run-and-echo('sgdisk',
            "--new={$n}:0:+512M",
            "--typecode={$n}:EF00",
            "--change-name={$n}:ditana-efi",
            $disk);
        Logging.log("Created EFI partition (partition $n)");
    } elsif $create-bios-zfs-partition {
        my $n = $next-partnum++;
        # 512 MiB BIOS partition holds syslinux + zfsbootmenu. The active/boot
        # flag is set via the legacy BIOS bootable attribute (-A 2).
        run-and-echo('sgdisk',
            "--new={$n}:0:+512M",
            "--typecode={$n}:8300",
            "--change-name={$n}:ditana-bios",
            "--attributes={$n}:set:2",
            $disk);
        Logging.log("Created BIOS system partition for ZFS/Syslinux (partition $n)");
    } elsif $create-bios-grub-partition {
        my $n = $next-partnum++;
        # 2 MiB unformatted partition exclusively for GRUB's core.img on GPT disks
        run-and-echo('sgdisk',
            "--new={$n}:0:+2M",
            "--typecode={$n}:EF02",
            "--change-name={$n}:ditana-grub-core",
            $disk);
        Logging.log("Created BIOS boot partition for GRUB (partition $n)");
    }

    # Step 3: boot partition (only for non-ZFS layouts; ZFS holds /boot itself).
    unless $s.get('zfs-filesystem') {
        my $n = $next-partnum++;
        run-and-echo('sgdisk',
            "--new={$n}:0:+1536M",
            "--typecode={$n}:8300",
            "--change-name={$n}:ditana-boot",
            $disk);
        Logging.log("Created boot partition (partition $n)");
    }

    # Step 4: swap partition (optional).
    if $s.get('swap-partition') && $s.get('swap-partition') != 0 {
        my $size = $s.get('swap-partition');
        my $n = $next-partnum++;
        run-and-echo('sgdisk',
            "--new={$n}:0:+{$size}G",
            "--typecode={$n}:8200",
            "--change-name={$n}:ditana-swap",
            $disk);
        Logging.log("Created swap partition with {$size}GiB (partition $n)");
    } else {
        Logging.log("Will create no swap partition.");
    }

    # Step 5: root partition (always last, fills remaining space).
    my $n = $next-partnum++;
    my $root-typecode = $s.get('zfs-filesystem') ?? 'BF00' !! '8300';
    run-and-echo('sgdisk',
        "--new={$n}:0:0",
        "--typecode={$n}:$root-typecode",
        "--change-name={$n}:ditana-root",
        $disk);
    Logging.log("Created root partition (partition $n)");

    # Step 6: ensure kernel sees the new layout. partprobe is run with retry
    # because udev can briefly hold devices open right after sgdisk returns.
    run-and-echo('partprobe', $disk, :retry(5));
    run-and-echo('udevadm', 'settle');

    # Fix for legacy BIOS systems (e.g. Dell Precision/Latitude):
    # Some older BIOSes refuse to execute the MBR boot code on a GPT disk
    # unless the boot flag (0x80) is set on the protective MBR partition (0xEE).
    unless $s.get('uefi') {
        Logging.log("Setting protective MBR boot flag for legacy BIOS compatibility");
        run-and-echo('parted', '-s', $disk, 'disk_set', 'pmbr_boot', 'on');
    }

    run-and-echo('sync');
    run-and-echo('lsblk');
}

# An installation onto ZFS needs the module in the live environment, and every
# step that would reveal its absence comes after the disk has been repartitioned
# and formatted: cleanup-existing-zfs() tolerates a missing module by design, so
# the first hard failure is `zpool create`, reporting only that the modules
# cannot be auto-loaded. By then the previous system is gone.
#
# The module is missing when DKMS could not build it for the ISO's kernel, which
# happens whenever that kernel is ahead of what OpenZFS supports. Checking here
# turns that into a refusal to start, with the disk still intact.
sub require-zfs-module() {
    # The running kernel is what decides this, and nothing else in the
    # installation log names it - the summary reports the kernel selected for
    # the target system, which is a different thing.
    my $kernel = qx{uname -r}.trim;
    Logging.echo("Installation medium is running kernel $kernel");

    return if '/sys/module/zfs'.IO.e;

    run-and-echo-allow-fail('modprobe', 'zfs');
    return if '/sys/module/zfs'.IO.e;

    Logging.echo("The ZFS kernel module is not available on kernel $kernel.");
    show-dialog-raw('--msgbox',
        "The ZFS kernel module cannot be loaded on this installation medium "
        ~ "\(kernel $kernel\).\n\n"
        ~ "Installing onto ZFS is not possible from this medium. Nothing has "
        ~ "been written to the disk.\n\n"
        ~ "Choose a different file system, or use an installation medium whose "
        ~ "kernel OpenZFS supports.",
        '14', '70');
    die "ZFS was selected, but the ZFS kernel module is unavailable on kernel $kernel.";
}

sub partition-drive() is export {
    my $s = Settings.instance;
    my $install-disk = $s.get('install-disk');

    # Before anything destructive happens.
    require-zfs-module() if $s.get('zfs-filesystem');

    if $s.get('change-nvme-lba-format') {
        Logging.echo("Formatting $install-disk with LBAF index {$s.get('optimal-lba-format-index')}");
        run-and-echo('nvme', 'format', "--lbaf={$s.get('optimal-lba-format-index')}",
            "/dev/$install-disk");
    }

    # Always run the ZFS cleanup and disk wipe, regardless of the target
    # filesystem. A previous installation may have used ZFS, and re-installing
    # with a different filesystem must still release ZFS device handles and
    # destroy stale GPT/filesystem signatures. Skipping this conditionally
    # caused intermittent "Device or resource busy" failures when fdisk tried
    # to re-read the partition table on disks that still had an imported pool.
    release-disk-holders($install-disk);
    cleanup-existing-zfs($install-disk);
    wipe-disk($install-disk);

    # Partition the disk using sgdisk in declarative mode (replaces the
    # previous fdisk batch-mode logic with its positional partition numbers
    # and EMPTY-line placeholders).
    Logging.echo("Partitioning $install-disk");
    partition-with-sgdisk($install-disk);
    Logging.log("Finished partitioning.");

    # Detect created partitions in on-disk order. sgdisk assigns partition
    # numbers sequentially starting at 1, matching the order in which we
    # created them in partition-with-sgdisk.
    my @partitions = query-blockdevices("-lpo NAME /dev/$install-disk")
        .map(*<name>)
        .grep(* ne "/dev/$install-disk");
    my $partition-index = 0;

    Logging.log("Detected partitions of $install-disk: {@partitions.gist}");

    Logging.echo("Wiping potential leftover signatures on newly created partitions");
    for @partitions -> $part {
        run-and-echo-allow-fail('wipefs', '-a', $part);
    }

    my $create-efi-partition = $s.get('uefi') && $s.get('bootloader-partition') eq 'new';
    my $create-bios-zfs-partition = !$s.get('uefi') && $s.get('zfs-filesystem');
    my $create-bios-grub-partition = !$s.get('uefi') && !$s.get('zfs-filesystem');

    if $create-efi-partition || $create-bios-zfs-partition {
        $s.set('bootloader-partition', @partitions[$partition-index]);
        $partition-index++;
    } elsif $create-bios-grub-partition {
        # Skip the GRUB core partition (EF02). It must remain unformatted.
        # grub-install will automatically detect it by its typecode.
        $partition-index++;
    }

    if $s.get('uefi') || $s.get('zfs-filesystem') {
        # Note: when !$create-efi-partition, handle-current-efi-partition() has
        # already set bootloader-partition to the user-selected partition on
        # another disk.
        my $bootloader-parent-disk = query-blockdevices("-o PKNAME $s.get('bootloader-partition')")[0]<pkname>;
        $s.set('bootloader-parent-disk', $bootloader-parent-disk);

        my $bootloader-partition-index = $s.get('bootloader-partition').match(/\d+$/).Str;
        $s.set('bootloader-partition-index', $bootloader-partition-index);
    }

    if $create-efi-partition {
        run-and-echo('mkfs.fat', '-F32', '-n', 'ditana-efi', $s.get('bootloader-partition'));
    } elsif $create-bios-zfs-partition {
        run-and-echo('mkfs.ext4', '-F', '-L', 'ditana-bios', $s.get('bootloader-partition'));
    }

    unless $s.get('zfs-filesystem') {
        $s.set('bootimage-partition', @partitions[$partition-index]);
        $partition-index++;
        run-and-echo('mkfs.ext4', '-F', '-L', 'ditana-boot', $s.get('bootimage-partition'));
    }

    if $s.get('swap-partition') && $s.get('swap-partition') != 0 {
        $s.set('swap-partition', @partitions[$partition-index]);
        $partition-index++;
        run-and-echo('mkswap', '-L', 'ditana-swap', $s.get('swap-partition'));
    } else {
        Logging.log("No swap partition configured.");
    }

    $s.set('root-partition', @partitions[$partition-index]);
    $partition-index++;

    run-and-echo('sync');

    format-and-mount-root-partition($s.get('root-partition'));

    Logging.log("Finished partitioning.");
}
