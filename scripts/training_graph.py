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
    model_dir, report_dir = map(Path, sys.argv[1:])
    metrics = model_dir / 'metrics' / 'TrainingMetrics.json'
    if not metrics.is_file():
        print('No TrainingMetrics.json was exported. The training chart is unavailable.')
        return

    checkpoint_index = model_dir / 'model' / 'deepracer_checkpoints.json'
    best_time = float('-inf')
    if checkpoint_index.is_file():
        best = json.loads(checkpoint_index.read_text(encoding='utf-8')).get('best_checkpoint') or {}
        if best.get('name') and isinstance(best.get('time_stamp'), (int, float)):
            best_time = round(best['time_stamp'] * 1000)

    points = summarize(json.loads(metrics.read_text(encoding='utf-8'))['metrics'], best_time)
    if not points:
        print('No completed training episodes were available for the chart.')
        return

    with (report_dir / 'training-metrics.csv').open('w', encoding='utf-8', newline='') as output:
        writer = csv.DictWriter(output, fieldnames=list(points[0]))
        writer.writeheader()
        writer.writerows(points)

    template = Path(__file__).with_name('training_graph.html').read_text(encoding='utf-8')
    (report_dir / 'training-graph.html').write_text(
        template.replace('<!--TRAINING_POINTS-->', json.dumps(points, allow_nan=False)),
        encoding='utf-8',
    )


if __name__ == '__main__':
    main()
