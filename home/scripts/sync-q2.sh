#!/bin/sh
# shellcheck shell=bash
# sync-q2.sh
# Mirror the contents of plexaudio/ into q2/audio/ on macOS or Synology DSM.
#
# With no arguments, preview changes using file sizes. Only --apply may
# change the mirror, including deleting destination-only and excluded items.
# On macOS, rsync performs the copy. On DSM, rsync plans the changes and
# Btrfs reflinks share file data until either copy is modified.
#
# --verify-timestamps checks the DSM destination independently. Keep it
# ahead of sync setup so even a clean check produces no progress or logs.
#
# Keep this launcher compatible with /bin/sh. exec preserves the PID, so
# the chosen Bash reads the script only once, even through a symlink.
platform=$(uname -s) || exit 1
if [ "${SYNC_Q2_BASH_PID-}" != "$$" ]; then
    case "$platform" in
        Darwin) bash_bin=/bin/bash ;;
        Linux)  bash_bin=/opt/bin/bash ;;
        *) printf 'This script supports macOS and Synology DSM.\n' >&2; exit 1 ;;
    esac
    if [ ! -x "$bash_bin" ]; then
        printf 'ERROR  Cannot execute %s. Check that Bash is installed and executable.\n' "$bash_bin" >&2
        exit 126
    fi
    export SYNC_Q2_BASH_PID=$$
    exec "$bash_bin" -- "$0" "$@"
fi
unset SYNC_Q2_BASH_PID
if [ -z "${BASH_VERSION-}" ]; then
    printf 'ERROR  The selected interpreter did not start Bash.\n' >&2
    exit 126
fi

set -euo pipefail
readonly SCRIPT_VERSION="1.0"
readonly started_at=$SECONDS

# Platform paths and defaults. The Mac uses its native Bash 3.2, so keep
# the shared code compatible with that version even with Entware on DSM.
case "$platform" in
    Darwin)
        readonly source_volume=/Volumes/plexaudio
        readonly q2_volume=/Volumes/q2
        cache_dir=Library/Caches
        ;;
    Linux)
        export PATH="/opt/bin:/opt/sbin:$PATH"
        export LC_ALL=C
        readonly source_volume=/volume1/plexaudio
        readonly q2_volume=/volume1/q2
        cache_dir=.cache
        ;;
esac
readonly destination="$q2_volume/audio"
# Local time for both touch and verification, in YYYYMMDDhhmm.SS format.
readonly FIXED_TOUCH_TIME="197711040412.17"

