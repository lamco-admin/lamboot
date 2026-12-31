#!/usr/bin/env bash
# Build one downstream package in a clean container, without publishing it, then
# install the result in a second clean container and check that the files land.
#
#   tools/ci/package-smoke.sh deb|deb-main|rpm|aur|aur-source|archinstall
#
# CONTAINER_ENGINE   podman or docker, with any global options (default: podman,
#                    else docker). Images come from the registries and are
#                    stored wherever the engine keeps them.
# SMOKE_WORK         where the fixture, the build and the packages go
#                    (default /var/tmp/lamboot-package-smoke/<channel>).
#
# The prebuilt channels (deb, rpm, aur) repackage the signed -bin release
# tarball, which needs signing keys and so can't be made here. They're built
# from a tarball of the same layout whose loaders are stubs: the real installer,
# hooks, units and tools, with files that only look like loaders. That proves
# the recipes, their file lists and their maintainer scripts against today's
# tree; it says nothing about the signed binaries. deb-main builds the real
# loader from source and signs nothing. aur-source does the same on Arch, from a
# git archive of the tree under test in place of the public tag archive.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHANNEL="${1:?usage: package-smoke.sh deb|deb-main|rpm|aur|aur-source|archinstall}"
WORK="${SMOKE_WORK:-/var/tmp/lamboot-package-smoke}/${CHANNEL}"

if [[ -z "${CONTAINER_ENGINE:-}" ]]; then
    if command -v podman >/dev/null 2>&1; then CONTAINER_ENGINE=podman
    elif command -v docker >/dev/null 2>&1; then CONTAINER_ENGINE=docker
    else echo "package-smoke: neither podman nor docker is installed" >&2; exit 2
    fi
fi
# Word-split on purpose: the engine may carry global options.
# shellcheck disable=SC2206
ENGINE=($CONTAINER_ENGINE)

rm -rf "$WORK"
mkdir -p "$WORK/out" "$WORK/fixture"

pe_stub() {
    { printf 'MZ'; head -c 40000 /dev/zero | tr '\0' 'x'; printf '%s' "$2"; } > "$1"
}

