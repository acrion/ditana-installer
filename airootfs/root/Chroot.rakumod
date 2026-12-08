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
use Autoinstall;
use HeadlessAccess;
use Logging;
use RunAndLog;
use Settings;

my Str @additional-root-script-steps;

sub add-root-script-step(Str $line) is export {
    @additional-root-script-steps.push($line);
}

sub add-chrooted-step(Str $commands) is export {
    "bind-mount/root/installation-steps.sh".IO.spurt($commands.chomp ~ "\n", :append);
}

sub create-hostid() is export {
    # Create a unique /etc/hostid even if the filesystem is not ZFS. While /etc/hostid may only have
    # historical relevance outside of ZFS, creating a unique hostid is consistent with the original
    # design intent and does no harm. This ensures that the `hostid' command does not return a default
    # value such as 007f0101. After all, the `hostid' utility is still part of the GNU core utilities.
    run-and-echo("zgenhostid"); # Note that zgenhostid is always available in the live ISO, but not inside chroot
    mkdir('mnt/etc');
    die unless '/etc/hostid'.IO.copy('/mnt/etc/hostid');
}

sub copy-files-into-chroot-before-pacstrap() is export {
    run-and-echo("chown", "-R", "root:root", "%*ENV<HOME>/folders");

    run-and-echo(|before-pacstrap-rsync("%*ENV<HOME>/folders-before-pacstrap", "/mnt"));
}

#| The copy that puts folders-before-pacstrap into the target file system,
#| as the argument list to run.
#|
#| The permissions are stated rather than inherited, and that is the whole
#| point of this being its own sub. `--no-perms --executability` would give
#| anything rsync creates the source's mode masked by the umask -- so it can
#| only ever take bits away, never add them.
#|
#| One half of that remains valid today. The umask is 022, as the installer
#| starts from a login shell and the login.defs on the medium specifies this;
#| the 027 that Ditana sets by default is written by chroot-install.sh, and
#| solely within the installed system. The copy does not rely on this,
#| however, and tests/installer/before-pacstrap-modes.t runs it under 027.
#| The other half cannot be relied on. The source is a git checkout, in which
#| directory modes are not recorded at all: they are whatever the umask of
#| the shell that cloned the repository happened to be, so /usr comes out
#| 0750 on one build host and 0755 on another, from the same commit.
#|
#| 0750 on /usr is not a small thing. pacstrap installs into a /usr that
#| already exists, and pacman does not change the permissions of a directory
#| it finds -- it warns, twice, in the middle of installing 700 packages:
#|
#|     warning: directory permissions differ on /mnt/usr/
#|     filesystem: 750  package: 755
#|
#| The installed system then has a /usr no ordinary user can traverse, so
#| nothing on it can be executed by anyone but root. What shows it is
#| `su - <user> -c ...` in a chroot script, failing with "failed to execute
#| /usr/bin/bash: Permission denied" -- a message that points at bash, which is
#| fine, rather than at the directory above it.
#|
#| Da+rx makes every directory traversable, Fa+r makes every file readable,
#| and the capital X in Fa+rX adds the executable bit only to files that
#| already have one -- which is what --executability is for, and it has to be
#| spelled here because --chmod is only applied together with --perms.
sub before-pacstrap-rsync(Str $source, Str $target) is export {
    'rsync', '--recursive', '--times', '--perms', '--chmod=Da+rx,Fa+rX',
        '--verbose', "$source/", "$target/";
}

sub copy-files-into-chroot-after-pacstrap() is export {
    my $s = Settings.instance;
    my @files = $s.get-files-for-enabled-settings;

    for @files -> $file {
        my $src = "%*ENV<HOME>/folders{$file}";
        my $dest = "/mnt{$file}";

        if $src.IO.e {
            my $dest-dir = $dest.IO.dirname;
            run-and-echo(|after-pacstrap-mkdir($dest-dir)) unless $dest-dir.IO.d;
            run-and-echo("cp", "--preserve=mode,timestamps", $src, $dest);
            Logging.log("Copied $src to $dest");
        } else {
            die "File $src does not exist (required by settings)";
        }
    }
}

