#!/usr/bin/env bash
# Writes the front page of Mori's download area to standard output, with one
# download per published ISO: NAME.iso of SIZE bytes for ARCH, built at DATE.
#
#   web/index.sh [ARCH NAME SIZE DATE]...
#
# Two things decide what the page says, because neither exists yet:
#
#   MORI_APT_LINE   the deb line of an archive Mori builds and signs
#   MORI_FINGERPRINT the fingerprint of the key that signs it
#
# With neither, the page states plainly that Mori publishes no APT repository,
# rather than quoting somebody else's. Every link here is relative to the bucket
# this run writes to; nothing on the page points at another project's downloads.
set -Eeuo pipefail

# Mori has no signing key of its own yet, so there is no fingerprint to print.
FINGERPRINT="${MORI_FINGERPRINT:-}"
MORI_KEY_URL="${MORI_KEY_URL:-}"
DOCS="https://github.com/Morii-OS/mori-os"
VERSION="$(awk '$1 == "cutefish-desktop" { print $2 }' "$(dirname "$0")/../versions")"

header() {
  cat << EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$1</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<style>
:root {
  color-scheme: light dark;
  --background: #ffffff;
  --alternate-background: #f2f4f5;
  --text: #323238;
  --secondary-text: #64646e;
  --highlight: #3385ff;
  --separator: rgba(100, 100, 110, 0.1);
  font-family: "Noto Sans", system-ui, sans-serif;
  line-height: 1.7;
}
@media (prefers-color-scheme: dark) {
  :root {
    --background: #1c1c1d;
    --alternate-background: #3c3c3d;
    --text: #ffffff;
    --secondary-text: #888888;
    --separator: rgba(136, 136, 136, 0.3);
  }
}
body { margin: 0; background: var(--background); color: var(--text); -webkit-font-smoothing: antialiased; }
main { max-width: 640px; margin: 0 auto; padding: 48px 24px 64px; }
h1, h2 { font-weight: 600; line-height: 1.25; letter-spacing: -0.015em; }
h1 { font-size: 2rem; margin: 0 0 8px; }
h2 { font-size: 1.25rem; margin: 40px 0 8px; }
p { margin: 8px 0; }
.lead { color: var(--secondary-text); }
a { color: var(--highlight); text-decoration: none; }
a:hover { text-decoration: underline; }
pre { background: var(--alternate-background); border-radius: 10px; padding: 12px 16px; overflow-x: auto; font-size: 0.875rem; line-height: 1.6; }
code { font-family: ui-monospace, "Noto Sans Mono", monospace; }
.file { background: var(--alternate-background); border-radius: 10px; padding: 16px; margin: 16px 0; }
.file .name { font-weight: 600; word-break: break-all; }
.file .meta { color: var(--secondary-text); font-size: 0.875rem; }
footer { margin-top: 48px; padding-top: 16px; border-top: 1px solid var(--separator); color: var(--secondary-text); font-size: 0.875rem; }
</style>
</head>
<body>
<main>
EOF
}