# fixture VERSION — $WORK/fixture/lamboot-VERSION-x86_64.tar.gz, laid out as
# package-release.sh lays out the -bin tarball.
fixture() {
    local version="$1" t
    local stage="$WORK/fixture/stage/lamboot-${version}"
    local r="$REPO_ROOT"
    mkdir -p "$stage"/{lib,man/man1,man/man8,completions,EFI/LamBoot/modules,systemd,kernel-hooks,kernel-install,pacman-hooks,apt-hooks}
    for t in lamboot-install lamboot-kernel-hook lamboot-bootorder-guard lamboot-trust-rotate \
             lamboot-inspect-alternative lamboot-monitor.py lamboot-host-sampler sign-lamboot.sh \
             sign-unlock sign-lock build-ovmf-vars.sh lamboot-inspect lamboot-pcrlock; do
        cp -a "$r/tools/$t" "$stage/$t"
    done
    cp -a "$r/tools/lamboot_inspect" "$stage/lamboot_inspect"
    cp -a "$r/lib/esp-deploy.sh" "$stage/lib/"
    "$r/tools/registry-to-man" "$r/tools/lamboot-inspect" "$stage/man/man1" >/dev/null
    "$r/tools/help-to-man" "$r/tools/lamboot-install" lamboot-install 8 "$version" \
        "install, update or remove the LamBoot UEFI bootloader" "$stage/man/man8/lamboot-install.8"
    "$r/tools/help-to-man" "$r/tools/lamboot-pcrlock" lamboot-pcrlock 8 "$version" \
        "write the systemd-pcrlock component files for LamBoot" "$stage/man/man8/lamboot-pcrlock.8"
    cp -a "$r/tools/man/lamboot-sign.1" "$stage/man/man1/"
    cp -a "$r/tools/completions/." "$stage/completions/"
    cp -a "$r/systemd/." "$stage/systemd/"
    cp -a "$r/kernel-hooks/." "$stage/kernel-hooks/"
    cp -a "$r/kernel-install/." "$stage/kernel-install/"
    cp -a "$r/pacman-hooks/." "$stage/pacman-hooks/"
    cp -a "$r/apt-hooks/." "$stage/apt-hooks/"
    cp "$r/examples/policy.toml" "$stage/EFI/LamBoot/"
    cp "$r/lamboot-modules/manifest.toml" "$stage/EFI/LamBoot/modules/"
    pe_stub "$stage/EFI/LamBoot/lambootx64.efi" U
    pe_stub "$stage/EFI/LamBoot/lambootx64-signed.efi" S
    printf 'stub certificate for the package smoke test\n' > "$stage/EFI/LamBoot/db.der"
    cp "$stage/EFI/LamBoot/db.der" "$stage/lamboot-signing.der"
    printf 'stub vars file for the package smoke test\n' > "$stage/OVMF_VARS_lamboot.fd"
    mkdir -p "$stage/packaging/installers" "$stage/packaging/aur/lamboot"
    cp -a "$r/packaging/installers/." "$stage/packaging/installers/"
    cp "$r/packaging/aur/lamboot-bin/95-lamboot.hook" "$stage/packaging/aur/lamboot/"
    cp "$r/CHANGELOG.md" "$r/SECURITY.md" "$r/LICENSE" "$r/LICENSE-MIT" "$r/LICENSE-APACHE" \
       "$r/THIRD_PARTY_NOTICES.md" "$stage/"
    cp "$r/packaging/tarball-README.md" "$stage/README.md"
    tar -C "$WORK/fixture/stage" -czf "$WORK/fixture/lamboot-${version}-x86_64.tar.gz" "lamboot-${version}"
}

# in_container IMAGE MOUNT... -- COMMAND... — a throwaway container.
in_container() {
    local image="$1"; shift
    local mounts=()
    while [[ "$1" != "--" ]]; do mounts+=(-v "$1"); shift; done
    shift
    "${ENGINE[@]}" run --rm "${mounts[@]}" "$image" "$@"
}

# The checks every channel's installed package has to pass. $1 is the channel's
# own check, run after these; the loader named by the last argument has to be
# the one the channel ships.
# shellcheck disable=SC2016 # Run by the container's shell, not expanded here.
CHECKS_COMMON='
fail() { echo "package-smoke: FAIL: $*" >&2; exit 1; }
for f in /usr/bin/lamboot-install /usr/bin/lamboot-sign; do
    [ -L "$f" ] || fail "$f is not a symlink"
    [ -x "$(readlink -f "$f")" ] || fail "$f does not resolve to an executable"
done
[ "$(readlink -f /usr/bin/lamboot-install)" = /usr/share/lamboot/lamboot-install ] || fail "lamboot-install resolves elsewhere"
[ -f /usr/lib/lamboot/esp-deploy.sh ] || fail "/usr/lib/lamboot/esp-deploy.sh is missing"
for f in EFI/LamBoot/lambootx64.efi EFI/LamBoot/policy.toml lamboot-kernel-hook lamboot-bootorder-guard \
         lamboot-trust-rotate lamboot-inspect-alternative systemd/lamboot-mark-success.service \
         systemd/lamboot-bootorder-guard.service kernel-hooks/zz-lamboot-postinst kernel-install/90-lamboot.install \
         lamboot_inspect lamboot-pcrlock lamboot-host-sampler lamboot-monitor.py sign-lamboot.sh sign-unlock \
         sign-lock build-ovmf-vars.sh lib/esp-deploy.sh systemd/lamboot-host-sampler.timer \
         kernel-hooks/zzzz-lamboot-proxmox; do
    [ -e "/usr/share/lamboot/$f" ] || fail "/usr/share/lamboot/$f is missing"
