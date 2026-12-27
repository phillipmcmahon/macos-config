#!/bin/bash
# Mirror the NAS audio library to the Q2. Compatible with macOS Bash 3.2.
set -euo pipefail
readonly started_at=$SECONDS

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
Both methods ignore modification times and include unchanged files in
progress. Size-only estimates use entry and file counts. Checksum estimates
use source bytes, including files that need no transfer. Sizes are decimal.
The NAS reports batches of files. Q2 progress advances as files are checked,
so it can pause during a large file. ETA excludes any final write or cleanup.

Each successful run, including a preview, saves the file count, entry count
and exact regular-file bytes in ~/Library/Caches/sync-q2.last-count.
There is no preliminary scan. Before the first byte total is saved, checksum
estimates use the previous rounded report of 769 GB. Dry runs leave both
volumes unchanged.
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

check_volumes() {
    local parent_id destination_id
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
    if [[ "$mode" == --apply ]]; then
        [[ -w "$destination" || ( ! -e "$destination" && -w "$q2_volume" ) ]] ||
            fail "Cannot write to $destination"
    fi
}

check_volumes
original_ids="$source_id:$q2_id"

rsync_bin=$(type -P rsync) || fail "Cannot find rsync on PATH."
exclude='--exclude=/exclude/'
options=(-rvh "$comparison" --delete "$exclude" --stats)
if [[ "$mode" != --apply ]]; then
    options+=(--dry-run)
    printf 'DRY RUN  No files on either volume will be changed.\n'
else
    printf 'APPLY  Copying files and deleting destination-only items.\n'
