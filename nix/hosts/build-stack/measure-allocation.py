"""One journal sample. Both lanes share one accounting pass, never a cleanup lock."""

import ctypes as c
import errno
import fcntl
import json
import os
import resource
import signal
import stat
import sys
import time
from contextlib import contextmanager
from datetime import datetime, timezone

# First bucket wins across hard links. Runner /cache volumes belong to Docker.
# Dagger's Cargo and /sccache mounts have no stable host subdirectory mapping.
# Runner /ci/tmp and runner Cargo, in contrast, are independent host binds.
STORES = (
    'var/lib/docker-mr', 'var/lib/docker-protected',
    'var/lib/dagger-mr', 'var/lib/dagger-protected', 'var/lib/dagger-mr-v1',
    'var/cache/cargo-mr', 'var/cache/cargo-protected', 'var/cache/ci-tmp-mr',
    'var/cache/tofu-plugins-mr', 'var/cache/ci-xdg-mr',
    'var/lib/gitlab-runner', 'var/lib/gitlab-runner-protected',
    'var/lib/build-mr', 'var/lib/build-protected', 'nix/store',
)
# Four hourly Docker samples cost at most 120 CPU seconds on one core.
# Keep wall time below StopPost's timeout, use idle I/O and cap metadata work
# even when the cache is hot. No per-file memory for single-link files.
WALL_SECONDS = 45
CPU_SECONDS = 30
MAX_ENTRIES = 8_000_000
MAX_LINKS = 1_000_000
MAX_PROC_ENTRIES = 200_000


class Limit(Exception):
    pass


class Deadline(Exception):
    pass


def expire(*_):
    raise Deadline


def reason(exc):
    if isinstance(exc, OSError):
        return errno.errorcode.get(exc.errno, 'io_error')
    if isinstance(exc, Limit):
        return str(exc)
    return type(exc).__name__


def deleted_open(device, pids):
    """Only here follow links: procfs magic links refer to the open inode."""
    seen = set()
    total = 0
    remaining = MAX_PROC_ENTRIES
    failure = None
    end = time.monotonic() + 3
    try:
        for pid in pids:
            if not pid.isdecimal():
                continue
            remaining -= 1
            if remaining < 0 or time.monotonic() >= end:
                raise Limit('proc_budget')
            try:
                with os.scandir('/proc/' + pid + '/fd') as entries:
                    for entry in entries:
                        remaining -= 1
                        if remaining < 0 or time.monotonic() >= end:
                            raise Limit('proc_budget')
                        try:
                            info = os.stat(entry.path, follow_symlinks=True)
                        except OSError as exc:
                            failure = reason(exc)
                            continue
                        if (info.st_dev == device and info.st_nlink == 0
                                and stat.S_ISREG(info.st_mode) and info.st_ino not in seen):
                            seen.add(info.st_ino)
                            total += info.st_blocks * 512
            except OSError as exc:
                failure = reason(exc)
    except Limit:
        return 'timeout', None, 'proc_budget'
    except OSError as exc:
        return 'error', None, reason(exc)
    if failure:
        return 'partial', total or None, failure
    return 'complete', total, None


# Linux statx(2) UAPI. st_dev alone cannot detect file or directory binds.
# Ask for metadata and mount identity in the same syscall, without triggering
# automounts. AT_EMPTY_PATH also lets us check the actual directory we opened.
class Metadata(c.Structure):
    _fields_ = [('mask', c.c_uint32), ('blksize', c.c_uint32), ('attrs', c.c_uint64),
                ('links', c.c_uint32), ('uid', c.c_uint32), ('gid', c.c_uint32),
                ('mode', c.c_uint16), ('pad', c.c_uint16), ('ino', c.c_uint64),
                ('size', c.c_uint64), ('blocks', c.c_uint64), ('unused', c.c_byte * 80),
                ('dev_major', c.c_uint32), ('dev_minor', c.c_uint32),
                ('mount', c.c_uint64), ('tail', c.c_byte * 104)]

    @property
    def device(self):
        return os.makedev(self.dev_major, self.dev_minor)


