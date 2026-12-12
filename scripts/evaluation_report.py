import json
import sys
from pathlib import Path


def main():
    directory, track, run_id, attempt, requested = sys.argv[1:]
    expected = int(requested)
    print('## DeepRacer 模型评估\n')
    print(f'赛道 `{track}` · 来源训练 `{run_id}`（第 {attempt} 次尝试） · 最近检查点\n')

    files = sorted(Path(directory).glob('metrics/evaluation/evaluation-*.json'))
    if not files:
        print('评估没有生成逐次指标。请查看 Evaluate model 日志。')
        return 1

    raw_records = json.loads(files[-1].read_text(encoding='utf-8'))['metrics']
    # A timeout can be recorded both at the final step and at the episode boundary.
    records_by_time = {(row['start_time'], row['metric_time']): row for row in raw_records}
    records = list(records_by_time.values())
    completed = [row for row in records if row['completion_percentage'] >= 100]
    print(f'已记录 **{len(records)} / {expected}** 次试跑，其中 **{len(completed)}** 次完赛。\n')
    if completed:
        lap_times = [row['elapsed_time_in_milliseconds'] / 1000 for row in completed]
        print(f'最快完赛 **{min(lap_times):.3f} 秒**，平均完赛 **{sum(lap_times) / len(lap_times):.3f} 秒**。\n')
    print('| 试跑 | 完成度 | 用时（秒） | 冲出赛道 | 碰撞 | 状态 |')
    print('| ---: | ---: | ---: | ---: | ---: | --- |')
    for trial, row in enumerate(records, start=1):
        # SimApp's trial field counts completed laps, so use the position in the log.
        progress = row['completion_percentage']
        seconds = row['elapsed_time_in_milliseconds'] / 1000
        print(f"| {trial} | {progress}% | {seconds:.3f} | {row['off_track_count']} | "
              f"{row['crash_count']} | {row['episode_status']} |")

    if len(records) != expected:
        print('\n评估结果不完整。请查看 Evaluate model 日志。')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
