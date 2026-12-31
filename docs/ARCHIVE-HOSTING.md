# Where Mori OS's archive and images should be hosted

Decided before the archive was published, because the decision is hard to reverse: an
installed system carries the archive URL in `/etc/apt/sources.list.d/mori-os.sources`, shipped as
a conffile by `mori-archive-keyring` and checked at image build time by
`iso/config/hooks/normal/0140-mori-archive.hook.chroot`. Every image shipped has to be able to
reach wherever it points, for as long as it is supported.

Everything below is measured, not assumed: the sizes are the real ones from
`/root/p4/archives/iso-20261226180943/`, the workflow facts are from `.github/workflows/` in
this repository, the permission results in §2 are from the API calls made on 2026-12-28, and the
pricing and limit figures were read from the vendor pages on 2026-12-27 (§7).

## 1. The three things that need a host

They have different shapes and should not be forced onto one host.

| What | Size, measured | Read pattern | Needs |
| --- | --- | --- | --- |
| APT archive, one suite | 215,482,630 B (`mori-debian-13`, run 51955752850) | many small GETs, `Range`, hot right after a push | stable per-file paths, no size cap that a `.deb` pool can hit, signed metadata served unchanged |
| Installation ISO | 1,667,891,200 B (`mori-os-validation.iso`) | one 1.6 GB GET per user, infrequent | free egress, resumable download, a public URL the website can link to |
| Website | tens of KB of HTML + logo | browsers | the repo the site already lives in, HTTPS, custom domain later |

## 2. What is in place, and what was chosen before it

**APT archive: published, live.** `Morii-OS/mori-os` branch `archive`, served at
`https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian`, suite `trixie-nightly`,
amd64 only, signed by subkey `4C3F3EC1E23C384F` of primary
`7B5704606FCE451848A2787197CAE3EB68F8D844`. `debian/publish-archive.sh` writes it as one
orphan commit (force-replaced on each publish) and `debian/ci/archive-live-check.sh` proves
the served bytes with gpg, real `apt` and real `mori-update`.

The recommendation below was written before any of that existed, and the first choice did not
survive contact with the permissions actually available. Measured on 2026-12-28:

  - no Cloudflare credentials of any kind in this environment - no `aws`, no `wrangler`, no
    `~/.aws`, and `rclone` has a binary but no configured remote;
  - the available token is refused repository creation (403 on `POST /orgs/Morii-OS/repos` and
    `POST /user/repos`) and refused Pages enablement (403 on
    `POST /repos/Morii-OS/mori-os/pages`), so neither "make a Pages site for the archive" nor
    "make a bucket" was possible;
  - push to `Morii-OS/mori-os` does work, and branch content over HTTPS from
    raw.githubusercontent.com returns 200 with `text/plain`.

So the archive went where Mori could actually write it, and three properties decided the
layout rather than the host:

  - **The URI belongs to `mori-archive-keyring`, not to the image build.** The package ships
    `/etc/apt/sources.list.d/mori-os.sources` as a conffile, so moving to a Mori-owned domain
    is an update every installed system receives through the archive it already uses. The ISO
    hook verifies the build line against that file instead of writing one.
  - **A publish is refused unless the client would accept it.** Signature, key identity, key
    expiry, payload hashes and amd64-only scope are all checked before the push
    (`debian/ci/test-publish-archive.sh`), and the served bytes are checked after it.
  - **A host that can sign is a host that can be compelled to sign.** The archive host holds
    public files only; the key never leaves the custody in `APT-KEY-CUSTODY.md`.

What this host accepts, written down because it is all avoidable and none of it is invisible:

  - **A CDN cache in front of a ref name.** raw.githubusercontent.com serves branch content
    through Fastly with roughly a five-minute TTL, so a republish can be seen at different
    times by different clients. `apt` recovers on the next run; `Valid-Until` and the
    updater's own expiry bound how stale "different times" can get.
  - **No directory listing and no `by-hash`.** A person cannot browse the pool, and
    `Acquire-By-Hash` is off in `publish.sh` because there is nothing to serve it from.
  - **One file per HTTP GET, and a 100 MiB per-file git limit.** The largest Mori `.deb` today
    is 35,856,420 B (`cutefish-webkit`), so the limit is not yet a constraint - it is a
    constraint on any future single package, and it is why `iso/build.sh` refuses an oversized
    blob rather than discovering it at push time.
  - **The pool is in git.** One orphan commit replaced each publish keeps history flat at one
    commit, but a clone of the branch is the whole archive (65 MB published, 159 files). The
    ISO is never committed, which is the same rule for the same reason.

