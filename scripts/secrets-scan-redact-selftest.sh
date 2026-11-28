#!/usr/bin/env bash
# TIN-8953 self-test: the secrets-scan composite must never print a finding.
#
# Anyone with read access to a calling repository can open its job logs, so the
# "Run gitleaks" step of .github/actions/secrets-scan/action.yml must not write
# a finding value there. This test reads that step's exact ARGS line, plants
# random fake tokens in a scratch directory and runs gitleaks with those
# arguments. The tokens are one GitHub-style token (a default rule) and a
# primary and auxiliary pair for a composite rule, because gitleaks 8.30.1
# prints a composite rule's Required field unredacted under --verbose.
#
# It passes only when:
#
#   1. the step runs gitleaks once, with that ARGS line, only appends --config
#      to it, and removes its report after the scan,
#   2. the arguments carry --redact and no --verbose,
#   3. gitleaks reports the planted findings (exit 1, report entries),
#   4. no 8-character run of any planted token appears in the log or the
#      report, and
#   5. a control run with the arguments the step used before this fix
#      (--verbose, no --redact) does print one, which proves the check in 4
#      can see a leak.
#
# The scan adds --no-git and --config for the scratch rules. --no-git reads the
# planted file from the working tree, so the test needs no commit, no signing
# key and no commit hooks. Gitleaks formats and redacts findings the same way
# for a directory scan and a history scan.
#
# The tokens are random at run time, so no token-shaped literal lives in this
# file. The scans write to files in the scratch directory, and the test prints
# only verdicts and counts.
#
# A static check also requires --redact on every direct gitleaks scan in the
# Justfile.
#
# Needs gitleaks 8.30.1 or later, jq and ruby. No network.
#
# Run: bash scripts/secrets-scan-redact-selftest.sh
# Wired into `just check` via `secrets-scan-redact-selftest`.

set -euo pipefail
set +x

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
action="${root}/.github/actions/secrets-scan/action.yml"

for tool in gitleaks jq ruby; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "ERROR: ${tool} not on PATH" >&2
    exit 2
  fi
done

pass=0
fail=0
check() {
  if [[ $1 == true ]]; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "$2"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$2"
  fi
}

