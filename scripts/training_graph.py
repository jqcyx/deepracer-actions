import csv
import json
import sys
from pathlib import Path
from statistics import mean


def summarize(records, best_time):
    iterations = []
    training, evaluation = [], []
    best_iteration = None

    def finish_iteration():
        if training:
            iterations.append({
                'iteration': len(iterations) + 1,
                'training_reward': mean(row['reward_score'] for row in training),
                'training_completion': mean(row['completion_percentage'] for row in training),
                'evaluation_completion': mean(row['completion_percentage'] for row in evaluation) if evaluation else None,
                'best': False,
            })

    for row in records:
        if row['phase'] == 'training':
            if evaluation:
                finish_iteration()
                training, evaluation = [], []
            training.append(row)
        elif row['phase'] == 'evaluation' and training:
            evaluation.append(row)
            # The checkpoint picker records its simulation timestamp on the phase change.
            # Only anchor the marker when that timestamp falls at the evaluation boundary.
            if abs(row['metric_time'] - best_time) <= 1:
                best_iteration = len(iterations) + 1
    finish_iteration()

    for point in iterations:
        point['best'] = point['iteration'] == best_iteration
    return iterations


def main():
    model_dir, report_dir = map(Path, sys.argv[1:3])
    live = sys.argv[3:] == ['--live']
    metrics = model_dir / 'metrics' / 'TrainingMetrics.json'
    if not metrics.is_file():
        if not live:
            print('No TrainingMetrics.json was exported. The training chart is unavailable.')
            return
        points = []
    else:
        points = read_points(metrics, model_dir / 'model' / 'deepracer_checkpoints.json')

    template = Path(__file__).with_name('training_graph.html')
    if live:
        page = report_dir / 'index.html'
        if not page.exists():
            html = template.read_text(encoding='utf-8').replace('<!--TRAINING_POINTS-->', '[]')
            page.write_text(html.replace('<main>', '<main data-live>'), encoding='utf-8')
        temporary = report_dir / 'points.json.tmp'
        temporary.write_text(json.dumps(points, allow_nan=False), encoding='utf-8')
        temporary.replace(report_dir / 'points.json')
        return

    if not points:
        print('No completed training episodes were available for the chart.')
        return

    with (report_dir / 'training-metrics.csv').open('w', encoding='utf-8', newline='') as output:
        writer = csv.DictWriter(output, fieldnames=list(points[0]))
        writer.writeheader()
        writer.writerows(points)

    (report_dir / 'training-graph.html').write_text(
        template.read_text(encoding='utf-8').replace('<!--TRAINING_POINTS-->', json.dumps(points, allow_nan=False)),
        encoding='utf-8',
    )


def read_points(metrics, checkpoint_index):
    best_time = float('-inf')
    if checkpoint_index.is_file():
        best = json.loads(checkpoint_index.read_text(encoding='utf-8')).get('best_checkpoint') or {}
        if best.get('name') and isinstance(best.get('time_stamp'), (int, float)):
            best_time = round(best['time_stamp'] * 1000)

    return summarize(json.loads(metrics.read_text(encoding='utf-8'))['metrics'], best_time)


if __name__ == '__main__':
    main()
