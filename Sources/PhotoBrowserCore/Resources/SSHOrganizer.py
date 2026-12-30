"""RawGlance opt-in organizer. A separate SSH process, never part of browsing."""
import contextlib
import ctypes
import errno
import hashlib
import json
import os
import stat
import struct
import sys
import time
import uuid

IN = sys.stdin.buffer
OUT = sys.stdout.buffer
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
NEW = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
BIN = ".RawGlanceTrash"
MARKER = ".rawglance-v1"
INFO = ".info.json"


class Refused(Exception):
    pass


def check(ok, reason="invalid"):
    if not ok:
        raise Refused(reason)


def receive():
    prefix = IN.read(4)
    if not prefix:
        return None
    n = struct.unpack(">I", prefix)[0]
    check(0 < n <= 32768)
    return json.loads(IN.read(n))


def reply(key, status, value=None):
    header = json.dumps(dict(id=key, status=status)).encode()
    data = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode() if value is not None else b''
    check(len(data) <= 4 * 1024 * 1024)
    OUT.write(struct.pack(">I", len(header)) + header + struct.pack(">I", len(data)) + data)
    OUT.flush()


def validate(path, root=False):
    check(isinstance(path, str) and 0 < len(path.encode()) <= 4096)
    parts = path.split("/")
    check(len(parts) <= 256 and all(x and x not in (".", "..") and
          (root or not x.startswith(".")) and not any(ord(c) < 32 or ord(c) == 127 for c in x) for x in parts))
    return parts


def token(value):
    check(isinstance(value, str) and str(uuid.UUID(value)) == value)
    return value


def key(st):
    return dict(dev=st.st_dev, ino=st.st_ino)


def stamp(st):
    check(stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode), "unsupported")
    return dict(ino=st.st_ino, ns=st.st_mtime_ns, size=0 if stat.S_ISDIR(st.st_mode) else st.st_size,
                directory=stat.S_ISDIR(st.st_mode))


def matches(st, expected):
    value = stamp(st)
    return (value['ino'] == expected['ino'] and value['size'] == expected['size']
            and value['directory'] == expected['directory'] and abs(value['ns']-expected['ns']) < 1000)


def identity(st):
    return st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def location(parent, leaf):
    return os.stat(leaf, dir_fd=parent, follow_symlinks=False)


def missing(parent, name):
    try:
        location(parent, name)
        return False
    except FileNotFoundError:
        return True


def below(base, pieces):
    fd = os.dup(base)
    try:
        for piece in pieces:
            child = os.open(piece, DIR, dir_fd=fd)
            os.close(fd)
            fd = child
        return fd
    except BaseException:
        os.close(fd)
        raise


@contextlib.contextmanager
def opened(base, pieces):
    fd = below(base, pieces)
    try:
        yield fd
    finally:
        os.close(fd)


def verify_root():
    with opened(slash, root_parts) as fd:
        check(key(os.fstat(fd)) == authorized, "rootChanged")


def verify_folder(pieces, expected):
    with opened(root, pieces) as fresh:
        actual = key(os.fstat(fresh))
        check(actual['dev'] == authorized['dev'], "differentVolume")
        check(actual == expected, "changed")


def exclusive(src_fd, name, dst_fd, new_name):
    # Standard POSIX rename can silently replace the target. Never emulate
    # no-replace with a stat followed by rename.
    libc = ctypes.CDLL(None, use_errno=True)
    call = getattr(libc, "renameatx_np" if sys.platform == "darwin" else "renameat2", None)
    check(call is not None, "noExclusive")
    call.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    call.restype = ctypes.c_int
    if call(src_fd, os.fsencode(name), dst_fd, os.fsencode(new_name), 4 if sys.platform == "darwin" else 1):
        code = ctypes.get_errno()
        if code in (errno.ENOSYS, errno.EINVAL, errno.ENOTSUP):
            raise Refused("noExclusive")
        raise OSError(code, os.strerror(code))


def write_all(fd, data):
    view = memoryview(data)
    while view:
        n = os.write(fd, view)
        check(n > 0, "io")
        view = view[n:]


def write_new(fd, name, data):
    out = os.open(name, NEW, 0o600, dir_fd=fd)
    try:
        write_all(out, data)
        os.fsync(out)
    finally:
        os.close(out)


