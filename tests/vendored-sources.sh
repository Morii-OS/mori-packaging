#!/usr/bin/env bash
# Checks what this repository's vendored downloads refuse, and that
# debian/vendored-sources.md still describes them.
#
# Two scripts put third-party bytes on disk here: debian/cutefish-ghostty-vt/fetch-zig.sh
# and debian/fetch-published.sh (debian/build.sh's fetch_upstream reads the same
# two kinds of pin, and is covered by the pin and document cases below). Each is
# run here against fixtures this script makes, on a host on 127.0.0.1, and each
# case states what has to happen:
#
#   a file whose bytes are not what the record or the index gave it   -> refused
#   a signature from a key other than the pinned one, bytes matching -> refused
#   a signature that is not there at all                             -> refused
#   a file the index lists and the host does not have                -> refused
#   and in every refused case, nothing left where a build or a publish would
#   find it, because an unchecked file sitting in a pool is the failure that
#   goes unnoticed.
#
# The cases that must be accepted are here for the same reason: a check that had
# silently stopped running looks exactly like a check that passed.
set -Eeuo pipefail

export LC_ALL=C

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOC="$PACKAGING/debian/vendored-sources.md"

for tool in curl python3 xz minisign sha256sum; do
  command -v "$tool" > /dev/null || { printf 'FAIL %s is not installed, so these cases cannot run\n' "$tool"; exit 1; }
done

work="$(mktemp -d)"
server=''
stop() { if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; fi; }
trap 'stop; rm -rf "$work"' EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; if [[ -n "${2:-}" ]]; then printf '     %s\n' "$2"; fi; }

# A refusal has to be the script saying no, not a tool falling over on the way.
CRASHES='unbound variable|syntax error|command not found|Traceback|uninitialized|Segmentation'
crashed() { printf '%s\n' "$1" | grep -qE "$CRASHES"; }

judge() {
  local name=$1 expect=$2 needle=$3
  if crashed "$out"; then
    bad "$name: stopped on a shell error, not on a refusal" "$(printf '%s\n' "$out" | grep -m1 -E "$CRASHES")"
  elif [[ "$expect" == pass && $status -ne 0 ]]; then
    bad "$name: expected it to be accepted, exit $status" "$(printf '%s\n' "$out" | tail -1)"
  elif [[ "$expect" == fail && $status -eq 0 ]]; then
    bad "$name: expected it to be refused, but it was accepted" "$(printf '%s\n' "$out" | tail -3 | tr '\n' '|')"
  elif [[ -n "$needle" && "$out" != *"$needle"* ]]; then
    bad "$name: stopped for some other reason" "wanted: $needle"
    printf '     got: %s\n' "$(printf '%s\n' "$out" | tail -1)"
  else
    ok "$name"
  fi
}

# ------------------------------------------------------------ the published suite
# A suite in the shape apt writes one: pool files, a Release naming the
# architectures, and Sources and Packages indexes whose SHA-256 lines describe
# those files.
python3 - "$work" <<'PY'
import hashlib, lzma, os, sys

