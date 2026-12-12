"""Sheet list of an .xlsb workbook (BrtBundleSh), shared by the A-01 and A-02 prototypes (dev tool only).

One reader, so both reports call a sheet by the same name (architect review 12.12.2026, B-1 and O-2).
"""
import struct
import zlib

MAX_RECORD = 8 * 1024 * 1024
CHUNK = 16 * 1024


class Unreadable(Exception):
    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason     # malformed | limitExceeded


def part_chunks(b, e):
    """Inflate one ZIP entry piece by piece."""
    p = e["lho"]
    nlen, xlen = struct.unpack_from("<HH", b, p + 26)
    start = p + 30 + nlen + xlen
    data = memoryview(b)[start:start + e["csize"]]
    if e["method"] == 0:
        for i in range(0, len(data), CHUNK):
            yield bytes(data[i:i + CHUNK])
        return
    d, pos, tail = zlib.decompressobj(-15), 0, b""
    try:
        while not d.eof:
            if not tail:
                tail = bytes(data[pos:pos + CHUNK]); pos += CHUNK
            out = d.decompress(tail, CHUNK)
            tail = d.unconsumed_tail
            if out:
                yield out
            elif not tail and pos >= len(data):
                raise Unreadable("malformed")
    except zlib.error:
        raise Unreadable("malformed")


def _wide(data, pos):
    """XLWideString / XLNullableWideString: u32 count of characters + UTF-16LE."""
    if pos + 4 > len(data):
        raise Unreadable("malformed")
    (n,) = struct.unpack_from("<I", data, pos)
    pos += 4
    if n == 0xFFFFFFFF:                      # null RelID
        return None, pos
    if pos + 2 * n > len(data):
        raise Unreadable("malformed")
    return data[pos:pos + 2 * n].decode("utf-16-le", "replace"), pos + 2 * n


def _strings(data, at):
    rid, pos = _wide(data, at)
    name, end = _wide(data, pos)
    return rid, name, end


def _bundle_sheet(data):
    """hsState (4), iTabID (4), strRelID, strName. One public-corpus book (AppVersion 12.0) has 4 more
    bytes before iTabID (not described in [MS-XLSB]); that layout is accepted only if it fits exactly."""
    if len(data) < 8:
        raise Unreadable("malformed")
    at = 8
    try:
        rid, name, end = _strings(data, at)
    except Unreadable:
        end = None
    if end != len(data):
        try:
            other = _strings(data, 12)
        except Unreadable:
            other = (None, None, None)
        if other[2] == len(data):
            at, (rid, name, end) = 12, other
        elif end is None:
            raise Unreadable("malformed")
    (state,) = struct.unpack_from("<I", data, 0)
    (tab_id,) = struct.unpack_from("<I", data, at - 4)
    return dict(name=name or "", sheetId=str(tab_id), rid=rid,
                state={0: "visible", 1: "hidden", 2: "veryHidden"}.get(state))


def read_bundle_sheets(source):
    """BrtBundleSh records of workbook.bin, read from an iterator of byte chunks.

    [MS-XLSB] 2.1.4 Record: type is 1 or 2 bytes, size 1..4 bytes, low 7 bits of each byte are
    data, the high bit says another byte follows (ignored in the fourth size byte).
    [MS-XLSB] 2.3 Record Enumeration: BrtBeginBundleShs = 143, BrtEndBundleShs = 144, BrtBundleSh = 156.
    [MS-XLSB] 2.4.316 BrtBundleSh: hsState (ST_SheetState 2.5.143; 0 visible, 1 hidden, 2 very hidden -
    numeric values not re-checked), iTabID, strRelID (RelID 2.5.115), strName (XLWideString 2.5.169).
    A null strRelID with a very hidden state is a VBA module sheet, which has no part.
    """
    buf, sheets = b"", []

    def take(n):
        nonlocal buf
        while len(buf) < n:
            chunk = next(source, None)
            if chunk is None:
                raise Unreadable("malformed")
            buf += chunk
        out, buf = buf[:n], buf[n:]
        return out

    def varint(max_bytes):
        out = 0
        for i in range(max_bytes):
            b = take(1)[0]
            out |= (b & 0x7F) << (7 * i)
            if not b & 0x80:
                break
        return out

    while True:
        rtype = varint(2)
        size = varint(4)
        if size > MAX_RECORD:
            raise Unreadable("limitExceeded")
        data = take(size)
        if rtype == 144:                         # BrtEndBundleShs: nothing else is needed
            return sheets
        if rtype == 156:
            sheets.append(_bundle_sheet(data))
