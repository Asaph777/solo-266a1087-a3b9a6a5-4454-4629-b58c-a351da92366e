"""Append-only WAL for torque calibration curve pairs.

Record layout (all integers big-endian)::

    magic        4 bytes   b"TWAL"
    version      8 bytes   uint64, per-station monotonic
    ts_ns        8 bytes   uint64, commit timestamp (time.time_ns())
    payload_len  4 bytes   uint32
    payload      payload_len bytes (UTF-8 JSON)
    crc32        4 bytes   uint32 over version|ts_ns|payload_len|payload

A record is valid only when it is fully present on disk and its CRC
matches. Two kinds of on-disk damage are distinguished:

* **Corrupt record (mid-file)**: the header is intact (good magic,
  plausible length) and the whole declared record is present, but the
  CRC does not match — e.g. a payload byte was flipped. The record is
  skipped and the scan *continues* at the next declared record, so good
  records committed after the corrupt one are still recovered.
* **Torn tail**: a truncated header/body, a bad magic or an implausible
  length means the byte stream cannot be resynchronised; everything from
  that offset is counted as ``torn_tail_bytes`` and recovery stops there.

After a scan that found corrupt records, the caller quarantines a
byte-for-byte copy of the original WAL and rewrites the live WAL with
only the valid records (see :func:`rebuild_compacted`); a torn tail is
truncated in place as before.
"""
from __future__ import annotations

import os
import struct
import time
import zlib
from dataclasses import dataclass, field

MAGIC = b"TWAL"
HEADER = struct.Struct(">4sQQI")  # magic, version, ts_ns, payload_len
CRC = struct.Struct(">I")
MAX_PAYLOAD_BYTES = 16 * 1024 * 1024
COPY_CHUNK_BYTES = 1024 * 1024


@dataclass
class WalRecord:
    version: int
    ts_ns: int
    payload: bytes
    offset: int  # offset of the record header in the scanned file
    length: int  # total record length in bytes


@dataclass
class CorruptRecord:
    """A fully present record whose CRC check failed.

    ``offset`` is the record header's start byte inside the *original*
    WAL file (the copy kept under quarantine), so the damage can be
    located later even after the live WAL has been compacted.
    """

    version: int
    offset: int
    length: int
    reason: str


def encode_record(version: int, ts_ns: int, payload: bytes) -> bytes:
    header = HEADER.pack(MAGIC, version, ts_ns, len(payload))
    crc = zlib.crc32(header[4:] + payload) & 0xFFFFFFFF
    return header + payload + CRC.pack(crc)


def fsync_dir(dirpath: str) -> None:
    _fsync_dir(dirpath)