done
[ -x /usr/share/lamboot/lamboot-pcrlock ] || fail "lamboot-pcrlock is not executable"
/usr/share/lamboot/lamboot-pcrlock --help | grep -q "^lamboot-pcrlock: " || fail "lamboot-pcrlock --help failed"
ls /usr/share/man/man8/lamboot-pcrlock.8* >/dev/null 2>&1 || fail "the lamboot-pcrlock man page is missing"
find /usr/share/doc /usr/share/licenses -name "THIRD_PARTY_NOTICES.md*" 2>/dev/null | grep -q . || fail "the third-party notices are missing"
ls /usr/share/man/man8/lamboot-install.8* >/dev/null 2>&1 || fail "the lamboot-install man page is missing"
ls /usr/share/man/man1/lamboot-sign.1* >/dev/null 2>&1 || fail "the lamboot-sign man page is missing"
[ -f /usr/share/bash-completion/completions/lamboot-inspect ] || fail "the bash completion is missing"
out=$(/usr/bin/lamboot-install --version) || fail "lamboot-install --version failed"
case "$out" in "lamboot-install "*) ;; *) fail "unexpected --version output: $out" ;; esac
/usr/bin/lamboot-install --capabilities | grep -q "\"tool\":\"lamboot-install\"" || fail "--capabilities printed no record"
find /usr/share/lamboot -type f -perm /022 | grep -q . && fail "files under /usr/share/lamboot are group or world writable"
echo "package-smoke: installed files check out"
'

# The same checks after removal: nothing the package owned may be left.
# shellcheck disable=SC2016 # Run by the container's shell, not expanded here.
# An upgrade of the package calls the installer's --package-upgrade. A record of
# an installation and a transaction make it say so, which shows it was called; a
# container has no ESP for it to write.
# shellcheck disable=SC2016 # The text is for the container's shell.
upgrade_check() {
    printf '%s\n' 'mkdir -p /etc/lamboot; : > /etc/lamboot/install-options' \
        "TRANSACTIONAL_UPDATE=1 $1 > /tmp/upgrade.log 2>&1 || { cat /tmp/upgrade.log; echo 'FAIL: the upgrade failed' >&2; exit 1; }" \
        "grep -q 'inside this transaction' /tmp/upgrade.log || { cat /tmp/upgrade.log; echo 'FAIL: the upgrade did not call lamboot-install --package-upgrade' >&2; exit 1; }" \
        '[ -e /usr/lib/systemd/system/lamboot-update.service ] || { echo "FAIL: lamboot-update.service is missing" >&2; exit 1; }' \
        '[ -z "$(find /etc/systemd/system -name lamboot-update.service)" ] || { echo "FAIL: lamboot-update.service is enabled" >&2; exit 1; }' \
        'rm -rf /etc/lamboot'
}

CHECKS_REMOVED='
for f in /usr/bin/lamboot-install /usr/bin/lamboot-sign /usr/lib/lamboot /usr/share/lamboot; do
    if [ -e "$f" ] || [ -L "$f" ]; then echo "package-smoke: FAIL: $f is still there after removal" >&2; exit 1; fi
done
echo "package-smoke: nothing left after removal"
'

