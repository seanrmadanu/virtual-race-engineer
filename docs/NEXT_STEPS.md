# Racing Trainer delivery order

Task numbers refer to the original 42-item plan. Keep build results separate from gameplay evidence. Review the branch build in GitHub Actions before using a new app package.

| Order | Work | Next acceptance evidence |
|---|---|---|
| 1 | Release and shared analysis (01–03) | Confirm the macOS build downloads, opens and plays a selected file. Compare live and recorded frame processing on the same input. |
| 2 | Continuous guidance (04–13, 41) | Record guidance coverage, gaps, processing latency and memory on marked and unmarked roads in both camera modes. Check off-route warning onset and recovery. |
| 3 | Turn accuracy and HUD (27, 29–32, 36–38) | Review recommended wheel direction, peak angle, return to center, voice timing and chicanes against independently marked turn windows. |
| 4 | Vehicle and pace adaptation (14–19, 25–26, 34–35) | Switch vehicles and tunes, relaunch, confirm settings survive, then compare early and late braking cues across repeated clean approaches. |
| 5 | Independent data and model work (20–24, 28, 33) | Collect unseen drives, review human labels and align real controller inputs. Verify understeer and oversteer only with independent vehicle-motion evidence. |
| 6 | Final validation (39, 40, 42) | Run unseen tracks and conditions, a live capture-card session and the full regression suite. Record a new demo from the selected release. |

## When gameplay validation resumes

- Open the **Session** panel and enable **Vehicle coaching → Guidance stats in session panel**. Coverage uses confirmed moving samples. A gap lasts at least half a second. The p95 metric measures map processing only. Capture-card and display delay require separate timing measurements.
- Review the black RX-7 recording around **06:26**. Mark the first sustained departure and the first frame back on route. Check the banner, steering suppression, optional voice alert and recovery. A missing waypoint alone must not trigger a wrong-way warning.
- Select **Line** or **Balanced** on an unmarked stretch. The white center guide needs two visible road edges. It must disappear with insufficient evidence. A center-only fallback cannot justify a brake cue.
- Confirm speed units for each new source. Select the car and tune, enable observation, then compare multiple left and right turns. Personalized lead time uses recent isolated corners for that car and tune. A lane offset is a visual proxy and does not establish tire slip.
- Keep both original training recordings in development. Follow the [private dataset guide](../Training/practice/README.md) for separate evaluation drives and optional measured controls.

## Playback diagnostics when native decoding fails

With Xcode and FFmpeg installed, run from the repository root on a 16:9 recording. Save the output locally.

```sh
mkdir -p data
scripts/check-raw-guidance.sh data/gameplay.mp4 371 34 reference-video2-v1 km/h > data/turn.csv
```

This sends 10 decoded frames per second through the app analyzer. It checks direction consistency and warning suppression, and simulates six wheel animation ticks between frames at the default range. The degree increments describe the simulated wheel, not measured display frames or the driver's physical wheel. Timestamps are sample positions relative to the requested start. The summary distinguishes visible speed digits from trusted coaching speed. Zero trusted samples means braking could not be evaluated. Even with trusted samples, brake timing requires independent labels. Use the native player separately to check the file picker, actual presentation and audio.
