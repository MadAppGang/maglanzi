#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vibekey — monitor and operate the Ulanzi Vibe Key (AU05) from a terminal.

Highlights
----------
* Pure Python 3 standard library, **no third-party dependencies**, and no Ulanzi Studio files.
* Talks to macOS IOKit HID directly — **works after quitting or even uninstalling Studio**.
* **Built-in TEA decryption** reads the private reports on the vendor channel (Report ID 0x55).

Protocol cheat sheet (reverse engineered from kwdm.dylib)
---------------------------------------------------------
* Report = [0x55][63 bytes of ciphertext]
* Encryption = **TEA / ECB / 8-byte blocks / 32 rounds**, 16-byte key (see KEY)
* The plaintext is 64 bytes, but a HID report including the report ID is only 64 bytes
  ⇒ only the first 63 bytes are sent
  ⇒ decryption covers only **7 blocks (56 bytes)**; the last 7 bytes are fixed padding
* Frame header `cmd = frame[0] & 0x1F`
* Commands: 0x01 device message / 0x06 USB message / 0x0B notice / 0x1E dongle upgrade / 0x1F device upgrade …

Usage
-----
    python3 vibekey.py                # monitor (Ctrl-C to quit)
    python3 vibekey.py --learn        # learn mode: also print raw bytes
    python3 vibekey.py --list         # list device interfaces
    python3 vibekey.py -t 30          # run for 30 seconds only
    python3 vibekey.py --no-color

⚠️ The Vibe Key's keys are **sent by the device firmware as standard USB keyboard reports**,
   so while this program runs, key presses really are injected into the focused window.
   Keep this terminal in the foreground.
