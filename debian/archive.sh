#!/usr/bin/env bash
# Where Mori's signed APT archive lives, read from the package that configures an
# installed system to use it.
#
# One source of truth rather than three: the URI in the image, the URI
# debian/publish-archive.sh pushes to, and the URI a person is told to add are
# then the same string, and moving the archive is a change to that file and a
# package update - not a hunt for a repository variable nobody remembers setting.
#
#   debian/archive.sh line   the deb line live-build and apt take
#   debian/archive.sh uri    the archive URI alone
#   debian/archive.sh suite  the suite name
#   debian/archive.sh arch   the architecture Mori publishes
#   debian/archive.sh key    the armoured public key, in this repository
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sources="$here/mori-archive-keyring/etc/apt/sources.list.d/mori-os.sources"
keyring="$here/mori-archive-keyring/keyring/mori-os-archive-keyring.asc"

field() { awk -v name="$1" '$1 == name ":" { print $2; exit }' "$sources"; }

[[ -r $sources ]] || { echo "no Mori archive description at $sources" >&2; exit 1; }
uri="$(field URIs)"
suite="$(field Suites)"
component="$(field Components)"
arch="$(field Architectures)"
trust="$(field Signed-By)"

for value in uri suite component arch trust; do
  [[ -n ${!value} ]] || { echo "$sources names no ${value}"; exit 1; }
done

case "${1:-line}" in
  line) echo "deb [arch=$arch signed-by=$trust] $uri $suite $component" ;;
  uri) echo "$uri" ;;
  suite) echo "$suite" ;;
  arch) echo "$arch" ;;
  key) echo "$keyring" ;;
  *) echo "usage: debian/archive.sh [line|uri|suite|arch|key]" >&2; exit 2 ;;
esac
