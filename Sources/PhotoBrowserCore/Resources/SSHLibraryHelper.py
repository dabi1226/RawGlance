"""RawGlance read-only library helper. Runs on stdin/stdout for one SSH session."""
import concurrent.futures
import json
import os
import stat
import struct
import sys
import threading

MAX = 32 * 1024 * 1024
INDEX_LIMIT = 128 * 1024
FLAGS = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC
stream = sys.stdin.buffer
output = sys.stdout.buffer
writer = threading.Lock()


class Changed(Exception):
    pass


def require(condition):
    if not condition:
        raise ValueError("unsupported input")


def request():
    field = stream.read(4)
    if not field:
        return None
    size = struct.unpack(">I", field)[0]
    require(0 < size <= 32768)
    return json.loads(stream.read(size))


def reply(key, status, data=b"", **fields):
    header = json.dumps(dict(fields, id=key, status=status), separators=(",", ":")).encode()
    with writer:
        output.write(struct.pack(">I", len(header)))
        output.write(header)
        output.write(struct.pack(">I", len(data)))
        output.write(data)
        output.flush()


def open_below(base, path, directory=False):
    # Walk from a pinned directory. Never follow either intermediate or final links.
    parts = path.split("/")
    require(0 < len(parts) <= 256 and all(p not in ("", ".", "..") for p in parts))
    current = os.dup(base)
    try:
        for part in parts[:-1]:
            child = os.open(part, FLAGS | os.O_DIRECTORY, dir_fd=current)
            os.close(current)
            current = child
        return os.open(parts[-1], FLAGS | (os.O_DIRECTORY if directory else 0), dir_fd=current)
    finally:
        os.close(current)


def extract_raw(fd, size, edge):
    # Return the single rendered JPEG and compact original TIFF records. The
    # Mac interprets orientation, dimensions and metadata with its normal reader.
    if hasattr(os, "posix_fadvise"):
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
    used = 0

    def read(offset, length):
        nonlocal used
        used += length
        require(0 <= offset and 0 < length <= MAX and offset + length <= size and used <= MAX + 1024*1024)
        chunk = os.pread(fd, length, offset)
        require(len(chunk) == length)
        return chunk

    head = read(0, min(size, 512 * 1024))
    require(len(head) >= 8 and head[:2] in (b"II", b"MM"))
    endian = "<" if head[:2] == b"II" else ">"
    magic, root = struct.unpack_from(endian + "HI", head, 2)
    require(magic == 42)
    tail = b""
    index = {0: head[:8]}
    index_size = 8

    def get(off, n):
        nonlocal tail
        require(off >= 8 and 0 < n <= MAX and off + n <= size)
        if off + n <= len(head):
            return head[off:off+n]
        if not tail and n <= 16 and size - off <= 4096:
            tail = read(off, size - off)
        if tail and off >= size - len(tail):
            start = off - (size - len(tail))
            return tail[start:start+n]
        if off < len(head):
            return head[off:] + read(len(head), off+n-len(head))
        return read(off, n)

    def save(off, length):
        nonlocal index_size
        if off not in index or len(index[off]) < length:
            index_size += length
            require(len(index) < 256 and index_size <= INDEX_LIMIT)
            index[off] = get(off, length)
        return index[off][:length]

    def directory(off):
        count = struct.unpack(endian + "H", get(off, 2))[0]
        require(1 <= count <= 256)
        body = save(off, 6 + count * 12)
        tags = {}
        for k, kind, length, raw in struct.iter_unpack(endian + "HHI4s", body[2:-4]):
            if not 1 <= length <= 64:
                continue
            if kind == 2 and k in (272, 42036, 36867):
                if length > 4:
                    save(struct.unpack(endian + "I", raw)[0], length)
                continue
            if kind not in (3, 4) or k not in (254,256,257,258,259,262,273,274,277,278,279,
                                               284,330,513,514,34665,40962,40963,0xC71A,0xC612):
                continue
            code = "H" if kind == 3 else "I"
            byte_count = (2 if kind == 3 else 4) * length
            value = raw[:byte_count] if byte_count <= 4 else save(struct.unpack(endian+"I", raw)[0], byte_count)
            tags[k] = struct.unpack(endian + code * length, value)
        return tags, struct.unpack(endian + "I", body[-4:])[0]

    first, nxt = directory(root)
    items = [first]
    for off in first.get(330, ())[:8]:
        if off:
            items.append(directory(off)[0])
    exif = first.get(34665, (0,))[0]
    if exif:
        items.append(directory(exif)[0])
    for _ in range(4):
        if not nxt:
            break
        item, nxt = directory(nxt)
        items.append(item)

    ranges = []
    for tags in items:
        # Leave a potentially preferred rendered JPEG XL preview to the Mac.
        # LinearRaw tiles (photometric 34892) are not display RGB previews.
        if tags.get(259) == (52546,) and tags.get(254) == (1,) and tags.get(262) == (2,):
            raise ValueError("rendered JXL")
        if 513 in tags and 514 in tags:
            ranges.append((tags[513][0], tags[514][0]))
        if tags.get(254) != (0,) and tags.get(259) in ((6,), (7,)):
            if len(tags.get(273, ())) == len(tags.get(279, ())) == 1:
                ranges.append((tags[273][0], tags[279][0]))
    choices = []
    for off, length in ranges:
        if length <= 2048 or off < 8 or off + length > size:
            continue
        probe = get(off, min(4096, length))
        if not probe.startswith(b"\xff\xd8\xff"):
            continue
        i = 2
        while i + 9 <= len(probe) and probe[i] == 255:
            i += 1
            while i < len(probe) and probe[i] == 255:
                i += 1
            if i + 8 > len(probe):
                break
            tag = probe[i]
            i += 1
            if tag == 1 or 208 <= tag <= 216:
                continue
            n = struct.unpack_from(">H", probe, i)[0]
            if tag in (192, 193, 194):
                h, w = struct.unpack_from(">HH", probe, i + 3)
                if min(w, h) >= 320 and w*h <= 160000000:
                    rank = (0, length, w*h) if max(h, w) >= edge else (1, -w*h, length)
                    choices.append((rank, off, length))
                break
            if n < 2 or tag in (195, 217, 218):
                break
            i += n
    require(choices)
    _, off, length = min(choices)
    if length >= 1024 * 1024 and off >= len(head) and hasattr(os, "posix_fadvise"):
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_NORMAL)
    frame = get(off, length)
    require(frame.endswith(b"\xff\xd9"))
    pieces = [[o, len(b)] for o, b in index.items()]
    return b"".join([*index.values(), frame]), dict(ranges=pieces, offset=off)


