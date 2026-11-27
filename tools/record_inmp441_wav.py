#!/usr/bin/env python3
"""
Record training WAVs from Safewalk LilyGO + INMP441 over USB Serial.

The board streams the same 16 kHz / 2.0 s window the Edge Impulse model uses.
Upload the saved .wav files into Edge Impulse Studio (Data acquisition → Upload).

Usage:
  pip install pyserial
  python record_inmp441_wav.py --port COM4 --label help --count 20
  python record_inmp441_wav.py --port COM4 --label tabang --count 20
  python record_inmp441_wav.py --port COM4 --label noise --count 30

Close Arduino Serial Monitor first (it locks the COM port).
"""

from __future__ import annotations

import argparse
import struct
import sys
import time
import wave
from datetime import datetime
from pathlib import Path

try:
    import serial
except ImportError:
    print("Install pyserial first:  pip install pyserial")
    sys.exit(1)


# CLI label -> (folder name, serial command word for the board)
LABELS = {
    "help": ("help", "help"),
    "tabang": ("tabang", "tabang"),
    "noise": ("noise", "noise"),
}


def write_wav(path: Path, samples: bytes, rate: int) -> None:
    if len(samples) < 2 or len(samples) % 2:
        raise ValueError(f"bad PCM size {len(samples)}")
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(samples)


def peak_abs(pcm: bytes) -> int:
    peak = 0
    for i in range(0, len(pcm), 2):
        v = abs(struct.unpack_from("<h", pcm, i)[0])
        if v > peak:
            peak = v
    return peak


def record_one(ser: serial.Serial, rec_cmd: str, out_path: Path, timeout_s: float = 45.0) -> None:
    """Send REC <label>, wait for START, read PCM only, then drain END text."""
    ser.reset_input_buffer()
    ser.write(f"REC {rec_cmd}\n".encode("ascii"))
    ser.flush()

    rate = 16000
    samples_needed = 32000
    deadline = time.time() + timeout_s

    while time.time() < deadline:
        line = ser.readline()
        if not line:
            continue
        text = line.decode("utf-8", errors="replace").strip()
        if text:
            print(text)
        if text.startswith("[REC] START"):
            parts = {
                p.split("=", 1)[0]: p.split("=", 1)[1]
                for p in text.replace("[REC] START", "").split()
                if "=" in p
            }
            rate = int(parts.get("rate", rate))
            samples_needed = int(parts.get("samples", samples_needed))
            break
    else:
        raise TimeoutError("Timed out waiting for [REC] START from the board")

    need_bytes = samples_needed * 2
    buf = bytearray()
    while len(buf) < need_bytes and time.time() < deadline:
        chunk = ser.read(min(4096, need_bytes - len(buf)))
        if chunk:
            buf.extend(chunk)

    if len(buf) < need_bytes:
        raise TimeoutError(f"Only got {len(buf)}/{need_bytes} PCM bytes")

    pcm = bytes(buf[:need_bytes])

    # Drain [REC] END / Done lines (ignore leftover binary framing)
    end_deadline = time.time() + 6.0
    while time.time() < end_deadline:
        line = ser.readline()
        if not line:
            if ser.in_waiting == 0:
                time.sleep(0.05)
                if ser.in_waiting == 0:
                    break
            continue
        text = line.decode("utf-8", errors="replace").strip()
        if not text:
            continue
        # Skip garbage if a text line still has binary noise
        if text.startswith("[REC]") or text.startswith("[VOICE]") or text.startswith("[I2S]"):
            print(text)
        if "[REC] Done" in text:
            break

    peak = peak_abs(pcm)
    print(f"[PC] peak={peak} samples={samples_needed} -> {out_path.name}")
    if peak < 200:
        print("[PC] WARNING: very quiet — hold closer to the INMP441 and record again.")

    write_wav(out_path, pcm, rate)


def main() -> int:
    ap = argparse.ArgumentParser(description="Record INMP441 WAVs from Safewalk LilyGO for Edge Impulse")
    ap.add_argument("--port", default="COM4", help="Serial port (default COM4)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--label", required=True, help="help | tabang | noise")
    ap.add_argument("--count", type=int, default=10, help="How many clips to record")
    ap.add_argument(
        "--out",
        default=str(Path(__file__).resolve().parent / "ei_dataset"),
        help="Output folder for WAV files",
    )
    ap.add_argument("--pause", type=float, default=1.0, help="Seconds between clips")
    args = ap.parse_args()

    key = args.label.strip().lower()
    if key not in LABELS:
        print(f"Unknown label '{args.label}'. Use: help, tabang, noise")
        return 2
    folder_name, rec_cmd = LABELS[key]

    out_dir = Path(args.out) / folder_name
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"Opening {args.port} @ {args.baud} ...")
    print("Close Arduino Serial Monitor first if the port is busy.")
    # Do not force download-boot: keep DTR/RTS inactive when opening.
    ser = serial.Serial()
    ser.port = args.port
    ser.baudrate = args.baud
    ser.timeout = 0.5
    ser.dtr = False
    ser.rts = False
    ser.open()
    time.sleep(1.0)
    print("Waiting for board voice engine (Listening / System Ready)...")
    ready_deadline = time.time() + 180.0
    while time.time() < ready_deadline:
        line = ser.readline()
        if not line:
            continue
        text = line.decode("utf-8", errors="replace").strip()
        if not text:
            continue
        if "Listening on the" in text or "System Ready" in text or "[REC]" in text:
            print(text)
        if "Listening on the" in text:
            break
    else:
        print("WARNING: Listening not seen yet — recordings may fail until boot finishes.")
    ser.reset_input_buffer()

    print()
    print(f"Recording {args.count} clip(s) label='{key}' into:")
    print(f"  {out_dir}")
    print("After Enter, wait for Speak NOW, then say the word clearly into the INMP441.")
    print()

    ok = 0
    try:
        for i in range(1, args.count + 1):
            input(f"[{i}/{args.count}] Press Enter when ready to record '{key}'... ")
            stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
            path = out_dir / f"{folder_name}_{stamp}_{i:03d}.wav"
            try:
                record_one(ser, rec_cmd, path)
                ok += 1
            except Exception as exc:
                print(f"[PC] Failed clip {i}: {exc}")
            if i < args.count:
                time.sleep(args.pause)
    finally:
        ser.close()

    print()
    print(f"Saved {ok}/{args.count} WAV file(s) under {out_dir}")
    print("Next: Edge Impulse → Data acquisition → Upload data → select these WAVs → set label → Train.")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