channel_deb() {
    local version
    version=$(awk 'NR==1 { gsub(/[()]/, "", $2); sub(/-[^-]*$/, "", $2); print $2 }' "$REPO_ROOT/packaging/deb/debian/changelog")
    fixture "$version"
    cp "$WORK/fixture/lamboot-${version}-x86_64.tar.gz" "$WORK/out/lamboot_${version}.orig.tar.gz"
    cat > "$WORK/build.sh" <<EOF
set -eux
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends build-essential devscripts equivs fakeroot
mkdir /build && cd /build
tar xzf /work/fixture/lamboot-${version}-x86_64.tar.gz
cp -a /src/packaging/deb/debian lamboot-${version}/debian
cd lamboot-${version}
mk-build-deps -i -r -t 'apt-get -y -qq --no-install-recommends' debian/control
dpkg-buildpackage -us -uc -b
cp ../lamboot_*.deb /work/out/
EOF
    in_container docker.io/library/debian:13 "$REPO_ROOT:/src:ro" "$WORK:/work" -- bash /work/build.sh
    cat > "$WORK/install.sh" <<EOF
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends /work/out/lamboot_*.deb
$CHECKS_COMMON
[ -e /usr/share/lamboot/EFI/LamBoot/lambootx64-signed.efi ] || fail "the signed loader is missing"
$(upgrade_check "apt-get install -y --reinstall --no-install-recommends /work/out/lamboot_*.deb")
apt-get purge -y -qq lamboot
$CHECKS_REMOVED
EOF
    in_container docker.io/library/debian:13 "$WORK:/work:ro" -- bash /work/install.sh
}

channel_deb_main() {
    local version
    version=$(awk 'NR==1 { gsub(/[()]/, "", $2); sub(/-[^-]*$/, "", $2); print $2 }' "$REPO_ROOT/packaging/debian-main/debian/changelog")
    mkdir -p "$WORK/src"
    git -C "$REPO_ROOT" archive --prefix="lamboot-${version}/" HEAD | tar -x -C "$WORK/src"
    cp -a "$REPO_ROOT/packaging/debian-main/debian" "$WORK/src/lamboot-${version}/debian"
    cat > "$WORK/build.sh" <<EOF
set -eux
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends build-essential devscripts equivs fakeroot
cd /work/src/lamboot-${version}
mk-build-deps -i -r -t 'apt-get -y -qq --no-install-recommends' debian/control
dpkg-buildpackage -us -uc -b
cp ../lamboot_*.deb /work/out/
EOF
    in_container docker.io/library/debian:unstable "$WORK:/work" -- bash /work/build.sh
    cat > "$WORK/install.sh" <<EOF
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends /work/out/lamboot_*.deb
$CHECKS_COMMON
[ ! -e /usr/share/lamboot/EFI/LamBoot/lambootx64-signed.efi ] || fail "an unsigned build ships a signed loader"
$(upgrade_check "apt-get install -y --reinstall --no-install-recommends /work/out/lamboot_*.deb")
apt-get purge -y -qq lamboot
$CHECKS_REMOVED
EOF
    in_container docker.io/library/debian:unstable "$WORK:/work:ro" -- bash /work/install.sh
}

