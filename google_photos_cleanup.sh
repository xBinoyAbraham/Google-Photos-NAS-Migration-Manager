#!/bin/bash

# Safely list or remove local Google Photos Takeout data that has been
# verified on the NAS. Dry-run is the default.

set -u

INCOMING_DIR="${INCOMING_DIR:-/Users/binoyabraham/GooglePhotos-Work/Incoming}"
EXTRACTED_DIR="${EXTRACTED_DIR:-/Users/binoyabraham/GooglePhotos-Work/Extracted}"
NAS_DESTINATION_DIR="${NAS_DESTINATION_DIR:-/Volumes/Photos/Family/Google Photos/Extracted}"
STATE_DIR="${STATE_DIR:-/Users/binoyabraham/GooglePhotos-Work/state}"
WATCHER_STATUS_FILE="$STATE_DIR/watcher_state/current_status.tsv"
ARCHIVE_STATUS_DIR="$STATE_DIR/watcher_state/archive_status"

MODE="dry-run"
CONFIRM_DELETE=false
REPORT_FILE=""
SKIP_FILE=""

usage() {
    cat <<'EOF'
Usage:
  google_photos_cleanup.sh [--dry-run]
  google_photos_cleanup.sh --delete --confirm

Options:
  --dry-run       Show candidates without deleting anything. This is the default.
  --delete        Enable deletion. Must be paired with --confirm.
  --confirm       Confirm that the local ZIP and extracted folder should be deleted.
  -h, --help      Show this help.

Environment overrides:
  INCOMING_DIR, EXTRACTED_DIR, NAS_DESTINATION_DIR, STATE_DIR

The script only deletes local files after all of these checks pass:
  * The local extracted folder contains files.
  * The NAS extracted folder has at least as many files.
  * The local ZIP and extracted folder are regular, non-symbolic paths.
  * The state paths remain inside the configured local and NAS roots.
EOF
}

error() {
    printf 'ERROR: %s\n' "$*" >&2
}

