"""Build a private practice dataset from replay-modules outputs and originals."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import subprocess


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            sha.update(chunk)
    return sha.hexdigest()


def inputs(path):
    """Optional synchronized recording. Never interpolate across missing ticks."""
    result = {}
    last = -1
    with path.open(newline='') as stream:
        for row in csv.DictReader(stream):
            t = float(row['time'])
            if not math.isfinite(t) or t < 0 or t <= last:
                raise ValueError('Controller timestamps must increase in video seconds')
            last = t
            values = {k: float(row[k]) for k in ('steering', 'brake', 'throttle')}
            if not all((-1 if k == 'steering' else 0) <= v <= 1 for k, v in values.items()):
                raise ValueError('Controller input outside normalized range')
            tick = round(10*t)
            delta = abs(t - tick/10)
            if delta <= 0.04 and delta < result.get(tick, (math.inf,))[0]:
                result[tick] = (delta, dict(time=t, **values))
    return {k: pair[1] for k, pair in result.items()}


def convert(directory, manifest, path, controls):
    # Replay rows use decision time. Recover the actual capture time of each
    # observation so an OCR delay cannot slide a label onto a later frame.
    ticks = {}
    count = 0
    with (directory / 'observations.jsonl').open() as stream:
        for line in stream:
            row = json.loads(line)
            count += 1
            for name in ('road', 'speed'):
                obs = row['modules'].get(name)
                if not obs or obs.get('sourceSessionID') != row['session']:
                    continue
                t = obs['capturedAt']
                if not 0 <= t <= obs['completedAt'] <= row['time'] + 1e-8:
                    continue
                if obs['state'] not in ('fresh', 'uncertain'):
                    continue
                tick = round(t*10)
                entry = ticks.setdefault(tick, {})
                value = obs.get('value') or {}
                if name == 'road' and value.get('road'):
                    entry['edges'] = value['road']
                if name == 'speed' and obs['state'] == 'fresh' and obs['confidence'] >= .30:
                    if obs.get('units') != manifest['unit'] or value.get('number') is None:
                        continue
                    entry['speed'] = obs
    if count != manifest['sampleCount'] or not ticks:
        raise ValueError('Incomplete replay or no observations')
    with path.open('x') as out:
        for tick, entry in sorted(ticks.items()):
            record = {'row': {'time': tick/10, 'observations': {'speed': entry.get('speed', {})}},
                      'roads': {'edges': entry.get('edges', {})}}
            if tick in controls:
                record['recordedInputs'] = controls[tick]
            out.write(json.dumps(record, allow_nan=False, separators=(',', ':')) + '\n')
    return len(ticks), len(ticks.keys() & controls.keys())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('plan', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    plan = json.loads(args.plan.read_text())
    root = args.plan.resolve().parent
    seen, groups, jobs = set(), {}, []
    for item in plan:
        split, group = item['split'], item['drive'].strip().casefold()
        if split not in ('train', 'validation', 'holdout') or not group:
            raise ValueError('Specify a split and original drive ID')
        if groups.setdefault(group, split) != split:
            raise ValueError('Fragments of a drive cannot cross splits')
        video, replay = root / item['video'], root / item['replay']
        manifest = json.loads((replay / 'manifest.json').read_text())
        sha = digest(video)
        if sha != manifest['sha256'] or sha in seen:
            raise ValueError('Recording mismatch or duplicate source')
        if manifest['schema'] != 'modular-observations-v1' or manifest['samplingHz'] != 10:
            raise ValueError('Expected a 10 Hz modular replay')
        if manifest['unit'] not in ('km/h', 'mph') or manifest['hudProfile'] == 'unconfirmed':
            raise ValueError('Replay needs a confirmed HUD and speed unit')
        seen.add(sha)
        jobs.append((item, video, replay, manifest))
    if not jobs:
        raise ValueError('Empty plan')
    args.output.mkdir(parents=True, exist_ok=False)
    records = []
    for item, video, replay, manifest in jobs:
        split, sha = item['split'], manifest['sha256']
        folder = args.output / split
        folder.mkdir(exist_ok=True)
        path = folder / ('capture-' + sha + '.jsonl')
        controls = inputs(root / item['inputs']) if item.get('inputs') else {}
        rows, matched = convert(replay, manifest, path, controls)
        if controls and not matched:
            raise ValueError('No controller timestamps aligned with the recording')
        if split == 'train':
            subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-n', '-i', str(video),
                            '-vf', 'fps=1:start_time=0,scale=160:90', '-pix_fmt', 'rgb24',
                            '-f', 'rawvideo', str(path.with_suffix('.rgb'))], check=True)
        records.append(dict(split=split, drive=item['drive'], sha256=sha, ticks=rows,
                            inputTicks=matched, pipeline=manifest['pipelineSHA256'],
                            labels='weak_video', traceSHA256=digest(path)))
    (args.output / 'index.json').write_text(json.dumps(records, indent=2)+'\n')


if __name__ == '__main__':
    main()
