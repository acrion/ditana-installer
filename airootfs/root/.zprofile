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

chmod +x main.raku
chmod +x json-kdl-converter
chmod +x bind-mount/root/enable-ditana.sh
chmod +x bind-mount/root/chroot-install.sh
chmod +x bind-mount/root/sign-ditana.sh
chmod +x .raku/bin/s6
export PATH="$HOME/.raku/bin:$PATH"

# A login by ssh gets a shell. The installer belongs to the console, where tty1
# logs in by itself, and run-ditana-installer.sh ends whatever installer runs
# before it starts one -- an ssh login that started it would end the one on
# the console, in the middle of an unattended installation if one runs. Since
# the config drive can let root in by key, that login is an ordinary event.
if [[ -n ${SSH_CONNECTION:-} ]]; then
    print "The installer runs on the console. Watch it or answer it: tmux attach -t ditana"
    print "Install unattended instead: put an answer file at /root/autoinstall.kdl, then"
    print "run: systemctl restart getty@tty1"
else
    bash ./run-ditana-installer.sh
fi
