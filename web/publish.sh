#!/usr/bin/env bash
# Writes the Mori OS download page from the ISOs published in the bucket and
# uploads it, with the R2 credentials of the environment.
#
#   MORI_DOWNLOAD_BASE=https://downloads.mori.example/iso/nightly \
#     web/publish.sh BUCKET
set -Eeuo pipefail

BUCKET="$1"

# Where the published ISOs are readable over HTTPS. There is no default: this
# script used to point at the upstream project's download host, which would
# have Mori's front page list another distribution's images.
: "${MORI_DOWNLOAD_BASE:?MORI_DOWNLOAD_BASE is required, e.g. https://downloads.example/iso/nightly}"
BASE="${MORI_DOWNLOAD_BASE%/}"

s3() { aws s3 --endpoint-url "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" "$@"; }

isos=()
# AMD64 only, which is what Mori builds, boots and ships.
for arch in amd64; do
  name="$(curl -fsSL "$BASE/LATEST-$arch" 2>/dev/null)" || continue
  headers="$(curl -fsSI "$BASE/$name.iso" | tr -d '\r')" || continue
  size="$(awk 'tolower($1) == "content-length:" { print $2 }' <<< "$headers")"
  built="$(sed -n 's/^[Ll]ast-[Mm]odified: //p' <<< "$headers")"
  isos+=("$arch" "$name" "$size" "$built")
done

"$(dirname "$0")/index.sh" "${isos[@]}" > index.html
s3 cp index.html "s3://$BUCKET/index.html"
s3 cp index.html "s3://$BUCKET/debian/index.html"
s3 cp "$(dirname "$0")/favicon.svg" "s3://$BUCKET/favicon.svg" --content-type image/svg+xml

# The ISOs had a page and a LATEST of their own before the front page listed them.
s3 rm "s3://$BUCKET/iso/nightly/index.html"
s3 rm "s3://$BUCKET/iso/nightly/LATEST"
