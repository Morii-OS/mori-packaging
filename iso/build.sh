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

# The build has to authenticate the archive it installs from, and the installed system
# has to keep authenticating it. signed-by in the line does both; a key file does the
# build half and config/hooks/normal/0140-mori-archive.hook.chroot does the rest. Neither
# is optional: without one, apt installs Mori packages on the strength of nothing, and the
# image that comes out is not describable as an updatable system.
case "$MORI_APT_LINE" in
    *"trusted=yes"*|*"trusted=true"*)
        echo "MORI_APT_LINE says trusted, which makes the archive believed whatever key signed it." >&2
        echo "  $MORI_APT_LINE" >&2
        echo "Mori signs the archive. Name the keyring with [signed-by=...], or give" >&2
        echo "MORI_APT_KEY and let the image's own hook wire the keyring package." >&2
        exit 1
        ;;
    *signed-by=*)
        echo "==> [archives] authenticated by the line itself"
        ;;
    *)
        if [[ -z "${MORI_APT_KEY:-}" ]]; then
            echo "MORI_APT_LINE names no signing key and MORI_APT_KEY is not set." >&2
            echo "  $MORI_APT_LINE" >&2
            echo "Either put [signed-by=/usr/share/keyrings/mori-os-archive-keyring.gpg] in the" >&2
            echo "line - which is what the installed system ends up with, because mori-archive-keyring" >&2
            echo "provides that file - or point MORI_APT_KEY at the armoured public key so the build" >&2
            echo "can authenticate the archive before that package is in place." >&2
            exit 1
        fi
        ;;
esac

ARCHIVES="config/archives"
mkdir -p "$ARCHIVES"
trap 'rm -f "$ARCHIVES/mori.list.chroot" "$ARCHIVES/mori.key.chroot"' EXIT

# A signed-by= line names a keyring that only exists once mori-archive-keyring is
# installed, which is later than the first apt run the build makes. Measured: the
# bootstrap stage died with `Reading "/usr/share/keyrings/mori-os-archive-keyring.gpg":
# No such file or directory`. So when the operator also hands over MORI_APT_KEY, the
# build authenticates through that key - live-build puts it in the chroot's trusted
# store before it reads any index - and the signed-by form stays what the installed
# system uses, because the package ships both the file and the source line naming it.
build_line="$MORI_APT_LINE"
case "$MORI_APT_LINE" in
    *"signed-by="*)
        if [[ -n "${MORI_APT_KEY:-}" ]]; then
            rest="${MORI_APT_LINE#*[}"
            opts="${rest%%]*}"
            after="${rest#*]}"
            keep=""
            for opt in $opts; do
                [[ "$opt" == signed-by=* ]] && continue
                keep+="$opt "
            done
            keep="${keep% }"
            if [[ -n "$keep" ]]; then
                build_line="deb [$keep]$after"
            else
                build_line="deb$after"
            fi
            echo "==> [archives] the build reads the archive through MORI_APT_KEY; the"
            echo "    signed-by path is left to mori-archive-keyring on the installed system"
            echo "      build line:     $build_line"
            echo "      installed line: $MORI_APT_LINE"
        fi
        ;;
esac

# Substituted in bash rather than sed: an apt line carries | and [ ] freely, and
# a delimiter-escaped sed is a way to write the wrong line silently.
while IFS= read -r line; do
    printf '%s\n' "${line//@APT_LINE@/$build_line}"
done < "$ARCHIVES/mori.list.chroot.in" > "$ARCHIVES/mori.list.chroot"
echo "==> [archives] using: $build_line"

if [[ -n "${MORI_APT_KEY:-}" ]]; then
    if [[ -f "$MORI_APT_KEY" ]]; then
        cp "$MORI_APT_KEY" "$ARCHIVES/mori.key.chroot"
    else
        curl -fsSL "$MORI_APT_KEY" -o "$ARCHIVES/mori.key.chroot"
    fi
    echo "==> [archives] key from: $MORI_APT_KEY"
fi

# What the render produced is read back rather than assumed: a template that lost its
# @APT_LINE@, or an apt line carrying a newline, leaves a file live-build will happily
# half-use, and the image that comes out has no archive to update from.
deb_lines="$(grep -c '^deb ' "$ARCHIVES/mori.list.chroot" || true)"
if [[ "$deb_lines" != 1 ]]; then
    echo "config/archives/mori.list.chroot holds $deb_lines deb lines after rendering; expected 1." >&2
    grep -n '^deb ' "$ARCHIVES/mori.list.chroot" >&2 || true
    exit 1
fi
grep -q '@APT_LINE@' "$ARCHIVES/mori.list.chroot" && {
    echo "the rendered archive file still holds the template marker." >&2; exit 1; } || true

