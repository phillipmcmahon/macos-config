#!/usr/bin/env python3
"""Garage maintenance for the Services VM. Use --help for the offline runbook."""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import shutil
import socket
import stat
import subprocess as sp
import sys
import tempfile
import time

VERSION = "1.1.0"
RUNBOOK = """Garage maintenance {version} | NAS reboot and UniFi firmware updates
==============================================================

Run from your Mac with Python 3.9 or later as your normal user. SSH uses sp.
Enter the remote sudo password if prompted. Keep the Services VM running.
UniFi uses Early Access with automatic device updates off. Review the release
notes first. You control updates, NAS reboots and DSM schedules manually.

Before maintenance
  cd ~/Downloads
  python3 {script} check
  Proceed after CHECK PASSED. For Pending maintenance, see Recovery.

1. Note and disable the active Garage backup schedules in DSM Task Scheduler.
   Wait for all writers to finish. Check other affected clients separately.
  python3 {script} prepare
  Type PAUSED only when all writers have finished. Steps 2 to 4 are automatic.
2. Stop Garage and confirm a clean exit.
3. Flush Btrfs and unmount /mnt/iscsi-storage.
4. Disconnect the Garage iSCSI session and confirm it has closed.

5. Only after PREPARED, do the planned work manually, one device at a time.
   NAS            Reboot homestorage in DSM. Wait for DSM and iSCSI.
   Core switch    Update switch-core firmware in UniFi Network.
   Cloud Gateway  Update UniFi OS on cloudgateway (Cloud Gateway Fiber).
   A network update can interrupt SSH. You can leave the NAS running.
   Confirm each updated device is online in UniFi with the intended version.
   Keep Garage detached throughout. Before the next device, run
  python3 {script} path
   Wait for PATH READY. This checks TCP from Services to 10.77.160.28:3260
   without logging in to iSCSI or mounting storage.

After the last device
  python3 {script} resume
6. The script checks connectivity again, reconnects iSCSI and verifies the
   disk, writable Btrfs mount, data marker and stored node ID.
7. It starts Garage and verifies the same node and all 256 partitions.
8. After GARAGE READY, re-enable only the tasks paused in step 1 when ready.
   You can leave backups paused while Garage runs.

Recovery
  If SSH drops, wait for network access and run check again. Keep jobs paused.
  Pending maintenance reports state only. If prepare was interrupted, fix the
  issue and retry prepare. Do not start device work without PREPARED.
  If path fails, wait or fix connectivity and retry path before continuing.
  If resume fails, correct the issue and retry resume. If you cancel after
  PREPARED, use resume once the network and NAS are available.
  Keep ~/.local/state/garage-maintenance/pending.json on Services. The script
  removes it after verification. A running container alone is insufficient.

Other commands
  check      Default. Check the live deployment or report pending work.
  maintain   Combines prepare and resume with a manual pause. Type PAUSED
             after step 1 and READY only when all work in step 5 is complete.
  history    NAS boot logs and Services events. Check UniFi Logs for updates.
  events     Garage, iSCSI and Btrfs events on Services only.
"""
ACCOUNT = "phillipmcmahon"
SERVICES = "10.77.130.50"
NAS = "10.77.160.28"
NAS_DNS = "homestorage.infrastructure.phillipmcmahon.com"
PORTAL = NAS + ":3260"
NAME = "s3.phillipmcmahon.com"
ROOT = Path("/mnt/iscsi-storage")
DATA = ROOT / "docker/garage"
APP = Path("/home") / ACCOUNT / "podman/garage"
STATE = Path.home() / ".local/state/garage-maintenance"
RECEIPT = STATE / "pending.json"
SYS = Path("/sys")
FSTAB = Path("/etc/fstab")
MOUNTS = Path("/proc/self/mountinfo")
BY_UUID = Path("/dev/disk/by-uuid")
OLD_UUID = "5678356a-6bec-4cb6-9ae0-00859209f729"
UUID_RE = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
HEX64 = r"[a-f0-9]{64}"
TARGET = r"(?:iscsi\.podman\.services\.phillipmcmahon\.com|iqn\.[a-zA-Z0-9._:-]{1,220})"
ENV = dict(os.environ, PATH="/usr/sbin:/usr/bin:/sbin:/bin", LC_ALL="C")


class Stop(Exception):
    pass


def need(ok, message):
    if not ok:
        raise Stop(message)


def say(*items):
    print(*items, flush=True)


def run(*args, root=False, timeout=25, op=None):
    """No shell. Suppress unfiltered logs, container settings and node records."""
    title = op or " ".join(args[:2])
    cmd = (["sudo", "-n", "--"] if root else []) + list(args)
    try:
        result = sp.run(cmd, env=ENV, stdin=sp.DEVNULL, capture_output=True,
                        text=True, errors="replace", timeout=timeout)
    except sp.TimeoutExpired:
        raise Stop(title + " timed out. Check the live state before retrying.") from None
    if result.returncode:
        error = result.stderr.lower()
        reason = next((label for marker, label in (
            ("password is required", "sudo authorisation expired"),
            ("busy", "device busy"), ("permission denied", "permission denied"),
            ("no records found", "no saved iSCSI node"),
            ("connection refused", "connection refused"),
            ("no such container", "container missing"),
            ("timed out", "timeout"), ("no route to host", "no route to host"),
            ("not logged in", "no session"), ("not mounted", "not mounted"),
            ("input/output error", "I/O error"), ("read-only file system", "read-only filesystem"),
            ("no such file", "path missing")) if marker in error), "")
        raise Stop(f"{title} failed (exit {result.returncode})" + (". " + reason if reason else "."))
    return result.stdout.strip()