#| The command copy-files-into-chroot-after-pacstrap runs when the directory
#| a file is destined for does not exist yet, as the argument list to run.
#| It creates that directory and every missing one above it.
#|
#| As in before-pacstrap-rsync, the mode is stated rather than left to the
#| umask. `mkdir -p` assigns to every directory it creates the mode
#| remaining after the umask is applied, and its --mode reaches only the
#| final directory in the chain: the intermediate ones still get the umask's
#| setting. Thus, each missing directory is named, from the top down, and
#| each is assigned 0755. A directory that already exists is not named, and
#| retains its current mode.
sub after-pacstrap-mkdir(Str $dir) is export {
    my @missing;
    my $path = $dir.IO;
    until $path.d {
        @missing.unshift(~$path);
        $path .= parent;
    }
    'mkdir', '--mode=0755', |@missing;
}

#| Put one `key=value` into an os-release file, replacing what is there.
#|
#| An existing entry keeps its place in the file. A commented-out one is left
#| alone: `#BUILD_ID=` is not an assignment, and a build must not resurrect
#| something that was deliberately turned off.
sub set-os-release-key(IO::Path:D $path, Str:D $key, Str:D $value) is export {
    my $replaced = False;
    my @lines = $path.lines.map: {
        if .starts-with("$key=") { $replaced = True; "$key=$value" } else { $_ }
    };
    @lines.push("$key=$value") unless $replaced;
    $path.spurt(@lines.join("\n") ~ "\n");
}

#| Record in the installed system which medium and which configuration built it.
#|
#| The path is a parameter so that this can be driven against a file that is
#| not the one belonging to a half-installed machine.
sub add-version(IO::Path:D $os-release-path = '/mnt/usr/lib/os-release'.IO) is export {
    die "add-version: $os-release-path does not exist" unless $os-release-path.e;

    my $build-id = %*ENV<DITANA_BUILD_ID>;
    set-os-release-key($os-release-path, 'BUILD_ID', $build-id) if $build-id;

    # "unknown" is what an installer that never reached a configuration reports.
    # Writing it into os-release would claim a codename that names nothing.
    my $config-hash = %*ENV<DITANA_CONFIG_HASH>;
    set-os-release-key($os-release-path, 'VERSION_CODENAME', $config-hash)
        if $config-hash && $config-hash ne 'unknown';
}

sub curate-chroot-files() is export {
    my $s = Settings.instance;

    '/etc/pacman.d/mirrorlist'.IO.copy('/mnt/etc/pacman.d/mirrorlist');
    '/mnt/etc/skel/.local/bin'.IO.mkdir;

    # https://wiki.archlinux.org/title/Installation_guide#Network_configuration
    '/mnt/etc/hostname'.IO.spurt($s.get('host-name') ~ "\n");

    if $s.get("enable-network") {
        '/mnt/etc/hosts'.IO.spurt("# Static table lookup for hostnames.
# See hosts(5) for details.

127.0.0.1  localhost
::1        localhost ip6-localhost ip6-loopback
ff02::1    ip6-allnodes
ff02::2    ip6-allrouters
127.0.1.1  {$s.get('host-name')}.localdomain {$s.get('host-name')}");
        '/mnt/etc/hosts'.IO.chmod(0o644)
    }
}

sub genfstab() is export {
    my $fstab = run-and-echo("genfstab", "-U", "/mnt").lines.grep(none(rx/«zfs»/)).join("\n");
    '/mnt/etc/fstab'.IO.spurt($fstab);
}

sub check-for-overridden-explicit-providers(Str $output, @explicit-packages) {
    # Detect cases where pacman's non-interactive default provider selection
    # contradicts an explicitly requested package.
    #
    # When pacman finds multiple providers for a soname or virtual dependency,
    # it silently picks provider #1. This is only a real problem when an
    # explicitly requested package is *among the alternatives but is not the
    # default* — in that case the soname resolver has overridden the explicit
    # request. The check raises only in this specific contradiction case;
    # mere ambiguity without a contradicted explicit preference is silent.
    # Hence: no false positives by construction (at the cost of not flagging
    # ambiguities where no explicit preference was ever expressed).

    my %explicit = @explicit-packages.map: { $_ => True };
    my @lines = $output.lines;
    my @conflicts;

    my $i = 0;
    while $i < @lines.elems {
        unless @lines[$i].contains("providers available for") {
            $i++;
            next;
        }

        my $marker = @lines[$i].trim;
        my @providers;
        my $j = $i + 1;

        # Collect provider names until we hit the prompt or an empty line.
        # Lines look like "   1) iptables  2) iptables-legacy" possibly
        # interleaved with ":: Repository core" headers (which simply
        # contain no "N) name" pattern and contribute nothing).
        while $j < @lines.elems {
            my $line = @lines[$j];
            last if $line.contains("Enter a number");
            last if $line.trim eq '';

            my @names = ($line ~~ m:g/ \d+ \) \s+ ( <[\w.+\-]>+ ) /).map(*[0].Str);
            @providers.append(@names);
            $j++;
        }

        if @providers {
            my $default = @providers[0];
            my @explicit-in-set = @providers.grep: { %explicit{$_} };

            if @explicit-in-set && !%explicit{$default} {
                @conflicts.push: %(
                    marker    => $marker,
                    providers => @providers.clone,
                    default   => $default,
                    explicit  => @explicit-in-set,
                );
            }
        }

        $i = $j + 1;
    }

    return unless @conflicts;

    my $msg = "pacstrap selected default providers that contradict the explicit package list:\n\n";
    for @conflicts -> $c {
        $msg ~= "  {$c<marker>}\n";
        $msg ~= "    Providers offered:    { $c<providers>.join(', ') }\n";
        $msg ~= "    Default (chosen):     { $c<default> }\n";
        $msg ~= "    Explicitly requested: { $c<explicit>.join(', ') }\n\n";
    }
    die $msg;
}

