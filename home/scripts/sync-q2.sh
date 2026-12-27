#!/bin/sh
# shellcheck shell=bash
# sync-q2.sh
# Mirror the contents of plexaudio/ into q2/audio/ on macOS or Synology DSM.
#
# With no arguments, preview changes using file sizes. Only --apply may
# change the mirror, including deleting destination-only and excluded items.
# On macOS, rsync handles previews and copies. On DSM, protected reads
# preserve access times in previews. Live runs use rsync and Btrfs reflinks.
#
# --verify-timestamps checks the DSM destination independently. Keep it
# ahead of sync setup so even a clean check produces no progress or logs.
# --verify-access-times measures both trees around each normal DSM preview.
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
readonly SCRIPT_VERSION="1.5"
progress_open=0
readonly started_at=$SECONDS
audio_ref=uninitialised

configure_platform() {
    # Platform paths and defaults. The Mac uses its native Bash 3.2, so keep
    # the shared code compatible with that version even with Entware on DSM.
    # Directory names only. The same policy drives preflight, rsync and
    # the protected preview. The two verification walks are unfiltered.
    root_exclusions=exclude
    any_exclusions=''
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
            root_exclusions+=' #snapshot #recycle'
            any_exclusions=@eaDir
            cache_dir=.cache
            ;;
    esac
    readonly root_exclusions any_exclusions
    readonly destination="$q2_volume/audio"
    # Local time for both touch and verification, in YYYYMMDDhhmm.SS format.
    readonly FIXED_TOUCH_TIME="197711040412.17"
}

