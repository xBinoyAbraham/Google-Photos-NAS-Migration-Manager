# Instructions to GitHub Copilot — Correct the Google Photos NAS Migration Project

You have already developed a project for migrating Google Photos Takeout archives to a Netgear ReadyNAS 404.

However, your implementation does not fully comply with the technical specification.

I need you to review and correct the existing project. Do not simply explain what needs changing. Inspect the existing files, identify the gaps and implement the corrections.

## 1. First understand the project

Read the complete project specification in:

`SPECIFICATION.md`

If the specification has a different filename or location, locate it in the project.

Inspect all existing source files, including:

- Watcher scripts.
- Monitoring scripts.
- Configuration files.
- State-management files.
- Logging and reporting functionality.
- Existing documentation.
- Tests.

Do not assume the existing implementation is correct.

## 2. Actual environment — DO NOT CHANGE THESE PATHS

This is a macOS project.

Source ZIP directory:

`/Users/binoyabraham/GooglePhotos-Work/Incoming`

Local extraction directory:

`/Users/binoyabraham/GooglePhotos-Work/Extracted`

NAS mount:

`/Volumes/Photos`

NAS destination:

`/Volumes/Photos/Family/Google Photos/Extracted`

Manifest:

`/Users/binoyabraham/GooglePhotos-Work/state/takeout_expected.tsv`

Logs:

`/Users/binoyabraham/GooglePhotos-Work/logs`

The NAS is a Netgear ReadyNAS 404.

These are the actual deployment paths, not example paths.

Make them configurable, but use these values as the defaults.

## 3. Required architecture

The project must contain two independent Bash scripts.

### Script 1: google_photos_nas_staging_watcher.sh

This is the execution engine.

It must:

1. Discover ZIP archives dynamically.
2. Avoid processing ZIP files still being copied.
3. Validate ZIP integrity before extraction.
4. Extract archives into individual local folders.
5. Preserve images, videos, JSON sidecars and directory structure.
6. Transfer extracted contents to the ReadyNAS.
7. Use rsync with resumable transfer support.
8. Resume interrupted transfers.
9. Prevent duplicate processing.
10. Check NAS availability and available storage.
11. Compare local and NAS file counts and sizes.
12. Support relative-path comparison and optional SHA-256 verification.
13. Maintain persistent archive state.
14. Create completion markers only after the relevant operation succeeds.
15. Maintain historical logs.
16. Never delete original ZIP archives or local extracted media.
17. Never use rsync --delete.

It must not assume archive names or numbers are fixed.

### Script 2: google_photos_monitor.sh

This is the monitoring and audit engine.

It must:

1. Display a live dashboard refreshed every 60 seconds.
2. Display all discovered archives.
3. Show the active archive and current processing stage.
4. Show local and NAS file counts and sizes.
5. Show transfer progress, speed and ETA when reliable information is available.
6. Display watcher status.
7. Display NAS availability and free storage.
8. Run an initial audit immediately.
9. Run subsequent audits every five minutes.
10. Generate timestamped audit reports.
11. Retain historical reports.
12. Detect missing files and size discrepancies.
13. Detect incomplete transfers.
14. Detect a disconnected NAS.
15. Read the watcher's persistent state.

The monitor must not:

- Start or stop the watcher.
- Execute unzip.
- Execute rsync.
- Modify media files.
- Modify original ZIP archives.
- Modify the watcher's state.
- Delete any data.
- Create completion markers.

All audit functionality must be implemented inside this monitor. Do not introduce a separate audit script.

## 4. Shared state interface

The watcher and monitor must communicate through persistent state files.

Use:

`state/watcher_state/current_status.tsv`

Also maintain individual archive status records.

The watcher owns and updates these files.

The monitor only reads them.

Use atomic file updates so that the monitor never reads partially written state.

The state must identify:

- Archive filename.
- Processing stage.
- Current status.
- Source path.
- Local extraction path.
- NAS destination path.
- Files processed.
- Bytes processed.
- Total bytes.
- Transfer speed where available.
- Last update timestamp.
- Latest error.

Do not rely exclusively on process detection or log parsing.

## 5. Correct the existing implementation

Compare the existing code against every requirement above and the full specification.

Identify:

- Missing functionality.
- Incorrect paths.
- Hardcoded archive names.
- Incorrect assumptions about manifest columns.
- Incorrect file-count calculations.
- Incorrect handling of temporary files.
- Missing resume functionality.
- Missing state persistence.
- Incorrect process detection.
- Unsafe transfer commands.
- Incomplete audit functionality.
- Incorrect completion-marker handling.
- Missing error handling.
- Duplicate or unnecessary scripts.

Correct the actual files.

Do not simply generate replacement documentation.

## 6. Important data protection rules

This project contains irreplaceable family photographs and videos.

Treat data preservation as the highest priority.

Mandatory rules:

- Never delete the original ZIP files.
- Never delete local extracted media.
- Never delete NAS media.
- Never use rsync --delete.
- Never overwrite an existing verified archive without explicit approval.
- Never treat an existing folder as proof of successful extraction.
- Never treat a successful rsync exit code as proof of full integrity.
- Never mark an archive VERIFIED when its verification has not actually passed.
- Never automatically clean up temporary files unless their ownership and safety are established.
- Never perform destructive recovery.

If an operation could overwrite or delete existing data, stop and request approval.

## 7. Development standards

Use Bash for the current implementation.

Requirements:

- macOS-compatible Bash.
- UTF-8.
- Unix LF line endings.
- Clear functions and modular design.
- Centralised configuration.
- Consistent error handling.
- Logging with timestamps.
- Locking to prevent duplicate execution.
- Safe handling of spaces in directory names.
- No hardcoded archive names.
- No unnecessary third-party dependencies.

Keep the watcher and monitor independent.

Do not combine both scripts into one large script.

## 8. Testing requirements

After correcting the implementation:

1. Run Bash syntax validation on both scripts.
2. Check that the actual source and destination paths are configured correctly.
3. Check that the manifest is parsed using its real structure.
4. Test archive discovery.
5. Test ZIP stability detection.
6. Test ZIP integrity validation.
7. Test extraction using a small test archive.
8. Test transfer using a temporary test destination.
9. Test interrupted transfer recovery.
10. Test duplicate-process prevention.
11. Test file-count and size comparisons.
12. Test audit report generation.
13. Test NAS-unavailable handling.
14. Test monitor restart behaviour.

Do not run destructive tests against the real family photo library.

Use temporary test folders and test archives.

Do not start a production extraction or transfer automatically during development.

## 9. Expected deliverables

Correct and maintain the existing project structure.

The final project should include:

- `scripts/google_photos_nas_staging_watcher.sh`
- `scripts/google_photos_monitor.sh`
- `config/config.sh`
- `SPECIFICATION.md`
- `README.md`
- `tests/`
- Appropriate state and reporting directory setup.

Avoid introducing unnecessary scripts.

The monitor must contain the complete audit functionality.

## 10. Final report

After implementation, provide a report containing:

1. Files inspected.
2. Files changed.
3. Functionality corrected.
4. Requirements still outstanding.
5. Bash syntax validation results.
6. Test results.
7. Any safety concerns.
8. Exact commands to start the watcher and monitor.

Clearly distinguish between:

- Implemented and tested.
- Implemented but not tested.
- Not implemented.

Do not claim a test passed unless you actually executed it.

**Final instruction:** The objective is to correct the existing implementation so it conforms to the Google Photos Takeout to ReadyNAS 404 specification. Preserve the existing data, paths and working functionality. Do not redesign the project unnecessarily.