use v6.d;
use Test;

# The live medium switches block cloning in ZFS off with the line that
# ditana-filesystem puts on an installed system, in a file of the same name,
# airootfs/etc/modprobe.d/ditana-zfs-bclone.conf. Its comment says why.
#
# A line in modprobe.d can get lost without anything failing: modprobe skips a
# line it cannot parse and goes on all the same, and a comment that ends in a
# backslash swallows the line below it. And having the line in the root file
# system is not enough: the medium loads zfs early from its initramfs
# (MODULES=(zfs) in its mkinitcpio configuration), so the options zfs is loaded
# with are the ones in the image's own modprobe.d.

constant ON-MEDIUM = '/etc/modprobe.d/ditana-zfs-bclone.conf';
constant LINE      = 'options zfs zfs_bclone_enabled=0';

my $airootfs = $?FILE.IO.absolute.IO.parent.parent.parent.child('airootfs');
my $conf     = $airootfs.add(ON-MEDIUM.substr(1));
ok $conf.f, "the profile carries {ON-MEDIUM}";

# --- what modprobe reads -----------------------------------------------------

# modprobe is handed the directory rather than the file, because the directory
# is what it reads on the medium, and there it takes only the files whose names
# end in .conf. --showconfig also prints what the kernel command line and the
# kernel modules of this machine declare; an empty configuration shows the
# same, so that is what is taken away.
sub showconfig(Str $config) {
    my $proc = run 'modprobe', '--config', $config, '--showconfig', :out, :err;
    $proc.out.lines(:close).Bag, $proc.err.lines(:close).Bag
}

my ($out, $err)           = showconfig($conf.parent.absolute);
my ($base-out, $base-err) = showconfig('/dev/null');
my @read       = ($out (-) $base-out).kxxv.sort;
my @complaints = ($err (-) $base-err).kxxv.sort;

is-deeply @read.grep({ (.words[1] // '') eq 'zfs' }).Array, [LINE],
    'modprobe reads the line for zfs from the profile as it is written, and no other';
is-deeply @complaints, [], 'and finds nothing there it cannot parse';

# --- what the initramfs carries ----------------------------------------------

# mkinitcpio builds the medium's initramfs from the presets in
# etc/mkinitcpio.d, and a preset names the configuration its image is built
# with. A configuration named that way is read alone, without the drop-ins
# beside it. A preset that names none gets the package's /etc/mkinitcpio.conf,
# which the profile does not carry, so the check fails rather than guess what
# it holds. Presets and configurations are bash, and bash reads them here too.
my $presets = run 'bash', '-c', q:to/SH/, 'presets', $airootfs.absolute, :out, :err;
    shopt -s nullglob
    for preset in "$1"/etc/mkinitcpio.d/*.preset; do
        (
            . "$preset"
            for p in "${PRESETS[@]}"; do
                var=${p}_config
                config=${!var:-${ALL_config:-/etc/mkinitcpio.conf}}
                hooks=$(. "$1$config" && echo "${HOOKS[*]}")
                printf '%s\t%s\t%s\t%s\n' "${preset##*/}" "$p" "$config" "$hooks"
            done
        )
    done
    SH
my @images = $presets.out.lines(:close).map(*.split("\t").List);
$presets.err.slurp(:close);

ok @images, 'the profile has a preset to build the initramfs from';
for @images -> ($preset, $image, $config, $hooks) {
    ok $hooks.words.grep('modconf'),
        "the image $image of $preset is built with modconf, the hook that copies modprobe.d ($config)";
}

# modconf comes with mkinitcpio, and the medium installs the same Arch package
# as this machine, so the hook installed here stands for the one its image is
# built with. Its build() runs with add_full_dir answering whether a call would
# take the file: mkinitcpio's own add_full_dir copies every file below the
# directory it is given whose path matches the glob.
my $modconf = '/usr/lib/initcpio/install/modconf'.IO;
if $modconf.f {
    my $hook = run 'bash', '-c', q:to/SH/, 'modconf', $modconf.absolute, ON-MEDIUM, :out, :err;
        file=$2
        add_full_dir() {
            if [[ $file == "$1"/* && $file == ${2:-*} ]]; then
                printf '%s %s\n' "$1" "${2:-*}"
            fi
        }
        . "$1"
        build
        SH
    my $taken = $hook.out.slurp(:close).trim;
    $hook.err.slurp(:close);
    ok $taken.chars, "and modconf copies {ON-MEDIUM} into the image";
}
else {
    skip 'mkinitcpio is not installed here, so its modconf hook cannot be asked', 1;
}

done-testing;
