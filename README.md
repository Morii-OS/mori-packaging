# Mori packaging

Distribution packaging for the Mori desktop: the Debian source layout, the Mori APT
repository workflow and the Debian 13 live ISO. The project repositories carry no
packaging of their own; it all lives here.

This repository is Mori's copy of
[`cutefishos/packaging`](https://github.com/cutefishos/packaging), and the
`cutefish-*` names inside it — source package names, `debian/` directory names, the
`versions` keys — are kept deliberately: they are the identifiers other software,
existing upgrade paths and the upstream archive all refer to.

**What a person installs and boots is not yet named Mori on this branch.** The metapackage
ships `debian/cutefish-desktop/debian/os-release` with `ID=cutefish` and
`PRETTY_NAME="Cutefish @VERSION@"`, the boot theme builds as the source package
`cutefish-plymouth-theme`, and `iso/build.sh` names its image
`cutefish-debian-13-<arch>.iso` unless a name is passed. Renaming those is open work, not
merged work: [pull request #1](https://github.com/Morii-OS/mori-packaging/pull/1) for
`os-release`, [#3](https://github.com/Morii-OS/mori-packaging/pull/3) for the boot splash,
[#5](https://github.com/Morii-OS/mori-packaging/pull/5) for the ISO and its archive.
Upstream URLs that appear inside `debian/copyright` files are attribution and stay there.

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

Mori publishes no APT repository, and CI cannot: the bucket variables are empty
and the publish steps refuse to run without them. What CI does on a push or the
nightly schedule is build from `Morii-OS/*` sources and leave the result as an
artifact, so installing Mori today means taking the `.deb` files out of a run's
artifacts and installing those.

Upstream's archive is Cutefish's own, with Cutefish's key and Cutefish's
packages, and **on this branch the repository still points at it**:

- `debian/cutefish-desktop/debian/cutefish-reef.sources` is still installed into
  `/etc/apt/sources.list.d` with its keyring, so every system that installs the
  metapackage keeps pulling from `download.cutefish.org` even when the packages
  came from here. Being conffiles, a rebuild neither overwrites an edit nor
  fixes the URL.
- `iso/config/archives/cutefish.list` names
  `https://download.cutefish.org/debian trixie-nightly main`, and `iso/build.sh`
  runs `lb build` against that directory.
- `web/publish.sh` and `web/index.sh` are written against `download.cutefish.org`,
  and the publish step of `.github/workflows/iso.yml` is given `BUCKET: cutefish-deb`.
- `debian/fetch-published.sh` shows upstream's URL in its own usage comment.

No `MORI_APT_LINE`, `MORI_APT_KEY`, `MORI_DOWNLOAD_BASE`, `MORI_FINGERPRINT` or
`MORI_KEY_URL` is read by anything on this branch outside this file; those names exist on
the open branches listed above. The publish steps are inert today only because no bucket
is configured — run 51866054522 logged `R2 is not configured; skipping.` on both
architectures, so nothing has been written anywhere. That is the point an owner has to
settle before Phase 4: with an R2 secret in place, this workflow would push Mori's nightly
ISOs into a bucket named after the upstream project.

Once a Mori archive does exist, a run should take unchanged packages from the last publish
instead of rebuilding them: only what changed, plus everything built against it. On `main`
that reuse is driven by `PUBLISHED`, whose default is upstream's archive, so a run that asks
to reuse packages with no Mori archive configured compares against Cutefish's, not Mori's.

## ISO

On this branch `iso/build.sh` runs live-build against `iso/config/archives/` —
which today names upstream's archive — and produces `cutefish-debian-13-<arch>.iso`.
`.github/workflows/iso.yml` builds an image as a run artifact and reaches for a bucket only
when `R2_ACCOUNT_ID` is set; Mori has published no ISO. Making the build take a Mori archive
instead — `MORI_APT_LINE` rendered into `iso/config/archives/mori.list.chroot` from
`mori.list.chroot.in`, a job that reports **skipped** rather than green when no archive is
configured, and a `mori-debian-13-*` image name — is
[pull request #5](https://github.com/Morii-OS/mori-packaging/pull/5). To build locally for
the machine's architecture, as root, on that branch:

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
push, and leaves the result as an artifact. The ISO job is gated on a configured archive and
reports **skipped** rather than green when there is none. Nothing is published: there is no Mori
APT repository, no Mori download host, no signing key of Mori's own and no Mori ISO to install.
The `.deb` files from a run's artifacts are the only way to install Mori's build today.

**Contributing.** [How to send a change](https://github.com/Morii-OS/.github/blob/main/CONTRIBUTING.md) -
[build guide](https://github.com/Morii-OS/mori-os/blob/main/docs/building.md) -
[where to ask](https://github.com/Morii-OS/.github/blob/main/SUPPORT.md)
