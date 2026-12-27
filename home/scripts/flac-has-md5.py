#!/usr/bin/env python3
"""Count embedded FLAC MD5s by library without decoding or modifying audio."""
import os
import sys

BASE = "/volume1/plexaudio"
LIBRARIES = ("music_nopad", "music_hires_nopad")
SKIP = {"@eaDir", "#recycle", "#snapshot", ".snapshot"}


def targets(paths):
    # Accept the original parent-directory command or explicit folders/files.
    paths = [os.path.normpath(p) for p in paths] or [BASE]
    if len(paths) == 1:
        parent = paths[0]
        children = [os.path.join(parent, name) for name in LIBRARIES]
        if parent == BASE or any(os.path.isdir(p) for p in children):
            return children
    return paths


def flacs(root, onerror):
    if os.path.isfile(root):
        yield root
        return
    for folder, dirs, names in os.walk(root, onerror=onerror):
        dirs[:] = [d for d in dirs if d not in SKIP]
        for name in names:
            if name.lower().endswith(".flac"):
                yield os.path.join(folder, name)


def has_md5(path):
    # Native FLAC signature, first block header and 34-byte STREAMINFO.
    with open(path, "rb", buffering=0) as stream:
        h = stream.read(42)
    if (len(h) != 42 or h[:4] != b"fLaC" or (h[4] & 127) != 0
            or int.from_bytes(h[5:8], "big") != 34):
        raise ValueError("Unrecognised or truncated FLAC header: " + path)
    return any(h[26:42])  # All zeroes mean the checksum is unavailable.


def scan(root):
    present = missing = unchecked = dir_errors = 0

    def directory_error(error):
        nonlocal dir_errors
        dir_errors += 1
        if dir_errors <= 5:
            print("Directory error:", error, file=sys.stderr)

    for path in flacs(root, directory_error):
        try:
            if has_md5(path):
                present += 1
            else:
                missing += 1
        except (OSError, ValueError) as error:
            unchecked += 1
            if unchecked <= 5:
                print("Unchecked:", error, file=sys.stderr)
    return present, missing, unchecked, dir_errors


def main(paths):
    row = "{:<18} {:>8}  {:>10}  {:>11}  {:>10}  {:>10}"
    print(row.format("Library", "FLACs", "With MD5", "Without MD5", "Unchecked", "Dir errors"),
          flush=True)
    incomplete = False
    for root in targets(paths):
        present, missing, unchecked, dir_errors = scan(root)
        total = present + missing + unchecked
        print(row.format(os.path.basename(root) or root, total, present, missing,
                         unchecked, dir_errors), flush=True)
        if unchecked or dir_errors:
            incomplete = True
    if incomplete:
        print("INCOMPLETE - some files or folders could not be checked.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
