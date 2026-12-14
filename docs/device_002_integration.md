# Safewalk Device 002 — Integration Report

**Status:** Firmware + wiring docs added. Physical hardware bring-up / live SMS / outdoor GPS tests were **not** performed in this session.

## 1. Firmware

| Item | Path |
|------|------|
| Device 002 sketch | `firmware/brain_esp32_devkit_v1_002/brain_esp32_devkit_v1_002.ino` |
| Device 002 README | `firmware/brain_esp32_devkit_v1_002/README.md` |
| Device 001 (unchanged) | `firmware/brain_lilygo_t_a7670/brain_lilygo_t_a7670.ino` |

- MCU: **ESP32 DevKit V1 (30-pin / WROOM-32)** — migrated from XIAO ESP32-C3
- `DEVICE_ID = safewalk_device_002` (unchanged)
- Shared SOS/Firebase/SMS/config logic preserved
- Mic path: MAX4466 ADC on **GPIO34** (not INMP441 I2S)
- Voice: HELP **and** TABANG enabled (`VOICE_ACCEPT_TABANG = true`)
- Button + voice → same `triggerEmergencyAlertProcess()`

## 2. Breadboard wiring table (ESP32 DevKit V1)

| Module | Module pin | ESP32 pin | GPIO | Rule |
|--------|------------|-----------|------|------|
| MAX4466 | VCC | 3V3 | — | 3.3 V |
| MAX4466 | GND | GND | — | Common ground |
| MAX4466 | OUT | — | **34** | ADC1_CH6, input-only |
| SOS button | A | — | **27** | INPUT_PULLUP |
| SOS button | B | GND | — | Active LOW |
| NEO-6M | VCC | Compatible supply | — | Per breakout |
| NEO-6M | GND | GND | — | |
| NEO-6M | TX | — | **16** | → ESP32 RX (UART2) |
| NEO-6M | RX | — | **17** | ← ESP32 TX (UART2) |
| FS-MCore-A7670C | TX | — | **25** | → ESP32 RX (UART1) |
| FS-MCore-A7670C | RX | — | **26** | ← ESP32 TX (UART1) |
| FS-MCore-A7670C | GND | GND | — | |
| FS-MCore-A7670C | VIN | Dedicated PSU 5–16 V | — | **Not** ESP32 3V3 |

**Stop conditions before powering:** If A7670 UART measures 5 V logic, add a level shifter. Confirm FS-MCore VIN polarity/current before applying voltage.

## 3. GPIO assignment list

```cpp
MIC_PIN=34  SOS_BUTTON_PIN=27  GPS_RX=16  GPS_TX=17  MODEM_RX=25  MODEM_TX=26
```

Optional PWRK/PEN: any free GPIO via `BOARD_PWRKEY` (avoid strapping pins 0/2/12/15 at boot).

## 4. MAX4466 audio acquisition

- GPIO34 / ADC1_CHANNEL_6, 12-bit, 11 dB attenuation
- Timed sampling toward `EI_CLASSIFIER_FREQUENCY` (16 kHz)
- DC block + soft AGC → int16 slices for `run_classifier_continuous`
- Capture task pauses while modem AT/HTTP/SMS runs

## 5. Edge Impulse compatibility report

| Item | Compatible? | Notes |
|------|-------------|--------|
| Library `safewalk-voice-help` | Yes (install separately) | Not vendored in git |
| 16 kHz mono int16 | Yes by design | ADC path targets same contract |
| Trained on INMP441 | **Domain risk** | Must re-validate / retrain with MAX4466 `REC` clips |
| Labels help / Tabang / Noise | Yes | Device 002 accepts HELP + TABANG |

**Do not assume** swapping mic hardware needs zero model work. Record Device 002 dataset before production.

## 6. GPS configuration