usage() {
    cat <<EOF
sync-q2.sh $SCRIPT_VERSION

Usage: ./${0##*/} [--dry-run | --apply] [--size-only | --checksum] [--verbose]
       ./${0##*/} --verify-access-times
       ./${0##*/} --verify-timestamps
       ./${0##*/} --version

  --dry-run    Preview copies and deletions (default).
  --apply      Sync, delete destination-only items, then set timestamps.
  --size-only  Skip files with matching sizes (default).
  --checksum   Compare file contents to detect same-size changes.
  --verbose    Also print individual paths and comparison statistics.
  --version    Print the script version and exit.
  --help       Show this help.

  --verify-access-times  Run both Synology dry runs and check for atime changes.
    Compare both trees before and after --size-only, then repeat for --checksum.
    Include both roots, excluded folders and all regular files and directories.
    Skip symlinks. Each successful preview updates the usual report and cache.
    Exit 0 if unchanged, 1 for differences or 2 for an incomplete check.

  --verify-timestamps  Check only the Synology Btrfs destination (Python 3).
    Print each mismatching path and the affected fields (atime, mtime).
    Exit 0 for a silent match, 1 for mismatches or 2 for a check error.
    No source share, rsync, logs or cache needed.

Source       $source_volume/
Destination  $destination/

Terminal progress updates in place during the comparison.
The latest successful preview and live run have separate change lists.
  ~/$cache_dir/sync-q2.last-dry-run.log
  ~/$cache_dir/sync-q2.last-apply.log

The source's top-level exclude/ is skipped. The mirror removes old copies
of excluded items inside audio/ on --apply, including audio/exclude/.
After each successful apply, set access and modification times on audio/
itself and all its regular files and directories, even if unchanged.
The local time is 4 November 1977 at 04:12:17. Skip this step on exFAT.
Previews never run touch. On macOS, reads may update access times.
On Synology, previews preserve file and directory access times on both
shares. Symlinks are skipped. Multiply linked files block retiming.
Both platforms refuse an apply with no eligible source files.
On macOS the copy runs without deletion. A fresh preview must match
the copied source inventory before any planned removals can proceed.
If a file would replace a non-empty directory, resolve the conflict
before applying. The script never forces recursive removal.
Avoid editing either tree during apply. A failed run can leave completed
changes in place. Review a fresh preview before retrying.

Both methods ignore modification times and include unchanged files in
progress. Size-only estimates use entry and file counts. Checksum estimates
use source bytes, including files that need no transfer. Sizes are decimal.
The NAS groups unchanged files for progress updates. Q2 progress can
pause during a large file. ETA excludes any final write or cleanup.

Each successful sync or preview saves the file count, entry count
and exact regular-file bytes in ~/$cache_dir/sync-q2.last-count.
There is no preliminary count. Before the first byte total is saved, checksum
estimates use the previous rounded report of 769 GB.
EOF
    if [[ "$platform" == Linux ]]; then
        cat <<'EOF'

On Synology, the script starts /opt/bin/bash automatically. Previews use
Python 3. With --checksum, a preview compares equal-size files directly
in 1 MiB blocks and stops at the first difference in each pair. Progress
counts the full source size once a pair is decided. On --apply, rsync
performs the checksum comparison.
Previews and timestamp checks use O_NOATIME. For items owned by another
account, the script can also rely on a verified noatime mount (or nodiratime
for directories). It stops before reading if neither protects access times.
Live syncs use rsync and GNU cp, mv and stat. Both shares must exist on
the same Btrfs volume. The sync skips @eaDir directories and the root
#recycle and #snapshot folders. An apply uses rsync to plan, clones the
changed files with cp --reflink=always and rechecks planned deletions
before removing only those paths. The script checks each planned file
before cloning and again before installation. A preview cannot test clone
support. On noatime mounts with suitable find support, only incorrect
timestamps are rewritten.
EOF
    fi
}

# Calls before setup_terminal (including usage errors) are safe.
end_progress() {
    if (( progress_open )); then
        printf '\n' >&2
        progress_open=0
    fi
}

fail() {
    end_progress
    printf 'ERROR  %s\n' "$1" >&2
    # Verification reserves status 1 for a completed check with mismatches.
    if [[ "$mode" == --verify-* ]]; then exit 2; fi
    exit 1
}

parse_options() {
    local option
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
            --verify-timestamps|--verify-access-times)
                mode=$option
                (( $# == 1 )) || fail "Use $option on its own."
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
    if [[ -z "$mode" ]]; then mode=--dry-run; fi
    if [[ -z "$comparison" ]]; then comparison=--size-only; fi
}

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
    local device='' backing src_inode dst_inode volume_options='' q2_options=''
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
                    /volume1) root_id=$id; volume_options=${rest%% *} ;;
                    "$source_volume") src_mount=$id ;;
                    "$q2_volume") dst_mount=$id; q2_options=${rest%% *} ;;
                esac
                ;;
            "$destination"|"$destination"/*)
                # A nested mount could expose unrelated files to --delete.
                fail "Unexpected mount inside the destination at $point"
                ;;
        esac
    done < /proc/self/mountinfo
    [[ -n "$root_id" ]] || fail "The Btrfs volume /volume1 is not mounted."
    # The share may have its own mount flags. Never infer noatime from
    # /volume1 when a more specific Q2 mount exists.
    noatime=0
    if [[ ",${q2_options:-$volume_options}," == *,noatime,* ]]; then noatime=1; fi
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

# A second volume can be mounted inside audio/ even when audio/ itself
# belongs to the Q2. Match whole paths, including on case-insensitive cards.
check_mac_mounts() (
    local mount_bin=/sbin/mount mounts line
    [[ -x "$mount_bin" ]] || mount_bin=/bin/mount
    mounts=$("$mount_bin") || fail "Cannot read the mount table."
    [[ -n "$mounts" ]] || fail "The mount table is empty."
    shopt -s nocasematch
    while IFS= read -r line; do
        case "$line" in
            *" on $destination/"*|*" on $destination ("*|*" on $destination type "*|*" on $destination")
                fail "Unexpected mount at or inside $destination" ;;
        esac
    done <<< "$mounts"
)

# Stop at the first regular file rsync can include. Only the top-level
# exclude directory is skipped. A regular file called exclude is eligible.
mac_has_file() {
    local path
    for path in "$1"/*; do
        [[ ! -L "$path" ]] || continue
        if [[ -f "$path" ]]; then return 0; fi
        if [[ -d "$path" ]] && ! excluded_path "${path#"$source_volume/"}"/ && mac_has_file "$path"; then
            return 0
        fi
    done
    return 1
}

require_mac_source() (
    unset GLOBIGNORE
    shopt -s dotglob nullglob
    mac_has_file "$source_volume" || fail "The source has no eligible files. Refusing to empty the mirror."
)

check_volumes() {
    local parent_id destination_id
    mount_ids=''
    if [[ "$platform" == Darwin ]]; then
        check_mac_mounts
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

    # A first apply may need to create audio/. Never follow a redirected target.
    [[ ! -L "$destination" ]] || fail "$destination is a symbolic link."
    if [[ -e "$destination" ]]; then
        [[ -d "$destination" ]] || fail "$destination is not a directory."
        destination_id=$(device_id "$destination")
        [[ "$destination_id" == "$q2_id" ]] || fail "$destination is on a separate filesystem."
    fi
    if [[ "$mode" == --apply ]]; then
        if [[ "$audio_ref" == uninitialised ]]; then
            audio_ref=missing
            if [[ -d "$destination" ]]; then pin_audio_root; fi
        fi
        [[ -w "$destination" || ( ! -e "$destination" && -w "$q2_volume" ) ]] ||
            fail "Cannot write to $destination"
    fi
}

# The same paths may refer to a different device after a remount. Compare
# against the identities captured before the first rsync invocation.
recheck_volumes() {
    check_volumes
    [[ "$source_id:$q2_id:$mount_ids" == "$original_ids" ]] || fail "A volume changed before the sync."
    if [[ "$mode" == --apply ]]; then assert_audio_root; fi
}

# Pin audio/ independently of the two shares. Keeping descriptor 8 open
# prevents reuse of the original inode if the directory is moved or removed.
# Some macOS systems expose /dev/fd as device nodes. Use BSD stat there.
pin_audio_root() {
    exec 8< "$destination" || fail "Cannot open $destination"
    audio_ref=/proc/self/fd/8
    if [[ "$platform" == Darwin ]]; then
        audio_ref=/dev/fd/8
        if [[ ! "$destination" -ef "$audio_ref" ]]; then
            audio_ref=''
            audio_id=$(/usr/bin/stat -f '%d:%i' "$destination") || fail "Cannot identify $destination"
            [[ -n "$audio_id" ]] || fail "Missing directory identity for $destination"
        fi
    fi
}

assert_audio_root() {
    local current
    if [[ "$audio_ref" == missing ]]; then
        [[ ! -e "$destination" && ! -L "$destination" ]] && return 0
    elif [[ -d "$destination" && ! -L "$destination" ]]; then
        if [[ -n "$audio_ref" ]]; then
            [[ "$destination" -ef "$audio_ref" ]] && return 0
        else
            current=$(/usr/bin/stat -f '%d:%i' "$destination") || fail "Cannot identify $destination"
            [[ "$current" == "$audio_id" ]] && return 0
        fi
    fi
    fail "The audio directory changed during the sync. Stopping at $destination"
}

# Only this process may create a previously absent root. mkdir without -p
# fails if a different process got there first.
ensure_audio_root() {
    assert_audio_root
    if [[ "$audio_ref" == missing ]]; then
        mkdir -- "$destination" || fail "Cannot create $destination"
        pin_audio_root
        recheck_volumes
    fi
}

# Linux rsync --open-noatime protects files but its directory listings
# can still change atime. Check protection before listing directories or
# reading file data on either tree, including during timestamp verification.
nas_read_only() {
    Q2_ROOT_EXCLUSIONS="$root_exclusions" Q2_ANY_EXCLUSIONS="$any_exclusions" \
        "$python_bin" -I -B -u - "$source_volume" "$destination" "$mode" "$comparison" "$FIXED_TOUCH_TIME" "$0" <<'PYTHON'
import errno
import os
import re
import stat
import sys
import time
from contextlib import contextmanager
from datetime import datetime

source, destination, mode, comparison, stamp, script = sys.argv[1:]
verify_fixed_time = mode == "--verify-timestamps"
checksum = comparison == "--checksum"
BLOCK_SIZE = 1024 * 1024
# Linux statfs flags. Some Python builds omit the symbolic constants.
NOATIME = getattr(os, "ST_NOATIME", 0x0400)
NODIRATIME = getattr(os, "ST_NODIRATIME", 0x0800)


def metadata(fd, name):
    return os.stat(name, dir_fd=fd, follow_symlinks=False)


def signature(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def protected(parent, name, path, info):
    # None represents a missing destination subtree. Never create it.
    if info is None:
        yield None
        return
    flags = os.O_RDONLY | os.O_NOFOLLOW
    directory = stat.S_ISDIR(info.st_mode)
    if directory:
        flags |= os.O_DIRECTORY
    elif stat.S_ISREG(info.st_mode):
        flags |= os.O_NONBLOCK
    else:
        raise OSError(f"Expected a directory or a regular file at {path!r}")
    # Linux can reject O_NOATIME on a root-owned DSM share even when
    # /volume1 already uses noatime. Opening a descriptor does not read
    # the file or enumerate the directory. Check that exact descriptor
    # before allowing either operation, including across nested mounts.
    noatime = getattr(os, "O_NOATIME", 0)
    try:
        fd = os.open(name, flags | noatime, dir_fd=parent)
    except PermissionError as exc:
        if exc.errno != errno.EPERM or not noatime:
            raise PermissionError(f"Cannot open {path!r}. {exc.strerror}") from exc
        noatime = 0
        fd = os.open(name, flags, dir_fd=parent)
    try:
        if signature(os.fstat(fd)) != signature(info):
            raise OSError(f"Entry changed before reading {path!r}")
        if not noatime:
            mask = NOATIME | NODIRATIME if directory else NOATIME
            if not (os.fstatvfs(fd).f_flag & mask):
                raise PermissionError(
                    f"Cannot preserve access time for {path!r} "
                    f"(owner UID {info.st_uid}, running UID {os.geteuid()}). "
                    "O_NOATIME is unavailable and the mount allows access time updates.")
        yield fd
        if signature(os.fstat(fd)) != signature(info):
            raise OSError(f"Entry changed while reading {path!r}")
    finally:
        os.close(fd)


def verify_tree(fd, path):
    yield path, os.fstat(fd)
    for name in sorted(os.listdir(fd)):
        child = os.path.join(path, name)
        info = metadata(fd, name)
        if stat.S_ISDIR(info.st_mode):
            with protected(fd, name, child, info) as subdir:
                yield from verify_tree(subdir, child)
        elif stat.S_ISREG(info.st_mode):
            yield child, info


def verify_times(fd):
    target = int(datetime.strptime(stamp, "%Y%m%d%H%M.%S").timestamp()) * 10**9
    mismatched = False
    for path, info in verify_tree(fd, destination):
        bad = []
        if info.st_atime_ns != target:
            bad.append("atime")
        if info.st_mtime_ns != target:
            bad.append("mtime")
        if bad:
            print(f"{path!r}  {', '.join(bad)}")
            mismatched = True
    return int(mismatched)


def access_times(root):
    # Reuse the protected directory walk. Record actual atimes, including
    # the root and excluded paths, without opening any regular files.
    info = os.lstat(root)
    if not stat.S_ISDIR(info.st_mode):
        raise OSError(f"Expected a directory at {root!r}")
    with protected(None, root, root, info) as fd:
        for path, entry in verify_tree(fd, root):
            yield path, entry.st_atime_ns


def check_preview(method):
    import subprocess

    print(f"\n{method}  Recording access times on both trees...")
    before = {root: dict(access_times(root)) for root in (source, destination)}

    # Run the same command a user would run. Inherit the terminal for the
    # progress bar and ETA. Never forward the caller's flags to the child.
    result = subprocess.run(["/bin/sh", os.path.realpath(script), "--dry-run", method])
    if result.returncode:
        raise OSError(f"{method} dry run failed with status {result.returncode}.")

    print(f"{method}  Checking access times...")
    failed = False
    for root, old in before.items():
        # Consume each baseline as we walk. Only missing paths are left.
        count = len(old)
        changes = []
        for path, current in access_times(root):
            previous = old.pop(path, "missing")
            if previous != current:
                changes.append((path, previous, current))
        changes.extend((path, previous, "missing") for path, previous in old.items())
        if not changes:
            unit = "item" if count == 1 else "items"
            print(f"PASS  {method}  {root}  {count} {unit} unchanged")
            continue
        failed = True
        unit = "difference" if len(changes) == 1 else "differences"
        print(f"FAIL  {method}  {root}  {len(changes)} {unit} (atime in ns)")
        for path, previous, current in sorted(changes):
            print(f"  {path!r}  {previous} -> {current}")
    return failed


# Use the same item codes as the Bash progress and change-list reader.
# Escape control bytes and ambiguous backslashes exactly once.
escapes = re.compile(rb"[\x01-\x08\x0a-\x1f]|\\(?=#[0-9]{3})")


def escaped(path):
    return escapes.sub(lambda m: b"\\#%03o" % m[0][0], os.fsencode(path))


def read_block(fd, size, path):
    # A read can return fewer bytes than requested. Keep both sides aligned
    # and treat premature EOF as an error, even if both files end early.
    chunk = os.read(fd, size)
    if len(chunk) == size:
        return chunk
    partial = bytearray()
    while chunk:
        partial.extend(chunk)
        if len(partial) == size:
            return partial
        chunk = os.read(fd, size - len(partial))
    raise OSError(f"Short read of {path!r}")


class Preview:
    def __init__(self):
        self.root_only = set(os.environ["Q2_ROOT_EXCLUSIONS"].split())
        self.anywhere = set(os.environ["Q2_ANY_EXCLUSIONS"].split())
        self.files = self.skipped = self.copies = self.deletions = 0
        self.size = self.copy_bytes = self.matches = self.match_bytes = 0
        self.dirs = 1  # Count the source root even if audio/ is missing.
        self.last_flush = time.monotonic()
        self.linked = False

    def flush(self):
        # Unchanged names are never displayed or logged. Batch their exact
        # file and source byte counts, in order with all other events.
        if self.matches:
            print("Q2_SAME", self.matches, self.match_bytes)
            self.matches = self.match_bytes = 0
            self.last_flush = time.monotonic()

    def item(self, code, path, length=0):
        self.flush()
        sys.stdout.buffer.write(b"@%s|%d|%s\n" % (code, length, escaped(path)))

    def destination_info(self, fd, name):
        info = metadata(fd, name)
        if stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
            self.linked = True
        return info

    def needs_copy(self, src, dst, name, path, left, right):
        if right is None or left.st_size != right.st_size:
            return True
        if not checksum:
            return False

        # Keep both descriptors protected until the comparison finishes. Even
        # an early return runs both post-read checks for concurrent changes.
        src_path = os.path.join(source, path)
        dst_path = os.path.join(destination, path)
        with protected(src, name, src_path, left) as src_fd, \
                protected(dst, name, dst_path, right) as dst_fd:
            done = 0
            last = time.monotonic()
            while done < left.st_size:
                size = min(BLOCK_SIZE, left.st_size - done)
                if read_block(src_fd, size, src_path) != read_block(dst_fd, size, dst_path):
                    return True
                done += size
                now = time.monotonic()
                if done < left.st_size and now - last >= 0.5:
                    # Paired reads advance by one source block. The final item
                    # replaces this partial count with the full source size.
                    self.flush()
                    print("Q2_PARTIAL", done)
                    last = now
        return False

    def extra(self, parent, name, path):
        # Only enumerate destination-only directories. Links are leaf entries.
        info = self.destination_info(parent, name)
        if stat.S_ISDIR(info.st_mode):
            with protected(parent, name, os.path.join(destination, path), info) as fd:
                for child in sorted(os.listdir(fd)):
                    self.extra(fd, child, os.path.join(path, child))
            path += "/"
        self.item(b"*deleting", path)
        self.deletions += 1

    def walk(self, src, dst, prefix=""):
        pending = set(os.listdir(dst)) if dst is not None else set()
        for name in sorted(os.listdir(src)):
            path = os.path.join(prefix, name)
            left = metadata(src, name)
            directory = stat.S_ISDIR(left.st_mode)
            if directory and (name in self.anywhere or (not prefix and name in self.root_only)):
                continue
            right = self.destination_info(dst, name) if name in pending else None
            pending.discard(name)
            if not directory and not stat.S_ISREG(left.st_mode):
                self.flush()
                self.skipped += 1
                sys.stdout.buffer.write(b'skipping non-regular file "' + escaped(path) + b'"\n')
                continue
            if right is not None and stat.S_IFMT(left.st_mode) != stat.S_IFMT(right.st_mode):
                raise OSError(f"File type conflict at {os.path.join(destination, path)!r}")
            if directory:
                self.dirs += 1
                if right is None:
                    self.item(b"cd", path + "/")
                with protected(src, name, os.path.join(source, path), left) as sub_src:
                    with protected(dst, name, os.path.join(destination, path), right) as sub_dst:
                        self.walk(sub_src, sub_dst, path)
            else:
                self.files += 1
                self.size += left.st_size
                if self.needs_copy(src, dst, name, path, left, right):
                    self.copies += 1
                    self.copy_bytes += left.st_size
                    self.item(b">f", path, left.st_size)
                else:
                    self.matches += 1
                    self.match_bytes += left.st_size
                    if self.matches >= 256 or time.monotonic() - self.last_flush >= 0.25:
                        self.flush()
        for name in sorted(pending):
            self.extra(dst, name, os.path.join(prefix, name))

    def stats(self):
        self.flush()
        if not self.files:
            print("Warning: Apply blocked. The source has no eligible files.")
        if self.linked:
            print("Warning: Apply blocked. Resolve hard links in audio/ before setting timestamps.")
        print("Q2_TOTALS", self.files, self.dirs, self.skipped, self.copies,
              self.deletions, self.size, self.copy_bytes)


def run():
    if mode == "--verify-access-times":
        # Take a fresh baseline for each test, even if the first found changes.
        size_failed = check_preview("--size-only")
        checksum_failed = check_preview("--checksum")
        return int(size_failed or checksum_failed)

    try:
        dest_info = os.lstat(destination)
    except FileNotFoundError:
        if verify_fixed_time:
            raise
        dest_info = None
    if dest_info and not stat.S_ISDIR(dest_info.st_mode):
        raise OSError(f"Expected an audio directory at {destination!r}")
    with protected(None, destination, destination, dest_info) as dst:
        if verify_fixed_time:
            return verify_times(dst)
        preview = Preview()
        with protected(None, source, source, os.lstat(source)) as src:
            preview.walk(src, dst)
    preview.stats()
    return 0


try:
    sys.exit(run())
except (OSError, ValueError, OverflowError, RecursionError) as exc:
    label = {"--verify-timestamps": "Timestamp verification",
             "--verify-access-times": "Access time verification"}.get(mode, "NAS preview")
    print(f"ERROR  {label} incomplete. {exc}", file=sys.stderr)
    sys.exit(2)
PYTHON
}

configure_timestamps() {
    local volume_info fs_pattern
    # DSM checks Btrfs above. On a Mac, identify the Q2 mount before
    # attempting any timestamp changes. exFAT cannot represent 1977.
    set_times=1
    printf -v fixed_clock '%s-%s-%s %s:%s:%s' \
        "${FIXED_TOUCH_TIME:0:4}" "${FIXED_TOUCH_TIME:4:2}" "${FIXED_TOUCH_TIME:6:2}" \
        "${FIXED_TOUCH_TIME:8:2}" "${FIXED_TOUCH_TIME:10:2}" "${FIXED_TOUCH_TIME:13:2}"
    time_label="$fixed_clock local time on apply (including audio/)"
    if [[ "$platform" == Darwin ]]; then
        volume_info=$(LC_ALL=C /usr/sbin/diskutil info "$q2_volume" 2>/dev/null || true)
        fs_pattern='(File System Personality|Type \(Bundle\)):[[:blank:]]*([^[:space:]]+)'
        if [[ "$volume_info" =~ $fs_pattern ]]; then
            case "${BASH_REMATCH[2]}" in
                [Ee][Xx][Ff][Aa][Tt]) set_times=0; time_label='Skipped on exFAT' ;;
                [Mm][Ss]-[Dd][Oo][Ss]*|[Ff][Aa][Tt]*) set_times=0; time_label='Skipped on FAT' ;;
            esac
        else
            set_times=0
            time_label='Skipped because the Q2 filesystem could not be identified'
        fi
    fi
}

# Use a private directory for live plans. No cache, reports or working
# files are initialised for --verify-timestamps, --help or --version.
setup_run() {
    work_dir=''
    clone_tmp=''
    log_tmp=''
    cache_tmp=''
    log_path=''
    stage='preparing the sync'
    copied_count=0
    removed_count=0
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    if [[ "$mode" == --apply ]]; then
        work_dir=$(mktemp -d /tmp/sync-q2.XXXXXXXX) || fail "Cannot create a private plan directory."
    fi
    if (( nas_preview )); then
        printf 'DRY RUN  Protected NAS preview. File and directory access times are preserved.\n'
    elif [[ "$mode" != --apply ]]; then
        printf 'DRY RUN  No copies, deletions or timestamp writes. Reads may update access times.\n'
    elif [[ "$platform" == Linux ]]; then
        printf 'APPLY  Planning with rsync, then cloning changed files before deletions.\n'
    else
        printf 'APPLY  Copying first, then checking the inventory before deleting destination-only items.\n'
    fi
    printf 'Source       %s/\nDestination  %s/\nComparison   %s\n' \
        "$source_volume" "$destination" "$comparison"
    printf 'Timestamps   %s\n\n' "$time_label"
}

cleanup() {
    local rc=$? path
    if (( rc )); then
        end_progress
        if [[ "$mode" == --apply ]]; then
            printf 'Apply stopped while %s. Files copied: %s. Items removed: %d.\n' \
                "$stage" "$copied_count" "$removed_count" >&2
        fi
    fi
    for path in "$clone_tmp" "$log_tmp" "$cache_tmp"; do
        if [[ -n "$path" ]]; then rm -f -- "$path"; fi
    done
    if [[ -n "$work_dir" ]]; then
        rm -f -- "$work_dir/copy" "$work_dir/delete" "$work_dir/recheck" "$work_dir/current"
        rmdir -- "$work_dir"
    fi
}

# Use the shell clock and keep hours above 24 for long checksum runs.
format_duration() {
    local seconds=$2
    if (( seconds < 0 )); then seconds=0; fi
    printf -v "$1" '%02d:%02d:%02d' "$((seconds / 3600))" "$((seconds / 60 % 60))" "$((seconds % 60))"
}

setup_terminal() {
    local dimensions width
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
    perl_bin=$(type -P perl || true)
}

# Write the replacement text before erasing the tail. Clearing first can
# leave a visibly blank line between writes over an SSH connection.
status_line() {
    if (( terminal )); then
        printf '\r%s\033[K' "$1" >&2
        progress_open=1
        if (( ${2:-0} )); then end_progress; fi
    else
        printf '%s\n' "$1" >&2
    fi
}

# A large file can keep rsync quiet for minutes. Add a timer event on idle
# terminals without interrupting a partial line in the macOS Bash 3.2 reader.
# Without Perl the clock still updates with each progress report.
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

valid_count() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]]
}

# Leave room for multiplying by 1000 for percentages in Bash arithmetic.
valid_bytes() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,14})$ ]]
}

load_totals() {
    local previous previous_entries previous_bytes
    # The original report was rounded by rsync -h. These defaults and the
    # cache affect only the display, never rsync's comparison or delete list.
    total=28339
    entries=30359
    total_bytes=769000000000
    basis='last known file count'
    byte_basis='previous report, rounded'
    count_cache=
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
}

# Stage reports and totals next to their final names. A failed sync leaves
# the most recent successful preview, live report and totals intact.
stage_output() {
    local path=$1
    [[ -n "$path" && ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || return 1
    [[ -d "${path%/*}" ]] || mkdir -p "${path%/*}" || return 1
    mktemp "$path.XXXXXXXX"
}

save_totals() {
    cache_tmp=$(stage_output "$count_cache") || return 1
    printf '%d\n%d\n%d\n' "$total" "$entries" "$total_bytes" > "$cache_tmp" || return 1
    mv -f "$cache_tmp" "$count_cache" || return 1
    cache_tmp=''
}

start_report() {
    local kind=dry-run
    if [[ "$mode" == --apply ]]; then kind=apply; fi
    [[ -n "$count_cache" ]] || return 1
    log_path="${count_cache%/*}/sync-q2.last-$kind.log"
    log_tmp=$(stage_output "$log_path") || return 1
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
        done_units=$((checked_bytes + partial_bytes))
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
    elif (( target > 0 && done_units == target )); then
        # The last batch can coincide with a timer tick. Leave the bar
        # just short of completion until all totals and exit codes agree.
        percent=999
    elif (( done_units >= target )); then
        # A stale cache is never grounds to claim success.
        percent=-1
        detail=$over
    else
        percent=$((done_units * 1000 / target))
    fi
    draw_bar 'Q2 check' Q2 "$percent" "$detail" "$pair" "Elapsed $elapsed  $eta_label $eta" "$scan" "$finished"
}

# Use one item format for changed and unchanged entries. FLIST output is
# optional and contributes only to the early NAS scan estimate. Older rsync
# builds can still report exact lengths, totals and comparison progress.
configure_rsync() {
    local -a scan_options
    rsync_bin=$(type -P rsync) || fail "Cannot find rsync on PATH."
    local name
    filters=()
    for name in $root_exclusions; do filters+=("--exclude=/$name/"); done
    for name in $any_exclusions; do filters+=("--exclude=$name/"); done
    item_format='--out-format=@%i|%l|%n%L'
    options=(-rvh "$comparison" "${filters[@]}" --stats -ii "$item_format")
    scan_options=(--outbuf=L -M--msgs2stderr --8-bit-output -M--debug=FLIST0)
    if [[ "$comparison" == --checksum ]]; then
        scan_options+=(--debug=FLIST3)
    else
        scan_options+=(--debug=FLIST2)
    fi
    # Keep scan progress even if an older DSM rsync lacks --open-noatime.
    # Directory reads can still update atime, even in a preview.
    modern=0
    if [[ "$platform" == Linux && "$comparison" == --checksum ]] &&
       "$rsync_bin" "${scan_options[@]}" --open-noatime --version >/dev/null 2>&1; then
        modern=1
        options+=("${scan_options[@]}" --open-noatime)
    elif "$rsync_bin" "${scan_options[@]}" --version >/dev/null 2>&1; then
        modern=1
        options+=("${scan_options[@]}")
    fi
    # Only a dry run may ask rsync for deletions, including excluded items.
    if [[ "$mode" != --apply || "$platform" == Linux ]]; then
        options+=(--dry-run --delete --delete-excluded)
    fi
}

# Descriptor 4 holds the report. On DSM, 5 and 6 hold the private copy
# and removal plans. On the Mac, 5 holds the source inventory instead.
# Only completed removals go into a live report.
record_change() {
    local action=$1 name=$2 length=$3 relative parent identity
    if [[ "$platform" == Linux && -n "$work_dir" ]]; then
        case "$action" in
            COPY|MKDIR)
                check_change "$name" preflight
                identity=directory
                if [[ "$action" == COPY ]]; then copy_identity "$length"; fi
                printf '%s|%s|%s\n' "$length" "$identity" "$name" >&5 || fail "Cannot write the clone plan."
                ;;
            DELETE)
                deletion_identity "$name"
                printf '%s|%s\n' "$identity" "$name" >&6 || fail "Cannot write the deletion plan."
                return
                ;;
        esac
    fi
    printf '%s\t%s\n' "$action" "$name" >&4 || fail "Cannot write the change list."
}

# Updates sync_output's counters, line and print_line. Split only the first
# two separators. An encoded name can contain pipes or resemble a record.
read_item() {
    local code=${line%%|*} tail=${line#*|} length
    length=${tail%%|*}
    line=${tail#*|}
    [[ "$tail" != "$line" && -n "$line" ]] || fail "Malformed rsync item."
    case "$code" in
        '@*deleting'*)
            [[ "$platform" != Darwin || "$mode" != --apply ]] || fail "Unexpected deletion during copy."
            deletes=$((deletes + 1))
            record_change DELETE "$line" 0
            line="deleting $line"
            ;;
        '@cd'*)
            if [[ "$line" == ./ ]]; then return; fi
            [[ "$line" == */ ]] || fail "Malformed rsync directory."
            record_change MKDIR "$line" 0
            ;;
        '@>f'*|'@<f'*|'@.f'*)
            valid_bytes "$length" || fail "Invalid length for $line"
            partial_bytes=0
            checked=$((checked + 1))
            checked_bytes=$((checked_bytes + length))
            if [[ "$code" == '@.f'* ]]; then return; fi
            planned=$((planned + 1))
            record_change COPY "$line" "$length"
            ;;
        *) fail "Unexpected rsync item: $code" ;;
    esac
    print_line=$verbose
}

