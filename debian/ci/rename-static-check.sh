#!/usr/bin/env bash
# Checks the rename metadata without needing two builds.
#
# rename-parity.sh compares the file lists of an old-name package and its renamed twin,
# which is the only proof that a rename moved nothing - but it needs both archives, so it
# runs when a wave is taken, not on every push. The failure it is guarding against is
# visible before either is built, and that is what this checks.
#
# debhelper installs into debian/<binary package name>, so a rename that changes a
# Package: stanza and nothing else produces a package that builds, uploads, claims to be
# Mori, and owns no files at all. The same is true of its triggers, its maintainer scripts
# and its .install: each is named after the package it belongs to, and each is silently
# ignored under the wrong name rather than reported as an error.
#
# From the mori-packaging root:
#
#   debian/ci/rename-static-check.sh
#
# Exits non-zero on the first rename that is incomplete, and names the file to fix.
set -Eeuo pipefail

pairs=debian/ci/rename-pairs.txt
[[ -s $pairs ]] || { echo "no $pairs" >&2; exit 1; }

fail=0
report() { printf 'FAIL %s: %s\n' "$1" "$2" >&2; fail=1; }

# owner <binary>: the packaging directory whose control declares it.
owner() {
  local dir
  for dir in debian/*/debian; do
    [[ -f $dir/control ]] || continue
    if grep -qx "Package: $1" "$dir/control"; then printf '%s\n' "$dir"; return 0; fi
  done
  return 1
}

while read -r oldpkg newpkg; do
  [[ -z "$oldpkg" || "$oldpkg" == \#* ]] && continue

  dir=$(owner "$newpkg") || { report "$newpkg" "no Package: stanza for it anywhere under debian/"; continue; }

  # A leftover file named after the old package is the empty-package defect: debhelper
  # reads debian/<name>.install and ignores debian/<old-name>.install without a word.
  for suffix in install install-arch-indep links triggers preinst postinst prerm postrm; do
    if [[ -e "$dir/$oldpkg.$suffix" && ! -e "$dir/$newpkg.$suffix" ]]; then
      # A maintainer script left under the old name is correct only when it belongs to the
      # transitional, which is itself named the old name - checked below.
      if [[ $suffix == install || $suffix == install-arch-indep || $suffix == links || $suffix == triggers ]]; then
        report "$newpkg" "$dir/$oldpkg.$suffix is named after the old package, so $newpkg installs no files"
      fi
    fi
  done

  # The other way a renamed package ends up owning nothing, and the one no leftover file names:
  # dh_auto_install installs into debian/<package> only while a source package has a single
  # binary stanza, and into debian/tmp from two onwards. A rename adds the transitional, which
  # is a second stanza, so the files land in debian/tmp and - with no .install to move them out
  # - the package is built owning nothing. Either it has its own install file, or its rules
  # names debian/<package> as the directory it fills.
  if [[ ! -e "$dir/$newpkg.install" && ! -e "$dir/$newpkg.install-arch-indep" ]] \
     && ! grep -q "debian/$newpkg" "$dir/rules" 2>/dev/null; then
    report "$newpkg" "$dir has no $newpkg.install and its rules never names debian/$newpkg, \
so the transitional's second stanza moves the install to debian/tmp and $newpkg owns nothing"
  fi

  # The relation fields that make the old name upgrade into the new one.
  for field in Provides Breaks Replaces; do
    if ! awk -v p="$newpkg" -v f="$field" '
        $0 ~ "^Package: " p "$" { inpkg = 1; next }
        /^Package: / { inpkg = 0 }
        inpkg && $0 ~ "^" f ": " { found = 1 }
        END { exit found ? 0 : 1 }' "$dir/control"; then
      report "$newpkg" "$dir/control: $newpkg has no $field for $oldpkg, so the rename has no migration metadata"
    fi
  done

  # The transitional is the part that actually runs on an existing system, and the part a
  # one-stanza rename omits. It must answer under the old name and depend on the new one.
  tdir=$(owner "$oldpkg") || { report "$oldpkg" "no transitional: nothing answers under the old name, so dist-upgrade migrates nothing"; continue; }
  if ! awk -v p="$oldpkg" -v n="$newpkg" '
      $0 ~ "^Package: " p "$" { inpkg = 1; next }
      /^Package: / { inpkg = 0 }
      inpkg && $0 ~ "^Depends: .*" n " " { found = 1 }
      END { exit found ? 0 : 1 }' "$tdir/control"; then
    report "$oldpkg" "$tdir/control: the transitional does not Depends on $newpkg"
  fi
  if ! awk -v p="$oldpkg" '
      $0 ~ "^Package: " p "$" { inpkg = 1; next }
      /^Package: / { inpkg = 0 }
      inpkg && $0 == "Section: oldlibs" { found = 1 }
      END { exit found ? 0 : 1 }' "$tdir/control"; then
    report "$oldpkg" "$tdir/control: the transitional is not in Section: oldlibs"
  fi

  # The transitional has to be empty on purpose. It owns no files and creates no diversion,
  # because the renamed package beside it already does both, and it installs at zero size so a
  # system can be moved off the old name without anything moving.
  #
  # A file named after the old package is not silently ignored here, the way the leftover above
  # is: the package exists, so debhelper reads $oldpkg.install and runs $oldpkg.preinst. The
  # build then succeeds and the result cannot be installed - which is what happened when the
  # wave left cutefish-desktop.install and cutefish-release.preinst behind. dpkg refused to
  # unpack the transitional over /etc/firefox/policies/policies.json, a file mori-desktop already
  # owned, and its preinst asked for a diversion mori-release's preinst had just taken, because
  # dpkg-divert allows exactly one owner per diverted path and a second --add is an error rather
  # than a second record. Only the postrm is legitimate, because that is what ends a diversion the
  # pre-rename package recorded on a system where the handover never ran.
  for suffix in install install-arch-indep links triggers preinst postinst prerm; do
    if [[ -e "$tdir/$oldpkg.$suffix" ]]; then
      report "$oldpkg" "$tdir/$oldpkg.$suffix makes the transitional own files or act on the \
filesystem; it must install at zero size beside $newpkg, and only $oldpkg.postrm belongs there"
    fi
  done

  # An old name must not survive as a dependency anywhere: it is either the transitional or
  # a package that cannot be satisfied once the wave is published.
  while IFS= read -r ref; do
    [[ "$ref" == "$tdir/control" ]] && continue
    report "$oldpkg" "$ref still names $oldpkg as a dependency; it belongs to this wave"
  done < <(grep -rl --include=control -E "(^|[ ,])$oldpkg([ ,]|$)" debian/*/debian/control || true)

  printf 'ok   %-24s -> %-22s %s\n' "$oldpkg" "$newpkg" "$dir/control"
done < "$pairs"

exit "$fail"
