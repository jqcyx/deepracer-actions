# DeepRacer 在线训练

在 GitHub Actions 页面启动 AWS DeepRacer 仿真训练、查看实时日志、下载检查点并发起续训。工作流使用 GitHub 托管的 Ubuntu 24.04 CPU 运行器，调用 [deepracer-for-cloud](https://github.com/aws-deepracer-community/deepracer-for-cloud/tree/94294dd70cd18c0ff22cb116b2107f8d5983241a) 启动 Docker Compose，使用运行器内的 MinIO 存放训练文件。无需 AWS 账户或 GitHub Secrets。

## 启动第一轮训练

1. 创建一个启用了 GitHub Actions 的仓库，把本目录的文件提交到默认分支。确保 `.github/workflows/train.yml` 位于仓库根目录下的 `.github/workflows/`，并一并提交 `scripts/` 和 `config/`。
2. 进入 **Actions → DeepRacer Training → Run workflow**。首次可以保留 `track = reinvent_base` 和 `minutes = 30`，将 `resume_run_id` 留空。
3. 打开这次运行的 **Run training** 步骤查看 SageMaker Local 日志。计时从训练容器启动后开始，镜像拉取和环境初始化另计。
4. 时间到或训练自然结束后，在运行详情页的 **Artifacts** 下载结果。若需要立即停止，可以使用 **Cancel workflow**。手动取消、强制终止或运行器中断可能使导出步骤来不及执行。

| 输入 | 含义 |
| --- | --- |
| `minutes` | 训练时长，10–300 的整数，默认 30。 |
| `track` | [SimApp v6.0.8 赛道 ID](https://github.com/aws-deepracer-community/deepracer-simapp/tree/v6.0.8/bundle/worlds)，例如 `reinvent_base`。填写文件名去掉 `.world` 后缀。 |
| `resume_run_id` | 同一仓库中已有模型产物的运行 ID。运行详情链接 `/actions/runs/123456789` 的 ID 为 `123456789`。 |
| `resume_attempt` | 来源运行的尝试序号。初次运行用 `1`，重跑后使用来源模型产物名最后一段数字。 |

## 修改配置和续训

- `config/reward_function.py` 提供适用于计时赛的居中行驶奖励示例。
- `config/hyperparameters.json` 提供 PPO 超参数。每个训练批次的回合数由 `num_episodes_between_training` 控制。
- `config/model_metadata.json` 定义传感器、动作空间和网络结构。续训时保持它与来源模型一致，并在 **Run workflow** 表单填入来源的 `resume_run_id` 和 `resume_attempt`。新运行会从来源的最近检查点加载权重，并生成独立产物。

## 下载与排查

- **`deepracer-model-<run-id>-<attempt>`** 包含 MinIO 模型前缀下的检查点及相关文件，保留 14 天。运行摘要也会给出下载链接和续训参数。
- **`deepracer-logs-<run-id>-<attempt>`** 包含容器日志、训练配置和已生成的指标，保留 14 天。出现 `No complete training checkpoint was exported` 时，检查训练日志及指标，确认是否完成了训练批次。需要时可增加训练时长后再跑一次。
- 默认配置使用单个 CPU 仿真 worker，吞吐量取决于仓库可用的运行器规格。运行时长和产物存储受 [GitHub Actions 额度与计费](https://docs.github.com/en/billing/concepts/product-billing/github-actions) 约束。
