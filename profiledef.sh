#!/usr/bin/env bash
# shellcheck disable=SC2034

iso_name="Ditana"
iso_label="Ditana_$DITANA_BUILD_ID"
iso_publisher="Ditana GNU/Linux <https://ditana.org>"
iso_application="Ditana GNU/Linux Install/Rescue System"
iso_version="$DITANA_VERSION"
install_dir="ditana"
buildmodes=('iso')
bootmodes=('bios.syslinux'
           'uefi.systemd-boot')
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-b' '1M' '-Xdict-size' '1M')
bootstrap_tarball_compression=('zstd' '-c' '-T0' '--auto-threads=logical' '--long' '-19')
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/root"]="0:0:750"
  ["/root/.automated_script.sh"]="0:0:755"
  ["/root/.gnupg"]="0:0:700"
  ["/usr/local/bin/choose-mirror"]="0:0:755"
  ["/usr/local/bin/ditana-config-drive"]="0:0:755"
  ["/usr/local/bin/ditana-report"]="0:0:755"
  ["/usr/local/bin/livecd-sound"]="0:0:755"
)