footer() {
  cat << EOF
<footer>
Built and published by
<a href="https://github.com/Morii-OS/mori-packaging/actions">GitHub Actions</a>
from <a href="https://github.com/Morii-OS/mori-packaging">Morii-OS/mori-packaging</a>.
See the <a href="$DOCS">Mori OS documentation</a> for how the system is put
together; Mori is built on <a href="https://github.com/cutefishos">Cutefish OS</a>.
</footer>
</main>
<script>
// Build times are written in UTC; the reader's browser knows their time zone.
for (const time of document.querySelectorAll("time[datetime]")) {
  time.textContent = new Date(time.dateTime).toLocaleString("en-US", {
    year: "numeric", month: "long", day: "numeric",
    hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
}
</script>
</body>
</html>
EOF
}

root() {
  header "Mori OS Downloads"
  cat << EOF
<h1>Mori OS Downloads</h1>
<p class="lead">Nightly live ISOs of Mori OS, built from the latest code. Nothing
here is a release: Mori has made none.</p>

<h2>Mori OS $VERSION nightly ISO</h2>
<p>The newest live ISO of Mori OS $VERSION on Debian 13, built from the latest
code: try it from a USB stick and install from there. It is meant for testing;
only the newest one is kept.</p>
EOF
  while (( $# >= 4 )); do
    iso_file "$1" "$2" "$3" "$4"
    shift 4
  done
  cat << EOF
<p>Compare the checksum, then verify that the ISO came from this organisation's
build workflow and has not changed since, with the
<a href="https://cli.github.com/">GitHub CLI</a> 2.49 or later:</p>
<pre><code>sha256sum -c NAME.iso.sha256
gh attestation verify NAME.iso --repo Morii-OS/mori-packaging</code></pre>
<p><a href="/iso/nightly/LATEST-amd64">LATEST-amd64</a> and
<a href="/iso/nightly/LATEST-arm64">LATEST-arm64</a> always name the newest ISO,
for scripts.</p>

$(apt_section)

<h2>What went into the packages</h2>
<p><a href="/debian/dists/trixie-nightly/commits">commits</a> lists the commit of every
project the newest build used, and
<a href="/debian/dists/trixie-nightly/SHA256SUMS">SHA256SUMS</a> the checksum of every
file it made. Each file also has a
<a href="https://github.com/Morii-OS/mori-packaging/attestations">build provenance attestation</a>.</p>
EOF
  footer
}

apt_section() {
  if [[ -z "${MORI_APT_LINE:-}" || -z "$FINGERPRINT" || -z "$MORI_KEY_URL" ]]; then
    cat << 'EOF'
<h2>APT repository for Debian 13</h2>
<p><strong>Mori publishes no APT repository.</strong> Installing Mori's packages
means building them from <code>Morii-OS/*</code> sources with
<code>debian/build.sh</code> until an archive Mori builds, signs and hosts
exists. Instructions to add one would name a host Mori does not run.</p>
EOF
    return
  fi
  cat << EOF
<h2>APT repository for Debian 13</h2>
<p>To add the Mori desktop to Debian 13 (trixie) on amd64 or arm64, download the
key, check that its fingerprint is the one printed below, and add the
repository:</p>
<pre><code>sudo mkdir -p /etc/apt/keyrings
sudo curl -fsSLo /etc/apt/keyrings/mori.asc $MORI_KEY_URL
gpg --show-keys /etc/apt/keyrings/mori.asc
echo "$MORI_APT_LINE" \\
  | sudo tee /etc/apt/sources.list.d/mori.sources
sudo apt update
sudo apt install cutefish-desktop</code></pre>

<h2>Signing key</h2>
<pre><code>Mori OS Archive Key
ed25519, fingerprint $FINGERPRINT</code></pre>
<p>Only the build workflow can sign with it.</p>
EOF
}

iso_file() {
  local arch="$1" name="$2" size="$3" built stamp human
  built="$(date -u -d "$4" '+%B %-d, %Y, %H:%M UTC')"
  stamp="$(date -u -d "$4" '+%Y-%m-%dT%H:%M:%SZ')"
  human="$(awk -v b="$size" 'BEGIN { printf "%.2f GB", b / 1e9 }')"

  cat << EOF
<div class="file">
<div class="name"><a href="/iso/nightly/$name.iso">$name.iso</a></div>
<div class="meta">$arch &middot; $human &middot; built <time datetime="$stamp">$built</time> &middot;
<a href="/iso/nightly/$name.iso.sha256">SHA-256</a> &middot;
<a href="/iso/nightly/$name.packages">package list</a></div>
</div>
EOF
}

(( $# % 4 == 0 )) || { echo "Usage: web/index.sh [ARCH NAME SIZE DATE]..." >&2; exit 1; }
root "$@"
