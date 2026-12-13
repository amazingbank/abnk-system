#!/usr/bin/env bash
# =============================================================================
# 两仓聚合导入（KE 贯通回归流水线 B——导入段）
# -----------------------------------------------------------------------------
# 用法：KE_API_KEY=<key> KE_SERVER_URL=<url> [KE_REGRESSION_OUT_DIR=<dir>] \
#         [CLI_DIR=<dir>] bash ke-regression/scripts/import-two-repos.sh
# 流程：读 repos.lock.json → 逐仓 blobless clone 到 <聚合根>/<name> 并检出锁定提交
#       （保留 .git——聚合根第一层每个带 .git 的子目录各算一仓）
#       → ke --mode server import start --repo <聚合根> --commit <版本标签>
#         --route-rules <规则文件>（人工路由规则，见下文）
#       → 输出落 ke-import.log，取末尾 summary JSON 判定 → 写回归报告
# 人工路由规则：ke-regression/aos-gateway-routes.json（与本脚本同仓维护）——调用路径与后端
#       接口路径经网关改写而对应不上的，由规则说明（abnk-system → fineract 的两条规则，
#       见 README.md「路由规则」）。规则文件取自本脚本的检出目录，不从聚合根取：聚合根里
#       的 abnk-system 检出的是锁定的提交，未必含 ke-regression 目录。KE 在规则文件不存在时
#       不报错、只是不套规则——所以本脚本显式判文件存在，缺文件即失败。
# 成功判据（import-cmd.ts server 模式契约：summary 形如
#       {ok, status, message, jobId, snapshotId, objectCount, linkCount, ...stats}；
#       ok 对 status=skipped 亦为 true、退出码对 skipped 亦为 0——两者都不足以证明
#       结果，故一律以 summary.status 为准）：
#       .status == "completed"                   → 成功：本次完成导入（reused=false）
#       .status == "skipped" 且 snapshotId 非空  → 成功：五元组幂等命中（同租户、同源、
#                                                  同版本标签、同分析器组合版本的快照已在），
#                                                  沿用既有快照、本次未重新导入（reused=true）
#       其余（failed 等）、skipped 但无 snapshotId、退出码非 0 → 失败
#       不加 --force：基线快照常驻，不由流水线原地重建；候选版本的 CLI 版本号变化后
#       五元组不同，自然生成新快照。
# 等待语义：import start 在命令内前台等待（分析段本地 → 批上传 → commit 终态确认），
#       命令返回时 summary 已是终态；本脚本不再轮询。
# 版本标签：--commit 只是版本标签、不是检出——沿用 repos.lock.json 的 importLabel
#       （既定写法 abnk-<7 位短哈希>+<10 位短哈希>）；真正的检出由上面的 clone 段负责。
# 聚合根：放在 runner 临时目录（${RUNNER_TEMP}）下，不放在工作流检出目录的子目录里
# 产物（KE_REGRESSION_OUT_DIR，缺省 $PWD/ke-regression-out）：
#       ke-regression-report.json   回归报告（两仓的名称与提交、版本标签、snapshotId、
#                                  status、对象/链接计数、执行时间；summary 里若带
#                                  逐仓计数则落 perRepoStats，否则为 null）
#       ke-import-summary.json     import start 末尾 summary JSON 原样
#       ke-import.log              import start 全量输出（已脱敏：密钥替换为 ***）
#       clone-<name>.log           各仓 clone 的 stderr
# GITHUB_OUTPUT：snapshot_id=<id> import_status=<status> report_path=<path>
#       out_dir=<dir>（后续「对比与判定」步骤消费）
# 凭证：KE_API_KEY / KE_SERVER_URL 仅经环境变量传入；本脚本不开 set -x、不回显密钥
# =============================================================================
set -euo pipefail

: "${KE_API_KEY:?KE_API_KEY is required}"
: "${KE_SERVER_URL:?KE_SERVER_URL is required}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LOCK_FILE="$SCRIPT_DIR/../repos.lock.json"
ROUTE_RULES_FILE="$SCRIPT_DIR/../aos-gateway-routes.json"
OUT_DIR="${KE_REGRESSION_OUT_DIR:-$PWD/ke-regression-out}"
CLI_DIR="${CLI_DIR:-}"