usage() {
    cat <<EOF
sync-q2.sh $SCRIPT_VERSION

Usage: ./${0##*/} [--dry-run | --apply] [--size-only | --checksum] [--verbose]
       ./${0##*/} --verify-timestamps
       ./${0##*/} --version

  --dry-run    Preview copies and deletions (default).
  --apply      Sync, delete destination-only items, then set timestamps.
  --size-only  Skip files with matching sizes (default).
  --checksum   Compare file contents to detect same-size changes.
  --verbose    Also print individual paths and full rsync statistics.
  --version    Print the script version and exit.
  --help       Show this help.

  --verify-timestamps  Check only the Synology Btrfs destination (Python 3).
    Print each mismatching path and the affected fields (atime, mtime).
    Exit 0 for a silent match, 1 for mismatches or 2 for a check error.
    Run as the directory owner. No source share, rsync, logs or cache needed.

Source       $source_volume/
Destination  $destination/

Terminal progress updates in place once a second while rsync is active.
The latest successful preview and live run have separate change lists.
  ~/$cache_dir/sync-q2.last-dry-run.log
  ~/$cache_dir/sync-q2.last-apply.log

The source's top-level exclude/ is skipped. The mirror removes old copies
of excluded items inside audio/ on --apply, including audio/exclude/.
After each successful apply, set access and modification times on audio/
itself and all its regular files and directories, even if unchanged.
The local time is 4 November 1977 at 04:12:17. Skip this step on exFAT.
Previews never run touch. Symlinks are skipped.

Both methods ignore modification times and include unchanged files in
progress. Size-only estimates use entry and file counts. Checksum estimates
use source bytes, including files that need no transfer. Sizes are decimal.
The NAS reports batches of files. Q2 progress advances as files are checked,
so it can pause during a large file. ETA excludes any final write or cleanup.

Each successful sync or preview saves the file count, entry count
and exact regular-file bytes in ~/$cache_dir/sync-q2.last-count.
There is no preliminary scan. Before the first byte total is saved, checksum
estimates use the previous rounded report of 769 GB. Dry runs leave both
volumes unchanged.
EOF
    if [[ "$platform" == Linux ]]; then
        cat <<'EOF'

On Synology, the script starts /opt/bin/bash automatically. Syncing needs
rsync and GNU cp, mv and stat. Both shares must exist on the same
Btrfs volume. The sync skips @eaDir directories and the root
#recycle and #snapshot folders. An apply uses rsync to plan, clones the
changed files with cp --reflink=always, then runs a deletion-only pass
if needed. An empty source blocks an apply. A preview cannot verify
clone support because it leaves both shares unchanged.
EOF
    fi
}

fail() {
    printf 'ERROR  %s\n' "$1" >&2
    # Verification reserves status 1 for a completed check with mismatches.
    if [[ "$mode" == --verify-timestamps ]]; then exit 2; fi
    exit 1
}

if (( $# == 1 )) && [[ "$1" == --help || "$1" == -h ]]; then
    usage
    exit 0
fi

# Parse options before checking mounts. An empty mode is a dry run.
mode=
comparison=
verbose=0
for option in "$@"; do
    case "$option" in
        --version)
            if (( $# != 1 )); then
                printf 'Use --version on its own.\n' >&2
                exit 2
            fi
            printf 'sync-q2.sh %s\n' "$SCRIPT_VERSION"
            exit 0
            ;;
        --verify-timestamps)
            mode=$option
            (( $# == 1 )) || fail "Use --verify-timestamps on its own."
            ;;
        --verbose|-v)
            verbose=1
            ;;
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
    if [[ "$platform" == Darwin ]]; then
        id=$(/usr/bin/stat -f '%d' "$1") || fail "Cannot inspect $1"
    else
        id=$(stat -c '%d' "$1") || fail "Cannot inspect $1"
    fi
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

check_dsm_share() {
    local fs
    [[ -d "$1" && ! -L "$1" ]] || fail "Expected an existing DSM shared folder at $1"
    fs=$(stat -f -c '%T' "$1") || fail "Cannot inspect the filesystem at $1"
    [[ "$fs" == btrfs ]] || fail "$1 must be on Btrfs."
}

# DSM shares can be Btrfs subvolumes without individual mount records.
# Their device IDs can differ even when they share the same storage.
check_dsm() {
    local id point rest root_id='' src_mount='' dst_mount=''
    local device='' backing src_inode dst_inode
    [[ -r /proc/self/mountinfo ]] || fail "Cannot read the Linux mount table."
    # Fields 1 and 5 identify the mount and its path. Skip the variable
    # mount options by locating the filesystem type after the separator.
    while IFS=' ' read -r id _ _ _ point rest; do
        if [[ "$mode" == --verify-timestamps && "$point" == "$source_volume" ]]; then continue; fi
        case "$point" in
            /volume1|"$source_volume"|"$q2_volume")
                [[ "$rest" == *' - btrfs '* ]] || fail "$point is not a Btrfs mount."
                backing=${rest#* - btrfs }
                backing=${backing%% *}
                if [[ -n "$device" && "$device" != "$backing" && ! "$device" -ef "$backing" ]]; then
                    fail "The shares must be on the same Btrfs volume."
                fi
                device=$backing
                case "$point" in
                    /volume1) root_id=$id ;;
                    "$source_volume") src_mount=$id ;;
                    "$q2_volume") dst_mount=$id ;;
                esac
                ;;
            "$destination"|"$destination"/*)
                # A nested mount could expose unrelated files to --delete.
                fail "Unexpected mount inside the destination at $point"
                ;;
        esac
    done < /proc/self/mountinfo
    [[ -n "$root_id" ]] || fail "The Btrfs volume /volume1 is not mounted."
    check_dsm_share "$q2_volume"
    q2_id=$(device_id "$q2_volume")
    if [[ "$mode" == --verify-timestamps ]]; then return 0; fi

    check_dsm_share "$source_volume"
    [[ ! "$source_volume" -ef "$q2_volume" && ! "$source_volume" -ef "$destination" ]] ||
        fail "Source and destination refer to the same directory."
    source_id=$(device_id "$source_volume")
    src_inode=$(stat -c '%i' "$source_volume") || fail "Cannot inspect the source share."
    dst_inode=$(stat -c '%i' "$q2_volume") || fail "Cannot inspect the Q2 share."
    mount_ids="$device:$root_id:$src_mount:$dst_mount:$src_inode:$dst_inode"
}

check_volumes() {
    local parent_id destination_id
    mount_ids=''
    if [[ "$platform" == Darwin ]]; then
        parent_id=$(device_id /Volumes)
        source_id=$(volume_id "$source_volume")
        q2_id=$(volume_id "$q2_volume")
        [[ "$source_id" != "$q2_id" ]] || fail "Source and Q2 are on the same filesystem."
    else
        check_dsm
    fi
    if [[ "$mode" != --verify-timestamps ]]; then
        [[ -r "$source_volume" && -x "$source_volume" ]] || fail "Cannot read $source_volume"
    fi
    [[ -x "$q2_volume" ]] || fail "Cannot access $q2_volume"

    # rsync can create audio/ on the first live run. Never follow a redirected target.
    [[ ! -L "$destination" ]] || fail "$destination is a symbolic link."
    if [[ -e "$destination" ]]; then
        [[ -d "$destination" ]] || fail "$destination is not a directory."
        destination_id=$(device_id "$destination")
        [[ "$destination_id" == "$q2_id" ]] || fail "$destination is on a separate filesystem."
    fi
    if [[ "$mode" == --apply ]]; then
        [[ -w "$destination" || ( ! -e "$destination" && -w "$q2_volume" ) ]] ||
            fail "Cannot write to $destination"
    fi
}

# The same paths may refer to a different device after a remount. Compare
# against the identities captured before the first rsync invocation.
recheck_volumes() {
    check_volumes
    [[ "$source_id:$q2_id:$mount_ids" == "$original_ids" ]] || fail "A volume changed before the sync."
}

# An ordinary directory walk can update the very access times we check.
# Only the standalone NAS check needs Python. Never fall back to find.
if [[ "$mode" == --verify-timestamps ]]; then
    [[ "$platform" == Linux ]] || fail "Run --verify-timestamps on the Synology NAS. The exFAT card cannot store 1977."
    check_volumes
    [[ -d "$destination" ]] || fail "Missing audio directory: $destination"
    python_bin=$(type -P python3) || fail "Python 3 is required for --verify-timestamps."
    exec "$python_bin" -I -B - "$destination" "$FIXED_TOUCH_TIME" <<'PY'
import os
import stat
import sys
from datetime import datetime

root, stamp = sys.argv[1:]
if not hasattr(os, "O_NOATIME"):
    print("ERROR  This Python build lacks O_NOATIME. Cannot safely check access times.", file=sys.stderr)
    sys.exit(2)

flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NOATIME


def entries(path, name, parent=None):
    # Open each child relative to its parent so links cannot redirect the walk.
    try:
        fd = os.open(name, flags, dir_fd=parent)
    except PermissionError as exc:
        raise PermissionError(f"Cannot inspect {path!r} with O_NOATIME. Run as the directory owner.") from exc
    try:
        # Yield each directory itself, including audio/ and empty directories.
        # Stat regular files without opening them or reading any audio data.
        yield path, os.fstat(fd)
        for child in sorted(os.listdir(fd)):
            full = os.path.join(path, child)
            info = os.stat(child, dir_fd=fd, follow_symlinks=False)
            if stat.S_ISDIR(info.st_mode):
                yield from entries(full, child, fd)
            elif stat.S_ISREG(info.st_mode):
                yield full, info
    finally:
        os.close(fd)


try:
    # Interpret the same local wall clock time as touch -t, to the nanosecond.
    target = int(datetime.strptime(stamp, "%Y%m%d%H%M.%S").timestamp()) * 10**9
    mismatched = False
    for path, info in entries(root, root):
        bad = []
        if info.st_atime_ns != target:
            bad.append("atime")
        if info.st_mtime_ns != target:
            bad.append("mtime")
        if bad:
            # Escape embedded newlines so each item occupies one output line.
            print(f"{path!r}  {', '.join(bad)}")
            mismatched = True
except (OSError, ValueError, OverflowError, RecursionError) as exc:
    print(f"ERROR  Timestamp verification incomplete. {exc}", file=sys.stderr)
    sys.exit(2)
sys.exit(1 if mismatched else 0)
PY
fi

check_volumes
original_ids="$source_id:$q2_id:$mount_ids"

# DSM checks Btrfs above. On a Mac, identify the Q2 mount before
# attempting any timestamp changes. exFAT cannot represent 1977.
set_times=1
printf -v time_label '%s-%s-%s %s:%s:%s local time on apply (including audio/)' \
    "${FIXED_TOUCH_TIME:0:4}" "${FIXED_TOUCH_TIME:4:2}" "${FIXED_TOUCH_TIME:6:2}" \
    "${FIXED_TOUCH_TIME:8:2}" "${FIXED_TOUCH_TIME:10:2}" "${FIXED_TOUCH_TIME:13:2}"
if [[ "$platform" == Darwin ]]; then
    volume_info=$(LC_ALL=C /usr/sbin/diskutil info "$q2_volume" 2>/dev/null || true)
    fs_pattern='(File System Personality|Type \(Bundle\)):[[:blank:]]*([^[:space:]]+)'
    if [[ "$volume_info" =~ $fs_pattern ]]; then
        case "${BASH_REMATCH[2]}" in
            [Ee][Xx][Ff][Aa][Tt]) set_times=0; time_label='Skipped on exFAT' ;;
        esac
    else
        set_times=0
        time_label='Skipped because the Q2 filesystem could not be identified'
    fi
fi

rsync_bin=$(type -P rsync) || fail "Cannot find rsync on PATH."
# Use identical rules for the preview, live Mac sync and DSM deletion pass.
# The leading slash anchors exclude/ at the source root. --delete-excluded
# removes stale copies in audio/ without deleting anything from plexaudio/.
filters=(--delete-excluded '--exclude=/exclude/')
if [[ "$platform" == Linux ]]; then
    filters+=('--exclude=@eaDir/' '--exclude=/#recycle/' '--exclude=/#snapshot/')
fi
options=(-rvh "$comparison" --delete "${filters[@]}" --stats)

# Track only temporary files owned by this run. A completed clone or
# published report has already been renamed, so cleanup leaves it intact.
plan=''
clone_tmp=''
log_tmp=''
log_path=''
cleanup() {
    if [[ -n "$clone_tmp" ]]; then rm -f -- "$clone_tmp"; fi
    if [[ -n "$plan" ]]; then rm -f -- "$plan"; fi
    if [[ -n "$log_tmp" ]]; then rm -f -- "$log_tmp"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
if [[ "$mode" != --apply ]]; then
    options+=(--dry-run)
    printf 'DRY RUN  No source or destination files will be changed.\n'
elif [[ "$platform" == Linux ]]; then
    # Only the planner uses --checksum. A later deletion pass never copies data.
    options+=(--dry-run)
    plan=$(mktemp /tmp/sync-q2.XXXXXXXX) || fail "Cannot create a private change list."
    printf 'APPLY  Planning with rsync, then cloning changed files before deletions.\n'
else
    printf 'APPLY  Copying files and deleting destination-only items.\n'
fi
printf 'Source       %s/\nDestination  %s/\nComparison   %s\n' \
    "$source_volume" "$destination" "$comparison"
printf 'Timestamps   %s\n\n' "$time_label"

# Use the shell clock and keep hours above 24 for long checksum runs.
format_duration() {
    local seconds=$2
    if (( seconds < 0 )); then seconds=0; fi
    printf -v "$1" '%02d:%02d:%02d' "$((seconds / 3600))" "$((seconds / 60 % 60))" "$((seconds % 60))"
}

terminal=0
columns=150
if [[ -t 2 ]]; then
    terminal=1
    columns=80
    if dimensions=$(stty size <&2 2>/dev/null); then
        width=${dimensions##* }
        if [[ "$width" =~ ^[1-9][0-9]*$ ]]; then columns=$width; fi
    fi
fi

# Write the replacement text before erasing the tail. Clearing first can
# leave a visibly blank line between writes over an SSH connection.
status_line() {
    if (( terminal )); then
        printf '\r%s\033[K' "$1" >&2
        if (( ${2:-0} )); then printf '\n' >&2; fi
    else
        printf '%s\n' "$1" >&2
    fi
}

# A large file can keep rsync quiet for minutes. Add a timer event on idle
# terminals without interrupting a partial line in the macOS Bash 3.2 reader.
# Without Perl the clock still updates with each progress report.
perl_bin=$(type -P perl || true)
progress_events() {
    if (( ! terminal )) || [[ -z "$perl_bin" ]] || ! "$perl_bin" -Mstrict -e 1 2>/dev/null; then
        cat
        return
    fi
    # shellcheck disable=SC2016
    "$perl_bin" -e '
        use strict;
        $| = 1;
        my ($mask, $pending) = ("", "");
        vec($mask, fileno(STDIN), 1) = 1;
        while (1) {
            my $readable = $mask;
            my $ready = select($readable, undef, undef, 1);
            die "Cannot monitor rsync: $!\n" if $ready < 0;
            if (!$ready) { print "\x01\n"; next }
            my $n = sysread(STDIN, my $chunk, 65536);
            die "Cannot read rsync output: $!\n" unless defined $n;
            last unless $n;
            $pending .= $chunk;
            my $end = rindex($pending, "\n") + 1;
            print substr($pending, 0, $end, "") if $end;
        }
        print "$pending\n" if length $pending;
    '
}

# The original report was rounded by rsync -h. These defaults and the
# cache affect only the display, never rsync's comparison or delete list.
total=28339
entries=30359
total_bytes=769000000000
basis='last known file count'
byte_basis='previous report, rounded'
count_cache=
valid_count() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]]
}

# Leave room for multiplying by 1000 for percentages in Bash arithmetic.
valid_bytes() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,14})$ ]]
}

# Cache lines hold regular files, all entries, then exact file bytes.
# Accept older, shorter caches so an upgrade needs no extra NAS scan.
if [[ -n "${HOME:-}" ]]; then
    count_cache="$HOME/$cache_dir/sync-q2.last-count"
    if [[ -f "$count_cache" && ! -L "$count_cache" && -r "$count_cache" ]]; then
        {
            IFS= read -r previous || previous=
            IFS= read -r previous_entries || previous_entries=
            IFS= read -r previous_bytes || previous_bytes=
        } < "$count_cache"
        if valid_count "$previous"; then
            total=$previous
            basis='last successful run'
            if valid_count "$previous_entries" && (( previous_entries >= total )); then
                entries=$previous_entries
                if valid_bytes "$previous_bytes"; then
                    total_bytes=$previous_bytes
                    byte_basis='last successful run'
                fi
            else
                # No directory count yet. Reuse the original entry-to-file ratio.
                entries=$((total * 30359 / 28339))
            fi
        fi
    fi
fi

# Rename a sibling temporary file so readers never see a partial count.
save_totals() {
    local tmp
    [[ -n "$count_cache" && ! -L "$count_cache" ]] || return 1
    [[ ! -e "$count_cache" || -f "$count_cache" ]] || return 1
    [[ -d "${count_cache%/*}" ]] || mkdir -p "${count_cache%/*}" || return 1
    tmp=$(mktemp "$count_cache.XXXXXX") || return 1
    if ! printf '%d\n%d\n%d\n' "$total" "$entries" "$total_bytes" > "$tmp" || ! mv -f "$tmp" "$count_cache"; then
        rm -f "$tmp"
        return 1
    fi
}

# Keep the reviewable path list separate from rsync's private clone plan.
# A failed run cannot replace either of the last successful reports.
start_report() {
    local kind=dry-run
    if [[ "$mode" == --apply ]]; then kind=apply; fi
    [[ -n "$count_cache" ]] || return 1
    log_path="${count_cache%/*}/sync-q2.last-$kind.log"
    [[ ! -L "$log_path" && ( ! -e "$log_path" || -f "$log_path" ) ]] || return 1
    mkdir -p "${log_path%/*}" || return 1
    log_tmp=$(mktemp "$log_path.XXXXXX") || return 1
    printf '%s  %s  %s\nSource       %s/\nDestination  %s/\nTimestamps   %s\n\n' \
        "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$kind" "$comparison" "$source_volume" "$destination" "$time_label" > "$log_tmp"
}

finish_report() {
    [[ -n "$log_tmp" ]] || return 0
    if printf '\nFiles to copy or replace  %s\nItems to delete           %s\n' "$expected" "$deletes" >> "$log_tmp" &&
       mv -f "$log_tmp" "$log_path"; then
        log_tmp=''
        printf 'Change list  %s\n' "$log_path"
    else
        printf 'Warning: could not save the change list.\n' >&2
    fi
}

# Number of files includes directories. Use the separate regular-file count
# when available. Older versions only give the total, so use the file events.
actual_counts() {
    local report=$1 all regular
    all=${report%% *}
    all=${all//,/}
    if valid_count "$all"; then entries=$all; else entries=$scanned; fi
    total=$checked
    if [[ "$report" == *'reg: '* ]]; then
        regular=${report#*reg: }
        regular=${regular%% *}
        regular=${regular//,/}
        regular=${regular%)}
        if valid_count "$regular"; then total=$regular; fi
    elif [[ "$report" == *'(dir: '* ]]; then
        # rsync omits the reg field entirely if the directory tree is empty.
        total=0
    fi
    if (( entries < total )); then entries=$total; fi
}

# Modern rsync can report unchanged files immediately. FLIST3 supplies
# exact regular-file lengths even on a size-only pass. For checksums, use
# the generator's numeric indices to associate unchanged files with those
# lengths. Names can be escaped differently by the two rsync processes.
# Keep the sender line-buffered. Let the generator report directly and
# avoid splitting UTF-8 names into escape sequences on a shared pipe.
scan_options=(--outbuf=L -M--msgs2stderr --8-bit-output --info=name2 --debug=FLIST3)
if [[ "$comparison" == --checksum ]]; then
    scan_options+=('-M--debug=FLIST0,GENR1')
else
    scan_options+=(-M--debug=FLIST0)
fi
if "$rsync_bin" "${scan_options[@]}" --version >/dev/null 2>&1; then
    options+=("${scan_options[@]}" '--out-format=@%o|%l|%n%L')
else
    # Double itemisation includes unchanged files, sometimes in batches.
    options+=(-ii '--out-format=@%i|%l|%n%L')
fi

# Format both quantities in the same decimal unit. Never round the cache.
byte_pair() {
    local divisor=1 unit=B n=$2 a b
    if (( $1 > n )); then n=$1; fi
    if   (( n >= 1000000000000 )); then divisor=1000000000000; unit=TB
    elif (( n >= 1000000000 ));    then divisor=1000000000; unit=GB
    elif (( n >= 1000000 ));       then divisor=1000000; unit=MB
    elif (( n >= 1000 ));          then divisor=1000; unit=kB
    fi
    if (( divisor == 1 )); then
        pair="$1/$2 B"
    else
        a=$((($1 * 100 + divisor / 2) / divisor))
        b=$((($2 * 100 + divisor / 2) / divisor))
        printf -v pair '%d.%02d/%d.%02d %s' "$((a/100))" "$((a%100))" "$((b/100))" "$((b%100))" "$unit"
    fi
}

# Round the estimate up to whole seconds. Scale very large byte counts
# together only when needed to avoid overflowing the integer product.
estimate_time() {
    local seconds=$1 left=$2 done_units=$3
    while (( left > (9000000000000000000 - done_units) / seconds )); do
        left=$((left / 2))
        done_units=$(((done_units + 1) / 2))
    done
    format_duration eta "$(((seconds * left + done_units - 1) / done_units))"
}

# Keep the bar at a fixed column. On a narrow SSH screen, drop secondary
# details before shortening the bar or losing the elapsed time and ETA.
draw_bar() {
    local label=$1 short=$2 percent=$3 detail=$4 pair=$5 timing=$6 extra=$7 final=$8
    local bar='####################' space='--------------------' filled value text width
    if (( percent < 0 )); then
        value='   ...'
        filled=0
    else
        printf -v value '%3d.%d%%' "$((percent / 10))" "$((percent % 10))"
        filled=$((percent / 50))
    fi
    width=$((columns - ${#timing} - 3))
    if (( width > 90 )); then width=90; fi
    text="$label [${bar:0:filled}${space:filled}] $value  $detail"
    if (( ${#text} > width )); then
        filled=$((filled / 2))
        text="$short [${bar:0:filled}${space:filled:10-filled}] $value  $pair"
    fi
    if (( ${#text} > width )); then text="${text%  "$pair"}"; fi
    if (( ${#text} > width )); then text="$short $value"; fi
    if (( ${#text} > width )); then
        timing=${timing#Elapsed }
        width=$((columns - ${#timing} - 3))
    fi
    if (( ${#text} > width )); then text=$value; fi
    if [[ -n "$extra" ]] && (( ${#text} + ${#extra} + 3 <= width )); then text="$text   $extra"; fi
    if (( width < 1 )); then width=1; fi
    if (( terminal )); then printf -v text '%-*s' "$width" "$text"; fi
    status_line "$text  $timing" "$final"
}

# The sender scans the NAS while the receiver checks Q2. These counts
# overlap, so estimate each phase separately. Checksum work scales with
# bytes read, whereas size comparisons need one metadata check per file.
show_progress() {
    local now=$SECONDS percent=0 scan='' elapsed eta='--:--:--' eta_label=ETA
    local done_units=$checked target=$total scan_units=$scanned scan_target=$entries
    local pair="$checked/$total" detail="$checked/$total files" over="$checked files (previously $total)"
    if [[ "$comparison" == --checksum ]]; then
        done_units=$checked_bytes
        target=$total_bytes
        scan_units=$scanned_bytes
        scan_target=$total_bytes
        if (( ! finished && scan_units >= scan_target )); then
            byte_pair 0 "$scan_units"
            scan="NAS ${pair#*/}"
        fi
        byte_pair "$done_units" "$target"
        detail="$pair  $detail"
        over="$pair  $checked files"
    fi
    format_duration elapsed "$((now - started_at))"
    if (( finished )); then
        eta=00:00:00
    elif (( done_units > 0 && done_units < target && first_check >= 0 && now - first_check >= 2 )); then
        estimate_time "$((now - first_check))" "$((target - done_units))" "$done_units"
    elif (( done_units == 0 && scan_units > 0 && scan_units < scan_target && now - scan_started >= 2 )); then
        # The source can start checksumming well before the first Q2 result.
        eta_label='Scan ETA'
        estimate_time "$((now - scan_started))" "$((scan_target - scan_units))" "$scan_units"
    fi

    if (( scanned )); then
        if (( finished )); then
            scan='NAS scan 100%'
        elif (( scan_units < scan_target )); then
            scan="NAS scan ~$((scan_units * 100 / scan_target))%"
        elif [[ "$comparison" != --checksum ]]; then
            scan="NAS $scanned entries"
        fi
    fi

    # When the NAS is the only active phase, show its byte or entry
    # progress even if the terminal is too narrow for two sets of figures.
    if (( terminal && ! finished && done_units == 0 && scan_units > 0 && scan_units < scan_target )); then
        if [[ "$comparison" == --checksum ]]; then
            byte_pair "$scan_units" "$scan_target"
        else
            pair="$scan_units/$scan_target"
        fi
        draw_bar 'NAS scan' NAS "$((scan_units * 1000 / scan_target))" "$pair" "$pair" \
            "Elapsed $elapsed  ETA $eta" '' 0
        return
    fi
    if (( finished )); then
        percent=1000
    elif (( done_units >= target )); then
        # A stale cache is never grounds to claim success.
        percent=-1
        detail=$over
    else
        percent=$((done_units * 1000 / target))
    fi
    draw_bar 'Q2 check' Q2 "$percent" "$detail" "$pair" "Elapsed $elapsed  $eta_label $eta" "$scan" "$finished"
}

# Parse one stream for progress, the change report and the DSM clone plan.
# stdout returns just the counters to the calling shell. File descriptor 2
# carries progress and errors, 3 carries verbose output and 4 the report.
sync_output() {
    local line checked=0 scanned=0 finished=0 last=-1 step=0 milestone
    local print_line channel report='' scan_started=$SECONDS eta_logged=0 action
    local first_check=-1 scanned_bytes=0 checked_bytes=0 scan_files=0 sized=0
    local id length info current_size='' file_size progress=0 target=$total
    local planned=0 expected=unknown deletes=0
    local -a sizes
    if [[ "$comparison" == --checksum ]]; then target=$total_bytes; fi
    show_progress
    last=$SECONDS
    while IFS= read -r line; do
        print_line=0
        action=''
        file_size=
        channel=3
        case "$line" in
            $'\001') ;;  # Idle timer tick. Refresh the clock without counting a file.
            '[sender] make_file('*)
                scanned=$((scanned + 1))
                ;;
            '[sender] i='*)
                # Only regular files count. Ignore directory metadata, links
                # and any text resembling an attribute inside the filename.
                info=${line##* mode=}
                if [[ "$info" =~ ^010[0-7]{4}[[:space:]]len=([0-9,]+)[[:space:]]flags= ]]; then
                    length=${BASH_REMATCH[1]//,/}
                    if valid_bytes "$length"; then
                        scanned_bytes=$((scanned_bytes + length))
                        scan_files=$((scan_files + 1))
                        if [[ "$comparison" == --checksum ]]; then
                            id=${line#*=}
                            id=${id%% *}
                            if valid_count "$id"; then sizes[id]=$length; fi
                        fi
                    fi
                fi
                ;;
            'recv_generator('*')')
                # Match the receiver's file index to the sender's byte count.
                # An unchanged-file message gives a name but omits the length.
                id=${line##*,}
                id=${id%)}
                current_size=
                if valid_count "$id"; then
                    current_size=${sizes[id]-}
                    unset "sizes[$id]"
                    if [[ -n "$current_size" ]] && (( first_check < 0 )); then first_check=$SECONDS; fi
                fi
                ;;
            '[sender] expand file_list '*|'[sender] flist'*|'send_file_list done'|\
            'sending incremental file list'|'file list sent'|'generator starting pid='*|'generate_files '*) continue ;;
            '@.d'*) continue ;;
            '@del.|'*|'@*deleting'*)
                deletes=$((deletes + 1))
                line=${line#*|*|}
                action=DELETE
                print_line=$verbose
                ;;
            '@send|'*|'@recv|'*|'@>f'*|'@<f'*|'@cd'*|'@.f'*)
                # %l is the exact source length. Leave any | in the name alone.
                if [[ "$line" != '@.f'* ]]; then print_line=1; fi
                line=${line#*|}
                length=${line%%|*}
                line=${line#*|}
                if [[ "$print_line" == 1 && "$line" != ./ ]]; then
                    if [[ -n "$plan" ]]; then
                        valid_bytes "$length" || fail "Invalid size in the rsync change list."
                        printf '%s|%s\n' "$length" "$line" >> "$plan" || fail "Cannot save the change list."
                    fi
                    if [[ "$line" != */ ]]; then planned=$((planned + 1)); fi
                fi
                if [[ "$line" != */ ]]; then
                    checked=$((checked + 1))
                    if valid_bytes "$length"; then file_size=$length; fi
                fi
                if (( print_line )); then
                    if [[ "$line" == */ ]]; then action=MKDIR; else action=COPY; fi
                    print_line=$verbose
                fi
                ;;
            *' is uptodate'|*' is up to date')
                checked=$((checked + 1))
                file_size=$current_size
                current_size=
                ;;
            'Number of files: '*)
                report=${line#Number of files: }
                print_line=1
                finished=1
                ;;
            'Number of regular files transferred: '*|'Number of files transferred: '*)
                expected=${line##* }
                expected=${expected//,/}
                if ! valid_count "$expected"; then expected=unknown; fi
                print_line=1
                ;;
            'skipping non-regular file '*)
                action=SKIP
                print_line=$verbose
                ;;
            'created directory '*|'sending file list'*) print_line=$verbose ;;
            'rsync:'*|'rsync error:'*|'rsync warning:'*)
                print_line=1
                channel=2
                ;;
            *)
                print_line=1
                if (( ! finished )) && [[ -n "$line" ]]; then channel=2; fi
                ;;
        esac
        if [[ -n "$action" ]]; then
            printf '%s\t%s\n' "$action" "$line" >&4 || fail "Cannot write the change list."
            if [[ "$action" == DELETE ]]; then line="deleting $line"; fi
        fi
        if [[ -n "$file_size" ]]; then
            checked_bytes=$((checked_bytes + file_size))
            sized=$((sized + 1))
        fi
        if (( checked > 0 && first_check < 0 )); then first_check=$scan_started; fi
        if (( print_line && (verbose || channel == 2) )); then
            if (( terminal && ! finished )) && [[ "$channel" == 2 || -t 1 ]]; then printf '\r\033[K' >&2; fi
            printf '%s\n' "$line" >&"$channel"
        fi
        if (( finished )); then continue; fi
        if [[ -z "$line" ]]; then
            finished=1
        elif (( terminal )); then
            if (( SECONDS != last )); then
                show_progress
                last=$SECONDS
            fi
        else
            # Log each 10% milestone in the same units used by the ETA.
            if [[ "$comparison" == --checksum ]]; then progress=$checked_bytes; else progress=$checked; fi
            milestone=$((progress * 10 / (target ? target : 1)))
            if (( (milestone > step && milestone < 10) ||
                  (!eta_logged && progress > 0 && progress < target && SECONDS - first_check >= 2) )); then
                show_progress
                if (( progress > 0 && SECONDS - first_check >= 2 )); then eta_logged=1; fi
                step=$milestone
            fi
        fi
    done
    if [[ -z "$plan" && "$expected" == unknown ]]; then expected=$planned; fi
    printf '%s %s %s %s %s %s %s %s %s %s\n' "$checked" "$scanned" "$scan_files" "$scanned_bytes" \
        "$sized" "$checked_bytes" "$planned" "$expected" "$deletes" "$report"
}

