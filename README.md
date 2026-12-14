# Google Photos NAS Migration Manager

A macOS automation utility for migrating Google Photos Takeout archives to a
Netgear ReadyNAS 404 using Bash and `rsync`.

## Project status

The project is initialized and ready for its specification and implementation
plan.

## Planned areas

- Google Photos Takeout ZIP extraction
- Incremental transfer to ReadyNAS
- Transfer monitoring and logging
- File inventory and size comparison
- SHA-256 verification
- Audit reports

## Development

The project uses Bash scripts and macOS command-line tools. Detailed
requirements and usage instructions will be added to `docs/`.

## Local cleanup

`google_photos_cleanup.sh` lists local ZIP archives and extracted folders that
have been verified on the NAS. It is dry-run by default:

```bash
./google_photos_cleanup.sh --dry-run
```

Deletion is intentionally gated behind both confirmation flags:

```bash
./google_photos_cleanup.sh --delete --confirm
```

The script only lists a local archive when the local extracted folder contains
files and the NAS extracted folder has at least as many files. The actual
deletion mode removes both the matching local ZIP and extracted folder.
