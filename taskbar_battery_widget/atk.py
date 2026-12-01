"""Battery reader for ATK / VXE NearLink mice on the "NK mouse NANO dongle" (``373B:1216``).

Verified on a VXE R1 NearLink: level matched ATK's web configurator (68 %), charging flipped on
with the cable. The receiver is shared by several ATK-made mice, so the product string names it.

Protocol (ATK "BITMOUSE", vendor collection usage page ``0xFF05`` usage ``0x0001``, report id
``0x08``, 64-byte reports including the id):

* request  ``08 <sum> 72 02 <seq> 01 <cmd> 01 00 ..``: ``[1]`` = sum of bytes 2..63 (mod 256),
  ``[2]`` = 0x72 marker, ``[3]`` = parameter length, ``[4]`` = sequence, ``[5]`` = target
  (1 = the mouse behind the receiver), ``[6]`` = command, ``[7]`` = expected reply length;
* reply    ``08 72 <status> <seq> <target> <cmd> <len> <payload> ..``: status 0xFF = error.

The mouse answers even while it sleeps (tested 97 s past a 30 s sleep timer), and the receiver
goes silent when the mouse is switched off. So a request that was written but got no answer
means the mouse is off: it is shown as disconnected at once. A request that could not be
written (receiver busy or gone) is unknown and yields no device.

Only two fixed read requests can ever be sent: GET battery level (command 7, payload = %) and
GET charging state (command 15, payload 1 = charging). No setting is ever written.
Protocol facts from the MIT-licensed HeyOkay/HaloBattery (providers/atk_bitmouse.py), which
credits ATK's own configurator; this is an independent implementation.
"""
from __future__ import annotations

import logging
import threading
import time

from .models import Device
from .naming import sanitize_name

log = logging.getLogger(__name__)

ATK_VID = 0x373B
PIDS: dict[int, str] = {0x1216: "ATK NearLink mouse"}
VENDOR_IDS: tuple[int, ...] = (ATK_VID,)

USAGE_PAGE, USAGE = 0xFF05, 0x0001
REPORT_ID = 0x08
REPORT_LEN = 64
MARKER = 0x72
STATUS_ERROR = 0xFF
TARGET_MOUSE = 0x01
CMD_BATTERY, CMD_CHARGING = 0x07, 0x0F
DEVICE_BUDGET_S = 1.5
REPLY_WAIT_S = 0.7


def _raw_request(cmd: int) -> bytes:
    b = bytearray(REPORT_LEN)
    b[0], b[2], b[3], b[5], b[6], b[7] = REPORT_ID, MARKER, 0x02, TARGET_MOUSE, cmd, 0x01
    b[1] = sum(b[2:]) & 0xFF
    return bytes(b)


ALLOWED_REQUESTS = frozenset({_raw_request(CMD_BATTERY), _raw_request(CMD_CHARGING)})


def build_request(cmd: int) -> bytes:
    """The fixed output report for a whitelisted command; ValueError for anything else."""
    if cmd not in (CMD_BATTERY, CMD_CHARGING):
        raise ValueError("request is not allowed")
    return _raw_request(cmd)


def parse_reply(buf: bytes | None, cmd: int) -> int | None:
    """First payload byte when buf answers `cmd` successfully; -1 for an error status; else None."""
    if not buf or len(buf) < 8:
        return None
    b = bytes(buf)
    if b[0] != REPORT_ID or b[1] != MARKER or b[5] != cmd:
        return None
    if b[2] == STATUS_ERROR:
        return -1
    if b[6] < 1:
        return None
    return b[7]


def _send(h, req: bytes, timeout_ms: int) -> bool:
    if req not in ALLOWED_REQUESTS:
        raise ValueError("request is not allowed")
    return h.write(req, timeout_ms=timeout_ms)


NO_ANSWER = -2      # the request was written but nothing answered it (mouse switched off)


def _ask(h, cmd: int, deadline: float, cancel) -> int | None:
    """Payload byte, -1 (error status), NO_ANSWER, or None (not sent: cancelled, late, write failed)."""
    if cancel is not None and cancel.is_set() or time.monotonic() >= deadline:
        return None
    h.drain()
    remaining_ms = int((deadline - time.monotonic()) * 1000)
    if remaining_ms <= 0 or not _send(h, build_request(cmd), max(1, min(1000, remaining_ms))):
        return None
    end = min(deadline, time.monotonic() + REPLY_WAIT_S)
    while time.monotonic() < end:
        if cancel is not None and cancel.is_set():
            return None
        left = int((end - time.monotonic()) * 1000)
        v = parse_reply(h.read(timeout_ms=max(1, min(250, left))), cmd)
        if v is not None:
            return v
    if cancel is not None and cancel.is_set():
        return None
    return NO_ANSWER


def _collection_ok(i) -> bool:
    return (i.vid == ATK_VID and i.pid in PIDS and i.usage_page == USAGE_PAGE and i.usage == USAGE
            and i.in_len >= REPORT_LEN and i.out_len == REPORT_LEN)


def _read_one(info, deadline: float, cancel, handle_factory) -> Device | None:
    name = sanitize_name(getattr(info, "product", "") or "")
    if not name or "dongle" in name.lower():
        name = PIDS[info.pid]
    dev_id = f"atk:{info.pid:04x}"
    with handle_factory(info.path, in_len=info.in_len) as h:
        level = _ask(h, CMD_BATTERY, deadline, cancel)
        if level is None:
            return None                             # not asked: unknown
        if level < 0 or not 1 <= level <= 100:      # no answer / error / no level: mouse is off
            return Device(id=dev_id, name=name, kind="mouse", battery=None, connected=False,
                          link="2.4ghz", source="hid")
        charging = _ask(h, CMD_CHARGING, deadline, cancel) == 1
    return Device(id=dev_id, name=name, kind="mouse", battery=level, connected=True,
                  charging=charging, link="2.4ghz", source="hid")


def read(infos, deadline: float, cancel: threading.Event | None = None,
         handle_factory=None) -> list[Device]:
    """Read every supported ATK receiver in `infos`. Never raises."""
    try:
        if handle_factory is None:
            from .hid_win import HidHandle
            handle_factory = HidHandle
        out: list[Device] = []
        done: set[int] = set()
        for i in sorted((x for x in infos if _collection_ok(x)), key=lambda x: x.path):
            if cancel is not None and cancel.is_set() or time.monotonic() >= deadline:
                break
            if i.pid in done:
                continue
            try:
                dev = _read_one(i, min(deadline, time.monotonic() + DEVICE_BUDGET_S), cancel,
                                handle_factory)
            except Exception:
                log.debug("atk read failed for %04x", i.pid, exc_info=True)
                continue
            if dev is None:
                continue
            done.add(i.pid)
            out.append(dev)
        return out
    except Exception:
        log.debug("atk scan failed", exc_info=True)
        return []
