#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Reion Wong <reionwong@gmail.com>
# SPDX-License-Identifier: BSD-3-Clause
#
# Downloads what a published suite holds for the named projects, their sources
# and their binary packages for every architecture, laid out as the suite's
# pool is, for debian/publish.sh --add. Each file is checked against the
# SHA-256 the suite's indexes give it, and a file that does not match is not
# left where a publish would find it. See debian/vendored-sources.md for what
# this does and does not establish about the suite itself.
#
#   debian/fetch-published.sh https://download.cutefish.org/debian trixie-nightly published/ settings clock
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if (( $# < 4 )); then
  echo "Usage: debian/fetch-published.sh URL SUITE DIRECTORY PROJECT..." >&2
  exit 1
fi
URL="$1"
SUITE="$2"
mkdir -p "$3"
DEST="$(cd "$3" && pwd)"
shift 3

dists="$URL/dists/$SUITE"
index="$(mktemp)"
trap 'rm -f "$index"' EXIT

# One line for each file the suite holds: its SHA-256, its path and the source
# package it belongs to.
curl -fsSL "$dists/main/source/Sources.xz" | xz -d | awk -v RS= -F '\n' '
  {
    source = ""; directory = ""; checksums = 0; n = 0
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^[A-Za-z0-9-]+:/) {
        checksums = ($i == "Checksums-Sha256:")
        if ($i ~ /^Package: /) source = substr($i, 10)
        if ($i ~ /^Directory: /) directory = substr($i, 12)
      } else if (checksums) {
        split($i, file, " ")
        sums[++n] = file[1]; names[n] = file[3]
      }
    }
    for (j = 1; j <= n; j++) print sums[j], directory "/" names[j], source
  }' > "$index"

architectures="$(curl -fsSL "$dists/Release" | sed -n 's/^Architectures: //p')"
if [[ -z "$architectures" ]]; then
  echo "Error: $SUITE names no architectures" >&2
  exit 1
fi

for architecture in $architectures; do
  curl -fsSL "$dists/main/binary-$architecture/Packages.xz" | xz -d | awk -v RS= -F '\n' '
    {
      package = ""; source = ""; filename = ""; sha256 = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^Package: /) package = substr($i, 10)
        if ($i ~ /^Source: /) { source = substr($i, 9); sub(/ .*/, "", source) }
        if ($i ~ /^Filename: /) filename = substr($i, 11)
        if ($i ~ /^SHA256: /) sha256 = substr($i, 9)
      }
      print sha256, filename, (source == "" ? package : source)
    }' >> "$index"
done

for project in "$@"; do
  source="$(sed -n 's/^Source: //p' "$PACKAGING/debian/$project/debian/control")"
  debs=0
  while read -r sha256 path; do
    [[ "$path" == *.deb ]] && debs=$((debs + 1))
    mkdir -p "$DEST/${path%/*}"
    # Fetched under a name the suite's layout does not use, checked, and only then
    # moved in: a file that fails the check must not be sitting in the pool for the
    # next publish.sh to pick up, which is what an unchecked download into its final
    # place would leave behind.
    pending="$DEST/${path##*/}.pending"
    # The server's time, so that syncing the pool back finds the file unchanged.
    if ! curl -fsSLR -o "$pending" "$URL/$path"; then
      rm -f "$pending"
      echo "Error: $URL/$path is not there to fetch" >&2
      exit 1
    fi
    if ! echo "$sha256  $pending" | sha256sum --check --quiet; then
      rm -f "$pending"
      echo "Error: $path is not the file the $SUITE index describes" >&2
      exit 1
    fi
    mv -f "$pending" "$DEST/$path"
  done < <(awk -v source="$source" '$3 == source { print $1, $2 }' "$index" | sort -u)

  if (( debs == 0 )); then
    echo "Error: $SUITE holds no binary package of $source" >&2
    exit 1
  fi
  echo "==> $source"
done