"""

from __future__ import annotations

import argparse
import atexit
import ctypes
import os
import re
import ctypes.util
import struct
import sys
import time
from datetime import datetime

# ==========================================================================
# 1. TEA decryption (reverse engineered from kwdm.dylib: _encode/_decode @0x27790/0x277f4)
# ==========================================================================

M32 = 0xFFFFFFFF
DELTA = 0x9E3779B9
KEY = bytes.fromhex("cabaa5ca6d8a2abcba9e5acaca8bb89b")
_K = list(struct.unpack("<4I", KEY))


def _dec_block(v0, v1, k=_K, rounds=32):
    s = (DELTA * rounds) & M32
    for _ in range(rounds):
        v1 = (v1 - (((((v0 << 4) & M32) + k[2]) ^ ((v0 + s) & M32) ^ (((v0 >> 5) + k[3]) & M32)))) & M32
        v0 = (v0 - (((((v1 << 4) & M32) + k[0]) ^ ((v1 + s) & M32) ^ (((v1 >> 5) + k[1]) & M32)))) & M32
        s = (s - DELTA) & M32
    return v0, v1


def tea_decrypt(data: bytes) -> bytes:
    """ECB-decrypt the whole buffer; only floor(len/8) full blocks are processed, the tail is kept as is."""
    b = bytearray(data)
    for i in range(len(b) >> 3):
        struct.pack_into("<2I", b, i * 8, *_dec_block(*struct.unpack_from("<2I", b, i * 8)))
    return bytes(b)


def _enc_block(v0, v1, k=_K, rounds=32):
    s = 0
    for _ in range(rounds):
        s = (s + DELTA) & M32
        v0 = (v0 + (((((v1 << 4) & M32) + k[0]) ^ ((v1 + s) & M32) ^ (((v1 >> 5) + k[1]) & M32)))) & M32
        v1 = (v1 + (((((v0 << 4) & M32) + k[2]) ^ ((v0 + s) & M32) ^ (((v0 >> 5) + k[3]) & M32)))) & M32
    return v0, v1


def tea_encrypt(data: bytes) -> bytes:
    b = bytearray(data)
    for i in range(len(b) >> 3):
        struct.pack_into("<2I", b, i * 8, *_enc_block(*struct.unpack_from("<2I", b, i * 8)))
    return bytes(b)


# Self-test: the ciphertext of an all-zero block must equal the "mysterious fixed tail"
assert tea_decrypt(bytes.fromhex("3890c499a360aaad")) == bytes(8), "TEA self-test failed"

# ==========================================================================
# 2. Protocol tables
# ==========================================================================

CMD_NAMES = {
    0x01: "device message", 0x06: "USB message", 0x0B: "notice", 0x0C: "BLE short audio",
    0x0D: "BLE long audio", 0x0E: "USB audio", 0x15: "upload image",
    0x1E: "dongle upgrade", 0x1F: "device upgrade",
}

# Notice (cmd 0x0B) subtypes
NOTICE_NAMES = {
    0x0B: "notice B", 0x0D: "notice D", 0x7B: "heartbeat",
}

# Full command table: (low 4 bits of frame[1] = grp, frame[2] = opcode) -> name
# Reverse engineered from every +[MessageHelper ...] constructor in kwdm.dylib, ~85 in total
OP_TABLE = {
    (0x02, 0x03): "dongle version",     (0x02, 0x05): "dongle auth",
    (0x02, 0x0B): "dongle flashId",     (0x02, 0x81): "dongle SN",
    (0x03, 0x0A): "device online state", (0x08, 0x02): "charging state",
    (0x01, 0x02): "battery",            (0x01, 0x0A): "device UUID",
    (0x01, 0x0B): "device SN",          (0x01, 0x0C): "device reboot",
    (0x01, 0x0D): "standby state",      (0x01, 0x2A): "mic switch",
    (0x01, 0x2C): "standby time",       (0x01, 0x34): "knob switch",
    (0x01, 0x41): "hardware version",   (0x01, 0x42): "sleep time",
    (0x01, 0x43): "DialMini lighting",  (0x01, 0x90): "mic noise reduction level",
    (0x01, 0xFA): "MAC address",
    (0x04, 0x04): "firmware version",   (0x04, 0x0B): "device flashId",
    (0x06, 0x0D): "report rate",        (0x06, 0x10): "key function",
    (0x06, 0x11): "LED effect",         (0x06, 0x12): "DPI",
    (0x06, 0x13): "all DPI",            (0x06, 0x20): "brightness",
    (0x06, 0x21): "AI button function", (0x06, 0x22): "screen-off time",
    (0x06, 0x24): "mic UI blink",       (0x06, 0x26): "dongle reboot",
    (0x06, 0x31): "all key functions",  (0x06, 0x37): "mic support",
    (0x06, 0x38): "key function support", (0x06, 0x39): "LED effect support",
    (0x06, 0x40): "motor strength",     (0x06, 0x42): "knob level",
    (0x06, 0x50): "key shortcut function", (0x06, 0x51): "audio key system mode",
    (0x06, 0x65): "LCD GIF",
    (0x07, 0x09): "cursor DPI",         (0x07, 0x1B): "spotlight",
    (0x07, 0x30): "cursor function support", (0x07, 0x31): "cursor function state",
    (0x07, 0x32): "countdown",          (0x07, 0x33): "long-press function/motor",
    (0x0B, 0x88): "indicator light parameters", (0x0B, 0x89): "Hooks mode",
}

# ==========================================================================
# 3. HID report dictionaries
# ==========================================================================

KEYS = {
    0x00: "(none)", 0x01: "0x01 (invalid/unset)",
    0x04: "A", 0x05: "B", 0x06: "C", 0x07: "D", 0x08: "E", 0x09: "F", 0x0A: "G",
    0x0B: "H", 0x0C: "I", 0x0D: "J", 0x0E: "K", 0x0F: "L", 0x10: "M", 0x11: "N",
    0x12: "O", 0x13: "P", 0x14: "Q", 0x15: "R", 0x16: "S", 0x17: "T", 0x18: "U",
    0x19: "V", 0x1A: "W", 0x1B: "X", 0x1C: "Y", 0x1D: "Z",
    0x1E: "Digit1", 0x1F: "Digit2", 0x20: "Digit3", 0x21: "Digit4", 0x22: "Digit5",
    0x23: "Digit6", 0x24: "Digit7", 0x25: "Digit8", 0x26: "Digit9", 0x27: "Digit0",
    0x28: "Enter", 0x29: "Esc", 0x2A: "Backspace", 0x2B: "Tab", 0x2C: "Space",
    0x2D: "-", 0x2E: "=", 0x2F: "[", 0x30: "]", 0x31: "\\", 0x32: "#", 0x33: ";",
    0x34: "'", 0x35: "`", 0x36: ",", 0x37: ".", 0x38: "/", 0x39: "CapsLock",
    0x3A: "F1", 0x3B: "F2", 0x3C: "F3", 0x3D: "F4", 0x3E: "F5", 0x3F: "F6",
    0x40: "F7", 0x41: "F8", 0x42: "F9", 0x43: "F10", 0x44: "F11", 0x45: "F12",
    0x46: "PrintScreen", 0x47: "ScrollLock", 0x48: "Pause",
    0x49: "Insert", 0x4A: "Home", 0x4B: "PageUp", 0x4C: "Delete", 0x4D: "End",
    0x4E: "PageDown", 0x4F: "→RightArrow", 0x50: "←LeftArrow", 0x51: "↓DownArrow",
    0x52: "↑UpArrow", 0x53: "NumLock", 0x54: "Keypad/", 0x55: "Keypad*",
    0x56: "Keypad-", 0x57: "Keypad+", 0x58: "KeypadEnter",
    0x59: "Keypad1", 0x5A: "Keypad2", 0x5B: "Keypad3", 0x5C: "Keypad4",
    0x5D: "Keypad5", 0x5E: "Keypad6", 0x5F: "Keypad7", 0x60: "Keypad8",
    0x61: "Keypad9", 0x62: "Keypad0", 0x63: "Keypad.",
    0x65: "Application",
    0x68: "F13", 0x69: "F14", 0x6A: "F15", 0x6B: "F16", 0x6C: "F17",
    0x6D: "F18", 0x6E: "F19", 0x6F: "F20", 0x70: "F21", 0x71: "F22",
    0x72: "F23", 0x73: "F24",
    0xE0: "LeftCtrl", 0xE1: "LeftShift", 0xE2: "LeftAlt", 0xE3: "LeftCmd",
    0xE4: "RightCtrl", 0xE5: "RightShift", 0xE6: "RightAlt", 0xE7: "RightCmd",
}
MODS = [(0x01, "Ctrl"), (0x02, "Shift"), (0x04, "Alt"), (0x08, "Cmd"),
        (0x10, "RCtrl"), (0x20, "RShift"), (0x40, "RAlt"), (0x80, "RCmd")]
CONSUMER = {
    0x0E9: "Volume+", 0x0EA: "Volume-", 0x0E2: "Mute", 0x0B5: "Next track",
    0x0B6: "Previous track", 0x0CD: "Play/Pause", 0x0B3: "Fast forward", 0x0B4: "Rewind",
    0x0B7: "Stop", 0x0E8: "Music player", 0x06F: "Brightness+", 0x070: "Brightness-",
    0x194: "Dictation", 0x19A: "Switch app", 0x221: "Search", 0x222: "Home",
    0x223: "Back", 0x224: "Forward", 0x226: "Refresh", 0x279: "Bookmarks",
    0x1AE: "Voice assistant", 0x0CF: "Voice command",
}

# --------------------------------------------------------------------------
# Vibe Key (AU05 / firmware 4.4.2) control mapping, verified on the device
#   Verified in order: knob press → key 1 → key 2 → key 3 → twist right ×3 → twist left ×3 → long knob press
# --------------------------------------------------------------------------
VIBE_CONTROLS = {
    0x46: ("Knob press",       "PrintScreen"),
    0x01: ("Key 1 (top)",      "ErrorRollOver — invalid code"),
    0x28: ("Key 2 (middle)",   "Enter"),
    0x29: ("Key 3 (bottom)",   "Esc"),
    0x4F: ("Knob → right",     "RightArrow"),
    0x2A: ("Knob ← left",      "Backspace"),
}
# A twist is an instant pulse, a key is a human press; tell them apart by duration
INSTANT_MS = 25

# ==========================================================================
# 4. IOKit bindings
# ==========================================================================

VIBE_VID, VIBE_PID = 0xFFF1, 0x00DD
VENDOR_USAGE_PAGE = 0xFFFC

cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation") or
                 "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
iok = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")

kCFAllocatorDefault = ctypes.c_void_p.in_dll(cf, "kCFAllocatorDefault")
kCFNumberIntType = 9
kCFStringEncodingUTF8 = 0x08000100
kCFRunLoopDefaultMode = ctypes.c_void_p.in_dll(cf, "kCFRunLoopDefaultMode")

cf.CFStringCreateWithCString.restype = ctypes.c_void_p
cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
cf.CFNumberCreate.restype = ctypes.c_void_p
cf.CFNumberCreate.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
cf.CFDictionaryCreate.restype = ctypes.c_void_p
cf.CFDictionaryCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                                  ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]
cf.CFStringGetCString.restype = ctypes.c_bool
cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
cf.CFNumberGetValue.restype = ctypes.c_bool
cf.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
cf.CFRunLoopGetCurrent.restype = ctypes.c_void_p
cf.CFRunLoopRunInMode.restype = ctypes.c_int
cf.CFRunLoopRunInMode.argtypes = [ctypes.c_void_p, ctypes.c_double, ctypes.c_bool]

iok.IOHIDManagerCreate.restype = ctypes.c_void_p
iok.IOHIDManagerCreate.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDManagerSetDeviceMatching.restype = None
iok.IOHIDManagerSetDeviceMatching.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
iok.IOHIDManagerRegisterDeviceMatchingCallback.restype = None
iok.IOHIDManagerRegisterDeviceMatchingCallback.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
iok.IOHIDManagerRegisterInputReportCallback.restype = None
iok.IOHIDManagerRegisterInputReportCallback.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
iok.IOHIDManagerScheduleWithRunLoop.restype = None
iok.IOHIDManagerScheduleWithRunLoop.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
iok.IOHIDManagerOpen.restype = ctypes.c_int
iok.IOHIDManagerOpen.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDManagerClose.restype = ctypes.c_int
iok.IOHIDManagerClose.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDDeviceGetProperty.restype = ctypes.c_void_p
iok.IOHIDDeviceGetProperty.argtypes = [ctypes.c_void_p, ctypes.c_void_p]

# --- Bindings for opening devices one by one (sturdier than IOHIDManagerOpen: one busy interface does not affect the others) ---
iok.IOServiceMatching.restype = ctypes.c_void_p
iok.IOServiceMatching.argtypes = [ctypes.c_char_p]
iok.IOServiceGetMatchingServices.restype = ctypes.c_int
iok.IOServiceGetMatchingServices.argtypes = [ctypes.c_uint32, ctypes.c_void_p,
                                             ctypes.POINTER(ctypes.c_uint32)]
iok.IOIteratorNext.restype = ctypes.c_uint32
iok.IOIteratorNext.argtypes = [ctypes.c_uint32]
iok.IOObjectRelease.restype = ctypes.c_int
iok.IOObjectRelease.argtypes = [ctypes.c_uint32]
iok.IOHIDDeviceCreate.restype = ctypes.c_void_p
iok.IOHIDDeviceCreate.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDDeviceOpen.restype = ctypes.c_int
iok.IOHIDDeviceOpen.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDDeviceClose.restype = ctypes.c_int
iok.IOHIDDeviceClose.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
iok.IOHIDDeviceRegisterInputReportCallback.restype = None
iok.IOHIDDeviceRegisterInputReportCallback.argtypes = [
    ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint8), ctypes.c_long,
    ctypes.c_void_p, ctypes.c_void_p]
iok.IOHIDDeviceScheduleWithRunLoop.restype = None
iok.IOHIDDeviceScheduleWithRunLoop.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
cf.CFDictionarySetValue.restype = None
cf.CFDictionarySetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]

iok.IOHIDDeviceSetReport.restype = ctypes.c_int
iok.IOHIDDeviceSetReport.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32,
                                     ctypes.POINTER(ctypes.c_uint8), ctypes.c_long]

cf.CFDataGetLength.restype = ctypes.c_long
cf.CFDataGetLength.argtypes = [ctypes.c_void_p]
cf.CFDataGetBytePtr.restype = ctypes.POINTER(ctypes.c_uint8)
cf.CFDataGetBytePtr.argtypes = [ctypes.c_void_p]

kIOHIDReportTypeOutput = 1
kIOMainPortDefault = 0
MAX_REPORT = 1024
VIBE_REPORT_ID = 0x55

ReportCB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p,
                            ctypes.c_uint32, ctypes.c_uint32,
                            ctypes.POINTER(ctypes.c_uint8), ctypes.c_long)
DeviceCB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_int,
                            ctypes.c_void_p, ctypes.c_void_p)

_cache: dict[str, ctypes.c_void_p] = {}


def cfstr(s):
    if s not in _cache:
        _cache[s] = cf.CFStringCreateWithCString(
            kCFAllocatorDefault, s.encode(), kCFStringEncodingUTF8)
    return _cache[s]


def cfnum(v):
    b = ctypes.c_int(v)
    return cf.CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, ctypes.byref(b))


def prop_str(dev, key):
    v = iok.IOHIDDeviceGetProperty(dev, cfstr(key))
    if not v:
        return None
    buf = ctypes.create_string_buffer(512)
    return buf.value.decode("utf-8", "replace") if cf.CFStringGetCString(v, buf, 512, kCFStringEncodingUTF8) else None


def prop_int(dev, key):
    v = iok.IOHIDDeviceGetProperty(dev, cfstr(key))
    if not v:
        return None
    o = ctypes.c_int(0)
    return o.value if cf.CFNumberGetValue(v, kCFNumberIntType, ctypes.byref(o)) else None


# ==========================================================================
# 5. Colours
# ==========================================================================

class C:
    on = sys.stdout.isatty()
    @staticmethod
    def w(c, s): return f"\033[{c}m{s}\033[0m" if C.on else s


def dim(s):     return C.w("2", s)
def bold(s):    return C.w("1", s)
def green(s):   return C.w("32", s)
def yellow(s):  return C.w("33", s)
def cyan(s):    return C.w("36", s)
def red(s):     return C.w("31", s)
def magenta(s): return C.w("35", s)
def blue(s):    return C.w("34", s)


def now() -> str:
    return datetime.now().strftime("%H:%M:%S.%f")[:-3]


# ==========================================================================
# 6. Main monitor
# ==========================================================================

class Monitor:
    def __init__(self, raw=False, learn=False):
        self.raw, self.learn = raw, learn
        self.quiet = False
        self.keycfg = []
        self.hide = False
        self.devs: dict[int, dict] = {}
        self.held: dict[tuple, float] = {}
        self.stats: dict[str, int] = {}
        self.t0 = time.time()
        self.heartbeats = 0
        # Device online state: None=unknown  True=online  False=offline
        # Tells "the tool or protocol is broken" apart from "the Vibe Key itself is powered off".
        self.device_online = None
        self.device_replied = False

    # ---------------- Devices ----------------

    def on_device(self, ctx, result, sender, device):
        if prop_int(device, "VendorID") != VIBE_VID or prop_int(device, "ProductID") != VIBE_PID:
            return
        info = {
            "product": prop_str(device, "Product") or "?",
            "up": prop_int(device, "PrimaryUsagePage") or 0,
            "u": prop_int(device, "PrimaryUsage") or 0,
            "serial": prop_str(device, "SerialNumber") or "?",
        }
        self.devs[sender] = info
        kind = "vendor channel" if info["up"] == VENDOR_USAGE_PAGE else "keyboard/media"
        usg = "usagePage=0x%04X usage=0x%04X" % (info["up"], info["u"])
        print(f"{dim(now())} {green('● connected')}  {bold(info['product'])}  "
              f"{cyan(kind)}  {dim(usg)}")
        print(f"{'':>12}  {dim('serial ' + info['serial'])}")

    # ---------------- Reports ----------------

    def on_report(self, ctx, result, sender, rtype, rid, report, length):
        if self.quiet:
            return
        data = bytes(report[:length])
        if data and data[0] == rid and len(data) in (9, 64):
            data = data[1:]
        if rid == 0x03:
            self._keyboard(data)
        elif rid == 0x01:
            self._consumer(data)
        elif rid == 0x02:
            self._mouse(data)
        else:
            self._vendor(rid, data)

    def _line(self, tag, tagcol, body):
        print(f"{dim(now())} {tagcol(f'{tag:<6}')} {body}", flush=True)

    def _bump(self, k):
        self.stats[k] = self.stats.get(k, 0) + 1

    # ---------------- Keyboard ----------------

    def _keyboard(self, p):
        """Keyboard report [modifier bits, reserved, key code ×6].

        Measured: a knob twist is an instant pulse (about 5 ms), while a real key
        is a human press (60–250 ms). This tells the two kinds of control apart.
        """
        if len(p) < 8:
            return
        mods = [n for bit, n in MODS if p[0] & bit]
        codes = [c for c in p[2:8] if c]
        pref = ("+".join(mods) + "+") if mods else ""
        t_now = time.time()

        for c in codes:                                    # new press
            if (0x03, c) not in self.held:
                self.held[(0x03, c)] = t_now

        for (fam, c), t in list(self.held.items()):        # release
            if fam == 0x03 and c not in codes:
                del self.held[(fam, c)]
                ms = (t_now - t) * 1000
                ent = VIBE_CONTROLS.get(c)
                if ent:
                    label, raw = ent
                else:
                    label, raw = f"unknown 0x{c:02X}", KEYS.get(c, "?")
                if pref:
                    label = pref + label
                word, col, icon = (("knob", cyan, "⟳") if ms < INSTANT_MS
                                   else ("key", green, "⌨"))
                self._bump(f"{word} {label}")
                self._line(word, col,
                           f"{icon} {bold(label):<14} "
                           f"{dim(f'{raw:<24} {ms:5.0f} ms')}")

    # ---------------- Media / mouse ----------------

    def _consumer(self, p):
        if len(p) < 2:
            return
        code = p[0] | (p[1] << 8)
        if code == 0:
            for (fam, c), t in list(self.held.items()):
                if fam == 0x01:
                    del self.held[(fam, c)]
                    self._line("up", dim, f"{CONSUMER.get(c, f'usage 0x{c:03X}'):<24} "
                                            f"{dim(f'held {(time.time()-t)*1000:.0f} ms')}")
            return
        if (0x01, code) in self.held:
            return
        self.held[(0x01, code)] = time.time()
        name = CONSUMER.get(code, f"usage 0x{code:03X}")
        self._bump(f"media {name}")
        self._line("media", blue, f"{bold(name):<24} {dim(f'usage=0x{code:03X}')}")

    def _mouse(self, p):
        if len(p) < 4:
            return
        s = lambda v: v - 256 if v > 127 else v
        dx, dy, wh = s(p[1]), s(p[2]), s(p[3])
        if p[0] or dx or dy or wh:
            self._bump("mouse")
            self._line("mouse", blue, f"btn=0x{p[0]:02X}  dx={dx} dy={dy} wheel={wh}")

    # ---------------- Vendor channel ----------------

    def _vendor(self, rid, ct):
        if rid != 0x55:
            self._line("raw", magenta, f"rid=0x{rid:02X} len={len(ct)}  {ct.hex(' ')}")
            return

        pt = tea_decrypt(ct)
        cmd = pt[0] & 0x1F
        flags = pt[0] >> 5

        # Key configuration replies (op 0x50), used by --keys / --set-key
        if len(pt) > 8 and pt[2] == 0x50 and (pt[0] & 0x80):
            self.keycfg.append(bytes(pt))
        if self.hide:
            return

        # Record device-level replies, to tell a broken tool/protocol apart from a powered-off device.
        # cmd=0x01 is handled by the Vibe Key itself (over the wireless link), cmd=0x06 by the dongle.
        # The keepalive (op 0x89) does not count — the dongle answers it, even when the device is off.
        _reply = bool(pt[0] & 0x80) or (len(pt) > 3 and bool(pt[3] & 0x10))
        if _reply and cmd in (0x01, 0x06) and len(pt) > 3 and pt[2] != 0x89:
            if cmd == 0x01:
                self.device_replied = True
            if (pt[1] & 0x0F) == 0x03 and pt[2] == 0x0A:      # device online state
                self.device_online = bool(pt[4] & 0x01)

        # Replies to the keepalive query (read Hooks mode) are noise and are hidden by default
        if (not self.learn and cmd in (0x01, 0x06) and len(pt) > 3
                and pt[2] == 0x89 and (pt[3] & 0x0F) == 0x01):
            self.stats["(keepalive round trips)"] = self.stats.get("(keepalive round trips)", 0) + 1
            return

        desc = self._describe(cmd, pt)

        if cmd == 0x0B:
            self.heartbeats += 1
            if not self.learn and self.heartbeats % 10 != 1:
                return                       # heartbeats are noisy: show only 1 in 10
        self._bump(f"vendor {desc}")

        line = (f"{magenta('vendor')} {bold(desc):<30} "
                f"{dim(f'cmd=0x{cmd:02X} flags={flags} len={len(ct)}')}")
        print(f"{dim(now())} {line}")
        if self.learn:
            print(f"{'':>13}  {dim('CT ' + ct.hex(' '))}")
            print(f"{'':>13}  {dim('PT ' + pt.hex(' '))}")

    @staticmethod
    def _describe(cmd, pt):
        """Translate a plaintext frame into readable text."""
        is_reply = bool(pt[0] & 0x80) or (len(pt) > 3 and bool(pt[3] & 0x10))
        mark = "← " if is_reply else "→ "
        name = CMD_NAMES.get(cmd, f"unknown cmd0x{cmd:02X}")

        if cmd == 0x0B:                                    # notice
            sub = pt[1]
            sn = NOTICE_NAMES.get(sub, f"subtype0x{sub:02X}")
            if sub == 0x7B:                                # heartbeat
                return f"{mark}{name}/{sn} ctr={int.from_bytes(pt[2:8], 'little')}"
            return f"{mark}{name}/{sn} [{pt[2:10].hex(' ')}]"

        if cmd in (0x01, 0x06):                            # configuration read/write
            b1 = pt[1]
            grp, sub = b1 & 0x0F, b1 >> 4
            op, acc = pt[2], pt[3] & 0x0F
            opname = OP_TABLE.get((grp, op), f"unknown command op0x{op:02X}")
            verb = {0x01: "read", 0x04: "write"}.get(acc, f"acc0x{pt[3]:02X}")
            data = pt[4:24]

            # friendly decoding of known replies
            if is_reply and op == 0x90:                    # mic noise reduction
                return (f"{mark}{verb} {opname}  low={data[0]} high={data[1]}  "
                        f"low={data[2]} high={data[3]}  (dual mic)")
            if is_reply and op == 0x88:                    # indicator light parameters
                return (f"{mark}{verb} {opname}  [{data[:16].hex(' ')}]")
            if is_reply:
                nz = data.rstrip(b"\x00")
                body = nz.hex(" ") if nz else "all 0 (unset)"
                return f"{mark}{verb} {opname}  {body}"

            return f"{mark}{verb} {opname}  grp={grp} sub={sub} val={pt[4]}"

        return f"{mark}{name}"

    # ---------------- Summary ----------------

    def summary(self):
        print()
        print(bold("─" * 64))
        print(bold("  Session statistics"))
        print(bold("─" * 64))
        if not self.stats:
            print(yellow("  (no events captured)"))
        else:
            for k, v in sorted(self.stats.items(), key=lambda kv: -kv[1]):
                print(f"  {k:<34} {v}")
        print(f"  {'duration':<34} {time.time()-self.t0:.1f}s")
        print()



# --------------------------------------------------------------------------
# Output tee: terminal + log file (ANSI colour codes stripped in the log)
# --------------------------------------------------------------------------

_ANSI = re.compile(r"\033\[[0-9;]*m")


class _Tee:
    def __init__(self, real, fh):
        self.real, self.fh = real, fh

    def write(self, s):
        self.real.write(s)
        if not self.fh.closed:
            self.fh.write(_ANSI.sub("", s))
        return len(s)

    def flush(self):
        try:
            self.real.flush()
            if not self.fh.closed:
                self.fh.flush()
        except ValueError:
            pass

    def isatty(self):
        return False


# ==========================================================================
# 7. Entry point
# ==========================================================================

# IOKit error codes
IOKIT_ERR = {
    0xE00002C5: "held exclusively (kIOReturnExclusiveAccess)",
    0xE00002E2: "no permission (kIOReturnNotPermitted)",
    0xE00002C7: "device not found",
    0xE00002BC: "bad argument",
}


def _kind_of(up):
    return "vendor channel" if up == VENDOR_USAGE_PAGE else "input interface"


def _try_open(mon, svc, runloop):
    """Try to open one IOHIDDevice. Returns a handle dict on success, the error code on failure."""
    dev = iok.IOHIDDeviceCreate(kCFAllocatorDefault, svc)
    if not dev:
        return -1
    up = prop_int(dev, "PrimaryUsagePage") or 0
    rc = iok.IOHIDDeviceOpen(dev, 0)
    if rc != 0:
        return rc
    buf = (ctypes.c_uint8 * MAX_REPORT)()
    cb = ReportCB(mon.on_report)
    iok.IOHIDDeviceRegisterInputReportCallback(dev, buf, MAX_REPORT, cb, None)
    iok.IOHIDDeviceScheduleWithRunLoop(dev, runloop, kCFRunLoopDefaultMode)
    return {"dev": dev, "buf": buf, "cb": cb, "up": up,
            "u": prop_int(dev, "PrimaryUsage") or 0,
            "product": prop_str(dev, "Product") or "?"}


def build_manager(mon):
    """Open each HID interface of the AU05 one by one.

    Deliberately **does not** use IOHIDManagerOpen: it opens every matching device at
    once, and if any one of them fails (exclusively held, or no Input Monitoring
    permission) the whole call fails. Opening them one by one keeps them independent.
    Interfaces that fail to open are remembered and retried while the program runs.
    """
    matching = iok.IOServiceMatching(b"IOHIDDevice")
    if not matching:
        raise RuntimeError("IOServiceMatching failed")
    cf.CFDictionarySetValue(matching, cfstr("VendorID"), cfnum(VIBE_VID))
    cf.CFDictionarySetValue(matching, cfstr("ProductID"), cfnum(VIBE_PID))

    it = ctypes.c_uint32(0)
    rc = iok.IOServiceGetMatchingServices(kIOMainPortDefault, matching, ctypes.byref(it))
    if rc != 0:
        raise RuntimeError(f"IOServiceGetMatchingServices failed (0x{rc & 0xFFFFFFFF:08X})")

    runloop = cf.CFRunLoopGetCurrent()
    handles, pending = [], []
    svc = iok.IOIteratorNext(it)
    while svc:
        h = _try_open(mon, svc, runloop)
        if isinstance(h, dict):
            handles.append(h)
            iok.IOObjectRelease(svc)
            print(f"{dim(now())} {green('● connected')} {bold(h['product'])}  "
                  f"{cyan(_kind_of(h['up']))}  "
                  f"{dim('usagePage=0x%04X usage=0x%04X' % (h['up'], h['u']))}")
            if mon.learn:
                print(f"{'':>13}  {dim('serial ' + (prop_str(h['dev'], 'SerialNumber') or '?'))}")
        else:
            pending.append({"svc": svc, "rc": h})
            up = prop_int(iok.IOHIDDeviceCreate(kCFAllocatorDefault, svc),
                          "PrimaryUsagePage") or 0
            print(f"{dim(now())} {red('✗ cannot open')} {bold('AU05')}  {cyan(_kind_of(up))}  "
                  f"{red(IOKIT_ERR.get(h & 0xFFFFFFFF, '0x%08X' % (h & 0xFFFFFFFF)))}")
        svc = iok.IOIteratorNext(it)
    iok.IOObjectRelease(it)

    if not handles and not pending:
        raise RuntimeError("No Vibe Key found. Check that the dongle is plugged in.")

    # Important: input interface not open = no key presses received, so warn loudly
    if not any(h["up"] != VENDOR_USAGE_PAGE for h in handles):
        print()
        print(red("  ⚠ The input interface is not open: pressing the Vibe Key will print nothing!"))
        print(red("    Go to System Settings → Privacy & Security → Input Monitoring,"))
        print(red("    enable the terminal running this program (e.g. iTerm2), then restart the terminal."))
        print(dim("    (The program keeps retrying and connects once permission is granted.)"))
        print()
    return handles, pending


def retry_pending(mon, handles, pending, runloop):
    """Retry interfaces that failed to open earlier. Returns the remaining pending list."""
    still = []
    for item in pending:
        h = _try_open(mon, item["svc"], runloop)
        if isinstance(h, dict):
            handles.append(h)
            iok.IOObjectRelease(item["svc"])
            print(f"{dim(now())} {green('● retry succeeded')} {bold(h['product'])}  "
                  f"{cyan(_kind_of(h['up']))}")
        else:
            item["rc"] = h
            still.append(item)
    return still


def close_all(handles):
    for h in handles:
        iok.IOHIDDeviceClose(h["dev"], 0)


def send_frame(handles, pt: bytes) -> bool:
    """Encrypt one plaintext frame and send it to the device's vendor channel.

    64 bytes of plaintext → 64 bytes TEA-encrypted → only the first 63 bytes are sent
    (64 including the report ID).
    """
    vend = next((h for h in handles if h["up"] == VENDOR_USAGE_PAGE), None)
    if not vend:
        print(red("No vendor channel available"))
        return False
    pt = (pt + bytes(64))[:64]
    ct = tea_encrypt(pt)
    wire = bytes([VIBE_REPORT_ID]) + ct[:63]
    arr = (ctypes.c_uint8 * len(wire)).from_buffer_copy(wire)
    rc = iok.IOHIDDeviceSetReport(vend["dev"], kIOHIDReportTypeOutput,
                                  VIBE_REPORT_ID, arr, len(wire))
    if rc != 0:
        print(red(f"Send failed 0x{rc & 0xFFFFFFFF:08X}"))
        return False
    return True


# Safe read-only query commands: frame[0]=cmd | frame[1]={grp,sub} | frame[2]=opcode | frame[3]=0x01 read
KEEPALIVE = bytes([0x01, 0x0B, 0x89, 0x01])            # read Hooks mode, the lightest query

PROBES = [
    ("device online state",  bytes([0x06, 0x03, 0x0A, 0x01])),
    ("device flashId",       bytes([0x01, 0x04, 0x0B, 0x01])),
    ("device SN",            bytes([0x01, 0x01, 0x0B, 0x01])),
    ("firmware version",     bytes([0x01, 0x04, 0x04, 0x01])),
    ("hardware version",     bytes([0x01, 0x01, 0x41, 0x01])),
    ("dongle version",       bytes([0x06, 0x02, 0x03, 0x01])),
    ("battery",              bytes([0x01, 0x01, 0x02, 0x01])),
    ("brightness",           bytes([0x01, 0x06, 0x20, 0x01])),
    ("Hooks mode",           bytes([0x01, 0x0B, 0x89, 0x01])),
    ("indicator light parameters", bytes([0x01, 0x0B, 0x88, 0x01])),
    ("all key functions",    bytes([0x01, 0x06, 0x31, 0x01])),
    ("key function support", bytes([0x01, 0x06, 0x38, 0x01])),
    ("AI button function",   bytes([0x01, 0x06, 0x21, 0x01])),
    ("mic switch",           bytes([0x01, 0x01, 0x2A, 0x01])),
    ("mic noise reduction level", bytes([0x01, 0x01, 0x90, 0x01])),
    ("motor strength",       bytes([0x01, 0x06, 0x40, 0x01])),
    ("knob switch",          bytes([0x01, 0x01, 0x34, 0x01])),
]


def probe(handles, pump, mon=None):
    """Send read-only queries and pump the run loop so the callback receives the replies."""
    print(bold("\n  Querying device state (read-only)\n"))
    for name, frame in PROBES:
        print(f"  {cyan('→ query')} {name:<26} {dim(frame.hex(' '))}")
        send_frame(handles, frame)
        end = time.time() + 0.4
        while time.time() < end:
            pump()
    end = time.time() + 1.2
    while time.time() < end:
        pump()

    # Tell "protocol/permission problem" apart from "the Vibe Key itself is powered off" —
    # the symptom is the same, the cause is completely different.
    if mon is not None and not mon.device_replied:
        print()
        print(red(bold("  ⚠ The Vibe Key itself did not reply; only the dongle answered.")))
        print(red("     The device may be powered off, asleep, or out of wireless range."))
        print(f"     Press and hold the Vibe Key's {cyan('power button')} to turn it on, then run again.")
        print(dim("     (The dongle enumerated and the private protocol works; this is not a permission or tool problem.)"))


# --------------------------------------------------------------------------
# HID report descriptor parsing
# --------------------------------------------------------------------------

ITEM_LEN = {0: 0, 1: 1, 2: 2, 3: 4}
# (type, tag) -> name.  type: 0=Main 1=Global 2=Local
ITEM_NAME = {
    (1, 0x0): "Usage Page", (1, 0x1): "Logical Min", (1, 0x2): "Logical Max",
    (1, 0x7): "Report Size", (1, 0x8): "Report ID", (1, 0x9): "Report Count",
    (2, 0x0): "Usage", (2, 0x1): "Usage Min", (2, 0x2): "Usage Max",
    (0, 0x8): "Input", (0, 0x9): "Output", (0, 0xB): "Feature",
}

USAGE_PAGE_NAMES = {
    0x01: "Generic Desktop", 0x07: "Keyboard", 0x08: "LED", 0x09: "Button",
    0x0C: "Consumer", 0xFFFC: "Vendor-defined",
}


def dump_descriptor(handles):
    """Print each interface's HID report descriptor and list the Report IDs / lengths it declares."""
    for h in handles:
        kind = "vendor channel" if h["up"] == VENDOR_USAGE_PAGE else "interface 2"
        print(bold(f"\n  ── {kind}   usagePage=0x{h['up']:04X} usage=0x{h['u']:04X} ──"))
        raw = iok.IOHIDDeviceGetProperty(h["dev"], cfstr("ReportDescriptor"))
        if not raw:
            print(dim("    (descriptor unavailable)"))
            continue
        n = cf.CFDataGetLength(raw)
        p = cf.CFDataGetBytePtr(raw)
        d = bytes(p[i] for i in range(n))
        print(dim(f"    {n} bytes: {d.hex(' ')}"))

        i, cur_id, rsize, rcount, upage = 0, 0, 0, 0, 0
        declared: dict[int, dict] = {}
        while i < len(d):
            b = d[i]
            if b == 0xFE:                                   # long item
                sz = d[i + 1] if i + 1 < len(d) else 0
                i += 3 + sz
                continue
            size = ITEM_LEN[b & 0x03]
            itype = (b >> 2) & 0x03
            tag = b >> 4
            val = int.from_bytes(d[i + 1:i + 1 + size], "little") if size else 0
            nm = ITEM_NAME.get((itype, tag))
            if nm == "Usage Page":
                upage = val
            elif nm == "Report ID":
                cur_id = val
            elif nm == "Report Size":
                rsize = val
            elif nm == "Report Count":
                rcount = val
            elif nm in ("Input", "Output", "Feature") and rsize and rcount:
                key = f"{nm}@{USAGE_PAGE_NAMES.get(upage, hex(upage))}"
                declared.setdefault(cur_id, {})[key] = (rsize, rcount)
                rsize = rcount = 0
            i += 1 + size

        print()
        if not declared:
            print(dim("    (no report definitions parsed)"))
        for rid in sorted(declared):
            print(f"    Report ID 0x{rid:02X}")
            for k, (sz, cnt) in sorted(declared[rid].items()):
                print(f"        {k:<26} {sz*cnt:>4} bit  ({cnt} × {sz} bit)")


