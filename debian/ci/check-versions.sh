#!/usr/bin/env bash
# Checks the version and metadata files a Mori release is made of, before anything is
# built, signed or published.
#
#   debian/ci/check-versions.sh
#
# Why this exists: debian/build.sh compares a project's changelog against the versions
# file only when that project is built, so a mismatch in a project nobody touched this
# week sits unnoticed until the release tries to build it - and then fails in the middle
# of a publish. Worse, three of these files can each state the release version on their
# own: versions, the cutefish-desktop changelog (which becomes /usr/lib/os-release and is
# what a running system reports as its installed version) and debian/release-info (which
# becomes the available release in the signed index). Two of them agreeing and one being
# left behind is exactly the state in which an update appears to work and the About page
# contradicts it.
#
# So every claim is checked against every other, and the checks that would otherwise only
# run inside a build run here instead. Nothing is installed, signed or pushed.
#
# Exit status: 0 when the tree is internally consistent, 1 when it is not.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
cd "$tree"

passed=0
failed=0
say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

# top_version <project>: the version string the changelog puts first.
top_version() {
  local changelog="debian/$1/debian/changelog"
  [[ -r $changelog ]] || return 1
  head -1 "$changelog" | sed -n 's/^[^ (]* (\([^)]*\)).*/\1/p'
}

