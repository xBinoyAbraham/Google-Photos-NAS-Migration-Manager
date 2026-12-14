#!/bin/bash

# Read-only live dashboard and audit for the Google Photos NAS migration.

# All required inputs are defined here. The script does not accept arguments
# or environment overrides.
WORK_ROOT="/Users/binoyabraham/GooglePhotos-Work"
INCOMING_DIR="$WORK_ROOT/Incoming"
EXTRACTED_DIR="$WORK_ROOT/Extracted"
NAS_MOUNT_PATH="/Volumes/Photos"
NAS_DESTINATION_DIR="$NAS_MOUNT_PATH/Family/Google Photos/Extracted"
NAS_SMB_URL="smb://xNetDataStore/Photos/Family/Google Photos/Extracted"
STATE_DIR="$WORK_ROOT/state"
WATCHER_STATE_DIR="$STATE_DIR/watcher_state"
WATCHER_STATUS_FILE="$WATCHER_STATE_DIR/current_status.tsv"
ARCHIVE_STATUS_DIR="$WATCHER_STATE_DIR/archive_status"
MANIFEST_FILE="$STATE_DIR/takeout_expected.tsv"
LOG_DIR="$WORK_ROOT/logs"
MONITOR_STATE_DIR="$STATE_DIR/monitor_state"
MONITOR_LOG_FILE="$LOG_DIR/monitor.log"
AUDIT_LOG_FILE="$LOG_DIR/monitor_audit_runner.log"
WATCHER_LOG_FILE="$LOG_DIR/watcher.log"
DASHBOARD_INTERVAL_SECONDS=60
AUDIT_INTERVAL_SECONDS=300
ZIP_INTEGRITY_CHECK=false

MONITOR_LOCK_DIR="$MONITOR_STATE_DIR/monitor.lock"
AUDIT_LOCK_DIR="$MONITOR_STATE_DIR/audit.lock"
LATEST_AUDIT_SUMMARY="$MONITOR_STATE_DIR/latest_audit.tsv"
LATEST_AUDIT_OVERALL="$MONITOR_STATE_DIR/latest_audit_overall.tsv"

AUDIT_PID=""
AUDIT_TMP_DIR=""
AUDIT_REPORT_FILE=""
NEXT_AUDIT_EPOCH=0
AUDIT_OVERALL_RESULT="PASSED"
AUDIT_MESSAGE=""
NAS_AVAILABLE="UNAVAILABLE"
NAS_FREE_BYTES="Not available"
TAB="$(printf '\t')"

case "$DASHBOARD_INTERVAL_SECONDS" in
    ''|*[!0-9]*) DASHBOARD_INTERVAL_SECONDS=60 ;;
esac
case "$AUDIT_INTERVAL_SECONDS" in
    ''|*[!0-9]*) AUDIT_INTERVAL_SECONDS=300 ;;
esac

now_epoch() {
    date '+%s'
}

format_epoch() {
    local epoch="$1"
    if date -r "$epoch" '+%Y-%m-%d %H:%M:%S %z' >/dev/null 2>&1; then
        date -r "$epoch" '+%Y-%m-%d %H:%M:%S %z'
    else
        date -d "@$epoch" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null || printf 'Not available'
    fi
}

timestamp_text() {
    date '+%Y-%m-%d %H:%M:%S %z'
}

log_monitor() {
    printf '[%s] %s\n' "$(timestamp_text)" "$*" >>"$MONITOR_LOG_FILE"
}

log_audit() {
    printf '[%s] %s\n' "$(timestamp_text)" "$*" >>"$AUDIT_LOG_FILE"
}

sanitize_tsv() {
    printf '%s' "$1" | tr '\t\r\n' '   '
}

human_size() {
    local bytes="$1"
    case "$bytes" in
        ''|*[!0-9]*) printf 'Not available'; return ;;
    esac
    awk -v bytes="$bytes" 'BEGIN {
        units[1]="B"; units[2]="KiB"; units[3]="MiB"; units[4]="GiB"; units[5]="TiB"
        value=bytes
        unit=1
        while (value >= 1024 && unit < 5) {
            value /= 1024
            unit++
        }
        if (unit == 1) printf "%d %s", value, units[unit]
        else printf "%.2f %s", value, units[unit]
    }'
}

is_watcher_running() {
    pgrep -f '[g]oogle_photos_nas_staging_watcher\.sh' >/dev/null 2>&1
}

detect_active_archive() {
    local archive=""
    archive=$(status_field_value "archive")
    if [[ -n "$archive" ]]; then
        printf '%s\n' "$archive"
        return 0
    fi

    local process_command=""
    process_command=$(ps -axo command 2>/dev/null |
        grep -E '[r]sync -a|[u]nzip' | head -1)
    archive=$(printf '%s\n' "$process_command" |
        grep -oE 'takeout-[^ /"]+' | head -1)
    archive=${archive%/}
    if [[ -n "$archive" ]]; then
        printf '%s\n' "$archive"
        return 0
    fi

    if [[ -f "$WATCHER_LOG_FILE" ]]; then
        archive=$(tail -n 300 "$WATCHER_LOG_FILE" 2>/dev/null |
            sed -n 's/.*TRANSFER: \([^ ]*\).*/\1/p' | tail -1)
        if [[ -n "$archive" ]]; then
            printf '%s\n' "$archive"
            return 0
        fi
    fi
}

detect_current_stage() {
    local stage=""
    stage=$(status_field_value "stage")
    if [[ -n "$stage" ]]; then
        printf '%s\n' "$stage"
        return 0
    fi

    local process_command=""
    process_command=$(ps -axo command 2>/dev/null |
        grep -E '[r]sync -a|[u]nzip' | head -1)
    case "$process_command" in
        *rsync*) printf 'Transfer\n'; return 0 ;;
        *unzip*) printf 'Extraction\n'; return 0 ;;
    esac

    if [[ -f "$WATCHER_LOG_FILE" ]]; then
        if tail -n 300 "$WATCHER_LOG_FILE" 2>/dev/null |
           grep -q 'STARTING .*TRANSFER'; then
            printf 'Transfer\n'
            return 0
        fi
    fi
}

