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
# Each ruby call passes -E UTF-8, because a runner with a C locale makes Ruby
# read files as US-ASCII and a non-ASCII byte then raises ArgumentError.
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
  ruby -E UTF-8 -ryaml -e '
    doc = YAML.load_file(ARGV[0])
    step = doc.dig("runs", "steps").find { |s| s["name"] == ARGV[1] }
    abort "no #{ARGV[1]} step" unless step
    print step["run"]
  ' "${action}" "$1"
}
step_script "Run gitleaks" >"${scratch}/gitleaks-step.sh"
step_script "TruffleHog scan" >"${scratch}/trufflehog-step.sh"
step_script "Resolve gitleaks config" >"${scratch}/resolve-step.sh"

# render <src> <dst> <gitleaks-config> <extra_paths> <trufflehog-args>: fills
# the step's input expressions with the given text, as a runner does, and
# fails if any expression is left.
render() {
  # shellcheck disable=SC2016 # Ruby source with literal Actions expressions
  ruby -E UTF-8 -e '
    text = STDIN.read
    text = text.gsub("${{ inputs.gitleaks-config }}", ARGV[0])
    text = text.gsub("${{ inputs.extra_paths }}", ARGV[1])
    text = text.gsub("${{ inputs.trufflehog-args }}", ARGV[2])
    abort "unrendered expression" if text.include?("${{")
    print text
  ' -- "$3" "$4" "$5" <"$1" >"$2"
}
# TRACE=1 runs a step with xtrace inherited through SHELLOPTS.
TRACE=""
trace_env() { if [[ -n ${TRACE} ]]; then printf 'SHELLOPTS=xtrace'; else printf 'NO_TRACE=1'; fi; }

# Active (non-comment) lines of a script.
active() { grep -v -E '^[[:space:]]*(#|$)' "$1" || true; }

# Static: one ARGS line with full redaction, one gitleaks call that drops the
# scanner's own output.
args_lines="$(active "${scratch}/gitleaks-step.sh" | grep -c -E '^[[:space:]]*ARGS=\(' || true)"
args_redact="$(active "${scratch}/gitleaks-step.sh" | grep -E '^[[:space:]]*ARGS=\(' | grep -c -E '[[:space:]]--redact(=100)?[[:space:]]' || true)"
calls="$(active "${scratch}/gitleaks-step.sh" | grep -c -E '(^|[;&|(])[[:space:]]*gitleaks[[:space:]]' || true)"
# shellcheck disable=SC2016 # the literal text of the call
dropped="$(active "${scratch}/gitleaks-step.sh" | grep -c -E '^[[:space:]]*gitleaks "\$\{ARGS\[@\]\}" 2> >\(awk .*\) >/dev/null$' || true)"
check "$(verdict test "${args_lines}" -eq 1 -a "${args_redact}" -eq 1)" "Run gitleaks has one ARGS line, with --redact at 100 percent"
check "$(verdict test "${calls}" -eq 1 -a "${dropped}" -eq 1)" "Run gitleaks calls gitleaks once and drops its stdout and stderr"
if grep -q -F 'steps.' "${scratch}/gitleaks-step.sh"; then
  check false "Run gitleaks reads no step output"
else
  check true "Run gitleaks reads no step output"
fi
for step in gitleaks-step trufflehog-step resolve-step; do
  if [[ "$(active "${scratch}/${step}.sh" | head -n 1)" == *"set +x"* ]]; then
    check true "${step} turns tracing off first"
  else
    check false "${step} turns tracing off first"
  fi
done

