#!/usr/bin/env bash
# Builds a Mori OS live image with live-build.
#
# MORI_APT_LINE is required and must name a package archive Mori operates, e.g.
#
#   MORI_APT_LINE="deb [signed-by=/usr/share/keyrings/mori.asc] https://downloads.example/debian trixie main"
#   MORI_APT_KEY=https://downloads.example/mori.asc  ./build.sh
#
# The hosts are examples: Mori runs no archive yet, so a build needs the
# operator to say where one is.
#
# There is no default. Mori runs no archive yet, so an unattended build is not
# possible, and the line that used to make one work pointed at
# https://download.cutefish.org/debian — another project's repository, from which
# a Mori image would have installed packages Mori neither built nor signed. That
# is why this script stops rather than supplies a fallback: an image assembled
# that way is an upstream image wearing a Mori file name, and must not be
# described as one.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root." >&2
    exit 1
fi

cd "$(dirname "$0")"

: "${MORI_APT_LINE:?MORI_APT_LINE is not set. Name the APT archive Mori operates; \
there is no Mori archive published yet, so a build without one is not possible.}"

# Spelled out rather than filtered by pattern, because the mistake this guards
# against is someone restoring the old line to get a green build.
case "$MORI_APT_LINE" in
    *cutefish*|*download.cutefish.org*)  # identity-scan:ignore - this case rejects the line
        echo "MORI_APT_LINE names an archive Mori does not operate:" >&2
        echo "  $MORI_APT_LINE" >&2
        echo "A Mori image must install from a repository Mori builds and signs." >&2
        exit 1
        ;;
esac

# The key is checked with it: a Mori archive signed with a key pulled from
# upstream would be the same arrangement wearing a different filename.
case "${MORI_APT_KEY:-}" in
    *cutefish*)
        echo "MORI_APT_KEY comes from a host Mori does not operate:" >&2
        echo "  $MORI_APT_KEY" >&2
        exit 1
        ;;
esac

ARCHIVES="config/archives"
mkdir -p "$ARCHIVES"
trap 'rm -f "$ARCHIVES/mori.list.chroot" "$ARCHIVES/mori.key.chroot"' EXIT

# Substituted in bash rather than sed: an apt line carries | and [ ] freely, and
# a delimiter-escaped sed is a way to write the wrong line silently.
while IFS= read -r line; do
    printf '%s\n' "${line//@APT_LINE@/$MORI_APT_LINE}"
done < "$ARCHIVES/mori.list.chroot.in" > "$ARCHIVES/mori.list.chroot"
echo "==> [archives] using: $MORI_APT_LINE"

if [[ -n "${MORI_APT_KEY:-}" ]]; then
    if [[ -f "$MORI_APT_KEY" ]]; then
        cp "$MORI_APT_KEY" "$ARCHIVES/mori.key.chroot"
    else
        curl -fsSL "$MORI_APT_KEY" -o "$ARCHIVES/mori.key.chroot"
    fi
    echo "==> [archives] key from: $MORI_APT_KEY"
fi

ARCH="$(dpkg --print-architecture)"
# A BIOS-bootable hybrid image exists only for amd64; arm64 boots UEFI alone.
if [[ "$ARCH" == amd64 ]]; then
    IMAGE=iso-hybrid
    OPTIONS=()
    ISO="live-image-$ARCH.hybrid.iso"
else
    IMAGE=iso
    OPTIONS=(--bootloaders grub-efi)
    ISO="live-image-$ARCH.iso"
fi

lb clean --purge || true

# What the medium says about itself when someone runs `xorriso -toc` on the file. live-build's defaults
# are "Debian trixie <date>" as the volume and "Debian Live project" as the publisher, which is what an
# image built here would otherwise be labelled with - and an image whose own metadata names another
# project is the cosmetic-rename defect this phase is not supposed to ship. The volume id is limited to
# 32 characters and the others to 128 by the standard; live-build warns rather than fails, so the length
# is checked here. @ISOVOLUME_TS@ is live-build's own substitution, kept so the volume matches the
# build's timestamp rather than the clock of whoever ran it.
ISO_VOLUME="MORI_LIVE_@ISOVOLUME_TS@"
ISO_PUBLISHER="Mori OS; https://github.com/Morii-OS"
ISO_APPLICATION="Mori OS live image"
(( ${#ISO_VOLUME} <= 32 )) || { echo "ISO volume id would be ${#ISO_VOLUME} characters, the limit is 32" >&2; exit 1; }

# The boot entries. A serial console is not something a release image should carry - it duplicates the
# log on machines where the kernel picks another device first - but a validation image has to be usable
# with nobody at the machine, and this host can boot a guest without showing one. So it is opt-in, and
# the image built with it is a development image, which is what the artifact is labelled.
APPEND="boot=live components quiet loglevel=3 splash plymouth.force-scale=1 username=mori hostname=mori nouveau.atomic=1"
if [[ -n "${MORI_SERIAL_CONSOLE:-}" ]]; then
    APPEND="$APPEND console=$MORI_SERIAL_CONSOLE"
    echo "==> [boot] serial console: console=$MORI_SERIAL_CONSOLE (validation image, not a release setting)"
fi

# `boot=live components` is live-boot's own syntax, so the initramfs is named rather than left to the
# mode's default: an image whose bootloader passes options one initramfs understands and whose
# initramfs is another one's does not mount its own filesystem, and the failure looks like a bad ISO.
lb config \
    --mode debian \
    --distribution trixie \
    --architecture "$ARCH" \
    --binary-image "$IMAGE" \
    "${OPTIONS[@]}" \
    --archive-areas "main contrib non-free-firmware" \
    --apt-recommends false \
    --debootstrap-options "--include=ca-certificates" \
    --initramfs live-boot \
    --iso-volume "$ISO_VOLUME" \
    --iso-publisher "$ISO_PUBLISHER" \
    --iso-application "$ISO_APPLICATION" \
    --bootappend-live "$APPEND"

lb build

if [[ ! -f "$ISO" ]]; then
    echo "Expected ISO was not produced: $ISO" >&2
    exit 1
fi

NAME="${1:-mori-debian-13-$ARCH}"
mv "$ISO" "$NAME.iso"
if [[ -f "live-image-$ARCH.packages" ]]; then
    mv "live-image-$ARCH.packages" "$NAME.packages"
fi