fi
printf 'Source       %s/\nDestination  %s/\nComparison   %s\n\n' \
    "$source_volume" "$destination" "$comparison"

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
    if dimensions=$(stty size <&2 2>/dev/null); then
        width=${dimensions##* }
        if [[ "$width" =~ ^[1-9][0-9]*$ ]]; then columns=$width; fi
    fi
fi

# A large file can keep rsync quiet for minutes. Add a timer event on idle
# terminals without interrupting a partial line in the macOS Bash 3.2 reader.
# Without Perl the clock still updates with each progress report.
progress_events() {
    if (( ! terminal )) || [[ ! -x /usr/bin/perl ]]; then
        cat
        return
    fi
    /usr/bin/perl -e '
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

if [[ -n "${HOME:-}" ]]; then
    count_cache="$HOME/Library/Caches/sync-q2.last-count"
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

show_progress() {
    local now=$SECONDS percent=0 scan='' filled elapsed eta='--:--:--'
    local bar='####################' space='--------------------' text timing eta_label=ETA
    local done_units=$checked target=$total scan_units=$scanned scan_target=$entries
    local pair="$checked/$total" detail="$checked/$total files" over="$checked files (previously $total)"
    if [[ "$comparison" == --checksum ]]; then
        done_units=$checked_bytes
        target=$total_bytes
        scan_units=$scanned_bytes
        scan_target=$total_bytes
        if (( ! finished && scan_units >= scan_target )); then
            byte_pair 0 "$scan_units"
            scan="NAS ${pair#*/}   "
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
            scan='NAS scan 100%   '
        elif (( scan_units < scan_target )); then
            scan="NAS scan ~$((scan_units * 100 / scan_target))%   "
        elif [[ "$comparison" != --checksum ]]; then
            scan="NAS $scanned entries   "
        fi
    fi

    # Allow for growth beyond the cached total. Only success means 100%.
    timing="Elapsed $elapsed  $eta_label $eta"
    if (( ! finished && done_units >= target )); then
        text="${scan}Q2 check $over"
        if (( ${#text} + ${#timing} + 2 >= columns )); then text="Q2 $pair"; fi
    else
        if (( finished )); then
            percent=1000
        else
            percent=$((done_units * 1000 / target))
        fi
        filled=$((percent / 50))
        printf -v text '%sQ2 check [%s%s] %3d.%d%%  %s' "$scan" \
            "${bar:0:filled}" "${space:filled}" "$((percent / 10))" "$((percent % 10))" "$detail"
        # Drop the secondary file count before dropping the byte totals.
        if (( ${#text} + ${#timing} + 2 >= columns )); then
            filled=$((percent / 100))
            printf -v text '%sQ2 [%s%s] %d.%d%% %s' "${scan/ scan/}" \
                "${bar:0:filled}" "${space:filled:10-filled}" "$((percent / 10))" "$((percent % 10))" "$pair"
        fi
        if (( ${#text} + ${#timing} + 2 >= columns )); then
            text="Q2 $((percent / 10)).$((percent % 10))% $pair"
            if (( ! finished && done_units == 0 && scan_units > 0 && scan_units < scan_target )); then
                text="NAS ~$((scan_units * 100 / scan_target))%   Q2 0.0%"
            fi
        fi
        if (( ${#text} + ${#timing} + 2 >= columns )); then
            text="Q2 $((percent / 10)).$((percent % 10))%"
        fi
    fi
    if (( terminal )); then printf '\r\033[K' >&2; fi
    printf '%s  %s' "$text" "$timing" >&2
    if (( ! terminal || finished )); then printf '\n' >&2; fi
}

sync_output() {
    local line checked=0 scanned=0 finished=0 last=-1 step=0 milestone
    local print_line channel report='' last_checked=0 scan_started=$SECONDS eta_logged=0
    local first_check=-1 scanned_bytes=0 checked_bytes=0 scan_files=0 sized=0
    local id length info current_size='' file_size progress=0 target=$total
    local -a sizes
    if [[ "$comparison" == --checksum ]]; then target=$total_bytes; fi
    show_progress
    while IFS= read -r line; do
        print_line=0
        file_size=
        channel=3
        case "$line" in
            $'\001') ;;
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
                line="deleting ${line#*|*|}"
                print_line=1
                ;;
            '@send|'*|'@recv|'*|'@>f'*|'@<f'*|'@cd'*|'@.f'*)
                # %l is the exact source length. Leave any | in the name alone.
                if [[ "$line" != '@.f'* ]]; then print_line=1; fi
                line=${line#*|}
                length=${line%%|*}
                line=${line#*|}
                if [[ "$line" != */ ]]; then
                    checked=$((checked + 1))
                    if valid_bytes "$length"; then file_size=$length; fi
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
            'rsync:'*|'rsync error:'*|'rsync warning:'*|'skipping non-regular file '*)
                print_line=1
                channel=2
                ;;
            *)
                print_line=1
                if (( ! finished )) && [[ -n "$line" ]]; then channel=2; fi
                ;;
        esac
        if [[ -n "$file_size" ]]; then
            checked_bytes=$((checked_bytes + file_size))
            sized=$((sized + 1))
        fi
        if (( checked > 0 && first_check < 0 )); then first_check=$scan_started; fi
        if (( print_line )); then
            if (( terminal && ! finished )); then printf '\r\033[K' >&2; fi
            printf '%s\n' "$line" >&"$channel"
            last=-1
        fi
        if (( finished )); then continue; fi
        if [[ -z "$line" ]]; then
            finished=1
        elif (( terminal )); then
            if (( SECONDS != last || (last_checked < 2 && checked >= 2) )); then
                show_progress
                last=$SECONDS
                last_checked=$checked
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
    printf '%s %s %s %s %s %s %s\n' "$checked" "$scanned" "$scan_files" "$scanned_bytes" \
        "$sized" "$checked_bytes" "$report"
}

# Recheck the mounts after probing rsync and immediately before the only pass.
check_volumes
[[ "$source_id:$q2_id" == "$original_ids" ]] || fail "A volume changed before the sync."
if [[ "$comparison" == --checksum ]]; then
    byte_pair 0 "$total_bytes"
    printf 'Progress estimate based on %s (%s). File count estimate %d.\n' "${pair#*/}" "$byte_basis" "$total" >&2
else
    printf 'Progress estimate based on %d files (%s).\n' "$total" "$basis" >&2
fi

# Pipefail prevents a failed or interrupted sync from reporting success or
# replacing the last good cache, even if rsync has already printed its stats.
{
    result=$("$rsync_bin" "${options[@]}" "$source_volume/" "$destination/" 2>&1 |
        progress_events | sync_output)
} 3>&1
read -r checked scanned scan_files scanned_bytes sized checked_bytes report <<< "$result"
actual_counts "$report"
# A sender list is authoritative. Older rsync supplies the same information
# in itemised output. Never substitute the rounded "Total file size" value.
if (( scan_files == total )); then
    total_bytes=$scanned_bytes
elif (( sized == total )); then
    total_bytes=$checked_bytes
else
    printf 'Warning: rsync completed but reported incomplete file lengths. Cache unchanged.\n' >&2
    exit 0
fi
checked=$total
checked_bytes=$total_bytes
finished=1
show_progress
save_totals || printf 'Warning: unable to save the library totals for the next estimate.\n' >&2
