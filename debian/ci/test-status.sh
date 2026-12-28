#!/usr/bin/env bash
# Writes the job summary line that says what this build tested — which for most
# of these packages is nothing.
#
# Usage: test-status.sh [project …]
#
# Every rule here is read out of `debian/<project>/debian/rules`, so the
# statement cannot drift from the packaging: a project that starts running its
# tests loses its line in this report by itself. Three things can be true of a
# package build and they are different claims — the tests were not compiled
# (`-DBUILD_TESTING=OFF`), they were compiled and not run (`override_dh_auto_test:`
# with nothing under it), or they ran. `dh_auto_test` being wrapped in
# `dbus-run-session` is a run; `DEB_BUILD_OPTIONS=nocheck` being honoured is a
# run unless the caller asked not to test.
#
# This step never changes the outcome of the job. It says what happened, because
# a successful `dpkg-buildpackage` is not evidence that a test passed.
set -Eeuo pipefail

cd "$(dirname "$0")/../.."

out="${GITHUB_STEP_SUMMARY:-/dev/stdout}"

if [[ $# -gt 0 ]]; then
  projects=("$@")
else
  projects=()
  for dir in debian/*/debian/rules; do
    [[ -f "$dir" ]] || continue
    projects+=("$(basename "$(dirname "$(dirname "$dir")")")")
  done
fi

not_compiled=()
emptied=()
default_step=()
ran=()

for project in "${projects[@]}"; do
  rules="debian/$project/debian/rules"
  if [[ ! -f "$rules" ]]; then
    # No rules file is not the same as a package that skips its tests: a
    # documented gap has no build to describe.
    continue
  fi

  testing=$(awk '/-DBUILD_TESTING=ON/{print "on"; exit} /-DBUILD_TESTING=OFF/{print "off"; exit}' "$rules")
  if grep -q '^override_dh_auto_test:' "$rules"; then
    target=yes
  else
    target=no
  fi

  # The recipe of override_dh_auto_test, if it has one: tab lines, including any
  # under a Makefile conditional, up to the next target.
  body=$(awk '
    /^override_dh_auto_test:/ {inside = 1; next}
    inside && /^[[:space:]]*$/ {next}
    inside && /^(ifeq|ifneq|ifdef|ifndef|else[[:space:]]|endif)/ {next}
    inside && /^\t/ {sub(/^\t/, ""); print; next}
    inside {exit}
  ' "$rules")

  # A recipe that is only a shell no-op has not tested anything either.
  [[ -n "${body//[[:space:]:]/}" ]] || body=

  if [[ -n "$body" ]]; then
    ran+=("$project")
  elif [[ "$testing" == off ]]; then
    not_compiled+=("$project")
  elif [[ "$target" == yes ]]; then
    emptied+=("$project")
  else
    default_step+=("$project")
  fi
done

list() {
  local item
  for item in "$@"; do
    printf -- '- `%s`\n' "$item"
  done
}

{
  echo "### What this build tested"
  echo
  if [[ ${#not_compiled[@]} -gt 0 ]]; then
    echo "**Compiled, not tested** — configured with \`-DBUILD_TESTING=OFF\`, so the tests are not"
    echo "even built:"
    list "${not_compiled[@]}"
    echo
  fi
  if [[ ${#emptied[@]} -gt 0 ]]; then
    echo "**Compiled, not tested** — \`override_dh_auto_test:\` has no recipe, so whatever the build"
    echo "configured, the package check ran nothing:"
    list "${emptied[@]}"
    echo
  fi
  if [[ ${#default_step[@]} -gt 0 ]]; then
    echo "**No test override in this packaging** — debhelper's default \`dh_auto_test\` runs, which"
    echo "for a data package is nothing and for the rest is whatever upstream's own build system"
    echo "registers as a test. The step log is the evidence, not this line:"
    list "${default_step[@]}"
    echo
  fi
  if [[ ${#ran[@]} -gt 0 ]]; then
    echo "**Tested during the package build** — \`override_dh_auto_test:\` has a recipe:"
    list "${ran[@]}"
    echo
  fi
  echo "The suites themselves run in each component's own pipeline: the \`Build and test\` step of"
  echo "\`Morii-OS/.github/.github/workflows/build-component.yml\`, whose \`ci/build.sh\` runs every"
  echo "CTest directory as an unprivileged user with a private \`XDG_RUNTIME_DIR\` inside"
  echo "\`dbus-run-session\`, and writes JUnit beside each build tree so the number of tests that"
  echo "actually ran is reported rather than a green tick standing in for a suite that never started."
  echo "Packaging keeps the switch off for the reason its own rules file gives — \`cutefish-framework\`'s"
  echo "client tests 'own well-known names on private buses and run PipeWire and WirePlumber; they run"
  echo "in development builds, not in the package build'. So an artifact from this job is compiled and"
  echo "installed, **not tested**."
} >> "$out"

# The same text on the log, because a summary is easy to link past.
if [[ "$out" != /dev/stdout ]]; then
  sed -n '/### What this build tested/,$p' "$out"
fi
exit 0
