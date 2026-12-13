# ke-regression — KE 贯通回归流水线（B 流水线）

样例仓每次有动静，或 KE 出了新版本，这条线就把两个仓库（`abnk-system` 与
`amazingbank/fineract`）导入 KE 服务，再把本次快照与生产基线快照对比、按预期清单
判定，交出产物。它住在本仓里、和样例一起维护，不依赖 KE 团队的机器。

> 本仓是公开仓：仓库与运行日志都是公开的。**不要把任何密钥写进本目录的文件。**
> 凭证只经仓库 secret 以环境变量传入（`KE_API_KEY`、`KE_SERVER_URL`——独立租户
> `abnk-ci` 的最小权限 member 密钥与服务地址；`KE_REPO_TOKEN`——对比段用的 Azure DevOps
> 只读令牌，见下文「对比与判定」）。

## 文件

| 文件 | 作用 |
| --- | --- |
| `../.github/workflows/ke-chain-regression.yml` | 工作流：手动触发（`workflow_dispatch`）、仓库事件（`repository_dispatch`，type `chain-regression`）或 A 流水线成功后的接力（`workflow_run`） |
| `scripts/install-cli.sh` | 安装 KE CLI（自 `asdm-ke-index/scripts/install-cli.sh` 复制；版本锚点由第二个参数给定） |
| `scripts/import-two-repos.sh` | 按锁文件检出两仓到聚合根目录并执行聚合导入（带 `--route-rules`），产出回归报告 |
| `aos-gateway-routes.json` | 人工路由规则：调用路径经网关改写后与后端接口路径的对应关系（`abnk-system` → `fineract` 两条规则，见「路由规则」） |
| `scripts/checkout-ke-scripts.sh` | 对比段门控 + 按提交号稀疏检出 KE 仓的对比脚本（令牌不进 URL、不落盘） |
| `scripts/compare-expected-diff.sh` | 定位基线快照，逐评估单元运行判定器，写出 `diff-report.json` |
| `repos.lock.json` | 两仓的固定提交与导入版本标签；对比段的基线源标识、KE 仓地址、评估单元、判定器与 tsx 版本 |
| `README.md` | 本文件 |

## 流程

1. 检出本仓，安装 KE CLI（版本锚点 = `cli_version`，缺省 `0.3.13`；脚本断言
   manifest 版本与 `ke --version` 均等于锚点），把 CLI 的 `bin` 目录加入 `PATH`。
2. `import-two-repos.sh` 读 `repos.lock.json`，把每个仓 blobless clone 到
   `<聚合根>/<name>` 并检出锁定提交（保留 `.git`——聚合根第一层每个带 `.git` 的
   子目录各算一仓）。聚合根放在 `$RUNNER_TEMP` 下，不放在工作流检出目录里。
3. 执行 `ke --mode server --url "$KE_SERVER_URL" --token "$KE_API_KEY" import start
   --repo "<聚合根>" --commit "<版本标签>" --route-rules "<规则文件>"`。`--commit` 只是版本
   标签，不是检出；规则文件是本仓检出的 `ke-regression/aos-gateway-routes.json`（见「路由规则」）。
4. 以输出末尾 summary 的 `.status == "completed"` 判定导入成功（`ok` 字段对
   `skipped` 也为 true，退出码对 `skipped` 也为 0，都不足以证明本次真的导入了）。
5. 对比与判定（见下节）：填了 `ke_commit` 且配置了 `KE_REPO_TOKEN` 才启用，否则跳过。
6. 上传产物（保留 14 天）。

## 产物

| 文件 | 内容 |
| --- | --- |
| `ke-regression-report.json` | 两仓的名称与提交、版本标签、`snapshotId`、`status`、对象/链接计数、执行时间 |
| `ke-import-summary.json` | `import start` 末尾的 summary JSON 原样 |
| `ke-import.log` | `import start` 全量输出（密钥已替换为 `***`） |
| `clone-<name>.log` | 各仓 clone 的 stderr |
| `diff-report.json` | 对比判定汇总（对比段启用时才有，字段见下） |
| `clone-ke-repo.log` | KE 仓 clone / 稀疏检出 / 取提交的 stderr（已脱敏；对比段启用时才有） |
| `compare-<unit>.log` | 各评估单元的判定器全量输出（已脱敏；对比段启用时才有） |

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

## 路由规则（`aos-gateway-routes.json`）

KE 把"调用方的接口路径"与"后端声明的接口路径"按严格阶梯匹配（路径与方法相等、路径参数
位置对应），不会去猜网关做的改写。调用路径与后端路径对不上时，要由人工路由规则显式说明
"调用方的路径以 X 开头时，后端最终收到的是 Y"。规则文件与本目录一起维护，
`import-two-repos.sh` 导入时经 `--route-rules` 传给 `ke import start`；流水线之外手工导入
（发版前滚动基线、本地复核等）要得到同样的匹配结果，也要带上同一个文件。