say "== versions and changelogs agree =="
declare -A WANT=()
while read -r project version; do
  [[ -n $project && ! $project =~ ^# ]] || continue
  WANT[$project]="$version"
  if [[ ! -d debian/$project ]]; then
    bad "$project is in versions and has no debian/$project packaging"
    continue
  fi
  if [[ ! -f debian/$project/debian/changelog ]]; then
    # A project built from an upstream tarball keeps its changelog in the tarball, so
    # there is nothing here to compare; build.sh brings it in at build time.
    ok "$project $version: changelog comes from upstream, nothing local to contradict"
    continue
  fi
  if ! top="$(top_version "$project")"; then
    bad "$project has an unreadable debian/$project/debian/changelog"
    continue
  fi
  # build.sh's own comparison: the changelog version with the Debian revision removed
  # has to equal the versions file. Checked here with the same rule, so a change to one
  # file cannot pass by disagreeing with the other in a way only a build would notice.
  if [[ "${top%%-*}" != "$version" ]]; then
    bad "$project: changelog says $top, versions says $version"
    say "        debian/build.sh would refuse this at build time."
  else
    ok "$project $version"
  fi
done < versions

say "== nothing is versioned that Mori does not package =="
for project in "${!WANT[@]}"; do
  if [[ ! -f debian/$project/debian/changelog && ! -d debian/$project ]]; then
    bad "versions names $project, which is not a packaging directory"
  fi
done
# The left column of project-map is a name from versions and has to be in it: build.sh
# resolves a project through both files, and a name only in one of them is a project that
# either cannot be found or is never built. The right column is a directory beside this
# repository on a particular machine, so it is not checked for existing.
while read -r name target; do
  [[ -n $name && ! $name =~ ^# ]] || continue
  [[ -n ${WANT[$name]:-} ]] || bad "project-map resolves $name, which versions does not version"
done < project-map

say "== the release version is one number in three places =="
# os-release is what a running system says it is; release-info is what the signed index
# says is available; the desktop changelog is where the first comes from. If the last two
# disagree, the update works and the About page lies.
desktop="$(top_version cutefish-desktop)"
desktop="${desktop%%-*}"
info_version="$(sed -n 's/^version:[[:space:]]*//p' debian/release-info | head -1)"
info_suite="$(sed -n 's/^suite:[[:space:]]*//p' debian/release-info | head -1)"
info_notes="$(sed -n 's/^notes:[[:space:]]*//p' debian/release-info | head -1)"
info_date="$(sed -n 's/^date:[[:space:]]*//p' debian/release-info | head -1)"
info_channel="$(sed -n 's/^channel:[[:space:]]*//p' debian/release-info | head -1)"

if [[ -z $info_version ]]; then
  bad "debian/release-info names no version"
elif [[ $info_version == "$desktop" ]]; then
  ok "the index and the delivered system both say $info_version"
else
  bad "debian/release-info says release $info_version while cutefish-desktop builds a system that reports $desktop"
  say "        an installed system would be told $info_version is available and print $desktop as itself."
fi

if [[ $info_suite =~ ^(trixie-nightly|trixie-prerelease|trixie-stable)$ ]]; then
  ok "the release identity is staged for a suite Mori publishes ($info_suite)"
else
  bad "debian/release-info has suite=$info_suite, which is not one of the suites Mori publishes"
  say "        the channels are trixie-nightly, trixie-prerelease and trixie-stable."
fi

if [[ $info_notes =~ ^https://github\.com/Morii-OS/mori-os/releases/tag/[^/]+$ ]]; then
  # A release candidate is two strings that are not the same string, and neither can be
  # written like the other. The version has to be dpkg's way of writing a candidate -
  # 1.4.0~rc1, because the tilde is what sorts it *below* 1.4.0 so the real release supersedes
  # it on its own, while 1.4.0-rc1 sorts above it and leaves every candidate machine needing a
  # hand-held downgrade. The tag cannot use that tilde: git check-ref-format refuses ~ in a
  # refname, so the release page is morios-1.4.0-rc1. The old comparison asked the URL to
  # contain the version and so asked for a ref that cannot exist, which meant the only way to
  # stage a candidate was to break one of the two rules this file exists to keep.
  expected_tag="morios-${info_version//\~/-}"
  if [[ -z $info_version || $info_notes == "https://github.com/Morii-OS/mori-os/releases/tag/$expected_tag" ]]; then
    ok "the notes URL is the Mori release tag this version is published under ($expected_tag)"
  else
    bad "debian/release-info notes=$info_notes does not name version $info_version"
    say "        a candidate $info_version is the page .../tag/$expected_tag;"
    say "        a release page for a different version is worse than no link at all."
  fi
else
  bad "debian/release-info notes=$info_notes is not a single Mori release tag page"
fi

if [[ $info_date =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  ok "the release date is a plain ISO date ($info_date)"
else
  bad "debian/release-info date=$info_date is not YYYY-MM-DD"
fi

if [[ -z $info_channel || $info_channel =~ ^(nightly|prerelease|stable)$ ]]; then
  ok "the channel is one Mori defines (${info_channel:-unset})"
else
  bad "debian/release-info channel=$info_channel is not nightly, prerelease or stable"
fi

# Channel and suite are one fact said twice, and the pair is what an installed machine checks
# itself against: mori-update reads the suite out of the apt source, reads Mori-Channel out of
# the signed index, and refuses an update when the two disagree. Staging a release that
# contradicts itself therefore does not merely look untidy - it publishes an archive that
# every machine on that suite declines to install. debian/publish.sh refuses the same pair;
# this catches it before anything is built, which is the point of this file.
case "$info_channel" in
  '') ;;
  nightly)    want_suite=trixie-nightly ;;
  prerelease) want_suite=trixie-prerelease ;;
  stable)     want_suite=trixie-stable ;;
  *)          want_suite='' ;;
esac
if [[ -n "$info_channel" && -n "$want_suite" ]]; then
  if [[ "$info_suite" == "$want_suite" ]]; then
    ok "channel $info_channel and suite $info_suite are the same channel"
  else
    bad "debian/release-info says channel=$info_channel, which is suite $want_suite, and suite=$info_suite"
    say "        every machine reading $info_suite would be refused an update by mori-update."
  fi
fi

# And the version has to be the kind the channel carries. dpkg puts a ~ marker below the
# version it marks, which is what makes a candidate superseded by its own release without a
# downgrade; the same shape on stable is a release that has not happened yet being offered
# as one that has.
case "$info_version" in
  *~rc*|*~pre*|*~beta*|*~alpha*) info_pre=yes ;;
  *) info_pre=no ;;
esac
if [[ "$info_channel" == stable && "$info_pre" == yes ]]; then
  bad "the stable channel cannot carry the pre-release version $info_version"
elif [[ "$info_channel" == prerelease && "$info_pre" == no ]]; then
  bad "prerelease holds $info_version, which reads as a final release; write it $info_version~rc1"
else
  ok "the version $info_version is the kind the ${info_channel:-stated} channel carries"
fi

# And the three copies of that shape rule have to be the same rule. It is written three times
# on purpose - this file checks a staged release-info, debian/publish.sh refuses to sign one,
# and an installed machine refuses to install one, and a build host can run any of the three
# without the others - which is also exactly how three copies drift apart. So the lists are
# compared rather than trusted: a marker added to the updater and not to the publisher would
# publish an archive every machine on that channel then refuses to update from.
updater_markers="$(sed -n 's/^PRERELEASE_MARKERS = (\(.*\))/\1/p' \
  debian/mori-update/usr/sbin/mori-update | grep -o '~[a-z]*' | sort -u | tr '\n' ' ')"
publish_markers="$(grep -m1 'pre=yes' debian/publish.sh | grep -o '~[a-z]*' | sort -u | tr '\n' ' ')"
this_markers="$(grep -m1 'info_pre=yes' debian/ci/check-versions.sh | grep -o '~[a-z]*' | sort -u | tr '\n' ' ')"
if [[ -n $updater_markers && "$publish_markers" == "$updater_markers" \
      && "$this_markers" == "$updater_markers" ]]; then
  ok "one pre-release rule in three files: $updater_markers"
else
  bad "the pre-release marker lists disagree"
  say "        mori-update   [$updater_markers]"
  say "        publish.sh    [$publish_markers]"
  say "        this file     [$this_markers]"
fi

# The channel names themselves are duplicated the same way, so they are compared too: the
# three suites below are the three the updater maps, and an entry missing on either side is an
# index published to a suite no machine recognises or read from a suite nothing publishes.
for pair in "trixie-nightly:nightly" "trixie-prerelease:prerelease" "trixie-stable:stable"; do
  suite="${pair%%:*}"
  channel="${pair#*:}"
  if grep -Eq "'$channel': *'$suite'" debian/mori-update/usr/sbin/mori-update \
     && grep -Eq "^ *$channel\) +want=$suite *;;" debian/publish.sh \
     && grep -Eq "^ *$channel\) +want_suite=$suite *;;" debian/ci/check-versions.sh; then
    ok "$channel is suite $suite in the updater, the publisher and this check"
  else
    bad "$channel/$suite is not stated the same way in all three files"
  fi
done

say "== the release prose is something a page can show =="
# What the update page reads about a release is the prose staged here and stamped into the
# signed index by publish.sh. Checking its shape now is cheaper than a publish that refuses
# to run at the point the release was meant to go out, which is why these limits are the
# same ones publish.sh enforces - stated twice on purpose, since a build host can run this
# without ever running publish.sh.
intro="$(sed -n 's/^intro:[[:space:]]*//p' debian/release-info | head -1)"
if (( ${#intro} > 320 )); then
  bad "debian/release-info has an intro of ${#intro} characters; the limit is 320"
elif [[ -n $intro ]]; then
  ok "the intro is a sentence the page can put under the title (${#intro} characters)"
else
  ok "no intro staged; the page shows the release without one"
fi
for key in feature improvement fix; do
  lines="$(sed -n "s/^${key}:[[:space:]]*//p" debian/release-info)"
  count=0
  longest=0
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    count=$((count + 1))
    (( ${#line} > longest )) && longest=${#line}
    if [[ $line == " "* || $line =~ [[:cntrl:]] ]]; then
      bad "debian/release-info has a '$key' line with leading whitespace or a control character"
      break
    fi
  done <<< "$lines"
  if (( count > 12 )); then
    bad "debian/release-info lists $count '$key' lines; a release names 12 at the most"
  elif (( longest > 200 )); then
    bad "debian/release-info has a '$key' line of $longest characters; the limit is 200"
  else
    ok "$key: $count line(s), the longest $longest characters"
  fi
done

say "== the security flags are well-formed and non-contradictory =="
# A flag naming a version that is not being published is refused by publish.sh, which
# cannot be reproduced here without building - the stamped versions only exist after a
# build. What can be checked now is the rest: that every line can match at all, that no
# package is flagged twice with different reasons, and that the named package is one Mori
# actually ships.
declare -A FLAGGED=()
duplicates=0
malformed=0
unknown=0
while read -r package version reason; do
  [[ -n $package && ! $package =~ ^# ]] || continue
  if [[ -z $version || -z $reason ]]; then
    bad "$package: a security flag needs a version and a reason, got '$version $reason'"
    malformed=$((malformed + 1))
    continue
  fi
  if [[ -n ${FLAGGED[$package $version]:-} ]]; then
    bad "$package $version is flagged twice: '${FLAGGED[$package $version]}' and '$reason'"
    duplicates=$((duplicates + 1))
    continue
  fi
  FLAGGED["$package $version"]="$reason"
  if ! grep -rq "^Package: $package\$" debian/*/debian/control 2>/dev/null \
     && ! grep -rq "^Source: $package\$" debian/*/debian/control 2>/dev/null; then
    bad "$package is flagged but is not a package any packaging directory names"
    unknown=$((unknown + 1))
  fi
done < debian/security-flags
(( malformed )) || ok "every flag names a package, a version and a reason"
(( duplicates )) || ok "no version is flagged with two different reasons"
(( unknown )) || ok "every flagged package is one Mori packages"
say "        ${#FLAGGED[@]} flag(s) staged."

say "== AMD64 only, in the metadata and in the pipelines =="
# Mori ships AMD64 and no other architecture. That is a product decision, so a pipeline
# that still carries an arm64 matrix is a statement the release does not support, and an
# index that offered one would be refused by publish-archive.sh after somebody had
# already waited for the build.
for workflow in .github/workflows/build.yml .github/workflows/iso.yml; do
  [[ -f $workflow ]] || continue
  if grep -Eq "^[[:space:]]*-?[[:space:]]*arch:[[:space:]]*arm64" "$workflow"; then
    bad "$workflow still carries an arm64 matrix entry"
    say "        Mori ships AMD64 only; an arm64 job is a build nobody installs."
  elif grep -Eq "arch:[[:space:]]*amd64" "$workflow"; then
    ok "$workflow builds amd64 and names no other architecture"
  else
    bad "$workflow declares no amd64 matrix, which means the architecture is implicit"
  fi
  if grep -Eq "for arch in .*arm64" "$workflow"; then
    bad "$workflow loops over arm64 in a step"
  fi
done
if grep -rn "arm64\|aarch64" debian/*/debian/rules debian/*/debian/control 2>/dev/null \
   | grep -v "^Binary" | grep -q .; then
  say "  note: arm64 appears in packaging files:"
  grep -rn "arm64\|aarch64" debian/*/debian/rules debian/*/debian/control 2>/dev/null \
    | sed 's/^/        /'
fi

say "== no secret is staged in the files a release reads =="
if grep -rlEi "BEGIN (OPENSSH )?PRIVATE KEY|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9]{20,}|AWS_SECRET_ACCESS_KEY" \
     debian/release-info debian/security-flags versions project-map debian/*/debian/changelog \
     2>/dev/null | grep -q .; then
  bad "a release metadata file contains something that looks like a private key or token"
else
  ok "release-info, security-flags, versions, project-map and the changelogs hold no key material"
fi

say
say "check-versions: $passed passed, $failed failed"
(( failed == 0 ))
