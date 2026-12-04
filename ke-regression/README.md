# ke-regression — KE 贯通回归流水线（B 流水线）

样例仓每次有动静，或 KE 出了新版本，这条线就把两个仓库（`abnk-system` 与
`amazingbank/fineract`）导入 KE 服务并交出产物。它住在本仓里、和样例一起维护，
不依赖 KE 团队的机器。

> 本仓是公开仓：仓库与运行日志都是公开的。**不要把任何密钥写进本目录的文件。**
> 凭证只经仓库 secret 以环境变量传入（`KE_API_KEY`、`KE_SERVER_URL`——独立租户
> `abnk-ci` 的最小权限 member 密钥与服务地址）。

## 文件

| 文件 | 作用 |
| --- | --- |
| `../.github/workflows/ke-chain-regression.yml` | 工作流：手动触发（`workflow_dispatch`，输入 `cli_version`） |
| `scripts/install-cli.sh` | 安装 KE CLI（自 `asdm-ke-index/scripts/install-cli.sh` 复制；版本锚点由第二个参数给定） |
| `scripts/import-two-repos.sh` | 按锁文件检出两仓到聚合根目录并执行聚合导入，产出回归报告 |
| `repos.lock.json` | 两仓的固定提交与导入版本标签 |
| `README.md` | 本文件 |

## 流程

1. 检出本仓，安装 KE CLI（版本锚点 = `cli_version`，缺省 `0.3.12`；脚本断言
   manifest 版本与 `ke --version` 均等于锚点），把 CLI 的 `bin` 目录加入 `PATH`。
2. `import-two-repos.sh` 读 `repos.lock.json`，把每个仓 blobless clone 到
   `<聚合根>/<name>` 并检出锁定提交（保留 `.git`——聚合根第一层每个带 `.git` 的
   子目录各算一仓）。聚合根放在 `$RUNNER_TEMP` 下，不放在工作流检出目录里。
3. 执行 `ke --mode server --url "$KE_SERVER_URL" --token "$KE_API_KEY" import start
   --repo "<聚合根>" --commit "<版本标签>"`。`--commit` 只是版本标签，不是检出。
4. 以输出末尾 summary 的 `.status == "completed"` 判定导入成功（`ok` 字段对
   `skipped` 也为 true，退出码对 `skipped` 也为 0，都不足以证明本次真的导入了）。
5. 上传产物（保留 14 天）。

## 产物

| 文件 | 内容 |
| --- | --- |
| `ke-regression-report.json` | 两仓的名称与提交、版本标签、`snapshotId`、`status`、对象/链接计数、执行时间 |
| `ke-import-summary.json` | `import start` 末尾的 summary JSON 原样 |
| `ke-import.log` | `import start` 全量输出（密钥已替换为 `***`） |
| `clone-<name>.log` | 各仓 clone 的 stderr |

## 导入结果：completed 与 skipped

导入脚本一律以 `import start` 末尾 summary 的 `status` 为准（`ok` 对 skipped 也是 true、
退出码对 skipped 也是 0，都不能单独作数）：

- `completed`：本次完成导入，作业成功；回归报告里 `import.reused` 为 `false`。
- `skipped` 且带 `snapshotId`：五元组幂等命中——同租户、同源、同版本标签、同分析器
  组合版本的快照已经在了，流水线沿用既有快照、本次未重新导入，作业同样成功；报告里
  `import.reused` 为 `true`，日志里有一行醒目的 NOTE。同一版 CLI、同一标签的重复触发
  必然是这种结果，属预期。
- 其余状态（`failed` 等）、`skipped` 但没有 `snapshotId`、或导入命令退出码非 0：失败。

导入不加 `--force`：`abnk-ci` 租户里的基线快照常驻，不由流水线原地重建；候选版本的
CLI 版本号变化后五元组不同，自然生成新快照，供对比段与基线比较。

## 更新锁定的提交

1. 在目标仓确认要钉住的提交（完整 40 位哈希）。
2. 修改 `repos.lock.json` 的 `commit`，并同步更新 `importLabel`
   （既定写法 `abnk-<abnk-system 短哈希 7 位>+<fineract 短哈希 10 位>`）。
3. 手动触发工作流验证。

## 后续扩展点

- **触发器**：工作流目前只有 `workflow_dispatch`；后续在 `on:` 处追加
  `workflow_run` / `repository_dispatch`。
- **对比与判定**：导入步骤之后的「Placeholder」步骤是接入点——在那里调用对比脚本、
  产出 `diff-report.json`。快照标识取 `steps.import.outputs.snapshot_id`，产物写到
  `$KE_REGRESSION_OUT_DIR` 即随同一产物包上传。

## 本地冒烟（只验脚本，不碰服务）

```bash
bash -n ke-regression/scripts/install-cli.sh ke-regression/scripts/import-two-repos.sh
jq -e '.repos | length' ke-regression/repos.lock.json
```