def read_small(fd, name):
    f = os.open(name, READ, dir_fd=fd)
    try:
        st = os.fstat(f)
        check(stat.S_ISREG(st.st_mode) and st.st_size <= 32768 and st.st_uid == os.geteuid(), "invalidBin")
        return os.read(f, 32769)
    finally:
        os.close(f)


def private_folder(fd):
    st = os.fstat(fd)
    check(st.st_uid == os.geteuid() and st.st_dev == authorized['dev'] and not st.st_mode & 0o077, "invalidBin")


def new_private(parent, name):
    """Only tighten a freshly created, empty workspace. Some NAS file systems
    ignore the mkdir mode and inherit the parent share's permissions."""
    os.mkdir(name, 0o700, dir_fd=parent)
    mark = key(location(parent, name))
    try:
        with opened(parent, [name]) as fd:
            st = os.fstat(fd)
            check(key(st) == mark and st.st_uid == os.geteuid() and
                  st.st_dev == authorized['dev'] and not os.listdir(fd), "denied")
            if stat.S_IMODE(st.st_mode) & 0o777 != 0o700:
                os.fchmod(fd, 0o700)
            check(stat.S_IMODE(os.fstat(fd).st_mode) & 0o777 == 0o700, "denied")
            check(key(location(parent, name)) == mark, "changed")
        return mark
    except BaseException:
        try:
            if key(location(parent, name)) == mark:
                os.rmdir(name, dir_fd=parent)
        except OSError:
            pass
        raise


@contextlib.contextmanager
def trash(create=False):
    # Never take ownership of somebody else's directory with the same name.
    if create and missing(root, BIN):
        # Publish the marker and the private directory together. A concurrent
        # creator cannot cause us to chmod or initialize an existing bin.
        with temporary(root) as (folder, copy):
            write_new(folder, MARKER, b"RawGlance Trash 1\n")
            marker = key(location(folder, MARKER))
            try:
                sync_folder(folder)
                check(key(location(root, copy.staging)) == key(os.fstat(folder)), "changed")
                exclusive(root, copy.staging, root, BIN)
            except BaseException:
                if key(location(folder, MARKER)) == marker:
                    os.unlink(MARKER, dir_fd=folder)
                raise
    with opened(root, [BIN]) as fd:
        private_folder(fd)
        check(read_small(fd, MARKER) == b"RawGlance Trash 1\n", "invalidBin")
        yield fd


def record(slot, ticket):
    private_folder(slot)
    value = json.loads(read_small(slot, INFO))
    check(value['token'] == ticket and value['format'] == 1, "invalidBin")
    path = validate(value['path'])
    check(matches(location(slot, path[-1]), value['stamp']), "changed")
    return value


def trash_pages():
    if missing(root, BIN):
        return
    with trash() as directory:
        page, skipped = [], 0
        with os.scandir(directory) as entries:
            for entry in entries:
                if entry.name == MARKER:
                    continue
                try:
                    ticket = token(entry.name)
                    with opened(directory, [ticket]) as slot:
                        value = record(slot, ticket)
                        # Only return the fields the restore UI actually uses.
                        page.append({k: value[k] for k in ('token','path','stamp','parent','time')})
                except (Refused, OSError, ValueError, KeyError, TypeError):
                    skipped += 1
                if len(page) + skipped >= 96:
                    yield dict(records=page, skipped=skipped)
                    page, skipped = [], 0
        if page or skipped:
            yield dict(records=page, skipped=skipped)


def unique_copy(parent, name):
    stem, ext = os.path.splitext(name)
    candidate = name
    for number in range(2, 10002):
        if missing(parent, candidate):
            return candidate
        candidate = stem + ' ' + str(number) + ext
    raise Refused("collision")


def tree_stamp(parent, name):
    """Detect changes made below the top of a copied folder before undo."""
    digest = hashlib.sha256()
    count = 0

    def visit(fd, depth):
        nonlocal count
        check(depth <= 128, "tooMany")
        before = os.fstat(fd)
        for child in sorted(os.listdir(fd), key=os.fsencode):
            count += 1
            check(count <= 50000, "tooMany")
            st = location(fd, child)
            check(st.st_dev == authorized["dev"] and
                  (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)), "changed")
            digest.update(os.fsencode(child) + b"\0" + repr(identity(st)).encode() + b"\0")
            if stat.S_ISDIR(st.st_mode):
                with opened(fd, [child]) as nested:
                    check(key(os.fstat(nested)) == key(st), "changed")
                    visit(nested, depth+1)
        check(identity(os.fstat(fd)) == identity(before), "changed")
        digest.update(b"\0")

    with opened(parent, [name]) as directory:
        visit(directory, 1)
    return digest.hexdigest()


