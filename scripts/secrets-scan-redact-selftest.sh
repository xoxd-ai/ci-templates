#!/usr/bin/env bash
# TIN-8953 self-test: the secrets-scan composite must never print a finding.
#
# Anyone with read access to a calling repository can open its job logs, so
# .github/actions/secrets-scan/action.yml must not write a finding value to
# the log, a step output, the step summary or a file left on the runner. This
# test runs the composite's real "Run gitleaks" step script against random
# fake tokens planted in a scratch directory:
#
#   - a GitHub-style token, caught by a default rule,
#   - a primary and auxiliary pair for a composite rule, because gitleaks
#     8.30.1 prints a composite rule's Required field unredacted under
#     --verbose, and
#   - a .gitleaksignore entry that holds a raw token, because gitleaks 8.30.1
#     prints a malformed ignore entry whole in a warning.
#
# It passes only when the step exits 1 with findings_count=4, no 6-character
# run of any token appears in the log, the step outputs or the summary, and
# the step leaves nothing in RUNNER_TEMP. A malformed config must fail the
# step without printing a token, and a clean tree must pass with a count of
# 0. A control run with the flags the step used before this fix (--verbose,
# a JSON report, no --redact) must print every token and report all three
# rule IDs, which proves the absence checks can see a leak.
#
# A gitleaks shim adds --no-git, so the step scans the planted file from the
# working tree. The test then needs no commit, no signing key and no commit
# hooks. Gitleaks formats findings the same way for a directory scan and a
# history scan.
#
# The real "TruffleHog scan" step script also runs, against a shim that
# prints a token on stdout and stderr, because a verified result needs a live
# credential. Static checks cover the rest: the gitleaks call carries
# --redact and drops the scanner's output, and every direct gitleaks scan in
# the Justfile carries --redact.
#
# The tokens are random at run time, so no token-shaped literal lives in this
# file. Every scan writes to files in the scratch directory, and the test
# prints only verdicts and counts.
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
real_gitleaks="$(command -v gitleaks)"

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
verdict() { if "$@"; then echo true; else echo false; fi; }

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

# The two scan steps' run scripts, exactly as the composite holds them.
step_script() {
  ruby -ryaml -e '
    doc = YAML.load_file(ARGV[0])
    step = doc.dig("runs", "steps").find { |s| s["name"] == ARGV[1] }
    abort "no #{ARGV[1]} step" unless step
    print step["run"]
  ' "${action}" "$1"
}
step_script "Run gitleaks" >"${scratch}/gitleaks-step.sh"
step_script "TruffleHog scan" >"${scratch}/trufflehog-step.sh"
step_script "Resolve gitleaks config" >"${scratch}/resolve-step.sh"

# Active (non-comment) lines of a script.
active() { grep -v -E '^[[:space:]]*(#|$)' "$1" || true; }

# Static: one ARGS line with full redaction, one gitleaks call that drops the
# scanner's own output.
args_lines="$(active "${scratch}/gitleaks-step.sh" | grep -c -E '^[[:space:]]*ARGS=\(' || true)"
args_redact="$(active "${scratch}/gitleaks-step.sh" | grep -E '^[[:space:]]*ARGS=\(' | grep -c -E '[[:space:]]--redact(=100)?[[:space:]]' || true)"
calls="$(active "${scratch}/gitleaks-step.sh" | grep -c -E '(^|[;&|(])[[:space:]]*gitleaks[[:space:]]' || true)"
# shellcheck disable=SC2016 # the literal text of the call
dropped="$(active "${scratch}/gitleaks-step.sh" | grep -c -F 'gitleaks "${ARGS[@]}" >/dev/null 2>&1' || true)"
check "$(verdict test "${args_lines}" -eq 1 -a "${args_redact}" -eq 1)" "Run gitleaks has one ARGS line, with --redact at 100 percent"
check "$(verdict test "${calls}" -eq 1 -a "${dropped}" -eq 1)" "Run gitleaks calls gitleaks once and drops its stdout and stderr"
# shellcheck disable=SC2016 # a literal Actions expression marker
if grep -q -F '${{' "${scratch}/gitleaks-step.sh"; then
  check false "Run gitleaks reads the config path from env, not from an expression"
else
  check true "Run gitleaks reads the config path from env, not from an expression"
fi