# The timer injects a single control byte during idle seconds. Update a
# terminal at most once a second, or log only meaningful milestones.
refresh_progress() {
    local progress=$checked milestone
    if (( terminal )); then
        show_progress
        last=$SECONDS
        return
    fi
    if [[ "$comparison" == --checksum ]]; then progress=$((checked_bytes + partial_bytes)); fi
    milestone=$((progress * 10 / (target ? target : 1)))
    if (( (milestone > step && milestone < 10) ||
          (!eta_logged && progress > 0 && progress < target && SECONDS - first_check >= 2) )); then
        show_progress
        if (( progress > 0 && SECONDS - first_check >= 2 )); then eta_logged=1; fi
        step=$milestone
    fi
}

# Only protected previews emit these numeric records. The counters belong
# to sync_output. Check batches against the scanner's independent totals.
read_preview_event() {
    local count bytes files dirs skipped size copy_bytes extra
    (( nas_preview && ! preview_complete )) || fail "Unexpected preview record."
    case "$line" in
        'Q2_PARTIAL '*)
            partial_bytes=${line#Q2_PARTIAL }
            valid_bytes "$partial_bytes" || fail "Invalid preview byte count."
            first_check=$scan_started
            ;;
        'Q2_SAME '*)
            read -r count bytes extra <<< "${line#Q2_SAME }"
            if ! valid_count "$count" || ! valid_bytes "$bytes" || [[ -n "$extra" ]] ||
               (( count < 1 || count > 256 )); then
                fail "Invalid preview batch."
            fi
            checked=$((checked + count))
            checked_bytes=$((checked_bytes + bytes))
            match_bytes=$((match_bytes + bytes))
            partial_bytes=0
            first_check=$scan_started
            ;;
        'Q2_TOTALS '*)
            read -r files dirs skipped expected reported_deletes size copy_bytes extra <<< "${line#Q2_TOTALS }"
            valid_count "$files" && valid_count "$dirs" && valid_count "$skipped" &&
                valid_count "$expected" && valid_count "$reported_deletes" && valid_bytes "$size" &&
                valid_bytes "$copy_bytes" && [[ -z "$extra" ]] || fail "Invalid preview totals."
            report=$((files + dirs + skipped))
            if ! valid_count "$report" || (( dirs == 0 || files != checked || size != checked_bytes ||
                match_bytes + copy_bytes != size || skipped != skips || partial_bytes != 0 )); then
                fail "Incomplete preview records."
            fi
            finished=1
            preview_complete=1
            if (( verbose )); then
                printf -v line '%s\n%s\n%s\n%s\n%s' \
                    "Number of files: $report (reg: $files, dir: $dirs, skipped: $skipped)" \
                    "Number of deleted files: $reported_deletes" \
                    "Number of regular files transferred: $expected" \
                    "Total regular file size: $size bytes" \
                    "Total transferred file size: $copy_bytes bytes (DRY RUN)"
                print_line=1
            fi
            ;;
        *) fail "Unrecognised preview record." ;;
    esac
}