# The updater and its keyring have to be in the image for the installed system to update,
# and the hook that wires the source refuses to run without them. Saying so here saves an
# hour of building to find it out.
for name in mori-archive-keyring mori-update; do
    if ! grep -q "^${name}$" config/package-lists/update.list.chroot; then
        echo "config/package-lists/update.list.chroot does not list $name." >&2
        exit 1
    fi
done
echo "==> [update] mori-archive-keyring and mori-update are in the package lists"

# The same reason, a different failure: nothing here stops the build from working, but an
# image without a Secret Service provider is an image where every password an application
# offered to remember was thrown away, and the display manager's PAM line for unlocking it
# (-optional pam_gnome_keyring.so) passes quietly when the module is not installed. Say it
# before the hour of building, not after the first reboot.
for name in gnome-keyring libpam-gnome-keyring; do
    if ! grep -q "^${name}$" config/package-lists/desktop.list.chroot; then
        echo "config/package-lists/desktop.list.chroot does not list $name." >&2
        exit 1
    fi
done
echo "==> [secrets] gnome-keyring and libpam-gnome-keyring are in the package lists"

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
# Reproducibility has to be asked for. live-build reads SOURCE_DATE_EPOCH for the
# filesystem creation times, the squashfs and the date the medium carries; without it
# every run stamps the image with the wall clock, two builds of one input differ by
# more than nothing, and "reproducible" becomes a claim rather than a measurement.
# The workflow sets it from the run's stamp. A local run without one still builds,
# and is told that what it made is not comparable.
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    [[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || { echo "SOURCE_DATE_EPOCH must be a count of seconds" >&2; exit 1; }
    if (( SOURCE_DATE_EPOCH > $(date -u +%s) )); then
        echo "SOURCE_DATE_EPOCH names a future instant; an image cannot be dated ahead of the build that made it." >&2
        exit 1
    fi
    date -u -d "@$SOURCE_DATE_EPOCH" '+==> [epoch] the image is stamped %Y-%m-%dT%H:%M:%SZ'
    echo "==> [epoch] two builds at this epoch are expected to match; any difference is a finding"
else
    echo "==> [epoch] SOURCE_DATE_EPOCH unset: this image carries the time it was built at" >&2
fi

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

# What the medium carries for apt, read out of the medium. That is a different question from what
# the chroot tree holds: live-build reinstalls its own archives entry after the root filesystem
# image has already been made, so at the end of the build the tree is wrong in both directions.
# 0140-mori-archive.hook.chroot compared the shipped source against the build line mid-build; this
# checks the artifact someone downloads.
#
# A non-zero status here is a defect in the image, and the build stops before it writes a .buildinfo
# for it. Status 3 means the image could not be read from inside this build at all: the check says
# NOT VERIFIED rather than pretending, and iso/ci-build.sh and scripts/vm/check-iso.sh are what an
# image built that way has to lean on.
if [[ -x check-image-apt.sh ]]; then
    set +e
    image_check="$(./check-image-apt.sh "$NAME.iso" 2>&1)"
    image_check_status=$?
    set -e
    printf '%s\n' "$image_check" | sed -e 's/^/==> [image] /'
    case "$image_check_status" in
        0) ;;
        3) echo "==> [image] NOT VERIFIED from inside this build; inspect the medium before shipping it." >&2 ;;
        *) exit 1 ;;
    esac
else
    echo "==> [image] iso/check-image-apt.sh is missing or not executable, so the delivered image was not inspected" >&2
    exit 1
fi

# What this file is, said by the build rather than by whoever uploads it: the
# architecture, the epoch the image was stamped at, and the size and checksum a
# download can be compared against. Without it a release note has to be written
# from memory, and an ISO whose stated size does not match the file is worse than
# one that says nothing.
printf 'architecture=%s\n' "$ARCH" > "$NAME.buildinfo"
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    printf 'source-date-epoch=%s\n' "$SOURCE_DATE_EPOCH" >> "$NAME.buildinfo"
    date -u -d "@$SOURCE_DATE_EPOCH" '+source-date=%Y-%m-%dT%H:%M:%SZ' >> "$NAME.buildinfo"
else
    printf 'source-date-epoch=\n' >> "$NAME.buildinfo"
fi
printf 'apt-line=%s\n' "$MORI_APT_LINE" >> "$NAME.buildinfo"
printf 'apt-line-build=%s\n' "$build_line" >> "$NAME.buildinfo"
printf 'size=%s\n' "$(stat -c %s "$NAME.iso")" >> "$NAME.buildinfo"
sha256sum "$NAME.iso" | awk '{ print "sha256=" $1 }' >> "$NAME.buildinfo"
echo "==> [buildinfo] $NAME.buildinfo"