def pod(*args, timeout=25):
    label = "Garage " + args[3] if args[0] == "exec" else "podman " + args[0]
    return run("podman", "--remote=false", *args, timeout=timeout, op=label)


def services_host():
    need(sys.platform == "linux" and os.geteuid() != 0 and
         pwd.getpwuid(os.geteuid()).pw_name == ACCOUNT and Path.home() == APP.parents[1],
         "Connect as the rootless Podman owner on Services. Do not run the script with sudo.")
    need(not any(os.environ.get(k) for k in ("CONTAINER_HOST", "CONTAINER_CONNECTION")),
         "Remote Podman configuration detected.")
    addresses = json.loads(run("ip", "-j", "-4", "address", "show"))
    need(any(a.get("local") == SERVICES for i in addresses for a in i["addr_info"]),
         "Wrong SSH destination. Expected the Services VM at " + SERVICES + ".")
    need(shutil.which("sudo", path=ENV["PATH"]), "sudo is missing on Services.")
    need(sp.call(["sudo", "-v"], env=ENV) == 0, "Services sudo authorisation failed.")


def configuration():
    rows = [s.split("#", 1)[0].split() for s in FSTAB.read_text().splitlines()]
    rows = [r for r in rows if len(r) >= 2 and r[1] == str(ROOT)]
    need(len(rows) == 1 and len(rows[0]) >= 4, "Expected one fstab entry for " + str(ROOT))
    source, _, fs, flags = rows[0][:4]
    uid = source.removeprefix("UUID=").lower()
    need(source.startswith("UUID=") and re.fullmatch(UUID_RE, uid) and uid != OLD_UUID
         and fs == "btrfs", "Expected the current Btrfs UUID in fstab, after the reformat.")
    opts = flags.split(",")
    need("_netdev" in opts and not {"ro", "x-systemd.automount", "bind", "rbind"} & set(opts),
         "Check fstab. Expected a writable _netdev mount without automount.")
    ready = Path.home() / ".local/bin/podman-storage-ready"
    if ready.is_file():
        saved = re.search(r"""(?m)^\s*(?:readonly\s+)?ISCSI_UUID=['"]?([a-fA-F0-9-]{36})""",
                          ready.read_text(errors="replace"))
        need(not saved or saved[1].lower() == uid, "podman-storage-ready and fstab UUIDs differ.")
    return uid


def mount():
    matches = []
    for line in MOUNTS.read_text(errors="replace").splitlines():
        before, after = line.split(" - ", 1)
        fields, fs = before.split(), after.split()
        point = fields[4]
        need(not point.startswith(str(ROOT) + "/"), "Nested mount below " + str(ROOT))
        if point == str(ROOT):
            need(fs[0] == "btrfs" and fields[3] == "/" and "rw" in fields[5].split(",")
                 and "rw" in fs[2].split(",") and "subvolid=5" in fs[2].split(","),
                 "Expected the writable Btrfs top level on " + str(ROOT))
            matches.append(fs[1])
    need(len(matches) <= 1, "Stacked mounts detected at " + str(ROOT))
    return matches[0] if matches else None


def attr(path):
    return path.read_text().strip()


def session_names():
    folder = SYS / "class/iscsi_session"
    need(folder.is_dir(), "iSCSI session interface is unavailable.")
    return sorted(x for x in folder.iterdir() if re.fullmatch(r"session\d+", x.name))


def named_session(target):
    matches = [s for s in session_names() if attr(s / "targetname") == target]
    need(len(matches) <= 1, "More than one session for the Garage target. Check for multipath.")
    return matches[0] if matches else None


def nas_sessions():
    ids = []
    for s in session_names():
        connections = (SYS / "class/iscsi_connection").glob("connection" + s.name[7:] + ":*")
        for c in connections:
            if {NAS, NAS_DNS} & {attr(c / "address"), attr(c / "persistent_address")}:
                ids.append(s)
    return ids


def saved_login(t):
    # The bare node listing omits credentials. Never use discovery or loginall.
    rows = run("iscsiadm", "-m", "node", root=True, op="Saved iSCSI node lookup").splitlines()
    allowed = (PORTAL, NAS_DNS + ":3260")
    hits = [r.split() for r in rows if r.split() and r.split()[-1] == t["iqn"]
            and r.split()[0].split(",")[0] in allowed]
    need(len(hits) == 1 and hits[0] in [[p + "," + t["tpgt"], t["iqn"]] for p in allowed],
         "Missing or ambiguous iSCSI node record for this target, portal and TPGT.")
    if hits[0][0].startswith(NAS_DNS + ":"):
        resolved = {a[4][0] for a in socket.getaddrinfo(NAS_DNS, 3260, type=socket.SOCK_STREAM)}
        need(resolved == {NAS}, "The named iSCSI portal does not resolve uniquely to " + NAS)
    return hits[0][0].split(",")[0]


def session_disk(session):
    disks = [p for p in (SYS / "block").iterdir()
             if session.name in p.resolve(strict=True).parts]
    need(len(disks) == 1 and re.fullmatch(r"sd[a-z]+", disks[0].name),
         "Expected one SCSI disk on the selected session. Check LUN mappings.")
    disk = disks[0]
    need(not any(disk.glob("*/partition")) and not any((disk / "holders").iterdir()),
         "The LUN has partitions or block-device holders.")
    return disk


