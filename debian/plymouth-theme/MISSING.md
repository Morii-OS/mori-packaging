# plymouth-theme has no Mori repository, deliberately

`versions` lists `plymouth-theme` and this directory packages it, but the Mori
organisation has no matching checkout, so `build.sh` cannot build it. This is the
one entry in the whole set that the name resolution in `../../project-map` cannot
fix, because there is nothing to point it at.

Run a full build with:

```shell
debian/build.sh --skip plymouth-theme
```

`debian/build.sh --map` reports it as `MISSING` and exits non-zero, so the gap
cannot be overlooked, and CI is expected to skip it the same way rather than to
build something else in its place.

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

Until one of those happens this stays a documented exclusion. The boot splash is
not needed to build or run any other Mori component, so nothing else is waiting on
it.
