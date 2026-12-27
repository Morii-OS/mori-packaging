# Vendored sources in this repository

Three scripts in this repository put bytes from a machine that is not ours onto
disk, where a build, a publish or an ISO can find them. This file says, for each
of them, where the bytes come from, how they are named and pinned, what is
checked before they are kept, and what the check does *not* establish.

`tests/vendored-sources.sh` runs each script against fixtures on 127.0.0.1 and
refuses a case this file claims is refused; it also fails if a pinned URL, a
pinned minisign key or a downloading script is missing from this file, so the
description cannot drift away from the code unnoticed.

```
debian/cutefish-ghostty-vt/fetch-zig.sh   the Zig toolchain
debian/build.sh                           the libghostty-vt release tarballs
debian/fetch-published.sh                 packages already published in the suite
```

Nothing here fetches Skia or PDFium. Those are fetched in the sibling
repositories — `scripts/fetch-skia.sh` and `scripts/gn-checksums.txt` in
mori-toolkit, `scripts/fetch-pdfium.sh` and `scripts/pdfium-checksums.txt` in
mori-framework — and are described in those repositories.

---

## 1. Zig — `debian/cutefish-ghostty-vt/fetch-zig.sh`

Zig is not packaged in Debian, and `libghostty-vt` is written in it, so the
package build has no choice but to download it.

| | |
|---|---|
| Pinned in | `debian/cutefish-ghostty-vt/zig` |
| Host | `ziglang.org` |
| Revision | release `0.17.1`, in the path of every URL |
| Files | `https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz`<br>`https://ziglang.org/download/0.17.1/zig-aarch64-linux-0.17.1.tar.xz` |
| Signature | the same URL plus `.minisig` |
| Key | `RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U` |
| Hashes | x86_64 `3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a`<br>aarch64 `a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795` |
| Lands in | the directory given on the command line (`build.yml:230` passes `/opt`): the extracted `zig-<machine>-linux-0.17.1/` tree; the archive and its `.minisig` are removed once both checks pass |

What is checked, in order: a readable pin file (`Error: <pins> is not there to read
the Zig pins from`), a pinned key (`Error: <pins> pins no minisign key, so nothing can
be signed by it`) and a line for `uname -m` with a hash beside it
(`Error: no Zig pinned for <machine>`, `Error: the Zig pinned for <machine> has no hash
beside it`) — each of these stops the script before it asks the host for anything. Then
the archive's SHA-256 against the pinned hash, and then the minisign signature of the
same file against the pinned key (`minisign -Vq -P`, which reads `<archive>.minisig`,
fetched just before; `curl -f` fails if the host has none). `set -Eeuo pipefail` is
enough to stop the script if either check fails, and the extract step is what follows
them, so a toolchain that failed a check is never put on `PATH`.

Where the pin came from, measured from ziglang.org on 2026-12-27:

* `https://ziglang.org/download/` answers 200, names 0.17.1, and prints exactly
  the key `RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U` as the key
  Zig signs its releases with.
* `.minisig` files exist next to both archives (HTTP 200), and each one names
  key id `863aad8d55e700d9` — the key id the pinned public key carries
  (bytes 2..9 of the decoded key). So the pinned key is the key that produced
  the published signatures, not merely a key that someone wrote down.
* **The page publishes no SHA-256 hashes at all** — no 64-hex-digit string
  appears anywhere in it. The pinned hashes above are therefore *our own
  measurements* of the 0.17.1 releases, taken from ziglang.org, not upstream
  checksums. They catch corruption and a later change to a file that used to be
  ours; on their own they do not prove the bytes were ever what Zig intended.
  The minisign signature is the part that claims upstream authorship.

## 2. libghostty-vt — `debian/build.sh`'s `fetch_upstream`

| | |
|---|---|
| Pinned in | `debian/cutefish-ghostty-vt/upstream` |
| Host | `release.files.ghostty.org` |
| Revision | release `1.0.1`, in the path of every URL |
| Files | `https://release.files.ghostty.org/libghostty-vt/1.0.1/libghostty-vt-1.0.1.tar.gz`<br>`https://release.files.ghostty.org/libghostty-vt/1.0.1/libghostty-vt-1.0.1-deps.tar.gz` |
| Signature | the same URL plus `.minisig` |
| Key | `RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV` |
| Hashes | orig `333dfce97641ef9b536bb9e08907ad86abaaada50e8f7417b70d9284adef37aa`<br>zigdeps `91a4e10960a52bf5bf4b15aa2a2cddaff8a89d6cd903d3055bda4fd17de3356d` |
| Lands in | `$OUT` as Debian expects an orig tarball: `cutefish-ghostty-vt_<ver>.orig.tar.gz` and `cutefish-ghostty-vt_<ver>.orig-zigdeps.tar.gz` |