# ==========================================================================
# 9. Key configuration read/write (on-device programmable key table)
#
#   read:  → 01 06 50 01 <index>
#          ← 81 06 50 11 <index> 01 <num> <type|sign<<7> key code> × num
#   write: → 01 06 50 04 <index> 01 <num> <type|sign<<7> key code> × num
#          ← 81 06 50 14 ...           (access 0x14 = write acknowledgement)
#
#   Measured: after changing index 0 from 0x01 to 0x68, pressing key 1 really sends 0x68 (F13).
# ==========================================================================

CONTROL_NAMES = {
    0: "Key 1 (top)", 1: "Key 2 (middle)", 2: "Key 3 (bottom)",
    3: "Knob press", 4: "Knob → right", 5: "Knob ← left",
}
KEYTYPE_NAMES = {0x02: "key", 0x03: "system/media"}

_NAME2CODE = {}
for _c, _n in KEYS.items():
    _NAME2CODE.setdefault(_n.lower(), _c)
_NAME2CODE.update({
    "enter": 0x28, "return": 0x28, "esc": 0x29, "escape": 0x29,
    "backspace": 0x2A, "tab": 0x2B, "space": 0x2C, "del": 0x4C,
    "delete": 0x4C, "home": 0x4A, "end": 0x4D, "pageup": 0x4B,
    "pagedown": 0x4E, "up": 0x52, "down": 0x51, "left": 0x50, "right": 0x4F,
    "printscreen": 0x46, "capslock": 0x39, "insert": 0x49, "pause": 0x48,
    "lctrl": 0xE0, "lshift": 0xE1, "lalt": 0xE2, "lgui": 0xE3, "lcmd": 0xE3,
    "rctrl": 0xE4, "rshift": 0xE5, "ralt": 0xE6, "rgui": 0xE7, "rcmd": 0xE7,
})


