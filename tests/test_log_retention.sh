#!/bin/bash
# Exercise daily log creation and cleanup in the shared test sandbox.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

DB_PATH=$(setup_test_db) || exit 1
export DB_PATH
export START_TIME=00:00 END_TIME=00:00 CHECK_INTERVAL=1
export LOG_RETENTION_DAYS=2 RUN_RETENTION_MIN=0 RUN_RETENTION_DAYS=1

# Keep the test away from midnight while it exercises today's filename.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ

# shellcheck source=bin/scheduler.sh
source "$SCHEDULER" --no-run || exit 1

write_log() (
    set -C
    log "$1"
)

assert_ok() {
    local description="$1"
    shift
    "$@"
    assert_eq "$description" 0 "$?"
}

run_scheduler_passes() {
    local output="$1" passes="$2" deadline=$((SECONDS + 15)) scheduler_pid
    shift 2
    : > "$output" || exit 1
    "$@" "$SCHEDULER" > "$output" 2>&1 &
    scheduler_pid=$!
    # This message is written after both retention steps and the heartbeat.
    until [ "$(grep -Fc 'Outside working hours' "$output")" -ge "$passes" ]; do
        if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$scheduler_pid" 2>/dev/null; then
            echo "[Fail] Scheduler did not finish $passes pass(es)." >&2
            cat "$output" >&2
            exit 1
        fi
        sleep 0.1
    done
    kill -TERM "$scheduler_pid" || exit 1
    wait "$scheduler_pid" || exit 1
}

daily_dir="$LOG_DIR/scheduler"
today="$daily_dir/scheduler_$(date +%Y%m%d).log"
old_log="$daily_dir/scheduler_20000101.log"
recent_log="$daily_dir/scheduler_20000102.log"
link="$daily_dir/scheduler_20000103.log"
directory="$daily_dir/scheduler_20000104.log"
external_name=scheduler_20000105.log
empty_log="$daily_dir/scheduler_20000106.log"
target="$TMPDIR/link-target"
mkdir -p "$LOG_DIR/subdir" || exit 1

write_log 'old scheduler record' > "$TMPDIR/seed.out"
assert_eq 'the first write succeeds with noclobber enabled' 0 "$?"
assert_ok 'scheduler writes to the dedicated daily log' test -s "$today"
assert_ok 'no daily log is created in the top-level folder' test ! -e "$LOG_DIR/${today##*/}"
if [ ! -s "$today" ]; then
    print_test_summary
    exit 1
fi
marker=$(head -n 1 -- "$today") || exit 1
assert_eq 'the first line is a creation marker before the first record' yes \
    "$([[ -n "$marker" && "$marker" != *'old scheduler record'* ]] && printf yes)"
write_log 'second scheduler record' >> "$TMPDIR/seed.out"
assert_eq 'appending to the daily log succeeds with noclobber enabled' 0 "$?"
assert_eq 'appending keeps one marker and both records in order' \
    "$marker"$'\nold scheduler record\nsecond scheduler record' \
    "$(sed '2,$s/^\[[^]]*\] //' "$today")"
mv -- "$today" "$old_log" || exit 1
log 'recent scheduler record' >> "$TMPDIR/seed.out" || exit 1
mv -- "$today" "$recent_log" || exit 1

# Marked logs outside the dedicated folder and marked files with invalid names
# must survive as well as unmarked files with a valid name.
for kept in "$LOG_DIR/${old_log##*/}" "$LOG_DIR/subdir/${old_log##*/}" \
    "$daily_dir/scheduler_2000010.log" "$daily_dir/scheduler_200001010.log" \
    "$daily_dir/scheduler_2000010x.log" "$daily_dir/app.log" "$target"; do
    cp -- "$old_log" "$kept" && touch -d '4 days ago' -- "$kept" || exit 1
done
for folder in "$LOG_DIR" "$LOG_DIR/subdir" "$daily_dir"; do
    printf 'external log\n' > "$folder/$external_name" || exit 1
    touch -d '4 days ago' -- "$folder/$external_name" || exit 1
done
mkdir -- "$directory" || exit 1
touch -d '4 days ago' -- "$old_log" "$directory" "$empty_log" || exit 1
touch -d '1 day ago' -- "$recent_log" || exit 1
ln -s -- "$target" "$link" && touch -h -d '4 days ago' -- "$link" || exit 1

printf 'external file occupying today\n' > "$today" || exit 1
cp -- "$today" "$TMPDIR/collision.expected" || exit 1
log 'record blocked by collision' > "$TMPDIR/collision.out" 2> "$TMPDIR/collision.err"
assert_ok 'an unmarked file for today is preserved byte for byte' cmp -s -- "$TMPDIR/collision.expected" "$today"
grep -F -- "$today" "$TMPDIR/collision.err" | grep -Eiq 'error|cannot|failed|refus|exist'
assert_eq 'the collision reports a recording failure and the path on stderr' 0 "$?"
rm -- "$today" || exit 1

