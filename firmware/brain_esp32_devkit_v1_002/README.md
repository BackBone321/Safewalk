# Safewalk Device 002 — ESP32 DevKit V1 (30-pin)

Independent second tracker. **Do not flash this onto Device 001** (LilyGO T-A7670 + INMP441).

Migrated from Seeed XIAO ESP32-C3 → **ESP32 DevKit V1 / ESP32-WROOM-32**.

| Field | Value |
|-------|--------|
| `DEVICE_ID` | `safewalk_device_002` |
| MCU | ESP32 DevKit V1 (30-pin), ESP32-WROOM-32 |
| Mic | MAX4466 (analog ADC @ 16 kHz on GPIO34) |
| GPS | GY-GPS6MV2 / u-blox NEO-6M |
| Modem | FS-MCore-A7670C |
| SOS | Momentary button GPIO27→GND + voice HELP/TABANG |
| Firebase | Same project `safe-walk1`, document `devices/safewalk_device_002` |

## Pin map (ESP32 DevKit V1)

| Function | ESP32 GPIO | Notes |
|----------|------------|--------|
| MAX4466 OUT | **34** | ADC1_CH6, input-only |
| MAX4466 VCC | 3V3 | |
| MAX4466 GND | GND | Common ground |
| SOS button | **27** | INPUT_PULLUP → GND |
| GPS TX → ESP RX | **16** | UART2 RX |
| GPS RX ← ESP TX | **17** | UART2 TX (optional if RX-only) |
| GPS VCC | Compatible supply | Per breakout (often 3.3/5 V) |
| GPS GND | GND | |
| A7670 TX → ESP RX | **25** | UART1 RX |
| A7670 RX ← ESP TX | **26** | UART1 TX |
| A7670 GND | GND | Mandatory |
| A7670 VIN | **Dedicated 5–16 V** | **Never** from ESP32 3V3 |

```cpp
#define MIC_PIN 34
#define SOS_BUTTON_PIN 27
#define GPS_RX_PIN 16
#define GPS_TX_PIN 17
#define MODEM_RX_PIN 25
#define MODEM_TX_PIN 26
```

### Electrical notes

1. GPIO34 is input-only (no OUTPUT / no internal pull) — correct for MAX4466 OUT.
2. ADC1 (GPIO34) is preferred over ADC2 when Wi-Fi/radio is active.
3. Confirm FS-MCore UART is **3.3 V** logic; level-shift if 5 V.
4. Modem needs a stiff dedicated VIN supply (LTE current peaks). Common GND with ESP32.
5. Optional: set `BOARD_PWRKEY` to a free GPIO wired to PWRK/PEN if the modem does not auto-boot.

## Arduino IDE

1. Board: **ESP32 Dev Module**
2. Upload Speed: 115200 (or 921600 if stable)
3. Install library ZIP: `safewalk-voice-help` (same EI export as Device 001)
4. Open / flash `brain_esp32_devkit_v1_002.ino`

## UART

| Port | Role | Baud | Pins |
|------|------|------|------|
| `Serial` | USB debug | 115200 | USB-UART |
| `HardwareSerial(1)` modem | A7670 AT/SMS/HTTP | 115200 | RX25 / TX26 |
| `HardwareSerial(2)` GPS | NEO-6M NMEA | 9600 | RX16 / TX17 |

## Edge Impulse

Same contract as before: **16 kHz mono int16**. MAX4466 ADC path feeds the existing `safewalk-voice-help` model. Re-validate with `REC help|tabang|noise` on this hardware.

## Flutter / Firebase

No app change required. Register/use `safewalk_device_002` as before. Device 001 remains independent.
