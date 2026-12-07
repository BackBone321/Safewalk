# SafeWalk Voice SOS — Hardware Recommendations

_Last updated: December 6, 2026_

These recommendations align with the existing LilyGO T-A7670 prototype in
`firmware/brain_lilygo_t_a7670/`. **Do not change pin assignments** without
re-validating the current wiring and Edge Impulse model.

## Current prototype (as-built)

| Area | Current choice |
|---|---|
| Board | LilyGO T-A7670 (ESP32 + A7670 LTE modem) |
| Mic | INMP441 I2S MEMS microphone |
| Voice path | On-device Edge Impulse keyword spotting (`HELP`) |
| Backup SOS | Physical button + student app SOS |
| GPS | Modem GNSS with bounded SOS fix wait (≤8s) |
| SMS | Cellular `AT+CMGS` to guardian phones |

## Recommended hardware table

| Component | Recommended specification | Purpose | Expected benefit | Compatibility with existing prototype |
|---|---|---|---|---|
| MCU / modem board | LilyGO T-A7670 V3 (keep) or ESP32-S3 + separate LTE if redesigning | Run keyword model + GPS/SMS | Proven stack; cellular SMS without phone app | **Keep current board** for demos |
| Microphone | INMP441 (I2S), 16 kHz capable, SNR ≥ 64 dB | Capture spoken HELP | Lower false rejects in noisy halls | Drop-in with existing I2S wiring |
| Mic placement | Away from modem antenna / speaker; foam windscreen | Reduce LTE / wind noise | Faster, cleaner keyword scores | Mechanical only; no firmware pin change |
| Sample rate | Match Edge Impulse training rate (8 or 16 kHz) | Classifier accuracy | Avoid resampling artifacts / delay | Already enforced via `EI_CLASSIFIER_FREQUENCY` |
| Keyword model | On-device EI HELP; confirm window ≤3.5s, 2-hit or instant ≥0.80 | Voice SOS without cloud round-trip | Sub-second detect → latch → SMS | Current firmware path |
| Cloud Speech | Optional post-alert verify only | Reduce false alarms after SMS | Does not block first alert | Existing Cloud Function |
| GPS antenna | Active GNSS antenna with clear sky view | Faster SOS fix | Better lat/lng in first SMS | Modem GNSS port |
| Power | Stable 5V / 2A supply or 3.7V LiPo ≥2000 mAh | Avoid brownouts during LTE TX | Prevents reboot mid-SOS | Existing power design |
| Enclosure | Rigid case; mic port open; button accessible | Field durability | Fewer accidental presses + clearer audio | Mechanical |
| Backup trigger | Physical SOS button (already present) | Manual emergency when voice fails | Meets “backup manual SOS” requirement | Keep |

## Delay causes reviewed

1. **Confirm window / quiet re-arm** — intentional anti-duplicate logic (keep ≥20s cooldown).
2. **GPS fix wait** — capped at 8s so SMS is not blocked forever.
3. **Cloud Speech** — must remain **after** alert broadcast (already implemented).
4. **Mic quality / noise** — largest real-world accuracy factor; prefer INMP441 + placement.
5. **Network** — LTE attach/SMS submission; keep Firestore write parallel to SMS.

## Firmware tuning already in tree

- HELP-only trigger (TABANG disabled for SOS)
- Instant lock on strong HELP score (~0.80)
- Confirm window 3.5s for softer scores
- Voice cooldown 20s + quiet streak before re-arm
- Button SOS independent of voice latch