# The reader owns all counters for this pipeline. Keep the record loop
# inline to avoid a shell function call for every rsync debug message.
# Descriptor 1 returns the counters, 2 carries progress and errors, 3 is
# the caller's stdout for --verbose.
sync_output() {
    local line info length checked=0 scanned=0 finished=0 last step=0
    local print_line channel report='' scan_started=$SECONDS eta_logged=0
    local first_check=-1 scanned_bytes=0 checked_bytes=0 partial_bytes=0 target=$total
    local planned=0 expected=unknown deletes=0 reported_deletes=unknown
    local preview_complete=0 match_bytes=0 skips=0 inventory=0
    if [[ "$comparison" == --checksum ]]; then target=$total_bytes; fi
    if [[ "$platform" == Darwin && "$mode" == --apply ]]; then inventory=1; fi
    show_progress
    last=$SECONDS
    while IFS= read -r line; do
        print_line=0
        channel=3
        if (( inventory )) && [[ "$line" == @* ]]; then mac_inventory_item "$line"; fi
        case "$line" in
            $'\001') ;;
            Q2_*) read_preview_event ;;
            '[sender] make_file('*) scanned=$((scanned + 1)) ;;
            '[sender] i='*)
                info=${line##* mode=}
                if [[ "$info" =~ ^010[0-7]{4}[[:space:]]len=([0-9,]+)[[:space:]]flags= ]]; then
                    length=${BASH_REMATCH[1]//,/}
                    if valid_bytes "$length"; then scanned_bytes=$((scanned_bytes + length)); fi
                fi
                ;;
            '[sender] expand file_list '*|'[sender] flist'*|'send_file_list done'|\
            'sending incremental file list'|'file list sent') continue ;;
            '@.d'*)
                if (( first_check < 0 )); then first_check=$SECONDS; fi
                continue
                ;;
            '@'*'|'*'|'*)
                if (( first_check < 0 )); then first_check=$scan_started; fi
                read_item
                ;;
            'Number of files: '*)
                report=${line#Number of files: }
                finished=1
                print_line=1
                ;;
            'Number of regular files transferred: '*|'Number of files transferred: '*)
                expected=${line##* }
                expected=${expected//,/}
                print_line=1
                ;;
            'Number of deleted files: '*)
                reported_deletes=${line#Number of deleted files: }
                reported_deletes=${reported_deletes%% *}
                reported_deletes=${reported_deletes//,/}
                # Mac copies never delete. Print the actual total after validation.
                if (( ! inventory )); then print_line=1; fi
                ;;
            'skipping non-regular file '*)
                skips=$((skips + 1))
                record_change SKIP "$line" 0
                print_line=$verbose
                ;;
            'created directory '*|'sending file list'*) print_line=$verbose ;;
            'ERROR  '*|'Warning: Apply blocked.'*)
                end_progress
                printf '%s\n' "$line" >&2
                continue
                ;;
            'rsync:'*|'rsync error:'*|'rsync warning:'*) print_line=1; channel=2 ;;
            *)
                print_line=1
                if (( ! finished )) && [[ -n "$line" ]]; then channel=2; fi
                ;;
        esac
        if (( print_line && (verbose || channel == 2) )); then
            if (( terminal )) && [[ -t "$channel" ]]; then
                printf '\r\033[K' >&2
                progress_open=0
            fi
            printf '%s\n' "$line" >&"$channel"
        fi
        if [[ -z "$line" ]]; then finished=1; fi
        if (( ! finished && (!terminal || SECONDS != last) )); then refresh_progress; fi
    done
    # Leave a failed producer's status intact. Missing totals on an otherwise
    # successful pipeline still fail compare_library's completeness check.
    if (( nas_preview && ! preview_complete )); then report=''; fi
    printf '%s %s %s %s %s %s %s %s\n' "$checked" "$scanned" "$checked_bytes" \
        "$planned" "$expected" "$deletes" "$reported_deletes" "$report"
}