sub pacstrap() is export {
    my @native-packages = Settings.instance.get-installed-native-packages;
    Logging.echo(@native-packages.gist);

    # At this point, the system time is synchronized. We log the status here to include it in bug reports (should include "System clock synchronized: yes").
    run-and-echo("timedatectl", "status");

    # In case of an error, we retry once, in case the error was related to a temporary download issue
    my $pacstrap-output = run-and-echo("pacstrap", "-K", "/mnt", |@native-packages, :retry(2));

    # When pacman has multiple providers for a soname/virtual dep, it picks
    # provider #1 non-interactively. We flag this only when the chosen
    # default contradicts an explicitly requested package — never on mere
    # ambiguity, to avoid false positives. Skipped for release builds.
    unless Settings.instance.get('release-version') {
        check-for-overridden-explicit-providers($pacstrap-output, @native-packages);
    }

    # Remove cached package files to free disk space
    shell "rm -f /mnt/var/cache/pacman/pkg/*.pkg.tar.*";
}

sub generate-chroot-settings-file() is export {
    Logging.log("get-required-by-chroot: start");
    my $s = Settings.instance;
    my $settings-file = "bind-mount/root/settings.sh".IO;
    if $settings-file.e {
        $settings-file.unlink;
    }

    for $s.get-required-by-chroot {
        my $value;
        if $s.get($_) ~~ Bool {
            $value = $s.get($_) ?? "y" !! "n";
        } else {
            $value = $s.get($_);
        }
        my $var = $_.uc.subst("-", "_", :g);
        Logging.log("get-required-by-chroot: $var=$value");
        $settings-file.spurt("$var=\"$value\"\n", :append);
    }

    # The chroot script asks for the user's password itself, with a dialog of
    # its own inside the chroot -- somewhere the installer's gate cannot see
    # and cannot stop. So it has to be told two things: that nobody is there
    # to answer, and the hash to use instead. Without the first it would wait
    # for a keypress for as long as anything waits for it.
    if autoinstall-active() {
        $settings-file.spurt("AUTOINSTALL=\"y\"\n", :append);
        with autoinstall().passwords<user> -> $hash {
            # Not logged, unlike everything above. A hash is not a password,
            # but it is what an offline attack is run against, and the log is
            # published with the run.
            Logging.log("get-required-by-chroot: USER_PASSWORD_HASH=<given>");
            # Single quotes, because a crypt hash is full of '$' and the file
            # is sourced by a shell. Nothing in the crypt alphabet needs the
            # escape below, but a quoting helper that only works for the input
            # you expected is not a quoting helper.
            my $quoted = "'" ~ $hash.subst("'", "'\\''", :g) ~ "'";
            $settings-file.spurt("USER_PASSWORD_HASH=$quoted\n", :append);
        }
    }

    Logging.log("get-required-by-chroot: end");
}