def keyname(code):
    return KEYS.get(code, f"0x{code:02X}")


def parse_keycode(text):
    """Accepts 0x68 / 104 / F13 / enter."""
    t = text.strip()
    if t.lower() in _NAME2CODE:
        return _NAME2CODE[t.lower()]
    try:
        return int(t, 0) & 0xFF
    except ValueError:
        raise ValueError(f"Unrecognised key code: {text!r}")


def _settle(sec):
    end = time.time() + sec
    while time.time() < end:
        cf.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, False)


def read_key_config(handles, mon, index, settle=0.6):
    mon.keycfg.clear()
    send_frame(handles, bytes([0x01, 0x06, 0x50, 0x01, index]))
    _settle(settle)
    return mon.keycfg[-1] if mon.keycfg else None


def parse_entries(pt):
    """Reply → [(type, key code), ...]"""
    return [(pt[7 + 2 * i], pt[8 + 2 * i]) for i in range(pt[6])]


def write_key_config(handles, mon, index, entries, settle=0.6):
    frame = bytes([0x01, 0x06, 0x50, 0x04, index, 0x01, len(entries)])
    for etype, code in entries:
        frame += bytes([etype, code])
    mon.keycfg.clear()
    send_frame(handles, frame)
    _settle(settle)
    return mon.keycfg[-1] if mon.keycfg else None