`abnk-system` 作为调用方、`fineract` 作为后端，共两条规则：

| 规则 | 写法 | 依据 |
| --- | --- | --- |
| 统一加版本前缀段 `/v1` | `"basePath": "/v1"` | 网关调用 Fineract 走 `FineractClient`，WebClient 的 `baseUrl` 以 `/api/v1` 结尾（`abnk.fineract.base` + `abnk.fineract.prefix` + `"/api/v1"`），各方法里写的出站路径不带版本段——`/clients/{id}/identifiers` 实际是 Fineract 的 `/v1/clients/{id}/identifiers` |
| `/bo/api` 前缀剥除 | `"routes": [{ "prefix": "/bo/api", "rewriteTo": "/" }]` | 网关 bo 通道（`channels/gateway/src/main/resources/application.yml` 的 `bo-channel` 路由）：`StripPrefix=1` 去掉 `/bo`，`PrefixPath=/fineract-provider` 补应用上下文——后台通道的 `/bo/api/v1/clients` 实际是 Fineract 的 `/v1/clients` |

说明：

- `frontend` / `backends` 是聚合根第一层的目录名（与 `repos.lock.json` 的 `name` 一致）：
  `abnk-system` 里的接口对象与网关方法的出站调用，只到 `fineract` 的端点方法里找对应。
- 规则只在直接匹配失败后才启用。`/abnk/api/v1/…` 这些与网关自身处理方法路径相同的接口
  直接匹配，不受规则影响。
- 每条规则各自从调用方的原始路径改写一次，规则之间不串联：`basePath` 规则改写
  `/bo/api/v1/clients` 得到的路径配不上任何端点，随后由剥除规则配上；两条规则各管各的
  路径，互不干扰。
- 应用上下文 `/fineract-provider/api` 不在 KE 记录的接口路径里（KE 只取资源类上声明的
  路径，如 `/v1/clients`），所以规则里不出现它。
- KE 在规则文件不存在时不报错、只是不套规则——导入脚本因此显式检查文件存在，缺文件即失败。

**核对**（导入后的快照里；数字为 2026-12 实测）：`apiToBackend` 边里以
`api:abnk-system/…/bo/api/v1/` 开头的 7 条（契约里 `/bo/api/v1/…` 的 7 个操作）；
`callsOutboundApi` 边 22 条（网关主代码里去重后的出站调用）。

**维护**：网关的路由配置（`application.yml` 的 `bo-channel`）或 `FineractClient` 的
`baseUrl` 变化时同步修改本文件；规则字段的完整说明见 KE 手册「数据导入」的人工路由规则一节。

## 对比与判定（方案一：按提交号检出 KE 仓的对比脚本）

对比段在导入之后：把**本次运行的聚合快照**（导入步骤输出的 `snapshot_id`）与**生产
`abnk-ci` 租户里的聚合基线快照**对比，只判 `abnk-system` 与 `fineract` 两个评估单元
（锁文件 `compare.units`，各对应判定器的一次 `--scope`）。判定器与预期清单不复制进
本仓，而是每次运行按 `ke_commit` 从 KE 仓（Azure DevOps 私有仓
`asdm-ontology-research`）稀疏检出 `aos/scripts/regression`，用固定的 tsx 版本运行
`check-expected-diff.ts`（它只依赖 Node 内置模块与同目录的 `compare-core.ts` /
`expected-diff.ts`，不需要安装 KE 仓的依赖）。

**需要的 secret：`KE_REPO_TOKEN`** —— Azure DevOps 的个人访问令牌，范围只给
**Code → Read**，有效期按组织策略；由仓库管理员在 Settings → Secrets and variables →
Actions 里添加（与 `KE_API_KEY`、`KE_SERVER_URL` 并列）。令牌只经 `env:` 传给检出步骤，
脚本用 `GIT_ASKPASS` 临时脚本从环境变量读取，不进 URL、不写文件、不进命令行、不进日志。

**输入**（`workflow_dispatch` 的输入，或 `repository_dispatch` 的 `client_payload` 同名字段）：

| 输入 | 含义 | 缺省 |
| --- | --- | --- |
| `cli_version` | KE CLI 版本锚点 | `0.3.13` |
| `ke_commit` | KE 仓里对比脚本与预期清单的取用点：提交号（完整或短哈希）、分支或标签 | 空 → 跳过对比段 |
| `expected` | 预期清单在 KE 仓里的路径（相对仓根） | `aos/scripts/regression/expected-diff/empty.yaml` |
| `baseline_snapshot` | 基线快照标识 | 空 → 按锁文件查（见下） |

`ke_commit` 怎样取值：候选版本的 KE CLI 发布后，到 KE 仓里找对比脚本与预期清单对应的
提交——填该提交的 40 位哈希最确定；填分支名（如 `main`）则每次取分支当前尖端，
结果随 KE 仓演进而变，只适合探索。默认分支历史上的提交已在 blobless clone 里，直接检出；
不在默认分支历史里的提交要向服务端按提交号抓取，服务端不一定允许，失败时按提示改填
分支或标签。