# Reuse one progress, reporting and cache pipeline for both backends.
comparison_events() {
    if (( nas_preview )); then
        # Let the progress renderer serialise diagnostics with the bar.
        nas_read_only 2>&1
    else
        "$rsync_bin" "${options[@]}" "$source_volume/" "$destination/" 2>&1
    fi
}

# Keep the reader next to the summary writer. Check completeness only
# after the pipeline succeeds so a failed rsync retains its exit status.
compare_library() {
    local result report planned reported_deletes
    result=$(comparison_events | progress_events | sync_output)
    read -r checked scanned checked_bytes planned expected deletes reported_deletes report <<< "$result"
    if [[ "$reported_deletes" != unknown && "$reported_deletes" != "$deletes" ]]; then
        fail "The rsync deletion list is incomplete."
    fi
    if [[ "$expected" == unknown && ( -z "$work_dir" || "$platform" == Darwin ) ]]; then expected=$planned; fi
    [[ "$planned" == "$expected" && -n "$report" ]] || fail "The rsync change list is incomplete."
    actual_counts "$report"
    [[ "$checked" == "$total" ]] || fail "The number of files checked does not match the rsync list."
    total_bytes=$checked_bytes
}

# rsync escapes control bytes and ambiguous backslashes as \#ooo. Decode
# once, then reject unsafe components before using any name on disk.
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
        *'//'*|*'/../'*|*'/./'*) fail "Unsafe path in the change list: $1" ;;
    esac
}