**Target, unchanged: Cloudflare R2 behind a Mori-owned hostname**, once credentials and a
domain exist. `publish.sh` output is host-independent, so the move is: create the bucket, bind
the domain, add the three secrets, change one conffile in `mori-archive-keyring`, publish
again. Costs and limits in §3 stay the reason to prefer it.

**ISO images: GitHub Releases on `Morii-OS/mori-os`.** That is the release repository, the
assets are public, `gh release` is scriptable from CI, and a release carries its own notes, so
the website can discover the real asset list from it rather than from a hand-written JSON
file. One hard limit decides the design: a release asset may be no larger than the plan's
maximum file size - 2 GB on GitHub Free and Pro, 4 GB on Team, 5 GB on Enterprise Cloud. At
1,667,891,200 B the current image sits **17 % under the 2 GB ceiling**, so an image with a
couple more hundred megabytes of packages cannot be released there. That is an argument for
keeping the ISO lean and for `zsync`/`bsdiff`-style deltas later, not for an unsigned
split-file scheme.

**Website: GitHub Pages, as it already is configured on `mockifylab/Mori-Web`.** Nothing about
the updater changes the site's hosting.

**Not the archive host: GitHub Pages.** Three measured reasons. A published Pages site may be
no larger than 1 GB, so an archive plus images cannot live there; Git LFS cannot be used with
Pages sites, so the usual workaround is closed off; and the soft bandwidth limit is 100 GB per
month - sixty ISO downloads.

**Not a hosted package service** (Cloudsmith, Packagecloud, and similar). Their free tiers are
bandwidth-metered, and several offer to hold or generate the signing key. Mori's trust model is
that the signing key never leaves the custody described in `APT-KEY-CUSTODY.md`; a host that
can sign is a host that can be subpoenaed, phished, or breached into signing.

## 3. Cost, at the sizes actually measured

R2 Standard, from the current published rates: $0.0185 per GB-month (rising to that figure on
2027-01-01; $0.015 for subscriptions that predate it, until 2027-03-15), $4.50 per million
Class A (write/list) operations, $0.36 per million Class B (read/head) operations, **free
egress**, free deletes, and a monthly free allowance of 10 GB-month of storage, 1 million
Class A and 10 million Class B operations.

A realistic month for Mori at today's scale:

  - one suite (~0.22 GB) plus twelve retained nightly images (~20 GB) ≈ 20 GB-month → about
    **$0.37**, all of it above the free allowance;
  - one nightly publish writes a few hundred objects: well under 1 million Class A → **$0**;
  - a thousand `apt update` runs a month, each fetching a few tens of objects → a few hundred
    thousand Class B → **$0**;
  - five hundred ISO downloads: 835 GB of egress → **$0**.

So: single-digit dollars a month, and zero while the image count stays small. The variable that
moves the number is *retention*, not traffic — which is why `iso.yml` already prunes old
images by name after updating `LATEST-<arch>`. If retention is what gets expensive, the answer
is a shorter retention list, not a different host.

GitHub Releases for the ISOs cost nothing directly on a public repository and GitHub states it
does not limit total release binary size or delivery bandwidth; the constraint that bites is
the per-file ceiling in §2, and — if the same content were put through LFS instead — the 10 GiB
storage and 10 GiB/month bandwidth included per account, which one ISO download of 1.6 GB would
consume a sixth of per month.

