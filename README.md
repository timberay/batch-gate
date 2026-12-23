# Batch Gate

A Bash-based batch scheduler for Linux. It starts automatic jobs during configured working windows when resource limits and execution slots allow. Operators can also start individual services manually.

## Main Features

- **Working Windows**: Automatic jobs can start during the hours you set, including windows that cross midnight, such as `18:00` to `06:00`.
- **Easy Settings**: It reads the rules from a simple `.env` file, so it's easy to change rules for different servers.
- **Body Check (Resource Monitoring)**:
  - **Brain (CPU)**: It checks how hard the brain is working right now (CPU Usage, Load Average, and I/O Wait).
  - **Thinking Space (Memory)**: It looks at the real space left for thinking (Available Memory and Swap Usage).
  - **Network**: It checks the configured interface or detects interfaces and uses their highest utilization.
  - **Disk & Inodes**: It checks disk space and inode use across local device-backed filesystems, with a fallback to `/`. Disk I/O utilization is sampled on the configured disk or the detected root device.
- **Dynamic Process Tracking**: It tracks the live status of each batch job, recovers lost processes after restarts, and safely times out jobs that exceed their absolute duration limit.
- **Idle Detection**: The default `JOB_IDLE_TIMEOUT=0` lets scheduled jobs wait without CPU activity, such as during a download or while waiting for a container response. Set a positive value to stop a scheduled job after that many seconds of unchanged CPU time across its process tree. The absolute `JOB_TIMEOUT_SEC` limit still applies.
- **Process Usage**: It counts how many other programs are running or waiting.
- **Notebook Management (SQLite3)**: It keeps the list of boxes, rules, and history in a small notebook file.
- **Cycle-Based History (Runs)**: The scheduler opens a cycle when work is pending during a working window. Each cycle has a row in `runs` and closes with one of these statuses.
  - `COMPLETED` means dispatch for the cycle has finished and all its jobs have reached a final status. The cycle can include failed jobs.
  - `PARTIAL` marks a cycle still open when the working window closes. The scheduler terminates its in-flight automatic jobs and records them as `ORPHANED` with the message `Window closed`.
  - `ABORTED` marks a cycle closed during shutdown or crash recovery. If the scheduler had already decided to close the cycle as `COMPLETED` or `PARTIAL` but could not record it yet, shutdown keeps that status.
  Manual `--service NAME` jobs are recorded with `run_id=NULL` and have a separate retention setting.
- **Working-Window Retries**: The scheduler stops dispatching a service automatically
  once it succeeds in the window or reaches its configured attempt limit. A failed
  service with attempts remaining can run again in a later cycle. When no service
  remains eligible, the scheduler waits for the next window. The window starts at
  `START_TIME`, so the hours after midnight in an `18:00`–`06:00` window belong to
  the same window as the evening before. Both successful manual runs and the
  attempt count are read from job history and survive a scheduler restart.
- **Background Work**: It can start batch jobs in the background so it can do more than one thing at a time.
- **Sequential Execution (`--sequence`)**: The scheduler dispatches one automatic job at a time. Manual jobs can still run when the shared concurrency cap allows them.
- **Concurrency Cap (MAX_CONCURRENT_JOBS)**: It limits the number of jobs that can run at the same time (default 3). This stops the server from being overloaded when several jobs finish the light "download" stage together and suddenly all start the heavy "indexing" stage. Applies to both the scheduled loop and `--service` manual triggers, and is race-safe across both paths. `0` starts no new job on either path, while jobs that are already running are still tracked and finished.
- **Duplicate-Dispatch Protection**: The scheduler skips services with a `RUNNING` job when selecting the next service. If every pending service is already running, the cycle stays open for the next scheduler check. Both scheduled and manual starts also check for a `RUNNING` job when inserting the job row. A duplicate `--service` request exits with code `1` and prints `Service already running`.
- **Crash-Safe Per-Service Lock**: Scheduled and manual starts take the same exclusive `flock` on `${DB_PATH}.svc.<container>.lock`. A running job inherits the lock, so it can keep blocking another start if it outlives the process that launched it. The scheduler skips a service when it finds that lock held.
- **Crash-Safe Recovery (PID + starttime identity)**: Each job records a process PID and its `/proc/<pid>/stat` starttime; for scheduled jobs, if writing the PID fails, the scheduler logs a warning and keeps tracking the job by job ID while running. After a restart, the scheduler verifies the recorded identity before resuming tracking of scheduled jobs. A live manual command keeps responsibility for recording its own result across scheduler restarts.
- **Single-Instance Lock**: The scheduler holds an `flock` on a lock file at startup. A second scheduler launched against the same DB exits immediately, preventing two main loops from racing on job admission.
- **Graceful Termination (`KILL_GRACE_SEC`)**: During process-tree cleanup, the scheduler sends `SIGTERM` to the job and its identified descendants, then waits up to `KILL_GRACE_SEC` seconds (default 10) before sending `SIGKILL` to survivors, ending cleanup early if all targets have exited. When cleanup uses a recorded process start time, the scheduler checks that identity before each signal pass. The workload timeout uses its own 10-second grace period.
- **Signal-Isolated Job Spawning**: Spawned job subshells trap-ignore SIGTERM/SIGINT. This way, when the scheduler receives a shutdown signal, `cleanup_and_exit` walks the recorded `BG_PIDS` deterministically rather than losing track because the broadcast already terminated children out of order.
- **Scheduler Checks**: The default interval is five minutes, with earlier checks after dispatch or when a tracked job ends. During a working window, the scheduler caps waits at the time left until closing and rechecks the window before dispatch. Exception: while retrying startup recovery or recording an already-decided run close, or while unrecorded job results hold back a new run or a new job start, the scheduler waits up to 30 seconds (`CHECK_INTERVAL` if shorter) before retrying, with no early check; the startup-recovery and decided-run-close waits also ignore the closing-time cap; during a working window, failed pending-state or next-service lookups and run-open errors wait 30 seconds (still capped at closing time) with no early check.
- **Safe Notebook**: It uses special tricks (WAL and Busy Timeout) so many programs can talk to the notebook at the same time without problems.
- **Automatic Schema Updates**: Starting the scheduler loop checks the database schema and applies needed migrations.
- **Status Reports**: Use the `--status` command to see a summary of what has been done.
- **Independent Checking**: You can check the status even while the helper is working in the background.