**跳过条件**：`ke_commit` 为空，或 `KE_REPO_TOKEN` 未配置 → 对比段整段跳过，日志里有一行
`::notice::` 说明缺什么、怎样配置，作业照常成功（只有导入段的结果）。导入失败时对比段
不执行。

**基线快照的定位**：`baseline_snapshot` 留空时，脚本请求
`GET $KE_SERVER_URL/api/snapshots`（Bearer = `KE_API_KEY`），按「源标识 = 锁文件
`baselineSourceId` 且 版本标签 = 锁文件 `importLabel`」取 `snapshotId`；命中 0 个或多个
都判失败（不猜），日志里列出同源标识的全部快照供核对。

**判定**：每个单元各执行一次
`npx --yes tsx@<compare.tsxVersion> check-expected-diff.ts --expected <清单> --base <基线>
--compare <本次> --scope <单元> --server $KE_SERVER_URL`（令牌经环境变量 `KE_TOKEN`
传给判定器，命令行不带 `--token`）。判定器输出里的机器行
`CHECK unit=<单元> result=<PASS|FAIL> objects=N edges=N propsChanged=N` 与退出码一致才记
`PASS` / `FAIL`，否则记 `ERROR`。任一单元不是 `PASS` → 报告写完后作业失败。同一版 CLI
下两个单元的内容应与基线相同，空清单即应 `PASS`。

**`diff-report.json` 的字段**：

| 字段 | 内容 |
| --- | --- |
| `schema` | `ke-diff-report/v1` |
| `run` | `{id, number, attempt, repository}`——GitHub 运行标识 |
| `keCommit` | 实际检出的 KE 仓提交（`git rev-parse HEAD`，40 位哈希） |
| `expected` | 实际使用的预期清单路径 |
| `baselineSnapshot` / `compareSnapshot` | 基线快照标识 / 本次运行的聚合快照标识 |
| `baselineSourceId` / `versionLabel` / `tsxVersion` | 定位基线所用的源标识与版本标签、判定器的 tsx 版本 |
| `units[]` | 每个评估单元 `{unit, result: PASS\|FAIL\|ERROR, objects, edges, propsChanged, exitCode, durationSeconds}` |
| `result` | 全部单元 `PASS` 才是 `PASS`，否则 `FAIL` |

## 更新锁定的提交

1. 在目标仓确认要钉住的提交（完整 40 位哈希）。
2. 修改 `repos.lock.json` 的 `commit`，并同步更新 `importLabel`
   （既定写法 `abnk-<abnk-system 短哈希 7 位>+<fineract 短哈希 10 位>`）。
3. 手动触发工作流验证。

锁文件里与导入无关、只给对比段用的字段：`baselineSourceId`（基线快照的源标识）、
`keRepoUrl`（KE 仓地址）、`compare.units` / `compare.sparsePath` / `compare.judgeEntry` /
`compare.defaultExpected` / `compare.tsxVersion`（评估单元、稀疏检出目录、判定器入口、
缺省清单、固定的 tsx 版本——与 KE 仓 `aos/package.json` 实际安装的版本一致）。

## 后续扩展点

- **触发器**：工作流有三个——`workflow_dispatch`（手动）、`repository_dispatch`（type
  `chain-regression`，由 KE 发版流程或人工触发）、`workflow_run`（A 流水线——样例自身的
  构建部署——在 `main` 上跑完且成功后接力；只在 A 成功时才跑）。A 流水线尚未上线：
  `workflow_run.workflows` 里登记的 `abnk-build-deploy` 是约定名字，A 的工作流 `name`
  必须与之一致（或改这里），否则接力不会触发。`workflow_run` 触发时检出的是默认分支的
  提交，对比段的三个输入为空、自动跳过。
- **候选版本的预期清单**：换了 CLI 版本后两个单元与基线不再相同时，把各单元允许的
  差异写进 KE 仓的预期清单，运行时经 `expected` 输入指定。

## 本地冒烟（只验脚本，不碰服务）

```bash
bash -n ke-regression/scripts/install-cli.sh ke-regression/scripts/import-two-repos.sh \
  ke-regression/scripts/checkout-ke-scripts.sh ke-regression/scripts/compare-expected-diff.sh
jq -e '.repos | length' ke-regression/repos.lock.json
# 路由规则：恰一个库对（abnk-system → fineract）
jq -e '.pairs | length == 1' ke-regression/aos-gateway-routes.json
# 对比段门控：缺 ke_commit → 打 notice、退出码 0、enabled=false
KE_REGRESSION_OUT_DIR=$(mktemp -d) bash ke-regression/scripts/checkout-ke-scripts.sh; echo "rc=$?"
```