def sync_folder(fd):
    try:
        os.fsync(fd)
    except OSError as e:
        if e.errno not in (errno.EINVAL, errno.ENOTSUP):
            raise


class Copy:
    def __init__(self):
        self.total = 0
        self.reported = 0
        self.created = []
        self.files = 0
        self.last = time.monotonic()

    def note(self, parts, st):
        self.created.append((parts, key(st), stat.S_ISDIR(st.st_mode)))

    def clean(self, folder):
        # Unknown children and exchanged names are never removed on cancellation.
        for parts, mark, directory in reversed(self.created):
            try:
                with opened(folder, parts[:-1]) as fd:
                    if key(location(fd, parts[-1])) == mark:
                        if directory:
                            os.rmdir(parts[-1], dir_fd=fd)
                        else:
                            os.unlink(parts[-1], dir_fd=fd)
            except OSError:
                pass

    def tick(self):
        if self.total - self.reported >= 8 * 1024 * 1024 or time.monotonic() - self.last >= 0.4:
            self.last = time.monotonic()
            self.reported = self.total
            yield ("progress", self.total)

    def build(self, src, name, dst, path, before):
        self.files += 1
        check(self.files <= 50000 and len(path) <= 128, "tooMany")
        check(before.st_dev == authorized["dev"], "differentVolume")
        is_dir = stat.S_ISDIR(before.st_mode)
        check(is_dir or stat.S_ISREG(before.st_mode), "unsupported")
        inp = os.open(name, DIR if is_dir else READ, dir_fd=src)
        try:
            check(identity(os.fstat(inp)) == identity(before), "changed")
            if is_dir:
                os.mkdir(name, 0o700, dir_fd=dst)
                out = os.open(name, DIR, dir_fd=dst)
            else:
                out = os.open(name, NEW, 0o600, dir_fd=dst)
            try:
                self.note(path, os.fstat(out))
                if is_dir:
                    with os.scandir(inp) as children:
                        for child in children:
                            check(child.name != BIN and not child.name.startswith(".rawglance-tmp-"), "unsupported")
                            yield from self.build(inp, child.name, out, path + [child.name], location(inp, child.name))
                            yield from self.tick()
                else:
                    left = before.st_size
                    while left:
                        data = os.read(inp, min(left, 1024 * 1024))
                        check(data, "changed")
                        write_all(out, data)
                        self.total += len(data)
                        left -= len(data)
                        yield from self.tick()
                    check(os.fstat(out).st_size == before.st_size, "changed")
                os.utime(out, ns=(before.st_atime_ns, before.st_mtime_ns))
                if is_dir:
                    sync_folder(out)
                else:
                    os.fsync(out)
                check(identity(os.fstat(inp)) == identity(before), "changed")
                check(identity(location(src, name)) == identity(before), "changed")
            finally:
                os.close(out)
        finally:
            os.close(inp)


@contextlib.contextmanager
def temporary(parent):
    name = ".rawglance-tmp-" + str(uuid.uuid4())
    mark = new_private(parent, name)
    with opened(parent, [name]) as tmp:
        private_folder(tmp)
        check(key(os.fstat(tmp)) == mark, "changed")
        copy = Copy()
        copy.staging = name
        try:
            yield tmp, copy
        finally:
            copy.clean(tmp)
            try:
                if key(location(parent, name)) == mark:
                    os.rmdir(name, dir_fd=parent)
            except OSError:
                pass


