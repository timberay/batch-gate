#!/bin/bash
# tests/test_disk_threshold.sh

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_ROOT/tests/test_helper.sh"
unset DISK_THRESHOLD
source "$PROJECT_ROOT/bin/monitor.sh"

echo "[Test] Disk-specific threshold..."

# A typical installation allows disk usage up to 90%, with a shared limit of 70%.
DISK_THRESHOLD=90 check_thresholds 0 0 80 0 0 0 0 0 0 0 70
assert_eq "Disk 80 with disk limit 90 passes" "0" "$?"
assert_eq "Disk 80 with disk limit 90 has no bypass reason" "" "$LAST_BYPASS_REASON"

DISK_THRESHOLD=90 check_thresholds 0 0 91 0 0 0 0 0 0 0 70
assert_eq "Disk 91 with disk limit 90 is blocked" "1" "$?"
assert_eq "Disk 91 reason shows disk and shared limits" \
    "Disk 91% (Disk Limit: 90) (Limit: 70)" "$LAST_BYPASS_REASON"

DISK_THRESHOLD=90 check_thresholds 0 0 90 0 0 0 0 0 0 0 70
assert_eq "Disk at disk limit 90 passes" "0" "$?"
assert_eq "Disk at disk limit 90 has no bypass reason" "" "$LAST_BYPASS_REASON"

DISK_THRESHOLD=50 check_thresholds 0 0 60 0 0 0 0 0 0 0 70
assert_eq "Disk 60 with disk limit 50 is blocked" "1" "$?"

DISK_THRESHOLD=90 check_thresholds 80 0 0 0 0 0 0 0 0 0 70
assert_eq "CPU 80 still uses shared limit 70" "1" "$?"
assert_eq "CPU-only reason retains shared limit" "CPU 80% (Limit: 70)" "$LAST_BYPASS_REASON"

DISK_THRESHOLD=90 check_thresholds 80 0 95 0 0 0 0 0 0 0 70
assert_eq "CPU 80 and disk 95 are blocked" "1" "$?"
assert_eq "Combined CPU and disk reason preserves order and both limits" \
    "CPU 80%,Disk 95% (Disk Limit: 90) (Limit: 70)" "$LAST_BYPASS_REASON"

check_thresholds 0 0 70 0 0 0 0 0 0 0 70
assert_eq "Without disk limit, disk at shared limit 70 passes" "0" "$?"
assert_eq "Without disk limit, disk at shared limit has no bypass reason" "" "$LAST_BYPASS_REASON"

check_thresholds 0 0 71 0 0 0 0 0 0 0 70
assert_eq "Without disk limit, disk 71 is blocked" "1" "$?"
assert_eq "Without disk limit, disk reason is unchanged" "Disk 71% (Limit: 70)" "$LAST_BYPASS_REASON"

echo "[Test] Disk and inode measurements with fake df..."
FAKE_TOOLS="$TMPDIR/fake_tools"
DF_LOG="$TMPDIR/df_calls"
mkdir "$FAKE_TOOLS" || exit 1
cat > "$FAKE_TOOLS/df" <<'FAKE'
#!/bin/bash
echo "$*" >> "$TMPDIR/df_calls"
case "$1" in
    -hl|-hP) echo 'Filesystem Size Used Avail Use% Mounted on' ;;
    -il|-iP) echo 'Filesystem Inodes IUsed IFree IUse% Mounted on' ;;
    *) exit 1 ;;
esac

case "$1" in
    -hl|-il)
        [ "$FAKE_DF_MODE" = empty ] && exit 0
        echo '/dev/sda1 100 40 60 40% /'
        if [ "$FAKE_DF_MODE" = writable_loop ]; then
            echo '/dev/loop1 100 65 35 65% /writable'
        fi
        if [[ " $* " != *" -x squashfs "* ]]; then
            echo '/dev/loop0 100 100 0 100% /snap/image'
        fi
        ;;
    -hP|-iP)
        case "${@: -1}" in
            /) echo '/dev/sda1 100 35 65 35% /' ;;
            /test/path) echo '/dev/sdb1 100 55 45 55% /test/path' ;;
            *) exit 1 ;;
        esac
        ;;
esac
exit 0
FAKE
chmod +x "$FAKE_TOOLS/df" || exit 1

for fn in get_disk_usage get_inode_usage; do
    case "$fn" in
        get_disk_usage) path_flag=-hP ;;
        get_inode_usage) path_flag=-iP ;;
    esac

    : > "$DF_LOG"
    OUT=$(PATH="$FAKE_TOOLS:$PATH" FAKE_DF_MODE=normal "$fn")
    assert_eq "$fn excludes squashfs from all-filesystem reading" "40 rc=0" "$OUT rc=$?"
    assert_eq "$fn all-filesystem df receives -x squashfs" "1" \
        "$(grep -cE '(^| )-x squashfs( |$)' "$DF_LOG")"

    : > "$DF_LOG"
    OUT=$(PATH="$FAKE_TOOLS:$PATH" FAKE_DF_MODE=empty "$fn")
    assert_eq "$fn empty all-filesystem reading falls back to root" "35 rc=0" "$OUT rc=$?"
    assert_eq "$fn root fallback df has no squashfs exclusion" "$path_flag /" "$(tail -n 1 "$DF_LOG")"

    : > "$DF_LOG"
    OUT=$(PATH="$FAKE_TOOLS:$PATH" FAKE_DF_MODE=normal "$fn" /test/path)
    assert_eq "$fn explicit path reading" "55 rc=0" "$OUT rc=$?"
    assert_eq "$fn explicit path df has no squashfs exclusion" "$path_flag /test/path" "$(cat "$DF_LOG")"

    OUT=$(PATH="$FAKE_TOOLS:$PATH" FAKE_DF_MODE=writable_loop "$fn")
    assert_eq "$fn retains writable loop filesystems" "65 rc=0" "$OUT rc=$?"
done

print_test_summary
exit $?
