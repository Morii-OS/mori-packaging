# Mori packaging

Distribution packaging for the Mori desktop: the Debian source layout, the Mori APT
repository workflow and the Debian 13 live ISO. The project repositories carry no
packaging of their own; it all lives here.

This repository is Mori's copy of
[`cutefishos/packaging`](https://github.com/cutefishos/packaging), and the
`cutefish-*` names inside it — source package names, `debian/` directory names, the
`versions` keys — are kept deliberately: they are the identifiers other software,
existing upgrade paths and the upstream archive all refer to. What a person installs
and boots is Mori — `mori-plymouth-theme`, `ID=mori`, `mori-debian-13-*` artifacts.
No Mori build installs from or publishes to a host Mori does not run:
`iso/build.sh` refuses a missing `MORI_APT_LINE` and refuses an upstream signing key,
and `web/publish.sh` refuses to run without `MORI_DOWNLOAD_BASE`. Upstream URLs that
appear inside `debian/copyright` files are attribution and stay there.

- `versions` lists each project's upstream version.
- `debian/<project>/debian/` is the `debian/` directory of that project's
  Debian source package.
- `arch/` will hold the Arch Linux PKGBUILDs.
- `iso/` is the live-build configuration of the Debian 13 live ISO.

## Debian

Check out the projects next to this repository, under their repository names:

```text
cutefish-framework/
cutefish-core/
...
packaging/
```

Under Morii-OS the checkouts are named `mori-*` instead, which is not the name
in `versions`. `project-map` at the top of this repository pairs the two, and
`build.sh` reads it, so no symlink or copy step is needed:

```shell
debian/build.sh --map      # every project, the checkout it resolves to, its commit
```

A project with no line in `project-map` is looked up under its own name, so an
unrenamed upstream workspace works without the file. A project whose
`debian/<project>/MISSING.md` exists has no Mori sources at all; `build.sh`
leaves it out of every build and prints why rather than failing, and naming it
explicitly is an error. `debian/project-source.sh <project>` answers the same
question for CI: repository URL and directory, or exit 3 for a documented gap.

Install the build tools, then build:

```shell
sudo apt install devscripts equivs --no-install-recommends
debian/build.sh --install               # every package, in dependency order
debian/build.sh cutefish-core settings  # just these
```

On a machine that already runs this desktop, read the transaction first:
`apt-get -s install <packages> | grep '^Remv'` should print nothing, because a
development package satisfied by a different runtime library will replace the
one the running system uses.

`--install` is the option for a throwaway container: it installs each package
into the machine's own dpkg database as it goes, which is how the next package
finds it. Without it, the build dependencies must already be there and nothing
is installed — so build without it on a machine you use, and inspect what came
out of `out/debian/` instead.

Packages are built in the order of the Build-Depends and Depends in their
control files, and each is built from its checkout's committed HEAD, as a
`3.0 (quilt)` source package with a `.orig.tar.xz` exported by `git archive`.
A `debian/<project>/vendor` file names untracked trees of the checkout that go
into that tarball as well, such as the Skia sources cutefish-toolkit's
`scripts/fetch-skia.sh` fetches; a line starting with `!` leaves a path out.
Source and binary packages land in `out/debian/`. With `--snapshot`, each
package is versioned after its checkout's commit, such as
`1.0~git20261020120000.1a2b3c4-1`. The `~` puts snapshots before the release
in `versions`, so it should name the next release, not the last one.

cutefish-ghostty-vt, libghostty-vt as a static library that only
cutefish-terminal's build uses, has no checkout: it is built from the release
tarballs that `debian/cutefish-ghostty-vt/upstream` pins by SHA-256, their
signatures checked with minisign. Its names and paths are its own, so a
distribution's libghostty-vt can be installed beside it. The build needs
`curl`, `minisign` and Zig 0.17 on `PATH`; `debian/cutefish-ghostty-vt/fetch-zig.sh`
downloads the pinned Zig and checks it.

`debian/publish.sh trixie-nightly repo/` lays those packages out as the
`trixie-nightly` suite of an APT repository under `repo/`; `--sign` signs it
with the default GnuPG key.

## APT repository

Mori operates one, and it is live: `Morii-OS/mori-os` branch `archive`, served at
`https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian`, suite `trixie-nightly`,
amd64 only, signed by subkey `4C3F3EC1E23C384F` of primary
`7B5704606FCE451848A2787197CAE3EB68F8D844`. `debian/publish-archive.sh` is the only write path
— one orphan commit, force-replaced per publish — and `debian/ci/archive-live-check.sh` proves
the served bytes the way a client consumes them: `gpg` against the shipped keyring, every
`Packages` hash, every `.deb`, a real `apt-get update` and a real `mori-update check`. Why this
host rather than an object store, and what it costs, is in [docs/ARCHIVE-HOSTING.md](docs/ARCHIVE-HOSTING.md).

A client gets the URI and the key from `mori-archive-keyring`, which ships
`/etc/apt/sources.list.d/mori-os.sources` as a conffile; that package is itself in the archive,
so the first install of it still comes from a `.deb` file, and every change after that is an
update. CI artifacts remain what a publish is rebuilt from, not the only way to install.

Upstream's archive is Cutefish's own, with Cutefish's key and Cutefish's
packages, and nothing in this repository points at it any more:

- `cutefish-desktop` used to ship `cutefish-reef.sources` and its keyring as
  conffiles under `/etc/apt/sources.list.d`, so every system that installed the
  metapackage kept pulling from `download.cutefish.org` even when the packages
  came from here. Being conffiles, a rebuild neither overwrote an edit nor
  fixed the URL. They are gone; a Mori archive needs its own host, key and
  `.sources`, and until it has them the metapackage adds none.
- `iso/build.sh` renders its archive list from `MORI_APT_LINE`, refuses a line
  naming upstream's host, and fails when the variable is unset. The image itself
  no longer carries upstream's archive either: `iso/config/archives` held a
  `cutefish.list` and its key without a `.chroot` suffix, so a built image shipped
  `download.cutefish.org` as a source on every installed system and seven desktop
  packages - `cutefish-settings` among them - were installed from there at versions
  Mori's archive does not carry. Both files are gone, and
  `iso/config/hooks/normal/0140-mori-archive.hook.chroot` now refuses any apt source
  in the image that is not Debian's or Mori's, and any key in
  `/etc/apt/trusted.gpg.d` that is not a Debian archive key. Mori's own build key -
  `mori.key.chroot.asc`, which `iso/build.sh` puts there so the bootstrap can read a
  `signed-by=` archive before the keyring package exists - is left to live-build, which
  owns its removal and fails a build if the file is gone early. Whether anything reached
  the medium is answered by `iso/check-image-apt.sh`, which reads the finished image:
  the chroot tree is not the artifact, because live-build reinstalls its own archives
  entry after the root filesystem image has been made.
- `web/publish.sh` needs `MORI_DOWNLOAD_BASE` for the same reason, and
  `web/index.sh` prints that Mori publishes no repository unless
  `MORI_APT_LINE`, `MORI_FINGERPRINT` and `MORI_KEY_URL` are all set.
- `debian/fetch-published.sh` takes its URL as an argument and has no default,
  which is how a Mori archive gets compared against upstream's.

Now that a Mori archive exists, a run takes unchanged packages from the last
publish instead of rebuilding them: only what changed, plus everything built
against it. A change to `versions` or `debian/build.sh` rebuilds the lot.
`PUBLISHED` is the archive's URL and `ARCHIVE_REMOTE`/`ARCHIVE_BRANCH`/`ARCHIVE_PREFIX`
name where it is written, and a run that asks to reuse packages with no
archive configured fails rather than falling back to upstream's.
The reuse half is inert for now: what a run compares against is
`dists/<suite>/main/source/Sources.xz`, and the live index lists one source
package, `mori-update`, because the other 32 packages went in as `.deb` files
alone. A project is reused only when its source is named there, so every nightly
still builds every project. That is a slower CI rather than a wrong one, and
[docs/ARCHIVE-HOSTING.md](docs/ARCHIVE-HOSTING.md) §4 records what publishing the
`.dsc` files would cost.

## ISO

The ISO installs `cutefish-desktop` from the archive named by `MORI_APT_LINE`,
rendered into `iso/config/archives/mori.list.chroot` from
`mori.list.chroot.in`. `iso.yml` reads that value from the repository variable
of the same name and gates the build job on it, so a run with no configured
archive reports the build as **skipped**, never green; Mori has published no
ISO. A run builds an image as an artifact and only writes it to a bucket on a
`publish: true` dispatch with `BUCKET` set. To build locally for the machine's
architecture, as root:

```shell
MORI_APT_LINE='deb [signed-by=/usr/share/keyrings/mori.asc] https://downloads.example/debian trixie main' \
MORI_APT_KEY=https://downloads.example/mori.asc iso/build.sh
```

`downloads.example` is a placeholder host, not an address to try: `.example` is a
reserved top-level domain, which is how this file says "fill in your own archive"
without pointing anyone at a repository that is not Mori's. Replace both values with
the archive you actually build against.

The live session needs atomic KMS, which the compositor requires. Nouveau
exposes it only when booted with `nouveau.atomic=1`; the ISO adds it to the
kernel command line and installs `/etc/modprobe.d/cutefish-nouveau-atomic.conf`,
so installed systems keep it.

## Releasing a version

Change the project's line in `versions` and add a matching entry to its
`debian/changelog` with `dch`.

cutefish-release, built with the cutefish-desktop metapackage, names the system
Mori OS in `/usr/lib/os-release` — `ID=mori`, Mori's home, support and issue
URLs — and takes its version from cutefish-desktop's, so releasing the desktop
releases the system. It keeps Debian's `VERSION_CODENAME` and its
`ID_LIKE=debian`, which change only when the Debian base moves to its next
release. `mori-settings` reads `ID` to decide whether its About page has to say
which system it is running on, so that file is what makes the desktop report
Mori rather than leaving a Debian or Cutefish name on screen.

Two more files are part of a release rather than of a build, because both are
read from outside the package that carries them. `debian/release-info` is the
identity `debian/publish.sh` stamps into the signed index — `version`, `name`,
`channel`, `notes`, `date`, and the `feature` / `improvement` / `fix` lines the
Software Update page shows — so a release published without editing it ships
last release's words. `debian/ci/check-versions.sh` is what stops that being a
silent act: it compares the file against `versions` and against the changelog and
fails the run on a mismatch.

A candidate is a release in this pipeline, not a build of one, and it is spelled
two ways: Debian version `1.4.0~rc1`, tag `morios-1.4.0-rc1`. The tilde is
Debian's own marker for "sorts below", which is what makes the final `1.4.0`
supersede the candidate with no intervention — nothing is removed from the
archive, the newer version simply wins. The tag cannot carry the tilde, because
`git check-ref-format` refuses `~` in a refname, so `check-versions.sh` derives
one from the other (`expected_tag="morios-${info_version//\~/-}"`) and requires
them to agree. Paste the tag instead and the two drift apart, which is how a
candidate ends up pointing at a release page that does not exist.

`channel` is what a candidate is allowed to sit in, and the suite is checked
against it. The channels Mori publishes are `nightly`/`trixie-nightly` and
`stable`/`trixie-stable`; `prerelease`/`trixie-prerelease` is named in the code but is
not published, because adding a suite means changing `mori-archive-keyring`
sources, which is the one file every installed system already has. A `~rc`
version on `nightly` is therefore the shipped route for a candidate, and the
refusals are there for the cases that are wrong: `publish.sh` refuses a
pre-release on `stable` and a plain version on `prerelease`, and `mori-update`
repeats the same check at download time, so an index whose identity contradicts
the archive it was read from is dropped before a desktop can offer it.

Whether a candidate is *ready* is a different question from whether it is
publishable, and this pipeline answers only the first. A candidate whose
hardware acceptance has not happened is published as a GitHub prerelease and
described as a candidate wherever it is named; it is not called complete.

## License

Each package's licence is in its `debian/copyright` — 26 of those files, one per
project, written from the upstream trees rather than summarised, including the
third-party notices for Skia, PDFium and the OFL test fonts.

What that does not cover is this repository: the build scripts, the ISO
configuration, the web tooling and the workflow files are Mori's own work and carry
no licence of their own, because no `LICENSE` file exists here. Choosing one is the
owner's decision and not a mechanical part of this migration, so the gap is written
down instead of guessed at.

## Status and contributing

**Status.** Mori CI builds every package from `Morii-OS/*` sources on the nightly schedule and on
push, and leaves the result as an artifact. A signed Mori APT repository exists and is live —
URI, key and checks in [docs/ARCHIVE-HOSTING.md](docs/ARCHIVE-HOSTING.md) — and
`mori-archive-keyring` ships the source file that points at it, so an installed system updates
from Mori rather than from an extracted artifact. The ISO job is gated on a configured archive and
reports **skipped** rather than green when there is none. Mori has published no ISO release yet,
and the signing key is a working key rather than a finished custody arrangement
([docs/APT-KEY-CUSTODY.md](docs/APT-KEY-CUSTODY.md) §7).

**Contributing.** [How to send a change](https://github.com/Morii-OS/.github/blob/main/CONTRIBUTING.md) -
[build guide](https://github.com/Morii-OS/mori-os/blob/main/docs/building.md) -
[where to ask](https://github.com/Morii-OS/.github/blob/main/SUPPORT.md)
