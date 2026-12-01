# AGENTS.md · Project Memory

> This file is the **project-level memory** and loads at the start of every session. Read it before
> changing any convention.

---

## 1. Language

**Everything is in English**: conversation, code comments, program output, UI text, docs and
commit messages. Do not add text in any other language. The project used to be bilingual; the
Chinese docs and the language switch are gone.

---

## 2. Documentation

- Docs live in `README.md` and `docs/NN-<ascii-slug>.md`. Filenames are ASCII slugs.
- Do not add translated copies (`*.zh.md`, `*.en.md`).
- Every file under `docs/` starts with a `📚 Docs set:` navigation line linking the other docs.
- After editing docs, run the checker:

  ```bash
  python3 tools/check_docs.py    # or: make check-docs
  ```

  It fails on any CJK character in `README.md`, `AGENTS.md` or `docs/*.md` (code blocks
  included), on leftover translated copies, on a missing `📚` line in `docs/`, and on relative
  links that do not resolve. **If it fails, the work is not done.**
- Never alter hex/byte sequences, commands, file paths, symbol names or error codes when
  editing docs; they are evidence.
- Quote program output exactly as the tool prints it, so readers can match what is on screen.
  Logs under `docs/evidence/` are captured terminal output: keep timestamps, hex and layout.

### Doc set

| # | File | Contents |
|---|---|---|
| — | `README.md` | Project overview, quick start |
| 01 | `docs/01-ulanzi-studio-scope.md` | Ulanzi Studio scope / responsibility boundary |
| 02 | `docs/02-vibekey-protocol.md` | Protocol: TEA / frame format / command table / key table |
| 03 | `docs/03-tool-manual.md` | `vibekey.py` tool manual |
| 04 | `docs/04-methodology.md` | Reverse-engineering methodology |
| 05 | `docs/05-verification-log.md` | Verification log |
| 06 | `docs/06-local-workspace.md` | Legacy local workspace prototype (Python + web) |
| 07 | `docs/07-heartbeat-investigation.md` | Heartbeat and sleep investigation |
| 08 | `docs/08-mac-fn.md` | Mac Fn bridge |
| 09 | `docs/09-native-macos.md` | Native macOS app (Molanzi) |
| 10 | `docs/10-input-runtime.md` | Input runtime: gestures, layers, macros, profiles |

---

## 3. Project Map

```
.
├── AGENTS.md                      ← this file (project memory)
├── README.md                      ← entry point
├── Makefile                       ← make dev / build / release / test / check-docs
├── native/                        ← Molanzi, the native macOS app (Swift package)
│   ├── Package.swift
│   ├── Sources/MolanziApp          ← SwiftUI/AppKit app
│   ├── Sources/MolanziCore         ← device protocol, HID transport, host actions, input runtime
│   ├── Sources/MolanziVoice        ← dictation
│   ├── Sources/LocalText, TranscribeCpp  ← on-device text and speech models
│   └── Tests/                     ← Swift tests (make test)
├── vibekey.py                     ← standalone protocol/research tool (single file, no third-party deps)
├── molanzi.py, molanzi_*.py         ← legacy Python workspace prototype (daemon, device, Fn, settings)
├── web/                           ← legacy web UI for the Python prototype
├── tests/                         ← Python tests (python3 -m unittest discover -s tests) and
│                                    frontend test (npm test)
├── tools/                         ← build, packaging, signing, notarization, check_docs.py
├── bench/                         ← dictation benchmarks
└── docs/
    ├── 01-ulanzi-studio-scope.md … 10-input-runtime.md
    ├── images/
    └── evidence/                  ← archived raw evidence (captured logs)
```

**Reverse-engineering intermediates live in `~/ulanzi-re/`** (disassembly, symbol tables, a 62 MB
decoded log). That is a throwaway workspace and is **never committed**.

---

## 4. Key Technical Invariants

> New sessions do not need to re-derive these; use them directly. Full details are in
> `docs/02-vibekey-protocol.md`.

### Device

- **AU05** (Vibe Key), VID `0xFFF1` / PID `0x00DD`, serial number `202606031150`
- ⚠️ **Device-unique identifiers are not published**: always write the full `deviceSn` and
  `flashId` as `<REDACTED>`, and mask them with `xx` in `docs/evidence/` logs (preserving byte
  count and offsets). The serial number is kept as a worked example.
- Controls: **3 keys (stacked vertically) + 1 knob + 1 power button**
- Interface 2 = standard HID (Consumer `0x01` / Mouse `0x02` / Keyboard `0x03`)
- Interface 3 = vendor-specific (Usage Page `0xFFFC`, Report ID `0x55`)
- **The power button sends no reports** (handled in device hardware)

### Encryption

- **TEA / ECB / 8-byte blocks / 32 rounds** (not XTEA)
- delta `0x9E3779B9`, decryption sum starts at `0xC6EF3720`
- Key `ca ba a5 ca 6d 8a 2a bc ba 9e 5a ca ca 8b b8 9b`
- Check: `TEA_Enc(00×8) == 38 90 c4 99 a3 60 aa ad`

### Frames

- **Plaintext is 64 bytes; only the first 63 are sent** (the 64th byte position is taken by the
  report ID)