statx = c.CDLL(None, use_errno=True).statx
REQUIRED = 0x1000 | 0x400 | 0x100 | 0x4 | 0x1  # MNT_ID, BLOCKS, INO, NLINK, TYPE


def metadata(fd, name=''):
    data = Metadata()
    if statx(fd, os.fsencode(name), 0x100 | 0x800 | 0x1000, REQUIRED, c.byref(data)):
        raise OSError(c.get_errno(), 'statx')
    if data.mask & REQUIRED != REQUIRED:
        raise Limit('missing_statx_fields')
    return data


@contextmanager
def directory(parent, name, expected=None):
    fd = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NOATIME, dir_fd=parent)
    try:
        if expected is not None:
            actual = metadata(fd)
            if (actual.mount, actual.ino) != (expected.mount, expected.ino):
                raise Limit('directory_changed')
        yield fd
    finally:
        os.close(fd)


class Allocation:
    def __init__(self, root):
        self.root = root
        self.fs = metadata(root)
        self.links = set()
        self.remaining = MAX_ENTRIES

    def add(self, info):
        if not stat.S_ISDIR(info.mode) and info.links > 1:
            if info.ino in self.links:
                return
            if len(self.links) >= MAX_LINKS:
                raise Limit('hard_link_limit')
            self.links.add(info.ino)
        self.total += info.blocks * 512

    def walk(self, fd, path, mount, depth=0):
        if depth >= 128:
            raise Limit('depth_limit')
        with os.scandir(fd) as entries:
            for entry in entries:
                self.remaining -= 1
                if self.remaining < 0:
                    raise Limit('entry_limit')
                # Only the other-root sweep needs relative paths. Prune named
                # buckets even if their own measurement failed.
                child = None if path is None else path + entry.name
                if child in STORES:
                    continue
                try:
                    info = metadata(fd, entry.name)
                    if info.mount != mount or info.device != self.fs.device:
                        continue
                    self.add(info)
                    if stat.S_ISDIR(info.mode):
                        with directory(fd, entry.name, info) as sub:
                            self.walk(sub, None if child is None else child + '/', mount, depth + 1)
                except OSError as exc:
                    self.failure = reason(exc)

    def nix_self_bind(self, info):
        # NixOS mounts /nix/store read-only over itself (boot.nixStoreMountOpts).
        # Accept only that canonical root, never an alias to another subtree.
        with open('/proc/self/mountinfo', 'rb') as mounts:
            for index, line in enumerate(mounts):
                if index >= 16384:
                    raise Limit('mount_limit')
                fields = line.split(None, 6)
                if int(fields[0]) == info.mount:
                    return (fields[3:5] == [b'/nix/store', b'/nix/store']
                            and b'ro' in fields[5].split(b','))
        return False

    def descend(self, fd, parts, nix_store):
        info = metadata(fd, parts[0])
        if not stat.S_ISDIR(info.mode):
            raise Limit('not_directory')
        if info.device != self.fs.device:
            raise Limit('foreign_device')
        if info.mount != self.fs.mount and not (nix_store and len(parts) == 1 and self.nix_self_bind(info)):
            raise Limit('mount_boundary')
        with directory(fd, parts[0], info) as sub:
            if len(parts) > 1:
                self.descend(sub, parts[1:], nix_store)
            else:
                self.add(info)
                self.walk(sub, None, info.mount)

    def measure(self, path):
        self.failure = None
        self.total = 0
        try:
            if path:
                self.descend(self.root, path.split('/'), path == 'nix/store')
            else:
                self.add(self.fs)
                self.walk(self.root, '', self.fs.mount)
        except FileNotFoundError:
            return dict(status='absent', reason='ENOENT')
        except (OSError, Limit) as exc:
            self.failure = reason(exc)
        if self.failure:
            return dict(status='partial', reason=self.failure, observed_bytes=self.total or None)
        return dict(status='complete', allocated_bytes=self.total)


