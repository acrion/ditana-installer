use v6.d;
use lib $?FILE.IO.absolute.IO.parent.parent.parent.child('airootfs/root').absolute;
use Test;
use HeadlessAccess;

# What the installer does for a machine nobody sits at: it gives the user it
# creates the ssh keys the config drive brought (install-user-ssh-keys, after
# the chroot steps), and it keeps a report of how the installation ended on the
# diagnosis medium (save-report, when the run stops and before the reboot).
#
# Why the keys: a server installed from an answer file comes up with sshd and a
# user whose password is a hash in that file. Getting a key onto it took a
# password login first; with the key already on the config drive -- which let
# root into the live system -- the same key reaches the installed system.
#
# The new system's root is a scratch directory here. chown needs root, so a
# stand-in in PATH logs what it was asked to do.

my $fixture = $?FILE.IO.absolute.IO.parent.child('fixture').absolute;
chdir $fixture;

my $scratch = $*TMPDIR.child("ditana-headless-{$*PID}");
$scratch.mkdir;
my $bin = $scratch.child('bin');
$bin.mkdir;
my $calls = $scratch.child('calls');
%*ENV<PATH> = "{$bin.absolute}:{%*ENV<PATH>}";
%*ENV<CALLS> = $calls.absolute;
given $bin.child('chown') {
    .spurt("#!/usr/bin/env bash\necho \"chown \$*\" >> \"\$CALLS\"\n");
    .chmod(0o755);
}

my $ed25519 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPbQ9DnXQ3t6E0lRZcHqOlu0h3BqRrUe1b6xXbH5nO7e admin@example';
my $rsa     = 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 operator@example';

# A new system as the chroot steps leave it with install-openssh: the user in
# /etc/passwd, and an empty authorized_keys in its home.
sub new-system(--> IO::Path) {
    my $target = $scratch.child('mnt');
    run 'rm', '-rf', $target.absolute;
    $target.add('etc').mkdir;
    $target.add('etc/passwd').spurt("root:x:0:0::/root:/bin/bash\noperator:x:1001:1001::/home/operator:/bin/zsh\n");
    $target.add('home/operator/.ssh').mkdir;
    $target.add('home/operator/.ssh/authorized_keys').spurt('');
    $calls.spurt('');
    $target
}

my $keys = $scratch.child('authorized_keys');
$keys.spurt("$ed25519\n$rsa\n");

# --- the keys reach the new user ----------------------------------------------

my $target = new-system();
install-user-ssh-keys(user => 'operator', openssh => True, :$keys, :$target);
my $file = $target.add('home/operator/.ssh/authorized_keys');
is $file.lines, ($ed25519, $rsa), 'both keys of the config drive are in the new user\'s authorized_keys';
is $file.mode, '0600', 'readable by its owner only, as sshd requires';
is $target.add('home/operator/.ssh').mode, '0700', 'and so is the directory';
is $calls.lines, ("chown -R 1001:1001 {$target.add('home/operator/.ssh').absolute}",),
    'both belong to the user, by the ids its passwd entry gives';

# --- run twice, nothing doubles ------------------------------------------------

install-user-ssh-keys(user => 'operator', openssh => True, :$keys, :$target);
is $file.lines.elems, 2, 'a second run adds no key twice';

# --- what is there already stays ---------------------------------------------

$target = new-system();
$target.add('home/operator/.ssh/authorized_keys').spurt("$rsa\n");
install-user-ssh-keys(user => 'operator', openssh => True, :$keys, :$target);
is $target.add('home/operator/.ssh/authorized_keys').lines, ($rsa, $ed25519),
    'a key already there is kept, and only the missing one is appended';

# --- no OpenSSH, no keys ------------------------------------------------------

$target = new-system();
install-user-ssh-keys(user => 'operator', openssh => False, :$keys, :$target);
is $target.add('home/operator/.ssh/authorized_keys').slurp, '',
    'without OpenSSH the keys are not written: there is no sshd they could open';

# --- no config drive, nothing happens -----------------------------------------

$target = new-system();
install-user-ssh-keys(user => 'operator', openssh => True, keys => $scratch.child('absent'), :$target);
is $target.add('home/operator/.ssh/authorized_keys').slurp, '', 'without keys from a config drive nothing changes';
is $calls.slurp, '', 'and nothing is chowned';

# --- a user the new system does not have ---------------------------------------

$target = new-system();
throws-like { install-user-ssh-keys(user => 'nobody-here', openssh => True, :$keys, :$target) },
    Exception, message => /'nobody-here'/,
    'keys for a user the new system lacks stop the installation by name instead of vanishing';

# --- the report ---------------------------------------------------------------

# save-report hands the stage and the message to ditana-report; a stand-in
# records them. A file stands for the config drive's device.
my $config-drive = $scratch.child('config-drive');
$config-drive.spurt('');
my $tool = $bin.child('ditana-report');
$tool.spurt("#!/usr/bin/env bash\nprintf '%s|' \"\$@\" >> \"\$CALLS\"\necho 'report written'\n");
$tool.chmod(0o755);
$calls.spurt('');
save-report('install-failed', "Autoinstall: two things\nare wrong", :$tool, :$config-drive);
is $calls.slurp, "--stage|install-failed|--message|Autoinstall: two things\nare wrong|",
    'the stage and the whole message reach ditana-report';

$calls.spurt('');
save-report('installed', :$tool, :$config-drive);
is $calls.slurp, '--stage|installed|', 'without a message there is no empty --message';

$calls.spurt('');
save-report('installed', :$tool, config-drive => $scratch.child('no-config-drive'));
is $calls.slurp, '', 'without a config drive there is no report: somebody watches that installation';

lives-ok { save-report('installed', tool => $scratch.child('no-such-tool'), :$config-drive) },
    'where ditana-report does not exist (a simulated run) nothing happens';

my $failing = $bin.child('failing-report');
$failing.spurt("#!/usr/bin/env bash\nexit 3\n");
$failing.chmod(0o755);
lives-ok { save-report('install-failed', 'x', tool => $failing, :$config-drive) },
    'a report that fails does not throw: it must not hide the failure it was to keep';

run 'rm', '-rf', $scratch.absolute;
done-testing;
