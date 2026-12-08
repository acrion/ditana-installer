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
use Logging;
use RunAndLog;

# What a machine installed without anybody at its console needs from the
# installer to be reached and understood afterwards: the ssh keys of the
# config drive for the user it creates, and a report of how the installation
# ended on the diagnosis medium. The live system's own part of it -- root's
# keys, the report at boot -- is ditana-config-drive's.

#| Give the user the installation creates the ssh keys the config drive
#| brought, so that a server installed without a console can be reached by ssh
#| with them right away, and not only with the password of the answer file.
#|
#| ditana-config-drive keeps the keys in /run/ditana/authorized_keys once it
#| has checked that each is a public key; whatever the drive held beyond that
#| never gets this far. Only where OpenSSH is installed (install-openssh,
#| which also creates the ~/.ssh/authorized_keys the keys go into): a key for
#| a server that is not there would only suggest a way in that does not exist.
#| Appended, each key once, so that anything already there stays.
#|
#| The user's ids and home are read from the passwd of the new system rather
#| than from the settings: that file is what sshd will consult.
sub install-user-ssh-keys(Str :$user!, Bool :$openssh!,
                          IO::Path :$keys = '/run/ditana/authorized_keys'.IO,
                          IO::Path :$target = '/mnt'.IO) is export {
    return unless $keys.f && $keys.s;
    unless $openssh {
        Logging.log("The config drive's ssh keys are not given to $user: OpenSSH is not part of this installation");
        return;
    }
    my $passwd = $target.child('etc').child('passwd');
    my $entry = $passwd.f ?? $passwd.lines.first(*.starts-with("$user:")) !! Nil;
    die "The config drive's ssh keys cannot be given to $user: there is no such user in $passwd" unless $entry;
    my ($uid, $gid, $home) = $entry.split(':')[2, 3, 5];

    my $ssh = $target.add($home.subst(/^ '/'+ /, '')).child('.ssh');
    $ssh.mkdir unless $ssh.d;
    $ssh.chmod(0o700);
    my $file = $ssh.child('authorized_keys');
    my @have = $file.f ?? $file.lines !! ();
    my @new = $keys.lines.grep({ .trim && !.starts-with('#') && $_ ∉ @have }).unique;
    $file.spurt(@new.map({ "$_\n" }).join, :append);
    $file.chmod(0o600);
    run-and-echo('chown', '-R', "$uid:$gid", $ssh.absolute);
    Logging.echo("{+@new} ssh key(s) from the config drive given to $user");
}

#| Keep the state of the machine and the installer's logs on the diagnosis
#| medium (ditana-report), at the two moments nobody watching an unattended
#| installation can see: when it stops, and when it has finished and the
#| machine reboots into the new system.
#|
#| Only while a config drive is attached, which is what says that nobody
#| watches: an installation with somebody at its screen shows how it ended
#| there, and its reboot is not to wait for a collection it never asked for.
#| Where ditana-report is missing -- a simulated run on a workstation -- there
#| is nothing to do either. It never throws: failing to keep a report must not
#| hide the failure it was meant to keep.
sub save-report(Str $stage, Str $message = '',
                IO::Path :$tool = '/usr/local/bin/ditana-report'.IO,
                IO::Path :$config-drive = '/dev/disk/by-label/DITANA_AUTO'.IO) is export {
    return unless $tool.x && $config-drive.e;
    my @args = 'timeout', '600', $tool.absolute, '--stage', $stage;
    @args.append('--message', $message) if $message;
    my $proc = run |@args, :out, :err;
    my $said = ($proc.out.slurp(:close) ~ $proc.err.slurp(:close)).trim;
    Logging.log("ditana-report --stage $stage: {$said || "exit {$proc.exitcode}"}");
    CATCH { default { Logging.log("could not save a report: $_") } }
}