# Start both first writes from an empty slot with a shared start barrier.
(
    mkfifo -- "$TMPDIR/start-log" "$TMPDIR/log-ready" || exit 1
    exec {start_fd}<>"$TMPDIR/start-log" || exit 1
    exec {ready_fd}<>"$TMPDIR/log-ready" || exit 1
    log_when_released() {
        printf '\n' >&"$ready_fd" &&
            read -r -t 10 -u "$start_fd" && log "$1"
    }
    log_when_released 'first concurrent record' &
    first_pid=$!
    log_when_released 'second concurrent record' &
    second_pid=$!
    read -r -t 10 -u "$ready_fd" && read -r -t 10 -u "$ready_fd" || exit 1
    printf '\n\n' >&"$start_fd"
    wait "$first_pid"
    first_status=$?
    wait "$second_pid" && [ "$first_status" -eq 0 ]
) > "$TMPDIR/concurrent.out" 2>&1
assert_eq 'both concurrent log writers returned success' 0 "$?"
concurrent_marker=$(head -n 1 -- "$today")
assert_eq 'the concurrent file starts with a creation marker' yes \
    "$([[ -n "$concurrent_marker" && "$concurrent_marker" != *'concurrent record'* ]] && printf yes)"
assert_eq 'the creation marker occurs once' 1 "$(grep -Fxc -- "$concurrent_marker" "$today")"
assert_eq 'the marker and both records are the only lines' 3 "$(wc -l < "$today")"
for message in 'first concurrent record' 'second concurrent record'; do
    assert_eq "$message appears once" 1 "$(grep -c -- " $message\$" "$today")"
done

run_scheduler_passes "$TMPDIR/cleanup.out" 1
assert_ok 'the old scheduler-created log was deleted' test ! -e "$old_log"
for kept in "$LOG_DIR/${old_log##*/}" "$LOG_DIR/subdir/${old_log##*/}" \
    "$daily_dir/scheduler_2000010.log" "$daily_dir/scheduler_200001010.log" \
    "$daily_dir/scheduler_2000010x.log" "$daily_dir/app.log" "$target"; do
    assert_eq "${kept#"$LOG_DIR"/} keeps its creation marker" "$marker" "$(head -n 1 -- "$kept")"
    assert_ok "${kept#"$LOG_DIR"/} keeps its record" grep -q ' old scheduler record$' "$kept"
done
for folder in "$LOG_DIR" "$LOG_DIR/subdir" "$daily_dir"; do
    assert_eq "$folder/$external_name keeps its contents" 'external log' "$(cat -- "$folder/$external_name")"
done
assert_eq 'the old empty file was kept' yes "$([[ -f "$empty_log" && ! -s "$empty_log" ]] && printf yes)"
assert_ok 'the directory named like a scheduler log was kept' test -d "$directory"
assert_eq 'the old link still points to its original target' yes \
    "$([[ -L "$link" && "$link" -ef "$target" ]] && printf yes)"
assert_ok 'the recent scheduler-created log was kept' grep -q ' recent scheduler record$' "$recent_log"

# Fail only the selected deletion. All other rm invocations must pass through.
TEST_REAL_RM=$(type -P rm) || exit 1
export TEST_REAL_RM TEST_REMOVE_PATH="$old_log"
mkdir -p "$TMPDIR/failing-bin" || exit 1
cat > "$TMPDIR/failing-bin/rm" <<'REMOVE'
#!/bin/bash
if [ "$#" -eq 2 ] && [ "$1" = -- ] && [ "$2" = "$TEST_REMOVE_PATH" ]; then
    printf '%s\n' 'test log cleanup: simulated deletion failure' >&2
    exit 1
fi
exec "$TEST_REAL_RM" "$@"
REMOVE
chmod +x "$TMPDIR/failing-bin/rm" || exit 1

cp -- "$recent_log" "$old_log" && touch -d '4 days ago' -- "$old_log" || exit 1
db_digest=$(printf '%s' "$DB_PATH" | sha256sum) || exit 1
old_job_log="$LOG_DIR/jobs/${db_digest%% *}/test-service/job_9001.log"
mkdir -p -- "${old_job_log%/*}" && touch -d '4 days ago' -- "$old_job_log" || exit 1
"$DB_QUERY" "DELETE FROM heartbeat;
    INSERT INTO runs (started_at, status) VALUES (datetime('now','localtime','-4 days'), 'COMPLETED');" || exit 1
run_scheduler_passes "$TMPDIR/failure.out" 2 env PATH="$TMPDIR/failing-bin:$PATH"

grep -F -- "$old_log" "$today" | grep -Fq 'test log cleanup: simulated deletion failure'
assert_eq 'the scheduler log records the failed deletion target and cause' 0 "$?"
assert_ok 'the failed deletion kept the old log intact' cmp -s -- "$recent_log" "$old_log"
assert_ok 'job log retention continued after the failure' test ! -e "$old_job_log"
assert_eq 'run retention continued after the failure' 0 "$("$DB_QUERY" 'SELECT COUNT(*) FROM runs;')"
assert_eq 'heartbeat was written after the failure' 1 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM heartbeat WHERE id=1 AND last_pulse >= datetime('now','localtime','-15 seconds');")"
assert_ok 'the scheduler reached another check after the failure' \
    test "$(grep -Fc 'Outside working hours' "$TMPDIR/failure.out")" -ge 2

print_test_summary
