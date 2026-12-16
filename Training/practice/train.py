"""Fit weak pixel classifiers and a one-second empirical motion forecast.
Inputs are exclusively training sessions. Keep evaluation sessions outside this directory.
"""
import argparse
import json
from collections import defaultdict
from pathlib import Path
if __package__:
    from .prepare import digest
else:
    from prepare import digest

W, H = 160, 90
pixels = [[0] * 3 for _ in range(256)]
motion = defaultdict(list)
controller = defaultdict(list)


def edge(points, y):
    for a, b in zip(points, points[1:]):
        if (a['y'] - y) * (b['y'] - y) <= 0 and a['y'] != b['y']:
            return a['x'] + (b['x'] - a['x']) * (y - a['y']) / (b['y'] - a['y'])


def label(image, road):
    surface = road.get('surface') or {}
    for row in range(40, 70, 2):
        y = (row + .5) / H
        left, right = [edge(surface.get(side, []), y) for side in ('left', 'right')]
        lines = [edge(m['points'], y) for m in road.get('markings', [])]
        for col in range(8, W - 8):
            x = (col + .5) / W
            if y > .5 and .31 < x < .69:
                continue
            i = 3 * (row * W + col)
            r, g, b = image[i:i + 3]
            luma = (r + g * 2 + b) // 4
            contrast = abs(g - (image[i - 5] + image[i + 7]) // 2)
            k = (luma // 32) * 32 + min(3, (max(r,g,b)-min(r,g,b)) // 20) * 8 + min(7, contrast // 10)
            if any(u is not None and abs(x-u) < .007 for u in lines) and contrast >= 15:
                pixels[k][2] += 1
            elif left is not None and right is not None and right-left > .1:
                if left + .025 < x < right - .025:
                    pixels[k][1] += 1
                elif x < left - .04 or x > right + .04:
                    pixels[k][0] += 1


def ingest(path):
    frames, controls = {}, {}
    with path.open() as stream:
        for line in stream:
            data = json.loads(line)
            row = data['row']
            speed = row['observations'].get('speed', {})
            v = None
            if speed.get('state') == 'fresh' and speed.get('units') in ('mph', 'km/h'):
                v = speed['value']['number'] * (0.44704 if speed['units'] == 'mph' else 1 / 3.6)
            tick = round(row['time'] * 10)
            frames[tick] = (v, data['roads']['edges'])
            if 'recordedInputs' in data:
                controls[tick] = data['recordedInputs']
    for t, (v, road) in frames.items():
        # Offline half-second control targets require measured inputs. Future
        # speed, road and controls are never features for the current prediction.
        past = frames.get(t - 5, (None, {}))[0]
        target = controls.get(t + 5)
        bend = road.get('curvature')
        if (target and v is not None and past is not None and bend is not None
                and v >= 3 and abs(v-past) <= 7):
            speed_bin = min(5, int(v / 10))
            bend_bin = max(-4, min(4, round(bend / .004)))
            trend = int(v-past > .75) - int(v-past < -.75)
            controller[(speed_bin, bend_bin, trend)].append(target)
        future, next_road = frames.get(t + 10, (None, {}))
        c, c1 = road.get('curvature'), next_road.get('curvature')
        if None in (v, future, c, c1) or v < 3 or abs(future-v) > 14:
            continue
        key = str(min(5, int(v/10)) * 9 + max(-4, min(4, round(c/.004))) + 4)
        motion[key].append((future-v, c1))
    with path.with_suffix('.rgb').open('rb') as raw:
        t = 5
        while image := raw.read(W*H*3):
            if len(image) != W*H*3:
                raise ValueError('Incomplete RGB frame')
            if t in frames:
                label(image, frames[t][1])
            t += 10


def fit():
    parser = argparse.ArgumentParser()
    parser.add_argument('sessions', type=Path, nargs='*')
    parser.add_argument('--dataset', type=Path, help='Complete dataset from prepare.py')
    parser.add_argument('-o', type=Path, required=True)
    args = parser.parse_args()
    if bool(args.sessions) == bool(args.dataset):
        parser.error('Choose either a prepared dataset or legacy training capture files')
    if args.dataset:
        index = json.loads((args.dataset / 'index.json').read_text())
        args.sessions = [args.dataset / 'train' / ('capture-' + r['sha256'] + '.jsonl')
                         for r in index if r['split'] == 'train']
    if not args.sessions:
        parser.error('No training sessions')
    seen = set()
    for session in args.sessions:
        session = session.resolve()
        if session in seen or session.parent.name in ('validation', 'holdout'):
            parser.error('Duplicate or reserved session')
        seen.add(session)
        if args.dataset:
            if session.parent != (args.dataset.resolve() / 'train'):
                parser.error('Invalid capture path')
            if not any(r['split'] == 'train' and r['traceSHA256'] == digest(session)
                       for r in index if 'capture-' + r['sha256'] + '.jsonl' == session.name):
                parser.error('Trace does not match its dataset index')
        ingest(session)
    stats = {}
    for k, values in motion.items():
        n = len(values)
        if n >= 20:
            stats[k] = [n, round(sum(a < -1.5 for a,c in values)/n, 4),
                        round(sum(a > 1.5 for a,c in values)/n, 4),
                        round(sum(c for a,c in values)/n, 6)]
    if not stats or not all(map(sum, zip(*pixels))):
        raise ValueError('No usable motion or missing pixel class')
    model = dict(version=1, sessions=len(args.sessions), pixels=pixels, motion=stats)
    estimates = {}
    for bins, targets in controller.items():
        if len(targets) < 20:
            continue
        cell = {'samples': len(targets)}
        for name in ('steering', 'brake', 'throttle'):
            cell[name] = round(sum(v[name] for v in targets) / len(targets), 5)
        estimates[','.join(map(str, bins))] = cell
    if estimates:
        model['offlineController'] = dict(horizonSeconds=.5, bins=estimates)
    with args.o.open('x') as out:
        json.dump(model, out, sort_keys=True, indent=1, allow_nan=False)
        out.write('\n')


if __name__ == '__main__':
    fit()