def identify(session, uid):
    """Return stable identifiers. Never reuse an old /dev name or session number."""
    sid = session.name[7:]
    links = list((SYS / "class/iscsi_connection").glob("connection" + sid + ":*"))
    need(len(links) == 1 and attr(session / "state") == "LOGGED_IN",
         "Expected one logged-in iSCSI connection.")
    c = links[0]
    for prefix in ("", "persistent_"):
        allowed = (NAS, NAS_DNS) if prefix else (NAS,)
        need(attr(c / (prefix + "address")) in allowed and attr(c / (prefix + "port")) == "3260",
             "Unexpected iSCSI portal or redirection. Expected " + PORTAL)
    target, tpgt = attr(session / "targetname"), attr(session / "tpgt")
    iface = attr(session / "ifacename")
    if iface in ("", "<NULL>", "(null)"):
        iface = "default"
    need(re.fullmatch(TARGET, target) and tpgt.isdecimal() and re.fullmatch(r"[\w.:-]+", iface),
         "Unrecognised iSCSI target name, portal group or interface.")
    need(named_session(target) == session, "Target mapping changed.")
    disk = session_disk(session)
    dev = Path("/dev") / disk.name
    need((BY_UUID / uid).resolve(strict=True) == dev, "The UUID link does not point at this LUN.")
    need(attr(disk / "ro") == "0" and attr(disk / "device/state") == "running",
         "LUN is read-only or offline.")
    properties = run("blkid", "-p", "-o", "export", str(dev), root=True, op="LUN signature check")
    fields = dict(row.split("=", 1) for row in properties.splitlines() if "=" in row)
    need(fields.get("TYPE") == "btrfs" and fields.get("UUID") == uid and
         re.fullmatch(UUID_RE, fields.get("UUID_SUB", "")), "Btrfs disk identity differs from fstab.")
    lun = (disk / "device").resolve(strict=True).name.split(":")[-1]
    need(lun.isdecimal(), "Cannot identify the SCSI LUN.")
    info = dict(uuid=uid, device_uuid=fields["UUID_SUB"], iqn=target, portal=PORTAL,
                iface=iface, tpgt=tpgt, lun=lun, sectors=attr(disk / "size"))
    return info, dev


def mounted_disk(expected=None):
    uid, source = configuration(), mount()
    need(source and re.fullmatch(r"/dev/sd[a-z]+", source), "Expected a mounted whole SCSI disk.")
    disk = SYS / "block" / Path(source).name
    ids = [x for x in disk.resolve(strict=True).parts if re.fullmatch(r"session[0-9]+", x)]
    need(len(ids) == 1, "Mounted device is not on a single iSCSI session.")
    session = SYS / "class/iscsi_session" / ids[0]
    info, dev = identify(session, uid)
    need(str(dev) == source and (expected is None or info == expected),
         "Mounted LUN differs from the recorded Garage device.")
    base = SYS / "fs/btrfs" / uid
    devices = list((base / "devices").iterdir())
    need(len(devices) == 1 and devices[0].resolve(strict=True) == disk.resolve(strict=True),
         "Expected one Btrfs device matching the iSCSI disk.")
    need(ROOT.resolve(strict=True) == ROOT and DATA.resolve(strict=True) == DATA and DATA.is_dir()
         and DATA.stat().st_dev == ROOT.stat().st_dev, "Garage data path missing or redirected.")
    rows = MOUNTS.read_text(errors="replace").splitlines()
    need(sum(line.split(" - ", 1)[1].split()[:2] == ["btrfs", source] for line in rows) == 1,
         "Another mount of this Btrfs device exists on Services.")
    return info, session, dev


def check_counters(uid):
    files = list((SYS / "fs/btrfs" / uid / "devinfo").glob("*/error_stats"))
    if not files:
        say("Btrfs counters unavailable in sysfs. Checking with btrfs device stats.")
        run("btrfs", "device", "stats", "-c", str(ROOT), root=True,
            op="Btrfs device statistics (exit 64 indicates recorded errors)")
        return
    rows = re.findall(r"(?m)^(\w+_errs)\s*:?\s+(\d+)\s*$", attr(files[0]))
    need(len(files) == 1 and len(rows) >= 5, "Could not verify Btrfs error counters.")
    bad = [k + "=" + v for k, v in rows if int(v)]
    need(not bad, "Btrfs reports errors. Inspect before continuing. " + " ".join(bad))


def garage(expected=None):
    rows = json.loads(pod("container", "inspect", NAME))
    need(len(rows) == 1 and rows[0]["Name"].lstrip("/") == NAME, "Expected one Garage container.")
    g = rows[0]
    cid = g.get("Id") or g.get("ID", "")
    need(re.fullmatch(HEX64, cid) and (not expected or cid == expected),
         "The Garage container has been replaced. Review the original maintenance record.")
    binds = {m["Destination"]: m for m in g["Mounts"]}
    for dest, source, writable in (("/var/lib/garage/data", DATA, True),
                                  ("/var/lib/garage/meta", APP / "meta", True),
                                  ("/etc/garage.toml", APP / "garage.toml", False)):
        entry = binds.get(dest, {})
        need(entry.get("Type") == "bind" and entry.get("Source") == str(source)
             and entry.get("RW") is writable, "Unexpected Garage bind mount at " + dest)
    need((APP / "meta").is_dir() and (APP / "garage.toml").is_file()
         and all(x.resolve(strict=True) == x for x in (APP / "meta", APP / "garage.toml")),
         "Garage metadata directory or configuration missing or redirected.")
    state = g["State"]
    need(not state.get("Paused") and not state.get("Restarting")
         and (state["Status"], state["Running"]) in
         (("running", True), ("exited", False), ("stopped", False)),
         "Unexpected Garage state. Inspect the container first.")
    return cid, state


