"""Unit tests for the ATK / VXE NearLink mouse receiver reader (373B:1216, fake handles only)."""
import threading
import time
from types import SimpleNamespace

import pytest

from taskbar_battery_widget import atk

# exact frames from a VXE R1 NearLink (probe run, 2026-12-01)
BATTERY_REQ = bytes.fromhex("087D72020001070100") + bytes(55)
CHARGING_REQ = bytes.fromhex("0885720200010F0100") + bytes(55)
REAL_LEVEL_68 = bytes.fromhex("0872000500070144500F") + bytes(54)
REAL_CHARGING = bytes.fromhex("08720005000F01014D0F") + bytes(54)
REAL_NOT_CHARGING = bytes.fromhex("08720005000F0100500F") + bytes(54)


def info(pid=0x1216, page=0xFF05, usage=1, in_len=64, out_len=64, product="NK mouse NANO dongle",
         path="hid#vid_373b&pid_1216&mi_02&col03"):
    return SimpleNamespace(vid=0x373B, pid=pid, path=path, usage_page=page, usage=usage,
                           in_len=in_len, out_len=out_len, feat_len=0, product=product)


class Handle:
    def __init__(self, f):
        self.f = f

    def __enter__(self):
        return self

    def __exit__(self, *a):
        pass

    def drain(self):
        pass

    def write(self, data, timeout_ms=1000):
        data = bytes(data)
        self.f.sent.append(data)
        self.f.queue.extend(self.f.replies.get(data[6], []))
        return True

    def read(self, timeout_ms=0):
        return self.f.queue.pop(0) if self.f.queue else None


class Factory:
    def __init__(self, replies=None):
        self.replies, self.queue, self.sent, self.opened = dict(replies or {}), [], [], []

    def __call__(self, path, in_len=64, feature_only=False):
        self.opened.append(path)
        return Handle(self)


def run(infos, replies, cancel=None, deadline_s=5.0):
    f = Factory(replies)
    return atk.read(infos, time.monotonic() + deadline_s, cancel, handle_factory=f), f


def test_requests_match_the_captured_frames():
    assert atk.build_request(atk.CMD_BATTERY) == BATTERY_REQ
    assert atk.build_request(atk.CMD_CHARGING) == CHARGING_REQ
    assert atk.ALLOWED_REQUESTS == {BATTERY_REQ, CHARGING_REQ}


@pytest.mark.parametrize("cmd", [0, 1, 6, 8, 0x0E, 0x10, 0xFF])
def test_any_other_command_is_refused(cmd):
    with pytest.raises(ValueError):
        atk.build_request(cmd)


def test_send_refuses_unlisted_frames():
    with pytest.raises(ValueError):
        atk._send(Handle(Factory()), bytes(64), 100)


def test_real_reply_reads_level_and_charging():
    out, f = run([info()], {7: [REAL_LEVEL_68], 0x0F: [REAL_CHARGING]})
    assert len(out) == 1
    d = out[0]
    assert (d.id, d.kind, d.battery, d.charging, d.connected, d.link) == \
        ("atk:1216", "mouse", 68, True, True, "2.4ghz")
    assert d.name == "ATK NearLink mouse"           # the dongle's own name is not the mouse's
    assert f.sent == [BATTERY_REQ, CHARGING_REQ]


def test_not_charging():
    out, _ = run([info()], {7: [REAL_LEVEL_68], 0x0F: [REAL_NOT_CHARGING]})
    assert out[0].charging is False


def test_unrelated_reports_are_skipped():
    noise = bytes.fromhex("0873") + bytes(62)
    other_cmd = bytes.fromhex("08720005000901") + bytes(57)
    out, _ = run([info()], {7: [noise, other_cmd, REAL_LEVEL_68], 0x0F: [REAL_NOT_CHARGING]})
    assert out[0].battery == 68


def test_silence_means_switched_off():
    out, f = run([info()], {})
    assert len(out) == 1 and out[0].connected is False and out[0].battery is None
    assert f.sent == [BATTERY_REQ]


def test_failed_write_is_unknown_not_off():
    class NoWrite(Handle):
        def write(self, data, timeout_ms=1000):
            self.f.sent.append(bytes(data))
            return False
    f = Factory({7: [REAL_LEVEL_68]})
    out = atk.read([info()], time.monotonic() + 5, None,
                   handle_factory=lambda path, in_len=64: NoWrite(f))
    assert out == []


@pytest.mark.parametrize("reply", [
    bytes.fromhex("0872FF0500070100") + bytes(56),     # error status
    bytes.fromhex("0872000500070100") + bytes(56),     # level 0
    bytes.fromhex("0872000500070165") + bytes(56),     # 101
])
def test_mouse_not_answering_shows_disconnected(reply):
    out, f = run([info()], {7: [reply]})
    assert len(out) == 1 and out[0].connected is False and out[0].battery is None
    assert f.sent == [BATTERY_REQ]                    # no charging query without a level


@pytest.mark.parametrize("bad", [
    dict(page=0xFFB3), dict(page=0xFFB1), dict(usage=2), dict(out_len=65), dict(out_len=13),
    dict(in_len=13), dict(pid=0x1040),
])
def test_other_collections_and_receivers_are_never_opened(bad):
    out, f = run([info(**bad)], {7: [REAL_LEVEL_68]})
    assert out == [] and f.opened == [] and f.sent == []


def test_one_read_per_receiver():
    out, f = run([info(path="b"), info(path="a")], {7: [REAL_LEVEL_68, REAL_LEVEL_68],
                                                   0x0F: [REAL_CHARGING, REAL_CHARGING]})
    assert len(out) == 1 and f.opened == ["a"]


def test_cancel_stops_before_io():
    ev = threading.Event()
    ev.set()
    out, f = run([info()], {7: [REAL_LEVEL_68]}, cancel=ev)
    assert out == [] and f.sent == []


def test_a_failing_handle_never_raises():
    def boom(*a, **k):
        raise OSError("gone")
    assert atk.read([info()], time.monotonic() + 1, None, handle_factory=boom) == []


def test_product_name_is_kept_when_it_names_the_mouse():
    out, _ = run([info(product="VXE R1")], {7: [REAL_LEVEL_68], 0x0F: [REAL_NOT_CHARGING]})
    assert out[0].name == "VXE R1"
