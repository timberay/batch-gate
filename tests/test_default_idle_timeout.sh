#!/bin/bash
# Exercise the unset idle timeout with a real, quiet automatic job.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"
pin_resource_readings

DB_PATH=$(setup_test_db) || exit 1
START_TIME=$(date -d '1 hour ago' +%H:%M) || exit 1
END_TIME=$(date -d '1 hour' +%H:%M) || exit 1
export DB_PATH START_TIME END_TIME
export CHECK_INTERVAL=1 RESOURCE_THRESHOLD=100 JOB_TIMEOUT_SEC=60 MAX_CONCURRENT_JOBS=1

export JOB_EXECUTABLE="$TMPDIR/quiet-job.sh"
cat > "$JOB_EXECUTABLE" <<'JOB'
#!/bin/bash
printf '%s\n' "${JOB_IDLE_TIMEOUT-unset}" > "$TMPDIR/effective-idle-timeout" || exit 1
exec sleep 6
JOB
chmod +x "$JOB_EXECUTABLE" || exit 1
"$DB_QUERY" "INSERT INTO services (container_name) VALUES ('quiet-svc');" || exit 1

# The test helper omits .env. Clear the inherited setting too, so the
# scheduler must supply its own default to the job it starts.
env -u JOB_IDLE_TIMEOUT "$SCHEDULER" > "$TMPDIR/scheduler.out" 2>&1 &
scheduler_pid=$!
deadline=$((SECONDS + 25))
while :; do
    result=$("$DB_QUERY" "SELECT status, process_state FROM jobs WHERE run_id IS NOT NULL ORDER BY id LIMIT 1;") || exit 1
    if [[ -n "$result" && "$result" != RUNNING\|* ]]; then
        break
    fi
    if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$scheduler_pid" 2>/dev/null; then
        echo '[Fail] Quiet automatic job did not finish.' >&2
        cat "$TMPDIR/scheduler.out" >&2
        exit 1
    fi
    sleep 0.1
done

assert_eq 'the automatic job received the idle timeout default' 0 "$(cat "$TMPDIR/effective-idle-timeout")"
assert_eq 'the quiet automatic job finished successfully' 'COMPLETED|EXITED' "$result"
kill -TERM "$scheduler_pid" || exit 1
wait "$scheduler_pid" || exit 1
print_test_summary
