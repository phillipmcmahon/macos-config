#!/bin/bash
# Mirror the NAS audio library to the Q2. Compatible with macOS Bash 3.2.
set -eu

readonly source_volume=/Volumes/plexaudio
readonly q2_volume=/Volumes/q2
readonly destination="$q2_volume/audio"

usage() {
    cat <<EOF
Usage: ${0##*/} [--dry-run | --apply] [--size-only | --checksum]

  --dry-run    Preview copies and deletions (default).
  --apply      Copy new or changed files and delete destination-only items.
  --size-only  Skip files with matching sizes (default).
  --checksum   Compare file contents to detect same-size changes.
  --help       Show this help.

Source       $source_volume/
Destination  $destination/

The top-level exclude/ directory is skipped and protected from deletion.
Both methods ignore modification times. Checksums require reading matching
files on both volumes, even during a dry run.
EOF
}

fail() {
    printf 'ERROR  %s\n' "$1" >&2
    exit 1
}

if (( $# == 1 )) && [[ "$1" == --help || "$1" == -h ]]; then
    usage
    exit 0
fi

mode=
comparison=
for option in "$@"; do
    case "$option" in
        --dry-run|--apply)
            if [[ -n "$mode" ]]; then
                printf 'Cannot use %s after %s. Choose one run mode.\n' "$option" "$mode" >&2
                exit 2
            fi
            mode=$option
            ;;
        --size-only|--checksum)
            if [[ -n "$comparison" ]]; then
                printf 'Cannot use %s after %s. Choose one comparison method.\n' "$option" "$comparison" >&2
                exit 2
            fi
            comparison=$option
            ;;
        *)
            printf 'Unknown option: %s\n' "$option" >&2
            usage >&2
            exit 2
            ;;
    esac
done
if [[ -z "$comparison" ]]; then
    comparison=--size-only
fi

# An unmounted volume can leave an ordinary directory under /Volumes.
# Use the native macOS stat even when GNU coreutils is first on PATH.
device_id() {
    local id
    id=$(/usr/bin/stat -f '%d' "$1") || fail "Cannot inspect $1"
    [[ -n "$id" ]] || fail "No filesystem ID returned for $1"
    printf '%s\n' "$id"
}

volume_id() {
    local id
    [[ -d "$1" && ! -L "$1" ]] || fail "Mount the volume at $1 and try again."
    id=$(device_id "$1") || exit 1
    [[ "$id" != "$parent_id" ]] || fail "$1 is a directory but no volume is mounted there."
    printf '%s\n' "$id"
}

parent_id=$(device_id /Volumes)
source_id=$(volume_id "$source_volume")
q2_id=$(volume_id "$q2_volume")
[[ "$source_id" != "$q2_id" ]] || fail "Source and Q2 are on the same filesystem."
[[ -r "$source_volume" && -x "$source_volume" ]] || fail "Cannot read $source_volume"
[[ -x "$q2_volume" ]] || fail "Cannot access $q2_volume"

# rsync can create audio/ on the first live run. Never follow a redirected target.
[[ ! -L "$destination" ]] || fail "$destination is a symbolic link."
if [[ -e "$destination" ]]; then
    [[ -d "$destination" ]] || fail "$destination is not a directory."
    destination_id=$(device_id "$destination")
    [[ "$destination_id" == "$q2_id" ]] || fail "$destination is on a separate filesystem."
fi

rsync_bin=$(type -P rsync) || fail "Cannot find rsync on PATH."
options=(-rvh "$comparison" --delete --exclude='/exclude/' --stats)
if [[ "$mode" != --apply ]]; then
    options+=(--dry-run)
    printf 'DRY RUN  No files will be changed.\n'
else
    [[ -w "$destination" || ( ! -e "$destination" && -w "$q2_volume" ) ]] ||
        fail "Cannot write to $destination"
    if "$rsync_bin" --info=progress2 --version >/dev/null 2>&1; then
        options+=(--info=progress2)
    fi
    printf 'APPLY  Copying files and deleting destination-only items.\n'
fi
printf 'Source       %s/\nDestination  %s/\nComparison   %s\n\n' \
    "$source_volume" "$destination" "$comparison"

exec "$rsync_bin" "${options[@]}" "$source_volume/" "$destination/"