def stopped(cid):
    _, state = garage(cid)
    need(not state["Running"] and state.get("ExitCode") == 0 and not state.get("OOMKilled"),
         "Garage has not exited cleanly. Inspect its logs before continuing.")


def no_other_binds(cid):
    ids = pod("ps", "--quiet", "--no-trunc").split()
    need(all(re.fullmatch(HEX64, x) for x in ids), "Could not read the Podman inventory.")
    others = [x for x in ids if x != cid]
    for start in range(0, len(others), 20):
        batch = others[start:start+20]
        objs = json.loads(pod("container", "inspect", *batch))
        need(sorted(o.get("Id") or o.get("ID", "") for o in objs) == sorted(batch),
             "Podman inventory changed. Check again.")
        for obj in objs:
            for m in obj["Mounts"] or ():
                source = Path(m.get("Source") or ".")
                if source.is_absolute() and (source == ROOT or ROOT in source.parents or source in ROOT.parents):
                    raise Stop("Another running container has a bind covering the LUN. Check " + obj["Name"])


def check_live_bind(cid):
    _, st = garage(cid)
    pid = int(st["Pid"])
    need(st["Running"] and pid > 1, "Garage must be running for live verification.")
    # Check the actual bind, including the case where a host mount hides stale local data.
    actual = run("stat", "-Lc", "%d:%i", f"/proc/{pid}/root/var/lib/garage/data",
                 root=True, op="Garage live data bind check")
    data = DATA.stat()
    need(actual == f"{data.st_dev}:{data.st_ino}", "Garage is using a different data directory.")


def health(cid):
    result = pod("exec", cid, "/garage", "health", timeout=12)
    values = {k.strip(): v.strip() for k, v in
              (x.split(":", 1) for x in result.splitlines() if ":" in x)}
    need(values.get("Cluster health") == "HEALTHY" and
         values.get("Storage nodes") == values.get("Storage nodes up") == values.get("Known nodes") == "1"
         and values.get("Partitions") == values.get("Fully healthy partitions") == "256",
         "Garage is not reporting one healthy storage node and 256 fully healthy partitions.")
    node = pod("exec", cid, "/garage", "node", "id", "-q").split("@", 1)[0].strip()
    need(re.fullmatch(HEX64, node), "Could not read the Garage node ID.")
    return node


def storage_files(node):
    """Reject an empty or substituted data or metadata directory before starting Garage."""
    meta = APP / "meta"
    for name in ("node_key", "node_key.pub", "cluster_layout", "db.sqlite"):
        path = meta / name
        need(not path.is_symlink() and path.is_file() and path.stat().st_size > 0,
             "Missing or invalid Garage metadata file " + name)
    public = meta / "node_key.pub"
    need(public.stat().st_size == 32 and public.read_bytes().hex() == node,
         "Stored Garage public node ID differs from the original.")
    marker = DATA / "garage-marker"
    need(not marker.is_symlink() and marker.is_file() and marker.stat().st_size == 64,
         "Missing or invalid Garage data marker. Check the mounted data directory.")
    value = marker.read_bytes()
    need(re.fullmatch(b"[0-9a-f]{64}", value), "Unexpected Garage data marker format.")
    return hashlib.sha256(value).hexdigest()


def wait_for(read, seconds, message):
    end = time.monotonic() + seconds
    while True:
        try:
            value = read()
            if value:
                return value
            reason = ""
        except (Stop, FileNotFoundError) as exc:
            reason = " " + str(exc)
        if time.monotonic() >= end:
            raise Stop(message + reason)
        time.sleep(2)


def preflight():
    info, session, dev = mounted_disk()
    need(nas_sessions() == [session], "Another session also uses homestorage. Review it before maintenance.")
    saved_login(info)
    cid, st = garage()
    need(st["Running"], "Garage is already stopped and no maintenance record exists.")
    check_live_bind(cid)
    no_other_binds(cid)
    check_counters(info["uuid"])
    node = health(cid)
    marker = storage_files(node)
    say("Garage", NAME, "| healthy | node", node[:16])
    say("Btrfs", info["uuid"], "|", dev, "on", ROOT, "| read/write")
    say("iSCSI", PORTAL, "|", info["iqn"], "| LUN", info["lun"], "|", session.name)
    return dict(version=1, disk=info, container=cid, node=node, marker=marker)


def record(data):
    if not STATE.exists():
        STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    need(STATE.resolve() == STATE and STATE.stat().st_uid == os.getuid()
         and not STATE.stat().st_mode & 0o077, "Expected a private maintenance state directory.")
    with tempfile.NamedTemporaryFile(mode="w", dir=STATE, delete=False) as out:
        json.dump(data, out, sort_keys=True)
        out.flush()
        os.fsync(out.fileno())
    try:
        os.link(out.name, RECEIPT)  # Never overwrite an earlier maintenance record.
    finally:
        os.unlink(out.name)
    sync_state()


