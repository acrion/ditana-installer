use v6.d;
use lib $?FILE.IO.absolute.IO.parent.parent.parent.child('airootfs/root').absolute;
use Test;
use NativeCall;
use Chroot;
use Desktop;
use Flatpak;
use Kernel;
use Keymap;
use MimeApps;
use Mount;
use Partition;
use Settings;

# Certain steps create directories and files within the new system autonomously,
# in addition to what pacman installs and what the configuration ships. They
# state the mode of every item they create: 0755 for a directory, including all
# along the path to it, and 0644 for a file they write or copy, unless the step
# explicitly names a different mode, as it does for a script. A directory that
# already exists preserves its mode.
#
# Left to the umask, a directory would emerge as 0750 and a file as 0640 under
# 027, and an ordinary user later accesses some of them: the desktop session
# reads the autostart entries and mimeapps.list and runs session-setup. Before
# pacstrap, the situation is more severe, as pacman keeps the mode of a
# directory it finds: a 0750 /etc, created en route to /etc/sysctl.d, would
# leave every ordinary user without access to /etc.
#
# run-ditana-installer.sh starts the installer with 022, yet the steps must not
# depend on this setting. Thus, this test runs them under 027, with the root of
# the new system -- and of the live system, from which a step copies -- placed
# within a scratch directory. What runs is the installer's own code.
# Stand-ins replace only the programs requiring root (mount, umount, btrfs) and
# the one responsible for writing into the /etc of the live system (zgenhostid).
#
# Not run here: the ZFS branch of partition-drive, which creates /etc/zfs and
# copies zpool.cache with the same subs as the steps below, but needs a pool to
# reach that point.

my $fixture = $?FILE.IO.absolute.IO.parent.child('fixture').absolute;
chdir $fixture;

# The steps are written in Raku and execute within this very process, so
# this process gets the umask, via the C library; the programs initiated by
# a step inherit it.
sub umask(uint32 --> uint32) is native {*}
umask(0o027);

my $scratch = $*TMPDIR.child('ditana-target-modes');
run('rm', '-rf', $scratch.absolute);
$scratch.mkdir;

#| The mode of a path, as the three octal digits chmod speaks.
sub mode-of(IO::Path $path) {
    $path.e ?? $path.mode.fmt('%03o') !! 'missing';
}

is mode-of($scratch), '750',
    'the steps really run under the umask that would leave their directories 0750';
is run('sh', '-c', 'umask', :out).out.slurp(:close).trim, '0027',
    'and so do the programs they start';

#| A directory serving as the root for the new system: empty, so that each step
#| must generate every directory along the path itself.
sub new-root(Str $name --> IO::Path) {
    my $root = $scratch.child($name);
    $root.mkdir;
    $root;
}

#| Each directory below $root on the path to $dir, including $dir itself, has
#| $mode.
sub directories-are(IO::Path $root, Str $dir, Str $mode, Str $step) {
    my @parts = $dir.split('/');
    for 1..@parts -> $n {
        my $path = @parts.head($n).join('/');
        is mode-of($root.add($path)), $mode, "$step: /$path is 0$mode";
    }
}

#| A step's written or copied output possesses the mode it is meant to have.
sub file-is(IO::Path $root, Str $file, Str $mode, Str $step) {
    is mode-of($root.add($file)), $mode, "$step: /$file is 0$mode";
}

my $bin = $scratch.child('bin');
$bin.mkdir;
%*ENV<PATH> = "{$bin.absolute}:{%*ENV<PATH>}";

sub stand-in(Str $name, Str $script) {
    given $bin.child($name) {
        .spurt("#!/bin/sh\n$script\n");
        .chmod(0o755);
    }
}

# Mounting needs root privileges. What is checked is the mount point
# that the installer creates, not the mount itself.
stand-in('mount', 'exit 0');
stand-in('umount', 'exit 0');

# As the kernel does it: the top directory of a new subvolume is assigned 0777
# minus the umask of the process that creates it.
stand-in('btrfs', '[ "$1 $2" = "subvolume create" ] && mkdir "$3"');

# zgenhostid creates /etc/hostid with 0666 minus the umask, 0640 under 027.
# This one does the same, through a shell redirection, into the /etc
# directory of the scratch live system.
stand-in('zgenhostid', 'printf "\\001\\002\\003\\004" > "$DITANA_TEST_HOSTID"');

# What each step copies from the live system, written there under the same
# umask, so that it has 0640: a copy that carried the mode of its source along
# would then show in the new system.
my $live = $scratch.child('live');
$live.add('etc/pacman.d').mkdir;
$live.add('etc/X11/xorg.conf.d').mkdir;
$live.add('etc/vconsole.conf').spurt("KEYMAP=/etc/vconsole-ditana.map\n");
$live.add('etc/vconsole-ditana.map').spurt("keymaps 0-127\n");
$live.add('etc/X11/xorg.conf.d/00-keyboard.conf').spurt("Section \"InputClass\"\nEndSection\n");
$live.add('etc/pacman.d/mirrorlist').spurt("Server = https://example.org/\$repo/os/\$arch\n");
%*ENV<DITANA_TEST_HOSTID> = $live.add('etc/hostid').absolute;

