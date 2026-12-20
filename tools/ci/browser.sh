#!/usr/bin/env bash
# Thin WebDriver orchestration only. The existing browser suite owns assertions.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."

work="$PWD/.cache/agent-work/ci"
mkdir -p "$work/tmp" "$work/reports"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" XDG_CACHE_HOME="$work/tmp"
report=$(mktemp -d "$work/reports/browser.XXXXXXXX")
printf 'Browser diagnostics: %s\n' "$report"
printf '{"result":"running"}\n' >"$report/run.json"

server_pid='' driver_pid='' request_pid='' session='' endpoint='' run_work=''
# Launchers run in their own sessions so compiler/browser descendants are owned.
# Signal every session before waiting, then force termination after two seconds.
stop_owned_processes() {
  local pid attempt running stopped=0
  for pid in "$request_pid" "$driver_pid" "$server_pid"; do
    [[ -n "$pid" ]] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  for ((attempt=0; attempt<20; attempt++)); do
    running=0
    for pid in "$request_pid" "$driver_pid" "$server_pid"; do
      [[ -n "$pid" ]] || continue
      if kill -0 -- "-$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null; then running=1; fi
    done
    ((running)) || break
    sleep 0.1
  done
  for pid in "$request_pid" "$driver_pid" "$server_pid"; do
    [[ -n "$pid" ]] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  # Only call wait after the direct child has exited; even an unkillable process
  # cannot turn cleanup into an unbounded wait. Group zombies are left to init.
  for ((attempt=0; attempt<20; attempt++)); do
    running=0
    for pid in "$request_pid" "$driver_pid" "$server_pid"; do
      [[ -n "$pid" ]] || continue
      if kill -0 "$pid" 2>/dev/null; then running=1; fi
    done
    ((running)) || break
    sleep 0.1
  done
  for pid in "$request_pid" "$driver_pid" "$server_pid"; do
    [[ -n "$pid" ]] || continue
    if kill -0 "$pid" 2>/dev/null; then
      printf 'Could not stop owned process %s. Retained workspace: %s\n' "$pid" "$run_work" >&2
      stopped=1
    else
      wait "$pid" 2>/dev/null || true
    fi
  done
  return "$stopped"
}
cleanup() {
  local result=$? outcome=failed
  trap - EXIT
  trap '' INT TERM
  if [[ -n "$session" && -z "$request_pid" ]]; then
    curl --silent --show-error --noproxy '*' --max-time 1 -X DELETE \
      "$endpoint/session/$session" >/dev/null 2>&1 || true
  fi
  if stop_owned_processes; then
    if [[ -n "$run_work" ]]; then rm -rf -- "$run_work"; fi
  elif ((result == 0)); then result=1
  fi
  if ((result == 0)); then outcome=passed
  elif ((result == 130 || result == 143)); then outcome=cancelled
  fi
  printf '{"result":"%s","exitCode":%d}\n' "$outcome" "$result" >"$report/run.json"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

browser_timeout=${SOURCEGROVE_BROWSER_TIMEOUT_SECONDS:-240}
if [[ ! "$browser_timeout" =~ ^[1-9][0-9]{0,2}$ ]] || ((browser_timeout > 240)); then
  echo 'SOURCEGROVE_BROWSER_TIMEOUT_SECONDS must be an integer from 1 to 240.' >&2
  exit 1
fi

driver="${CHROMEWEBDRIVER:+$CHROMEWEBDRIVER/chromedriver}"
driver="${driver:-chromedriver}"
chrome="${CHROME_BIN:-$(command -v google-chrome || command -v chromium || true)}"
command -v "$driver" >/dev/null || { echo 'ChromeDriver is required; no tools were installed.' >&2; exit 1; }
[[ -n "$chrome" && -x "$chrome" ]] || { echo 'Chrome is required; no tools were installed.' >&2; exit 1; }
command -v setsid >/dev/null || { echo 'The Linux runner requires setsid.' >&2; exit 1; }

# A unique profile prevents reading personal browser data or reusing test state.
run_work=$(mktemp -d "$work/browser.XXXXXXXX")
profile="$run_work/profile"

"$chrome" --version | tee "$report/chrome-version.log"
"$driver" --version | tee "$report/driver-version.log"
# Track compilation separately so cancellation terminates its descendants.
setsid odin build build.odin -file -vet -warnings-as-errors -out:"$run_work/sourcegrove-ci" &
server_pid=$!
wait "$server_pid"
server_pid=''
setsid "$run_work/sourcegrove-ci" test-browser >"$report/preview.log" 2>&1 &
server_pid=$!
url=''
for ((attempt=0; attempt<120; attempt++)); do
  kill -0 "$server_pid" 2>/dev/null || { cat "$report/preview.log"; exit 1; }
  url=$(sed -n 's|^Open \(http://127\.0\.0\.1:[0-9][0-9]*/tests/\)$|\1|p' "$report/preview.log")
  [[ -z "$url" ]] || break
  sleep 0.5
done
[[ -n "$url" ]] || { echo 'Test preview startup timed out.' >&2; exit 1; }

setsid "$driver" --port=0 --allowed-ips=127.0.0.1 >"$report/chromedriver.log" 2>&1 &
driver_pid=$!
port=''
for ((attempt=0; attempt<40; attempt++)); do
  kill -0 "$driver_pid" 2>/dev/null || { cat "$report/chromedriver.log"; exit 1; }
  port=$(sed -n 's/.*ChromeDriver was started successfully on port \([0-9][0-9]*\)\..*/\1/p' "$report/chromedriver.log")
  [[ -z "$port" ]] || break
  sleep 0.25
done
[[ -n "$port" ]] || { echo 'ChromeDriver startup timed out.' >&2; exit 1; }
endpoint="http://127.0.0.1:$port"

webdriver() {
  local method=$1 route=$2 payload=${3:-'{}'} maximum=${4:-30} code=0
  # Keep this function in the entry shell: command substitution or a pipeline
  # would hide request_pid and defer its signal traps until curl finished.
  setsid curl --fail-with-body --silent --show-error --noproxy '*' --max-time "$maximum" \
    -X "$method" -H 'Content-Type: application/json' --data "$payload" "$endpoint$route" \
    >"$report/webdriver-response.json" 2>>"$report/webdriver-error.log" &
  request_pid=$!
  wait "$request_pid" || code=$?
  request_pid=''
  if ((code != 0)); then
    cat "$report/webdriver-error.log" "$report/webdriver-response.json" >&2
    return 1
  fi
  # Slurp to evaluate even an empty body on jq 1.6, and reject JSON streams:
  # every WebDriver reply must contain exactly one top-level object.
  if ! jq -se 'length == 1 and (.[0] | type == "object" and has("value") and (.value | type != "object" or (has("error") | not)))' "$report/webdriver-response.json" >/dev/null; then
    echo 'Invalid WebDriver response; retained webdriver-response.json.' >&2
    return 1
  fi
}
capabilities=$(jq -nc --arg binary "$chrome" --arg profile "--user-data-dir=$profile" \
  '{capabilities:{alwaysMatch:{browserName:"chrome","goog:chromeOptions":{binary:$binary,args:["--headless=new","--incognito","--no-first-run","--no-default-browser-check","--window-size=1280,1000",$profile]}}}}')
webdriver POST /session "$capabilities"
cp -- "$report/webdriver-response.json" "$report/session.json"
session=$(jq -er '.value.sessionId | select(type == "string" and length > 0)' "$report/session.json")
webdriver POST "/session/$session/timeouts" '{"pageLoad":30000,"script":30000}'
webdriver POST "/session/$session/url" "$(jq -nc --arg url "$url" '{url:$url}')"

execute() { webdriver POST "/session/$session/execute/sync" "$(jq -nc --arg script "$1" '{script:$script,args:[]}')" "${2:-30}"; }
execute 'const button=document.getElementById("run"); if(!button || typeof button.onclick!=="function") throw Error("Browser suite did not load"); button.click(); return true;'

result='' previous_status=''
deadline=$((SECONDS + browser_timeout))
while ((SECONDS < deadline)); do
  maximum=$((deadline - SECONDS))
  if ((maximum <= 0)); then break; fi
  if ((maximum > 30)); then maximum=30; fi
  if ! execute 'return {result:document.documentElement.dataset.result || "",status:document.getElementById("status").textContent,checks:[...document.querySelectorAll("#results li")].map(row=>({text:row.textContent,failed:row.classList.contains("failed")}))};' "$maximum"; then
    if ((SECONDS >= deadline)); then echo "Browser suite timed out after $browser_timeout seconds; retained the last valid results." >&2; fi
    exit 1
  fi
  if ! jq -e '.value | (.result == "" or .result == "passed" or .result == "failed") and (.status | type == "string") and (.checks | type == "array" and all((.text | type == "string") and (.failed | type == "boolean")))' "$report/webdriver-response.json" >/dev/null; then
    echo 'Invalid browser result; retained the previous browser.json and webdriver-response.json.' >&2
    exit 1
  fi
  # Publish only complete validated snapshots; a failed or cancelled request
  # must leave the previous checks intact. Both files are on the same filesystem.
  cp -- "$report/webdriver-response.json" "$run_work/browser.json"
  mv -- "$run_work/browser.json" "$report/browser.json"
  result=$(jq -r '.value.result' "$report/browser.json")
  status=$(jq -r '.value.status' "$report/browser.json")
  if [[ "$status" != "$previous_status" ]]; then printf '%s\n' "$status"; previous_status=$status; fi
  if ((SECONDS >= deadline)); then break; fi
  [[ -z "$result" ]] || break
  sleep 1
done
if ((SECONDS >= deadline)); then
  echo "Browser suite timed out after $browser_timeout seconds; retained the last valid results." >&2
  exit 1
fi
jq -r '.value.status, (.value.checks[].text)' "$report/browser.json"
webdriver GET "/session/$session/screenshot"
jq -er '.value' "$report/webdriver-response.json" | base64 --decode >"$report/browser.png"
if [[ "$result" != passed ]]; then echo 'Browser suite failed or timed out.' >&2; exit 1; fi
jq -e '.value.checks | length > 0 and all(.failed == false and (.text | startswith("PASS: ")))' "$report/browser.json" >/dev/null