# Static: every direct gitleaks scan in the Justfile carries --redact.
scan_re='(^|[[:space:]])gitleaks[[:space:]]+(detect|git|dir|protect|stdin)([[:space:]]|$)'
justfile_scans="$(grep -c -E "${scan_re}" "${root}/Justfile" || true)"
justfile_redacted="$(grep -E "${scan_re}" "${root}/Justfile" | grep -c -E '[[:space:]]--redact(=100)?([[:space:]]|$)' || true)"
check "$(verdict test "${justfile_scans}" -gt 0 -a "${justfile_scans}" -eq "${justfile_redacted}")" "all ${justfile_scans} Justfile gitleaks scans carry --redact"
# Static: a gitleaks scan in a recipe that `just check` runs withholds the
# scanner's output, since that log may be read by others.
# shellcheck disable=SC2016 # Ruby source
check_scans="$(
  ruby -E UTF-8 -e '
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

# run_step <label> <dir> <config> [extra_paths]: runs the real Run gitleaks
# script in <dir> with the gitleaks-config and extra_paths inputs set, the way
# a runner does (bash -e -o pipefail). Writes <label>.log, <label>.out and
# <label>.sum, and uses <label>.tmp as RUNNER_TEMP. Returns the exit code.
run_step() {
  local label="$1" dir="$2" config="$3" extra="${4:-}" rc=0
  render "${scratch}/gitleaks-step.sh" "${scratch}/${label}.sh" "${config}" "${extra}" ""
  mkdir -p "${scratch}/${label}.tmp"
  : >"${scratch}/${label}.out"
  : >"${scratch}/${label}.sum"
  (
    cd "${dir}"
    env PATH="${GL_SHIM:-${scratch}/shim}:${PATH}" RUNNER_TEMP="${scratch}/${label}.tmp" \
      GITHUB_OUTPUT="${scratch}/${label}.out" GITHUB_STEP_SUMMARY="${scratch}/${label}.sum" \
      "$(trace_env)" \
      bash --noprofile --norc -e -o pipefail "${scratch}/${label}.sh"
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
# step_clean <label>: no run of a token in the run's log, output and summary,
# and nothing left in its RUNNER_TEMP.
step_clean() {
  no_token_in "${scratch}/$1.log" "${scratch}/$1.out" "${scratch}/$1.sum" && empty_dir "${scratch}/$1.tmp"
}
count_of() { sed -n 's/^findings_count=//p' "${scratch}/$1.out"; }

# Findings: exit 1, count 3, nothing printed or left behind.
rc=0
run_step leaks "${tree}" "${scratch}/rules.toml" || rc=$?
check "$(verdict test "${rc}" -eq 1)" "step exits 1 on the planted findings (got ${rc})"
# 4 findings: the three tokens in settings.txt and the raw token that the
# ignore file itself holds, which a working-tree scan reads as a file.
got="$(sed -n 's/^findings_count=//p' "${scratch}/leaks.out")"
check "$(verdict test "${got}" = 4)" "step outputs findings_count=4 (got ${got:-none})"
check "$(verdict grep -q '::warning::gitleaks reported 4 finding(s). Their values are withheld' "${scratch}/leaks.log")" "step warns with the count and says the values are withheld"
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
check "$(verdict test "${rc}" -eq 1)" "with a caller GITLEAKS_CONFIG the step exits 1 (got ${rc})"
check "$(verdict test "$(count_of native)" = 4)" "a caller's GITLEAKS_CONFIG applies when no config resolves (got $(count_of native))"
check "$(verdict step_clean native)" "with a caller GITLEAKS_CONFIG nothing prints and nothing is left"

# A config found through a wildcard in extra_paths applies, and the matched
# directory name, which holds a token, never prints.
tree_glob="${scratch}/tree-glob"
mkdir -p "${tree_glob}"
cp "${tree}/settings.txt" "${tree}/.gitleaksignore" "${tree_glob}/"
glob_dir="${tree_glob}/cfg_$(head -n 1 "${scratch}/tokens.txt")"
mkdir -p "${glob_dir}"
cp "${scratch}/rules.toml" "${glob_dir}/.gitleaks.toml"
unset glob_dir
rc=0
TRACE=1
run_step glob "${tree_glob}" .gitleaks.toml 'missing cfg_*' || rc=$?
TRACE=""
check "$(verdict test "${rc}" -eq 1)" "with a wildcard config the step exits 1 (got ${rc})"
check "$(verdict test "$(count_of glob)" = 4)" "a config found through a wildcard applies (got $(count_of glob))"
check "$(verdict step_clean glob)" "with a wildcard config and inherited tracing nothing prints and nothing is left"
check "$(verdict grep -q '::notice::gitleaks using a repository config file' "${scratch}/glob.log")" "with a wildcard config the step notes that a repository config is used"

# Each caller input expands once: text with a side effect runs once.
mkdir -p "${tree_glob}/rules"
cp "${scratch}/rules.toml" "${tree_glob}/rules/.gitleaks.toml"
: >"${scratch}/expansions"
rc=0
# shellcheck disable=SC2016 # literal caller text under test
COUNT_FILE="${scratch}/expansions" run_step once "${tree_glob}" '$(printf c >>"$COUNT_FILE")missing.toml' '$(printf e >>"$COUNT_FILE"; echo rules)' || rc=$?
check "$(verdict test "$(cat "${scratch}/expansions")" = ce)" "gitleaks-config and extra_paths each expand once ($(cat "${scratch}/expansions"))"
check "$(verdict test "${rc}" -eq 1 -a "$(count_of once)" = 4)" "a config found through an expanded extra path applies (exit ${rc}, count $(count_of once))"
check "$(verdict step_clean once)" "expanding the config inputs once prints nothing and leaves nothing"

# Caller config text that names an unset variable fails the step, as the
# resolver's nounset did on main, instead of dropping the config.
rc=0
# shellcheck disable=SC2016 # literal caller text under test
run_step unset "${tree_glob}" '$SELFTEST_UNSET_DIR/.gitleaks.toml' '' || rc=$?
check "$(verdict test "${rc}" -ne 0 -a "${rc}" -ne 3)" "config text with an unset variable fails the step (exit ${rc})"
check "$(verdict step_clean unset)" "config text with an unset variable prints nothing and leaves nothing"

# A quoted extra path with a space resolves as on main.
mkdir -p "${tree_glob}/security configs"
cp "${scratch}/rules.toml" "${tree_glob}/security configs/gitleaks.toml"
rc=0
run_step quoted "${tree_glob}" missing.toml 'missing "security configs"' || rc=$?
check "$(verdict test "${rc}" -eq 1 -a "$(count_of quoted)" = 4)" "a quoted extra path with a space resolves (exit ${rc}, count $(count_of quoted))"
check "$(verdict step_clean quoted)" "a quoted extra path prints nothing and leaves nothing"

# The caller's config text expands before the step sets variables of its
# own: a gitleaks-config of $work/.gitleaks.toml with work set by the caller
# still selects the caller's rules.
mkdir -p "${tree_glob}/rules"
cp "${scratch}/rules.toml" "${tree_glob}/rules/.gitleaks.toml"
rc=0
# shellcheck disable=SC2016 # literal caller text under test
work=rules run_step workvar "${tree_glob}" '$work/.gitleaks.toml' '' || rc=$?
check "$(verdict test "${rc}" -eq 1 -a "$(count_of workvar)" = 4)" "caller config text expands before the step's own variables (exit ${rc}, count $(count_of workvar))"
check "$(verdict step_clean workvar)" "caller config text with a variable prints nothing and leaves nothing"

# A matched directory name holding shell substitution text is data, not
# code: the path stays in a variable and is never put back into script text.
tree_subst="${scratch}/tree-subst"
mkdir -p "${tree_subst}"
cp "${tree}/settings.txt" "${tree}/.gitleaksignore" "${tree_subst}/"
# shellcheck disable=SC2016 # literal substitution text in a directory name
subst_dir="${tree_subst}/"'cfg_$(cat settings.txt >&2)'
mkdir -p "${subst_dir}"
cp "${scratch}/rules.toml" "${subst_dir}/.gitleaks.toml"
rc=0
run_step subst "${tree_subst}" .gitleaks.toml 'cfg_*' || rc=$?
check "$(verdict test "${rc}" -eq 1 -a "$(count_of subst)" = 4)" "a directory name with substitution text is used as a path (exit ${rc}, count $(count_of subst))"
check "$(verdict step_clean subst)" "a directory name with substitution text runs nothing and prints nothing"

# A failed history read: the real gitleaks outside a Git repository logs an
# error line and exits 0. The step must warn without printing the line.
mkdir -p "${scratch}/plain"
rc=0
GL_SHIM="${scratch}/plain" run_step nogit "${tree}" "" "" || rc=$?
check "$(verdict test "${rc}" -eq 0)" "a failed history read keeps exit 0 (exit ${rc})"
check "$(verdict grep -q '::warning::gitleaks found no findings but logged' "${scratch}/nogit.log")" "a failed history read warns that the scan may be incomplete"
check "$(verdict step_clean nogit)" "a failed history read prints nothing and leaves nothing"

# A scan error after findings: a stand-in gitleaks writes a partial count of
# 2, logs a token and exits 1. The count survives and nothing prints.
mkdir -p "${scratch}/fake"
cat >"${scratch}/fake/gitleaks" <<'FAKE'
#!/usr/bin/env bash
prev=""
for word in "$@"; do
  if [[ ${prev} == --report-path ]]; then printf '2\n' >"${word}"; fi
  prev="${word}"
done
printf 'ERR scan failed near %s\n' "$(head -n 1 "${FAKE_TOKENS}")" >&2
exit 1
FAKE
chmod 0755 "${scratch}/fake/gitleaks"
rc=0
FAKE_TOKENS="${scratch}/tokens.txt" GL_SHIM="${scratch}/fake" run_step partial "${tree}" "" "" || rc=$?
check "$(verdict test "${rc}" -eq 1 -a "$(count_of partial)" = 2)" "a scan error keeps its status and the partial count (exit ${rc}, count $(count_of partial))"
check "$(verdict grep -q '::error::gitleaks exited 1 before it finished, after 2 finding' "${scratch}/partial.log")" "a scan error reports the partial count"
check "$(verdict step_clean partial)" "a scan error after findings prints nothing and leaves nothing"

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
# A token on stderr and on stdout comes first, before any argument check,
# so a step that lets either stream reach the log fails the test whatever
# the shim does next.
token="$(head -n 1 "${SHIM_TOKENS}")"
printf 'level=info found %s\n' "${token}" >&2
printf 'Raw result: %s\n' "${token}"
# A --max-depth other than 2 means the args expanded twice: 97.
prev=""
for word in "$@"; do
  if [[ ${prev} == --max-depth && ${word} != 2 ]]; then exit 97; fi
  prev="${word}"
done
# The step must ask for --fail, or the shim refuses with 99.
args=" $* "
if [[ ${args} != *" --fail "* ]]; then exit 99; fi
# TruffleHog refuses a repeated flag, so the shim does too, with 98.
json=0
for word in "$@"; do [[ ${word} == --json ]] && json=$((json + 1)); done
if [[ ${json} -gt 1 ]]; then exit 98; fi
if [[ ${SHIM_RC} == 183 ]]; then printf 'Found verified result\nRaw result: %s\n' "${token}"; fi
if [[ -n ${SHIM_ERROR} ]]; then printf '2026-01-01T00:00:00Z\terror\tsource failed near %s\n' "${token}" >&2; fi
if [[ -n ${SHIM_PARTIAL:-} ]]; then printf 'Raw result: %s' "${token}"; fi
exit "${SHIM_RC}"
SHIM
chmod 0755 "${scratch}/th-shim/trufflehog"
# run_th <label> <shim status> [error] [partial] [args]: runs the real
# TruffleHog scan script with its own log, step output, summary and
# RUNNER_TEMP, and with trufflehog-args set to [args] (default
# --only-verified) both in the script text and in env, as a runner does.
# With "error", the shim also logs an error line on stderr. With "partial",
# it ends stdout in the middle of a JSON line, as a killed scanner would.
run_th() {
  local label="$1" th_args="${5:---only-verified}" rc=0
  render "${scratch}/trufflehog-step.sh" "${scratch}/${label}.sh" "" "" "${th_args}"
  mkdir -p "${scratch}/${label}.tmp"
  : >"${scratch}/${label}.out"
  : >"${scratch}/${label}.sum"
  (
    cd "${tree}"
    env PATH="${scratch}/th-shim:${PATH}" SHIM_RC="$2" SHIM_ERROR="${3:-}" SHIM_PARTIAL="${4:-}" SHIM_DEPTH=2 \
      SHIM_TOKENS="${scratch}/tokens.txt" GITHUB_WORKSPACE="${tree}" \
      RUNNER_TEMP="${scratch}/${label}.tmp" GITHUB_OUTPUT="${scratch}/${label}.out" \
      GITHUB_STEP_SUMMARY="${scratch}/${label}.sum" "$(trace_env)" \
      bash --noprofile --norc -e -o pipefail "${scratch}/${label}.sh"
  ) >"${scratch}/${label}.log" 2>&1 || rc=$?
  return "${rc}"
}
th_clean() {
  no_token_in "${scratch}/$1.log" "${scratch}/$1.out" "${scratch}/$1.sum" && empty_dir "${scratch}/$1.tmp"
}
rc=0
TRACE=1
run_th th-found 183 || rc=$?
TRACE=""
check "$(verdict test "${rc}" -eq 1)" "TruffleHog results fail the step (exit ${rc})"
check "$(verdict grep -q 'TruffleHog reported findings' "${scratch}/th-found.log")" "TruffleHog step reports that results were found"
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
rc=0
run_th th-json 183 "" "" "--only-verified --json" || rc=$?
check "$(verdict test "${rc}" -eq 1)" "caller args that hold --json still work (exit ${rc})"
check "$(verdict th_clean th-json)" "caller args with --json leave no run of a token and nothing in RUNNER_TEMP"
rc=0
run_th th-json-quoted 183 "" "" '--only-verified "--json"' || rc=$?
check "$(verdict test "${rc}" -eq 1)" "caller args with a quoted --json still work (exit ${rc})"
check "$(verdict th_clean th-json-quoted)" "caller args with a quoted --json leave no run of a token and nothing in RUNNER_TEMP"
# trufflehog-args expands once, as on main: an arithmetic side effect in the
# args reaches the scanner unchanged.
rc=0
# shellcheck disable=SC2016 # literal caller text under test
run_th th-once 0 "" "" '--max-depth "$((SHIM_DEPTH--))"' || rc=$?
check "$(verdict test "${rc}" -eq 0)" "trufflehog-args expands once (exit ${rc})"
check "$(verdict th_clean th-once)" "trufflehog-args expanding once leaves no run of a token and nothing in RUNNER_TEMP"
# A YAML block scalar leaves a trailing newline in trufflehog-args, which
# ends the scanner command early. Its output must stay inside the group.
rc=0
run_th th-newline 183 error "" $'--only-verified\n' || rc=$?
check "$(verdict test "${rc}" -ne 0)" "trufflehog-args with a trailing newline fails the step (exit ${rc})"
check "$(verdict th_clean th-newline)" "trufflehog-args with a trailing newline prints nothing and leaves nothing"

# Resolve gitleaks config no longer expands the caller's inputs: Run
# gitleaks does, once.
if grep -q -F 'inputs.' "${scratch}/resolve-step.sh"; then
  check false "Resolve gitleaks config expands no caller input"
else
  check true "Resolve gitleaks config expands no caller input"
fi

# Control: the step's old command line prints the shim's token.
(cd "${tree}" && env PATH="${scratch}/th-shim:${PATH}" SHIM_RC=183 SHIM_TOKENS="${scratch}/tokens.txt" \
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