@contextlib.contextmanager
def bin_slot(ticket, metadata=None):
    with trash(metadata is not None) as folder:
        created = new_private(folder, ticket) if metadata is not None else None
        with opened(folder, [ticket]) as slot:
            private_folder(slot)
            mark = key(os.fstat(slot))
            check(created is None or created == mark, "changed")
            if metadata is not None:
                write_new(slot, INFO, json.dumps(metadata, ensure_ascii=False).encode())
                sync_folder(slot)
                sync_folder(folder)
                sync_folder(root)
            info = key(location(slot, INFO))
            complete = False
            try:
                yield slot
                complete = True
            finally:
                # Keep every nonempty trash entry, even after a lost reply.
                try:
                    if ((metadata is not None or complete) and os.listdir(slot) == [INFO] and
                            key(location(folder, ticket)) == mark and
                            key(location(slot, INFO)) == info):
                        os.unlink(INFO, dir_fd=slot)
                        os.rmdir(ticket, dir_fd=folder)
                except OSError:
                    pass


def check_bin_slot(ticket, slot):
    with trash() as bin_dir:
        check(key(location(bin_dir, ticket)) == key(os.fstat(slot)), "invalidBin")


def operation(p):
    # The final publication needs a separate commit message. If the client
    # leaves while staging, closing this generator unwinds only our own files.
    kind = p['action']
    check(kind in ('move', 'copy', 'mkdir', 'trash', 'restore'))
    ticket = token(p['token'])
    original = p.get('source')
    path = p.get('destination')
    verify_root()
    with contextlib.ExitStack() as stack:
        def directory(parts, mark):
            verify_folder(parts, mark)
            fd = stack.enter_context(opened(root, parts))
            check(key(os.fstat(fd)) == mark, "changed")
            return fd

        if kind == 'restore':
            src = stack.enter_context(bin_slot(ticket))
            entry = record(src, ticket)
            check(entry['path'] == path and entry['parent'] == p['toFolder'], "changed")
            name = validate(path)[-1]
        elif kind != 'mkdir':
            parts = validate(original)
            src = directory(parts[:-1], p['fromFolder'])
            name = parts[-1]
        if kind != 'mkdir':
            before = location(src, name)
            check(before.st_dev == authorized['dev'], "differentVolume")
            check(matches(before, p['expected']), "changed")
            if p['expected'].get('emptyOnly'):
                with opened(src, [name]) as empty:
                    check(not os.listdir(empty), "changed")

        if kind == 'trash':
            saved = stamp(before)
            for field in ('emptyOnly', 'tree'):
                if p['expected'].get(field):
                    saved[field] = p['expected'][field]
            metadata = dict(format=1, token=ticket, path=original, parent=p['fromFolder'],
                            stamp=saved, time=int(time.time()))
            dst = stack.enter_context(bin_slot(ticket, metadata))
            final = name
            path = None
        else:
            target = validate(path)
            dst = directory(target[:-1], p['toFolder'])
            final = target[-1]
            if kind in ('move', 'copy') and stat.S_ISDIR(before.st_mode):
                check(target[:-1][:len(parts)] != parts, "descendant")
            if kind == 'copy':
                final = unique_copy(dst, final)
                path = '/'.join(target[:-1] + [final])
                validate(path)
        check(missing(dst, final), "collision")
        if kind in ('copy', 'mkdir'):
            tmp, copy = stack.enter_context(temporary(dst))
            if kind == 'copy':
                yield from copy.build(src, name, tmp, [name], before)
            else:
                name = final
                os.mkdir(name, 0o755, dir_fd=tmp)
                copy.note([name], location(tmp, name))
            publish = tmp
        else:
            publish = src
        ready = location(publish, name)
        result = dict(token=ticket, destination=path, stamp=stamp(ready))
        if stat.S_ISDIR(ready.st_mode):
            if kind == 'copy':
                result['stamp']['tree'] = tree_stamp(publish, name)
            elif kind == 'mkdir' or (p.get('expected') or {}).get('emptyOnly'):
                result['stamp']['emptyOnly'] = True
            elif p['expected'].get('tree'):
                result['stamp']['tree'] = p['expected']['tree']
        yield ("prepared", result)

        verify_root()
        if kind == 'restore':
            check_bin_slot(ticket, src)
            check(record(src, ticket) == entry, "changed")
        elif kind != 'mkdir':
            verify_folder(parts[:-1], p['fromFolder'])
        if kind == 'trash':
            check_bin_slot(ticket, dst)
            check(json.loads(read_small(dst, INFO)) == metadata, "invalidBin")
        else:
            verify_folder(target[:-1], p['toFolder'])
        if kind != 'mkdir':
            check(identity(location(src, name)) == identity(before), "changed")
            if p['expected'].get('emptyOnly'):
                with opened(src, [name]) as empty:
                    check(not os.listdir(empty), "changed")
        if kind not in ('copy', 'mkdir') and p['expected'].get('tree'):
            check(tree_stamp(src, name) == p['expected']['tree'], "changed")
        check(identity(location(publish, name)) == identity(ready), "changed")
        exclusive(publish, name, dst, final)
        if kind in ('copy', 'mkdir'):
            copy.created.clear()
        try:
            check(matches(location(dst, final), result['stamp']), "uncertain")
            sync_folder(dst)
            sync_folder(publish)
        except OSError:
            raise Refused("uncertain")
        return result


