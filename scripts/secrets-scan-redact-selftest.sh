#!/usr/bin/env bash
# TIN-8953 self-test: the secrets-scan composite must never print a finding.
#
# The composite runs gitleaks with --verbose, which prints every finding into
# the job log. This test reads the exact ARGS line from the "Run gitleaks" step
# of .github/actions/secrets-scan/action.yml, plants a fake token in a scratch
# git repository and runs gitleaks with those arguments. It passes only when:
#
#   1. gitleaks reports the planted finding (exit 1, one report entry),
#   2. the output and the JSON report say REDACTED,
#   3. neither the output nor the report holds the planted value, and
#   4. a control run with --redact removed does hold it, which proves the
#      check in 3 can see a leak.
#
# The planted value is random at run time, so no token-shaped literal lives in
# this file. Nothing the scans print is echoed: output goes to files in the
# scratch directory and only counts are reported.
#
# A static check also requires --redact on every direct gitleaks scan in the
# Justfile.
#
# Needs gitleaks (>= 8.19, the first release with --redact as a percentage),
# git, jq and ruby. No network.
#
# Run: bash scripts/secrets-scan-redact-selftest.sh
# Wired into `just check` via `secrets-scan-redact-selftest`.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
action="${root}/.github/actions/secrets-scan/action.yml"

for tool in gitleaks git jq ruby; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "ERROR: ${tool} not on PATH" >&2
    exit 2
  fi
done

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  printf 'ok   %s\n' "$1"
}
bad() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$1"
}

# The single ARGS= line of the "Run gitleaks" step, as the composite runs it.
args_line="$(
  ruby -ryaml -e '
    doc = YAML.load_file(ARGV[0])
    step = doc.dig("runs", "steps").find { |s| s["name"] == "Run gitleaks" }
    abort "no Run gitleaks step" unless step
    lines = step["run"].lines.map(&:strip).select { |l| l.start_with?("ARGS=(") }
    abort "want exactly one ARGS=( line, got #{lines.length}" unless lines.length == 1
    puts lines.first
  ' "${action}"
)"

has_redact() {
  local word
  for word in "$@"; do
    case "${word}" in
      --redact | --redact=100) return 0 ;;
    esac
  done
  return 1
}

# The composite expands ARGS with "$report" bound to its report path.
# shellcheck disable=SC2016 # the literal text of the ARGS line
if [[ ${args_line} != *'--report-path "$report"'* ]]; then
  bad "Run gitleaks ARGS writes its report to \"\$report\""
fi

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

expand_args() {
  # shellcheck disable=SC2034 # read by the eval below
  local report="$1"
  eval "${args_line}"
  printf '%s\0' "${ARGS[@]}"
}

mapfile -d '' action_args < <(expand_args "${scratch}/report.json")
if has_redact "${action_args[@]}"; then
  ok "Run gitleaks ARGS carries --redact"
else
  bad "Run gitleaks ARGS carries --redact"
fi

# Every direct gitleaks scan in the Justfile also redacts.
justfile_scans=0
justfile_unredacted=0
while IFS= read -r line; do
  justfile_scans=$((justfile_scans + 1))
  read -r -a words <<<"${line}"
  if ! has_redact "${words[@]}"; then
    justfile_unredacted=$((justfile_unredacted + 1))
  fi
done < <(grep -E '(^|[[:space:]])gitleaks[[:space:]]+(detect|git|dir|protect|stdin)([[:space:]]|$)' "${root}/Justfile" || true)
if [[ ${justfile_scans} -gt 0 && ${justfile_unredacted} -eq 0 ]]; then
  ok "all ${justfile_scans} Justfile gitleaks scans carry --redact"
else
  bad "Justfile gitleaks scans without --redact: ${justfile_unredacted} of ${justfile_scans}"
fi

# Scratch repository with one planted fake GitHub token, 36 random
# alphanumerics after the prefix, made at run time.
repo="${scratch}/repo"
mkdir -p "${repo}"
suffix="$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
suffix="${suffix:0:36}"
if [[ ${#suffix} -ne 36 ]]; then
  echo "ERROR: could not draw 36 random alphanumerics" >&2
  exit 2
fi
planted="ghp_${suffix}"
printf 'api_token = "%s"\n' "${planted}" >"${repo}/settings.txt"
# The fixture commit is built with plumbing (write-tree, commit-tree), which
# runs no commit hooks and needs no signing key, so the test behaves the same
# on a runner and on a workstation whose hooks refuse unsigned commits. The
# repository is deleted on exit and never pushed.
git -C "${repo}" init --quiet
git -C "${repo}" add settings.txt
tree="$(git -C "${repo}" write-tree)"
commit="$(
  GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.invalid \
    GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.invalid \
    git -C "${repo}" commit-tree "${tree}" -m "plant fake token"
)"
git -C "${repo}" update-ref HEAD "${commit}"

# run_scan <label> <report path> <args...>: runs gitleaks in the repository,
# writes its combined output to ${scratch}/<label>.out and returns its exit.
run_scan() {
  local label="$1"
  shift
  local rc=0
  (cd "${repo}" && gitleaks "$@") >"${scratch}/${label}.out" 2>&1 || rc=$?
  return "${rc}"
}

rc=0
run_scan redacted "${action_args[@]}" || rc=$?
redacted_report="${scratch}/report.json"

if [[ ${rc} -eq 1 ]]; then
  ok "gitleaks exits 1 on the planted finding"
else
  bad "gitleaks exits 1 on the planted finding (got ${rc})"
fi
count="$(jq 'length' "${redacted_report}" 2>/dev/null || echo 0)"
if [[ ${count} -ge 1 ]]; then
  ok "report holds ${count} finding(s)"
else
  bad "report holds the planted finding (got ${count})"
fi
if grep -q 'REDACTED' "${scratch}/redacted.out"; then
  ok "log output says REDACTED"
else
  bad "log output says REDACTED"
fi
if [[ "$(jq -r '[.[].Secret] | all(. == "REDACTED")' "${redacted_report}" 2>/dev/null)" == "true" ]]; then
  ok "every report Secret is REDACTED"
else
  bad "every report Secret is REDACTED"
fi
if grep -F -q -- "${suffix}" "${scratch}/redacted.out"; then
  bad "log output does not hold the planted value"
else
  ok "log output does not hold the planted value"
fi
if grep -F -q -- "${suffix}" "${redacted_report}"; then
  bad "report does not hold the planted value"
else
  ok "report does not hold the planted value"
fi

# Control: the same arguments without --redact must leak the planted value,
# or the two absence checks above prove nothing.
control_args=()
for word in "${action_args[@]}"; do
  case "${word}" in
    --redact | --redact=100) ;;
    "${redacted_report}") control_args+=("${scratch}/control-report.json") ;;
    *) control_args+=("${word}") ;;
  esac
done
run_scan control "${control_args[@]}" || true
if grep -F -q -- "${suffix}" "${scratch}/control.out"; then
  ok "control run without --redact prints the planted value"
else
  bad "control run without --redact prints the planted value"
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[[ ${fail} -eq 0 ]]