channel_rpm() {
    local version
    version=$(awk '/^Version:/ { print $2; exit }' "$REPO_ROOT/packaging/rpm/lamboot.spec")
    fixture "$version"
    cat > "$WORK/build.sh" <<EOF
set -eux
dnf -y -q install rpm-build rsync gzip
mkdir -p /root/rpmbuild/SOURCES
cp /work/fixture/lamboot-${version}-x86_64.tar.gz /root/rpmbuild/SOURCES/
rpmbuild -bb --define "_topdir /root/rpmbuild" /src/packaging/rpm/lamboot.spec
cp /root/rpmbuild/RPMS/*/lamboot-*.rpm /work/out/
EOF
    in_container docker.io/library/fedora:latest "$REPO_ROOT:/src:ro" "$WORK:/work" -- bash /work/build.sh
    cat > "$WORK/install.sh" <<EOF
set -eu
# The container image sets tsflags=nodocs, which would drop the man pages being checked.
dnf -y -q --setopt=tsflags= install /work/out/lamboot-*.rpm
$CHECKS_COMMON
[ -e /usr/share/lamboot/EFI/LamBoot/lambootx64-signed.efi ] || fail "the signed loader is missing"
$(upgrade_check "dnf -y reinstall /work/out/lamboot-*.rpm")
dnf -y -q remove lamboot
$CHECKS_REMOVED
EOF
    in_container docker.io/library/fedora:latest "$WORK:/work:ro" -- bash /work/install.sh
}

# build_aur_bin — $WORK/out/lamboot-bin-*.pkg.tar.* from the fixture tarball.
build_aur_bin() {
    local version
    version=$(awk -F= '/^pkgver=/ { print $2; exit }' "$REPO_ROOT/packaging/aur/lamboot-bin/PKGBUILD")
    fixture "$version"
    cat > "$WORK/build.sh" <<EOF
set -eux
pacman -Syu --noconfirm --needed base-devel
useradd -m builder
install -d -o builder /home/builder/pkg
cp -a /src/packaging/aur/lamboot-bin/. /home/builder/pkg/
# makepkg uses a source file that's already in SRCDEST instead of downloading,
# so the fixture stands in for the release assets; the checksum and signature
# files are empty because the PKGBUILD's sums are SKIP and the check is off.
for a in lamboot-${version}-x86_64.tar.gz; do
    cp /work/fixture/\$a /home/builder/pkg/\$a
    : > /home/builder/pkg/\$a.sha256
    : > /home/builder/pkg/\$a.asc
done
chown -R builder /home/builder/pkg
cd /home/builder/pkg
su builder -c 'makepkg --noconfirm --nodeps --skippgpcheck --nocheck'
cp /home/builder/pkg/*.pkg.tar.* /work/out/
EOF
    in_container docker.io/library/archlinux:latest "$REPO_ROOT:/src:ro" "$WORK:/work" -- bash /work/build.sh
}

channel_aur() {
    build_aur_bin
    cat > "$WORK/install.sh" <<EOF
set -eu
pacman -Sy --noconfirm --needed python efibootmgr
# The container image's pacman.conf has NoExtract lines for man pages and docs,
# which would drop the man pages being checked.
grep -v '^NoExtract' /etc/pacman.conf > /etc/pacman-smoke.conf
pacman --config /etc/pacman-smoke.conf -U --noconfirm /work/out/lamboot-bin-*.pkg.tar.*
$CHECKS_COMMON
[ -e /usr/share/lamboot/EFI/LamBoot/lambootx64-signed.efi ] || fail "the signed loader is missing"
[ -f /usr/share/libalpm/hooks/95-lamboot.hook ] || fail "the pacman hook is missing"
$(upgrade_check "pacman --config /etc/pacman-smoke.conf -U --noconfirm /work/out/lamboot-bin-*.pkg.tar.*")
pacman -R --noconfirm lamboot-bin
$CHECKS_REMOVED
EOF
    in_container docker.io/library/archlinux:latest "$WORK:/work:ro" -- bash /work/install.sh
}

channel_aur_source() {
    local version
    version=$(awk -F= '/^pkgver=/ { print $2; exit }' "$REPO_ROOT/packaging/aur/lamboot/PKGBUILD")
    mkdir -p "$WORK/src"
    git -C "$REPO_ROOT" archive --prefix="lamboot-${version}/" HEAD | gzip -n > "$WORK/src/lamboot-${version}.tar.gz"
    cat > "$WORK/build.sh" <<EOF
set -eux
pacman -Syu --noconfirm --needed base-devel rust rust-src
useradd -m builder
install -d -o builder /home/builder/pkg /home/builder/stub
cp -a /src/packaging/aur/lamboot/. /home/builder/pkg/
# makepkg uses a source file that's already in SRCDEST instead of downloading,
# so the archive of this tree stands in for the public tag archive. The
# PKGBUILD's sums are SKIP in the dev tree, so nothing checks the stand-in.
cp /work/src/lamboot-${version}.tar.gz /home/builder/pkg/
chown -R builder /home/builder/pkg
# A package that stands in for lamboot-bin, with the same conflicts and provides.
cat > /home/builder/stub/PKGBUILD <<'PB'
pkgname=lamboot-bin
pkgver=${version}
pkgrel=1
arch=('x86_64')
provides=("lamboot=\$pkgver")
conflicts=('lamboot')
package() { :; }
PB
chown -R builder /home/builder/stub
su builder -c 'cd /home/builder/stub && makepkg --noconfirm'
cd /home/builder/pkg
# The checked-in .SRCINFO has to be what makepkg makes from the PKGBUILD.
su builder -c 'makepkg --printsrcinfo' | diff - /src/packaging/aur/lamboot/.SRCINFO
su builder -c 'makepkg --noconfirm --nodeps --nocheck'
cp /home/builder/pkg/lamboot-${version}-*.pkg.tar.* /home/builder/stub/lamboot-bin-*.pkg.tar.* /work/out/
EOF
    in_container docker.io/library/archlinux:latest "$REPO_ROOT:/src:ro" "$WORK:/work" -- bash /work/build.sh
    cat > "$WORK/install.sh" <<EOF
set -eu
pacman -Sy --noconfirm --needed python efibootmgr
# The container image's pacman.conf has NoExtract lines for man pages and docs,
# which would drop the man pages being checked.
grep -v '^NoExtract' /etc/pacman.conf > /etc/pacman-smoke.conf
pacman --config /etc/pacman-smoke.conf -U --noconfirm /work/out/lamboot-${version}-*.pkg.tar.* | tee /tmp/install.log
$CHECKS_COMMON
grep -q 'unsigned' /tmp/install.log || fail "the install message doesn't say the build is unsigned"
grep -q 'lamboot-bin' /tmp/install.log || fail "the install message doesn't point to lamboot-bin"
[ "\$(head -c 2 /usr/share/lamboot/EFI/LamBoot/lambootx64.efi)" = MZ ] || fail "the loader isn't a PE image"
[ "\$(stat -c %s /usr/share/lamboot/EFI/LamBoot/lambootx64.efi)" -gt 100000 ] || fail "the loader is too small to be real"
for m in nvme-diag mem-quick pci-inventory diag-shell; do
    [ -s "/usr/share/lamboot/EFI/LamBoot/modules/\$m.efi" ] || fail "the module \$m.efi is missing"
done
if ls /usr/share/lamboot/EFI/LamBoot/*-signed.efi >/dev/null 2>&1; then fail "an unsigned build ships a signed loader"; fi
[ -f /usr/share/libalpm/hooks/95-lamboot.hook ] || fail "the pacman hook is missing"
grep -qF '; "\$i" --update --quiet; ' /usr/share/libalpm/hooks/95-lamboot.hook || fail "the pacman hook runs something else"
grep -qF '/usr/bin/lamboot-install --package-upgrade; ' /usr/share/libalpm/hooks/95-lamboot.hook || fail "the pacman hook doesn't update on a package upgrade"
if pacman --config /etc/pacman-smoke.conf -U --noconfirm /work/out/lamboot-bin-*.pkg.tar.* >/dev/null 2>&1; then
    fail "lamboot-bin installed alongside lamboot"
fi
if pacman -Q lamboot-bin >/dev/null 2>&1; then fail "lamboot-bin is installed after a refused conflict"; fi
$(upgrade_check "pacman --config /etc/pacman-smoke.conf -U --noconfirm /work/out/lamboot-${version}-*.pkg.tar.*")
pacman -R --noconfirm lamboot
$CHECKS_REMOVED
EOF
    in_container docker.io/library/archlinux:latest "$WORK:/work:ro" -- bash /work/install.sh
}

# Not a package: the archinstall plugin against the archinstall Arch ships today,
# and against the earlier 4.x releases, which older installation media carry.
# The container stands in for the installation medium, with lamboot-bin
# installed, and installs into pacstrapped roots, which needs --privileged.
channel_archinstall() {
    build_aur_bin
    cat > "$WORK/check.sh" <<'EOF'
set -euo pipefail
# The image's NoExtract lines would leave lamboot-bin without its man pages here,
# and it couldn't be repeated in a target.
sed -i '/^NoExtract/d' /etc/pacman.conf
{
    pacman -Syu --noconfirm --needed python archinstall arch-install-scripts efibootmgr
    pacman -U --noconfirm /work/out/lamboot-bin-*.pkg.tar.*
    # pacstrap and arch-chroot mount a new devtmpfs, which only the machine's
    # own root may do. Under a rootless engine they get the container's /dev,
    # and its submounts need a lazy umount.
    if ! { mkdir /tmp/devtest && mount -t devtmpfs udev /tmp/devtest && umount /tmp/devtest; } 2>/dev/null; then
        cat > /usr/local/bin/mount <<'SHIM'
#!/bin/bash
[[ " $* " == *" -t devtmpfs "* ]] && exec /usr/bin/mount --rbind --make-rslave /dev "$2"
exec /usr/bin/mount "$@"
SHIM
        printf '#!/bin/bash\nexec /usr/bin/umount -l "$@"\n' > /usr/local/bin/umount
        chmod +x /usr/local/bin/mount /usr/local/bin/umount
        hash -r
    fi
    mkdir -p /var/tmp/ai-roots/base
    pacstrap /var/tmp/ai-roots/base pacman
    # A root that's a plain directory isn't a mount point, which pacman's space
    # check needs; an installation's target is one.
    sed -i '/^CheckSpace/d' /var/tmp/ai-roots/base/etc/pacman.conf
    # The dependencies, downloaded once for every copy of the root.
    arch-chroot /var/tmp/ai-roots/base pacman -Sw --noconfirm python efibootmgr
} >/work/out/pacman.log 2>&1 || { tail -20 /work/out/pacman.log; exit 1; }
export LAMBOOT_BASE_ROOT=/var/tmp/ai-roots/base
LAMBOOT_PACKAGE_FILE=$(echo /work/out/lamboot-bin-*.pkg.tar.*)
export LAMBOOT_PACKAGE_FILE
cd /src/packaging/installers/archinstall
PREFIX=/ PYTHON=python3 bash ./install-archinstall-plugin.sh >/dev/null
check=/src/packaging/installers/archinstall/tests/check_real_archinstall.py
cd /
rc=0
LAMBOOT_PACKAGE_WAYS=1 python3 "$check" || rc=1
pacman -Q lamboot-bin >/dev/null 2>&1 || pacman -U --noconfirm "$LAMBOOT_PACKAGE_FILE" >/dev/null
for v in ${ARCHINSTALL_VERSIONS:-4.0 4.1 4.2 4.3 4.4}; do
    mkdir -p "/tmp/ai-$v"
    curl -fsSL --retry 3 "https://github.com/archlinux/archinstall/archive/refs/tags/$v.tar.gz" | tar xz -C "/tmp/ai-$v" --strip-components=1
    PYTHONPATH="/tmp/ai-$v" python3 "$check" "$v" || rc=1
done
exit "$rc"
EOF
    "${ENGINE[@]}" run --rm --privileged -v "$REPO_ROOT:/src:ro" -v "$WORK:/work" docker.io/library/archlinux:latest \
        env ARCHINSTALL_VERSIONS="${ARCHINSTALL_VERSIONS:-}" bash /work/check.sh \
        || { echo "package-smoke: FAIL: the plugin doesn't fit every supported archinstall" >&2; return 1; }
}

case "$CHANNEL" in
    archinstall) channel_archinstall ;;
    deb)      channel_deb ;;
    deb-main) channel_deb_main ;;
    rpm)      channel_rpm ;;
    aur)      channel_aur ;;
    aur-source) channel_aur_source ;;
    *) echo "package-smoke: unknown channel '$CHANNEL'" >&2; exit 2 ;;
esac
echo "package-smoke: $CHANNEL ok"