For each pinned line: if the file is already in `$OUT` and hashes right, it is not
downloaded again — but `<url>.minisig` is fetched and verified in that case too, so a
tarball is kept because it was signed by the pinned key, not because it was there. If
it does not hash right it is fetched to `<name>.pending`, `sha256sum --check --quiet`
must pass, and only then is it moved into its final name; a failed check removes the
`.pending` file and stops with `Error: <name> of <source> <version> is not the file
<pin file> describes`. `minisign -Vq -P <key> -m <file> -x <sidecar>` must then pass,
or the build stops with `Error: <file> is not signed by the key <pin file> names` — a
missing or unreadable sidecar fails there, and `curl -f` fails before it if the host
has none. `command -v minisign`, a readable pin file and a pinned key are checked up
front (`Error: <project> needs minisign to check its tarballs`, `Error: <pin file> is
not there to read the tarballs from`, `Error: <pin file> pins no minisign key, so
nothing can be signed by it`), so an environment that cannot verify stops instead of
skipping the verification.

All of that is what `tests/vendored-sources.sh` exercises: it extracts this function
from `debian/build.sh` and runs it against a fixture host, so a check removed from the
file makes a case fail rather than pass quietly.

Measured from release.files.ghostty.org on 2026-12-27: both `.minisig` files
answer 200 and both name key id `25023242db7d78f5`, which is the key id of the
pinned public key. The key itself is recorded in `PACKAGING-LIBGHOSTTY.md`
inside the orig tarball. As with Zig, the SHA-256 values pinned here were
measured by us when the pin was written; the signature is the claim of upstream
authorship.

## 3. Already-published packages — `debian/fetch-published.sh`

Used by the CI publish job (`build.yml:397`) to pull a project's sources and
`*.deb` files for every architecture out of a published suite into a pool
matching the suite's layout, so that `debian/publish.sh --add` can add them back
to a local copy of the repository.

| | |
|---|---|
| Host | given on the command line. The CI publish job passes `$PUBLISHED` = `https://download.cutefish.org/debian` (`build.yml:30`) — the upstream Cutefish host, which we do not control |
| Revision | the suite named on the command line (e.g. `trixie-nightly`) |
| Integrity | the SHA-256 in the suite's own `dists/<suite>/main/source/Sources.xz` and `dists/<suite>/main/binary-<arch>/Packages.xz` |
| Lands in | the directory given on the command line, at the pool path the index names |

Each file is downloaded to `<name>.pending`, hashed, and only `mv`-ed into its
pool path once the hash matches what the index said. A mismatch removes the
`.pending` file and stops with `Error: <path> is not the file the <suite> index
describes`, so a bad download is never left in the pool where the next publish
would find it and copy it forward — that was the defect this changed. An index
that lists no `.deb` for the requested source stops with `Error: <suite> holds
no binary package of <source>`, and a `Release` line without `Architectures:`
stops with `Error: <suite> names no architectures`.

**What this does not establish.** The SHA-256 values come from the same unsigned
index files as the file list itself, and the script authenticates nothing about
the suite: it trusts the TLS connection to the host it was given. Downloading a
package with `fetch-published.sh` therefore proves the file is the file that
host's index described, not that the index was published by Mori or by Cutefish.
Since CI points it at `download.cutefish.org`, a response that controlled that
TLS session could replace both a package and the hash that describes it, and the
subsequent publish would carry the pair forward. `InRelease`/`Release.gpg`
verification — apt's own `apt-get download` against a trusted key, or
`reprepro check` on a locally verified copy — is the way to close that gap, and is
not done here. That is a known, remaining risk for the owner to decide on;
`publish.sh` signs what we publish, and the fetch side does not yet verify a
signature.

---

## Other bytes that reach a build in this repository

* **GitHub Actions.** The workflows pull `actions/checkout@v7`,
  `actions/cache@v6`, `actions/upload-artifact@v7`, `actions/download-artifact@v8`
  and `actions/attest-build-provenance@v4` — code from another organisation that
  runs with the workflow's permissions. They are pinned to a major-version tag,
  not to a commit, and nothing in this repository verifies them; this is a
  deliberate accepted risk for now, listed because it belongs to the same class.
* **Source clones.** `build.yml:182` fetches each project from
  `https://github.com/cutefishos/<project>.git` at a commit recorded at the
  start of the run (`build.yml:62`, `git ls-remote … HEAD`), and
  `build.yml:303` does the same for cutefish-webkit. Those are git-over-TLS
  clones of a named revision, not downloads whose integrity rests on a pinned
  hash.
* **apt.** Base images and build dependencies come from Debian mirrors through
  apt, which verifies Release files against keys in `/etc/apt/trusted.gpg.d`.
  That path is not modified here.
* `web/publish.sh` reads `LATEST-<arch>` and then a `HEAD` of the named ISO from
  `BASE=https://download.cutefish.org/iso/nightly` (lines 9, 15, 16) to build the
  download page — our own bucket, metadata only, no file contents are fetched and
  nothing it reads is executed. `web/index.sh` only writes HTML. Neither brings
  third-party code into a build.

## How to add a download

1. Pin it in a file next to the script, with the host, the release or commit,
   the URL, the SHA-256 and — if the upstream publishes signatures — the key.
2. Fetch to a temporary name, check, and only then move it into place.
3. Fail closed: a missing pin, a missing sidecar or a failed check stops the
   script with a sentence naming the file, not with a warning.
4. Say so in this file, including where the pin and the key came from, and what
   the check does not prove.
5. Add a case to `tests/vendored-sources.sh` for the refusal and one for the
   accepted path.
