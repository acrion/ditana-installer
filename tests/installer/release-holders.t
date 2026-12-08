use v6.d;
use lib $?FILE.IO.absolute.IO.parent.parent.parent.child('airootfs/root').absolute;
use Test;
use Partition;

# The installer frees the install disk of what the live system has built on top
# of it before it wipes the disk (release-disk-holders, called first in
# partition-drive).
#
# Why this exists: a disk out of a Synology carries md arrays -- system, swap,
# data -- and with SHR an LVM volume group on the data array. The live system
# assembles such arrays on its own as soon as it sees their superblocks, an
# array missing its other disks included, and LVM activates the volume group
# on top. wipefs then finds the partitions busy, the kernel cannot re-read the
# partition table, and partitioning stops with "Device or resource busy" --
# an unattended installation onto such a disk could not succeed.
#
# What holds what is read from sysfs. This test hands in a tree of its own in
# the shape the kernel uses (holders/ and slaves/ beneath each device,
# partitions as directories of their disk), and stand-ins for the commands
# that release a device: they log their arguments and remove the holder from
# the tree the way the kernel would, unless told to fail.

my $fixture = $?FILE.IO.absolute.IO.parent.child('fixture').absolute;
chdir $fixture;

my $scratch = $*TMPDIR.child("ditana-release-holders-{$*PID}");
$scratch.mkdir;
my $bin = $scratch.child('bin');
$bin.mkdir;
my $log = $scratch.child('calls');
%*ENV<PATH> = "{$bin.absolute}:{%*ENV<PATH>}";
%*ENV<CALLS> = $log.absolute;

sub stand-in(Str $name, Str $body) {
    my $f = $bin.child($name);
    $f.spurt("#!/usr/bin/env bash\necho \"$name \$*\" >> \"\$CALLS\"\n$body\n");
    $f.chmod(0o755);
}

# mdadm --stop takes the array out of every holders/ directory, as the kernel
# does once the array is gone; an array named in FAIL_STOP stays.
stand-in('mdadm', q:to/SH/);
    if [[ $1 == --stop ]]; then
        md="${2#/dev/}"
        [[ " ${FAIL_STOP:-} " == *" $md "* ]] && exit 1
        rm -rf "$FAKE_SYS"/*/holders/"$md"
    fi
    exit 0
    SH
# dmsetup remove names the target; the tree knows it by dm-N.
stand-in('dmsetup', q:to/SH/);
    name="${*: -1}"
    for d in "$FAKE_SYS"/dm-*; do
        if [[ $(cat "$d/dm/name") == "$name" ]]; then
            rm -rf "$FAKE_SYS"/*/holders/"$(basename "$d")"
        fi
    done
    exit 0
    SH
# findmnt reports a mount point for the devices named in MOUNTED.
stand-in('findmnt', q:to/SH/);
    dev="${*: -1}"
    [[ " ${MOUNTED:-} " == *" ${dev#/dev/} "* ]] && echo /run/somewhere
    exit 0
    SH
stand-in('umount', 'exit 0');
stand-in('swapoff', 'exit 0');

# A tree in the shape of a disk out of a two-bay Synology with SHR: sda1 is in
# md0 (system), sda2 in md1 (swap), sda5 in md2 (data), and md2 carries the
# LVM volume vg1000-lv. md0 also lists sdb1, a member on another disk.
sub synology-tree(--> IO::Path) {
    my $sys = $scratch.child('sys');
    run 'rm', '-rf', $sys.absolute;
    my sub node(*@parts) { my $d = $sys.add(@parts.join('/')); $d.mkdir; $d }
    node('sda');
    for <sda1 sda2 sda5> -> $p { node('sda', $p).child('partition').spurt('1') }
    node('sda1', 'holders', 'md0');
    node('sda2', 'holders', 'md1');
    node('sda5', 'holders', 'md2');
    node('sdb1', 'holders', 'md0');
    node('md0', 'slaves', 'sda1'); node('md0', 'slaves', 'sdb1');
    node('md1', 'slaves', 'sda2');
    node('md2', 'slaves', 'sda5');
    node('md2', 'holders', 'dm-0');
    node('dm-0', 'dm').child('name').spurt("vg1000-lv\n");
    %*ENV<FAKE_SYS> = $sys.absolute;
    $sys
}

sub calls { $log.e ?? $log.lines.List !! () }
sub position-of(Str $call) { calls().first(*.starts-with($call), :k) }

# --- a disk out of a Synology ------------------------------------------------

$log.spurt('');
%*ENV<FAIL_STOP> = '';
%*ENV<MOUNTED> = '';
my $sys = synology-tree();
lives-ok { release-disk-holders('sda', :$sys) }, 'a disk held by md arrays and LVM is released';

ok position-of('dmsetup remove --retry vg1000-lv').defined, 'the LVM volume on the data array is removed';
ok position-of('dmsetup remove') < position-of('mdadm --stop /dev/md2'),
    'before the array it sits on is stopped -- an array still in use cannot stop';
ok position-of("mdadm --stop /dev/$_").defined, "md array $_ is stopped" for <md0 md1 md2>;
ok position-of("mdadm --zero-superblock /dev/$_").defined,
    "the superblock on $_ is cleared, so that udev cannot assemble the array again" for <sda1 sda2 sda5>;
nok position-of('mdadm --zero-superblock /dev/sdb1').defined,
    'the member of md0 on the other disk keeps its superblock';
is-deeply $sys.child('sda5').child('holders').dir.List, (), 'nothing holds the data partition any more';

# --- a holder that does not let go --------------------------------------------

$log.spurt('');
%*ENV<FAIL_STOP> = 'md1';
$sys = synology-tree();
throws-like { release-disk-holders('sda', :$sys) }, Exception,
    message => /'/dev/md1'/,
    'a holder that cannot be released stops the installation and is named';
nok calls().grep(*.starts-with('mdadm --zero-superblock /dev/sdb1')),
    'and the other disk is left alone on the way';

# --- a mounted holder ---------------------------------------------------------

$log.spurt('');
%*ENV<FAIL_STOP> = '';
%*ENV<MOUNTED> = 'dm-0';
$sys = synology-tree();
release-disk-holders('sda', :$sys);
ok position-of('umount -A /dev/dm-0').defined, 'a mounted volume is unmounted';
ok position-of('umount -A /dev/dm-0') < position-of('dmsetup remove'),
    'before it is removed';

# --- a disk nothing holds -----------------------------------------------------

$log.spurt('');
%*ENV<MOUNTED> = '';
$sys = $scratch.child('empty-sys');
$sys.mkdir;
$sys.child('sdc').mkdir;
$sys.child('sdc').child('sdc1').mkdir;
$sys.child('sdc').child('sdc1').child('partition').spurt('1');
lives-ok { release-disk-holders('sdc', :$sys) }, 'a disk nothing holds passes';
nok calls().grep(*.starts-with('mdadm' | 'dmsetup')), 'without a single command run on it';

run 'rm', '-rf', $scratch.absolute;
done-testing;