quick_inventory() {
    local directory="$1"
    if [[ ! -d "$directory" ]]; then
        return 1
    fi

    local count=""
    local size_kb=""
    count=$(find "$directory" -type f \
        ! -path '*/.rsync-partial/*' \
        ! -name '.transfer-in-progress' \
        ! -name '.extraction-complete' \
        ! -name '.transfer-complete' \
        ! -name '.transfer-verified' \
        -print0 2>/dev/null |
        perl -0 -ne 'END { print $. }')
    size_kb=$(du -sk "$directory" 2>/dev/null | awk 'NR == 1 { print $1 }')

    if [[ "$count" =~ ^[0-9]+$ && "$size_kb" =~ ^[0-9]+$ ]]; then
        printf '%s\t%s\n' "$count" "$((size_kb * 1024))"
        return 0
    fi
    return 1
}

incoming_zip_count() {
    if [[ ! -d "$INCOMING_DIR" ]]; then
        printf '0\n'
        return 0
    fi
    find "$INCOMING_DIR" -type f -iname '*.zip' -print0 2>/dev/null |
        perl -0 -ne 'END { print $. }'
    printf '\n'
}

acquire_monitor_lock() {
    if mkdir "$MONITOR_LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" >"$MONITOR_LOCK_DIR/pid"
        return 0
    fi

    local existing_pid=""
    if [[ -f "$MONITOR_LOCK_DIR/pid" ]]; then
        existing_pid=$(cat "$MONITOR_LOCK_DIR/pid" 2>/dev/null)
    fi
    if [[ "$existing_pid" =~ ^[0-9]+$ ]] && kill -0 "$existing_pid" 2>/dev/null; then
        printf 'Google Photos monitor is already running (PID %s).\n' "$existing_pid" >&2
        return 1
    fi

    rm -f "$MONITOR_LOCK_DIR/pid" 2>/dev/null
    rmdir "$MONITOR_LOCK_DIR" 2>/dev/null || {
        printf 'Unable to remove stale monitor lock at %s.\n' "$MONITOR_LOCK_DIR" >&2
        return 1
    }
    mkdir "$MONITOR_LOCK_DIR" 2>/dev/null || return 1
    printf '%s\n' "$$" >"$MONITOR_LOCK_DIR/pid"
}

cleanup_monitor_lock() {
    rm -f "$MONITOR_LOCK_DIR/pid" 2>/dev/null
    rmdir "$MONITOR_LOCK_DIR" 2>/dev/null
}

shutdown_monitor() {
    log_monitor "Monitor shutdown requested."
    if [[ -n "$AUDIT_PID" ]] && kill -0 "$AUDIT_PID" 2>/dev/null; then
        kill "$AUDIT_PID" 2>/dev/null
        wait "$AUDIT_PID" 2>/dev/null
    fi
    exit 0
}

tsv_field_value() {
    local file="$1"
    local wanted_field="$2"
    local wanted_archive="${3:-}"
    [[ -f "$file" ]] || return 0

    awk -F '\t' -v wanted="$wanted_field" -v wanted_archive="$wanted_archive" '
        function lower(value) {
            return tolower(value)
        }
        function clean(value) {
            sub(/^\xef\xbb\xbf/, "", value)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            return lower(value)
        }
        BEGIN {
            default_index["timestamp"]=1
            default_index["archive"]=2
            default_index["stage"]=3
            default_index["status"]=4
            default_index["source_path"]=5
            default_index["local_extraction_path"]=6
            default_index["nas_destination_path"]=7
            default_index["files_processed"]=8
            default_index["bytes_processed"]=9
            default_index["total_bytes"]=10
            default_index["transfer_speed"]=11
            default_index["error"]=12
            default_index["transfer_progress"]=13
            default_index["estimated_time"]=14
            default_index["verification_level"]=15
        }
        NR == 1 {
            header = 0
            for (i = 1; i <= NF; i++) {
                h = clean($i)
                if (h == "timestamp" || h == "archive" || h == "stage" ||
                    h == "status" || h == "local_extraction_path" ||
                    h == "nas_destination_path" || h == "error") {
                    header = 1
                }
                index_by_name[h] = i
            }
            if (!header) {
                for (name in default_index) index_by_name[name] = default_index[name]
            }
        }
        {
            if (NR == 1 && header) next
            if (wanted_archive != "" && index_by_name["archive"] > 0 &&
                $(index_by_name["archive"]) != wanted_archive) next
            timestamp = ""
            if (index_by_name["timestamp"] > 0)
                timestamp = $(index_by_name["timestamp"])
            if (!have_row || timestamp >= latest_timestamp) {
                have_row = 1
                latest_timestamp = timestamp
                row = $0
            }
        }
        END {
            if (!have_row || index_by_name[wanted] <= 0) exit
            split(row, fields, "\t")
            print fields[index_by_name[wanted]]
        }
    ' "$file"
}

status_field_value() {
    tsv_field_value "$WATCHER_STATUS_FILE" "$1" ""
}

