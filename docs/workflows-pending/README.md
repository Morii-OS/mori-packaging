# Workflows that cannot be landed from here

These three files are the workflow state of the branch
`mori/phase13-signed-archive`, kept verbatim, plus the patch that turns
`.github/workflows/` on `main` into that state. They are here because they cannot be
pushed to `.github/workflows/` with the credential this work runs under:

    remote: refusing to allow a Personal Access Token to create or update workflow
            '.github/workflows/build.yml' without 'workflow' scope

The same token is refused by the Contents API for any path under
`.github/workflows/` (HTTP 403, "Resource not accessible by personal access token"),
by `POST /repos/.../actions/workflows/{id}/dispatches` (403), and by
`GET|POST /repos/.../actions/variables` (403). It can read run lists, jobs, logs and
artifacts, and it can push every other path in the repository.

## What is in the patch, and why `main` without it is wrong

- **AMD64 only.** `main` still builds an `arm64` matrix entry for packages and for the
  image, and Mori publishes no ARM artifact. The arm64 job fails on every recent run, which
  makes the jobs that publish the archive and the ISO skip: the last successful run of
  `Build packages` was `5c70f75` at 2026-12-26 13:40 UTC, and `16ea489`, `a31e65c` and
  `68f3d5d` have all failed since - so the published archive has been frozen at that build
  and had to be advanced by hand.
- **The image is built against Mori's own archive.** `iso.yml` on `main` reads
  `vars.MORI_APT_LINE`, a repository variable that cannot be set with this token, so the
  build job skips. The branch version falls back to `debian/archive.sh line` - the same
  source of truth the keyring package and the documentation use.
- **One stated time for one build.** The branch derives `SOURCE_DATE_EPOCH` from the run's
  stamp, passes it into the chroot, and uploads the `.buildinfo` with the image, so two
  builds of one input are comparable and an image carries the epoch it was stamped at.

## The single action that clears this

Grant the token the **Workflows** (and **Actions: read/write**) permission on
`Morii-OS/mori-packaging`, then either

    git checkout mori/phase13-signed-archive -- .github/workflows/
    git commit -m "ci: build and publish amd64 only, from Mori's own archive"

or apply the patch:

    git apply docs/workflows-pending/amend-workflows.patch

Without that grant, the release path for the archive and the image stays a manual one, and
the published archive is only as current as the last hand-run of
`debian/publish.sh --sign` followed by `debian/publish-archive.sh`.