is mode-of($live.add('etc/vconsole.conf')), '640',
    'what the live system holds came out as 0640, so a copy that kept its mode would show';

# When a step chooses between the new system and /tmp, the choice is the new
# system.
Settings.instance.set('real-install', True);

# --- partition-drive, on btrfs ----------------------------------------------

# @ and @home are transformed into / and /home of the new system. With 0750, no
# ordinary user could enter /home, not even while traversing to their own home
# directory. / would get a+rx later anyway, from the copy before pacstrap, which
# sets the mode of /mnt itself; the step does not rely on that and sets @ as
# well.
my $btrfs = new-root('btrfs');
create-btrfs-subvolumes('/dev/test-root', '', target => $btrfs);
is mode-of($btrfs.add('@')), '755', 'partition-drive: the subvolume @, which becomes /, is 0755';
is mode-of($btrfs.add('@home')), '755', 'partition-drive: the subvolume @home, which becomes /home, is 0755';
directories-are($btrfs, 'home', '755', 'partition-drive');

# --- create-kernel-configuration --------------------------------------------

# This step executes before pacstrap, and on any file system other than ZFS it
# is the one responsible for creating /etc.
my $kernel = new-root('kernel');
create-kernel-configuration(target => $kernel);
directories-are($kernel, 'etc/sysctl.d', '755', 'create-kernel-configuration');
file-is($kernel, 'etc/sysctl.d/ditana.conf', '644', 'create-kernel-configuration');
is mode-of($kernel.add('etc/ditana')), '755', 'create-kernel-configuration: /etc/ditana is 0755';
file-is($kernel, 'etc/ditana/userns-allow.conf', '644', 'create-kernel-configuration');

# --- mount-bootloader-partition ---------------------------------------------

# On ZFS, /boot is not a mount point but rather a directory within the root
# dataset, established before the creation of /boot/efi, and then used by
# pacstrap to install the kernel into it.
Settings.instance.set('uefi', True);
Settings.instance.set('zfs-filesystem', True);
Settings.instance.set('bootloader-partition', '/dev/test-efi');
my $boot = new-root('boot');
mount-bootloader-partition(target => $boot);
directories-are($boot, 'boot/efi', '755', 'mount-bootloader-partition');
Settings.instance.set('zfs-filesystem', False);

# --- set-host-dpi-for-xfce --------------------------------------------------

my $dpi = new-root('dpi');
set-host-dpi-for-xfce(target => $dpi);
directories-are($dpi, 'etc/skel/.config/xfce4/display-config-observer/dpi', '755', 'set-host-dpi-for-xfce');
file-is($dpi, 'etc/skel/.config/xfce4/display-config-observer/dpi/value', '644', 'set-host-dpi-for-xfce');

# --- copy-console-keyboard-configuration ------------------------------------

my $console = new-root('console');
copy-console-keyboard-configuration(:$live, target => $console);
directories-are($console, 'etc', '755', 'copy-console-keyboard-configuration');
file-is($console, 'etc/vconsole.conf', '644', 'copy-console-keyboard-configuration');
file-is($console, 'etc/vconsole-ditana.map', '644', 'copy-console-keyboard-configuration');

# --- prefetch-flatpaks ------------------------------------------------------

Settings.instance.set('has-flatpak', True);
my $flatpak = new-root('flatpak');
prefetch-flatpaks(target => $flatpak);
directories-are($flatpak, 'var/lib/ditana', '755', 'prefetch-flatpaks');
file-is($flatpak, 'var/lib/ditana/flatpak-pending', '644', 'prefetch-flatpaks');

# --- copy-files-into-chroot-after-pacstrap ----------------------------------

# Of the files the settings list, the installation log is not shipped with the
# configuration: Logging creates it on the medium by opening it for appending,
# so it has 0666 minus the umask, and the step copies it with --preserve=mode.
# Unless the step sets its mode, it arrives in the new system as 0640. The
# step copies from $HOME/folders, so HOME is the /root of the scratch live
# system here. /var/log is there already, as pacstrap leaves it.
Settings.instance.set('has-installation-log', True);
my $log = $live.add('root/folders/var/log/install_ditana.log');
$log.parent.mkdir;
$log.open(:a).close;
is mode-of($log), '640',
    'copy-files-into-chroot-after-pacstrap: the log on the medium came out as 0640, so a copy that kept its mode would show';
my $copied = new-root('copied');
$copied.add('var/log').mkdir;
$copied.add('var').chmod(0o755);
$copied.add('var/log').chmod(0o755);
{
    temp %*ENV<HOME> = $live.add('root').absolute;
    copy-files-into-chroot-after-pacstrap(target => $copied);
}
file-is($copied, 'var/log/install_ditana.log', '644', 'copy-files-into-chroot-after-pacstrap');

# --- copy-xorg-keyboard-configuration ---------------------------------------

