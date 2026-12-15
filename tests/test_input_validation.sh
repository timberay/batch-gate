#!/bin/bash
# tests/test_input_validation.sh

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_ROOT/tests/test_helper.sh"
source "$PROJECT_ROOT/bin/common.sh"

PASS=0
FAIL=0

assert_pass() {
    local cmd="$1"
    local desc="$2"
    if eval "$cmd" >/dev/null 2>&1; then
        echo "[Pass] $desc"
        PASS=$((PASS + 1))
    else
        echo "[Fail] $desc (Expected success)"
        FAIL=$((FAIL + 1))
    fi
}

assert_fail() {
    local cmd="$1"
    local desc="$2"
    if ! eval "$cmd" >/dev/null 2>&1; then
        echo "[Pass] $desc"
        PASS=$((PASS + 1))
    else
        echo "[Fail] $desc (Expected failure)"
        FAIL=$((FAIL + 1))
    fi
}

echo "[Test] Input Validation Helper Tests Started..."

# 1. validate_integer
assert_pass "validate_integer '123'" "Valid integer '123'"
assert_pass "validate_integer '0'" "Valid integer '0'"
assert_fail "validate_integer 'abc'" "Invalid integer 'abc'"
assert_fail "validate_integer '12.3'" "Invalid integer '12.3'"
assert_fail "validate_integer '1; DROP TABLE'" "SQL attempt in integer"

# 2. validate_name
assert_pass "validate_name 'container-1'" "Valid name 'container-1'"
assert_pass "validate_name 'svc_01.prod'" "Valid name 'svc_01.prod'"
assert_fail "validate_name 'svc\$123'" "Invalid character '\$' in name"
assert_fail "validate_name \"'; DROP TABLE services; --\"" "SQL Injection attempt in name"
assert_fail "validate_name 'box-1; rm -rf /'" "Command injection attempt in name"

# 3. .env is parsed, never executed
echo "[Test] .env Parsing..."
# load_env_file KEY...: read stdin as this private copy's .env in a new shell
# and print the resulting values of KEY... (stderr goes to $ERR).
ERR="$TMPDIR/stderr"
load_env_file() {
    cat > "$PROJECT_ROOT/.env"
    bash -c 'source "$1/bin/common.sh" || exit 1; shift
             for key; do printf "%s=[%s]\n" "$key" "${!key-unset}"; done' _ "$PROJECT_ROOT" "$@" 2>"$ERR"
}

assert_eq "plain, quoted, commented, empty and repeated values" \
    "START_TIME=[18:00] END_TIME=[06:00] NET_INTERFACE=[a # \$b] MAX_BANDWIDTH=[12500000] DISK_DEVICE=[] CHECK_INTERVAL=[7]" \
    "$(load_env_file START_TIME END_TIME NET_INTERFACE MAX_BANDWIDTH DISK_DEVICE CHECK_INTERVAL <<'ENV' | paste -sd' '
# comment
  START_TIME="18:00"

END_TIME=06:00   
NET_INTERFACE='a # $b' # note
MAX_BANDWIDTH=12500000 # 100Mbps in bytes/s
DISK_DEVICE= # auto
CHECK_INTERVAL=5
CHECK_INTERVAL=7
ENV
)"
assert_eq "a last line without a newline is read" "SWAP_THRESHOLD=[42]" "$(printf 'SWAP_THRESHOLD=42' | load_env_file SWAP_THRESHOLD)"
assert_eq "values are exported" "SWAP_THRESHOLD=42" \
    "$(echo 'SWAP_THRESHOLD=42' > "$PROJECT_ROOT/.env"; bash -c 'source "$1/bin/common.sh"; env' _ "$PROJECT_ROOT" | grep '^SWAP_THRESHOLD=')"
assert_eq "the environment wins, an empty variable does not" "START_TIME=[09:00] END_TIME=[06:00]" \
    "$(START_TIME=09:00 END_TIME='' load_env_file START_TIME END_TIME <<< $'START_TIME=18:00\nEND_TIME=06:00' | paste -sd' ')"

assert_eq "unknown keys are not read" "EVIL=[unset] SWAP_THRESHOLD=[42]" \
    "$(load_env_file EVIL SWAP_THRESHOLD <<< $'EVIL=1\nSWAP_THRESHOLD=42' | paste -sd' ')"
assert_eq "unknown keys are named once, even across child scripts" "1" \
    "$("$PROJECT_ROOT/bin/scheduler.sh" --status 2>&1 | grep -c 'EVIL')"

MARK="$TMPDIR/env_was_executed"
for line in "LOG_DIR=\$(touch $MARK)" "LOG_DIR=\`touch $MARK\`" "LOG_DIR=\"\$(touch $MARK)\"" \
    "LOG_DIR=logs; touch $MARK" "LOG_DIR=logs touch $MARK" "touch $MARK" "SWAP_THRESHOLD[\$(touch $MARK)]=1" \
    'LOG_DIR=$HOME/logs' 'LOG_DIR=~/logs' 'LOG_DIR=a\\b' "LOG_DIR='open" 'LOG_DIR = logs'; do
    load_env_file LOG_DIR <<< "SWAP_THRESHOLD=42"$'\n'"$line" >/dev/null
    assert_eq "refused: $line" "1" "$?"
    assert_eq "refused with the line number, without the value" "1 0" "$(grep -c 'line 2' "$ERR") $(grep -cE 'touch|HOME' "$ERR")"
done
assert_eq "no command in .env was executed" "no" "$([ -e "$MARK" ] && echo yes || echo no)"
rm -f "$PROJECT_ROOT/.env"

echo "------------------------------------------"
echo "Results: $PASS passed, $FAIL failed"
echo "------------------------------------------"

[ "$FAIL" -gt 0 ] && exit 1
exit 0