work = sys.argv[1]
suite = os.path.join(work, 'suite')
pool = 'pool/main/s/settings'
files = {
    pool + '/settings_1.0.dsc': b'Format: 3.0 (quilt)\nSource: settings\n',
    pool + '/settings_1.0.orig.tar.gz': b'the upstream tarball\n',
    pool + '/settings_1.0_amd64.deb': b'the binary package\n',
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


for name, data in files.items():
    path = os.path.join(suite, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as handle:
        handle.write(data)

dists = os.path.join(suite, 'dists', 'trixie')
os.makedirs(os.path.join(dists, 'main', 'source'), exist_ok=True)
os.makedirs(os.path.join(dists, 'main', 'binary-amd64'), exist_ok=True)
with open(os.path.join(dists, 'Release'), 'w') as handle:
    handle.write('Origin: Mori\nSuite: trixie\nArchitectures: amd64\n')

source = 'Package: settings\nDirectory: %s\nFiles:\n' % pool
sums = 'Checksums-Sha256:\n'
for name, data in files.items():
    # A source index lists the files of the source package, as a .dsc does. The
    # binary is only in the binary index, which is what makes "a suite whose
    # Packages indexes hold no binary" a case the script has to notice.
    if name.endswith('.deb'):
        continue
    short = os.path.basename(name)
    sums += ' %s %d %s\n' % (digest(data), len(data), short)
    source += ' %s %d %s\n' % (digest(data), len(data), short)
with lzma.open(os.path.join(dists, 'main', 'source', 'Sources.xz'), 'wt') as handle:
    handle.write(sums.join([source[:len('Package: settings\n')], source[len('Package: settings\n'):]]))

packages = ''
for name, data in files.items():
    if not name.endswith('.deb'):
        continue
    packages += ('Package: settings\nVersion: 1.0\nArchitecture: amd64\nSource: settings\n'
                 'Filename: %s\nSize: %d\nSHA256: %s\n\n' % (name, len(data), digest(data)))
with lzma.open(os.path.join(dists, 'main', 'binary-amd64', 'Packages.xz'), 'wt') as handle:
    handle.write(packages)

# The packaging directory the script expects: debian/<project>/debian/control.
os.makedirs(os.path.join(work, 'packaging', 'debian', 'settings', 'debian'), exist_ok=True)
with open(os.path.join(work, 'packaging', 'debian', 'settings', 'debian', 'control'), 'w') as handle:
    handle.write('Source: settings\nSection: x11\n\nPackage: settings\nArchitecture: any\n')
PY

python3 - "$work" > "$work/port" <<'PY' &
import http.server, os, sys

WORK = sys.argv[1]

class Handler(http.server.SimpleHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    hits = 0

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == '/__count__':
            body = ('%d\n' % Handler.hits).encode()
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        # With $work/truncate naming part of a path, that path is served as a promise
        # of a file that never arrives: the host begins to send it and stops.
        try:
            with open(os.path.join(WORK, 'truncate')) as handle:
                needle = handle.read().strip()
        except OSError:
            needle = ''
        Handler.hits += 1
        if needle and needle in self.path:
            self.send_response(200)
            self.send_header('Content-Length', '5000')
            self.end_headers()
            try:
                self.wfile.write(b'the beginning of a file, and then the host stops')
            except OSError:
                pass
            self.close_connection = True
            return
        return super().do_GET()

    def do_HEAD(self):
        return super().do_HEAD()

os.chdir(sys.argv[1])
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
PY
server=$!
for _ in $(seq 40); do
  if [[ -s "$work/port" ]]; then break; fi
  sleep 0.25
done
if [[ ! -s "$work/port" ]]; then echo "the fixture host never started"; exit 1; fi
base="http://127.0.0.1:$(cat "$work/port")"
# How many files the fixture host has served. Reading the counter is not a request.
requests() { curl -fsS "$base/__count__" 2>/dev/null || echo 0; }

# The script under test, copied into a packaging tree of its own so that its
# PACKAGING resolution lands in the fixture and not in the repository.
cp "$PACKAGING/debian/fetch-published.sh" "$work/packaging/debian/"

# published_case <name> <pass|fail> <needle>: fetch the fixture suite into a
# destination of its own. The state of the fixture is set by the lines above each call,
# which mutate the one tree the fixture host serves.
published_case() {
  local name=$1 expect=$2 needle=$3
  local dir
  dir="$work/published-$(printf '%s' "$name" | tr -cs '[:alnum:]' '-')"
  rm -rf "$dir"; mkdir -p "$dir"
  out="$(cd "$work/packaging" && bash debian/fetch-published.sh "$base/suite" trixie "$dir/published" settings 2>&1)" && status=0 || status=$?
  judge "$name" "$expect" "$needle"
  printf '%s' "$dir" > "$work/last-published"
}

# left_clean <name> <path>: the refused file may not sit in the pool under its own
# name where publish.sh --add would find it and copy it forward, and an unchecked
# download may not sit there as a .pending file either. Files whose own check passed
# are left as they are, which is what a partial fetch of a correct pool looks like.
left_clean() {
  local name=$1 path=$2 dir pending
  dir="$(cat "$work/last-published")"
  pending=$(cd "$dir" && find . -name '*.pending' -printf '%p\n' 2>/dev/null)
  if [[ -n "$pending" ]]; then
    bad "$name: an unchecked download was left in the pool" "$pending"
  elif [[ -e "$dir/published/$path" ]]; then
    bad "$name: the refused file is in the pool where a publish would find it" "$path"
  else
    ok "$name: the refused file is not in the pool, and no .pending download was left"
  fi
}

# ------------------------------------------------------------------- the cases
# Accepted: every file is what the index says it is.
published_case "a suite whose files match its indexes" pass ''
dir="$(cat "$work/last-published")"
deb="$dir/published/pool/main/s/settings/settings_1.0_amd64.deb"
if [[ -f "$deb" ]] && grep -q 'the binary package' "$deb" \
    && [[ "$(cd "$dir/published" && find . -type f | wc -l | tr -d ' ')" == 3 ]]; then
  ok "and all three files the suite lists are there"
else
  bad "the fetched pool is not the three files the index lists" \
      "$(cd "$dir/published" 2>/dev/null && find . -type f | tr '\n' ' ')"
fi
if [[ -z "$(cd "$dir" && find . -name '*.pending')" ]]; then
  ok "and the accepted fetch left no .pending download behind"
else
  bad "the accepted fetch left a .pending download behind" \
      "$(cd "$dir" && find . -name '*.pending' | tr '\n' ' ')"
fi

# The binary package replaced by other bytes, the index still describing the one
# that was there. This is the case the pool has to come out clean from: the file
# used to be downloaded straight into its final name, checked, and left there when
# the check failed, for the next publish to find.
printf 'a package someone else built\n' > "$work/suite/pool/main/s/settings/settings_1.0_amd64.deb"
published_case "a package that is not what the index measured" fail 'is not the file the trixie index describes'
left_clean "a package that is not what the index measured" pool/main/s/settings/settings_1.0_amd64.deb
# The fixture suite is used again by the cases below, so put its file back.
printf 'the binary package\n' > "$work/suite/pool/main/s/settings/settings_1.0_amd64.deb"

# An index listing a file the host does not have.
rm "$work/suite/pool/main/s/settings/settings_1.0.orig.tar.gz"
published_case "a file the index lists and the host lacks" fail 'is not there to fetch'
left_clean "a file the index lists and the host lacks" pool/main/s/settings/settings_1.0.orig.tar.gz
printf 'the upstream tarball\n' > "$work/suite/pool/main/s/settings/settings_1.0.orig.tar.gz"

# A download that stops partway. This is the case a missing rm -f survives: a partial
# file left under its final name is a file a publish would copy forward, and a partial
# file left as .pending is one the next run would find already there.
printf 'settings_1.0.orig.tar.gz' > "$work/truncate"
published_case "a package whose download stops partway" fail 'is not there to fetch'
left_clean "a package whose download stops partway" pool/main/s/settings/settings_1.0.orig.tar.gz
rm -f "$work/truncate"

# An index that names no binary package at all: a suite is not a source of
# packages just because it answered.
python3 - "$work" <<'PY'
import lzma, os, sys
path = os.path.join(sys.argv[1], 'suite', 'dists', 'trixie', 'main', 'binary-amd64', 'Packages.xz')
with lzma.open(path, 'wt') as handle:
    handle.write('')
PY
published_case "a suite holding no binary package" fail 'holds no binary package'
python3 - "$work" <<'PY'
import hashlib, lzma, os, sys
work = sys.argv[1]
name = 'pool/main/s/settings/settings_1.0_amd64.deb'
data = open(os.path.join(work, 'suite', name), 'rb').read()
path = os.path.join(work, 'suite', 'dists', 'trixie', 'main', 'binary-amd64', 'Packages.xz')
with lzma.open(path, 'wt') as handle:
    handle.write('Package: settings\nVersion: 1.0\nArchitecture: amd64\nSource: settings\n'
                 'Filename: %s\nSize: %d\nSHA256: %s\n\n'
                 % (name, len(data), hashlib.sha256(data).hexdigest()))
PY

# A Release that names no architectures.
printf 'Origin: Mori\nSuite: trixie\n' > "$work/suite/dists/trixie/Release"
published_case "a suite naming no architectures" fail 'names no architectures'
printf 'Origin: Mori\nSuite: trixie\nArchitectures: amd64\n' > "$work/suite/dists/trixie/Release"

# -------------------------------------------------------------------- the Zig
# A key pair of the test's own, and an archive shaped like a Zig release, signed
# by it. The pinned key in the fixture is this public key, so the accepted case is
# the same code path a real fetch takes.
mkdir -p "$work/keys" "$work/zig/zig-x86_64-linux-0.0.0"
printf 'the zig archive\n' > "$work/zig/zig-x86_64-linux-0.0.0/zig"
tar -cJf "$work/zig/zig-x86_64-linux-0.0.0.tar.xz" -C "$work/zig" zig-x86_64-linux-0.0.0
for who in pinned other; do
  minisign -G -f -W -p "$work/keys/$who.pub" -s "$work/keys/$who.key" > /dev/null 2>&1
done
minisign -S -q -s "$work/keys/pinned.key" -m "$work/zig/zig-x86_64-linux-0.0.0.tar.xz"
cp "$work/zig/zig-x86_64-linux-0.0.0.tar.xz" "$work/zig/good.tar.xz"
cp "$work/zig/zig-x86_64-linux-0.0.0.tar.xz.minisig" "$work/zig/good.tar.xz.minisig"
# The exact pinned bytes with no signature file on the host at all.
cp "$work/zig/zig-x86_64-linux-0.0.0.tar.xz" "$work/zig/nosig.tar.xz"
# The same bytes, signed by a key nobody pinned.
cp "$work/zig/good.tar.xz" "$work/zig/wrong-key.tar.xz"
minisign -S -q -s "$work/keys/other.key" -m "$work/zig/wrong-key.tar.xz"
# Other bytes, signed by the pinned key: the signature is valid for the wrong file.
printf 'a different archive\n' > "$work/zig/other-bytes.tar.xz"
minisign -S -q -s "$work/keys/pinned.key" -m "$work/zig/other-bytes.tar.xz"

zig_key="$(awk 'NR == 2' "$work/keys/pinned.pub")"
zig_sha="$(sha256sum < "$work/zig/good.tar.xz" | cut -d' ' -f1)"
cp "$PACKAGING/debian/cutefish-ghostty-vt/fetch-zig.sh" "$work/packaging/debian/cutefish-ghostty-vt/" 2>/dev/null \
    || { mkdir -p "$work/packaging/debian/cutefish-ghostty-vt"; cp "$PACKAGING/debian/cutefish-ghostty-vt/fetch-zig.sh" "$work/packaging/debian/cutefish-ghostty-vt/"; }

# zig_case <name> <pass|fail> <needle> <url of the archive> <sha256 to pin> [machine pin]
zig_case() {
  local name=$1 expect=$2 needle=$3 file=$4 sha=$5
  local machine=${6-$(uname -m)}
  local dir
  dir="$work/zigbin-$(printf '%s' "$name" | tr -cs '[:alnum:]' '-')"
  rm -rf "$dir"; mkdir -p "$dir/bin" "$dir/out"
  cp "$work/packaging/debian/cutefish-ghostty-vt/fetch-zig.sh" "$dir/bin/"
  {
    printf 'minisign-key %s\n' "$zig_key"
    [[ -n "$machine" ]] && printf '%s %s/zig/%s %s\n' "$machine" "$base" "$file" "$sha"
  } > "$dir/bin/zig"
  out="$(bash "$dir/bin/fetch-zig.sh" "$dir/out" 2>&1)" && status=0 || status=$?
  judge "$name" "$expect" "$needle"
  if [[ "$expect" == fail && "${7:-}" == clean ]]; then
    if [[ -z "$(ls -A "$dir/out" 2>/dev/null)" ]]; then
      ok "$name: the destination holds nothing at all, not even the partial download"
    else
      bad "$name: the destination still holds what never finished downloading" \
          "$(ls -A "$dir/out" | tr '\n' ' ')"
    fi
  fi
  if [[ "$expect" == fail ]]; then
    if [[ -n "$(find "$dir/out" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" ]]; then
      bad "$name: refused, yet a tree was unpacked where PATH would find it"
    else
      ok "$name: no Zig tree was left where PATH would find it"
    fi
  fi
}

zig_case "a Zig whose hash and signature match" pass '' zig-x86_64-linux-0.0.0.tar.xz "$zig_sha"
if [[ "$out" == */out/zig-x86_64-linux-0.0.0 && -s "$work/zigbin-a-Zig-whose-hash-and-signature-match/out/zig-x86_64-linux-0.0.0/zig" ]]; then
  ok "and the directory it prints is the tree a build runs from"
else
  bad "the accepted fetch did not print the tree it extracted" "printed: $out"
fi

# Another real archive, signed by the pinned key, pinned to the hash of the release
# it is not. Everything about it passes but the hash, so this is the case that shows
# the hash check is running: without it the archive would be unpacked and printed as
# the directory to put on PATH.
mkdir -p "$work/zig/zig-x86_64-linux-9.9.9"
printf 'a zig nobody released\n' > "$work/zig/zig-x86_64-linux-9.9.9/zig"
tar -cJf "$work/zig/tampered.tar.xz" -C "$work/zig" zig-x86_64-linux-9.9.9
minisign -S -q -s "$work/keys/pinned.key" -m "$work/zig/tampered.tar.xz"
zig_case "a Zig whose bytes are not the pinned hash" fail 'is not the file' tampered.tar.xz "$zig_sha" "$(uname -m)" clean

# The exact pinned bytes with a valid signature from a key that is not the pinned
# one: only the signature can say so, which is what makes this case distinct from
# the hash above.
zig_case "a Zig signed by another key" fail 'is not signed by the key' wrong-key.tar.xz "$(sha256sum < "$work/zig/wrong-key.tar.xz" | cut -d' ' -f1)" "$(uname -m)" clean

# The pinned bytes with no signature file on the host at all.
zig_case "a Zig whose signature is not there" fail 'is unsigned' nosig.tar.xz "$zig_sha" "$(uname -m)" clean

# A download that stops partway: curl fails, and nothing of the partial archive is
# kept under a name a later run would find already fetched.
cp "$work/zig/good.tar.xz" "$work/zig/zig-x86_64-linux-8.8.8.tar.xz"
cp "$work/zig/good.tar.xz.minisig" "$work/zig/zig-x86_64-linux-8.8.8.tar.xz.minisig"
printf 'zig-x86_64-linux-8.8.8.tar.xz' > "$work/truncate"
zig_case "a Zig whose download stops partway" fail 'is not there to fetch' zig-x86_64-linux-8.8.8.tar.xz "$zig_sha" "$(uname -m)" clean
rm -f "$work/truncate"

# Bytes that are not an archive, pinned to their own hash and signed by the pinned key:
# both checks pass, so this is what the last check -- that it unpacks -- is for. It is
# named here because a refusal that comes from tar rather than from a verification is
# worth telling apart from one that does not.
zig_case "a pinned archive that holds no archive" fail 'not recoverable' other-bytes.tar.xz "$(sha256sum < "$work/zig/other-bytes.tar.xz" | cut -d' ' -f1)"

# No pin for this machine: the script has to stop before downloading anything.
before="$(requests)"
zig_case "a machine with no pinned Zig" fail 'no Zig pinned for' good.tar.xz "$zig_sha" ''
after="$(requests)"
if [[ "$before" == "$after" ]]; then
  ok "a machine with no pinned Zig: it asked the host for nothing"
else
  bad "a machine with no pinned Zig: downloaded before deciding" "$((after - before)) requests"
fi

# A pin file that is not there at all fails the same way, rather than being read as
# "nothing pinned, so nothing to check".
before="$(requests)"
dir="$work/zigbin-no-pin-file"; rm -rf "$dir"; mkdir -p "$dir/bin" "$dir/out"
cp "$work/packaging/debian/cutefish-ghostty-vt/fetch-zig.sh" "$dir/bin/"
out="$(bash "$dir/bin/fetch-zig.sh" "$dir/out" 2>&1)" && status=0 || status=$?
judge "no pin file at all" fail 'is not there to read the Zig pins from'
if [[ ! -e "$dir/out" || -z "$(ls -A "$dir/out")" ]]; then
  ok "no pin file at all: nothing was put in the destination"
else
  bad "no pin file at all: something was left in the destination" "$(ls -A "$dir/out")"
fi

# A pin file that names an archive but no key: the bytes could be checked, the
# signature could not, and an unsigned download must not be mistaken for a verified one.
dir="$work/zigbin-no-key"; rm -rf "$dir"; mkdir -p "$dir/bin" "$dir/out"
cp "$work/packaging/debian/cutefish-ghostty-vt/fetch-zig.sh" "$dir/bin/"
printf '%s %s/zig/good.tar.xz %s\n' "$(uname -m)" "$base" "$zig_sha" > "$dir/bin/zig"
out="$(bash "$dir/bin/fetch-zig.sh" "$dir/out" 2>&1)" && status=0 || status=$?
judge "a pin file with no minisign key" fail 'pins no minisign key'
if [[ -z "$(ls -A "$dir/out" 2>/dev/null)" ]]; then
  ok "a pin file with no minisign key: nothing was put in the destination"
else
  bad "a pin file with no minisign key: something was left in the destination" "$(ls -A "$dir/out")"
fi

# A pin naming an archive with no hash beside it: there would be nothing to check the
# bytes against, so the fetch has to stop rather than trust what the host chose to send.
dir="$work/zigbin-no-hash"; rm -rf "$dir"; mkdir -p "$dir/bin" "$dir/out"
cp "$work/packaging/debian/cutefish-ghostty-vt/fetch-zig.sh" "$dir/bin/"
{
  printf 'minisign-key %s\n' "$zig_key"
  printf '%s %s/zig/good.tar.xz\n' "$(uname -m)" "$base"
} > "$dir/bin/zig"
out="$(bash "$dir/bin/fetch-zig.sh" "$dir/out" 2>&1)" && status=0 || status=$?
judge "a Zig pinned with no hash" fail 'has no hash beside it'
if [[ -z "$(ls -A "$dir/out" 2>/dev/null)" ]]; then
  ok "a Zig pinned with no hash: nothing was put in the destination"
else
  bad "a Zig pinned with no hash: something was left in the destination" "$(ls -A "$dir/out")"
fi

# ------------------------------------------------- debian/build.sh fetch_upstream
# The third download path is a function inside debian/build.sh, so it is run here as
# it is written in that file: the function is extracted and sourced, not copied into
# a look-alike. If it were renamed or removed the extraction would come out empty and
# these cases would fail rather than pass by doing nothing.
sed -n '/^fetch_upstream()/,/^}/p' "$PACKAGING/debian/build.sh" > "$work/fu-body.sh"
{
  echo 'set -Eeuo pipefail'
  cat "$work/fu-body.sh"
} > "$work/fu.sh"
if ! grep -q '^fetch_upstream() {' "$work/fu.sh"; then
  bad "fetch_upstream is not a function in debian/build.sh any more, so its cases cannot run"
fi
# The same three arguments debian/build.sh:278 passes it.
cat > "$work/run-fu.sh" <<'SH'
set -Eeuo pipefail
. "$(dirname "$0")/fu.sh"
fetch_upstream settings settings 1.0.1
SH

mkdir -p "$work/up" "$work/packaging/debian/settings"
printf 'the orig tarball\n' > "$work/up/settings_1.0.1.orig.tar.gz"
printf 'the zigdeps tarball\n' > "$work/up/settings_1.0.1.orig-zigdeps.tar.gz"
for f in "$work/up"/*.tar.gz; do
  minisign -S -q -s "$work/keys/pinned.key" -m "$f"
done
orig_sha="$(sha256sum < "$work/up/settings_1.0.1.orig.tar.gz" | cut -d' ' -f1)"
deps_sha="$(sha256sum < "$work/up/settings_1.0.1.orig-zigdeps.tar.gz" | cut -d' ' -f1)"
{
  printf 'minisign-key %s\n' "$zig_key"
  printf 'orig %s/up/settings_1.0.1.orig.tar.gz %s\n' "$base" "$orig_sha"
  printf 'zigdeps %s/up/settings_1.0.1.orig-zigdeps.tar.gz %s\n' "$base" "$deps_sha"
} > "$work/packaging/debian/settings/upstream"

# upstream_case <name> <pass|fail> <needle> <directory to fetch into>
upstream_case() {
  local name=$1 expect=$2 needle=$3 dir=$4
  mkdir -p "$dir"
  out="$(PACKAGING="$work/packaging" OUT="$dir" bash "$work/run-fu.sh" 2>&1)" && status=0 || status=$?
  judge "$name" "$expect" "$needle"
  printf '%s' "$dir" > "$work/last-upstream"
}

# left_unchecked <name>: a download that was never checked may not sit in OUT, where
# the next build step would untar it.
left_unchecked() {
  local name=$1 dir extra
  dir="$(cat "$work/last-upstream")"
  extra="$(cd "$dir" 2>/dev/null && find . -name '*.pending')"
  if [[ -n "$extra" ]]; then
    bad "$name: an unchecked download was left in the output directory" "$(printf '%s' "$extra" | tr '\n' ' ')"
  else
    ok "$name: no unchecked download was left in the output directory"
  fi
}

upstream_case "both tarballs are what the pin says" pass '' "$work/upout-good"
if [[ "$(cd "$work/upout-good" && ls *.orig.tar.gz *.orig-zigdeps.tar.gz 2>/dev/null | wc -l | tr -d ' ')" == 2 ]]; then
  ok "and both tarballs a build needs are there"
else
  bad "the accepted fetch did not put both tarballs in the output directory" \
      "$(ls -A "$work/upout-good" 2>/dev/null | tr '\n' ' ')"
fi
left_unchecked "both tarballs are what the pin says"

# The same directory again. The tarballs are not fetched a second time, but each
# signature is asked for again: a kept tarball is believed because it was signed, not
# because it was there.
before="$(requests)"
upstream_case "tarballs already there and still right" pass '' "$work/upout-good"
after="$(requests)"
if [[ $((after - before)) -eq 2 ]]; then
  ok "tarballs already there: only the two signatures were asked for, not the tarballs"
else
  bad "tarballs already there: unexpected requests to the host" "$((after - before)) requests"
fi

# A tarball swapped into the cache behind the pin, with the host no longer serving it:
# the swap is not the pinned bytes, so it has to be re-fetched, and it cannot be.
rm "$work/up/settings_1.0.1.orig.tar.gz" "$work/up/settings_1.0.1.orig.tar.gz.minisig"
printf 'a tarball someone left here\n' > "$work/upout-good/settings_1.0.1.orig.tar.gz"
upstream_case "a swapped-in tarball the host no longer has" fail 'is not there to fetch' "$work/upout-good"

# The same swap with the host serving the real tarball: the cache is re-fetched over
# rather than trusted, so what ends up in OUT is the host's file, signed by the key.
printf 'the orig tarball\n' > "$work/up/settings_1.0.1.orig.tar.gz"
minisign -S -q -s "$work/keys/pinned.key" -m "$work/up/settings_1.0.1.orig.tar.gz"
printf 'a tarball someone left here\n' > "$work/upout-good/settings_1.0.1.orig.tar.gz"
upstream_case "a swapped-in tarball the host can serve" pass '' "$work/upout-good"
if grep -q 'the orig tarball' "$work/upout-good/settings_1.0.1.orig.tar.gz" 2>/dev/null; then
  ok "and the cache holds the host's tarball afterwards, not the one swapped in"
else
  bad "the swapped-in tarball was kept" "$(cat "$work/upout-good/settings_1.0.1.orig.tar.gz" 2>/dev/null)"
fi

# Back to a clean cache, with the host serving bytes the pin does not describe.
printf 'the orig tarball\n' > "$work/up/settings_1.0.1.orig.tar.gz"
minisign -S -q -s "$work/keys/pinned.key" -m "$work/up/settings_1.0.1.orig.tar.gz"
printf 'bytes nobody published\n' > "$work/up/settings_1.0.1.orig.tar.gz"
minisign -S -q -s "$work/keys/pinned.key" -m "$work/up/settings_1.0.1.orig.tar.gz"
upstream_case "a tarball that is not the pinned hash" fail 'is not the file' "$work/upout-tampered"
if [[ ! -e "$work/upout-tampered/settings_1.0.1.orig.tar.gz" ]]; then
  ok "a tarball that is not the pinned hash: the failed file was not moved into place"
else
  bad "a tarball that is not the pinned hash: the unchecked file is in the output directory"
fi

printf 'the orig tarball\n' > "$work/up/settings_1.0.1.orig.tar.gz"
minisign -S -q -s "$work/keys/pinned.key" -m "$work/up/settings_1.0.1.orig.tar.gz"

# A tarball whose download stops partway: the partial file must not sit in OUT under
# the name unpack_upstream would untar, nor even as the .pending file it was fetched to.
printf 'settings_1.0.1.orig.tar.gz' > "$work/truncate"
upstream_case "a tarball whose download stops partway" fail 'is not there to fetch' "$work/upout-truncated"
rm -f "$work/truncate"
left_unchecked "a tarball whose download stops partway"
if [[ ! -e "$work/upout-truncated/settings_1.0.1.orig.tar.gz" ]]; then
  ok "a tarball whose download stopped partway: its final name was never written"
else
  bad "a tarball whose download stopped partway: the partial file is in the output directory"
fi

# The exact pinned bytes, signed by a key nobody pinned.
cp "$work/up/settings_1.0.1.orig-zigdeps.tar.gz" "$work/up/wrong.tar.gz"
minisign -S -q -s "$work/keys/other.key" -m "$work/up/wrong.tar.gz"
{
  printf 'minisign-key %s\n' "$zig_key"
  printf 'orig %s/up/wrong.tar.gz %s\n' "$base" "$(sha256sum < "$work/up/wrong.tar.gz" | cut -d' ' -f1)"
} > "$work/packaging/debian/settings/upstream"
upstream_case "a tarball signed by another key" fail 'is not signed by the key' "$work/upout-othersig"
# The signature is what a kept tarball is believed for, so a second run over the same
# directory has to refuse it again instead of finding the file already fetched.
upstream_case "a tarball signed by another key, run again" fail 'is not signed by the key' "$work/upout-othersig"

# No signature on the host at all: an unsigned tarball is not a verified one.
rm "$work/up/wrong.tar.gz.minisig"
upstream_case "a tarball whose signature is not on the host" fail 'is unsigned' "$work/upout-nosig"

# A pin file with no key, and one that is not there.
{
  printf 'orig %s/up/settings_1.0.1.orig.tar.gz %s\n' "$base" "$orig_sha"
  printf 'zigdeps %s/up/settings_1.0.1.orig-zigdeps.tar.gz %s\n' "$base" "$deps_sha"
} > "$work/packaging/debian/settings/upstream"
upstream_case "a pin file with no minisign key" fail 'pins no minisign key' "$work/upout-nokey"
rm "$work/packaging/debian/settings/upstream"
upstream_case "no pin file at all" fail 'is not there to read the tarballs from' "$work/upout-nopin"

# ------------------------------------------------------------ what the document holds
# The document is the thing a reviewer reads, so it is checked against the files
# rather than believed: every pinned URL, and every script that writes a downloaded
# file, has to be named in it.
if [[ ! -r "$DOC" ]]; then
  bad "debian/vendored-sources.md is not there to read"
else
  missing=
  while read -r url; do
    grep -qF -- "$url" "$DOC" || missing="$missing $url"
  done < <(awk '!/^#/ && $1 != "minisign-key" && NF >= 3 { print $2 }' "$PACKAGING"/debian/cutefish-ghostty-vt/zig "$PACKAGING"/debian/*/upstream)
  if [[ -n "$missing" ]]; then
    bad "a pinned download is not written down in debian/vendored-sources.md" "$missing"
  else
    ok "every pinned URL is written down in debian/vendored-sources.md"
  fi

  unnamed=
  while read -r script; do
    grep -qF -- "$script" "$DOC" || unnamed="$unnamed $script"
  done < <(grep -rlE 'curl [^|;]*-o ' --include='*.sh' "$PACKAGING" | sed -e "s|^$PACKAGING/||")
  if [[ -n "$unnamed" ]]; then
    bad "a script that downloads a file is not named in debian/vendored-sources.md" "$unnamed"
  else
    ok "every script that downloads a file is named in debian/vendored-sources.md"
  fi

  # The keys are the trust anchors, so they belong in the document too.
  unkeyed=
  while read -r key; do
    grep -qF -- "$key" "$DOC" || unkeyed="$unkeyed ${key:0:12}..."
  done < <(awk '$1 == "minisign-key" { print $2 }' "$PACKAGING"/debian/cutefish-ghostty-vt/zig "$PACKAGING"/debian/*/upstream)
  if [[ -n "$unkeyed" ]]; then
    bad "a pinned minisign key is not written down" "$unkeyed"
  else
    ok "every pinned minisign key is written down, with where it was read from"
  fi
fi

printf '\n%d accepted, %d refused wrongly\n' "$pass" "$fail"
if (( fail > 0 )); then exit 1; fi