archive_state_file() {
    local archive="$1"
    local stem="${archive%.*}"
    local candidate=""
    for candidate in \
        "$ARCHIVE_STATUS_DIR/$archive.tsv" \
        "$ARCHIVE_STATUS_DIR/$stem.tsv" \
        "$ARCHIVE_STATUS_DIR/$archive" \
        "$ARCHIVE_STATUS_DIR/$stem"; do
        if [[ -f "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

archive_state_value() {
    local archive="$1"
    local field="$2"
    local value=""
    value=$(tsv_field_value "$WATCHER_STATUS_FILE" "$field" "$archive")
    if [[ -n "$value" ]]; then
        printf '%s\n' "$value"
        return 0
    fi
    local state_file=""
    state_file=$(archive_state_file "$archive") || return 0
    tsv_field_value "$state_file" "$field" ""
}

parse_manifest() {
    local manifest_entries="$1"
    local manifest_errors="$2"
    : >"$manifest_entries"
    : >"$manifest_errors"

    if [[ ! -f "$MANIFEST_FILE" ]]; then
        printf 'Manifest missing: %s\n' "$MANIFEST_FILE" >>"$manifest_errors"
        return 1
    fi

    awk -F '\t' -v errors="$manifest_errors" '
        function clean(value) {
            sub(/^\xef\xbb\xbf/, "", value)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            return tolower(value)
        }
        NR == 1 {
            zip_index = 0
            size_index = 0
            for (i = 1; i <= NF; i++) {
                h = clean($i)
                if (h == "zip_filename" || h == "filename" ||
                    h == "archive" || h == "archive_filename" ||
                    h == "zip_file" || h == "takeout_filename" ||
                    h == "file")
                    zip_index = i
                if (h == "expected_zip_size_bytes" ||
                    h == "expected_size_bytes" || h == "zip_size_bytes" ||
                    h == "expected_size" || h == "size_bytes" ||
                    h == "expected" || h == "size")
                    size_index = i
            }

            if (zip_index > 0 && size_index > 0) {
                header = 1
                next
            }

            if (NF >= 3 && $1 ~ /^[0-9]+$/ &&
                tolower($2) ~ /\.zip$/ && $3 ~ /^[0-9]+$/) {
                zip_index = 2
                size_index = 3
            } else if (NF >= 2 && tolower($1) ~ /\.zip$/ &&
                       $2 ~ /^[0-9]+$/) {
                zip_index = 1
                size_index = 2
            } else {
                printf "Manifest layout is not recognized; expected a header with ZIP filename and size columns or a headerless ZIP,size layout.\n" > errors
                exit 2
            }
        }
        {
            zip = $zip_index
            size = $size_index
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", zip)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", size)
            if (zip == "") next
            if (size !~ /^[0-9]+$/) {
                printf "Invalid expected ZIP size for %s: %s\n", zip, size >> errors
                size = "unknown"
            }
            print zip "\t" size
        }
    ' "$MANIFEST_FILE" >"$manifest_entries"

    local parse_status=$?
    if [[ "$parse_status" -ne 0 ]]; then
        return "$parse_status"
    fi
    if [[ ! -s "$manifest_entries" ]]; then
        printf 'Manifest contains no usable archive entries.\n' >>"$manifest_errors"
        return 2
    fi
}

manifest_size_for_archive() {
    local archive="$1"
    local manifest_entries="$2"
    awk -F '\t' -v archive="$archive" '$1 == archive { print $2; exit }' "$manifest_entries"
}

extract_archive_names() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    awk -F '\t' '
        NR == 1 {
            header = 0
            for (i = 1; i <= NF; i++) {
                h = tolower($i)
                sub(/^\xef\xbb\xbf/, "", h)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", h)
                if (h == "archive" || h == "timestamp" || h == "stage" || h == "status")
                    header = 1
                if (h == "archive") archive_index = i
            }
            if (!header) archive_index = 2
            if (header) next
        }
        archive_index > 0 && $archive_index != "" { print $archive_index }
    ' "$file"
}

create_archive_list() {
    local manifest_entries="$1"
    local archive_list="$2"
    : >"$archive_list"

    if [[ -s "$manifest_entries" ]]; then
        awk -F '\t' '{ print $1 }' "$manifest_entries" >>"$archive_list"
    fi

    if [[ -d "$INCOMING_DIR" ]]; then
        find "$INCOMING_DIR" -type f -iname '*.zip' -exec basename {} \; \
            >>"$archive_list" 2>>"$AUDIT_TMP_DIR/find_errors"
    fi

    extract_archive_names "$WATCHER_STATUS_FILE" >>"$archive_list"

    if [[ -d "$ARCHIVE_STATUS_DIR" ]]; then
        find "$ARCHIVE_STATUS_DIR" -maxdepth 1 -type f -exec basename {} \; \
            2>>"$AUDIT_TMP_DIR/find_errors" |
            sed 's/\.[^.]*$//' >>"$archive_list"
    fi

    LC_ALL=C sort -u "$archive_list" -o "$archive_list"
}

check_nas() {
    NAS_AVAILABLE="UNAVAILABLE"
    NAS_FREE_BYTES="Not available"
    if [[ ! -d "$NAS_MOUNT_PATH" || ! -d "$NAS_DESTINATION_DIR" ]]; then
        return 1
    fi
    NAS_AVAILABLE="AVAILABLE"
    local free_kb=""
    free_kb=$(df -kP "$NAS_DESTINATION_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')
    if [[ "$free_kb" =~ ^[0-9]+$ ]]; then
        NAS_FREE_BYTES=$((free_kb * 1024))
    fi
}

inventory_directory() {
    local directory="$1"
    local output_file="$2"
    local counter="$3"
    local collect_sizes="${4:-true}"
    local find_output="$AUDIT_TMP_DIR/find_${counter}"
    local find_errors="$AUDIT_TMP_DIR/find_errors_${counter}"
    local sorted_output="$AUDIT_TMP_DIR/inventory_sorted_${counter}"

    INVENTORY_COUNT="0"
    INVENTORY_SIZE="0"
    INVENTORY_SIZE_AVAILABLE="true"
    INVENTORY_PER_FILE_SIZE_AVAILABLE="true"
    INVENTORY_STATUS="UNAVAILABLE"
    INVENTORY_ERROR=""
    : >"$output_file"
    : >"$find_output"
    : >"$find_errors"

    if [[ ! -d "$directory" ]]; then
        INVENTORY_ERROR="Directory not present"
        return 1
    fi

    find "$directory" -type f \
        ! -path '*/.rsync-partial/*' \
        ! -name '.transfer-in-progress' \
        ! -name '.extraction-complete' \
        ! -name '.transfer-complete' \
        ! -name '.transfer-verified' \
        -print0 >"$find_output" 2>"$find_errors"
    local find_status=$?
    if [[ "$find_status" -ne 0 ]]; then
        INVENTORY_ERROR=$(tail -n 1 "$find_errors")
    fi

    if [[ "$find_status" -eq 0 ]]; then
        ROOT="$directory" COLLECT_SIZES="$collect_sizes" perl -0 -ne '
            chomp;
            $path = $_;
            $relative = $path;
            $relative =~ s/^\Q$ENV{ROOT}\E\///;
            if ($ENV{COLLECT_SIZES} eq "true") {
                @stat = stat($path);
                die "Unable to read file size: $path\n" unless @stat;
                print "$relative\t$stat[7]\n";
            } else {
                print "$relative\tunknown\n";
            }
        ' "$find_output" >"$output_file" 2>>"$find_errors"
        local perl_status=$?
        if [[ "$perl_status" -ne 0 ]]; then
            INVENTORY_ERROR=$(tail -n 1 "$find_errors")
        fi
    fi

    LC_ALL=C sort -t "$TAB" -k1,1 "$output_file" >"$sorted_output"
    mv "$sorted_output" "$output_file"
    read -r INVENTORY_COUNT INVENTORY_SIZE < <(
        awk -F '\t' '{ count++; total += $2 } END { print count + 0, total + 0 }' "$output_file"
    )
    if [[ "$collect_sizes" != "true" ]]; then
        INVENTORY_PER_FILE_SIZE_AVAILABLE="false"
        local size_kb=""
        size_kb=$(du -sk "$directory" 2>/dev/null | awk 'NR == 1 { print $1 }')
        if [[ "$size_kb" =~ ^[0-9]+$ ]]; then
            INVENTORY_SIZE=$((size_kb * 1024))
        else
            INVENTORY_SIZE="Not available"
            INVENTORY_SIZE_AVAILABLE="false"
        fi
    fi

    if [[ "$find_status" -eq 0 && -z "$INVENTORY_ERROR" ]]; then
        INVENTORY_STATUS="AVAILABLE"
        return 0
    fi
    return 2
}

mark_archive_warning() {
    if [[ "$ARCHIVE_RESULT" == "PASSED" ]]; then
        ARCHIVE_RESULT="WARNING"
    fi
    if [[ -n "$ARCHIVE_WARNINGS" ]]; then
        ARCHIVE_WARNINGS="$ARCHIVE_WARNINGS; "
    fi
    ARCHIVE_WARNINGS="${ARCHIVE_WARNINGS}$1"
}

mark_archive_failed() {
    ARCHIVE_RESULT="FAILED"
    if [[ -n "$ARCHIVE_ERRORS" ]]; then
        ARCHIVE_ERRORS="$ARCHIVE_ERRORS; "
    fi
    ARCHIVE_ERRORS="${ARCHIVE_ERRORS}$1"
}

state_is_in_progress() {
    local stage="$1"
    local status="$2"
    stage=$(printf '%s' "$stage" | tr '[:lower:]' '[:upper:]')
    status=$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')
    case "$stage:$status" in
        *EXTRACTING*|*VALIDATING*|*STABILISING*|*TRANSFERRING*|*VERIFYING*|*TRANSFER_PAUSED*)
            return 0 ;;
    esac
    case "$status" in
        *EXTRACTING*|*VALIDATING*|*STABILISING*|*TRANSFERRING*|*VERIFYING*|*TRANSFER_PAUSED*)
            return 0 ;;
    esac
    return 1
}