def identity(st):
    return (st.st_dev, st.st_ino, st.st_ctime_ns, st.st_size, st.st_mtime_ns)


# Directory pages, compressed previews and bounded reads share one SSH connection.
DIRECTORY_ROW = struct.Struct("<HBQqqQ")
PAGE_BYTES = 128 * 1024
BLOCK_BYTES = 2 * 1024 * 1024


def directory_reader(folder):
    """Use Linux birth time when available. ctime is NOT creation time."""
    statx = None
    if sys.platform.startswith("linux"):
        import ctypes
        statx = getattr(ctypes.CDLL(None, use_errno=True), "statx", None)
        if statx:
            statx.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_uint, ctypes.c_void_p)
            statx.restype = ctypes.c_int
            buf = ctypes.create_string_buffer(256)
    xattr_base = b"/proc/self/fd/%d/" % folder if statx and hasattr(os, "getxattr") else None

    def timestamp(offset):
        seconds, nano = struct.unpack_from("<qI", buf, offset)
        return seconds * 1000000000 + nano

    def row(name):
        if statx and statx(folder, name, 0x900, 0xfff, buf) == 0:
            mask = struct.unpack_from("<I", buf)[0]
            mode = struct.unpack_from("<H", buf, 28)[0]
            inode, size = struct.unpack_from("<QQ", buf, 32)
            modified = timestamp(112)
            birth = timestamp(80) if mask & 0x800 else modified
        else:
            value = os.stat(name, dir_fd=folder, follow_symlinks=False)
            mode, size, inode, modified = value.st_mode, value.st_size, value.st_ino, value.st_mtime_ns
            birth = int(value.st_birthtime * 1e9) if hasattr(value, "st_birthtime") else modified
        if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
            return None
        if xattr_base:
            try:
                attr = os.getxattr(xattr_base + name, "user.DOSATTRIB", follow_symlinks=False)
                # Samba DOSATTRIB v5 with a valid Windows creation timestamp.
                if len(attr) == 24 and attr[:8] == b"\0\0\5\0\5\0\0\0" and attr[8] & 16:
                    ns = (struct.unpack_from("<Q", attr, 16)[0] - 116444736000000000) * 100
                    if -(1 << 63) < ns < (1 << 63):
                        birth = ns
            except OSError:
                pass
        directory = stat.S_ISDIR(mode)
        return DIRECTORY_ROW.pack(len(name), directory, 0 if directory else size, modified, birth, inode) + name
    return row


STILL_SUFFIXES = frozenset(b"jpg jpeg jpe jfif png heic heif gif bmp tif tiff webp avif avifs "
                           b"dng cr2 cr3 nef arw raf rw2 orf pef srw srw2".split())