## 4. Maintenance

  - One branch, one write path (`debian/publish-archive.sh`, run by
    `debian/ci/publish-archive-job.sh`). Nothing to patch, no TLS to renew, no web server to
    upgrade, no bucket policy to get wrong; that is the whole reason not to run a VPS for this.
  - Retention has to be a decision somebody writes down: how many nightly images, how many
    published suites, whether old `pool` entries are ever removed. The archive branch is one
    orphan commit replaced wholesale, so retention here means "whatever the last publish
    contained" - there is no `--delete` to reason about, and no old `pool` file survives a
    publish that stopped naming it. Within that, publishing one suite carries the suites the
    branch already holds forward with it, indexes byte for byte and pool files as those
    indexes name them, because a machine follows one suite and must not lose it the day
    another channel is released; `--replace-all` is the opt out, and it prints what it drops.
    Carrying stops rather than guessing when a suite on the branch cannot be verified. That is
    simpler than an object store, and it carries a hard constraint: **a publish must never drop
    a `.deb` a released ISO still expects to fetch**, because the branch keeps no older copy -
    a suite carried forward keeps only what its own signed indexes name.
    `publish-archive.sh` cannot know what an image was built against, so this one is a human
    rule until the archive moves somewhere with history.
  - `publish-archive.sh` does re-hash every `.deb` against `Packages` before pushing, and
    `debian/ci/archive-live-check.sh` re-hashes every served file against the signed index after
    it. `debian/ci/test-publish.sh` additionally proves the served indexes hash to what the
    signed `Release` records and that real `apt` refuses a tampered index.
  - The backup is the tree, not the branch: `repo/` from a `mori-debian-13` artifact plus the
    signed `.changes` files is the archive. What a republish of those inputs reproduces was
    measured on 2026-12-28 rather than assumed, and it is narrower than "byte-identical".
    `debian/ci/test-publish.sh` step 5 publishes one input twice and compares: the `pool`,
    `binary-amd64/Packages` and its `.gz`/`.xz`, and `main/source/Sources` and its `.xz` come
    out byte-identical — everything a client hashes. Three files do not: `Release`, because
    `apt-ftparchive` 2.4.15 writes the wall clock into `Date:` and ignores
    `SOURCE_DATE_EPOCH` (measured: the same `Date:` with and without the variable), and
    `InRelease` and `Release.gpg`, because a GnuPG signature packet carries the second it was
    made in. So a republish is checkable against its inputs — every package and index can be
    diffed — and it is not a byte-for-byte replay of an earlier branch commit. What
    `SOURCE_DATE_EPOCH` does reproduce, and this time it was compared build to build rather
    than reasoned about, is the packages themselves: two `dpkg-buildpackage` runs of the same
    tree with the epoch set to a time *before* the build produced identical
    `mori-update_3_all.deb`, `.dsc` and `.tar.xz`; the same two runs with the epoch set to a
    time after the build did not, because `dpkg-deb` clamps only mtimes newer than the epoch,
    and a build directory made after it keeps its own timestamps. Set it to the past.
  - Provenance of what is live now, written down because a force-replaced orphan branch cannot
    carry it. The published suite is 34 packages: 32 taken unchanged from the `mori-debian-13`
    artifact of run 51955752850 (artifact 17921240762), built at packaging commit
    `5c70f754011950a2d283fd69ab5942f73401ad6e` — the commit the suite's `commits` file names —
    plus `mori-update_3_all.deb` (`2f60f72e53895eebf9544a9369fdc51b2704043c849fa7f913d2db3313050b6a`,
    27,430 B) and `mori-archive-keyring_1_all.deb`
    (`27ae25a5c5457127287fb469d5d18ef0d78c574e08561c66c4b0c33773e70327`, 5,906 B), both built in
    this workspace from the phase-13 branch and both with a signed `.changes`. Those two are why
    the published tree is not byte-identical to the artifact, and until the branch that builds
    them is pushed, their provenance is these two hashes plus the `.changes` files rather than a
    commit anyone can check out and rebuild. `mori-update` 1 (`87e3b82aafbb43a8ab2797fca0a9b4f73ac080a928f4d6547fce513254a946d2`,
    18,122 B) was published first and replaced by version 2 once `APT-KEY-CUSTODY.md` §7 showed
    it could not reject a revoked key, and version 2 by version 3, which adds the D-Bus service
    Mori Settings talks to; the suite carries one version of it, so every installed system is
    offered the next one as an ordinary package update. That chain is the archive's real update
    path and the reason the updater's version bumps matter. The `archive` branch commit carrying
    version 3 is `ffca8c969eb0c33d1e6f98448add077ff4f84a74` and the served `InRelease` is
    `ba3bfadf9590342ea4be1826432c1414cf14d93e9730894e2ef2eb782139169d`.
  - `dists/trixie-nightly/main/source/Sources` is 1,156 B and names one source package,
    `mori-update` at version 3, with its `.dsc` (571 B) and native `.tar.xz` (67,596 B) in the
    pool. That is what publishing `mori-update` with `dpkg-buildpackage` rather than
    binary-only produced; the 32 artifact packages went in as `.deb` files alone, because their
    `.dsc` files were never downloaded into the tree this workspace had. The keyring's source
    declares `Types: deb` only, so `apt-get source` still cannot resolve anything from this
    archive, and the source of the 32 is this repository plus the CI run that built them, not
    the suite.
  - The consequence that matters for CI, measured. `build.yml` decides what is "unchanged" by
    fetching `$PUBLISHED/dists/$SUITE/main/source/Sources.xz` and decompressing it; that file
    returns 200 and decompresses to the 1,156-byte index, so `published-sources` is no longer
    empty and `everything` is no longer forced - but a project is reused only when
    `Package: <source>` appears in that index, and 32 of the 33 do not, so every nightly still
    rebuilds every project. Slower CI, not a wrong archive. Making reuse real means publishing
    the `.dsc` files with the binaries: the `mori-debian-13` artifact's pool carries 78 non-`.deb`
    files totalling 95,818,309 B on top of the 119,551,132 B of `.deb` files, the largest single
    one being `cutefish-webkit_2.54.6~git20261226084834.e300da5.orig.tar.xz` at 46,217,036 B -
    under the 100 MiB git block, but roughly doubling what one orphan commit holds. That artifact
    tree also carries `binary-arm64`, which `publish-archive.sh` refuses, so publishing sources
    means selecting the source files out of it rather than pointing the publisher at it.
  - Recovery from a bad publish is a republish of the previous tree. There is no rollback of the
    branch itself, because it is force-replaced by design. What a client keeps instead is the
    guarantee that an index the key does not sign is never installed.
  - When a Mori-owned hostname exists, moving is a DNS record, a custom-domain setting and a
    change to the conffile in `mori-archive-keyring`. Losing DNS control means losing the ability
    to serve the archive at the URL every installed system has written down; the domain must be on
    an account with 2FA and a real recovery path, and that owner is a dependency of the update
    system as much as the signing key is. Until then the dependency is the availability of
    `raw.githubusercontent.com`, which is worth naming rather than hiding.
  - A self-hosted `apt` mirror (debmirror + nginx on a VPS) would cost more maintenance than it
    saves at this size and adds an unpatched public listener. It is worth revisiting only if
    R2's terms or pricing change, and even then the archive layout produced by `publish.sh` is
    the same, so moving is a DNS and CI change rather than a redesign.