# Keep the final slash only for directories. A file named "exclude" is valid.
excluded_path() {
    local name
    for name in $root_exclusions; do
        [[ "$1" == "$name/"* ]] && return 0
    done
    for name in $any_exclusions; do
        [[ "/$1" == *"/$name/"* ]] && return 0
    done
    return 1
}

# Preflight every DSM change while reading rsync output. Repeat these tests
# at installation time because a checksum scan can run for several hours.
check_change() {
    local encoded=$1 phase=$2 rest part src=$source_volume dst
    decode_path "${encoded%/}"
    rest=$relative
    if [[ "$encoded" == */ ]]; then rest+=/; fi
    if excluded_path "$rest"; then fail "Excluded path in the copy plan: $encoded"; fi
    parent=$destination
    while [[ "$rest" == */* ]]; do
        part=${rest%%/*}
        rest=${rest#*/}
        parent="$parent/$part"
        src="$src/$part"
        [[ -d "$src" && ! -L "$src" ]] || fail "Source directory changed: $src"
        [[ ! -L "$parent" && ( ! -e "$parent" || -d "$parent" ) ]] ||
            fail "Expected a directory at $parent. Resolve the collision before syncing."
        if [[ "$phase" == install && ! -d "$parent" ]]; then
            assert_audio_root
            mkdir -- "$audio_ref/${parent#"$destination/"}" || fail "Cannot create $parent"
        fi
    done
    if [[ -n "$rest" ]]; then
        dst="$parent/$rest"
        [[ -f "$src/$rest" && ! -L "$src/$rest" ]] || fail "Source file changed: $relative"
        [[ ! -L "$dst" && ( ! -e "$dst" || -f "$dst" ) ]] ||
            fail "Expected a regular file at $dst. Resolve the collision before syncing."
    fi
}

# Save the identity of the directory entry itself, including a link if the
# link is stale. A parent link could redirect this operation outside audio/.
deletion_identity() {
    local encoded=$1 ancestor target
    decode_path "${encoded%/}"
    target="$destination/$relative"
    ancestor=${target%/*}
    while :; do
        [[ ! -L "$ancestor" && -d "$ancestor" ]] || fail "Unsafe deletion parent: $ancestor"
        [[ "$ancestor" != "$destination" ]] || break
        ancestor=${ancestor%/*}
    done
    if [[ "$encoded" == */ ]]; then
        [[ ! -L "$target" && -d "$target" ]] || fail "Directory changed: $target"
    elif [[ ! -L "$target" && -d "$target" ]]; then
        fail "File became a directory: $target"
    fi
    # Both stat variants inspect the link itself. Include ctime to detect
    # replacement between checks even if the filesystem reused an inode.
    if [[ "$platform" == Darwin ]]; then
        identity=$(/usr/bin/stat -f '%d:%i:%p|%.9Fc:%.9Fm:%z' "$target") || fail "Cannot identify $target"
    else
        identity=$(stat -c '%d:%i:%f|%z' -- "$target") || fail "Cannot identify $target"
    fi
    [[ "${identity%%:*}" == "$q2_id" ]] || fail "Refusing to cross a filesystem at $target"
}

# Compare regular file paths and lengths, plus directories by name. Do not
# compare the item code itself as a newly installed file should now match.
# Both passes use the same rsync escapes, including for embedded newlines.
mac_inventory_item() {
    case "$1" in
        '@.d'*|'@cd'*) printf 'd|%s\n' "${1#*|*|}" >&5 || fail "Cannot record a directory." ;;
        '@.f'*|'@>f'*|'@<f'*) printf '%s\n' "${1#*|}" >&5 || fail "Cannot record a file." ;;
    esac
}

