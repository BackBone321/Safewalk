# Record INMP441 audio for Edge Impulse (no device connect needed)

Use the LilyGO + INMP441 as the microphone. Save WAVs on your PC, then upload them in Edge Impulse Studio.

## 1. Flash firmware (once)

Use the Safewalk firmware that includes `REC` serial capture, then close **Serial Monitor**.

## 2. Install Python dependency

```bash
pip install pyserial
```

## 3. Record clips

```bash
cd c:\Desktop\Safewalk\tools

python record_inmp441_wav.py --port COM4 --label help --count 20
python record_inmp441_wav.py --port COM4 --label tabang --count 20
python record_inmp441_wav.py --port COM4 --label noise --count 40
```

Each clip is **2.0 seconds @ 16 kHz** (same window as your model).

Files land in:

```text
tools/ei_dataset/help/*.wav
tools/ei_dataset/tabang/*.wav
tools/ei_dataset/noise/*.wav
```

## 4. Upload to Edge Impulse

1. Open your project → **Data acquisition** → **Upload data**
2. Upload the WAVs
3. Set labels to match the project: `help`, `Tabang`, `Noise`
4. **Train** → **Deployment** → Arduino library → install → flash again

## Tips

- Hold your mouth close to the INMP441
- Record in the same room you will demo in
- Add Noise clips with fans, talking far away, silence, footsteps
- Do **not** leave Arduino Serial Monitor open while the Python script runs