simple_yes_no() {
    case "$1" in
        AVAILABLE) printf 'YES' ;;
        MISSING) printf 'NO' ;;
        *) printf 'CHECK' ;;
    esac
}

simple_result() {
    case "$1" in
        PASSED) printf 'YES' ;;
        FAILED) printf 'NO' ;;
        *) printf 'CHECK' ;;
    esac
}

remaining_file_count() {
    local local_count="$1"
    local nas_count="$2"
    if [[ "$local_count" =~ ^[0-9]+$ && "$nas_count" =~ ^[0-9]+$ ]]; then
        local remaining=$((local_count - nas_count))
        if [[ "$remaining" -lt 0 ]]; then
            remaining=0
        fi
        printf '%s\n' "$remaining"
    else
        printf 'Not available\n'
    fi
}

transfer_status_value() {
    local local_count="$1"
    local nas_count="$2"
    if [[ "$local_count" =~ ^[0-9]+$ && "$nas_count" =~ ^[0-9]+$ ]]; then
        if [[ "$nas_count" -ge "$local_count" ]]; then
            printf '100%%\n'
        else
            awk -v local_count="$local_count" -v nas_count="$nas_count" \
                'BEGIN { printf "%.0f%%\n", (nas_count / local_count) * 100 }'
        fi
    else
        printf 'NOT AVAILABLE\n'
    fi
}