def show_keys(handles, mon):
    mon.hide = True
    print(bold("\n  On-device key configuration (index 0-5 = six controls)\n"))
    print(f"  {dim('index'):<9} {dim('control'):<16} {dim('type'):<12} {dim('key code')}")
    print(dim("  " + "─" * 58))
    got = 0
    for i in range(6):
        r = read_key_config(handles, mon, i)
        name = CONTROL_NAMES.get(i, f"#{i}")
        if not r:
            print(f"  {i:<9} {name:<16} {red('(no reply)')}")
            continue
        got += 1
        ent = parse_entries(r)
        if not ent:
            print(f"  {i:<9} {name:<16} {dim('unset')}")
            continue
        types = "/".join(KEYTYPE_NAMES.get(t & 0x7F, f"0x{t:02X}") for t, _ in ent)
        codes = "  +  ".join(f"{green(keyname(v))} {dim(f'0x{v:02X}')}"
                             for _, v in ent)
        print(f"  {i:<9} {name:<16} {types:<12} {codes}")
    print()
    if got == 0:
        print(red(bold("  ⚠ None of the six controls replied — the Vibe Key itself may be powered off.")))
        print(f"     Press and hold the Vibe Key's {cyan('power button')} to turn it on, then run again.")
        print(dim("     (The key configuration lives on the device, so it cannot be read while the device is off;"))
        print(dim("      the dongle still enumerates, so --list looks perfectly normal.)"))
        print()
    mon.hide = False