tsv_field_value() {
    local file="$1"
    local wanted_field="$2"
    local wanted_archive="${3:-}"

    [[ -f "$file" ]] || return 0

    awk -F '\t' -v wanted="$wanted_field" -v wanted_archive="$wanted_archive" '
        function clean(value) {
            sub(/^\xef\xbb\xbf/, "", value)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            return tolower(value)
        }
        BEGIN {
            default_index["timestamp"]=1
            default_index["archive"]=2
            default_index["stage"]=3
            default_index["status"]=4
            default_index["source_path"]=5
            default_index["local_extraction_path"]=6
            default_index["nas_destination_path"]=7
            default_index["error"]=12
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

path_is_within() {
    local path="$1"
    local root="$2"
    local canonical_path=""
    local canonical_root=""

    canonical_path=$(cd -P "$path" 2>/dev/null && pwd -P) || return 1
    canonical_root=$(cd -P "$root" 2>/dev/null && pwd -P) || return 1

    [[ "$canonical_path" != "$canonical_root" &&
       "$canonical_path" == "$canonical_root/"* ]]
}

process_archive() {
    local archive="$1"
    local stem="${archive%.*}"
    local zip_path="$INCOMING_DIR/$archive"
    local local_path=""
    local nas_path=""
    local reason=""

    local_path=$(archive_state_value "$archive" "local_extraction_path")
    [[ -n "$local_path" ]] || local_path="$EXTRACTED_DIR/$stem"

    nas_path=$(archive_state_value "$archive" "nas_destination_path")
    [[ -n "$nas_path" ]] || nas_path="$NAS_DESTINATION_DIR/$stem"

    if ! path_is_within "$local_path" "$EXTRACTED_DIR"; then
        reason="local extraction path is outside the configured root"
    elif ! path_is_within "$nas_path" "$NAS_DESTINATION_DIR"; then
        reason="NAS destination path is outside the configured root"
    elif [[ ! -f "$zip_path" || -L "$zip_path" ]]; then
        reason="ZIP is missing or symbolic"
    elif [[ ! -d "$local_path" || -L "$local_path" ]]; then
        reason="local extracted folder is missing or symbolic"
    elif [[ ! -d "$nas_path" || -L "$nas_path" ]]; then
        reason="NAS extracted folder is missing or symbolic"
    fi

    if [[ -n "$reason" ]]; then
        printf '%s\t%s\n' "$archive" "$reason" >>"$SKIP_FILE"
        return 0
    fi

    local local_count=""
    local nas_count=""
    local_count=$(find "$local_path" -type f \
        ! -name '.transfer-*' ! -name '.extraction-*' \
        -print 2>/dev/null | wc -l | tr -d ' ')
    nas_count=$(find "$nas_path" -type f \
        ! -name '.transfer-*' ! -name '.extraction-*' \
        -print 2>/dev/null | wc -l | tr -d ' ')

    if [[ ! "$local_count" =~ ^[0-9]+$ || ! "$nas_count" =~ ^[0-9]+$ ]]; then
        printf '%s\tunable to count local or NAS files\n' "$archive" >>"$SKIP_FILE"
        return 0
    fi
    if [[ "$local_count" -eq 0 ]]; then
        printf '%s\tlocal extracted folder contains no files\n' "$archive" >>"$SKIP_FILE"
        return 0
    fi
    if [[ "$nas_count" -lt "$local_count" ]]; then
        printf '%s\tNAS has %s files; local has %s\n' \
            "$archive" "$nas_count" "$local_count" >>"$SKIP_FILE"
        return 0
    fi

    if [[ "$MODE" == "dry-run" ]]; then
        printf '%s\t%s\t%s\n' "$archive" "$zip_path" "$local_path" >>"$REPORT_FILE"
        return 0
    fi

    printf 'DELETE  %s\n' "$archive"
    rm -f -- "$zip_path" || {
        error "Could not remove ZIP: $zip_path"
        return 1
    }
    rm -rf -- "$local_path" || {
        error "Could not remove extracted folder: $local_path"
        return 1
    }
}

print_dry_run_table() {
    local eligible_count=0
    local skipped_count=0

    eligible_count=$(wc -l <"$REPORT_FILE" | tr -d ' ')
    skipped_count=$(wc -l <"$SKIP_FILE" | tr -d ' ')
    LC_ALL=C sort -o "$REPORT_FILE" "$REPORT_FILE"

    printf '\nDRY RUN: Local items that would be deleted\n'
    printf '%-40s\t%-78s\t%-78s\n' 'Archive' 'ZIP file' 'Extracted folder'
    printf '%-40s\t%-78s\t%-78s\n' \
        '----------------------------------------' \
        '------------------------------------------------------------------------------' \
        '------------------------------------------------------------------------------'

    if [[ "$eligible_count" -eq 0 ]]; then
        printf '%-40s\t%-78s\t%-78s\n' '(none)' '(none)' '(none)'
    else
        while IFS=$'\t' read -r archive zip_path local_path; do
            printf '%-40s\t%-78s\t%-78s\n' "$archive" "$zip_path" "$local_path"
        done <"$REPORT_FILE"
    fi

    printf '\nSummary: %s eligible, %s skipped\n' "$eligible_count" "$skipped_count"
    printf 'ZIP files to delete: %s\n' "$eligible_count"
    printf 'Extracted folders to delete: %s\n' "$eligible_count"
}

parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                MODE="dry-run"
                ;;
            --delete)
                MODE="delete"
                ;;
            --confirm)
                CONFIRM_DELETE=true
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                error "Unknown option: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done

    if [[ "$MODE" == "delete" && "$CONFIRM_DELETE" != "true" ]]; then
        error "Deletion requires --delete --confirm."
        exit 2
    fi
    if [[ "$MODE" == "dry-run" && "$CONFIRM_DELETE" == "true" ]]; then
        error "--confirm can only be used with --delete."
        exit 2
    fi
}

main() {
    parse_arguments "$@"

    if [[ ! -d "$INCOMING_DIR" ]]; then
        error "Incoming directory is unavailable: $INCOMING_DIR"
        exit 1
    fi
    if [[ ! -d "$NAS_DESTINATION_DIR" ]]; then
        error "NAS destination is unavailable: $NAS_DESTINATION_DIR"
        exit 1
    fi

    REPORT_FILE=$(mktemp "${TMPDIR:-/tmp}/google_photos_cleanup_report.XXXXXX") || {
        error "Could not create a temporary report file."
        exit 1
    }
    SKIP_FILE=$(mktemp "${TMPDIR:-/tmp}/google_photos_cleanup_skips.XXXXXX") || {
        error "Could not create a temporary skip file."
        rm -f -- "$REPORT_FILE"
        exit 1
    }
    trap 'rm -f -- "$REPORT_FILE" "$SKIP_FILE"' EXIT

    local archive=""
    local found=false
    local failure=false

    while IFS= read -r -d '' archive; do
        found=true
        process_archive "${archive##*/}" || failure=true
    done < <(find "$INCOMING_DIR" -maxdepth 1 -type f -name '*.zip' -print0)

    if [[ "$found" != "true" ]]; then
        printf 'No ZIP files found in %s\n' "$INCOMING_DIR"
    fi
    if [[ "$MODE" == "dry-run" ]]; then
        print_dry_run_table
    fi
    if [[ "$failure" == "true" ]]; then
        exit 1
    fi
}

main "$@"
