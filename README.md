# packaging

Distribution packaging for the Cutefish desktop. The project repositories carry
no packaging of their own; it all lives here.

- `versions` lists each project's upstream version.
- `debian/<project>/debian/` is the `debian/` directory of that project's
  Debian source package.
- `arch/` will hold the Arch Linux PKGBUILDs.
- `iso/` is the live-build configuration of the Debian 13 live ISO.

## Debian

Check out the projects next to this repository, under their repository names:

```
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
artifact. Publishing takes a `workflow_dispatch` with `publish: true`, and the
download URL quoted below is Cutefish's, not Mori's:

```
sudo curl -fsSLo /etc/apt/keyrings/cutefish.asc https://download.cutefish.org/debian/cutefish.asc
echo "deb [signed-by=/etc/apt/keyrings/cutefish.asc] https://download.cutefish.org/debian trixie-nightly main" \
  | sudo tee /etc/apt/sources.list.d/cutefish.list
sudo apt update
sudo apt install cutefish-desktop
```

Installing the metapackage is itself what adds an archive: `cutefish-desktop`
ships `debian/cutefish-reef.sources` as `/etc/apt/sources.list.d/cutefish-reef.sources`
plus its keyring, so a system that installs it keeps pulling from
`download.cutefish.org` even when the packages came from here. That file is a
conffile, so a rebuild does not overwrite an edit — nor does it fix the URL. A
Mori archive needs its own host, key and `.sources`, and until it has them this
repository should say so rather than quietly republish upstream's.

Once a Mori archive does exist, a run takes unchanged packages from the last
publish instead of rebuilding them: only what changed, plus everything built
against it. A change to `versions` or `debian/build.sh` rebuilds the lot.
`PUBLISHED` is the archive's URL, and a run that asks to reuse packages with no
archive configured fails rather than falling back to upstream's.

## ISO

The ISO installs `cutefish-desktop` from download.cutefish.org, and Mori has
published no ISO — `iso.yml` builds one as an artifact and only writes it to a
bucket on a `publish: true` dispatch with `BUCKET` set. To build it locally for
the machine's architecture, as root:

```shell
iso/build.sh
```

The live session needs atomic KMS, which the compositor requires. Nouveau
exposes it only when booted with `nouveau.atomic=1`; the ISO adds it to the
kernel command line and installs `/etc/modprobe.d/cutefish-nouveau-atomic.conf`,
so installed systems keep it.

## Releasing a version

Change the project's line in `versions` and add a matching entry to its
`debian/changelog` with `dch`.

cutefish-release, built with the cutefish-desktop metapackage, names the
system Cutefish in `/usr/lib/os-release` and takes its version from
cutefish-desktop's, so releasing the desktop releases the system. It keeps
Debian's `VERSION_CODENAME`, which changes only when the Debian base moves to
its next release.

## License

Each package's licence is in its `debian/copyright`.