def apply_set_keys(handles, mon, specs):
    jobs = []
    for spec in specs:
        if "=" not in spec:
            print(red(f"  --set-key expects IDX=VALUE, got {spec!r}"))
            return False
        k, v = spec.split("=", 1)
        try:
            jobs.append((int(k, 0), parse_keycode(v)))
        except ValueError as e:
            print(red(f"  {e}"))
            return False

    mon.hide = True
    print(bold("\n  Changing the on-device key configuration\n"))
    for idx, code in jobs:
        name = CONTROL_NAMES.get(idx, f"#{idx}")
        old = read_key_config(handles, mon, idx)
        before = ("  +  ".join(keyname(v) for _, v in parse_entries(old))
                  if old and old[6] else "unset")
        write_key_config(handles, mon, idx, [(0x02, code)])
        chk = read_key_config(handles, mon, idx)
        ent = parse_entries(chk) if chk else []
        ok = bool(ent) and ent[0][1] == code
        print(f"  {idx}  {name:<14} {dim(before):<22} →  "
              f"{green(keyname(code)) + dim(f' 0x{code:02X}')}   "
              + (green("✔ written and confirmed") if ok else red("✘ write failed")))
    print()
    mon.hide = False
    return True


def main():
    ap = argparse.ArgumentParser(description="Monitor the Ulanzi Vibe Key from a terminal")
    ap.add_argument("--list", action="store_true", help="only list the device interfaces")
    ap.add_argument("--learn", action="store_true", help="learn mode: print raw ciphertext/plaintext")
    ap.add_argument("--raw", action="store_true", help="show every heartbeat")
    ap.add_argument("-t", "--duration", type=float, default=0, help="seconds to run")
    ap.add_argument("--probe", action="store_true", help="query the device state at startup (read-only)")
    ap.add_argument("--poll", type=float, default=0, metavar="SECONDS",
                    help="send a keepalive query every N seconds to keep the device awake (1 recommended)")
    ap.add_argument("--descriptor", action="store_true", help="dump the HID report descriptors")
    ap.add_argument("--log", metavar="FILE", default="/tmp/vibekey-events.log",
                    help="also write events to a log file (default /tmp/vibekey-events.log)")
    ap.add_argument("--echo", action="store_true",
                    help="keep terminal echo (off by default so key characters do not garble the output)")
    ap.add_argument("--keys", action="store_true",
                    help="list the on-device key configuration (HID key codes of the six controls)")
    ap.add_argument("--set-key", action="append", metavar="IDX=VALUE",
                    help="change a control's key code; repeatable. Example: --set-key 0=F13 --set-key 1=0x04")
    ap.add_argument("--no-color", action="store_true")
    a = ap.parse_args()

    C.on = not (a.no_color or not sys.stdout.isatty())

    real_out = sys.stdout
    logfh = open(a.log, "a", buffering=1) if a.log else None
    if logfh:
        logfh.write("\n===== %s =====\n" % datetime.now().isoformat(timespec="seconds"))
        sys.stdout = _Tee(real_out, logfh)
    atexit.register(lambda: logfh and logfh.close())

    no_echo = sys.stdin.isatty() and not a.echo
    if no_echo:
        os.system("stty -echo")

    if a.list:
        m = Monitor(learn=True)
        hs, _ = build_manager(m)
        m.quiet = True
        end = time.time() + 1.0
        while time.time() < end:
            cf.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, False)
        close_all(hs)
        return 0

    print(bold("═" * 64))
    print(bold("   Vibe Key terminal monitor") + dim("    Ctrl-C to quit"))
    print(bold("═" * 64))
    print(dim("   TEA/ECB decryption enabled · no Ulanzi Studio required"))
    print(dim("   Note: key presses are injected into the focused window; keep this terminal in front\n"))

    mon = Monitor(raw=a.raw, learn=a.learn)
    try:
        hs, pending = build_manager(mon)
    except RuntimeError as e:
        print(red(str(e)))
        return 1

    def pump():
        cf.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, False)

    if a.probe:
        probe(hs, pump, mon)

    if a.descriptor:
        dump_descriptor(hs)

    if a.keys:
        show_keys(hs, mon)
    if a.set_key:
        if not apply_set_keys(hs, mon, a.set_key):
            close_all(hs)
            return 1
    if (a.keys or a.set_key) and not a.poll and not a.duration:
        a.duration = 0.01          # configuration only, do not start listening

    if not (a.keys or a.set_key) or a.poll:
        print(green("\n   Listening. Use the Vibe Key…") + "\n")

    deadline = time.time() + a.duration if a.duration else None
    next_poll = time.time() if a.poll else float("inf")
    next_retry = time.time() + 2
    runloop = cf.CFRunLoopGetCurrent()
    try:
        while not deadline or time.time() < deadline:
            cf.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, False)
            if time.time() >= next_poll:
                send_frame(hs, KEEPALIVE)
                next_poll = time.time() + a.poll
            if pending and time.time() >= next_retry:
                pending = retry_pending(mon, hs, pending, runloop)
                next_retry = time.time() + 2
    except KeyboardInterrupt:
        pass
    finally:
        close_all(hs)
        if no_echo:
            os.system("stty echo")
        mon.summary()
        if a.log:
            print(dim(f"   Events written to {a.log}"))
            sys.stdout = real_out
            logfh.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
