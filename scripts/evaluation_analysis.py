import csv
import json
import math
import sys
from html import escape
from pathlib import Path
from urllib.parse import quote


# SimApp v6.0.8 uses the same field order in its CSV and SIM_TRACE_LOG messages.
FIELDS = (
    'episode', 'steps', 'X', 'Y', 'yaw', 'steer', 'throttle', 'action', 'reward',
    'done', 'all_wheels_on_track', 'progress', 'closest_waypoint', 'track_len',
    'tstamp', 'episode_status', 'pause_duration', 'obstacle_crash_counter', 'wall_clock',
)


def read_steps(file):
    with file.open(encoding='utf-8', errors='replace') as source:
        for line in source:
            trace = line.strip()
            if file.suffix == '.log':
                _, marker, trace = trace.partition('SIM_TRACE_LOG:')
                if not marker:
                    continue
            # Continuous actions can contain commas inside the action field.
            prefix = trace.split(',', 7)
            if len(prefix) != 8:
                continue
            suffix = prefix.pop().rsplit(',', len(FIELDS) - 8)
            if len(suffix) != len(FIELDS) - 7:
                continue
            row = dict(zip(FIELDS, prefix + suffix))
            try:
                int(row['episode'])
                int(row['steps'])
                numbers = [float(row[field]) for field in ('X', 'Y', 'reward', 'steer', 'throttle', 'progress')]
            except ValueError:
                continue
            if all(map(math.isfinite, numbers)):
                yield row


def main():
    directory = Path(sys.argv[1])
    native_traces = sorted(directory.glob('evaluation-*/evaluation-simtrace/*.csv'))
    rows = [row for file in native_traces for row in read_steps(file)]
    worker_log = directory / 'robomaker.log'
    if not rows and worker_log.is_file():
        rows = list(read_steps(worker_log))

    episodes = {}
    if rows:
        with (directory / 'steps.csv').open('w', encoding='utf-8', newline='') as csv_file:
            writer = csv.DictWriter(csv_file, fieldnames=FIELDS)
            writer.writeheader()
            writer.writerows(rows)
        for row in rows:
            episodes.setdefault(int(row['episode']), []).append({
                'step': int(row['steps']), 'x': float(row['X']), 'y': float(row['Y']),
                'reward': float(row['reward']), 'steering': float(row['steer']),
                'throttle': float(row['throttle']), 'progress': float(row['progress']),
                'action': row['action'], 'status': row['episode_status'],
            })
    else:
        print('::warning::No per-step SimApp records were found.')

    views = {'camera-pip': '画中画', 'camera-45degree': '跟车', 'camera-topview': '俯视'}
    videos = []
    for video in sorted((directory / 'mp4').rglob('*.mp4')):
        if video.stat().st_size == 0:
            continue
        label = escape(views.get(video.parent.name, video.name))
        path = quote(video.relative_to(directory).as_posix())
        videos.append(f'<li><a href="{path}">{label} · MP4</a></li>')
    if not episodes and not videos:
        return

    data = json.dumps(list(episodes.values()), separators=(',', ':')).replace('<', r'\u003c')
    template = Path(__file__).with_name('evaluation_analysis.html').read_text(encoding='utf-8')
    csv_link = '<a href="steps.csv" download>下载逐步 CSV</a>' if rows else ''
    log_link = '<a href="robomaker.log" download>下载 Robomaker 日志</a>' if worker_log.is_file() else ''
    page = template.replace('<!--DOWNLOADS-->', ' '.join((csv_link, log_link)))
    page = page.replace('<!--VIDEOS-->', ''.join(videos))
    page = page.replace('<!--STEPS-->', data)
    (directory / 'analysis.html').write_text(page, encoding='utf-8')


if __name__ == '__main__':
    main()
