# Practice data and calibration

Keep plans, game footage, controller logs, replays, and fitted weights under the ignored `data/` directory. Each replay needs Python 3.9+, FFmpeg, and the macOS extractor built by the replay script. Use the HUD preset and speed units visible in that recording.

From the repository root, prepare one replay per drive. Choose a new destination each time.

```sh
mkdir -p data/replays
bash scripts/replay-modules.sh data/first.mp4 data/replays/first km/h reference-video2-v1
bash scripts/replay-modules.sh data/repeat.mp4 data/replays/repeat mph motorfest-standard-v1
```

Save a plan as `data/plan.json`. Paths are relative to the plan. Use the same drive ID for every cut of an original session. The second recording below must be an independent drive that has never been used for tuning. The two existing development recordings both belong in training.

```json
[
  {"drive":"session-01","split":"train","video":"first.mp4","replay":"replays/first"},
  {"drive":"session-02","split":"holdout","video":"repeat.mp4","replay":"replays/repeat"}
]
```

For a drive with recorded controls, add an optional `"inputs":"first.csv"` field to the corresponding entry. The CSV header is `time,steering,brake,throttle`. Time is increasing video time in seconds starting from the same origin as the recording. Use signed steering from −1 (left) to 1 (right), and normalized brake and throttle from 0 to 1. Only real synchronized inputs qualify. Missing inputs stay missing. A speed drop alone cannot identify the pedal used.

```sh
python3 Training/practice/prepare.py data/plan.json data/practice-v1
python3 Training/practice/train.py --dataset data/practice-v1 -o data/PracticeModel.json
```

Preparation checks the source digest, replay schema, row count and recording-level split assignment before writing the final index. Each split contains a 10 Hz timeline with gaps. Observations are aligned to the source frame. The closest input within 40 ms is kept per tick. The training split also gets a 160 × 90 RGB stream at one frame per second. If preparation fails, choose a new output folder. Training only opens indexed training traces and rejects an existing output file.

The app can import the resulting JSON under **Vehicle coaching**. Restart the app after importing. The optional offlineController table is for offline review only. It estimates average controls half a second ahead from speed, curvature and speed trend, and omits bins with fewer than 20 labels. It cannot direct live coaching. The road and motion estimates remain weak video labels. Reserve human-reviewed annotations for evaluation. Keep the holdout sealed until the model and thresholds are frozen.
