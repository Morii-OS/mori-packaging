#!/usr/bin/env bash
# Refuses an artifact name that cannot expand in the job that uses it.
#
# WHY THIS EXISTS
#
# Run 52722713607 was the first run in which the Repository job reached a download by name, and it
# failed on the first one: "Unable to download artifact(s): Artifact not found for name: packages-".
# The step read `name: packages-${{ matrix.arch }}`, and the Repository job has no matrix - build
# and webkit fan out over one architecture and this job joins them back together. An expression with
# no context does not raise an error in Actions; it becomes the empty string, so the job asked for an
# artifact no job ever uploaded, under a name nobody could have typed.
#
# The failure was loud only because the name was wrong in a way the uploader noticed. The same class
# of mistake in a `path:` is silent: files land somewhere else, the next step finds an empty
# directory, and a pipeline reports success on a tree nobody indexed. That is how the two downloads
# behaved before they were given names at all (run 52713234212), and it is why the fix for that
# defect created this one.
#
# WHAT IT CHECKS
#
# For every job in every workflow, for every step that uses actions/upload-artifact or
# actions/download-artifact: no `${{ matrix.* }}` anywhere in that step's `with:` block, unless the
# job declares a matrix. Job-level conditionals, step display names and run bodies are left alone - a
# matrix reference in a display name is cosmetic, and this gate exists to keep artifact routing
# honest, not to police style.
#
# It reads the files as text rather than as YAML on purpose: PyYAML is not something these scripts
# assume, and a gate that dies with ImportError is a gate that gets deleted. The indentation grammar
# of a workflow file is small and fixed.
#
#   debian/ci/workflow-artifact-names.sh [TREE]
#
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
tree="${1:-$tree}"
[[ -d $tree/.github/workflows ]] || { echo "no workflow directory under $tree" >&2; exit 1; }

fail=0
bad() { printf 'FAIL  %s\n' "$*" >&2; fail=1; }
ok() { printf 'ok    %s\n' "$*"; }