## 5. Security

Hosting is the part of this system that an attacker most easily controls, so the design assumes
it is hostile:

  - **The host cannot forge an update.** Every suite is signed with the key in
    `APT-KEY-CUSTODY.md`; `Packages` hashes are bound into `InRelease`, and each `.deb` is bound
    by `Packages`. `mori-update` verifies `InRelease` with `gpgv` against the shipped keyring
    and checks the signing fingerprint against `/usr/share/mori/archive` before it believes an
    offer. `iso/build.sh` refuses to start a build whose archive line carries `trusted=yes`, and
    the chroot hook refuses to leave the key in `/etc/apt/trusted.gpg.d`.
  - **What a compromised host *can* do** is serve stale-but-signed content (a rollback), delete
    files (a denial of updates), or serve a different tree to different clients. Rollback is
    bounded by `Valid-Until` in the Release file and by the updater's own expiry check; it is
    not eliminated, and eliminating it properly needs a transparency record — see §6.
  - **Write access is the real risk**, not read access. `ARCHIVE_PUSH_TOKEN` can replace the
    archive branch, and only the signature stands between that and every installed system. A
    token that can push cannot forge an update, but it can serve an **older signed** one - a
    rollback - and it can delete files, which is a denial of updates. So the secret is a
    fine-grained token scoped to `Morii-OS/mori-os` with `contents: write` and nothing else, held
    as a repository secret while the workflow keeps `permissions: contents: read`, so the job's
    own `GITHUB_TOKEN` cannot write the archive either. The rollback half is bounded by
    `Valid-Until` and by `mori-update`'s `/var/lib/mori-update/history.jsonl`, and it is not
    eliminated: see §6.
  - **A repository write path is wider than an object write path.** Anyone who can push to
    `Morii-OS/mori-os` can replace the archive, so the archive shares its admin list with the
    release notes and with the manifest the website reads. That is the price of the host that
    exists today, and the main reason §2 keeps R2 behind a Mori-owned hostname as the target.
  - HTTPS with a Mori-controlled certificate is required. apt's transport security is not a
    substitute for the signature, but a plain-HTTP archive lets an on-path attacker cause
    failures that look like the signing design is broken.
  - The website reads only public release metadata and never a credential, so a breach of the
    Pages site cannot produce a trusted update; at worst it links to a file whose hash the site
    itself publishes, which is why the download page's SHA-256 must come from a build, not from
    a hand edit.

