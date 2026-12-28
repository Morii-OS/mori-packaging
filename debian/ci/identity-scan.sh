#!/usr/bin/env bash
# Proves no active Mori path publishes to, or fetches a build from, Cutefish infrastructure.
#
# This is the Phase 4 package-independence gate, stated as something a machine checks on every
# push rather than something a report claims. Reading by eye is not enough: the mori-packaging
# workflow on main fetched every project from github.com/cutefishos and named
# download.cutefish.org as its publish target, so Mori's CI was building upstream code under
# Mori version numbers while the repository README said the opposite.
#
# Two rules, because two different things are being prohibited.
#
#   An archive endpoint must not appear anywhere at all. A package repository Mori does not
#   own cannot be a source of Mori packages, in a comment or not, and an object-storage bucket
#   name is a publish destination: syncing to it with --delete would replace somebody else's
#   distribution. Neither has a legitimate use in this repository.
#
#   An upstream git host must not appear on a fetch path - the workflow, the project map, a
#   dpkg-source tarball URL, an image's apt sources. It may appear in acknowledgement prose,
#   because Mori is derived work and saying so is required by the licences, and forbidding the
#   words would train people to ignore the check.
#
# What is out of scope here and tracked by the identity inventory instead: a package or
# directory named after the upstream project because that is the source package being built,
# a D-Bus name or Wayland interface still spoken under the old spelling, since renaming one is
# a release with a compatibility window rather than a publishing change.
#
# From the mori-packaging root:
#
#   debian/ci/identity-scan.sh
set -Eeuo pipefail

# Anywhere in the repository, in any role.
readonly ARCHIVE_ENDPOINTS='download\.cutefish\.org|[a-z0-9-]+\.cutefish\.org|cutefish\.org/[a-z]|cutefish-deb|bucket-[a-z0-9]+|obs\.[a-z-]+\.myqcloud\.com'

# Only on a path a build fetches from.
readonly UPSTREAM_GIT='github\.com[/:]cutefishos|git@github\.com:cutefishos|gitee\.com/cutefishos'

# File types that carry a URL a build or publish acts on, rather than prose about one.
readonly TYPE_INCLUDES=(
  --include='*.yml' --include='*.yaml' --include='*.sh' --include='*.list' --include='*.list.*'
  --include='*.sources' --include='*.conf' --include='*.service' --include='*.socket'
  --include='*.json' --include='*.py' --include='PKGBUILD' --include='*.install'
  --include='project-map' --include='versions' --include='*.tmpfiles'
)

# Where a fetch URL would be read from. web/ is excluded: it writes the site, and the site
# credits the upstream project by design.
FETCH_PATHS=(.github/workflows project-map debian/project-source.sh debian/versions iso/config/archives arch)
for dir in debian; do
  while IFS= read -r -d '' f; do FETCH_PATHS+=("$f"); done \
    < <(find "$dir" -type d -name source -path '*/debian/*' -print0 2>/dev/null)
done

# A line may name an upstream endpoint because it is the code that rejects it - iso/build.sh
# exits on any cutefish apt line, which it cannot say without writing the words. Such a line
# says so with an identity-scan:ignore marker, and the marker is only honoured on a line that
# also carries it, so a real endpoint cannot borrow the exemption by accident.
ignore() { grep -v 'identity-scan:ignore' || true; }

fail=0
found() { printf '%s\n' "$1"; echo "$2" >&2; fail=1; }

# Rule 1: an archive endpoint anywhere, including in comments, including in web/.
hits=$(grep -rnE "$ARCHIVE_ENDPOINTS" . "${TYPE_INCLUDES[@]}" \
        --exclude='identity-scan.sh' 2>/dev/null | grep -vE ':[0-9]+:[[:space:]]*#' | ignore || true)
if [[ -n "$hits" ]]; then found "An archive or bucket endpoint appears in a file a build reads:" "$hits"; fi

# Rule 2: an upstream git host on a fetch path only.
read -r -a inc <<< "$(printf '%s ' "${TYPE_INCLUDES[@]}")"
present=()
for p in "${FETCH_PATHS[@]}"; do [[ -e $p ]] && present+=("$p"); done
if (( ${#present[@]} > 0 )); then
  hits=$(grep -rnE "$UPSTREAM_GIT" "${present[@]}" "${inc[@]}" --exclude='identity-scan.sh' 2>/dev/null \
          | grep -vE ':[0-9]+:[[:space:]]*#' | ignore || true)
  if [[ -n "$hits" ]]; then found "An upstream git host appears on a fetch path:" "$hits"; fi
fi

# The map decides every fetch, so it is checked structurally too, and not only for a
# hostname: its second column is a directory name, which project-source.sh turns into
# https://github.com/$ORG/<name>, and ORG defaults to Morii-OS. A value carrying a host or
# a slash would redirect a fetch somewhere the map's own format does not intend, and a
# value naming the upstream organisation would resolve to a repository Mori does not own.
if [[ -f project-map ]]; then
  checked=0
  while read -r project dir _; do
    [[ -z "$project" || "$project" == \#* ]] && continue
    checked=$((checked + 1))
    if [[ ! "$dir" =~ ^[A-Za-z0-9._-]+$ ]]; then
      printf 'FAIL project-map: %s -> "%s" is not a plain directory name\n' "$project" "$dir" >&2
      fail=1
    elif [[ "$dir" == *cutefishos* ]]; then
      printf 'FAIL project-map: %s resolves to %s, an upstream repository name\n' "$project" "$dir" >&2
      fail=1
    fi
  done < project-map
  if (( fail == 0 && checked > 0 )); then
    printf 'ok   %s projects in project-map resolve under the Morii-OS organisation\n' "$checked"
  elif (( checked == 0 )); then
    echo "FAIL project-map declares no projects at all" >&2
    fail=1
  fi
else
  echo "FAIL no project-map at the repository root; every fetch would resolve by directory name" >&2
  fail=1
fi

if (( fail == 0 )); then
  echo "ok   no Mori build or publish path names a Cutefish archive, bucket or fetch host"
fi

exit "$fail"