def list_folder(root, path, key, limit, sample, cancelled):
    require(type(limit) is int and 0 <= limit <= 32)
    # dup shares a directory offset. Always open a fresh description for ".".
    fd = open_below(root, path, directory=True) if path else os.open(".", FLAGS | os.O_DIRECTORY, dir_fd=root)
    try:
        before = os.fstat(fd)
        record = directory_reader(fd)
        page = bytearray()
        rows = 0
        count = 0
        with os.scandir(fd) as entries:
            for entry in entries:
                if cancelled.is_set():
                    raise InterruptedError()
                name = os.fsencode(entry.name)
                if name.startswith(b".") or not 0 < len(name) <= 1024:
                    continue
                if sample and (b"." not in name or name.rpartition(b".")[2].lower() not in STILL_SUFFIXES):
                    continue
                try:
                    decoded = name.decode("utf-8")
                    if not decoded.isprintable() and any(c < 32 or c == 127 for c in name):
                        continue
                except UnicodeDecodeError:
                    continue
                try:
                    item = record(name)
                except FileNotFoundError:
                    continue
                if not item or (sample and item[2]):
                    continue
                page.extend(item)
                count += 1
                rows += 1
                require(count <= 500000)
                if rows >= (96 if count == rows else 512) or len(page) >= PAGE_BYTES:
                    reply(key, "items", page)
                    page.clear()
                    rows = 0
                if limit and count >= limit:
                    break
        if page:
            reply(key, "items", page)
        # A replacement can leave the old descriptor usable. Resolve the
        # child again from the pinned root before publishing a full snapshot.
        if path:
            check = open_below(root, path, directory=True)
            try:
                after = os.fstat(check)
            finally:
                os.close(check)
        else:
            after = os.fstat(fd)
        if identity(before) != identity(after):
            raise Changed()
        reply(key, "complete", count=count, folder=dict(dev=before.st_dev, ino=before.st_ino))
    finally:
        os.close(fd)


def serve(root, query, cancelled):
    key = query["id"]
    try:
        name = query["path"]
        op = query["op"]
        require(isinstance(name, str) and len(name.encode()) <= 4096)
        require(not any(p.startswith(".") for p in name.split("/")))
        if op == "list":
            list_folder(root, name, key, query.get("limit", 0), query.get("sample") is True, cancelled)
            return
        require(op in ("preview", "read"))
        ext = name.rsplit(".", 1)[-1].lower()
        if op == "preview":
            require(type(query["edge"]) is int and 1 <= query["edge"] <= 8192)
            require(ext in ("jpg", "jpeg", "jpe", "jfif", "dng", "arw"))
        fd = open_below(root, name)
        extra = {}
        try:
            current = os.fstat(fd)
            size = current.st_size
            # Movie playback and original export use bounded reads at any file size.
            require(stat.S_ISREG(current.st_mode))
            require(op == "read" or 0 < size <= 8 * 1024**3)
            if (size != query["size"] or current.st_ino != query["inode"] or
                    abs(current.st_mtime_ns - query["ns"]) >= 1000):
                raise Changed()
            if op == "read":
                start, length = query["start"], query["length"]
                require(type(start) is int and type(length) is int and
                        ((size == start == length == 0) or
                         (0 <= start < size and 0 < length <= BLOCK_BYTES and start + length <= size)))
                data = os.pread(fd, length, start)
                require(len(data) == length)
                extra["offset"] = start
            elif ext in ("dng", "arw"):
                data, extra = extract_raw(fd, size, query["edge"])
            else:
                require(size <= MAX)
                data = os.pread(fd, size, 0)
                require(len(data) == size and data.startswith(b"\xff\xd8\xff"))
            if identity(os.fstat(fd)) != identity(current):
                raise Changed()
        finally:
            os.close(fd)
        # The descriptor can still point at a replaced file.
        check = open_below(root, name)
        try:
            if identity(os.fstat(check)) != identity(current):
                raise Changed()
        finally:
            os.close(check)
        reply(key, "ok", data, size=size, ns=current.st_mtime_ns, **extra)
    except Changed:
        reply(key, "changed")
    except OSError:
        reply(key, "unavailable")
    except (KeyError, ValueError, IndexError, struct.error, OverflowError):
        reply(key, "unsupported")


def main():
    initial = request()
    if sys.version_info < (3, 8):
        reply(0, "unsupported-runtime")
        return
    root_path = initial["root"]
    require(root_path.startswith("/") and len(root_path) > 1)
    base = os.open("/", FLAGS | os.O_DIRECTORY)
    try:
        root = open_below(base, root_path[1:], directory=True)
    except (OSError, ValueError):
        reply(0, "unavailable")
        return
    finally:
        os.close(base)
    reply(0, "ready")
    slots = threading.BoundedSemaphore(3)
    active = {}
    def finished(key):
        active.pop(key, None)
        slots.release()
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        while True:
            message = request()
            if message is None:
                break
            key = message["id"]
            if message.get("op") == "cancel":
                event = active.get(key)
                if event:
                    event.set()
                continue
            slots.acquire()
            event = threading.Event()
            active[key] = event
            pool.submit(serve, root, message, event).add_done_callback(lambda _, k=key: finished(k))
    os.close(root)


if __name__ == "__main__":
    main()