- UART 9600 on `HardwareSerial(2)` (RX=GPIO16 / TX=GPIO17)
- NMEA `$GNGGA`/`$GPGGA`/`$GNRMC`/`$GPRMC` parse (shared logic)
- Optional modem `AT+CGNSSPWR` / CGPSINFO as fallback
- Continuous Firestore sync every ~20 s when fix available (PATCH method 5)

## 7. A7670C modem configuration

- TinyGSM `TINY_GSM_MODEM_A7672X`
- `HardwareSerial(1)` @ 115200, RX=GPIO25 / TX=GPIO26
- SMS `AT+CMGS`, Firestore REST over LTE (same URL style as Device 001)
- Config poll ~30 s; NVS cache for offline SOS
- `BOARD_PWRKEY` default `-1` until you map PWRK

## 8. Power supply requirements

| Rail | Requirement |
|------|-------------|
| ESP32 DevKit | USB or regulated 5 V into VIN/5V |
| MAX4466 | 3.3 V from ESP32 3V3 |
| NEO-6M | Per module (do not exceed module rating) |
| A7670 VIN | **5–16 V dedicated**, high-current capable (LTE peaks) |
| Ground | Single common GND star/bus |

## 9. Dynamic guardian contacts

Unchanged backend protocol:

- Parent My Devices → SOS SMS fields + `configurationVersion`
- Device GET `devices/safewalk_device_002`, apply, NVS persist
- ACK `synchronizationStatus: SYNCED` only after apply
- Offline: last verified NVS recipients

## 10. Centralized SOS handler

`triggerEmergencyAlertProcess(source)` for:

- Button → `"sos"`
- Voice HELP/TABANG → `"voice_help"`

Flow: load recipients → GPS → SMS → `emergency_alerts` → device coord sync.

## 11. Flutter / Firebase integration

Already multi-device:

- Register `safewalk_device_002` in Admin Add Device or parent claim
- Separate assignment, SOS numbers, lastSeen, GPS, alerts
- Device 001 records are not overwritten when 002 syncs

No Flutter code change required for basic dual-device support.

## 12. Device 001 compatibility report

| Check | Result |
|-------|--------|
| Device 001 `.ino` modified? | **No** |
| Device 001 pins / INMP441 / EI I2S? | **Unchanged** |
| Shared Firebase project? | Yes — separate `devices/{id}` docs |
| Hardcoded guardian numbers in Device 002? | **No** |

## 13. Testing instructions

### Hardware

1. Flash Device 002 (Arduino: **ESP32 Dev Module**); Serial shows `DEVICE_ID=safewalk_device_002`
2. Speak near MAX4466; `MICDIAG on` → level jumps
3. `REC help` / `REC tabang` / `REC noise`
4. Press SOS button once → one alert path log
5. Outdoor NEO-6M → NMEA / Firestore coords
6. Modem: `AT` OK, SIM READY, `CFGSYNC`, `TESTSMS`

### Emergency

1. Button SOS → SMS primary (+ secondary if set) + Firebase alert
2. Voice HELP → same handler
3. Voice TABANG → same handler
4. Confirm maps link / coords when GPS valid

### Dynamic contacts

1. Change primary/secondary in Flutter → wait SYNCED
2. Trigger SOS → new numbers only
3. Remove secondary → only primary receives

### Multi-device

1. Register 001 + 002, different students/guardians
2. Trigger each → independent SMS + alerts

## 14. Remaining hardware verification (must do on bench)

- [ ] Measure FS-MCore UART voltage (3.3 V vs 5 V)
- [ ] Confirm VIN polarity/current for your board revision
- [ ] Confirm whether PWRK/PEN pulse is required at cold boot
- [ ] Outdoor GPS TTFF with NEO-6M antenna
- [ ] Carrier SMS delivery (Smart/Globe/DITO) with live SIM
- [ ] EI score validation after MAX4466 retrain
- [ ] Long soak: LTE + ADC mic coexistence (CPU timing)

---

**Final goal check:** Device 002 firmware is ready to flash and register beside Device 001. Physical electrical validation and EI retrain remain mandatory before production use.