# Static: every direct gitleaks scan in the Justfile carries --redact.
scan_re='(^|[[:space:]])gitleaks[[:space:]]+(detect|git|dir|protect|stdin)([[:space:]]|$)'
justfile_scans="$(grep -c -E "${scan_re}" "${root}/Justfile" || true)"
justfile_redacted="$(grep -E "${scan_re}" "${root}/Justfile" | grep -c -E '[[:space:]]--redact(=100)?([[:space:]]|$)' || true)"
check "$(verdict test "${justfile_scans}" -gt 0 -a "${justfile_scans}" -eq "${justfile_redacted}")" "all ${justfile_scans} Justfile gitleaks scans carry --redact"
# Static: a gitleaks scan in a recipe that `just check` runs withholds the
# scanner's output, since that log may be read by others.
# shellcheck disable=SC2016 # Ruby source
check_scans="$(
  ruby -e '
    deps = []
    recipe = nil
    bad = 0
    total = 0
    lines = File.readlines(ARGV[0])
    lines.each { |l| deps = l.split(":", 2)[1].split if l.start_with?("check:") }
    lines.each do |l|
      if l =~ /\A([A-Za-z0-9_-]+)\s*:/
        recipe = $1
      elsif deps.include?(recipe) && l =~ /(\A|\s)gitleaks\s+(detect|git|dir|protect|stdin)(\s|\z)/
        total += 1
        bad += 1 unless l.include?(">/dev/null 2>&1")
      end
    end
    puts "#{total} #{bad}"
  ' "${root}/Justfile"
)"
read -r check_total check_bad <<<"${check_scans}"
check "$(verdict test "${check_total}" -gt 0 -a "${check_bad}" -eq 0)" "all ${check_total} gitleaks scans under just check withhold the scanner output"