def sync_state():
    fd = os.open(STATE, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def pending():
    if not os.path.lexists(RECEIPT):
        return None
    st = RECEIPT.lstat()
    need(STATE.resolve() == STATE and stat.S_ISREG(st.st_mode)
         and st.st_uid == os.getuid() and not st.st_mode & 0o077 and st.st_size < 4096,
         "Unexpected maintenance record. Do not remove it.")
    data = json.loads(RECEIPT.read_text())
    info = data["disk"]
    need(data["version"] == 1 and re.fullmatch(HEX64, data["node"]) and re.fullmatch(HEX64, data["marker"])
         and re.fullmatch(HEX64, data["container"]) and info["portal"] == PORTAL
         and re.fullmatch(TARGET, info["iqn"]) and re.fullmatch(r"[\w.:-]+", info["iface"])
         and info["tpgt"].isdecimal() and info["uuid"] == configuration(),
         "The saved maintenance record and current configuration do not agree.")
    return data


# A normal umount only proves detachment in this mount namespace. An exclusive
# read-only open also fails on a disk still claimed by another filesystem.
EXCLUSIVE = """
import os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_EXCL | os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    st = os.fstat(fd)
    os.close(fd)
    ok = stat.S_ISBLK(st.st_mode) and f'{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}' == sys.argv[2]
except OSError:
    ok = False
sys.exit(0 if ok else 1)
"""


def free_disk(dev):
    need(not mount(), "The mount has reappeared.")
    number = attr(SYS / "block" / dev.name / "dev")
    run("/usr/bin/python3", "-I", "-B", "-c", EXCLUSIVE, str(dev), number, root=True,
        op="Exclusive read-only disk check. Look for another mount or a busy LUN")


def offline(d):
    stopped(d["container"])
    return not mount() and named_session(d["disk"]["iqn"]) is None and not nas_sessions()


def network_path():
    """Check the storage path from Services. No iSCSI login or application data."""
    say("   Testing TCP from Services", SERVICES, "to", PORTAL)
    for attempt in range(2):
        if attempt:
            time.sleep(3)
        try:
            with socket.create_connection((NAS, 3260), timeout=4, source_address=(SERVICES, 0)):
                pass
        except OSError as exc:
            raise Stop(f"Services could not reach {PORTAL} ({exc.strerror or 'connection timed out'}). "
                       "Check the core switch, gateway and NAS target. Keep backups paused.") from None
    return True


def check_path(d):
    """Allow an intermediate connectivity check only while storage stays offline."""
    need(d, "No pending maintenance. Use check to inspect Garage.")
    need(offline(d), "Storage is no longer detached. Run check before further device work.")
    need(network_path(), "Storage connectivity check failed.")
    need(offline(d), "The storage state changed during the check. Stop and run check.")
    say("PATH READY | TCP port 3260 reachable from Services. Garage and storage remain offline.")
    say("Verify each updated device and its version in UniFi. Run resume after the final device.")


def manual_work():
    say("5  Perform only the planned work, one device at a time. Keep Services running.")
    say("   NAS            Reboot homestorage in DSM. Wait for DSM and iSCSI to return.")
    say("   Core switch    Update switch-core firmware in UniFi Network.")
    say("   Cloud Gateway  Update UniFi OS on cloudgateway (Cloud Gateway Fiber).")
    say("   Early Access | Manual updates. Check release notes and verify the installed version.")
    say("   A network update needs no NAS reboot. Keep Garage detached and backups paused.")
    say("   Before another device, run path and wait for PATH READY.")
    say("   With maintain, use a second terminal for path. SSH may drop during an update.")
    say("   After the final device is verified, run resume or type READY at the maintain prompt.")


def prepare(d):
    info, cid = d["disk"], d["container"]
    say("2  Stopping Garage gracefully. No forced termination.")
    if garage(cid)[1]["Running"]:
        mounted_disk(info)
        check_live_bind(cid)
        need(health(cid) == d["node"], "Garage node changed during preparation.")
        need(storage_files(d["node"]) == d["marker"], "Garage data marker changed.")
        # -1 disables Podman's automatic SIGKILL. The outer timeout only ends the client.
        pod("stop", "--time=-1", cid, timeout=240)
    stopped(cid)
    say("3  Checking the LUN, flushing Btrfs and unmounting", ROOT)
    if mount():
        _, s, dev = mounted_disk(info)
        need(nas_sessions() == [s], "Additional NAS session detected.")
        no_other_binds(cid)
        run("sync", "-f", str(ROOT), root=True, timeout=120, op="Btrfs sync")
        check_counters(info["uuid"])
        stopped(cid)
        need(mounted_disk(info)[1:] == (s, dev), "The disk changed before unmount.")
        run("umount", "--", str(ROOT), root=True, timeout=120, op="Normal unmount")
    need(not mount(), "Unmount could not be verified. No logout attempted.")
    say("4  Checking the specific iSCSI session before logout.")
    s = named_session(info["iqn"])
    if s:
        need(nas_sessions() == [s], "Another iSCSI session also uses the NAS.")
        saved_login(info)
        live, dev = identify(s, info["uuid"])
        need(live == info, "The session no longer matches the saved device.")
        stopped(cid)
        free_disk(dev)
        need(not mount() and named_session(info["iqn"]) == s and session_disk(s).name == dev.name,
             "Mount or session changed before logout.")
        run("iscsiadm", "-m", "session", "-r", s.name[7:], "--logout", root=True,
            timeout=120, op="Logout of the Garage session")
    wait_for(lambda: offline(d), 20, "Could not verify that Garage and the NAS session are offline.")
    say("PREPARED | Garage stopped cleanly, Btrfs unmounted, NAS iSCSI session absent.")
    manual_work()


def reattach(info):
    portal = saved_login(info)
    target = info["iqn"]
    if not named_session(target):
        need(not mount() and not nas_sessions(), "Unexpected mount or NAS session before login.")
        run("iscsiadm", "-m", "node", "-T", target, "-p", portal, "-I", info["iface"], "--login",
            root=True, timeout=150, op="Login to the Garage target")

    def online():
        s = named_session(target)
        if not s:
            return None
        return identify(s, info["uuid"])

    live, dev = wait_for(online, 90, "The LUN did not become ready.")
    need(live == info, "iSCSI or Btrfs identity mismatch. Mount and startup refused.")
    if not mount():
        free_disk(dev)
        need(ROOT.resolve(strict=True) == ROOT and ROOT.is_dir()
             and not any(ROOT.iterdir()), "The unmounted directory is missing, redirected or not empty.")
        need(configuration() == info["uuid"] and online() == (info, dev),
             "LUN or fstab changed before mount.")
        run("mount", "--", str(ROOT), root=True, timeout=120, op="Mount from fstab")
    mounted_disk(info)


def resume(d):
    info, cid = d["disk"], d["container"]
    say("6  Checking the network before restoring storage and Garage.")
    need(network_path(), "Storage connectivity check failed. Keep backups paused.")
    if garage(cid)[1]["Running"]:
        # Interrupted after startup, or before the stop. Never mount over a running process.
        mounted_disk(info)
        check_live_bind(cid)
    else:
        stopped(cid)
        reattach(info)
    check_counters(info["uuid"])
    need(storage_files(d["node"]) == d["marker"], "The Garage data marker changed. Check the LUN.")
    say("   Verified", info["uuid"], "read/write at", ROOT)
    say("7  Starting or verifying the existing Garage container.")
    if not garage(cid)[1]["Running"]:
        mounted_disk(info)
        pod("start", cid, timeout=100)
    try:
        check_live_bind(cid)
        node = wait_for(lambda: health(cid), 90, "Garage health check did not pass.")
        need(node == d["node"], "Garage node ID differs from the pre-maintenance node.")
        mounted_disk(info)
        check_live_bind(cid)
        check_counters(info["uuid"])
    except (Stop, OSError, ValueError, KeyError, KeyboardInterrupt):
        say("Garage may be running but is unverified. Keep backups paused and run check.")
        raise
    RECEIPT.unlink()
    sync_state()
    say("GARAGE READY | same node", node[:16], "| 1 storage node up | 256/256 healthy partitions")
    say("8  Separately re-enable only the backup tasks you paused in DSM Task Scheduler.")
    say("The script has not changed any schedules.")


def nas_history():
    """Report only recognised local boot and shutdown markers, never log contents."""
    import re
    from datetime import datetime, timezone
    from pathlib import Path

    def utc(t):
        return t.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")

    try:
        stat = Path("/proc/stat").read_text(encoding="ascii")
        seconds = int(re.findall(r"^btime ([0-9]+)$", stat, re.M)[0])
        print("Current NAS boot (/proc/stat btime) |", utc(datetime.fromtimestamp(seconds, timezone.utc)))
    except (OSError, ValueError, IndexError, OverflowError):
        print("Current NAS boot (/proc/stat btime) | unavailable")

    stamp = re.compile(
        r"^([0-9]{4}[-/][0-9]{2}[-/][0-9]{2}[T ][0-9:]{8}(?:[.][0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})?"
        r"|[A-Z][a-z]{2} +[0-9]{1,2} [0-9:]{8})\s+")
    def timestamp(s):
        if s[0].isalpha():
            # Validate leap day without attributing a year to legacy syslog records.
            t = datetime.strptime("2000 " + s, "%Y %b %d %H:%M:%S")
            return t.strftime("%m-%d %H:%M:%S (year and offset absent)")
        s = re.sub(r"([+-][0-9]{2})([0-9]{2})$", r"\1:\2", s)
        t = datetime.fromisoformat(s.replace("/", "-").replace("Z", "+00:00"))
        return utc(t) if t.tzinfo else t.strftime("%Y-%m-%d %H:%M:%S (offset absent)")

    patterns = [
        ("Kernel start", r"kernel:\s*(?:\[\s*[0-9.]+\]\s*)?Linux version [0-9]"),
        ("DSM boot", r"System started to boot up\b"),
        ("Startup finished", r"systemd\[1\]: Startup finished in\b|Startup finished in [^()]{1,60}\(kernel\)"),
        ("Previous shutdown marked improper", r"System booted up from an improper shutdown\b"),
        ("Shutdown requested", r"Server started counting down to (?:shutdown|reboot)\b"),
        ("Shutdown", r"systemd\[1\]: (?:Shutting down|Reached target (?:Shutdown|Reboot|Power-Off))\b"),
        ("Restart", r"kernel:\s*(?:\[\s*[0-9.]+\]\s*)?(?:reboot: )?Restarting system\b"),
    ]
    markers = re.compile("|".join("(" + pattern + ")" for _, pattern in patterns), re.I)
    files = re.compile(r"(?:messages|(?:kern|synobootup|synoshutdown|systemd|synosystemd)\.log)"
                       r"(?:[.-][0-9]+)?(?:\.gz|\.xz|\.bz2)?")
    codecs = {".gz": "gzip", ".xz": "lzma", ".bz2": "bz2"}
    errors = (OSError, EOFError, ImportError, ValueError)
    try:
        import lzma
        errors += (lzma.LZMAError,)
    except ImportError:
        pass
    try:
        import zlib
        errors += (zlib.error,)
    except ImportError:
        pass
    candidates = (b"linux version", b"system started to boot", b"startup finished",
                  b"system booted", b"server started", b"shutting down", b"reached target", b"restarting system")
    events = {}
    scanned = skipped = undated = 0
    for path in Path("/var/log").glob("*"):
        if not files.fullmatch(path.name) or path.is_symlink() or not path.is_file():
            continue
        try:
            codec = __import__(codecs[path.suffix]) if path.suffix in codecs else None
            with (codec.open if codec else open)(path, "rb") as stream:
                for raw in stream:
                    sample = raw[:768].lower()
                    if not any(hint in sample for hint in candidates):
                        continue
                    line = raw[:768].decode("ascii", "replace")
                    match = markers.search(line)
                    if not match:
                        continue
                    tag = stamp.match(line)
                    try:
                        when = timestamp(tag[1]) if tag else None
                    except (ValueError, OverflowError):
                        when = None
                    if when is None:
                        undated += 1
                    else:
                        label = patterns[match.lastindex - 1][0]
                        events.setdefault((when, label), set()).add(path.name)
            scanned += 1
        except errors:
            skipped += 1

    print("NAS text logs |", scanned, "read |", skipped, "unreadable |", undated, "undated markers")
    for (when, label), sources in sorted(events.items()):
        print(when, "|", label, "|", ", ".join(sorted(sources)))
    if not events:
        print("No dated boot or shutdown markers found in the available text logs.")
    print("One boot can produce several markers. For missing dates check DSM Log Center > Logs > General and any archives.")


def services_history():
    """Only print event types, volume classifications and UTC times."""
    events = set()
    start = ("start", "stop", "kill", "restart", "died", "exited", "remove", "pause", "unpause")
    common = ["journalctl", "--quiet", "--no-pager", "--output=json",
              "--output-fields=MESSAGE,SYSLOG_IDENTIFIER,PODMAN_EVENT,PODMAN_NAME"]
    filters = [
        ["SYSLOG_IDENTIFIER=podman", "PODMAN_TYPE=container", "PODMAN_NAME=" + NAME,
         "_UID=" + str(os.getuid()), *["PODMAN_EVENT=" + e for e in start]],
        [r"--grep=(?i)iscsi|connection\s*\d+:|recovery timed out|BTRFS.*(?:first mount|last unmount)",
         "_TRANSPORT=kernel", "+", "SYSLOG_IDENTIFIER=iscsid", "+", "SYSLOG_IDENTIFIER=iscsiadm"]]
    issues = False
    try:
        current = configuration()
    except (Stop, OSError):
        current = None
    for query in filters:
        cmd = ["sudo", "-n", "--", "timeout", "120s", *common, *query]
        with sp.Popen(cmd, stdout=sp.PIPE, env=ENV) as proc:
            for line in proc.stdout:
                try:
                    item = json.loads(line)
                    epoch = int(item["__REALTIME_TIMESTAMP"]) // 1000000
                    when = dt.datetime.fromtimestamp(epoch, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
                except (KeyError, ValueError, TypeError, OverflowError):
                    issues = True
                    continue
                raw = item.get("MESSAGE", "")
                if item.get("PODMAN_NAME") == NAME and item.get("PODMAN_EVENT") in start:
                    events.add((when, "Garage " + item["PODMAN_EVENT"]))
                elif isinstance(raw, str):
                    line = raw.lower()
                    if "btrfs" in line and ("first mount" in line or "last unmount" in line):
                        if OLD_UUID in line or (current and current in line):
                            events.add((when, "Btrfs " + ("mount" if "first mount" in line else "unmount")
                                        + (" (old UUID)" if OLD_UUID in line else " (current UUID)")))
                    elif item.get("SYSLOG_IDENTIFIER") in ("iscsiadm", "iscsid") or re.search(
                            r"iscsi|connection\s*[0-9]+:", line):
                        for label, pattern in (
                            ("recovered", "operational after recovery|successfully recovered|session reinstated"),
                            ("timeout", "timed out|timeout expired"),
                            ("connection error", "conn(ection)? error|connection .*error|login error|failed|closed|lost|refused"),
                            ("logout", "logout|logged out|shut.?down"),
                            ("login", "login|logged in|operational")):
                            if re.search(pattern, line):
                                events.add((when, "iSCSI " + label))
                                break
            if proc.wait():
                issues = True
    say("Services | UTC | iSCSI messages can cover other sessions.")
    for when, label in sorted(events):
        say(when, "|", label)
    if issues or not events:
        say("Some journal queries failed or had no retained matches.")
    say("Missing events cannot establish whether Garage was running at any NAS restart.")


def action(method):
    services_host()
    if method == "events":
        services_history()
        return
    for binary in ("podman", "iscsiadm", "blkid", "sync", "mount", "umount", "stat"):
        need(shutil.which(binary, path=ENV["PATH"]), "Missing Services command " + binary)
    need(pod("info", "--format", "{{.Host.Security.Rootless}}").lower() == "true",
         "Expected local rootless Podman.")
    # A directory lock works across SSH connections and leaves no stale lock file.
    fd = os.open(APP, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop("Another Garage maintenance command is active.") from None
        d = pending()
        if method == "check":
            if d:
                _, st = garage(d["container"])
                say("Pending maintenance | Garage", st["Status"], "| mount", mount() or "absent",
                    "| session", "present" if named_session(d["disk"]["iqn"]) else "absent")
                say("If preparation was interrupted, retry prepare before any device work.")
                say("Use path between devices. Use resume once all work is complete or cancelled.")
            else:
                preflight()
                say("CHECK PASSED | No services, mounts or schedules changed.")
        elif method == "path":
            check_path(d)
        elif method == "prepare":
            say("1  Pause the Garage backup schedules. Wait for all backups and other writers to finish.")
            say("   Check other affected clients separately before a NAS reboot or a UniFi update.")
            say("   This stops", NAME, "on Services and disconnects its data disk.")
            need(input("Type PAUSED to continue with steps 2 to 4: ").strip() == "PAUSED",
                 "Preparation cancelled.")
            need(pending() == d, "The maintenance record changed. Run check again.")
            if not d:
                d = preflight()
                record(d)
            prepare(d)
        elif method == "resume":
            need(d, "No pending preparation on Services. Use check to see the live state.")
            resume(d)
        else:
            raise Stop("Unknown maintenance action.")
    finally:
        os.close(fd)


def ssh(host, command):
    need(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.@_-]*", host), "Use a simple SSH alias or user@host.")
    return sp.call(["ssh", "-t", "-o", "ConnectTimeout=12", "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3", host, command])


def nas_report(host):
    import inspect
    code = inspect.getsource(nas_history) + "\nnas_history()\n"
    command = ('unset LD_PRELOAD\n'
               'for py in /usr/bin/python3 /bin/python3 /opt/bin/python3\ndo\n'
               '  if [ -x "$py" ] && "$py" -I -B -c "import sys\nsys.exit(sys.version_info < (3,8))"\n  then\n'
               '    exec sudo "$py" -I -B -c ' + shlex.quote(code) + '\n'
               '  fi\n'
               'done\n'
               'echo "Python 3.8+ not found on NAS. Use DSM Log Center." >&2\nexit 1')
    say("Reading retained NAS startup and shutdown markers on", host)
    return ssh(host, command)


def main():
    program = Path(sys.argv[0]).name
    if program == "-c":
        program = f"garage-maintenance-{VERSION}.py"
    runbook = RUNBOOK.format(version=VERSION, script=shlex.quote(program))
    p = argparse.ArgumentParser(
        prog=program, usage="python3 %(prog)s [command] [options]",
        description=runbook, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["check", "history", "maintain", "prepare", "path", "resume", "events"],
                   nargs="?", default="check", help=argparse.SUPPRESS)
    p.add_argument("--runbook", action="store_true", help="print the runbook offline for saving or printing")
    p.add_argument("--version", action="version", version=f"Garage maintenance {VERSION}")
    destination = p.add_mutually_exclusive_group()
    destination.add_argument("--host", default="sp", metavar="HOST", help="Services SSH destination (default sp)")
    destination.add_argument("--local", action="store_true", help="run on Services as the Podman owner")
    p.add_argument("--nas", default=ACCOUNT+"@"+NAS, metavar="HOST",
                   help=f"NAS SSH destination for history (default {ACCOUNT}@{NAS})")
    a = p.parse_args()
    if a.runbook:
        print(runbook, end="")
        return 0
    if a.local and sys.platform != "linux":
        p.error("--local is for the Services VM only")

    def on_services(method):
        if a.local:
            action(method)
            return 0
        code = Path(__file__).read_text(encoding="utf-8")
        cmd = "/usr/bin/python3 -I -B -c " + shlex.quote(code) + " --local " + method
        rc = ssh(a.host, cmd)
        if rc == 255:
            say("SSH to Services failed or disconnected. Wait for connectivity, then run check.")
            say("During maintenance leave backups paused. Verify the state before continuing.")
        return rc

    if a.command == "history":
        nas_status = nas_report(a.nas)
        if nas_status:
            say("NAS history unavailable. Check the SSH alias with --nas or use DSM Log Center.")
        status = on_services("events")
        return status or nas_status
    if a.command == "maintain":
        rc = on_services("prepare")
        if rc:
            return rc
        say("Wait for all planned changes to finish and verify the devices, network and NAS.")
        say("You can also close this terminal and run resume later.")
        if input("Type READY after the final device to reconnect and start Garage: ").strip() != "READY":
            say("Maintenance remains open. Run resume when ready.")
            return 1
        return on_services("resume")
    return on_services(a.command)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyboardInterrupt, EOFError):
        say("\nInterrupted. Use check to inspect the current state. Keep backups paused during maintenance.")
        sys.exit(130)
    except (Stop, OSError, ValueError, KeyError, IndexError, TypeError, sp.SubprocessError) as exc:
        say("STOP |", str(exc) if isinstance(exc, (Stop, OSError)) else type(exc).__name__)
        say("If preparation failed, do not reboot or update devices. Keep backups paused until Garage is verified.")
        say("Use check to inspect the state. Fix the reported issue before retrying.")
        sys.exit(1)