## Project Structure

```text
batch-gate/
├── bin/
│   ├── scheduler.sh    # The main brain and command center
│   ├── monitor.sh      # The body check tool (10 resource metrics)
│   ├── db_query.sh     # The tool for talking to the notebook
│   ├── migrate_db.sh   # The tool for updating the notebook layout
│   └── common.sh       # Shared path checks, environment loading and input validation
├── sql/
│   └── init_db.sql     # The original layout for the notebook
├── data/
│   └── scheduler.db    # The notebook file itself
├── tests/
│   ├── test_helper.sh  # Shared test utilities and assertions
│   └── test_*.sh       # Test scripts for each module
├── logs/
│   ├── scheduler/      # Daily scheduler logs
│   └── jobs/           # Workload output, grouped by database and service
├── .env.example        # A template for your own rules
├── .env                # Your own rules (you make this from the template)
└── README.md           # This guide
```

## How to Get Started

### 1. What You Need
- Linux with Bash 5.1 or later, SQLite3, GNU command-line tools such as `timeout`, `realpath`
  and `sha256sum`, and `flock` from `util-linux`.
- Monitoring tools including `vmstat`, `iostat`, `nproc`, `awk`, `df` and `ip`.
  On Debian or Ubuntu, install missing packages with
  `sudo apt-get install sqlite3 sysstat procps iproute2`.
- Any tools called by your workload executable, such as Docker for a workload
  that operates on containers.

If a resource measurement fails, the scheduler defers dispatch, logs
`Cannot measure: ...` with the names of
the readings, and waits for the next check. The wait can end sooner if a running job
finishes or the working window closes. If `Disk I/O` or `Network` stays in
that message although the tools are installed, set `DISK_DEVICE` or `NET_INTERFACE` in
`.env` to a name listed by `iostat -dx` or `ip link`. `--status` and `--init` work without
these tools.