# Three random 36-character tokens, drawn at run time.
pool="$(head -c 8192 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
if [[ ${#pool} -lt 108 ]]; then
  echo "ERROR: could not draw enough random alphanumerics" >&2
  exit 2
fi
printf '%s\n' "${pool:0:36}" "${pool:36:36}" "${pool:72:36}" >"${scratch}/tokens.txt"
unset pool

# Every 6-character run of each token, so a truncated print still matches.
while IFS= read -r token; do
  for ((i = 0; i + 6 <= ${#token}; i++)); do
    printf '%s\n' "${token:i:6}"
  done
done <"${scratch}/tokens.txt" >"${scratch}/windows.txt"
unset token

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
printf '[[rules]\nid = \n' >"${scratch}/broken.toml"

tree="${scratch}/tree"
mkdir -p "${tree}" "${scratch}/clean"
{
  IFS= read -r t1
  IFS= read -r t2
  IFS= read -r t3
  printf 'api_token = "ghp_%s"\n' "${t1}" >"${tree}/settings.txt"
  printf 'primary = "selftestprimary_%s"\n' "${t2}" >>"${tree}/settings.txt"
  printf 'aux = "selftestaux_%s"\n' "${t3}" >>"${tree}/settings.txt"
  printf 'ghp_%s\n' "${t1}" >"${tree}/.gitleaksignore"
} <"${scratch}/tokens.txt"
unset t1 t2 t3

# A gitleaks shim on PATH that adds --no-git, so the step scans the tree.
mkdir -p "${scratch}/shim"
printf '#!/usr/bin/env bash\nexec %q "$@" --no-git\n' "${real_gitleaks}" >"${scratch}/shim/gitleaks"
chmod 0755 "${scratch}/shim/gitleaks"

# run_step <label> <dir> <config>: runs the real Run gitleaks script in <dir>
# with SECRETS_SCAN_CONFIG set to <config>, the way a runner does
# (bash -e -o pipefail). Writes <label>.log, <label>.out and <label>.sum, and
# uses <label>.tmp as RUNNER_TEMP. Returns the step's exit code.
run_step() {
  local label="$1" dir="$2" config="$3" rc=0
  mkdir -p "${scratch}/${label}.tmp"
  : >"${scratch}/${label}.out"
  : >"${scratch}/${label}.sum"
  (
    cd "${dir}"
    env PATH="${scratch}/shim:${PATH}" RUNNER_TEMP="${scratch}/${label}.tmp" \
      GITHUB_OUTPUT="${scratch}/${label}.out" GITHUB_STEP_SUMMARY="${scratch}/${label}.sum" \
      SECRETS_SCAN_CONFIG="${config}" \
      bash --noprofile --norc -e -o pipefail "${scratch}/gitleaks-step.sh"
  ) >"${scratch}/${label}.log" 2>&1 || rc=$?
  return "${rc}"
}
# no_token_in <file...>: true when no file holds a 6-character run of a
# planted token. A missing or unreadable file counts as a failure.
no_token_in() {
  local f rc
  for f in "$@"; do
    rc=0
    grep -F -q -f "${scratch}/windows.txt" -- "${f}" || rc=$?
    [[ ${rc} -eq 1 ]] || return 1
  done
  return 0
}
empty_dir() { [[ -z "$(ls -A "$1")" ]]; }

# Findings: exit 1, count 3, nothing printed or left behind.
rc=0
run_step leaks "${tree}" "${scratch}/rules.toml" || rc=$?
check "$(verdict test "${rc}" -eq 1)" "step exits 1 on the planted findings (got ${rc})"
# 4 findings: the three tokens in settings.txt and the raw token that the
# ignore file itself holds, which a working-tree scan reads as a file.
got="$(sed -n 's/^findings_count=//p' "${scratch}/leaks.out")"
check "$(verdict test "${got}" = 4)" "step outputs findings_count=4 (got ${got:-none})"
check "$(verdict grep -q 'withheld' "${scratch}/leaks.log")" "step log says the values are withheld"
check "$(verdict no_token_in "${scratch}/leaks.log" "${scratch}/leaks.out" "${scratch}/leaks.sum")" "log, outputs and summary hold no run of a planted token"
check "$(verdict empty_dir "${scratch}/leaks.tmp")" "step leaves nothing in RUNNER_TEMP"

# Scan error: a malformed config fails the step and prints no token.
rc=0
run_step broken "${tree}" "${scratch}/broken.toml" || rc=$?
check "$(verdict test "${rc}" -ne 0)" "a malformed config fails the step (exit ${rc})"
check "$(verdict grep -q '::error::gitleaks exited' "${scratch}/broken.log")" "a scan error is reported as an error"
check "$(verdict no_token_in "${scratch}/broken.log" "${scratch}/broken.out" "${scratch}/broken.sum")" "a scan error prints no run of a planted token"
check "$(verdict empty_dir "${scratch}/broken.tmp")" "a scan error leaves nothing in RUNNER_TEMP"

# A caller's own GITLEAKS_CONFIG, read natively by gitleaks, still applies
# when no repository config resolves.
rc=0
GITLEAKS_CONFIG="${scratch}/rules.toml" run_step native "${tree}" "" || rc=$?
got_native="$(sed -n 's/^findings_count=//p' "${scratch}/native.out")"
check "$(verdict test "${got_native}" = 4)" "a caller's GITLEAKS_CONFIG applies when no config resolves (got ${got_native:-none})"

# A config path holding shell substitution text is data, not code.
rc=0
# shellcheck disable=SC2016 # literal substitution text under test
run_step subst "${tree}" '$(cat settings.txt >&2).toml' || rc=$?
check "$(verdict test "${rc}" -ne 0)" "a config path with substitution text fails as a missing file (exit ${rc})"
check "$(verdict no_token_in "${scratch}/subst.log" "${scratch}/subst.out" "${scratch}/subst.sum")" "a config path with substitution text prints no run of a planted token"

# Clean tree: exit 0, count 0.
rc=0
run_step clean "${scratch}/clean" "${scratch}/rules.toml" || rc=$?
check "$(verdict test "${rc}" -eq 0)" "a clean tree passes (exit ${rc})"
check "$(verdict grep -q -x 'findings_count=0' "${scratch}/clean.out")" "a clean tree outputs findings_count=0"
check "$(verdict no_token_in "${scratch}/clean.log" "${scratch}/clean.out" "${scratch}/clean.sum")" "a clean tree prints no run of a planted token"
check "$(verdict empty_dir "${scratch}/clean.tmp")" "a clean tree leaves nothing in RUNNER_TEMP"

# TruffleHog: a shim stands in for the scanner, since a verified result needs
# a live credential. It prints a token in a JSON result on stdout and in a log
# line on stderr, then exits with the status under test. The real TruffleHog
# scan step must report the count and the status and print no token.
mkdir -p "${scratch}/th-shim"
cat >"${scratch}/th-shim/trufflehog" <<'SHIM'
#!/usr/bin/env bash
# The step must ask for --fail and --json, or the shim refuses with 99.
# SHIM_LAX lets the control run use the old command line.
args=" $* "
if [[ -z ${SHIM_LAX:-} && (${args} != *" --fail "* || ${args} != *" --json "*) ]]; then exit 99; fi
token="$(head -n 1 "${SHIM_TOKENS}")"
if [[ ${SHIM_RC} == 183 ]]; then printf '{"Raw":"%s"}\n' "${token}"; fi
printf 'level=info found %s\n' "${token}" >&2
if [[ -n ${SHIM_ERROR} ]]; then printf '2026-01-01T00:00:00Z\terror\tsource failed near %s\n' "${token}" >&2; fi
if [[ -n ${SHIM_PARTIAL:-} ]]; then printf '{"Raw":"%s' "${token}"; fi
exit "${SHIM_RC}"
SHIM
chmod 0755 "${scratch}/th-shim/trufflehog"
# shellcheck disable=SC2016 # Ruby source and a literal Actions expression
ruby -e 'print STDIN.read.gsub("${{ inputs.trufflehog-args }}", "--only-verified")' \
  <"${scratch}/trufflehog-step.sh" >"${scratch}/th.sh"
# run_th <label> <shim status> [error] [partial]: runs the real TruffleHog
# scan script with its own log, step output, summary and RUNNER_TEMP. With
# "error", the shim also logs an error line on stderr. With "partial", it
# ends stdout in the middle of a JSON line, as a killed scanner would.
run_th() {
  local label="$1" rc=0
  mkdir -p "${scratch}/${label}.tmp"
  : >"${scratch}/${label}.out"
  : >"${scratch}/${label}.sum"
  (
    cd "${tree}"
    env PATH="${scratch}/th-shim:${PATH}" SHIM_RC="$2" SHIM_ERROR="${3:-}" SHIM_PARTIAL="${4:-}" \
      SHIM_TOKENS="${scratch}/tokens.txt" GITHUB_WORKSPACE="${tree}" \
      RUNNER_TEMP="${scratch}/${label}.tmp" GITHUB_OUTPUT="${scratch}/${label}.out" \
      GITHUB_STEP_SUMMARY="${scratch}/${label}.sum" \
      bash --noprofile --norc -e -o pipefail "${scratch}/th.sh"
  ) >"${scratch}/${label}.log" 2>&1 || rc=$?
  return "${rc}"
}
th_clean() {
  no_token_in "${scratch}/$1.log" "${scratch}/$1.out" "${scratch}/$1.sum" && empty_dir "${scratch}/$1.tmp"
}
rc=0
run_th th-found 183 || rc=$?
check "$(verdict test "${rc}" -eq 1)" "TruffleHog results fail the step (exit ${rc})"
check "$(verdict grep -q 'reported 1 result' "${scratch}/th-found.log")" "TruffleHog step reports the result count"
check "$(verdict th_clean th-found)" "TruffleHog results leave no run of a token and nothing in RUNNER_TEMP"
rc=0
run_th th-none 0 || rc=$?
check "$(verdict test "${rc}" -eq 0)" "TruffleHog with no results passes (exit ${rc})"
check "$(verdict grep -q 'TruffleHog: no results' "${scratch}/th-none.log")" "TruffleHog with no results says so"
check "$(verdict th_clean th-none)" "TruffleHog with no results leaves no run of a token and nothing in RUNNER_TEMP"
rc=0
run_th th-partial 0 error || rc=$?
check "$(verdict test "${rc}" -eq 0)" "TruffleHog with logged errors keeps exit 0 (exit ${rc})"
check "$(verdict grep -q '::warning::TruffleHog found no results but logged 1 error line' "${scratch}/th-partial.log")" "TruffleHog with logged errors warns that the scan may be incomplete"
check "$(verdict th_clean th-partial)" "TruffleHog with logged errors leaves no run of a token and nothing in RUNNER_TEMP"
rc=0
run_th th-error 2 || rc=$?
check "$(verdict test "${rc}" -eq 2)" "a TruffleHog error keeps its exit status (exit ${rc})"
check "$(verdict th_clean th-error)" "a TruffleHog error leaves no run of a token and nothing in RUNNER_TEMP"
rc=0
run_th th-killed 137 "" partial || rc=$?
check "$(verdict test "${rc}" -eq 137)" "a TruffleHog killed mid-line keeps its exit status (exit ${rc})"
check "$(verdict th_clean th-killed)" "a TruffleHog killed mid-line leaves no run of a token and nothing in RUNNER_TEMP"

# Resolver: extra_paths is taken literally. A wildcard must not pick up a
# directory whose name holds a token, and a literal directory still resolves.
work_tree="${scratch}/resolve-tree"
mkdir -p "${work_tree}/cfgdir"
: >"${work_tree}/cfgdir/.gitleaks.toml"
token_dir="${work_tree}/dir_$(head -n 1 "${scratch}/tokens.txt")"
mkdir -p "${token_dir}"
: >"${token_dir}/.gitleaks.toml"
unset token_dir
# run_resolve <label> <extra_paths>: runs the real resolver script.
run_resolve() {
  local rc=0
  : >"${scratch}/$1.out"
  : >"${scratch}/$1.sum"
  (
    cd "${work_tree}"
    env GITLEAKS_CONFIG_INPUT=.gitleaks.toml EXTRA_PATHS_INPUT="$2" \
      GITHUB_OUTPUT="${scratch}/$1.out" GITHUB_STEP_SUMMARY="${scratch}/$1.sum" \
      bash --noprofile --norc -e -o pipefail "${scratch}/resolve-step.sh"
  ) >"${scratch}/$1.log" 2>&1 || rc=$?
  return "${rc}"
}
# shellcheck disable=SC2016 # a literal Actions expression marker
if grep -q -F '${{' "${scratch}/resolve-step.sh"; then
  check false "Resolve gitleaks config reads its inputs from env, not from expressions"
else
  check true "Resolve gitleaks config reads its inputs from env, not from expressions"
fi
rc=0
run_resolve resolve-glob '*' || rc=$?
check "$(verdict test "${rc}" -eq 0)" "resolver with a wildcard exits 0 (exit ${rc})"
check "$(verdict test "$(cat "${scratch}/resolve-glob.out")" = 'config=')" "resolver takes a wildcard literally and outputs only an empty config"
check "$(verdict no_token_in "${scratch}/resolve-glob.log" "${scratch}/resolve-glob.out" "${scratch}/resolve-glob.sum")" "resolver with a wildcard prints no run of a planted token"
rc=0
run_resolve resolve-literal 'missing cfgdir' || rc=$?
check "$(verdict test "${rc}" -eq 0)" "resolver with a literal path exits 0 (exit ${rc})"
check "$(verdict test "$(cat "${scratch}/resolve-literal.out")" = 'config=cfgdir/.gitleaks.toml')" "resolver outputs only the config under a literal extra path"
check "$(verdict no_token_in "${scratch}/resolve-literal.log" "${scratch}/resolve-literal.out" "${scratch}/resolve-literal.sum")" "resolver with a literal path prints no run of a planted token"
rc=0
run_resolve resolve-lines $'missing\ncfgdir\n' || rc=$?
check "$(verdict test "$(cat "${scratch}/resolve-lines.out")" = 'config=cfgdir/.gitleaks.toml')" "resolver finds a config on the second line of a multi-line extra_paths (exit ${rc})"
# Control: the step's old command line prints the shim's token.
(cd "${tree}" && env PATH="${scratch}/th-shim:${PATH}" SHIM_RC=183 SHIM_LAX=1 SHIM_TOKENS="${scratch}/tokens.txt" \
  trufflehog --no-update git "file://${tree}" --only-verified --fail) >"${scratch}/th-control.log" 2>&1 || true
if no_token_in "${scratch}/th-control.log"; then
  check false "control TruffleHog run with the old command line prints the token"
else
  check true "control TruffleHog run with the old command line prints the token"
fi

# Control: the flags the step used before TIN-8953 must print every token and
# report all three rules, or the absence checks above prove nothing.
(cd "${tree}" && "${real_gitleaks}" detect --source . --verbose --report-format json \
  --report-path "${scratch}/control.json" --exit-code 1 --no-git \
  --config "${scratch}/rules.toml") >"${scratch}/control.log" 2>&1 || true
printed=0
while IFS= read -r token; do
  if grep -F -q -- "${token}" "${scratch}/control.log"; then
    printed=$((printed + 1))
  fi
done <"${scratch}/tokens.txt"
check "$(verdict test "${printed}" -eq 3)" "control run with the old flags prints all 3 planted tokens"
control_count="$(jq 'length' "${scratch}/control.json" 2>/dev/null || echo 0)"
check "$(verdict test "${control_count}" = "${got}")" "control report count matches the step count (${control_count})"
rules="$(jq -r '[.[].RuleID] | unique | join(",")' "${scratch}/control.json" 2>/dev/null || true)"
check "$(verdict test "${rules}" = "github-pat,selftest-aux,selftest-primary")" "control report names each planted rule (${rules})"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[[ ${fail} -eq 0 ]]
