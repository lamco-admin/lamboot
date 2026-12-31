#!/usr/bin/env bash
# Unpack Debian trixie packages into a directory, through a private apt tree, so
# the runner's own package state isn't touched. For what the runner's
# distribution doesn't ship, and only files that are data, run inside QEMU or
# are run with the libraries unpacked beside them. No dependencies are resolved:
# name every package needed. linux-image-ARCH stands for the kernel package it
# depends on.
#
# usage: tools/ci/debian-packages.sh ARCH DEST PACKAGE...
#
# Needs debian-archive-keyring, which apt checks the downloads against.
set -euo pipefail

arch="${1:?usage: $0 ARCH DEST PACKAGE...}"
dest="${2:?usage: $0 ARCH DEST PACKAGE...}"
shift 2

apt_dir="${dest}.apt"
mkdir -p "$apt_dir/state/lists/partial" "$apt_dir/cache/archives/partial" "$apt_dir/debs" "$dest"
echo "deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg arch=${arch}] http://deb.debian.org/debian trixie main" > "$apt_dir/sources.list"
apt_opts=(-o "Dir::State=$apt_dir/state" -o Dir::State::status=/dev/null -o "Dir::Cache=$apt_dir/cache"
          -o "Dir::Etc::sourcelist=$apt_dir/sources.list" -o Dir::Etc::sourceparts=/dev/null
          -o "APT::Architecture=${arch}" -o "APT::Architectures=${arch}")
apt-get "${apt_opts[@]}" update

packages=()
for package in "$@"; do
    case "$package" in
        linux-image-amd64 | linux-image-arm64)
            package=$(apt-cache "${apt_opts[@]}" depends "$package" | awk '/Depends:/ && !found {print $2; found = 1}')
            ;;
    esac
    packages+=("$package")
done
(cd "$apt_dir/debs" && apt-get "${apt_opts[@]}" download "${packages[@]}")
for deb in "$apt_dir"/debs/*.deb; do
    dpkg-deb -x "$deb" "$dest"
done
rm -rf "$apt_dir"