Put the project in a directory that only your account (or root) can change, and
work as the account that will run the helper. See [File Permissions](#file-permissions).

### 2. Make the notebook
```bash
umask 077        # keep everything you create private; stay in this shell for step 3
chmod -R go-w .  # a fresh checkout is often group-writable
mkdir -p data logs
sqlite3 data/scheduler.db < sql/init_db.sql
```

### 3. Set Your Rules
Copy the template and edit it with your favorite text editor:
```bash
cp .env.example .env
chmod 600 .env
vi .env
```
The file is read as plain `KEY=VALUE` lines and is never executed:
- `# comments`, also after a value, and values in single or double quotes work.
- Variables (`$HOME`), commands (`$(...)`), `~` and `\` are not expanded. A line that
  needs them stops the helper with the line number. Put a value with special characters
  in single quotes.
- Only the settings under [Changing the Rules](#changing-the-rules) are read. Others are
  ignored with a warning and are not passed on to the jobs.
- A variable already set in the environment wins over the file.

### 4. Add Your Batch Jobs
Add the names of the boxes you want to organize:
```bash
./bin/db_query.sh "INSERT INTO services (container_name, priority) VALUES ('box-1', 10);"
./bin/db_query.sh "INSERT INTO services (container_name, priority) VALUES ('box-2', 5);"
```
A name starts with a letter or digit and then has only letters, digits, `.`, `_` and `-`.
Its lock file, `<database file>.svc.<name>.lock`, must fit in 255 bytes, so with
`scheduler.db` a name can have up to 233 characters.

The helper never runs an active service whose name breaks these rules, and it does not
hold back the others. It logs `Not running active services with an invalid name or id`
with their ids at every check. Fix the name by id:
```bash
./bin/db_query.sh "UPDATE services SET container_name='box-3' WHERE id=3;"
```

Set `max_attempts_per_window` for a service to limit its attempts in
each working window. A value of `3` allows the first attempt and up to two
retries. The default `0` allows unlimited attempts. To set the recommended
limit for `box-1`, run:

```bash
./bin/db_query.sh "UPDATE services SET max_attempts_per_window=3 WHERE container_name='box-1';"
```

The scheduler reads the new limit on its next check. Each new working window
starts a fresh count, including for windows that cross midnight. Scheduled and
manual runs in the window share the limit. The scheduler keeps attempt history
for services with a limit until the window closes. On an existing
installation, start the updated scheduler once to add the setting before using
the command above.

### 5. Set the Command to Run

Keep your workload in a separate executable file outside the project checkout so it
survives updates. If it is a script, include a shebang and make it executable by the
account running the scheduler, for example with `chmod u+x /home/batch/workloads/index-service`.
Set its path in `.env`.

```dotenv
JOB_EXECUTABLE=/home/batch/workloads/index-service
```

A relative path is resolved from the project root, and a path containing spaces can
be set in single quotes. Both scheduled and manual runs execute the file directly
with the service name as its sole argument (`$1` in a shell script). Exit code 0 is
recorded as `COMPLETED`. A nonzero exit is recorded as `FAILED`, with exit code 124
recorded as `TIMEOUT` by the existing `JOB_TIMEOUT_SEC` handling.

Scheduled and manual runs require an existing executable that satisfies
[File Permissions](#file-permissions). An invalid or missing setting prevents startup
before any new job is recorded. `--status`, `--init` and `--purge-all` are available
without a valid workload executable.

Before you start, test it with one box:
```bash
./bin/scheduler.sh --service box-1
./bin/scheduler.sh --status
```

Check for `COMPLETED` and open the file shown after `Job log:` in the manual
command output to see the workload output.

### 6. Start the Helper!
```bash
chmod +x bin/*.sh
./bin/scheduler.sh
```

Run `./bin/scheduler.sh --help` to see the available commands and their usage.
Invalid options and argument combinations exit with an error before startup.

### Run as a User Service

To keep the scheduler running, create `~/.config/systemd/user/batch-gate.service`
for the account that owns the installation. Replace the example paths with that
account's actual project path.

```ini
[Unit]
Description=Batch Gate

[Service]
Type=simple
WorkingDirectory=/home/batch/batch-gate
ExecStart=/home/batch/batch-gate/bin/scheduler.sh
Restart=on-failure
KillMode=mixed
TimeoutStopSec=120

[Install]
WantedBy=default.target
```

Choose `TimeoutStopSec` long enough for all scheduled jobs to finish their
shutdown grace periods. The scheduler handles scheduled jobs on termination and
records their results. If the final job results or the cycle close cannot be
written to the database, it logs an `[Error]` and exits with code 1; otherwise it
exits with code 0. Manual `--service` commands run independently.

```bash
systemctl --user daemon-reload
systemctl --user enable --now batch-gate.service
systemctl --user status batch-gate.service
journalctl --user -u batch-gate.service
```

For the user service to run without an active login, enable lingering for that
account if needed, for example `loginctl enable-linger batch`. To stop the service,
run:

```bash
systemctl --user stop batch-gate.service
```

After changing `.env`, restart the service to apply the settings:

```bash
systemctl --user restart batch-gate.service
```

Wait for the command to finish, then inspect the status and scheduler log.

```bash
./bin/scheduler.sh --status
journalctl --user -u batch-gate.service
```

### File Permissions
Startup checks protect the scripts in `bin/`, `.env`, the database
(with its `-wal`, `-shm` and `-journal` files) and `LOG_DIR`, and **every directory above
them up to `/`**. Each must:
- be owned by the account that runs the helper, or by root,
- not be a symbolic link,
- not be writable by group or others.

A shared directory such as `/tmp` is accepted only above an existing private directory
(mode `700`) of the same account. Some systems make `/var/log` group-writable, so a
`LOG_DIR` below it is refused there.

For scheduled and manual runs, the same ownership, symlink and write-permission
rules apply to `JOB_EXECUTABLE` and its parent directories. The scheduler also
checks daily and job log paths before using them.

A script cannot detect that it was itself replaced, so install it from a source you
trust into a directory that only you (or root) can change.

The helper never changes existing permissions. If it refuses to start after an upgrade,
or because files were created with `umask 002`, fix them yourself in the project directory:
```bash
# 1. See the owner and mode of every directory on the way.
namei -l "$(pwd -P)/.env"
# 2. This must print nothing. Sort out links and files of other accounts first;
#    do not chmod them.
find . \( -type l -o ! -user "$(id -un)" \) -print
# 3. Remove write access for group and others.
chmod -R go-w .
chmod 600 .env
```
For a directory above the project, run `chmod go-w <directory>` if only you need to write
there, or move the project. Do the same for a `DB_PATH` or `LOG_DIR` outside the project.

New files, including those that jobs create, get `umask 077` (no access for other accounts).

## How to Use It

### Run One Batch Job Now (--service)
To start one box right away, including outside the scheduled working window:
```bash
./bin/scheduler.sh --service box-1
```

The command waits for the job and returns its exit code. If the service is already
running, the command exits with code `1` and prints `Service already running`.
During the working window, it also exits with code `1` and prints `Attempt limit reached`
if the service has used its configured attempts. Manual runs outside the window can
still start when the concurrency and duplicate-run checks allow them.
Stopping or restarting the scheduler process, or closing the scheduled working
window, leaves the manual command running. If the manual command itself exits
before recording a result, recovery records `ORPHANED` / `MANUAL_UNKNOWN`
once it confirms the owner is gone. A surviving job still holds the service lock
until it releases its inherited file descriptor.

### Read Job Output

The scheduler records standard output and standard error together in
`LOG_DIR/jobs/<database-key>/<service>/job_<job-number>.log` for both manual and
scheduled runs. The database key is the SHA-256 checksum of the normalized
absolute database path, so different databases can share a `LOG_DIR`.
For a failure or timeout, look for the job log path in the `--status` output or
the daily `LOG_DIR/scheduler/scheduler_YYYYMMDD.log` and open it to see the
workload output.
If the job log could not be opened, the scheduler log gives the attempted path
and the reason. The workload is skipped and the attempt is recorded as `FAILED`.

The daily cleanup uses `LOG_RETENTION_DAYS` for both kinds of log. It removes
old daily log files in `LOG_DIR/scheduler/` only when they carry the scheduler's
first-line marker. Files without the marker stay in place, even if the name
matches. If an unmarked file occupies today's log path, the scheduler reports
the conflict on standard error and continues writing messages to the console.
Job log cleanup runs under the current database's log directory and keeps files
that are still in use.

### Check the Status (--status)
```bash
./bin/scheduler.sh --status
```

During the working window, `Window progress` counts each active service once if
a manual or automatic job started in the window and succeeded. Successes from
earlier cycles in the same window count. For example, when the final service is
retrying, progress can still read `69/70 succeeded`. Each row shows the service's
running job or latest result in the window. Running jobs, failures, timeouts and
unknown results appear first. The cycle header updates its job counts as jobs
finish. Outside the window, `Last window` counts successful active services
since the start of the most recently completed working window, even if there
is no run history. The table shows one row per active service, with its running
job or latest result since that start time, including jobs started after the
window closed. Successes from earlier attempts still count if a later attempt
failed. Services with no running job or result since that start time show
`NOT RUN`. Waiting reasons are shown only during the working window. The cycle
header continues to show the counts for the latest cycle.

`Last scheduler check` shows only the local time of the last recorded scheduler
check, both during and outside the working window. If there is no record, it
shows `Last scheduler check: none recorded`.

```
Run #1 [COMPLETED, trigger=auto] 2026-04-30 00:15:03 ~ 2026-04-30 01:45:03 | 3/3 done (C=2 F=1 T=0 O=0)
```

`Failed/timeout job logs` at the bottom gives the job log path for each `FAILED`
or `TIMEOUT` row in the table. A job is left out if its log file is missing or
could be modified by another user. The section does not appear if there is
nothing to list. If a job is `FAILED` because an existing file blocked its log
path, that older file may be listed; when the scheduler log shows
`Failed to open job log` for the job, the file is not that job's output, so check
the scheduler log for the cause.

```
Failed/timeout job logs:
  my-service (FAILED, job #12): /path/to/logs/jobs/<database-key>/my-service/job_12.log
```

If a service hasn't started, check these in order:

1. Confirm the current time is within `START_TIME` and `END_TIME`.
2. Confirm the service has `is_active=1` and its name follows [the naming rules](#4-add-your-batch-jobs).
3. Check whether it has already succeeded during this window. A failure in the
   current cycle waits for the next cycle before retrying. `Attempt limit reached`
   means the service can next run automatically in a new working window.
4. Check whether running jobs have reached `MAX_CONCURRENT_JOBS`.
5. Look in `LOG_DIR/scheduler/scheduler_YYYYMMDD.log` for `Cannot measure`
   or `Resource limit exceeded` and the affected measurements.
6. Look for an existing running job or a held service lock. If the scheduler was
   launched with `--sequence`, check the log for a job using that slot.

### Recover a Stuck Cycle (--init)
Close the in-flight run as `ABORTED` and exit, sweeping any still-`RUNNING`
job rows in that run to `ORPHANED` (with message `'Aborted by --init'`) so
`--status` reflects a coherent state immediately, without waiting for the
next scheduler boot's recovery sweep. Past runs and their job rows are
preserved.

`--init` takes the same lock as the scheduler (`<database file>.lock`) and holds it
until it finishes. If the scheduler is running on the same DB, `--init` refuses with a
non-zero exit and changes nothing, so stop the scheduler first. The PID in the message
comes from the lock file and is only a hint; a leftover lock file that nobody holds does
not block the command. Jobs left behind by a crashed scheduler also hold the lock until
they end.

If the change fails halfway, it is undone as a whole and the command exits with a
non-zero code.

```bash
./bin/scheduler.sh --init
```

### Wipe All History (--purge-all)
Delete all job and cycle history from the database. Service definitions and log
files are preserved. The command holds the scheduler's lock and deletes the
history in one transaction. Stop the scheduler and let any running manual jobs
finish before using this command so they can record their results.

```bash
./bin/scheduler.sh --purge-all
```

### Fix Ids Out of Range
Jobs and runs get ids from 1 to 999999999999999. A row added by hand with a larger id
pushes every later id out of that range, even after the row is deleted. The helper then
starts no job and logs `an id in the jobs table is out of range` (or `runs`) once. Delete
such rows and correct the sequence, in the table that the message names. The helper goes
on at its next check:
```bash
./bin/db_query.sh "DELETE FROM jobs WHERE id NOT BETWEEN 1 AND 999999999999999;
UPDATE sqlite_sequence SET seq=(SELECT ifnull(max(id), 0) FROM jobs) WHERE name='jobs';"
```

### Run Jobs One by One (--sequence)
To start one scheduled job at a time, run:
```bash
./bin/scheduler.sh --sequence
```

Manual jobs still share `MAX_CONCURRENT_JOBS` with the scheduler. Set
`MAX_CONCURRENT_JOBS=1` to limit scheduled and manual work to one running job in total.

### Changing the Rules
You can change rules in the `.env` file. The helper reads it once, when it starts, so a
change applies after the next start. New values do not reach a helper that is already
running, and stopping that helper also ends the jobs it is running. A broken line or wrong
permissions on `.env` do not affect the database calls of a running helper or a running
`--service` job, but the next start fails until you fix them. Keep every line a plain
`KEY=VALUE`.

`db_query.sh` reads `.env` when you run it yourself. To skip `.env`, set
`BATCH_GATE_SKIP_ENV=1` for that call. You must then give `DB_PATH` and `LOG_DIR` as
absolute paths, and both must still pass the checks in
[File Permissions](#file-permissions).

Every value is checked at the start. If one is wrong, `scheduler.sh` names it and exits
with code 1 before it writes anything:
- Times are 24-hour `HH:MM` with two digits each (`09:00`, not `9:00`).
- Numbers are whole numbers without a sign, a unit or leading zeros. Percentages go from
  0 to 100. `CHECK_INTERVAL` and `JOB_TIMEOUT_SEC` must be at least 1; the others may be 0.
- `DISK_DEVICE` and `NET_INTERFACE` are plain names such as `sda` or `eth0`, not paths.
- An empty value means the default.

| Rule Name | What It Is | Default |
|:---|:---|:---|
| `DB_PATH` | Where the notebook file is | `data/scheduler.db` |
| `LOG_DIR` | Where the diary is kept | `logs` |
| `START_TIME` | When work begins | `18:00` |
| `END_TIME` | When work ends | `06:00` |
| `RESOURCE_THRESHOLD` | How busy the computer can be (%). Disk usage uses `DISK_THRESHOLD` if set | `70` |
| `CHECK_INTERVAL` | Longest wait between checks, and the wait before failed jobs are tried again (seconds). During a working window, the wait is capped at the time remaining until `END_TIME`. After starting a job, or when a running job ends, the helper checks again within about 10 seconds. Exception: while retrying startup recovery or recording an already-decided run close, or while unrecorded job results hold back a new run or a new job start, the helper waits up to 30 seconds (`CHECK_INTERVAL` if shorter) before retrying, with no early check; the startup-recovery and decided-run-close waits also ignore the `END_TIME` cap; during a working window, failed pending-state or next-service lookups and run-open errors wait 30 seconds (still capped at `END_TIME`) with no early check | `300` |
| `MAX_CONCURRENT_JOBS` | Max number of jobs running at the same time (hard cap; 0 = start no new job, scheduled or `--service`) | `3` |
| `JOB_EXECUTABLE` | Path to the executable that receives the service name | Unset (required for scheduled and manual runs) |
| `JOB_TIMEOUT_SEC` | Max allowed execution time for a job (seconds) | `36000` |
| `JOB_IDLE_TIMEOUT` | Seconds of unchanged CPU time before stopping a scheduled job (0 = disabled) | `0` |
| `LOG_RETENTION_DAYS` | Retention by modification time for scheduler and job logs under `LOG_DIR` | `30` |
| `RUN_RETENTION_MIN` | Minimum number of finished runs to keep | `90` |
| `RUN_RETENTION_DAYS` | Minimum days of run history to keep. Effective retention is `MAX(RUN_RETENTION_MIN runs, RUN_RETENTION_DAYS days)` | `90` |
| `MANUAL_JOB_RETENTION_DAYS` | How long manual `--service` jobs (no `run_id`) are kept | `30` |
| `KILL_GRACE_SEC` | Maximum wait in seconds between `SIGTERM` and `SIGKILL` during scheduler process-tree cleanup | `10` |
| `IOWAIT_THRESHOLD` | Max allowed I/O Wait (%) | `20` |
| `SWAP_THRESHOLD` | Max allowed Swap usage (%) | `50` |
| `INODE_THRESHOLD` | Max allowed Inode usage (%) | `90` |
| `DISK_THRESHOLD` | Max allowed Disk usage (%) | `RESOURCE_THRESHOLD` |
| `NET_INTERFACE` | Network interface to monitor | Physical interfaces, or the default-route interface if none are found |
| `MAX_BANDWIDTH` | Link speed in bytes per second. `0` uses the detected speed or a 100 Mbps fallback | `0` |
| `DISK_DEVICE` | Device to sample for disk I/O utilization | Detected from the root filesystem |

If the working window ends while resource measurements are in progress, the
scheduler skips that automatic start and closes the cycle as described above.

The scheduler keeps successful jobs that started in the current window and any
cycle records they reference until the window ends, even when history retention
is set to zero. This includes manual and scheduled jobs. Normal retention rules
apply to records from finished windows.

If your existing `.env` has a positive `JOB_IDLE_TIMEOUT` such as `3600` from an older `.env.example`, that value still applies, so to disable idle termination, set `JOB_IDLE_TIMEOUT=0` in `.env` and restart the scheduler.

```bash
# Example: Change the limit to 80%
# Edit .env file and change RESOURCE_THRESHOLD=80, then restart the helper
```

## Running Tests
Run every test, one at a time:
```bash
bash tests/run_all.sh
```
It prints one verdict with the exit code per file and exits non-zero if any test
fails, is missing, or is not listed in `tests/run_all.sh`. When you add a test, add
its name to that list. If it needs the main loop to start jobs but is not about the
resource limits, call `pin_resource_readings` right after sourcing `test_helper.sh`, so
a busy computer cannot hold the jobs back.

Each test runs in its own private copy of `bin/`, `sql/` and `tests/` under
`${TMPDIR:-/tmp}/rao-test.*`, with its own database, logs, `HOME` and `TMPDIR`. Your
`.env`, `data/`, `logs/` and running schedulers are not touched, and the copy and any
leftover test processes are removed when the test ends or is interrupted.
`test_resource_throttle_release.sh` takes real readings, so it needs `iostat`
(package `sysstat`).

Run an individual test with any of these commands:
```bash
# Test Harness
./tests/test_harness_isolation.sh       # Check tests run isolated, stop on DB init failure, clean up when aborted, and run_all.sh catches missing/failing/unlisted tests

# Resource Monitoring
./tests/test_monitor.sh                 # Check all 10 resource metrics and thresholds, that a failed reading is not 0, and that nothing is installed
./tests/test_threshold_boundary.sh      # Check check_thresholds -gt boundary semantics (at LIMIT = safe, LIMIT+1 = breach) and readings that failed
./tests/test_resource_throttle_release.sh  # Check resource gate blocks dispatch, also while a reading fails, and recovers cleanly

# Scheduler Logic
./tests/test_scheduler_logic.sh                  # Check the time and waiting rules
./tests/test_async_concurrency.sh                # Check if many boxes can work at the same time
./tests/test_sequence_mode.sh                    # Check if the helper can run boxes one by one
./tests/test_concurrency_cap.sh                  # Check that MAX_CONCURRENT_JOBS caps running jobs in both loop and --service paths
./tests/test_cap_slot_release.sh                 # Check cap slot-release granularity (freed slot allows exactly one new dispatch, not zero, not two), cap 0, the default cap, and refusal of invalid caps
./tests/test_dispatch_speed.sh                   # Check that the scheduler fills free slots promptly and waits before retrying failures
./tests/test_idle_timeout.sh                     # Check if idle jobs (no CPU activity) are detected and stopped
./tests/test_default_idle_timeout.sh             # Check that a quiet job completes with the default idle policy
./tests/test_sigterm_cleanup.sh                  # Check if the helper cleans up on shutdown signal
./tests/test_error_skip.sh                       # Check FAILED/TIMEOUT jobs are excluded from next-job retry pool within the current run
./tests/test_dedup_by_run.sh                     # Check auto-cycle dedup is scoped to run_id, replacing the 23h rolling window
./tests/test_failed_then_retry_next_cycle.sh     # Check a FAILED service is retried in a follow-on run while a service that already COMPLETED this session is NOT re-dispatched
./tests/test_no_rerun_same_session.sh            # Check a service that COMPLETED is not re-run within the same window session (waits for next window); cross-midnight window-start boundary unit coverage
./tests/test_attempt_limit.sh                   # Check per-service limits, shared manual and automatic attempts, restart recovery, and the next window
./tests/test_premature_run_close.sh              # Check natural-completion close defers while jobs are still RUNNING (no premature COMPLETED)
./tests/test_running_service_candidates.sh       # Check a running service leaves slots for other services and the cycle stays open while blocked
./tests/test_service_added_mid_cycle.sh          # Check a service inserted mid-cycle joins the current run; once COMPLETED it is not re-run the same session
./tests/test_service_deactivated_mid_cycle.sh    # Check is_active=0 mid-cycle does not abort in-flight jobs and is never re-dispatched into a later cycle

# Run Lifecycle (cycle-based history)
./tests/test_runs_schema.sh             # Check runs table + jobs.run_id migration is idempotent and the jobs indexes exist
./tests/test_run_lifecycle.sh           # Check run opens on window entry and closes COMPLETED/PARTIAL naturally
./tests/test_run_aborted_on_shutdown.sh # Check the open run is closed ABORTED on cleanup_and_exit
./tests/test_run_recovery.sh            # Check stale RUNNING runs are recovered to ABORTED on startup
./tests/test_manual_run_id.sh           # Check --service jobs pin run_id=NULL (excluded from cycle counters)
./tests/test_init_semantics.sh          # Check --init aborts the current run only (non-destructive)
./tests/test_init_run_counts.sh         # Check --init stores the aborted run's job counts for --status and undoes a failed change
./tests/test_status_runs.sh             # Check --status reports the latest run summary and counters
./tests/test_retention.sh               # Check history retention, including current-window successes with zero retention
./tests/test_log_retention.sh           # Check that cleanup removes only marked daily logs and reports deletion failures
./tests/test_job_logs.sh                # Check workload output, failure log paths, and retention of active logs
./tests/test_smoke_e2e.sh               # Drive the real bin/scheduler.sh end-to-end (--status / --service / main-loop COMPLETED + PARTIAL on window exit)
./tests/test_full_daily_cycle.sh        # Check full daily-cycle happy path end-to-end (18-assertion contract)
./tests/test_window_end_drain.sh        # Check drain_bg_jobs helper terminates tracked jobs and stamps DB
./tests/test_window_close_during_run.sh # Check window close mid-cycle drains in-flight jobs and marks run PARTIAL
./tests/test_window_deadline.sh         # Check deadline-limited waits and dispatch near the end of a working window

# Command Options
./tests/test_cli_options.sh                  # Check help and invalid arguments without starting the scheduler
./tests/test_init_option.sh                  # Check the run-abort behavior of --init (and --purge-all wipe path)
./tests/test_init_with_in_flight.sh          # Check --init refuses while a live scheduler is running, sweeps stale RUNNING to ORPHANED when proceeding
./tests/test_purge_with_in_flight.sh         # Check --purge-all refuses while a live scheduler is running and proceeds past stale lock files; --init and --purge-all refuse while the lock is held without a PID and undo a failed change
./tests/test_service_option.sh               # Check if running one box right away works
./tests/test_job_executable.sh               # Check workload settings, arguments, exit codes and timeouts
./tests/test_service_bad_input.sh            # Check --service rejects invalid names, unknown services, and cap/duplicate refusal diagnostics; services with bad names in the DB never run or hold back others; a project path with a space works; ids out of range leave no RUNNING row
./tests/test_service_main_loop_collision.sh  # Check --service refuses duplicate dispatch when main loop already has the service RUNNING
./tests/test_status_job_logs.sh              # Check --status lists the trusted job logs of failed and timed-out jobs below the table
./tests/test_status_midnight_snapshot.sh     # Check --status uses one date and time reading across midnight
./tests/test_status_output.sh                # Check the status reports
./tests/test_status_window_progress.sh       # Check window progress across manual jobs, retries, and earlier cycles
./tests/test_status_partial_aborted.sh       # Check --status renders PARTIAL/ABORTED runs and ORPHANED rows coherently

# Database
./tests/test_db_init.sh                    # Check if the helper can make its first notes
./tests/test_db_stress.sh                  # Check if the notebook is safe when many things happen
./tests/test_db_error_handling.sh          # Check how the helper handles notebook errors
./tests/test_db_query_fixes.sh             # Check database query edge cases
./tests/test_db_busy_timeout_contention.sh # Check PRAGMA busy_timeout carries contending writers through real lock holds
./tests/test_migrate_constraint.sh         # Check the status constraint migration keeps rows, run links and indexes; a failed one keeps the original and stops the scheduler

# Process & Recovery
./tests/test_orphan_status.sh              # Check if the helper detects jobs after a crash, and that damaged job rows never lead to a signal or change another job
./tests/test_orphan_recovery_fix.sh        # Check if orphaned jobs are recovered correctly
./tests/test_kill_validation.sh            # Check kill_process_tree refuses PID 0/1/empty/non-numeric (no system damage)
./tests/test_instance_lock.sh              # Check that two scheduler instances cannot run on the same DB
./tests/test_signal_isolation.sh           # Check spawned jobs ignore broadcast SIGTERM so cleanup_and_exit can walk BG_PIDS
./tests/test_sigterm_mid_window.sh         # Check SIGTERM and SIGINT mid-window both drain BG_PIDS and close run ABORTED
./tests/test_sigkill_restart_recovery.sh   # Check recovery after SIGKILL — dead PID → ORPHANED; live reparented child → recovered + reap-before-redispatch (A4 race fix)
./tests/test_manual_run_recovery.sh        # Check manual results and per-service locking across scheduler restarts
./tests/test_pid_identity.sh               # Check (PID, starttime) identity helpers used to defend against PID reuse
./tests/test_pid_reuse_defense.sh          # Check recovery and stale-expire skip kills when starttime mismatches
./tests/test_pid_reuse_cross_restart.sh    # Check recovery + stale-expire never kill an innocent process at a recycled PID
./tests/test_svc_lock_orphan_defense.sh    # Check the per-service flock prevents duplicate dispatch when an orphan subshell from a prior crash still holds the lock
./tests/test_kill_grace.sh                 # Check kill_process_tree starttime re-verification and KILL_GRACE_SEC env var
./tests/test_job_id_tracking.sh            # Check job termination/state/log updates track by job id (BG_JOB_IDS), handle invalid ids, PID write failure, restart recovery, and stale expiry
./tests/test_db_failure_recovery.sh        # Check DB write failure deferral/recovery, fast stop-flag shutdown, cycle-close deferral, startup recovery retry, and exit code 1 on shutdown DB failures

# Code Quality
./tests/test_input_validation.sh    # Check if the helper rejects bad input (SQL injection etc.) and wrong setting values, and reads .env without executing it
./tests/test_path_trust.sh          # Check every script refuses to run, and changes nothing, when another user could modify its files
./tests/test_local_keyword_fix.sh   # Check variable scoping (local keyword usage)
./tests/test_exec_redirect.sh       # Check stderr is not permanently redirected
./tests/test_skip_env_isolation.sh  # Check scheduler DB queries skip .env re-parsing and standalone marker rules
```

## Upgrading

If you previously edited `run_indexing_task` in `bin/scheduler.sh`, save your workload
command before replacing the file. Move it into the external executable described in
[Set the Command to Run](#5-set-the-command-to-run), replacing uses of `CONTAINER_NAME`
with the service name passed as `$1`. Preserve the command's exit code in the script.
Keep the executable and your `.env` with `JOB_EXECUTABLE` when deploying new versions,
then verify the migrated command with a single manual run and inspect its job log.

New daily scheduler logs are written under `LOG_DIR/scheduler/`. Older daily
logs directly under `LOG_DIR` stay in place and are outside the cleanup scope.
Update log readers to use `LOG_DIR/scheduler/scheduler_YYYYMMDD.log` for new entries.

Scripts now refuse to run from a project that other accounts can write to, and `.env` is
no longer executed. Before restarting, follow [File Permissions](#file-permissions) and
check `.env` for variables or commands. Lines such as `export KEY=VALUE` are now refused
too, so remove the `export`.

Setting values are now checked as described in [Changing the Rules](#changing-the-rules).
Fix values that used to slip through, such as `9:00`, `0.5`, `010` or a threshold above
100. `MAX_CONCURRENT_JOBS=0` used to fall back to 3 and now starts no new job; negative
and non-numeric values used to fall back too and are now refused.

Service names are now checked as described in [Add Your Batch Jobs](#4-add-your-batch-jobs).
Rename services whose name starts with `.`, `_` or `-`, or they no longer run. A job row
with a damaged name, PID or starttime is closed without sending a signal, and its id is
logged.

The database schema is updated when the scheduler starts. If a step fails, the scheduler
logs `[Error] Database migration failed` and exits without recovering or starting any job.
Existing job rows are kept; fix the `sqlite3` error printed above that line and start again.

When upgrading from a pre-(PID, starttime) version, any jobs left in the
RUNNING state by the old scheduler will lack a recorded `pid_starttime`
and **cannot be safely identity-verified** by the new code. On the next
startup the scheduler logs a `[Migration] Found N legacy RUNNING job(s)`
warning and marks those rows as ORPHANED without issuing any kill — the
PID alone could refer to a recycled, unrelated process.

Recommended drain procedure before upgrading:

1. Wait until the running scheduler has finished its jobs for this window. Changing
   `MAX_CONCURRENT_JOBS` in `.env` does not hold it back, and stopping it ends its jobs.
2. Verify with `bin/scheduler.sh --status` that no RUNNING rows remain.
3. Stop the scheduler, deploy the new code and start it again.

If you cannot drain (e.g. an unattended crash left RUNNING rows behind),
the `[Migration]` warning will tell you how many rows were affected. If
the underlying processes are still running, terminate them manually: look
up each PID recorded in the `jobs` table, confirm with
`ps -o pid,user,lstart,args -p <pid>` that it is the job you expect, then
`kill -TERM <pid>`. Verify the identity of each process before sending a signal.
After a legacy job's recorded age exceeds twice `JOB_TIMEOUT_SEC`, the stale-job
sweep can mark its row `TIMEOUT`. This only updates the record for jobs without
a recorded process start time.