# A successful copy proves which files rsync actually saw. Compare that
# inventory with the deletion scan before accepting any removals. This
# metadata-only scan avoids reading the entire library twice for checksums.
apply_mac_deletions() {
    local line encoded relative identity reported=unknown observed=''
    local -a plan_options
    (( total > 0 )) || fail "The source has no eligible files. Refusing to empty the mirror."
    recheck_volumes
    status_line "Checking the source inventory and planning deletions"
    plan_options=(--dry-run -r --size-only --delete --delete-excluded --stats -ii)
    if (( modern )); then plan_options+=(--8-bit-output); fi
    "$rsync_bin" "${plan_options[@]}" "${filters[@]}" "$item_format" \
        "$source_volume/" "$destination/" > "$work_dir/recheck"
    recheck_volumes
    while IFS= read -r line; do
        case "$line" in
            '@.d'*|'@.f'*) mac_inventory_item "$line" ;;
            '@*deleting'*'|'*'|'*)
                encoded=${line#*|*|}
                deletion_identity "$encoded"
                printf '%s|%s\n' "$identity" "$encoded" >&6 || fail "Cannot write the deletion plan."
                deletes=$((deletes + 1))
                ;;
            '@'*) fail "Source or destination changed after copying. Run a fresh preview." ;;
            'Number of files: '*)
                observed=${line#Number of files: }
                observed=${observed%% *}
                observed=${observed//,/}
                ;;
            'Number of deleted files: '*)
                reported=${line#Number of deleted files: }
                reported=${reported%% *}
                reported=${reported//,/}
                ;;
        esac
    done < "$work_dir/recheck" 5>"$work_dir/current" 6>"$work_dir/delete"
    [[ "$observed" == "$entries" ]] || fail "Source inventory changed or is incomplete. Deletions skipped."
    [[ "$reported" == unknown || "$reported" == "$deletes" ]] || fail "Incomplete deletion plan."
    # Transfers and unchanged entries can arrive in different orders.
    LC_ALL=C sort -o "$work_dir/copy" "$work_dir/copy"
    LC_ALL=C sort "$work_dir/current" | cmp -s "$work_dir/copy" - ||
        fail "Source inventory changed after copying. Deletions skipped."
    if (( deletes )); then delete_planned; fi
    if (( verbose )); then
        end_progress
        printf 'Number of deleted files: %s\n' "$deletes"
    fi
}

# Run rsync again in read-only mode only when there are deletions. Read
# the original list on stdin and the second list on descriptor 7.
# Check the entire list before removing the first entry. Any change in
# names, order, count or object identity aborts this pass.
confirm_deletions() {
    local entry encoded current relative identity count=0
    local -a verify_options
    verify_options=(--dry-run -r --delete --delete-excluded --existing --ignore-existing --max-delete="$deletes")
    if (( modern )); then verify_options+=(--8-bit-output); fi
    "$rsync_bin" "${verify_options[@]}" "${filters[@]}" "$item_format" \
        "$source_volume/" "$destination/" > "$work_dir/recheck"
    recheck_volumes
    [[ $(wc -l < "$work_dir/recheck") -eq "$deletes" ]] || fail "The number of deletions changed."
    while IFS= read -r entry; do
        encoded=${entry#*|*|}
        IFS= read -r current <&7 || fail "The deletion list became shorter. Run a fresh preview."
        [[ "$current" == '@*deleting'*'|'*'|'* && "${current#*|*|}" == "$encoded" ]] ||
            fail "The deletion list changed. Run a fresh preview."
        deletion_identity "$encoded"
        [[ "$entry" == "$identity|$encoded" ]] || fail "Deletion target changed: $encoded"
        count=$((count + 1))
    done < "$work_dir/delete" 7< "$work_dir/recheck"
    (( count == deletes )) || fail "Incomplete deletion plan."
}

# Delete only entries from the first plan, in rsync's child-first order.
# No recursive removal. An unexpected new child makes rmdir fail safely.
delete_planned() {
    local entry encoded relative identity target source removed=0
    stage='checking deletions'
    status_line "Checking $deletes planned deletions"
    confirm_deletions
    stage='removing destination-only items'
    status_line "Removing destination-only items ($deletes)"
    if [[ "$platform" == Darwin ]] && (( verbose )); then end_progress; fi
    while IFS= read -r entry; do
        (( removed < deletes )) || fail "Deletion limit reached."
        assert_audio_root
        encoded=${entry#*|*|}
        deletion_identity "$encoded"
        target="$destination/$relative"
        if [[ "$platform" == Linux ]]; then target="$audio_ref/$relative"; fi
        source="$source_volume/$relative"
        if [[ -e "$source" || -L "$source" ]]; then
            if [[ -d "$source" && ! -L "$source" ]]; then relative+=/; fi
            excluded_path "$relative" || fail "Source reappeared. Refusing to delete $encoded"
        fi
        assert_audio_root
        if [[ "$encoded" == */ ]]; then
            # Removing the planned children changes the directory's ctime.
            [[ "${entry%%|*}" == "${identity%%|*}" ]] || fail "Directory replaced: $encoded"
            rmdir -- "$target" || fail "Cannot remove empty directory: $encoded"
        else
            [[ "$entry" == "$identity|$encoded" ]] || fail "File replaced: $encoded"
            rm -- "$target" || fail "Cannot remove file: $encoded"
        fi
        removed=$((removed + 1))
        removed_count=$removed
        if [[ "$platform" == Darwin ]] && (( verbose )); then printf 'deleting %s\n' "$encoded"; fi
        printf 'DELETE\t%s\n' "$encoded" >&4 || fail "Cannot record deletion of $encoded"
    done < "$work_dir/delete"
    (( removed == deletes )) || fail "Deletion pass was interrupted."
}

# Store the source and destination in one plan field. GNU stat prints
# nanoseconds for %y and %z. One call covers both files and, on the last
# check, the staged clone. Its length and type must also match the plan.
# The caller owns relative and identity. No per-file work for matches.
copy_identity() {
    local length=$1 dst="$destination/$relative" details
    local -a files
    files=("$source_volume/$relative")
    if [[ -e "$dst" || -L "$dst" ]]; then files+=("$dst"); fi
    if [[ -n "$clone_tmp" ]]; then files+=("$clone_tmp"); fi
    details=$(stat -c '%s:%f:%d:%i:%y:%z' -- "${files[@]}") ||
        fail "Cannot inspect the files for $relative"
    if [[ -n "$clone_tmp" ]]; then
        [[ "${details##*$'\n'}" == "$length":8???:* ]] || fail "Invalid staged clone for $relative"
        details=${details%$'\n'*}
    fi
    # The high hex digit 8 in %f denotes a regular file. A missing
    # destination and an empty destination must remain distinct.
    [[ "$details" == "$length":8???:* ]] || fail "Source size or type changed: $relative"
    if [[ "$details" == *$'\n'* ]]; then
        identity="${details%%$'\n'*}/${details#*$'\n'}"
    else
        identity="$details/missing"
    fi
}

# Pin the parent for installation and cleanup even if audio/ is moved.
# A staged clone must still represent the original plan immediately before
# the atomic rename. A drift failure leaves the existing file in place.
clone_file() {
    local length=$1 expected_pair=$2 encoded=$3 identity
    local pinned=/proc/self/fd/9
    exec 9< "$parent" || fail "Cannot open $parent"
    copy_identity "$length"
    [[ "$identity" == "$expected_pair" ]] || fail "Source or destination changed before cloning: $relative"
    assert_audio_root
    clone_tmp=$(mktemp "$pinned/.sync-q2.XXXXXXXX") || fail "Cannot stage a clone in $parent"
    [[ "$parent" -ef "$pinned" ]] || fail "Clone directory changed: $parent"
    "$cp_bin" --reflink=always -P --preserve=mode -- "$source_volume/$relative" "$clone_tmp" ||
        fail "Btrfs clone failed for $relative. No deletion pass will run."
    check_change "$encoded" validate
    copy_identity "$length"
    [[ "$identity" == "$expected_pair" ]] || fail "Source or destination changed during cloning: $relative"
    assert_audio_root
    [[ "$parent" -ef "$pinned" ]] || fail "Clone directory changed: $parent"
    mv -fT -- "$clone_tmp" "$pinned/${relative##*/}" || fail "Cannot install $relative"
    clone_tmp=''
    exec 9<&-
}

# On DSM a live run starts with an rsync preview. Check its totals before
# writing anything. Finish all clones before allowing any deletions.
apply_dsm() {
    local record path relative parent cp_bin length expected_pair done_files=0 planned=$expected
    local start=$SECONDS last=-1 elapsed eta
    (( total > 0 )) || fail "The source has no eligible files. Refusing to empty the mirror."
    if (( planned )); then
        cp_bin=$(type -P cp) || fail "Install GNU cp with --reflink support."
        [[ $("$cp_bin" --help 2>&1) == *--reflink* ]] ||
            fail "Install the Entware coreutils-cp package for --reflink support."
        [[ $(mv --help 2>&1) == *-T* ]] ||
            fail "Install the Entware coreutils-mv package for mv -T support."
    fi
    recheck_volumes
    check_hard_links
    ensure_audio_root
    if (( verbose )); then
        end_progress
        printf 'Applying the plan with Btrfs reflinks (%d files).\n' "$planned"
    fi
    stage='cloning files'
    while IFS= read -r record; do
        length=${record%%|*}
        record=${record#*|}
        expected_pair=${record%%|*}
        path=${record#*|}
        [[ "$record" != "$path" && -n "$path" ]] || fail "Malformed clone plan."
        assert_audio_root
        check_change "$path" install
        if [[ "$path" == */ ]]; then continue; fi
        clone_file "$length" "$expected_pair" "$path"
        done_files=$((done_files + 1))
        copied_count=$done_files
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
    done < "$work_dir/copy"
    (( done_files == planned )) || fail "The clone list was interrupted. Deletions skipped."
    if (( deletes )); then
        recheck_volumes
        delete_planned
    fi
    if (( verbose )); then
        end_progress
        printf 'Files cloned: %d\n' "$done_files"
    fi
}

# A hard link shares timestamps with all its other names, which might be
# outside audio/. Refuse to change shared metadata, including on a no-op sync.
check_hard_links() {
    local linked
    [[ -d "$destination" ]] || return 0
    linked=$(find "$destination" -xdev -type f -links +1 -print) ||
        fail "Could not check for hard links in $destination"
    [[ -z "$linked" ]] || fail "Cannot set timestamps on multiply linked files. Resolve these links first:
$linked"
}

set_audio_times() {
    local linked tree=$destination before
    local -a select_times
    stage='setting timestamps'
    recheck_volumes
    [[ -d "$destination" && ! -L "$destination" ]] || fail "Missing audio directory: $destination"
    status_line "Setting access and modification times on audio/ and its contents"
    # Find already stats each entry for the link check. On a noatime
    # volume, select only entries outside (target - 1 ns, target] for
    # either field. Unsupported find predicates fall back to a full pass.
    select_times=( '(' -type d -o -type f ')' )
    if [[ "$platform" == Linux ]]; then
        tree="$audio_ref/."
        before="$fixed_clock 0.000000001 seconds ago"
        if (( noatime )) && find "$work_dir" -prune -newerat "$before" -newermt "$fixed_clock" \
                -print >/dev/null 2>&1; then
            select_times+=( '(' -newerat "$fixed_clock" -o '!' -newerat "$before" -o
                -newermt "$fixed_clock" -o '!' -newermt "$before" ')' )
        fi
    fi
    # A link might have appeared after preflight. Skip it and report it.
    # Process directories last so audio/ keeps its access time.
    assert_audio_root
    linked=$(find "$tree" -xdev -depth \
        \( -type f -links +1 -print \) -o \
        \( "${select_times[@]}" -exec touch -c -h -a -m -t "$FIXED_TOUCH_TIME" -- {} + \)) ||
        fail "The sync finished but some audio timestamps could not be set."
    assert_audio_root
    [[ -z "$linked" ]] || fail "Hard links appeared during the sync. Timestamps skipped for:
$linked"
}

run_comparison() {
    local pair copies=/dev/null removals=/dev/null
    if [[ -n "$work_dir" ]]; then
        copies="$work_dir/copy"
        removals="$work_dir/delete"
    fi
    if [[ "$comparison" == --checksum ]]; then
        byte_pair 0 "$total_bytes"
        printf 'Progress estimate based on %s (%s). File count estimate %d.\n' "${pair#*/}" "$byte_basis" "$total" >&2
    else
        printf 'Progress estimate based on %d files (%s).\n' "$total" "$basis" >&2
    fi
    stage='comparing the library'
    recheck_volumes
    if [[ "$platform" == Darwin && "$mode" == --apply ]]; then
        require_mac_source
        if (( set_times )); then check_hard_links; fi
        ensure_audio_root
        stage='copying files with rsync'
        copied_count=unknown
    fi
    # The reader runs in a pipeline. Remember its in-place line in this
    # shell too, so a later error starts on a clean line.
    progress_open=$terminal
    # Redirect before the command substitution so verbose output retains its
    # original terminal. The same report descriptor records completed removals.
    compare_library 3>&1 5>"$copies" 6>"$removals"
    if [[ "$mode" == --apply ]]; then
        if [[ "$platform" == Darwin ]]; then
            copied_count=$expected
            stage='checking the source inventory'
            apply_mac_deletions
        else
            apply_dsm
        fi
        if (( set_times )); then set_audio_times; fi
        assert_audio_root
    fi
}

finish_sync() {
    local finished=1 files_word=files items_word=items scanned_bytes=$total_bytes partial_bytes=0
    show_progress
    if [[ "$expected" == 1 ]]; then files_word='file'; fi
    if [[ "$deletes" == 1 ]]; then items_word=item; fi
    if [[ "$mode" == --apply ]]; then
        printf 'Copied or replaced  %s %s    Deleted  %s %s\n' "$expected" "$files_word" "$deletes" "$items_word"
    else
        printf 'Would copy or replace  %s %s    Would delete  %s %s\n' "$expected" "$files_word" "$deletes" "$items_word"
    fi
    finish_report
    save_totals || printf 'Warning: unable to save the library totals for the next estimate.\n' >&2
}

main() {
    configure_platform
    parse_options "$@"
    nas_preview=0
    if [[ "$mode" == --verify-* ]]; then
        [[ "$platform" == Linux ]] || fail "Run $mode on the Synology NAS."
        check_volumes
        [[ -d "$destination" ]] || fail "Missing audio directory: $destination"
        python_bin=$(type -P python3) || fail "Python 3 is required for $mode."
        nas_read_only
        return
    fi

    check_volumes
    original_ids="$source_id:$q2_id:$mount_ids"
    configure_timestamps
    if [[ "$platform" == Linux && "$mode" != --apply ]]; then
        nas_preview=1
        python_bin=$(type -P python3) || fail "Python 3 is required for a NAS preview that preserves access times."
    else
        configure_rsync
    fi
    setup_run
    setup_terminal
    load_totals
    if ! start_report; then
        if [[ -n "$log_tmp" ]]; then rm -f -- "$log_tmp"; log_tmp=''; fi
        printf 'Warning: cannot save the change list. Use --verbose for details.\n' >&2
    fi
    run_comparison 4>>"${log_tmp:-/dev/null}"
    finish_sync
}

main "$@"