# How the "Run gitleaks" step uses ARGS, and the ARGS line itself.
# shellcheck disable=SC2016 # Ruby source, expanded by Ruby, not the shell
step_report="$(
  ruby -ryaml -e '
    doc = YAML.load_file(ARGV[0])
    step = doc.dig("runs", "steps").find { |s| s["name"] == "Run gitleaks" }
    abort "no Run gitleaks step" unless step
    lines = step["run"].lines.map(&:strip).reject { |l| l.empty? || l.start_with?("#") }
    args = lines.each_index.select { |i| lines[i].start_with?("ARGS=(") }
    # A gitleaks command: at the start of a line, after env assignments, or
    # after ; & | ( . An echo that names gitleaks is not a call.
    calls = lines.each_index.select do |i|
      lines[i].match?(/\A(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*gitleaks(\s|\z)/) ||
        lines[i].match?(/[;&|(]\s*gitleaks(\s|\z)/)
    end
    appends = lines.select { |l| l.start_with?("ARGS+=") }
    removes = lines.each_index.select { |i| lines[i] == %q{rm -f "$report"} }
    one = args.length == 1 && calls.length == 1
    puts "runs_args=#{one && lines[calls.first] == %q{gitleaks "${ARGS[@]}"} && args.first < calls.first}"
    puts "appends_only_config=#{appends.all? { |l| l.start_with?("ARGS+=(--config ") }}"
    puts "report_removed=#{one && removes.any? { |i| i > calls.first }}"
    puts "args_line=#{args.length == 1 ? lines[args.first] : ""}"
  ' "${action}"
)"
field() { printf '%s\n' "${step_report}" | sed -n "s/^$1=//p"; }

check "$(field runs_args)" "Run gitleaks builds one ARGS line and runs gitleaks once with it"
check "$(field appends_only_config)" "Run gitleaks only appends --config to ARGS"
check "$(field report_removed)" "Run gitleaks removes its report after the scan"
args_line="$(field args_line)"
# shellcheck disable=SC2016 # the literal text of the ARGS line
if [[ ${args_line} == *'--report-path "$report"'* ]]; then
  check true "Run gitleaks ARGS writes its report to \"\$report\""
else
  check false "Run gitleaks ARGS writes its report to \"\$report\""
fi

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT
report="${scratch}/report.json"

expand_args() {
  # shellcheck disable=SC2034 # read by the eval below
  local report="$1"
  eval "${args_line}"
  printf '%s\0' "${ARGS[@]}"
}
action_args=()
if [[ ${args_line} == 'ARGS=('* ]]; then
  mapfile -d '' action_args < <(expand_args "${report}")
fi

has_word() {
  local want="$1" word
  shift
  for word in "$@"; do
    [[ ${word} == "${want}" || ${word} == "${want}="* ]] && return 0
  done
  return 1
}
if has_word --redact "${action_args[@]}"; then
  check true "Run gitleaks ARGS carries --redact"
else
  check false "Run gitleaks ARGS carries --redact"
fi
if has_word --verbose "${action_args[@]}" || has_word -v "${action_args[@]}"; then
  check false "Run gitleaks ARGS leaves out --verbose"
else
  check true "Run gitleaks ARGS leaves out --verbose"
fi

# Every direct gitleaks scan in the Justfile also redacts.
justfile_scans=0
justfile_unredacted=0
while IFS= read -r line; do
  justfile_scans=$((justfile_scans + 1))
  read -r -a words <<<"${line}"
  if ! has_word --redact "${words[@]}"; then
    justfile_unredacted=$((justfile_unredacted + 1))
  fi
done < <(grep -E '(^|[[:space:]])gitleaks[[:space:]]+(detect|git|dir|protect|stdin)([[:space:]]|$)' "${root}/Justfile" || true)
if [[ ${justfile_scans} -gt 0 && ${justfile_unredacted} -eq 0 ]]; then
  check true "all ${justfile_scans} Justfile gitleaks scans carry --redact"
else
  check false "Justfile gitleaks scans with --redact (${justfile_unredacted} of ${justfile_scans} without)"
fi

# Three random 36-character tokens, drawn at run time.
pool="$(head -c 8192 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
if [[ ${#pool} -lt 108 ]]; then
  echo "ERROR: could not draw enough random alphanumerics" >&2
  exit 2
fi
token_gh="${pool:0:36}"
token_primary="${pool:36:36}"
token_aux="${pool:72:36}"
unset pool

# Every 8-character run of each token, so a truncated print still matches.
windows="${scratch}/windows.txt"
for token in "${token_gh}" "${token_primary}" "${token_aux}"; do
  for ((i = 0; i + 8 <= ${#token}; i++)); do
    printf '%s\n' "${token:i:8}"
  done
done >"${windows}"

cat >"${scratch}/rules.toml" <<'TOML'
title = "secrets-scan redact self-test rules"

[extend]
useDefault = true

[[rules]]
id = "selftest-primary"
description = "Self-test composite rule, primary part"
regex = '''selftestprimary_[A-Za-z0-9]{36}'''
keywords = ["selftestprimary_"]

[[rules.required]]
id = "selftest-aux"
withinLines = 3

[[rules]]
id = "selftest-aux"
description = "Self-test composite rule, auxiliary part"
regex = '''selftestaux_[A-Za-z0-9]{36}'''
keywords = ["selftestaux_"]
TOML

tree="${scratch}/tree"
mkdir -p "${tree}"
{
  printf 'api_token = "ghp_%s"\n' "${token_gh}"
  printf 'primary = "selftestprimary_%s"\n' "${token_primary}"
  printf 'aux = "selftestaux_%s"\n' "${token_aux}"
} >"${tree}/settings.txt"
unset token token_gh token_primary token_aux

# run_scan <label> <args...>: runs gitleaks in the scratch tree and writes its
# combined output to ${scratch}/<label>.out. Returns the gitleaks exit code.
run_scan() {
  local label="$1"
  shift
  local rc=0
  (cd "${tree}" && gitleaks "$@") >"${scratch}/${label}.out" 2>&1 || rc=$?
  return "${rc}"
}
leaks() { grep -F -q -f "${windows}" "$1"; }

rc=0
run_scan redacted "${action_args[@]}" --no-git --config "${scratch}/rules.toml" || rc=$?

if [[ ${rc} -eq 1 ]]; then
  check true "gitleaks exits 1 on the planted findings"
else
  check false "gitleaks exits 1 on the planted findings (got ${rc})"
fi
count="$(jq 'length' "${report}" 2>/dev/null || echo 0)"
if [[ ${count} -ge 2 ]]; then
  check true "report holds ${count} findings"
else
  check false "report holds the planted findings (got ${count})"
fi
if grep -q 'leaks found' "${scratch}/redacted.out"; then
  check true "log output reports the leak count"
else
  check false "log output reports the leak count"
fi
if leaks "${scratch}/redacted.out"; then
  check false "log output holds no run of a planted token"
else
  check true "log output holds no run of a planted token"
fi
if [[ -f ${report} ]] && ! leaks "${report}"; then
  check true "report holds no run of a planted token"
else
  check false "report holds no run of a planted token"
fi

# Control: the arguments the step used before TIN-8953 must leak, or the two
# absence checks above prove nothing.
control_args=()
for word in "${action_args[@]}"; do
  case "${word}" in
    --redact | --redact=*) ;;
    "${report}") control_args+=("${scratch}/control-report.json") ;;
    *) control_args+=("${word}") ;;
  esac
done
run_scan control "${control_args[@]}" --verbose --no-git --config "${scratch}/rules.toml" || true
if leaks "${scratch}/control.out"; then
  check true "control run with --verbose and no --redact prints a planted token"
else
  check false "control run with --verbose and no --redact prints a planted token"
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[[ ${fail} -eq 0 ]]
