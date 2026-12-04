# Razer Tartarus Pro (USB 1532:0244) — protocol notes

Captured on macOS with `tools/listen.swift` (Synapse installed, device in its default/basic mode).

## Interfaces

| Interface | Primary usage | Reports | Carries |
|---|---|---|---|
| 0 | Keyboard (1/6), boot | 8 B, no report ID | D-pad, thumb key |
| 1 | Keyboard (1/6) | ID 1 keyboard (mods + 22 key array), ID 2 consumer, ID 3 system control, ID 4/5/6 vendor 23 B | Keys 01–20 (basic mode); analog depths (analog mode, ID 6) |
| 2 | Mouse (1/2) | 8 B input, 90 B feature | Wheel + wheel click; Razer control channel (feature report) |

## Basic mode — measured

Keys 01–20 arrive on **interface 1, report ID 1**, HID keyboard usage in byte 2
(byte 1 = modifier bits, bytes 2.. = key array; LShift comes as usage `E1` in the array, not as a modifier bit).

| Key | Usage | Default | | Key | Usage | Default |
|---|---|---|---|---|---|---|
| 01 | `1E` | 1 | | 11 | `39` | Caps Lock |
| 02 | `1F` | 2 | | 12 | `04` | A |
| 03 | `20` | 3 | | 13 | `16` | S |
| 04 | `21` | 4 | | 14 | `07` | D |
| 05 | `22` | 5 | | 15 | `09` | F |
| 06 | `2B` | Tab | | 16 | `E1` | Left Shift |
| 07 | `14` | Q | | 17 | `1D` | Z |
| 08 | `1A` | W | | 18 | `1B` | X |
| 09 | `08` | E | | 19 | `06` | C |
| 10 | `15` | R | | 20 | `2C` | Space |

**D-pad** — interface 0, byte 2: arrow-key usages `4F` `50` `51` `52`. Which physical direction sends which is not yet confirmed (captures disagree).

**Thumb key** — interface 0, byte 0 = `04` (Left Alt modifier bit).

**Wheel** — interface 2, byte 3: `01` = one detent up, `FF` = one detent down.
**Wheel click** — interface 2, byte 0 = `04` (mouse button 3).

## Analog mode — measured (firmware 1.02)

Switched with the device-mode command below; verified no reconnect loop on this unit.

- Keys 01–20 stop sending report ID 1 (they do not type) and instead stream **interface 1, report ID 6**:
  `06 d1 d2 … d20 00 00 00` — byte N = depth of key N, `00` released … `FF` bottomed out.
- A report is sent on every change, ~1 ms apart; nothing is sent while depths are static.
- Thumb key, D-pad (interface 0) and wheel (interface 2) are unchanged and keep working.
- Mode is volatile: `razercmd mode normal` or a replug returns to basic mode.

Verified commands: get firmware `00 81` → `01 02` (v1.02); get device mode `00 84`; set device mode `00 04`.

## Lighting — measured (firmware 1.02)

- Static colour `0F 02` args `01 05 01 00 00 01 R G B`: works.
- Per-key frame: `0F 03` args `00 00 <row 0> <start col 0> <end col 20>` + 21 × `R G B`, then show it with
  `0F 02` args `00 00 08` + 9 × `00` (the reply reports LED `05`). Works. The matrix is 1 × 21 and
  **LED index N−1 is key N** (verified for keys 01 and 06). Index 20 is not mapped yet.
- Side profile LEDs (`03 00` args `varstore 0C/0D/0E on/off`, varstore 00 and 01): device answers
  status `05` not supported. Also not supported: txn 3F/FF, `0F 02` static and `0F 04` brightness on LED ids
  0C/0D/0E/0A/01–03; frame index 20 lights nothing visible. They show the onboard profile and are
  firmware-driven; no public documentation of a command (OpenRazer, OpenTartarus). Probe: `make sideled`.

## Control channel

90-byte feature report on interface 2:

| Offset | Field |
|---|---|
| 0 | status (`00` on send) |
| 1 | transaction ID (`1F` lighting, `01` used for device mode) |
| 2–3 | remaining packets (BE, `0000`) |
| 4 | protocol type `00` |
| 5 | data size (arg count) |
| 6 | command class |
| 7 | command ID |
| 8–87 | args |
| 88 | CRC = XOR of bytes 2..87 |
| 89 | reserved `00` |

- **Device mode**: class `00`, cmd `04`, args `03 00` = analog/driver mode, `00 00` = normal.
  Analog depths then arrive on interface 1, report ID 6: byte N = depth of key N (0–255), keys 01–20.
  Warning: OpenRazer disabled driver mode for this device after reports of firmware resets / reconnect loops on some units. Not persistent: a replug returns to normal mode.
- **Lighting** (class `0F`, txn `1F`, varstore `01`, LED `05`):
  - static `0F 02` args `01 05 01 00 00 01 R G B` (OpenRazer layout; one community driver uses `01 05 01 00 01 01 R G B`)
  - breathing `0F 02` args `01 05 02 01 00 01 R G B`
  - spectrum `0F 02` args `01 05 03 00 00 00`
  - off `0F 02` args `01 05 00 00 00 00`
  - brightness `0F 04` args `01 05 BR`

Sources: github.com/ZidoDasZibro/tartarus-linux, github.com/kettle13/open-tartarus-driver (research.md),
github.com/ShadowBlip/InputPlumber/pull/518.