def _fsync_dir(dirpath: str) -> None:
    fd = os.open(dirpath or ".", os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def append_record(
    path: str,
    version: int,
    payload: bytes,
    *,
    chunk_bytes: int = 0,
    chunk_delay_s: float = 0.0,
) -> int:
    """Append one record and fsync it. Returns the record length in bytes.

    chunk_bytes/chunk_delay_s exist only to slow the write down for the
    kill-mid-write demo (fault injection); both are 0 in normal operation.
    """
    data = encode_record(version, time.time_ns(), payload)
    with open(path, "ab") as f:
        if chunk_bytes > 0 and len(data) > chunk_bytes:
            for i in range(0, len(data), chunk_bytes):
                f.write(data[i : i + chunk_bytes])
                f.flush()
                if chunk_delay_s:
                    time.sleep(chunk_delay_s)
        else:
            f.write(data)
        f.flush()
        os.fsync(f.fileno())
    _fsync_dir(os.path.dirname(path))
    return len(data)


def truncate(path: str, size: int) -> None:
    """Drop a torn tail: truncate the WAL to ``size`` bytes and fsync."""
    with open(path, "r+b") as f:
        f.truncate(size)
        f.flush()
        os.fsync(f.fileno())
    _fsync_dir(os.path.dirname(path))


def copy_durable(src: str, dst: str) -> int:
    """Copy ``src`` to ``dst`` byte-for-byte with fsync. Returns bytes."""
    total = 0
    with open(src, "rb") as fin, open(dst, "wb") as fout:
        while True:
            chunk = fin.read(COPY_CHUNK_BYTES)
            if not chunk:
                break
            fout.write(chunk)
            total += len(chunk)
        fout.flush()
        os.fsync(fout.fileno())
    _fsync_dir(os.path.dirname(dst))
    return total


def rebuild_compacted(path: str, records: list[WalRecord]) -> None:
    """Rewrite the WAL so it contains only valid records, atomically.

    Records are re-encoded from their parsed fields. Encoding is
    deterministic (fixed layout, original ``ts_ns`` preserved), so each
    rebuilt record is byte-identical to the record as it appeared in the
    original file. The replacement goes through a temp file + rename and
    is fsync'd together with its directory.
    """
    tmp = f"{path}.compact.tmp"
    with open(tmp, "wb") as f:
        for rec in records:
            f.write(encode_record(rec.version, rec.ts_ns, rec.payload))
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    _fsync_dir(os.path.dirname(path))


@dataclass
class ScanResult:
    records: list[WalRecord] = field(default_factory=list)
    corrupt_records: list[CorruptRecord] = field(default_factory=list)
    file_size: int = 0
    bytes_read: int = 0        # actual bytes read from disk, incl. damage
    valid_bytes: int = 0       # sum of valid record lengths (compacted size)
    scan_offset: int = 0       # offset reached while parsing full records
    torn_tail_bytes: int = 0   # unparseable bytes from scan_offset to EOF
    max_version: int = 0       # max version seen in valid AND corrupt headers


def scan(path: str) -> ScanResult:
    """Read [0, size_at_start) and collect every fully valid record.

    A fully present record with a bad CRC is reported in
    ``corrupt_records`` and scanning continues at the next declared
    record boundary. A record that cannot be parsed at all (truncated
    header/body, bad magic, implausible length) ends the scan; the
    remaining bytes are counted as a torn tail. ``bytes_read`` counts
    every byte actually read from disk, including unusable bytes.
    """
    result = ScanResult()
    size = os.path.getsize(path)
    result.file_size = size
    offset = 0
    with open(path, "rb") as f:
        while offset < size:
            header = f.read(min(HEADER.size, size - offset))
            result.bytes_read += len(header)
            if len(header) < HEADER.size:
                break  # truncated header: torn tail
            magic, version, ts_ns, payload_len = HEADER.unpack(header)
            if magic != MAGIC or payload_len > MAX_PAYLOAD_BYTES:
                break  # cannot trust the declared length: torn tail
            record_len = HEADER.size + payload_len + CRC.size
            body = f.read(min(payload_len + CRC.size, size - offset - HEADER.size))
            result.bytes_read += len(body)
            if len(body) < payload_len + CRC.size:
                break  # truncated payload/CRC: torn tail
            payload, crc_raw = body[:payload_len], body[payload_len:]
            (crc_expected,) = CRC.unpack(crc_raw)
            crc_actual = zlib.crc32(header[4:] + payload) & 0xFFFFFFFF
            if crc_actual != crc_expected:
                # Header and length are intact and the whole record is
                # present: skip it but keep scanning the records after it.
                result.corrupt_records.append(
                    CorruptRecord(
                        version=version,
                        offset=offset,
                        length=record_len,
                        reason="crc_mismatch",
                    )
                )
            else:
                result.records.append(
                    WalRecord(
                        version=version,
                        ts_ns=ts_ns,
                        payload=payload,
                        offset=offset,
                        length=record_len,
                    )
                )
            offset += record_len
    result.scan_offset = offset
    result.torn_tail_bytes = size - offset
    result.valid_bytes = sum(rec.length for rec in result.records)
    result.max_version = max(
        [rec.version for rec in result.records]
        + [cor.version for cor in result.corrupt_records],
        default=0,
    )
    return result