def sample(event, root, pid):
    vfs = os.statvfs(root)
    event.update(root_used_bytes=(vfs.f_blocks - vfs.f_bfree) * vfs.f_frsize,
                 root_available_bytes=vfs.f_bavail * vfs.f_frsize,
                 root_reserved_bytes=(vfs.f_bfree - vfs.f_bavail) * vfs.f_frsize)
    # One shared, root-owned inode. No lock file in either job's namespace.
    with directory(None, os.path.join(root, 'run/build-stack/allocation')) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            event.update(scan_status='busy', reason='scan_lock')
            return
        with directory(None, root) as fd:
            scan = Allocation(fd)
            # Sample descriptors first so even a truncated tree has gap evidence.
            event['deleted_open_status'] = 'timeout'
            try:
                processes = os.scandir('/proc')
            except OSError as exc:
                event.update(deleted_open_status='error', deleted_open_reason=reason(exc))
            else:
                with processes:
                    pids = [pid] if pid else (p.name for p in processes)
                    status, size, why = deleted_open(scan.fs.device, pids)
                    event.update(deleted_open_status=status, deleted_open_bytes=size,
                                 deleted_open_reason=why)
            for path in STORES:
                name = 'nix-store' if path == 'nix/store' else path.split('/')[-1]
                event['active_store'] = name
                row = dict(store=name, **scan.measure(path))
                if name.startswith('dagger-'):
                    row['compiler_cache'] = 'included_opaque'
                event['stores'].append(row)
            event['active_store'] = 'other_root'
            event['other_root'] = scan.measure('')
            del event['active_store']
            complete = all(s['status'] == 'complete' or
                           (s['status'] == 'absent' and s['store'] == 'dagger-mr-v1')
                           for s in event['stores'])
            complete = complete and event['other_root']['status'] == 'complete'
            event['scan_status'] = 'complete' if complete else 'partial'


def reconcile(event):
    rows = event['stores']
    rows.sort(key=lambda row: row.get('allocated_bytes', -1), reverse=True)
    measured = [row['allocated_bytes'] for row in rows if 'allocated_bytes' in row]
    if not measured:
        return
    total = sum(measured)
    gap = event['root_used_bytes'] - total
    event.update(measured_store_bytes=total, residual_bytes=gap)
    other = event.get('other_root', {}).get('allocated_bytes')
    deleted = event['deleted_open_bytes']
    if other is not None and event['deleted_open_status'] == 'complete':
        event['remaining_bytes'] = gap - other - deleted


def main(cleanup, phase, root='/', pid=None):
    # A controlled sample can specify a filesystem tree and the process
    # holding its descriptors. The systemd hooks always cover the whole host.
    start = time.monotonic()
    event = dict(event='build_stack_allocation', version=1, cleanup=cleanup,
                 invocation_id=os.getenv('INVOCATION_ID'), phase=phase,
                 timestamp=datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z"),
                 root_used_bytes=None, root_available_bytes=None, stores=[],
                 deleted_open_status='not_run', deleted_open_bytes=None,
                 deleted_open_scope='one_process' if pid else 'host')
    if phase == 'after':
        event.update(cleanup_result=os.getenv('SERVICE_RESULT'),
                     exit_code=os.getenv('EXIT_CODE'), exit_status=os.getenv('EXIT_STATUS'))
    try:
        os.nice(19)
        resource.setrlimit(resource.RLIMIT_AS, (256 << 20, 256 << 20))
        signal.signal(signal.SIGALRM, expire)
        signal.signal(signal.SIGXCPU, expire)
        resource.setrlimit(resource.RLIMIT_CPU, (CPU_SECONDS, CPU_SECONDS + 2))
        signal.alarm(WALL_SECONDS)
        sample(event, root, pid)
    except Deadline:
        event.update(scan_status='timeout', reason='scan_deadline')
    except Exception as exc:
        # Do not send exception text (which may contain job names) to journald.
        event.update(scan_status='error', reason=reason(exc))
    finally:
        signal.alarm(0)
    if 'active_store' in event:
        name = event.pop('active_store')
        result = dict(status=event['scan_status'], reason=event['reason'])
        if name == 'other_root':
            event['other_root'] = result
        elif not any(row['store'] == name for row in event['stores']):
            event['stores'].append(dict(store=name, **result))
    reconcile(event)
    event['elapsed_ms'] = int(1000 * (time.monotonic() - start))
    print(json.dumps(event, separators=(',', ':')))


if __name__ == '__main__':
    main(*sys.argv[1:])