# ke 指令解析：CLI_DIR 提供时注入其 bin（本地冒烟）；CI 走 GITHUB_PATH 预注入
if [ -n "$CLI_DIR" ]; then
  export PATH="$CLI_DIR/bin:$PATH"
fi
for tool in git jq ke; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL: 指令 $tool 不可用（ke 需先运行 install-cli.sh 并把其 bin 加入 PATH）" >&2
    exit 1
  fi
done

mkdir -p "$OUT_DIR"
[ -f "$LOCK_FILE" ] || { echo "FAIL: 锁文件不存在：$LOCK_FILE" >&2; exit 1; }
# 人工路由规则文件必须存在：缺了它导入不报错、只是不套规则（接口与出站调用会配不上后端），
# 结果只能在对比段才暴露——在这里前置成显式失败
[ -f "$ROUTE_RULES_FILE" ] || { echo "FAIL: 路由规则文件不存在：$ROUTE_RULES_FILE" >&2; exit 1; }

# ---- ① 读锁文件（顶层必须有 repos 数组，每项含 name / url / commit）----
jq -e '.repos | type == "array" and length > 0' "$LOCK_FILE" >/dev/null \
  || { echo "FAIL: $LOCK_FILE 的 .repos 不是非空数组" >&2; exit 1; }
VERSION_LABEL=$(jq -r '.importLabel // empty' "$LOCK_FILE")
[ -n "$VERSION_LABEL" ] || { echo "FAIL: $LOCK_FILE 缺少 importLabel（导入版本标签）" >&2; exit 1; }
# 逐行读入数组（不用 mapfile——兼容 macOS 自带的 bash 3.2 本地冒烟）
REPO_ROWS=()
while IFS= read -r row; do
  [ -n "$row" ] && REPO_ROWS+=("$row")
done < <(jq -c '.repos[]' "$LOCK_FILE")
echo "== 锁文件：${#REPO_ROWS[@]} 个仓库，版本标签 ${VERSION_LABEL} =="

