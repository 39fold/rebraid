#!/usr/bin/env bash
# Exercise the real runner with synthetic tools; no browser, sockets or compiler.
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
work="$PWD/.cache/agent-work/ci"
mkdir -p "$work/tmp" "$work/reports"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" XDG_CACHE_HOME="$work/tmp"
diagnostics=$(mktemp -d "$work/reports/runner-test.XXXXXXXX")
printf 'Runner regression diagnostics: %s\n' "$diagnostics"
printf '{"result":"running"}\n' >"$diagnostics/run.json"
fixture=$(mktemp -d "$work/runner-test.XXXXXXXX")
export CI_FIXTURE_ROOT="$fixture"
runner_pid=''
reports=()
fail() {
  printf 'FAIL: %s\n' "$*" | tee -a "$diagnostics/failure.log" >&2
  exit 1
}
on_error() {
  local code=$1 line=$2 command=$3
  trap - ERR
  printf 'FAIL: line %s: %s (exit %s)\n' "$line" "$command" "$code" | tee -a "$diagnostics/failure.log" >&2
  exit "$code"
}
cleanup() {
  local result=$? pid file attempt outcome=failed remove_fixture=1
  trap - EXIT ERR
  trap '' INT TERM
  if [[ -n "$runner_pid" ]]; then
    kill -TERM "$runner_pid" 2>/dev/null || true
    for ((attempt=0; attempt<120; attempt++)); do
      kill -0 "$runner_pid" 2>/dev/null || break
      sleep 0.05
    done
    kill -KILL "$runner_pid" 2>/dev/null || true
  fi
  for file in "$fixture"/*/*.ready; do
    [[ -f "$file" ]] || continue
    read -r pid _ <"$file"
    kill -KILL -- "-$pid" 2>/dev/null || true
  done
  if [[ -n "$runner_pid" ]]; then
    for ((attempt=0; attempt<40; attempt++)); do
      kill -0 "$runner_pid" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$runner_pid" 2>/dev/null; then
      printf 'Could not stop test runner %s; retained fixture: %s\n' "$runner_pid" "$fixture" >&2
      remove_fixture=0
      result=1
    else
      wait "$runner_pid" 2>/dev/null || true
    fi
  fi
  if ((result == 0)); then
    outcome=passed
    for file in "${reports[@]}"; do rm -rf -- "$file"; done
  elif ((result == 130 || result == 143)); then outcome=cancelled
  fi
  printf '{"result":"%s","exitCode":%d}\n' "$outcome" "$result" >"$diagnostics/run.json"
  # Logs already live in the uploaded directory. Only successful child reports
  # are disposable; failed assertions retain every collected browser report.
  if ((remove_fixture)); then rm -rf -- "$fixture"; fi
  exit "$result"
}
trap cleanup EXIT
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$fixture/bin"
cat >"$fixture/stubborn.sh" <<'SH'
stubborn() {
  trap '' TERM
  sleep 300 &
  local child=$!
  printf '%s %s\n' "$$" "$child" >"$CI_FIXTURE_CASE/$1.ready"
  wait "$child"
}
SH
cat >"$fixture/bin/odin" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$CI_FIXTURE_ROOT/stubborn.sh"
for argument in "$@"; do
  if [[ "$argument" == -out:* ]]; then
    output=${argument#-out:}
    printf '%s\n' "${output%/*}" >"$CI_FIXTURE_CASE/run-work"
    if [[ "$CI_FIXTURE_PHASE" == compiler ]]; then stubborn compiler; exit; fi
    cp "$CI_FIXTURE_ROOT/server" "$output"
    chmod +x "$output"
  fi
done
SH
cat >"$fixture/server" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$CI_FIXTURE_ROOT/stubborn.sh"
if [[ "$CI_FIXTURE_PHASE" != server ]]; then printf 'Open http://127.0.0.1:1/tests/\n'; fi
stubborn server
SH
cat >"$fixture/bin/chromedriver" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == --version ]]; then echo 'Synthetic ChromeDriver'; exit; fi
source "$CI_FIXTURE_ROOT/stubborn.sh"
if [[ "$CI_FIXTURE_PHASE" != driver ]]; then echo 'ChromeDriver was started successfully on port 1.'; fi
stubborn driver
SH
cat >"$fixture/bin/chrome" <<'SH'
#!/usr/bin/env bash
echo 'Synthetic Chrome'
SH
cat >"$fixture/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$CI_FIXTURE_ROOT/stubborn.sh"
route=${!#} payload='' maximum=''
while (($#)); do
  case "$1" in
    --data) payload=$2; shift;;
    --max-time) maximum=$2; shift;;
  esac
  shift
done
case "$route" in
  */session)
    if [[ "$CI_FIXTURE_PHASE" == session ]]; then stubborn session; fi
    if [[ "$CI_FIXTURE_PHASE" == empty-session ]]; then exit 0; fi
    echo '{"value":{"sessionId":"synthetic-session"}}';;
  */execute/sync)
    if [[ "$payload" == *'const button='* ]]; then echo '{"value":true}'; exit; fi
    if [[ "$CI_FIXTURE_PHASE" == poll && -f "$CI_FIXTURE_CASE/first-poll" ]]; then stubborn poll; fi
    printf '%s\n' "$maximum" >>"$CI_FIXTURE_CASE/poll-timeouts"
    if [[ "$CI_FIXTURE_PHASE" == deadline-slow ]]; then
      sleep 1
      echo '{"value":{"result":"","status":"Still running","checks":[]}}'
    elif [[ "$CI_FIXTURE_PHASE" == deadline-late ]]; then
      sleep 2
      echo '{"value":{"result":"passed","status":"Late pass","checks":[{"text":"PASS: late check","failed":false}]}}'
    elif [[ "$CI_FIXTURE_PHASE" == success || "$CI_FIXTURE_PHASE" == screenshot || "$CI_FIXTURE_PHASE" == empty-screenshot ]]; then
      echo '{"value":{"result":"passed","status":"PASS: synthetic check","checks":[{"text":"PASS: synthetic check","failed":false}]}}'
    elif [[ "$CI_FIXTURE_PHASE" == failed-check ]]; then
      echo '{"value":{"result":"failed","status":"STOPPED: synthetic check","checks":[{"text":"FAIL: synthetic check","failed":true}]}}'
    elif [[ "$CI_FIXTURE_PHASE" == inconsistent-pass ]]; then
      echo '{"value":{"result":"passed","status":"PASS: inconsistent","checks":[{"text":"FAIL: synthetic check","failed":true}]}}'
    elif [[ ! -f "$CI_FIXTURE_CASE/first-poll" ]]; then
      echo '{"value":{"result":"","status":"Running second check","checks":[{"text":"PASS: first completed check","failed":false}]}}' | tee "$CI_FIXTURE_CASE/first-poll"
    else
      case "$CI_FIXTURE_PHASE" in
        transport) echo '{"value":{"error":"unknown error","message":"Synthetic transport failure"}}'; exit 22;;
        malformed) printf '{"value":';;
        empty) exit 0;;
        whitespace) printf ' \t\r\n';;
        multiple) printf '%s\n' '{"value":{"result":"","status":"Still running","checks":[]}}' '{"value":{"result":"","status":"Still running","checks":[]}}';;
        non-object) echo '[]';;
        protocol) echo '{"value":{"error":"unknown error","message":"Synthetic protocol failure"}}';;
        invalid-result) echo '{"value":{"result":"passed","status":"Invalid checks","checks":null}}';;
        deadline-request) sleep "$maximum"; echo 'Synthetic request timeout' >&2; exit 28;;
        *) echo 'Unexpected fixture phase' >&2; exit 1;;
      esac
    fi;;
  */screenshot)
    if [[ "$CI_FIXTURE_PHASE" == screenshot ]]; then stubborn screenshot; fi
    if [[ "$CI_FIXTURE_PHASE" == empty-screenshot ]]; then exit 0; fi
    echo '{"value":"c3ludGhldGljIHNjcmVlbnNob3Q="}';;
  *) echo '{"value":null}';;