audit_archive() {
    local archive="$1"
    local manifest_entries="$2"
    local counter="$3"
    local report_file="$4"
    local summary_file="$5"

    ARCHIVE_RESULT="PASSED"
    ARCHIVE_WARNINGS=""
    ARCHIVE_ERRORS=""

    local stage=""
    local state_status=""
    local state_error=""
    local last_activity=""
    local local_path=""
    local nas_path=""
    local verification_level=""
    stage=$(archive_state_value "$archive" "stage")
    state_status=$(archive_state_value "$archive" "status")
    state_error=$(archive_state_value "$archive" "error")
    last_activity=$(archive_state_value "$archive" "timestamp")
    local_path=$(archive_state_value "$archive" "local_extraction_path")
    nas_path=$(archive_state_value "$archive" "nas_destination_path")
    verification_level=$(archive_state_value "$archive" "verification_level")

    local stem="${archive%.*}"
    [[ -n "$local_path" ]] || local_path="$EXTRACTED_DIR/$stem"
    [[ -n "$nas_path" ]] || nas_path="$NAS_DESTINATION_DIR/$stem"

    local zip_path="$INCOMING_DIR/$archive"
    local zip_status="MISSING"
    local zip_size="Not available"
    local manifest_size=""
    manifest_size=$(manifest_size_for_archive "$archive" "$manifest_entries")

    if [[ -f "$zip_path" ]]; then
        zip_status="AVAILABLE"
        zip_size=$(stat -f '%z' "$zip_path" 2>/dev/null)
        if [[ ! "$zip_size" =~ ^[0-9]+$ ]]; then
            zip_size="Not available"
            mark_archive_warning "Unable to read ZIP size."
        fi
        if [[ "$manifest_size" =~ ^[0-9]+$ && "$zip_size" =~ ^[0-9]+$ &&
              "$zip_size" -ne "$manifest_size" ]]; then
            mark_archive_failed "ZIP size mismatch: expected $manifest_size, found $zip_size."
        fi
        if [[ "$ZIP_INTEGRITY_CHECK" == "true" ]]; then
            if command -v unzip >/dev/null 2>&1; then
                if ! unzip -tqq "$zip_path" >/dev/null 2>&1; then
                    mark_archive_failed "ZIP integrity check failed."
                fi
            else
                mark_archive_warning "unzip unavailable; ZIP integrity check skipped."
            fi
        fi
    else
        if [[ "$manifest_size" =~ ^[0-9]+$ ]]; then
            if state_is_in_progress "$stage" "$state_status"; then
                mark_archive_warning "Expected ZIP is not yet available."
            else
                mark_archive_failed "Expected ZIP is missing."
            fi
        else
            mark_archive_warning "ZIP is missing and has no manifest entry."
        fi
    fi

    if [[ -z "$manifest_size" ]]; then
        mark_archive_warning "Archive is not present in the manifest."
    fi

    local local_status="MISSING"
    local local_count="Not available"
    local local_size="Not available"
    local local_inventory="$AUDIT_TMP_DIR/local_$counter.tsv"
    if [[ -d "$local_path" ]]; then
        inventory_directory "$local_path" "$local_inventory" "local_$counter" "true"
        local_count="$INVENTORY_COUNT"
        local_size="$INVENTORY_SIZE"
        if [[ "$INVENTORY_STATUS" == "AVAILABLE" ]]; then
            local_status="AVAILABLE"
        else
            local_status="UNAVAILABLE"
            mark_archive_warning "Local extraction unavailable: $INVENTORY_ERROR"
        fi
    else
        if [[ -z "$stage" && -z "$state_status" ]]; then
            mark_archive_warning "No watcher state is available for local extraction."
        elif state_is_in_progress "$stage" "$state_status"; then
            mark_archive_warning "Local extraction directory is not yet available."
        else
            mark_archive_failed "Local extraction directory is missing."
        fi
    fi

    local nas_status="MISSING"
    local nas_count="Not available"
    local nas_size="Not available"
    local nas_inventory="$AUDIT_TMP_DIR/nas_$counter.tsv"
    if [[ "$NAS_AVAILABLE" != "AVAILABLE" ]]; then
        nas_status="UNAVAILABLE"
        mark_archive_warning "NAS destination is unavailable."
    elif [[ -d "$nas_path" ]]; then
        inventory_directory "$nas_path" "$nas_inventory" "nas_$counter" "false"
        nas_count="$INVENTORY_COUNT"
        nas_size="$INVENTORY_SIZE"
        local nas_size_available="$INVENTORY_SIZE_AVAILABLE"
        local nas_per_file_size_available="$INVENTORY_PER_FILE_SIZE_AVAILABLE"
        if [[ "$INVENTORY_STATUS" == "AVAILABLE" ]]; then
            nas_status="AVAILABLE"
        else
            nas_status="UNAVAILABLE"
            mark_archive_warning "NAS archive unavailable: $INVENTORY_ERROR"
        fi
    else
        nas_status="MISSING"
        if [[ -z "$stage" && -z "$state_status" ]]; then
            mark_archive_warning "No watcher state is available for the NAS destination."
        elif state_is_in_progress "$stage" "$state_status"; then
            mark_archive_warning "NAS destination is not yet available."
        else
            mark_archive_failed "NAS destination is missing."
        fi
    fi

    local missing_count="Not available"
    local mismatch_count="0"
    local unexpected_count="0"
    if [[ "$local_status" == "AVAILABLE" && "$nas_status" == "AVAILABLE" ]]; then
        local missing_file="$AUDIT_TMP_DIR/missing_$counter.tsv"
        local mismatch_file="$AUDIT_TMP_DIR/mismatch_$counter.tsv"
        local unexpected_file="$AUDIT_TMP_DIR/unexpected_$counter.tsv"
        if join -t "$TAB" -v1 "$local_inventory" "$nas_inventory" >"$missing_file" 2>/dev/null &&
           join -t "$TAB" -v2 "$local_inventory" "$nas_inventory" >"$unexpected_file" 2>/dev/null; then
            missing_count=$(wc -l <"$missing_file" | tr -d ' ')
            unexpected_count=$(wc -l <"$unexpected_file" | tr -d ' ')
            if [[ "$missing_count" -gt 0 ]]; then
                if state_is_in_progress "$stage" "$state_status"; then
                    mark_archive_warning "$missing_count source file(s) are not yet on NAS."
                else
                    mark_archive_failed "$missing_count source file(s) are missing from NAS."
                fi
            fi
            if [[ "$nas_size_available" == "true" &&
                  "$local_size" =~ ^[0-9]+$ &&
                  "$nas_size" =~ ^[0-9]+$ &&
                  "$local_size" -ne "$nas_size" ]]; then
                mismatch_count=1
                if state_is_in_progress "$stage" "$state_status"; then
                    mark_archive_warning "Local and NAS total sizes differ."
                else
                    mark_archive_failed "Local and NAS total sizes differ."
                fi
            elif [[ "$nas_size_available" != "true" ]]; then
                mark_archive_warning "NAS total size unavailable."
            fi

            if [[ "$nas_per_file_size_available" == "true" ]]; then
                if join -t "$TAB" -o '1.1 1.2 2.2' "$local_inventory" "$nas_inventory" |
                   awk -F '\t' '$2 != $3' >"$mismatch_file"; then
                    local per_file_mismatch_count=""
                    per_file_mismatch_count=$(wc -l <"$mismatch_file" | tr -d ' ')
                    if [[ "$per_file_mismatch_count" -gt 0 ]]; then
                        mismatch_count=$((mismatch_count + per_file_mismatch_count))
                        if state_is_in_progress "$stage" "$state_status"; then
                            mark_archive_warning "$per_file_mismatch_count file size mismatch(es) are in progress."
                        else
                            mark_archive_failed "$per_file_mismatch_count file size mismatch(es) found."
                        fi
                    fi
                else
                    mark_archive_warning "Unable to compare NAS file sizes."
                fi
            else
                mark_archive_warning "NAS per-file sizes unavailable; size comparison skipped."
            fi
            if [[ "$unexpected_count" -gt 0 ]]; then
                mark_archive_warning "$unexpected_count unexpected NAS file(s) found."
            fi
        else
            mark_archive_warning "Unable to compare local and NAS inventories."
        fi
    fi

    local marker_status="None"
    local extraction_marker=""
    local transfer_marker=""
    local verification_marker=""
    for extraction_marker in "$local_path/.extraction-complete" "$nas_path/.extraction-complete"; do
        [[ -f "$extraction_marker" ]] && marker_status="Extraction complete"
    done
    for transfer_marker in "$local_path/.transfer-complete" "$nas_path/.transfer-complete"; do
        [[ -f "$transfer_marker" ]] && marker_status="Transfer complete"
    done
    for verification_marker in "$local_path/.transfer-verified" "$nas_path/.transfer-verified"; do
        [[ -f "$verification_marker" ]] && marker_status="Transfer verified"
    done

    local upper_stage=""
    local upper_status=""
    upper_stage=$(printf '%s' "$stage" | tr '[:lower:]' '[:upper:]')
    upper_status=$(printf '%s' "$state_status" | tr '[:lower:]' '[:upper:]')

    local extraction_status="Not available"
    local transfer_status="Not available"
    local verification_status="Not available"
    if [[ -f "$local_path/.extraction-complete" || -f "$nas_path/.extraction-complete" ||
          "$upper_status" == "EXTRACTED" || "$upper_status" == "VERIFIED" ||
          "$upper_status" == "SKIPPED" ]]; then
        extraction_status="COMPLETE"
    elif [[ "$upper_status" == "EXTRACTION_FAILED" ]]; then
        extraction_status="FAILED"
    elif [[ "$upper_stage" == *EXTRACTING* || "$upper_status" == *EXTRACTING* ]]; then
        extraction_status="IN PROGRESS"
    fi

    if [[ -f "$local_path/.transfer-complete" || -f "$nas_path/.transfer-complete" ||
          "$upper_status" == "TRANSFERRED" || "$upper_status" == "VERIFIED" ||
          "$upper_status" == "SKIPPED" ]]; then
        transfer_status="COMPLETE"
    elif [[ "$upper_status" == "TRANSFER_FAILED" ]]; then
        transfer_status="FAILED"
    elif [[ "$upper_status" == "TRANSFER_PAUSED" ]]; then
        transfer_status="PAUSED"
    elif [[ "$upper_stage" == *TRANSFERRING* || "$upper_status" == *TRANSFERRING* ]]; then
        transfer_status="IN PROGRESS"
    fi

    if [[ -f "$local_path/.transfer-verified" || -f "$nas_path/.transfer-verified" ||
          "$upper_status" == "VERIFIED" ]]; then
        verification_status="VERIFIED"
    elif [[ "$upper_status" == "SKIPPED" ]]; then
        verification_status="SKIPPED"
    elif [[ "$upper_stage" == *VERIFYING* || "$upper_status" == *VERIFYING* ]]; then
        verification_status="IN PROGRESS"
    fi

    if [[ -z "$verification_level" ]]; then
        verification_level="Not available"
    fi
    if [[ -z "$last_activity" ]]; then
        last_activity="Not available"
    fi
    if [[ -z "$state_error" ]]; then
        state_error="None"
    fi

    local latest_error="$state_error"
    if [[ "$ARCHIVE_RESULT" != "PASSED" && -n "$ARCHIVE_ERRORS" ]]; then
        latest_error="$ARCHIVE_ERRORS"
    elif [[ "$ARCHIVE_RESULT" == "WARNING" && -n "$ARCHIVE_WARNINGS" ]]; then
        latest_error="$ARCHIVE_WARNINGS"
    fi
    if [[ "$ARCHIVE_RESULT" != "PASSED" && -n "$latest_error" &&
          -z "$AUDIT_MESSAGE" ]]; then
        AUDIT_MESSAGE="${AUDIT_MESSAGE}${archive}: ${latest_error}"
    fi

    local safe_archive=""
    local safe_latest_error=""
    local safe_errors=""
    local safe_warnings=""
    safe_archive=$(sanitize_tsv "$archive")
    safe_latest_error=$(sanitize_tsv "$latest_error")
    safe_errors=$(sanitize_tsv "$ARCHIVE_ERRORS")
    safe_warnings=$(sanitize_tsv "$ARCHIVE_WARNINGS")

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(timestamp_text)" "$safe_archive" "$zip_status" "$zip_size" \
        "$local_status" "$local_count" "$local_size" "$nas_status" \
        "$nas_count" "$nas_size" "$missing_count" "$unexpected_count" \
        "$extraction_status" "$transfer_status" "$verification_status" \
        "$last_activity" "$safe_latest_error" "$ARCHIVE_RESULT" >>"$summary_file"

    local completion_status=""
    completion_status=$(simple_result "$ARCHIVE_RESULT")
    if state_is_in_progress "$stage" "$state_status"; then
        completion_status="IN PROGRESS"
    fi
    local remaining_count=""
    local transfer_status=""
    remaining_count=$(remaining_file_count "$local_count" "$nas_count")
    transfer_status=$(transfer_status_value "$local_count" "$nas_count")

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$safe_archive" "$(simple_yes_no "$local_status")" \
        "$(simple_yes_no "$nas_status")" "$local_count" "$nas_count" \
        "$remaining_count" "$(human_size "$local_size")" \
        "$(human_size "$nas_size")" "$transfer_status" "$completion_status" \
        "$zip_status" "$zip_size" "$missing_count" "$mismatch_count" \
        "$unexpected_count" "$marker_status" "$verification_level" \
        "$last_activity" "$safe_errors" "$safe_warnings" \
        "$ARCHIVE_RESULT" >>"$report_file"

    if [[ "$ARCHIVE_RESULT" == "FAILED" ]]; then
        AUDIT_OVERALL_RESULT="FAILED"
    elif [[ "$ARCHIVE_RESULT" == "WARNING" && "$AUDIT_OVERALL_RESULT" != "FAILED" ]]; then
        AUDIT_OVERALL_RESULT="WARNING"
    fi
}