# ---- ② 逐仓检出锁定提交到聚合根（第一层子目录，保留 .git）----
AGG_ROOT=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ke-aggregate.XXXXXX")
echo "== 聚合根：$AGG_ROOT =="
RESOLVED='[]'
for row in "${REPO_ROWS[@]}"; do
  NAME=$(jq -r '.name // empty' <<<"$row")
  URL=$(jq -r '.url // empty' <<<"$row")
  COMMIT=$(jq -r '.commit // empty' <<<"$row")
  if [ -z "$NAME" ] || [ -z "$URL" ] || [ -z "$COMMIT" ]; then
    echo "FAIL: 锁文件条目缺少 name / url / commit：$row" >&2
    exit 1
  fi
  # name 直接作目录名——只允许安全字符；commit 必须是完整哈希；url 必须是可匿名克隆的 HTTPS 地址
  if ! [[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "FAIL: 非法仓库名（仅允许字母数字 . _ -）：$NAME" >&2
    exit 1
  fi
  if ! [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    echo "FAIL: $NAME 的 commit 不是 40 位完整哈希：$COMMIT" >&2
    exit 1
  fi
  if ! [[ "$URL" == https://* ]]; then
    echo "FAIL: $NAME 的 url 不是 HTTPS 地址：$URL" >&2
    exit 1
  fi
  DEST="$AGG_ROOT/$NAME"
  echo "-- clone ${NAME}（blobless）→ 检出 $COMMIT"
  if ! git clone --quiet --filter=blob:none --no-checkout "$URL" "$DEST" 2>"$OUT_DIR/clone-$NAME.log"; then
    tail -n 20 "$OUT_DIR/clone-$NAME.log" >&2 || true
    echo "FAIL: clone $NAME 失败" >&2
    exit 1
  fi
  if ! git -C "$DEST" checkout --quiet --detach "$COMMIT" 2>>"$OUT_DIR/clone-$NAME.log"; then
    tail -n 20 "$OUT_DIR/clone-$NAME.log" >&2 || true
    echo "FAIL: $NAME 检出 $COMMIT 失败" >&2
    exit 1
  fi
  HEAD_SHA=$(git -C "$DEST" rev-parse HEAD)
  if [ "$HEAD_SHA" != "$COMMIT" ] || [ ! -d "$DEST/.git" ]; then
    echo "FAIL: $NAME 检出结果异常（HEAD=${HEAD_SHA}，期望 ${COMMIT}；.git 必须存在）" >&2
    exit 1
  fi
  echo "   $NAME HEAD=${HEAD_SHA}（.git 在位）"
  RESOLVED=$(jq -c --arg n "$NAME" --arg u "$URL" --arg c "$COMMIT" \
    '. + [{name: $n, url: $u, commit: $c}]' <<<"$RESOLVED")
done

# ---- ③ 聚合导入（前台等待到终态；输出落文件，不直接进日志）----
CLI_VERSION=$(ke --version 2>/dev/null | tail -n 1)
RAW_LOG=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ke-import-raw.XXXXXX")
trap 'rm -f "$RAW_LOG"' EXIT
echo "== ke import start（--mode server，--commit ${VERSION_LABEL}，--route-rules $(basename "$ROUTE_RULES_FILE")）=="
START_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_S=$(date +%s)
set +e
ke --mode server --url "$KE_SERVER_URL" --token "$KE_API_KEY" \
  import start --repo "$AGG_ROOT" --commit "$VERSION_LABEL" \
  --route-rules "$ROUTE_RULES_FILE" >"$RAW_LOG" 2>&1
RC=$?
set -e
END_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
END_S=$(date +%s)
echo "import start 退出码：${RC}（用时 $((END_S - START_S)) 秒）"

# ---- ④ 输出脱敏后再落产物（密钥本体替换为 ***；令牌形态的串兜底脱敏）----
LOG_FILE="$OUT_DIR/ke-import.log"
KE_SCRUB_KEY="$KE_API_KEY" awk '
  BEGIN { key = ENVIRON["KE_SCRUB_KEY"]; n = length(key) }
  {
    if (n > 0) {
      while ((i = index($0, key)) > 0) $0 = substr($0, 1, i - 1) "***" substr($0, i + n)
    }
    print
  }' "$RAW_LOG" > "$LOG_FILE"
if grep -qE 'Bearer [A-Za-z0-9_-]{16,}|aos_[A-Za-z0-9]{16,}' "$LOG_FILE"; then
  sed -E 's/Bearer [A-Za-z0-9_-]{16,}/Bearer ***REDACTED***/g; s/aos_[A-Za-z0-9]{16,}/aos_***REDACTED***/g' "$LOG_FILE" > "$LOG_FILE.tmp"
  mv "$LOG_FILE.tmp" "$LOG_FILE"
  echo "::warning::导入输出里发现令牌形态的串，已在 ke-import.log 中脱敏"
fi
tail -n 20 "$LOG_FILE"

# ---- ⑤ 取 summary：stdout 末尾的 JSON 对象（outputJSON 缩进 2 的多行输出；
#        起点是最后一个独占一行的 "{"，到其后第一个独占一行的 "}" 止）----
SUMMARY_FILE="$OUT_DIR/ke-import-summary.json"
SUMMARY_LINE=$(grep -n '^{$' "$LOG_FILE" | tail -n 1 | cut -d: -f1 || true)
SUMMARY_FOUND=false
if [ -n "$SUMMARY_LINE" ]; then
  if sed -n "${SUMMARY_LINE},\$p" "$LOG_FILE" | sed -n '1,/^}$/p' \
    | jq -e 'select(type == "object")' > "$SUMMARY_FILE" 2>/dev/null; then
    SUMMARY_FOUND=true
  fi
fi
if [ "$SUMMARY_FOUND" != "true" ]; then
  echo "FAIL: import start 输出里找不到 summary JSON（见 ke-import.log 末尾）" >&2
  echo '{"status": null, "error": "summary JSON not found in import output"}' > "$SUMMARY_FILE"
fi

# ---- ⑥ 判定：以 summary.status 为准（completed 成功；skipped 须带 snapshotId，视为沿用既有快照）----
STATUS=$(jq -r '.status // empty' "$SUMMARY_FILE")
SNAPSHOT_ID=$(jq -r '.snapshotId // empty' "$SUMMARY_FILE" | grep -v '^null$' || true)
OBJECT_COUNT=$(jq -r '.objectCount // empty' "$SUMMARY_FILE" | grep -v '^null$' || true)
LINK_COUNT=$(jq -r '.linkCount // empty' "$SUMMARY_FILE" | grep -v '^null$' || true)
JOB_ID=$(jq -r '.jobId // empty' "$SUMMARY_FILE" | grep -v '^null$' || true)
echo "import summary：status=${STATUS:-<无>} snapshotId=${SNAPSHOT_ID:-<无>} jobId=${JOB_ID:-<无>} objectCount=${OBJECT_COUNT:-<无>} linkCount=${LINK_COUNT:-<无>}"
REUSED=false
if [ "$STATUS" = "skipped" ] && [ -n "$SNAPSHOT_ID" ]; then
  REUSED=true
  echo "NOTE: 五元组命中，沿用既有快照 ${SNAPSHOT_ID}（versionLabel=${VERSION_LABEL}，cli=${CLI_VERSION}），本次未重新导入"
fi

# ---- ⑦ 回归报告（失败也写——产物照传，便于定位）----
REPORT_FILE="$OUT_DIR/ke-regression-report.json"
jq -n \
  --arg schema "ke-regression-report/v1" \
  --arg startedAt "$START_AT" --arg finishedAt "$END_AT" \
  --argjson durationSeconds "$((END_S - START_S))" \
  --arg runId "${GITHUB_RUN_ID:-}" --arg runNumber "${GITHUB_RUN_NUMBER:-}" \
  --arg runAttempt "${GITHUB_RUN_ATTEMPT:-}" --arg repository "${GITHUB_REPOSITORY:-}" \
  --arg serverUrl "$KE_SERVER_URL" --arg cliVersion "$CLI_VERSION" \
  --arg versionLabel "$VERSION_LABEL" --arg aggregateRoot "$AGG_ROOT" \
  --argjson repos "$RESOLVED" --argjson importExitCode "$RC" \
  --arg reused "$REUSED" \
  --argjson summary "$(cat "$SUMMARY_FILE")" \
  '{
    schema: $schema,
    run: { id: $runId, number: $runNumber, attempt: $runAttempt, repository: $repository },
    serverUrl: $serverUrl,
    cliVersion: $cliVersion,
    versionLabel: $versionLabel,
    repos: $repos,
    aggregateRoot: $aggregateRoot,
    executedAt: { startedAt: $startedAt, finishedAt: $finishedAt, durationSeconds: $durationSeconds },
    import: {
      exitCode: $importExitCode,
      jobId: ($summary.jobId // null),
      snapshotId: ($summary.snapshotId // null),
      status: ($summary.status // null),
      reused: ($reused == "true"),
      objectCount: ($summary.objectCount // null),
      linkCount: ($summary.linkCount // null),
      message: ($summary.message // null),
      error: ($summary.error // null)
    },
    perRepoStats: ($summary.perRepoStats // $summary.repos // null),
    summary: $summary
  }' > "$REPORT_FILE"
echo "report: $REPORT_FILE"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "snapshot_id=$SNAPSHOT_ID" >> "$GITHUB_OUTPUT"
  echo "import_status=$STATUS" >> "$GITHUB_OUTPUT"
  echo "report_path=$REPORT_FILE" >> "$GITHUB_OUTPUT"
  echo "out_dir=$OUT_DIR" >> "$GITHUB_OUTPUT"
fi

if [ "$RC" -ne 0 ]; then
  echo "FAIL: 导入命令退出码非 0（rc=${RC}，summary.status=${STATUS:-<无>}）" >&2
  exit 1
fi
if [ "$STATUS" = "completed" ]; then
  echo "== 导入完成：snapshotId=$SNAPSHOT_ID objectCount=$OBJECT_COUNT linkCount=$LINK_COUNT =="
elif [ "$REUSED" = "true" ]; then
  echo "== 导入跳过（沿用既有快照）：snapshotId=$SNAPSHOT_ID =="
else
  echo "FAIL: 导入未完成（rc=${RC}，summary.status=${STATUS:-<无>}）——判据是 .status == \"completed\"，或 .status == \"skipped\" 且带 snapshotId；不以退出码或 ok 字段为准" >&2
  exit 1
fi