my $xorg = new-root('xorg');
copy-xorg-keyboard-configuration(:$live, target => $xorg);
directories-are($xorg, 'etc/X11/xorg.conf.d', '755', 'copy-xorg-keyboard-configuration');
file-is($xorg, 'etc/X11/xorg.conf.d/00-keyboard.conf', '644', 'copy-xorg-keyboard-configuration');

# --- create-hostid ----------------------------------------------------------

# With /etc, as pacstrap leaves it: the step creates no directory, only the
# copy.
my $hostid = new-root('hostid');
$hostid.add('etc').mkdir;
$hostid.add('etc').chmod(0o755);
create-hostid(:$live, target => $hostid);
is mode-of($live.add('etc/hostid')), '640', 'create-hostid: zgenhostid leaves /etc/hostid at 0640 under 027';
file-is($hostid, 'etc/hostid', '644', 'create-hostid');

# --- curate-chroot-files ----------------------------------------------------

Settings.instance.set('enable-network', True);
my $curated = new-root('curated');
curate-chroot-files(:$live, target => $curated);
file-is($curated, 'etc/pacman.d/mirrorlist', '644', 'curate-chroot-files');
directories-are($curated, 'etc/skel/.local/bin', '755', 'curate-chroot-files');
file-is($curated, 'etc/hostname', '644', 'curate-chroot-files');
file-is($curated, 'etc/hosts', '644', 'curate-chroot-files');

# --- create-mimeapps-list ---------------------------------------------------

Settings.instance.set('has-mime-default', True);
my $mime = new-root('mime');
create-mimeapps-list(target => $mime);
directories-are($mime, 'usr/share/applications', '755', 'create-mimeapps-list');
file-is($mime, 'usr/share/applications/mimeapps.list', '644', 'create-mimeapps-list');

# --- generate-root-script ---------------------------------------------------

# A script gets the 0755 permissions that the step names for it.
my $root-script = new-root('root-script');
generate-root-script(target => $root-script);
directories-are($root-script, 'usr/lib/ditana', '755', 'generate-root-script');
file-is($root-script, 'usr/lib/ditana/initialize-system-as-root', '755', 'generate-root-script');

# --- generate-session-setup -------------------------------------------------

my $session = new-root('session');
generate-session-setup(target => $session);
directories-are($session, 'usr/lib/ditana', '755', 'generate-session-setup');
file-is($session, 'usr/lib/ditana/session-setup', '755', 'generate-session-setup');

# --- generate-autostart-entries ---------------------------------------------

Settings.instance.set('has-autostart-entry', True);
my $autostart = new-root('autostart');
generate-autostart-entries(target => $autostart);
directories-are($autostart, 'etc/xdg/autostart', '755', 'generate-autostart-entries');
file-is($autostart, 'etc/xdg/autostart/ditana-probe-login.desktop', '644', 'generate-autostart-entries');

# --- configure-bind-mounts --------------------------------------------------

# What the installer mounts into /root of the new system, a directory as well
# as a file. /root itself, which the filesystem package creates with 0750,
# keeps its mode.
my $bound = new-root('bound');
$bound.add('root').mkdir;
$bound.add('root').chmod(0o750);
my $sources = $scratch.child('bind-sources');
$sources.add('.raku').mkdir;
$sources.add('task.raku').spurt("say 'probe';\n");
create-bind-mount($sources.add('.raku').absolute, $bound.add('root/.raku').absolute);
create-bind-mount($sources.add('task.raku').absolute, $bound.add('root/sparrow/tasks/locale/task.raku').absolute);
is mode-of($bound.add('root')), '750', 'configure-bind-mounts: /root keeps its 0750';
is mode-of($bound.add('root/.raku')), '755', 'configure-bind-mounts: the mount point for a directory is 0755';
is mode-of($bound.add('root/sparrow')), '755', 'configure-bind-mounts: /root/sparrow is 0755';
is mode-of($bound.add('root/sparrow/tasks')), '755', 'configure-bind-mounts: /root/sparrow/tasks is 0755';
is mode-of($bound.add('root/sparrow/tasks/locale')), '755', 'configure-bind-mounts: /root/sparrow/tasks/locale is 0755';
file-is($bound, 'root/sparrow/tasks/locale/task.raku', '644', 'configure-bind-mounts');

# A file directly beneath /root, as chroot-install.sh is mounted: here the
# step names /root itself as the directory to create, while above it was only
# one on the way. It keeps its mode in this case too. A create-target-directory
# that set every directory it is given to 0755, whether or not it was there,
# would open the home directory of root to every user and still pass the check
# above.
$sources.add('chroot-install.sh').spurt("#!/bin/bash\n");
create-bind-mount($sources.add('chroot-install.sh').absolute, $bound.add('root/chroot-install.sh').absolute);
is mode-of($bound.add('root')), '750',
    'configure-bind-mounts: /root keeps its 0750 also when the step names it itself';

run('rm', '-rf', $scratch.absolute);

done-testing;