- **Decrypt only 7 blocks (56 bytes)**; the last 7 bytes are undecryptable padding
- Header `cmd = frame[0] & 0x1F`; reply marker `frame[0] & 0x80` or `frame[3] & 0x10`

### Control mapping (factory defaults)

| Control | index | Key code |
|---|---|---|
| Key 1 (top) | 0 | `0x01` ErrorRollOver (**invalid code**) |
| Key 2 (middle) | 1 | `0x28` Enter |
| Key 3 (bottom) | 2 | `0x29` Esc |
| Knob press | 3 | `0x46` PrintScreen |
| Knob → twist right | 4 | `0x4F` RightArrow |
| Knob ← twist left | 5 | `0x2A` Backspace |

### Reading and writing the key configuration

```
Read:  → 01 06 50 01 <index>
       ← 81 06 50 11 <index> 01 <num> <type|sign<<7> <key code> ×num
Write: → 01 06 50 04 <index> 01 <num> <type|sign<<7> <key code> ×num
       ← 81 06 50 14 …      (access 0x14 = write acknowledgement)
```

- `type = 0x02` = normal key (`0x03` = system/multimedia)
- **Writes persist on the device**
- `index 6/7` exist but are unused

### Telling the knob from the keys

- **Knob rotation = instantaneous pulse, 0–10 ms**
- **Human key press = 80–2000 ms**
- The threshold is **25 ms** (`INSTANT_MS` in `vibekey.py`)

---

## 5. Hard Technical Constraints (pitfalls already hit)

| Constraint | Explanation |
|---|---|
| **Do not use `IOHIDManagerOpen`** | All-or-nothing: one device failing fails the whole call. Use `IOServiceGetMatchingServices` + `IOHIDDeviceOpen` per device |
| **Fail loudly on missing Input Monitoring permission** | On `0xE00002E2` the device still injects keys but not one report arrives; skipping silently produces "pressed, nothing happens" with no visible cause |
| **`0xE00002C5` is usually self-inflicted** | Most often your own capture process holds the device; it is not a permission problem |
| **Decompress xlog with `zlib.decompressobj(-15)`** | Raw deflate, not `15`/`31` |
| **JSON in the logs is escaped** | Write regexes as `\\"index\\"`, not `"index"` |
| **macOS has no `timeout` command** | Use a Python socket timeout or your own sleep |
| **Do not `grep` the 62 MB log** | `maximum repetition exceeds 255`; use Python `re` |
| **Use lldb to locate functions precisely** | `lldb -o "disassemble -n '<symbol>'"`; LLVM objdump handles Mach-O address ranges poorly |
| **Keys are injected into the focused window** | The tool uses `stty -echo` by default and also writes a log file |
| **Exceptions inside ctypes callbacks are swallowed silently** | ctypes prints one `Exception ignored` line and keeps running. The symptom is **indistinguishable from a powered-off device**; this once produced a wrong diagnosis. When editing `Monitor`, make sure no expression in a callback can raise (in particular, never reference `self.` inside a `@staticmethod`) |
| **Decide "is the device offline?" from the raw plaintext, not from "did a reply arrive"** | Genuinely offline: `06 03 0a 11` **`00`** (status=0x00), and only `cmd=0x06` answers. A code bug: **nothing prints at all**. Never confuse the two |

---

## 6. Safety Rules

| Operation | Risk |
|---|---|
| `--probe` / `--keys` / `--list` / `--descriptor` / `--poll` | **Read-only, safe** |
| `--set-key` | **Writes device configuration.** Changes persist but can be reverted; when experimenting, **prefer a target where breaking it does not matter** (e.g. key 1, which ships with an invalid code) |
| Other write commands with `access=0x04` | **Do not send them casually.** The command table has dozens of write commands (brightness / microphone / indicator light / OTA); until their parameter formats are known they may leave the device in an abnormal state |
| Long-pressing the power button | **May power the device off**; do not test it |

**Emergency recovery (back to factory defaults):**

```bash
python3 vibekey.py --set-key 0=0x01 --set-key 1=0x28 --set-key 2=0x29 \
                   --set-key 3=0x46 --set-key 4=0x4F --set-key 5=0x2A
```

---

## 7. Evidence Standard

Docs use these tags:

- **[CONFIRMED]**: direct evidence, such as measured data, a binary literal or a device reply
- **[INFERRED]**: inferred from indirect evidence, **to be verified**

**Never write an inference as a conclusion.** (Phase 1 recorded `route: "device-direct"` as a
conclusion; it later turned out to be dead code.)

**Record failed attempts too**, in `docs/05-verification-log.md`. They save more time than the
successes.

---

## 8. Working With the User

- The user is willing to **verify by hand** (press keys, change configuration, grant permissions).
  When a measurement is needed, **say exactly which control to press and in what order**.
- When the user's help is needed, give **strictly ordered steps with pauses between them**, so
  timestamps can be aligned.
- The user's on-site observations **outrank inference**: "there are only three keys" once
  corrected a wrong model in one go.
- Prefer parallel work (`workflow` / `subagent`) for long tasks instead of piling serial waits into
  the main context.