def inspect(p, witness):
    """Reconcile a lost commit reply, never repeat a change."""
    verify_root()
    kind = p['action']
    check(witness['token'] == token(p['token']))
    if kind == 'trash':
        with trash() as directory:
            with opened(directory, [p['token']]) as slot:
                entry = record(slot, p['token'])
                check(entry['path'] == p['source'], "uncertain")
                check(matches(location(slot, validate(entry['path'])[-1]), witness['stamp']), "uncertain")
    else:
        target = validate(witness['destination'])
        verify_folder(target[:-1], p['toFolder'])
        with opened(root, target[:-1]) as destination:
            check(matches(location(destination, target[-1]), witness['stamp']), "uncertain")
    if kind in ('move', 'trash'):
        parts = validate(p['source'])
        verify_folder(parts[:-1], p['fromFolder'])
        with opened(root, parts[:-1]) as source:
            check(missing(source, parts[-1]), "uncertain")
    return witness


def error_code(error):
    if isinstance(error, Refused):
        return str(error)
    if not isinstance(error, OSError):
        return "invalid"
    return {errno.EEXIST: "collision", errno.ENOTEMPTY: "collision",
            errno.ENOENT: "changed", errno.ENOTDIR: "changed", errno.ELOOP: "unsupported",
            errno.EXDEV: "differentVolume", errno.EACCES: "denied", errno.EPERM: "denied",
            errno.EROFS: "denied", errno.EDQUOT: "full", errno.ENOSPC: "full",
            errno.ENAMETOOLONG: "invalid"}.get(error.errno, "io")


def run():
    task = None
    listing = None
    stage = None
    ticket = None
    try:
        while True:
            q = receive()
            if q is None:
                break
            seq = q["id"]
            try:
                op = q["op"]
                if op == "begin":
                    check(task is None)
                    ticket = token(q["plan"]["token"])
                    task = operation(q["plan"])
                    stage, value = next(task)
                elif op == "advance":
                    check(stage == "progress" and ticket == q['token'])
                    stage, value = next(task)
                elif op == "commit":
                    check(stage == "prepared" and ticket == q['token'])
                    try:
                        next(task)
                        raise Refused("uncertain")
                    except StopIteration as result:
                        task = None
                        stage, value = "committed", result.value
                elif op == "abort":
                    check(task is not None and ticket == q['token'])
                    task.close()
                    task = None
                    stage, value = "aborted", None
                elif op == "inspect":
                    check(task is None)
                    stage, value = "confirmed", inspect(q["plan"], q["witness"])
                elif op == "trashList":
                    check(task is None)
                    verify_root()
                    if listing is None:
                        listing = trash_pages()
                    value = next(listing, None)
                    stage = "more" if value else "complete"
                    if not value:
                        listing = None
                else:
                    raise Refused("invalid")
                reply(seq, stage, value)
            except (Refused, OSError, ValueError, TypeError, KeyError, OverflowError) as error:
                if task is not None:
                    task.close()
                    task = None
                reply(seq, error_code(error))
    finally:
        if task is not None:
            task.close()
        if listing is not None:
            listing.close()


if __name__ == "__main__":
    first = receive()
    check(sys.version_info >= (3, 8))
    path = first['root']
    check(path.startswith('/'))
    root_parts = validate(path[1:], root=True)
    authorized = first['authorized']
    slash = os.open('/', DIR)
    try:
        with opened(slash, root_parts) as root:
            if key(os.fstat(root)) != authorized:
                reply(0, "rootChanged")
            else:
                reply(0, "ready")
                run()
    finally:
        os.close(slash)