create_unique_report_path() {
    local timestamp=""
    local report=""
    while :; do
        timestamp=$(date '+%Y%m%d_%H%M%S')
        report="$LOG_DIR/takeout_audit_$timestamp.txt"
        if [[ ! -e "$report" ]]; then
            printf '%s\n' "$report"
            return 0
        fi
        sleep 1
    done
}

run_audit() {
    local audit_start_epoch=""
    audit_start_epoch=$(now_epoch)
    local audit_start_text=""
    audit_start_text=$(timestamp_text)

    if ! mkdir "$AUDIT_LOCK_DIR" 2>/dev/null; then
        local existing_pid=""
        if [[ -f "$AUDIT_LOCK_DIR/pid" ]]; then
            existing_pid=$(cat "$AUDIT_LOCK_DIR/pid" 2>/dev/null)
        fi
        if [[ "$existing_pid" =~ ^[0-9]+$ ]] && kill -0 "$existing_pid" 2>/dev/null; then
            log_audit "Audit skipped because another audit is active (PID $existing_pid)."
            return 0
        fi
        rm -f "$AUDIT_LOCK_DIR/pid" 2>/dev/null
        rmdir "$AUDIT_LOCK_DIR" 2>/dev/null || {
            log_audit "Unable to remove stale audit lock."
            return 0
        }
        if ! mkdir "$AUDIT_LOCK_DIR" 2>/dev/null; then
            log_audit "Unable to acquire audit lock."
            return 0
        fi
    fi
    printf '%s\n' "$$" >"$AUDIT_LOCK_DIR/pid"
    log_audit "Audit started. Input folder: $(basename "$INCOMING_DIR") ($INCOMING_DIR)"

    AUDIT_TMP_DIR=$(mktemp -d "$MONITOR_STATE_DIR/audit.XXXXXX") || {
        log_audit "Unable to create audit temporary directory."
        rmdir "$AUDIT_LOCK_DIR" 2>/dev/null
        return 1
    }

    trap 'rm -rf "$AUDIT_TMP_DIR"; rm -f "$AUDIT_LOCK_DIR/pid"; rmdir "$AUDIT_LOCK_DIR" 2>/dev/null' EXIT

    AUDIT_REPORT_FILE=$(create_unique_report_path)
    : >"$AUDIT_REPORT_FILE"
    local summary_tmp="$AUDIT_TMP_DIR/latest_audit.tmp"
    local overall_tmp="$AUDIT_TMP_DIR/latest_audit_overall.tmp"
    local manifest_entries="$AUDIT_TMP_DIR/manifest_entries.tsv"
    local manifest_errors="$AUDIT_TMP_DIR/manifest_errors.txt"
    local archive_list="$AUDIT_TMP_DIR/archive_list.txt"

    {
        printf 'Google Photos Takeout Audit Report\n'
        printf 'Audit start: %s\n' "$audit_start_text"
        printf 'Audit report: %s\n' "$AUDIT_REPORT_FILE"
        printf 'Filename\tExtracted\tCopied to NAS\tLocal files\tNAS files\tObjects remaining\tLocal folder size\tNAS folder size\tTransfer status\t100%% complete\tZIP\tZIP size\tMissing NAS files\tSize mismatches\tUnexpected NAS files\tMarkers\tVerification level\tLast activity\tErrors\tWarnings\tResult\n'
    } >"$AUDIT_REPORT_FILE"

    {
        printf 'timestamp\tarchive\tzip_status\tzip_size\tlocal_status\tlocal_file_count\tlocal_size\t'
        printf 'nas_status\tnas_file_count\tnas_size\tmissing_nas_files\tunexpected_nas_files\t'
        printf 'extraction_status\ttransfer_status\tverification_status\tlast_activity\t'
        printf 'latest_error\taudit_result\n'
    } >"$summary_tmp"

    AUDIT_OVERALL_RESULT="PASSED"
    AUDIT_MESSAGE=""
    local manifest_status="VALID"
    if ! parse_manifest "$manifest_entries" "$manifest_errors"; then
        manifest_status="WARNING"
        AUDIT_OVERALL_RESULT="WARNING"
        AUDIT_MESSAGE="Manifest unavailable or invalid."
        printf 'Manifest warning:\n' >>"$AUDIT_REPORT_FILE"
        sed 's/^/  /' "$manifest_errors" >>"$AUDIT_REPORT_FILE"
    fi
    if [[ -s "$manifest_errors" ]]; then
        printf 'Manifest validation warnings:\n' >>"$AUDIT_REPORT_FILE"
        sed 's/^/  /' "$manifest_errors" >>"$AUDIT_REPORT_FILE"
        if [[ "$AUDIT_OVERALL_RESULT" != "FAILED" ]]; then
            AUDIT_OVERALL_RESULT="WARNING"
        fi
    fi

    check_nas
    if [[ "$NAS_AVAILABLE" != "AVAILABLE" ]]; then
        AUDIT_OVERALL_RESULT="WARNING"
        AUDIT_MESSAGE="NAS destination is unavailable."
    fi

    create_archive_list "$manifest_entries" "$archive_list"
    local archive_count=0
    local counter=0
    local archive=""
    for archive in $(cat "$archive_list"); do
        [[ -n "$archive" ]] || continue
        counter=$((counter + 1))
        archive_count=$((archive_count + 1))
        audit_archive "$archive" "$manifest_entries" "$counter" \
            "$AUDIT_REPORT_FILE" "$summary_tmp"
    done

    if [[ "$archive_count" -eq 0 ]]; then
        AUDIT_OVERALL_RESULT="WARNING"
        AUDIT_MESSAGE="No archives were discovered."
        printf 'No archives were discovered.\n' >>"$AUDIT_REPORT_FILE"
    fi

    local audit_finish_text=""
    audit_finish_text=$(timestamp_text)
    {
        printf '\nAudit finish: %s\n' "$audit_finish_text"
        printf 'Archives checked: %s\n' "$archive_count"
        printf 'NAS availability: %s\n' "$NAS_AVAILABLE"
        printf 'Available NAS storage: %s\n' "$(human_size "$NAS_FREE_BYTES")"
        printf 'Overall audit result: %s\n' "$AUDIT_OVERALL_RESULT"
    } >>"$AUDIT_REPORT_FILE"

    mv "$summary_tmp" "$LATEST_AUDIT_SUMMARY" 2>/dev/null
    printf 'timestamp\tresult\tmessage\tnas_available\tnas_free_bytes\treport_path\n' >"$overall_tmp"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$audit_finish_text" "$AUDIT_OVERALL_RESULT" \
        "$(sanitize_tsv "$AUDIT_MESSAGE")" "$NAS_AVAILABLE" \
        "$NAS_FREE_BYTES" "$AUDIT_REPORT_FILE" >>"$overall_tmp"
    mv "$overall_tmp" "$LATEST_AUDIT_OVERALL" 2>/dev/null

    log_audit "Audit finished: $AUDIT_OVERALL_RESULT, $archive_count archive(s), report $AUDIT_REPORT_FILE"
    rm -rf "$AUDIT_TMP_DIR"
    rm -f "$AUDIT_LOCK_DIR/pid"
    rmdir "$AUDIT_LOCK_DIR" 2>/dev/null
    trap - EXIT
}