sub chroot-installation() is export {
    shell "arch-chroot /mnt /root/chroot-install.sh";
    die "During chroot install steps, an error occurred." unless '/mnt/var/log/chroot_installation_finished'.IO.e;

    # The chroot steps have created the user and, with install-openssh, its
    # empty ~/.ssh/authorized_keys: the config drive's keys go in now.
    my $s = Settings.instance;
    install-user-ssh-keys(user => $s.get('user-name'), openssh => so $s.get('install-openssh'));
}

sub generate-aur-package-installation-script() is export {
    for Settings.instance.get-installed-aur-packages {
        add-chrooted-step("echo -e '\\033[32m--- Installing $_ ---\\033[0m'");
        add-chrooted-step("runuser -u builduser -- paru -S $_ --noconfirm || true")
    }
}

sub add-early-chrooted-step(Str $commands) is export {
    "bind-mount/root/early-installation-steps.sh".IO.spurt($commands.chomp ~ "\n", :append);
}

sub generate-chroot-script() is export {
    "bind-mount/root/installation-steps.sh".IO.spurt("");  # clear file
    "bind-mount/root/early-installation-steps.sh".IO.spurt(""); # NEU: clear early file

    my $s = Settings.instance;

    for $s.get-early-chroot-script-steps -> $step {
        add-early-chrooted-step($step);
    }

    # Check if a package is available natively or in the AUR
    # This function is used as an alternative to paru -Si, which requires systemd (unavailable in chroot)
    add-chrooted-step(q:to/FUNC/.chomp);
    is_package_available() {
        local package_name="$1"
        if pacman -Si "$package_name" &>/dev/null; then
            echo -e "\033[32m--- ${package_name}: Available as native package ---\033[0m"
            return 0
        fi
        local aur_api_url="https://aur.archlinux.org/rpc/"
        local query_params="v=5&type=info&arg[]=${package_name}"
        if curl -s "${aur_api_url}?${query_params}" | jq -e '.resultcount > 0' >/dev/null; then
            echo -e "\033[32m--- ${package_name}: Available in AUR ---\033[0m"
            return 0
        else
            echo -e "\033[33m--- ${package_name}: Not available ---\033[0m"
            return 1
        fi
    }
    FUNC

    # Unconditional time configuration
    add-chrooted-step(q{echo -e "\033[32m--- Configuring time ---\033[0m"});
    add-chrooted-step("ln -sf '/usr/share/zoneinfo/{$s.get('timezone')}' /etc/localtime");
    add-chrooted-step("hwclock --systohc");

    # Locale generation
    add-chrooted-step(q{echo -e "\033[32m--- Generating locales ---\033[0m"});
    add-chrooted-step(q{locale-gen});

    # Append all chroot-script entries from enabled settings
    for $s.get-chroot-script-steps -> $step {
        add-chrooted-step($step);
    }

    # see folders/etc/systemd/system/ditana-initialize-system.service
    add-chrooted-step(q{systemctl enable ditana-initialize-system.service});
}

sub generate-root-script() is export {
    my $s = Settings.instance;
    my $script-path = '/mnt/usr/lib/ditana/initialize-system-as-root';

    my $header = q:to/END/;
    #!/usr/bin/env bash
    # This script is executed as a one-time service after the initial installation of the Ditana GNU/Linux distribution.
    # It is generated by the Ditana installer. See ditana-initialize-system.service.

    {
    END

    my $footer = q:to/END/;
    } 2>&1 | tee -a /var/log/install_ditana.log
    END

    my @steps = $s.get-root-script-steps;
    @steps.append(@additional-root-script-steps);

    my $body = @steps ?? @steps.join("\n") !! "true";

    $script-path.IO.dirname.IO.mkdir;
    $script-path.IO.spurt($header ~ $body ~ "\n" ~ $footer);
    $script-path.IO.chmod(0o755);
    Logging.log("Generated $script-path with {@steps.elems} steps");
}

