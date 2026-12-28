#!/bin/sh
# Mori OS: read the delivered image and say what its filesystem actually configures for apt.
#
# Why this is a separate script rather than a few lines in the build: the chroot tree is not the
# artifact. live-build installs its own archives entry (the one-line source and the key in
# /etc/apt/trusted.gpg.d) several times across the build and re-adds it after the root filesystem
# image has already been made, so looking at the tree at the end gives answers that have nothing to
# do with what ships. Measured on a build that produced a correct image: the tree held
# etc/apt/sources.list.d/mori.list and etc/apt/trusted.gpg.d/mori.key.chroot.asc, while the image
# held neither.
#
# What matters is inside the squashfs. A key in /etc/apt/trusted.gpg.d authenticates every apt
# source on the machine that boots this image, and a source file belonging to another project is an
# archive Mori neither builds, signs nor revokes - the image would then be shipping packages whose
# updates nothing Mori operates can deliver.
#
#   check-image-apt.sh IMAGE [LISTING]
#
# LISTING is a file holding one path per line, relative and without a leading slash, as unsquashfs
# prints them with squashfs-root/ stripped. It exists so debian/ci/test-iso-archive.sh can drive
# every branch against recorded listings instead of against a 1.6 GB build. Without it the listing
# is taken out of IMAGE here: xorriso reads the medium as a file (loop devices do not work on this
# host) and unsquashfs reads the filesystem out of it, neither of which mounts anything.
#
# Exit status: 0 the image is clean, 1 the image carries something it must not or is missing
# something it must have, 2 usage, 3 the image could not be read here - reported as NOT VERIFIED,
# which is never a pass.
set -eu

img="${1:-}"
listing="${2:-}"

if [ -z "$img" ]; then
    printf 'usage: check-image-apt.sh IMAGE [LISTING]\n' >&2
    exit 2
fi

work=''
cleanup() { [ -n "$work" ] && rm -rf "$work"; return 0; }
trap cleanup EXIT INT TERM

if [ -z "$listing" ]; then
    if ! command -v xorriso > /dev/null 2>&1; then
        printf 'image-apt check: NOT VERIFIED - this build has no xorriso, so the image could not be read.\n' >&2
        exit 3
    fi
    if ! command -v unsquashfs > /dev/null 2>&1; then
        printf 'image-apt check: NOT VERIFIED - this build has no unsquashfs, so the image could not be read.\n' >&2
        exit 3
    fi
    if [ ! -s "$img" ]; then
        printf 'image-apt check: %s is not a file with contents\n' "$img" >&2
        exit 3
    fi
    # /live/filesystem.squashfs is where live-build puts the root filesystem of an amd64 hybrid
    # medium. A medium built differently fails here rather than being skipped.
    if ! xorriso -osirrox on -indev "$img" -extract /live/filesystem.squashfs "$work/fs.squashfs" > "$work/xorriso.log" 2>&1; then
        printf 'image-apt check: NOT VERIFIED - xorriso could not extract the root filesystem from %s:\n' "$img" >&2
        sed -e 's/^/  /' "$work/xorriso.log" >&2
        exit 3
    fi
    if ! unsquashfs -no-progress -q -l "$work/fs.squashfs" > "$work/raw" 2>"$work/unsquashfs.log"; then
        printf 'image-apt check: NOT VERIFIED - unsquashfs could not list the filesystem image:\n' >&2
        sed -e 's/^/  /' "$work/unsquashfs.log" >&2
        exit 3
    fi
    sed -e 's|^squashfs-root/||' -e 's|^squashfs-root$|.|' "$work/raw" > "$work/from-image"
    listing="$work/from-image"
    printf 'image-apt check: read %s paths out of the image\n' "$(wc -l < "$listing" | tr -d ' ')"
fi

if [ ! -s "$listing" ]; then
    printf 'image-apt check: the listing %s is empty, so there is nothing to check against\n' "$listing" >&2
    exit 1
fi

# The listing mode above may have brought its own temp directory; a caller-supplied listing has not.
[ -n "$work" ] || work="$(mktemp -d)"

# Files only: the pattern requires a name after the directory, so the directories themselves and
# anything nested below them are not matched.
grep -E '(^|/)etc/apt/sources\.list\.d/[^/]+$' "$listing" > "$work/sources" || :
grep -E '(^|/)etc/apt/trusted\.gpg\.d/[^/]+$' "$listing" > "$work/keys" || :

files=0
bad=0

# 1. Every source the image configures has to belong to Debian or to Mori.
printf 'image-apt check: apt sources in the image\n'
while IFS= read -r path; do
    [ -n "$path" ] || continue
    files=$((files + 1))
    case "${path##*/}" in
        debian.sources|debian.list) printf '  ok    /%s (Debian)\n' "$path" ;;
        mori-os.sources)            printf '  ok    /%s (the conffile mori-archive-keyring owns)\n' "$path" ;;
        mori.list|mori*.list)
            printf '  BAD   /%s: a build-time one-line source survived into the image. 0140-mori-archive.hook.chroot removes it, so this is something written after the hook, or an image built without it.\n' "$path" >&2
            bad=$((bad + 1))
            ;;
        *)
            printf '  BAD   /%s: an apt source belonging to neither Debian nor Mori.\n' "$path" >&2
            bad=$((bad + 1))
            ;;
    esac
done < "$work/sources"

# 2. Every key in the global trust store has to be a Debian archive key. Mori's archive is
#    authenticated by the keyring its package installs, named by that source - not by a key here.
printf 'image-apt check: keys in /etc/apt/trusted.gpg.d\n'
while IFS= read -r path; do
    [ -n "$path" ] || continue
    files=$((files + 1))
    case "${path##*/}" in
        debian-archive-*) printf '  ok    /%s (Debian archive key)\n' "$path" ;;
        mori*)
            printf '  BAD   /%s: the build-time key for Mori archive is in the global trust store, where it authenticates every source on the machine. mori-archive-keyring already installs the keyring the archive is signed with.\n' "$path" >&2
            bad=$((bad + 1))
            ;;
        *)
            printf '  BAD   /%s: a key in the global trust store that is not a Debian archive key.\n' "$path" >&2
            bad=$((bad + 1))
            ;;
    esac
done < "$work/keys"

# 3. The files that make an installed system updatable at all.
printf 'image-apt check: what an installed system needs from Mori\n'
for want in etc/apt/sources.list.d/mori-os.sources \
            usr/share/keyrings/mori-os-archive-keyring.gpg \
            usr/sbin/mori-update \
            etc/mori-update/config.json; do
    if grep -qxF "$want" "$listing"; then
        printf '  ok    /%s\n' "$want"
    else
        printf '  BAD   /%s is not in the image.\n' "$want" >&2
        bad=$((bad + 1))
    fi
done

if [ "$bad" -ne 0 ]; then
    printf 'image-apt check: %d problem(s) in the delivered image, %d apt files inspected\n' "$bad" "$files" >&2
    exit 1
fi

printf 'image-apt check: the image carries the Debian archive keys, the Mori signed source and keyring, the updater and its configuration, and nothing else\n'
exit 0