## 6. Open, and not solved by choosing a host

  - No transparency log and no pinned `notAfter` beyond `Valid-Until`: a host that keeps serving
    an older signed Release indefinitely is detectable only by a client that remembers what it
    last saw. `mori-update` writes `/var/lib/mori-update/history.jsonl`, which is that memory on
    one machine; cross-machine detection is future work and should not be claimed.
  - AMD64 is now the only architecture the pipeline carries end to end: the package and ISO
    build matrices in `build.yml` and `iso.yml` have a single entry, `web/publish.sh` probes only
    `LATEST-amd64` when it writes the front page, and `web/index.sh` documents one architecture.
    The publish side had already enforced it — `publish-archive.sh` refuses a suite carrying
    `binary-arm64`, and `archive-live-check.sh` asserts the served URL returns 404 for it. What
    is deliberately left alone is code that is not Mori's release scope: `mori-update` still
    recognises other architectures it did not write, live-build's `#if ARCHITECTURES arm64`
    package-list blocks stay for the day an arm64 image is actually started and validated, and
    the negative assertions in `debian/ci/` stay because they are what proves the refusal works.
  - What is still open on hosting, now that the archive itself is live: the Mori-owned hostname
    and its Cloudflare R2 origin are not created (measured 403s and absent credentials in §2),
    so the URI every future image carries is GitHub's, and the migration described above has not
    been exercised. Domain ownership, the three R2 secrets, and the retention
    policy for nightly ISO artifacts remain decisions rather than work already done.
  - The key is now in production use. `APT-KEY-CUSTODY.md` §7 lists what has to be true before a
    suite is published, and as of this publish the primary half still lives on the same disk as
    the machine that publishes from it; a republish is reproducible while that copy exists, which
    is why the 7-day artifact expiry is a deadline and not a formality. Regenerating the key is no
    longer free: every installed system and every image pins
    `7B5704606FCE451848A2787197CAE3EB68F8D844`, so a change is a coordinated transition with a
    keyring update that has to reach those systems before the old `Valid-Until` passes.

## 7. Sources for the figures

  - `developers.cloudflare.com/r2/pricing/` — storage, Class A/B, free egress, free tier.
  - `docs.github.com/en/pages/getting-started-with-github-pages/github-pages-limits` — 1 GB site,
    100 GB/month soft bandwidth, 10 builds/hour (not applied to custom Actions workflows).
  - `docs.github.com/en/repositories/working-with-files/managing-large-files/about-large-files-on-github`
    — 50 MiB warning, 100 MiB hard block, releases not size/bandwidth-capped in total.
  - `docs.github.com/en/repositories/working-with-files/managing-large-files/about-git-large-file-storage`
    — per-file maximum 2 GB / 2 GB / 4 GB / 5 GB by plan; LFS cannot be used with Pages sites.
  - `docs.github.com/en/billing/concepts/product-billing/git-lfs` — 10 GiB storage and 10 GiB
    bandwidth included on Free and Pro, 250 GiB on Team and Enterprise Cloud.

All checked 2026-12-27. Vendor limits move; re-read them before the figures here are quoted
publicly.