mapfile -d '' -t workflows < <(
  find "$tree/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 \
    | LC_ALL=C sort -z)
(( ${#workflows[@]} > 0 )) || { echo "no workflow files under $tree/.github/workflows" >&2; exit 1; }

# scan <file>: one "<line>\t<job>\t<text>" per artifact reference that cannot expand.
scan() {
  python3 - "$1" <<'PYTHON'
import re, sys

lines = open(sys.argv[1], encoding='utf-8').read().split('\n')

def indent(text):
    return len(text) - len(text.lstrip(' '))

def code(line):
    return line.strip() != '' and not line.lstrip().startswith('#')

# 1. The jobs mapping, then one range per job key at one level in.
jobs, in_jobs, name, start = [], False, None, None
for n, line in enumerate(lines):
    if not code(line):
        continue
    if indent(line) == 0:
        if in_jobs and name is not None:
            jobs.append((name, start, n))
        in_jobs, name, start = (line.rstrip() == 'jobs:'), None, None
        continue
    if not in_jobs:
        continue
    if indent(line) == 2:
        if name is not None:
            jobs.append((name, start, n))
        m = re.match(r'^  ([A-Za-z0-9_.-]+):\s*(?:#.*)?$', line)
        name, start = (m.group(1), n) if m else (None, None)
if in_jobs and name is not None:
    jobs.append((name, start, len(lines)))

ARTIFACT = re.compile(r'^(-\s+)?uses:\s*actions/(upload|download)-artifact@')
STEP_ITEM = re.compile(r'^(\s*)-\s+\S')

problems = []
for job, start, end in jobs:
    body = lines[start:end]
    # A job that declares a matrix may name artifacts per architecture; that is the shape the
    # build, webkit and install jobs use, and it is not a defect.
    if any(re.match(r'^\s+matrix:', l) for l in body if code(l)):
        continue
    bounds = [i for i, l in enumerate(body) if STEP_ITEM.match(l) and indent(l) >= 4]
    for k, i in enumerate(bounds):
        block = body[i:(bounds[k + 1] if k + 1 < len(bounds) else len(body))]
        hit = next((j for j, l in enumerate(block) if ARTIFACT.match(l.strip()) or ARTIFACT.match(l)), None)
        if hit is None:
            continue
        # Keys of a step sit two columns past the dash, whether the step opened with "- name:" or
        # with "- uses:", so the with: block is looked for at the uses: line's own depth.
        u_ind = indent(block[hit]) + (2 if block[hit].lstrip().startswith('- ') else 0)
        w = next((j for j, l in enumerate(block[hit + 1:], hit + 1)
                  if indent(l) == u_ind and re.match(r'^\s*with:\s*(?:#.*)?$', l)), None)
        if w is None:
            continue
        for j in range(w + 1, len(block)):
            l = block[j]
            if not code(l):
                continue
            if indent(l) <= u_ind:
                break
            if 'matrix.' in l and '${{' in l:
                # start is the job's first line, i the step's offset inside it, j the offset inside
                # the step - the three add up to the line a person has to open.
                problems.append((start + i + j + 1, job, l.strip()))

for line, job, text in sorted(problems):
    print('%d\t%s\t%s' % (line, job, text))
PYTHON
}

total=0
for f in "${workflows[@]}"; do
  base=${f#"$tree"/}
  hits=$(scan "$f" || true)
  n=$(grep -cE 'uses: actions/(upload|download)-artifact' "$f" || true)
  total=$((total + ${n:-0}))
  if [[ -n $hits ]]; then
    while IFS=$'\t' read -r line job text; do
      bad "$base:$line  job '$job' declares no matrix, but its artifact step says: $text"
    done <<< "$hits"
  fi
done

if (( fail == 0 )); then
  ok "${#workflows[@]} workflows, $total artifact steps: every name and path can expand in the job that uses it"
fi

# ---- the negative test, without which the scan above proves nothing ----
# A checker that finds nothing and a checker that cannot find anything look identical from outside.
# So the exact defect this file exists to catch is written back into a copy of the real workflows and
# the copy is required to fail. Same shape as control-syntax-check.sh, whose first version read only
# the last stanza of each control file and passed a mutated mori-desktop.
if (( fail == 0 )); then
  probe=$(mktemp -d "${TMPDIR:-/tmp}/mori-workflow-probe.XXXXXX")
  trap 'rm -rf "$probe"' EXIT
  mkdir -p "$probe/.github/workflows"
  for f in "${workflows[@]}"; do cp "$f" "$probe/.github/workflows/"; done
  injected=false
  for f in "$probe"/.github/workflows/*.yml "$probe"/.github/workflows/*.yaml; do
    [[ -f $f ]] || continue
    if python3 - "$f" <<'PYTHON'
import re, sys

path = sys.argv[1]
lines = open(path, encoding='utf-8').read().split('\n')

def indent(t):
    return len(t) - len(t.lstrip(' '))

# Find the first artifact with: block that belongs to a job with no matrix, and put the defect there.
in_jobs, name, start = False, None, None
jobs, ranges = [], {}
for n, line in enumerate(lines):
    if line.strip() == '' or line.lstrip().startswith('#'):
        continue
    if indent(line) == 0:
        if in_jobs and name:
            ranges[name] = (start, n)
        in_jobs, name, start = line.rstrip() == 'jobs:', None, None
        continue
    if not in_jobs or indent(line) != 2:
        continue
    if name:
        ranges[name] = (start, n)
    m = re.match(r'^  ([A-Za-z0-9_.-]+):\s*(?:#.*)?$', line)
    name, start = (m.group(1), n) if m else (None, None)
if in_jobs and name:
    ranges[name] = (start, len(lines))

for job, (a, b) in ranges.items():
    body = lines[a:b]
    if any(re.match(r'^\s+matrix:', l) for l in body if l.strip() and not l.lstrip().startswith('#')):
        continue
    for i, l in enumerate(body):
        if re.match(r'^\s*name:\s*(packages|webkit)-\S*\s*$', l):
            body[i] = re.sub(r'(name:\s*(?:packages|webkit)-)\S*', r'\1${{ matrix.arch }}', l, count=1)
            lines[a:a + len(body)] = body
            open(path, 'w', encoding='utf-8').write('\n'.join(lines))
            sys.exit(0)
sys.exit(1)
PYTHON
    then injected=true; probe_file=$f; break; fi
  done
  if ! $injected; then
    bad "negative test: no artifact name was found in a job without a matrix, so the defect could not be written back"
  elif [[ -n "$(scan "$probe_file")" ]]; then
    ok "negative test: the injected matrix reference was caught in $(basename "$probe_file")"
  else
    bad "negative test: the injected 'matrix.arch' artifact name was not caught, so this check cannot be trusted"
  fi
fi

exit "$fail"
