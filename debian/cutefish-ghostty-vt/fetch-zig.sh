#!/usr/bin/env bash
# Downloads the Zig that `zig` pins for this machine into DIR, checks its
# SHA-256 and its minisign signature, and prints the directory to put on
# PATH. Zig is not in Debian, so the package build cannot depend on it.
#
#   export PATH="$(debian/cutefish-ghostty-vt/fetch-zig.sh /opt):$PATH"
set -Eeuo pipefail

DIR="${1:?usage: fetch-zig.sh DIR}"
PINS="$(dirname "${BASH_SOURCE[0]}")/zig"

[[ -r "$PINS" ]] || { echo "Error: $PINS is not there to read the Zig pins from" >&2; exit 1; }

key="$(awk '$1 == "minisign-key" { print $2 }' "$PINS")"
[[ -n "$key" ]] || { echo "Error: $PINS pins no minisign key, so nothing can be signed by it" >&2; exit 1; }
# Read as a value, not with read: a pin file holding no line for this machine has
# to be the script's own refusal, not an exit status from a failed builtin.
pinned="$(awk -v machine="$(uname -m)" '$1 == machine { print $2, $3 }' "$PINS")"
url="${pinned%% *}"
sha256="${pinned##* }"
[[ -n "$url" && "$sha256" != "$url" ]] || { echo "Error: no Zig pinned for $(uname -m)" >&2; exit 1; }
[[ -n "$sha256" ]] || { echo "Error: the Zig pinned for $(uname -m) has no hash beside it" >&2; exit 1; }

archive="$DIR/$(basename "$url")"
mkdir -p "$DIR"
if ! curl -fsSL -o "$archive" "$url"; then
  rm -f "$archive"
  echo "Error: $url is not there to fetch" >&2
  exit 1
fi
if ! curl -fsSL -o "$archive.minisig" "$url.minisig"; then
  rm -f "$archive" "$archive.minisig"
  echo "Error: $url.minisig is not there, so the Zig pinned for $(uname -m) is unsigned" >&2
  exit 1
fi
if ! echo "$sha256  $archive" | sha256sum --check --quiet; then
  rm -f "$archive" "$archive.minisig"
  echo "Error: the Zig at $url is not the file $PINS describes ($sha256)" >&2
  exit 1
fi
if ! minisign -Vq -P "$key" -m "$archive"; then
  rm -f "$archive" "$archive.minisig"
  echo "Error: the Zig at $url is not signed by the key $PINS names" >&2
  exit 1
fi

tree="$DIR/$(basename "$url" .tar.xz)"
rm -rf "$tree"
tar -xJf "$archive" -C "$DIR"
rm -f "$archive" "$archive.minisig"
echo "$tree"
