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
assert_fail "validate_integer '010'" "Leading zero, which bash arithmetic reads as octal"
assert_pass "validate_integer 100 0 100" "Integer at the end of its range"
assert_fail "validate_integer 101 0 100" "Integer above its range"
assert_fail "validate_integer 0 1 100" "Integer below its range"
assert_fail "validate_integer 99999999999999999999" "Integer too long for bash arithmetic"

# 2. validate_name
assert_pass "validate_name 'container-1'" "Valid name 'container-1'"
assert_pass "validate_name 'svc_01.prod'" "Valid name 'svc_01.prod'"
assert_fail "validate_name 'svc\$123'" "Invalid character '\$' in name"
assert_fail "validate_name \"'; DROP TABLE services; --\"" "SQL Injection attempt in name"
assert_fail "validate_name 'box-1; rm -rf /'" "Command injection attempt in name"
for name in "" -x .x _x $'x\n' $'\nx' $'x\ny' 'x|y' 'x y' 'é'; do
    assert_fail 'validate_name "$name"' "Invalid name $(printf '%q' "$name")"
done
# The lock file "<database>.svc.<name>.lock" must fit in the 255 bytes of a file name.
DB_PATH="/some/directory/작업.db"
printf -v name '%*s' $((255 - $(printf '%s' "작업.db.svc..lock" | wc -c))) ""
name="${name// /x}"
assert_pass 'validate_name "$name"' "Longest name whose lock file can be created"
assert_fail 'validate_name "${name}x"' "Name one byte too long for its lock file"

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
assert_eq "DISK_THRESHOLD is read from .env" "DISK_THRESHOLD=[90]" \
    "$(unset DISK_THRESHOLD; load_env_file DISK_THRESHOLD <<< 'DISK_THRESHOLD=90')"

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

# 4. Setting values are checked before use
echo "[Test] Setting Values..."
# check_setting KEY VALUE: run the check in a new shell (stderr goes to $ERR).
check_setting() {
    env "$1=$2" bash -c 'source "$1/bin/common.sh" && validate_settings' _ "$PROJECT_ROOT" 2>"$ERR"
}
# expect_setting KEY accepted|refused VALUE...
expect_setting() {
    local key="$1" expected="$2" value actual
    shift 2
    for value; do
        actual="accepted"
        check_setting "$key" "$value" || actual="refused"
        # A refusal must come from the check and name the setting.
        [ "$actual" = "refused" ] && ! grep -q "Refusing to start: $key " "$ERR" && actual="failed otherwise"
        assert_eq "$expected: $key=$(printf '%q' "$value")" "$expected" "$actual"
    done
}

for key in START_TIME END_TIME; do
    expect_setting "$key" accepted 00:00 08:09 23:59 ""
    expect_setting "$key" refused 9:00 09:0 24:00 12:60 0900 now "12:00; id" $'12:00\n'
done
for key in RESOURCE_THRESHOLD IOWAIT_THRESHOLD SWAP_THRESHOLD INODE_THRESHOLD; do
    expect_setting "$key" accepted 0 100
    expect_setting "$key" refused 101 -1 070 70%
done
expect_setting DISK_THRESHOLD accepted 0 100 90
expect_setting DISK_THRESHOLD refused 101 -1 abc 090
for key in CHECK_INTERVAL JOB_TIMEOUT_SEC; do
    expect_setting "$key" accepted 1 999999999
    expect_setting "$key" refused 0 -1 010 0.5 1h 1000000000
done
for key in JOB_IDLE_TIMEOUT KILL_GRACE_SEC MAX_CONCURRENT_JOBS LOG_RETENTION_DAYS \
    RUN_RETENTION_MIN RUN_RETENTION_DAYS MANUAL_JOB_RETENTION_DAYS; do
    expect_setting "$key" accepted 0 1 ""
    expect_setting "$key" refused -1 08 garbage
done
expect_setting MAX_CONCURRENT_JOBS refused " " +1 0x3 "a[\$(touch $MARK)]" $'3\n4' 99999999999999999999
expect_setting MAX_BANDWIDTH accepted 0 12500000 999999999999
expect_setting MAX_BANDWIDTH refused -1 100M 1000000000000
for key in DISK_DEVICE NET_INTERFACE; do
    expect_setting "$key" accepted sda nvme0n1 dm-0 eth0.100 ""
    expect_setting "$key" refused -x /dev/sda ../sda "sda sdb" "eth0:1" "a|b" $'sda\n' 'a\b'
done
assert_eq "no value was evaluated" "no" "$([ -e "$MARK" ] && echo yes || echo no)"

CHECK_INTERVAL=0 SWAP_THRESHOLD=200 check_setting END_TIME bad
assert_eq "every wrong setting is reported at once" "3" "$(grep -c 'Refusing to start' "$ERR")"

# Both users of the settings stop before installing or writing anything.
rm -rf "$TMPDIR/fresh"
for script in scheduler.sh monitor.sh; do
    LOG_DIR="$TMPDIR/fresh/logs" DISK_DEVICE=-x bash "$PROJECT_ROOT/bin/$script" --status >/dev/null 2>&1
    assert_eq "$script stops on a bad setting" "1" "$?"
done
assert_eq "nothing was created" "no" "$([ -e "$TMPDIR/fresh" ] && echo yes || echo no)"

# A bad line added to .env must not break the queries of a scheduler that is already running.
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
echo 'DISK_DEVICE=-x' > "$PROJECT_ROOT/.env"
assert_eq "db_query.sh does not depend on settings it does not use" "1" "$("$PROJECT_ROOT/bin/db_query.sh" 'SELECT 1;')"
rm -f "$PROJECT_ROOT/.env"

echo "------------------------------------------"
echo "Results: $PASS passed, $FAIL failed"
echo "------------------------------------------"

[ "$FAIL" -gt 0 ] && exit 1
exit 0