start_audit() {
    if [[ -n "$AUDIT_PID" ]] && kill -0 "$AUDIT_PID" 2>/dev/null; then
        return 0
    fi
    if [[ -n "$AUDIT_PID" ]]; then
        wait "$AUDIT_PID" 2>/dev/null
        AUDIT_PID=""
    fi
    run_audit &
    AUDIT_PID=$!
    NEXT_AUDIT_EPOCH=$(( $(now_epoch) + AUDIT_INTERVAL_SECONDS ))
}

value_or_na() {
    local value="$1"
    if [[ -n "$value" ]]; then
        printf '%s' "$value"
    else
        printf 'Not available'
    fi
}

summary_field_value() {
    local archive="$1"
    local field="$2"
    local value=""
    value=$(tsv_field_value "$LATEST_AUDIT_SUMMARY" "$field" "$archive")
    if [[ -n "$value" ]]; then
        printf '%s\n' "$value"
        return 0
    fi
    if [[ "$archive" != *.zip ]]; then
        tsv_field_value "$LATEST_AUDIT_SUMMARY" "$field" "$archive.zip"
    fi
}

overall_field_value() {
    tsv_field_value "$LATEST_AUDIT_OVERALL" "$1" ""
}

render_dashboard() {
    printf '\033[2J\033[H'
    printf 'Google Photos NAS Migration Monitor\n'
    printf '\n%-24s\t%s\n' 'Input' 'Value'
    printf '%-24s\t%s\n' 'Updated' "$(timestamp_text)"
    printf '%-24s\t%s\n' 'Incoming folder' "$INCOMING_DIR"
    printf '%-24s\t%s\n' 'Local extracted folder' "$EXTRACTED_DIR"
    printf '%-24s\t%s\n' 'NAS source' "$NAS_SMB_URL"
    printf '%-24s\t%s\n' 'NAS destination' "$NAS_DESTINATION_DIR"
    printf '%-24s\t%s\n' 'Manifest' "$MANIFEST_FILE"
    printf '%-24s\t%s\n' 'Watcher state' "$WATCHER_STATUS_FILE"
    printf '%-24s\t%s\n' 'Monitor state' "$MONITOR_STATE_DIR"
    printf '%-24s\t%s\n' 'Dashboard interval' "${DASHBOARD_INTERVAL_SECONDS}s"
    printf '%-24s\t%s\n' 'Audit interval' "${AUDIT_INTERVAL_SECONDS}s"
    printf '%-24s\t%s\n' 'ZIP integrity check' "$ZIP_INTEGRITY_CHECK"
    printf '\n'

    if [[ -f "$LATEST_AUDIT_SUMMARY" ]]; then
        printf '%-34s\t%-10s\t%-12s\t%-12s\t%-12s\t%-16s\t%-22s\t%-22s\t%-16s\t%-16s\n' \
            'Filename' 'Extracted' 'Copied to NAS' 'Local files' 'NAS files' \
            'Objects remaining' 'Local folder size' 'NAS folder size' \
            'Transfer status' '100% complete'
        awk -F '\t' '
            function human(value, units, number, unit) {
                if (value !~ /^[0-9]+$/) return "Not available"
                units[1]="B"; units[2]="KiB"; units[3]="MiB"; units[4]="GiB"; units[5]="TiB"
                number=value
                unit=1
                while (number >= 1024 && unit < 5) {
                    number /= 1024
                    unit++
                }
                if (unit == 1) return sprintf("%d %s", number, units[unit])
                return sprintf("%.2f %s", number, units[unit])
            }
            function yes_no(value) {
                if (value == "AVAILABLE") return "YES"
                if (value == "MISSING") return "NO"
                return "CHECK"
            }
            function result(value) {
                if (value == "PASSED") return "YES"
                if (value == "FAILED") return "NO"
                return "CHECK"
            }
            function remaining(missing_count, local_count, nas_count, value) {
                if (missing_count ~ /^[0-9]+$/) return missing_count
                if (local_count ~ /^[0-9]+$/ && nas_count ~ /^[0-9]+$/) {
                    value=local_count-nas_count
                    if (value < 0) value=0
                    return value
                }
                return "Not available"
            }
            function transfer_status(local_count, nas_count) {
                if (local_count ~ /^[0-9]+$/ && nas_count ~ /^[0-9]+$/) {
                    if (nas_count >= local_count) return "100%"
                    return sprintf("%.0f%%", (nas_count / local_count) * 100)
                }
                return "NOT AVAILABLE"
            }
            NR > 1 {
                printf "%-34s\t%-10s\t%-12s\t%-12s\t%-12s\t%-16s\t%-22s\t%-22s\t%-16s\t%-16s\n",
                    $2, yes_no($5), yes_no($8), $6, $9,
                    remaining($11, $6, $9), human($7), human($10),
                    transfer_status($6, $9), result($18)
        }' "$LATEST_AUDIT_SUMMARY"
    else
        printf 'No audit data available yet.\n'
    fi
}

main() {
    mkdir -p "$MONITOR_STATE_DIR" "$LOG_DIR" || {
        printf 'Unable to create monitor directories.\n' >&2
        return 1
    }
    acquire_monitor_lock || return 1
    trap 'shutdown_monitor' INT TERM HUP
    trap 'cleanup_monitor_lock' EXIT

    log_monitor "Monitor startup. Input folder: $(basename "$INCOMING_DIR") ($INCOMING_DIR); NAS source: $NAS_SMB_URL; NAS destination: $NAS_DESTINATION_DIR"
    start_audit
    render_dashboard

    while :; do
        if [[ -n "$AUDIT_PID" ]] && ! kill -0 "$AUDIT_PID" 2>/dev/null; then
            wait "$AUDIT_PID" 2>/dev/null
            AUDIT_PID=""
        fi

        local now=""
        now=$(now_epoch)
        if [[ "$now" -ge "$NEXT_AUDIT_EPOCH" ]]; then
            start_audit
        fi

        sleep "$DASHBOARD_INTERVAL_SECONDS"
        render_dashboard
    done
}

main