esac
SH
chmod +x "$fixture/bin/odin" "$fixture/bin/chromedriver" "$fixture/bin/chrome" "$fixture/bin/curl" "$fixture/server"

read_report() {
  local report
  report=$(sed -n 's/^Browser diagnostics: //p' "$1")
  [[ "$report" == "$work/reports/browser."* && -d "$report" ]] || fail "Expected a fresh browser report directory; observed [$report] in $1"
  reports+=("$report")
  printf '%s\n' "$report" >>"$diagnostics/browser-reports.txt"
  current_report=$report
}

assert_stopped() {
  local state parent child pid process_state run_work
  for state in "$CI_FIXTURE_CASE"/*.ready; do
    [[ -f "$state" ]] || continue
    read -r parent child <"$state"
    for pid in "$parent" "$child"; do
      # A killed orphan can await init's reap; it must never remain executable.
      process_state=$(ps -o stat= -p "$pid" || true)
      [[ -z "$process_state" || "$process_state" == Z* ]] || fail "$CI_FIXTURE_PHASE: expected stopped process $pid; observed state [$process_state]"
    done
  done
  if [[ -f "$CI_FIXTURE_CASE/run-work" ]]; then
    run_work=$(cat "$CI_FIXTURE_CASE/run-work")
    [[ ! -e "$run_work" ]] || fail "$CI_FIXTURE_PHASE: expected workspace removal; observed $run_work"
  fi
}

# An early dependency failure must get its own failed summary, without changing
# a preceding successful run or inheriting its browser result/screenshot.
prior=$(mktemp -d "$work/reports/browser.XXXXXXXX")
reports+=("$prior")
printf '%s\n' "$prior" >>"$diagnostics/browser-reports.txt"
printf '{"result":"passed"}\n' >"$prior/run.json"
printf '{"value":{"result":"passed"}}\n' >"$prior/browser.json"
printf 'prior screenshot\n' >"$prior/browser.png"
if CHROME_BIN="$fixture/bin/chrome" CHROMEWEBDRIVER="$fixture/missing" \
  bash tools/ci/browser.sh >"$diagnostics/missing.log" 2>&1; then
  fail 'Missing driver: expected nonzero exit; observed 0'
fi
read_report "$diagnostics/missing.log"
[[ "$current_report" != "$prior" ]] || fail "Startup failure: expected a fresh report; observed reuse of $prior"
for artifact in browser.json browser.png; do
  [[ ! -e "$current_report/$artifact" ]] || fail "Startup failure: expected no $artifact; observed $current_report/$artifact"
done
jq -e '.result == "failed" and .exitCode == 1' "$current_report/run.json" >/dev/null \
  || fail "Startup failure: expected failed/exit 1; observed $(cat "$current_report/run.json")"
jq -e '.result == "passed"' "$prior/run.json" >/dev/null \
  || fail "Prior summary: expected passed; observed $(cat "$prior/run.json")"
jq -e '.value.result == "passed"' "$prior/browser.json" >/dev/null \
  || fail "Prior browser result: expected passed; observed $(cat "$prior/browser.json")"
prior_screenshot=$(cat "$prior/browser.png")
[[ "$prior_screenshot" == 'prior screenshot' ]] || fail "Prior screenshot: expected [prior screenshot]; observed [$prior_screenshot]"
echo 'PASS: startup failure has fresh diagnostics and preserves earlier evidence'

export CHROME_BIN="$fixture/bin/chrome" CHROMEWEBDRIVER="$fixture/bin"
export PATH="$fixture/bin:$PATH"
export REBRAID_BROWSER_TIMEOUT_SECONDS=240
for signal in INT TERM; do
for phase in compiler server driver session poll screenshot; do
  export CI_FIXTURE_PHASE="$phase"
  export CI_FIXTURE_CASE="$fixture/$phase-$signal"
  mkdir -p "$CI_FIXTURE_CASE"
  # Background Bash normally inherits SIGINT ignored. Reset it before exec so
  # this exercises the foreground entry-process signal used by GitHub Actions.
  env --default-signal=INT bash tools/ci/browser.sh >"$diagnostics/$phase-$signal.log" 2>&1 &
  runner_pid=$!
  for ((attempt=0; attempt<100; attempt++)); do
    [[ ! -f "$CI_FIXTURE_CASE/$phase.ready" ]] || break
    kill -0 "$runner_pid" 2>/dev/null || fail "$phase/$signal: runner exited before fixture readiness; see $diagnostics/$phase-$signal.log"
    sleep 0.05
  done
  [[ -f "$CI_FIXTURE_CASE/$phase.ready" ]] || fail "$phase/$signal: expected fixture readiness within five seconds; observed no marker"
  read_report "$diagnostics/$phase-$signal.log"
  kill -s "$signal" "$runner_pid"
  for ((attempt=0; attempt<120; attempt++)); do
    kill -0 "$runner_pid" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$runner_pid" 2>/dev/null; then fail "$phase/$signal: expected cleanup within six seconds; observed live runner $runner_pid"; fi
  code=0
  wait "$runner_pid" || code=$?
  runner_pid=''
  expected=143
  if [[ "$signal" == INT ]]; then expected=130; fi
  [[ "$code" == "$expected" ]] || fail "$phase/$signal: expected exit $expected; observed $code"
  jq -e --argjson expected "$expected" '.result == "cancelled" and .exitCode == $expected' "$current_report/run.json" >/dev/null \
    || fail "$phase/$signal: expected cancelled/exit $expected; observed $(cat "$current_report/run.json")"
  assert_stopped
  if [[ "$phase" == poll ]]; then
    cmp "$CI_FIXTURE_CASE/first-poll" "$current_report/browser.json" || fail "$phase/$signal: cancelled request lost the previous browser results"
  fi
  echo "PASS: $phase/$signal cancellation stops TERM-ignoring processes and descendants"
done
done

# Exercise the complete WebDriver path, preserving prior checks on transport,
# protocol and result failures. These stubs never open a socket or a browser.
for phase in success transport malformed protocol invalid-result empty whitespace multiple non-object empty-session empty-screenshot failed-check inconsistent-pass deadline-slow deadline-request deadline-late; do
  export CI_FIXTURE_PHASE="$phase"
  export CI_FIXTURE_CASE="$fixture/$phase"
  export REBRAID_BROWSER_TIMEOUT_SECONDS=240
  case "$phase" in
    deadline-slow|deadline-request) export REBRAID_BROWSER_TIMEOUT_SECONDS=3;;
    deadline-late) export REBRAID_BROWSER_TIMEOUT_SECONDS=1;;
  esac
  mkdir -p "$CI_FIXTURE_CASE"
  bash tools/ci/browser.sh >"$diagnostics/$phase.log" 2>&1 &
  runner_pid=$!
  for ((attempt=0; attempt<160; attempt++)); do
    kill -0 "$runner_pid" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$runner_pid" 2>/dev/null; then fail "$phase: expected completion within eight seconds; observed live runner $runner_pid"; fi
  code=0
  wait "$runner_pid" || code=$?
  runner_pid=''
  read_report "$diagnostics/$phase.log"
  expected=1 outcome=failed
  if [[ "$phase" == success ]]; then expected=0; outcome=passed; fi
  [[ "$code" == "$expected" ]] || fail "$phase: expected exit $expected; observed $code"
  jq -e --arg outcome "$outcome" --argjson code "$expected" '.result == $outcome and .exitCode == $code' "$current_report/run.json" >/dev/null \
    || fail "$phase: incorrect run summary"
  assert_stopped
  case "$phase" in
    success)
      jq -e '.value.result == "passed" and (.value.checks | length == 1)' "$current_report/browser.json" >/dev/null
      [[ "$(cat "$current_report/browser.png")" == 'synthetic screenshot' ]] || fail 'Success: screenshot was not decoded';;
    transport|malformed|protocol|invalid-result|empty|whitespace|multiple|non-object|deadline-request)
      cmp "$CI_FIXTURE_CASE/first-poll" "$current_report/browser.json" || fail "$phase: lost the previous browser results"
      [[ -e "$current_report/webdriver-response.json" && -e "$current_report/webdriver-error.log" ]] || fail "$phase: missing request diagnostics";;
    failed-check|inconsistent-pass)
      jq -e '.value.checks[0].failed == true' "$current_report/browser.json" >/dev/null;;
  esac
  case "$phase" in
    transport|protocol) jq -e '.value.error == "unknown error"' "$current_report/webdriver-response.json" >/dev/null;;
    malformed) [[ "$(cat "$current_report/webdriver-response.json")" == '{"value":' ]] || fail 'Malformed response was not retained';;
    invalid-result) jq -e '.value.checks == null' "$current_report/webdriver-response.json" >/dev/null;;
    empty|empty-session|empty-screenshot) [[ ! -s "$current_report/webdriver-response.json" ]] || fail "$phase: expected the empty response to be retained";;
    whitespace)
      [[ -s "$current_report/webdriver-response.json" && -z "$(tr -d '[:space:]' <"$current_report/webdriver-response.json")" ]] || fail 'Whitespace response was not retained';;
    multiple) jq -se 'length == 2' "$current_report/webdriver-response.json" >/dev/null;;
    non-object) jq -e 'type == "array"' "$current_report/webdriver-response.json" >/dev/null;;
    deadline-request) grep -q 'Synthetic request timeout' "$current_report/webdriver-error.log";;
  esac
  case "$phase" in
    empty|whitespace|multiple|non-object|empty-session|empty-screenshot)
      grep -q 'Invalid WebDriver response' "$diagnostics/$phase.log" || fail "$phase: response was not rejected at the WebDriver boundary";;
  esac
  if [[ "$phase" == empty-session ]]; then
    [[ ! -e "$current_report/session.json" && ! -e "$current_report/browser.json" && ! -e "$CI_FIXTURE_CASE/first-poll" ]] \
      || fail 'Empty session: runner continued after the invalid response'
  elif [[ "$phase" == empty-screenshot ]]; then
    jq -e '.value.result == "passed"' "$current_report/browser.json" >/dev/null
    [[ ! -e "$current_report/browser.png" ]] || fail 'Empty screenshot: runner created an invalid image'
  fi
  if [[ "$phase" == deadline-* ]]; then
    grep -q 'Browser suite timed out' "$diagnostics/$phase.log" || fail "$phase: missing deadline failure"
    [[ -s "$CI_FIXTURE_CASE/poll-timeouts" ]] || fail "$phase: no polling request was exercised"
    while read -r maximum; do
      if ! [[ "$maximum" =~ ^[1-9][0-9]*$ ]] ||
        ((maximum > REBRAID_BROWSER_TIMEOUT_SECONDS)); then
        fail "$phase: request timeout $maximum exceeded the remaining budget"
      fi
    done <"$CI_FIXTURE_CASE/poll-timeouts"
    if [[ "$phase" == deadline-request ]]; then
      mapfile -t request_limits <"$CI_FIXTURE_CASE/poll-timeouts"
      ((${#request_limits[@]} >= 2 && request_limits[1] < request_limits[0])) \
        || fail "$phase: the second request did not receive the reduced remaining budget"
    fi
  fi
  echo "PASS: $phase validates results, diagnostics and bounded completion"
done

for value in 0 241 invalid; do
  code=0
  REBRAID_BROWSER_TIMEOUT_SECONDS="$value" bash tools/ci/browser.sh >"$diagnostics/invalid-timeout-$value.log" 2>&1 || code=$?
  [[ "$code" == 1 ]] || fail "Timeout $value: expected refusal; observed exit $code"
  read_report "$diagnostics/invalid-timeout-$value.log"
  jq -e '.result == "failed" and .exitCode == 1' "$current_report/run.json" >/dev/null
  grep -q 'REBRAID_BROWSER_TIMEOUT_SECONDS must be an integer from 1 to 240' "$diagnostics/invalid-timeout-$value.log"
  echo "PASS: invalid timeout $value refuses before launching tools"
done
