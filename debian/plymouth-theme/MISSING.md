# plymouth-theme has no Mori repository, deliberately

`versions` lists `plymouth-theme` and this directory packages it, but the Mori
organisation has no matching checkout, so `build.sh` cannot build it. This is the
one entry in the whole set that the name resolution in `../../project-map` cannot
fix, because there is nothing to point it at.

Nothing needs to be done to build around it. `build.sh` treats the presence of
this file as the signal to leave the project out of every build, host and CI
alike, and prints the reason:

```console
$ debian/build.sh
Build order: cutefish-toolkit cutefish-framework ...
Skipped, no Mori sources: plymouth-theme
  see debian/plymouth-theme/MISSING.md
```

`debian/build.sh --map` lists it as `gap`, and naming it on the command line is an
error rather than a silent omission. CI asks the same question through
`debian/project-source.sh`, which exits 3 for this project, so the `Changes` job
reports `skip plymouth-theme: ... has no Mori repository` and neither builds it nor
counts it as a package to take from a previous publish. Fetching
`cutefishos/plymouth-theme` in its place is not an option the tooling offers: that
would put upstream code in a Mori archive under a Mori version number.

## What it costs

`cutefish-desktop` — the metapackage an ISO installs — names
`cutefish-plymouth-theme` in its `Depends`, in
`debian/cutefish-desktop/debian/control`. So an archive of Mori-built packages
cannot satisfy `apt-get install cutefish-desktop` while this gap is open, and a
Mori boot falls back to whatever Plymouth theme Debian ships. The CI `Install` job
leaves `cutefish-desktop` out of the list it installs, with a comment pointing
here. The dependency itself is left in place: dropping it means bumping
`cutefish-desktop` in `versions`, which changes what every consumer of the archive
sees, and a Mori boot splash is what the product wants in the end anyway.

## Why it was not migrated with the others

Phase 1 migrated 27 repositories and left four upstream projects unmapped:
`plymouth-theme`, `looks`, `.github` and `cutefishos.github.io`. `plymouth-theme`
is the only one that a package build needs, so it is the only one that shows up
as a build failure.

## The licensing problem is the blocker, not the work

`cutefishos/plymouth-theme` was inspected on 2026-12-25: 31 files, 37 KB, default
branch `main`, and **GitHub reports no license**. Its `README.md` ends with the
sentence "This project has been licensed by GPLv3", but the repository contains no
`LICENSE`, no `COPYING`, and no per-file SPDX header — the claim is not backed by
any license text. Its README also embeds `screenshots/plymouth.png` and
`screenshots/grub.png`, and neither file exists in the tree.

The content is not code that can be re-implemented cleanly. It is artwork:
`cutefish-logo/logo.png`, the bullet and entry pixmaps, the `.plymouth` theme
descriptors and a `cutefish-logo.script` Plymouth script, plus sixteen GRUB menu
pixmaps. Copying unlicensed artwork into a Mori repository and then packaging it
for redistribution is precisely what must not be guessed at, and writing a GPLv3
file of our own and putting it on someone else's art would be inventing a license.

## What would resolve it, in order of preference

1. **Upstream adds the missing GPLv3 text** (or states the actual terms) in
   `cutefishos/plymouth-theme`. Then a Mori copy can be made with its history and
   attribution intact, mapped in `project-map` as `plymouth-theme mori-boot-splash`,
   and the skip removed from CI.
2. **Mori-original boot artwork.** The approved brand is Mori Bloom, the
   four-petal flower, and no Plymouth or GRUB theme using it exists yet. A theme
   drawn for Mori is unencumbered and is what the product eventually needs anyway,
   but it is artwork to be made, not code to be written here, and inventing a
   placeholder splash would violate the rule against replacing the approved visual
   direction.
3. **Ask the upstream author.** The packaging `Maintainer` is Reion Wong
   <reionwong@gmail.com>, who can confirm the intended terms in one message.

Until one of those happens this stays a documented exclusion. Nothing but
`cutefish-desktop` depends on it, so no component build or run is waiting on it;
what is waiting is a complete metapackage, which is an ISO concern and belongs to
Phase 4.