sub get-session-setup-script-path returns Str {
    Settings.instance.get("real-install")
        ?? "/mnt/usr/lib/ditana/session-setup"
        !! "/tmp/ditana-session-setup";
}

sub generate-session-setup() is export {
    my $s = Settings.instance;
    my @once-scripts = $s.get-first-login-scripts();
    my @always-scripts = $s.get-login-scripts();

    # Generate /usr/lib/ditana/session-setup which sources all registered scripts
    my $setup-script-path = get-session-setup-script-path();
    my $setup-content = "#!/bin/bash\n";
    $setup-content ~= "# Generated by Ditana installer — sources login scripts before the DE starts.\n\n";

    if @once-scripts {
        $setup-content ~= "if [ -f \"\$HOME/.config/ditana/trigger-first-login\" ]; then\n";
        for @once-scripts -> $script {
            $setup-content ~= "    [ -x \"$script\" ] && . \"$script\"\n";
        }
        $setup-content ~= "    rm -f \"\$HOME/.config/ditana/trigger-first-login\"\n";
        $setup-content ~= "fi\n";
    }

    for @always-scripts -> $script {
        $setup-content ~= "[ -x \"$script\" ] && . \"$script\"\n";
    }

    $setup-script-path.IO.dirname.IO.mkdir;
    $setup-script-path.IO.spurt($setup-content);
    $setup-script-path.IO.chmod(0o755);

    Logging.log("Generated login scripts wrapper with {@once-scripts.elems + @always-scripts.elems} external script references");
}

sub generate-session-setup-script() is export {
    my $s = Settings.instance;
    my @once-lines = $s.get-first-login-commands();
    my @always-lines = $s.get-login-commands();

    return unless @once-lines || @always-lines;

    my $setup-script-path = get-session-setup-script-path();
    unless $setup-script-path.IO.e {
        die "login scripts wrapper does not exist. "
          ~ "Call generate-session-setup before generate-session-setup-script.";
    }

    my $content = $setup-script-path.IO.slurp;

    if @once-lines {
        my $insertion = @once-lines.map({"    $_"}).join("\n") ~ "\n";
        my $marker = '    rm -f "$HOME/.config/ditana/trigger-first-login"';
        if $content.contains($marker) {
            $content = $content.subst($marker, $insertion ~ $marker);
        } else {
            # No existing first-login block — create one
            $content ~= "\nif [ -f \"\$HOME/.config/ditana/trigger-first-login\" ]; then\n";
            $content ~= $insertion;
            $content ~= "    rm -f \"\$HOME/.config/ditana/trigger-first-login\"\n";
            $content ~= "fi\n";
        }
    }

    if @always-lines {
        $content ~= @always-lines.map({"$_"}).join("\n") ~ "\n";
    }

    $setup-script-path.IO.spurt($content);
    Logging.log("Updated login scripts wrapper with {@once-lines.elems + @always-lines.elems} inline command line(s)");
}

sub generate-autostart-entries() is export {
    my $s = Settings.instance;
    my @entries = $s.get-autostart-entries;
    my $autostart-dir = $s.get("real-install")
        ?? '/mnt/etc/xdg/autostart'
        !! "/tmp/ditana-autostart";

    run-and-echo("mkdir", "-p", $autostart-dir) unless $autostart-dir.IO.d;

    for @entries -> $entry {
        my ($only-show-in, $script-path) = @($entry);
        my $basename = $script-path.IO.basename.subst(/\.sh$/, '');
        my $desktop-path = "$autostart-dir/ditana-{$basename}.desktop";

        my $content = "[Desktop Entry]\n";
        $content ~= "Type=Application\n";
        $content ~= "Exec=/bin/bash -c '$script-path'\n";
        $content ~= "Hidden=false\n";
        $content ~= "NoDisplay=true\n";
        $content ~= "X-GNOME-Autostart-enabled=true\n";
        $content ~= "Name=Ditana {$basename}\n";
        if $only-show-in && $only-show-in.chars > 0 {
            $content ~= "OnlyShowIn={$only-show-in}\n";
        }
        $content ~= "Terminal=false\n";

        $desktop-path.IO.spurt($content);
        Logging.log("Generated autostart entry: $desktop-path");
    }
}