# rsync encodes control bytes and ambiguous backslashes as \#ooo. Decode
# exactly those sequences once. A name is never executed as shell code.
decode_path() {
    local encoded=$1 escape='\\#([0-3][0-7][0-7])' match octet byte
    relative=''
    while [[ "$encoded" =~ $escape ]]; do
        match=${BASH_REMATCH[0]}
        octet=${BASH_REMATCH[1]}
        [[ "$octet" != 000 ]] || fail "Invalid NUL in the change list."
        printf -v byte '%b' "\\0$octet"
        relative+="${encoded%%"$match"*}$byte"
        encoded=${encoded#*"$match"}
    done
    relative+="$encoded"
    case "/$relative/" in
        *'//'*|*'/../'*|*'/./'*|'/exclude/'*|*'/@eaDir/'*|'/#recycle/'*|'/#snapshot/'*)
            fail "Unsafe or excluded path in the change list: $1" ;;
    esac
}

# Walk each directory component, rejecting links even when the final file
# does not exist. Handle empty folders too. The Q2 share itself must exist.
prepare_parent() {
    local rest=$1 part src=$source_volume
    parent=$destination
    while [[ "$rest" == */* ]]; do
        part=${rest%%/*}
        rest=${rest#*/}
        parent="$parent/$part"
        src="$src/$part"
        [[ -d "$src" && ! -L "$src" ]] || fail "Source directory changed: $src"
        [[ ! -L "$parent" ]] || fail "Refusing a symbolic link at $parent"
        if [[ ! -d "$parent" ]]; then
            mkdir -- "$parent" || fail "Cannot create $parent"
        fi
    done
}

# Each clone is independent of the source. The sibling temporary file keeps
# the old destination intact until the clone succeeds and has the right size.
clone_file() {
    local src="$source_volume/$relative" dst="$destination/$relative" size
    [[ -f "$src" && ! -L "$src" ]] || fail "Source file changed: $src"
    [[ ! -L "$dst" && ( ! -e "$dst" || -f "$dst" ) ]] || fail "Unexpected file type at $dst"
    clone_tmp=$(mktemp "$parent/.sync-q2.XXXXXXXX") || fail "Cannot stage a clone in $parent"
    "$cp_bin" --reflink=always -P --preserve=mode -- "$src" "$clone_tmp" ||
        fail "Btrfs clone failed for $relative. No deletion pass will run."
    [[ -f "$clone_tmp" && ! -L "$clone_tmp" ]] || fail "Invalid clone of $relative"
    size=$(stat -c '%s' "$clone_tmp") || fail "Cannot inspect the clone of $relative"
    [[ "$size" == "$1" ]] || fail "Size changed during cloning: $relative"
    mv -fT -- "$clone_tmp" "$dst" || fail "Cannot install $dst"
    clone_tmp=''
}

# On DSM a live run starts with an rsync preview. Check its totals before
# writing anything. Finish all clones before allowing any deletions.
apply_dsm() {
    local record path relative parent cp_bin length done_files=0
    local start=$SECONDS last=-1 elapsed eta
    [[ "$planned" == "$expected" && "$checked" == "$total" ]] ||
        fail "The rsync change list is incomplete. No changes applied."
    (( total > 0 )) || fail "The source has no eligible files. Refusing to empty the mirror."
    if (( planned )); then
        cp_bin=$(type -P cp) || fail "Install GNU cp with --reflink support."
        [[ $("$cp_bin" --help 2>&1) == *--reflink* ]] ||
            fail "Install the Entware coreutils-cp package for --reflink support."
        [[ $(mv --help 2>&1) == *-T* ]] ||
            fail "Install the Entware coreutils-mv package for mv -T support."
    fi
    recheck_volumes
    if [[ ! -d "$destination" ]]; then mkdir -- "$destination"; fi
    if (( verbose )); then printf '\nApplying the plan with Btrfs reflinks (%d files).\n' "$planned"; fi
    while IFS= read -r record; do
        length=${record%%|*}
        path=${record#*|}
        decode_path "${path%/}"
        if [[ "$path" == */ ]]; then
            prepare_parent "$relative/"
            continue
        fi
        prepare_parent "$relative"
        clone_file "$length"
        done_files=$((done_files + 1))
        if (( SECONDS != last && done_files < planned )); then
            last=$SECONDS
            format_duration elapsed "$((last - started_at))"
            eta='--:--:--'
            if (( last > start )); then
                estimate_time "$((last - start))" "$((planned - done_files))" "$done_files"
            fi
            draw_bar 'Btrfs clones' Clone "$((done_files * 1000 / planned))" \
                "$done_files/$planned files" "$done_files/$planned" "Elapsed $elapsed  ETA $eta" '' 0
        fi
    done < "$plan"
    (( done_files == planned )) || fail "The clone list was interrupted. Deletions skipped."
    recheck_volumes
    if (( deletes )); then
        # --existing skips new files and --ignore-existing skips existing
        # files. Cap deletions at the preview count if the tree has changed.
        status_line "Removing destination-only items ($deletes)"
        "$rsync_bin" -r --delete --delete-delay --existing --ignore-existing \
            --max-delete="$deletes" "${filters[@]}" "$source_volume/" "$destination/"
    fi
    if (( verbose )); then printf '\nFiles cloned: %d\n' "$done_files"; fi
}

set_audio_times() {
    # Walk the destination after all writes and deletions. Depth-first
    # order leaves audio/ last. Do not follow links or recreate missing files.
    recheck_volumes
    [[ -d "$destination" && ! -L "$destination" ]] || fail "Missing audio directory: $destination"
    status_line "Setting access and modification times on audio/ and its contents"
    if ! find "$destination" -xdev -depth \( -type d -o -type f \) \
        -exec touch -c -h -a -m -t "$FIXED_TOUCH_TIME" -- {} +; then
        fail "The sync finished but some audio timestamps could not be set."
    fi
}

# Run the comparison. A missing report is recoverable, but a changed
# mount must stop the run before rsync sees either path.
if ! start_report; then
    if [[ -n "$log_tmp" ]]; then rm -f -- "$log_tmp"; log_tmp=''; fi
    printf 'Warning: cannot save the change list. Use --verbose for details.\n' >&2
fi
recheck_volumes
if [[ "$comparison" == --checksum ]]; then
    byte_pair 0 "$total_bytes"
    printf 'Progress estimate based on %s (%s). File count estimate %d.\n' "${pair#*/}" "$byte_basis" "$total" >&2
else
    printf 'Progress estimate based on %d files (%s).\n' "$total" "$basis" >&2
fi

# Trailing slashes mirror the contents of plexaudio/ directly into audio/.
# Pipefail prevents a failed or interrupted sync from reporting success or
# replacing the last good cache, even if rsync has already printed its stats.
{
    result=$("$rsync_bin" "${options[@]}" "$source_volume/" "$destination/" 2>&1 |
        progress_events | sync_output)
} 3>&1 4>>"${log_tmp:-/dev/null}"
read -r checked scanned scan_files scanned_bytes sized checked_bytes planned expected deletes report <<< "$result"
actual_counts "$report"
# A sender list is authoritative. Older rsync supplies the same information
# in itemised output. Never substitute the rounded "Total file size" value.
if (( scan_files == total )); then
    total_bytes=$scanned_bytes
elif (( sized == total )); then
    total_bytes=$checked_bytes
else
    if [[ -n "$plan" ]]; then fail "Incomplete rsync file lengths. No changes applied."; fi
    total_bytes=''
fi
if [[ -n "$plan" ]]; then apply_dsm; fi
if [[ "$mode" == --apply && "$set_times" == 1 ]]; then set_audio_times; fi
if [[ -z "$total_bytes" ]]; then
    printf 'Warning: rsync completed but reported incomplete file lengths. Cache unchanged.\n' >&2
    exit 0
fi
checked=$total
checked_bytes=$total_bytes
finished=1
show_progress
files_word=files
items_word=items
if [[ "$expected" == 1 ]]; then files_word='file'; fi
if [[ "$deletes" == 1 ]]; then items_word='item'; fi
if [[ "$mode" == --apply ]]; then
    printf 'Copied or replaced  %s %s    Deleted  %s %s\n' "$expected" "$files_word" "$deletes" "$items_word"
else
    printf 'Would copy or replace  %s %s    Would delete  %s %s\n' "$expected" "$files_word" "$deletes" "$items_word"
fi
finish_report
save_totals || printf 'Warning: unable to save the library totals for the next estimate.\n' >&2
