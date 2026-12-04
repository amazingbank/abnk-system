#!/usr/bin/env bash
# =============================================================================
# 对比与判定（KE 贯通回归流水线 B——对比段 ②）
# -----------------------------------------------------------------------------
# 用法：KE_REPO=<KE 仓检出目录> KE_COMMIT_SHA=<实际检出的提交号> \
#         COMPARE_SNAPSHOT=<本次运行的聚合快照标识> KE_API_KEY=<key> KE_SERVER_URL=<url> \
#         [EXPECTED=<预期清单在 KE 仓里的路径>] [BASELINE_SNAPSHOT=<基线快照标识>] \
#         [KE_REGRESSION_OUT_DIR=<dir>] bash ke-regression/scripts/compare-expected-diff.sh
# 对比：基线快照（--base）对本次运行的聚合快照（--compare），只判锁文件
#       compare.units 列出的评估单元（--scope），每个单元各跑一次 KE 仓的判定器
#       aos/scripts/regression/check-expected-diff.ts（固定 tsx 版本：npx --yes tsx@<版本>）。
#       判定器入口只依赖 Node 内置模块与同目录的 compare-core.ts / expected-diff.ts，
#       不安装 KE 仓的依赖；不调用 compare-snapshots.ts（它静态引用 core 的图库适配器）。
# 基线快照：BASELINE_SNAPSHOT 为空时按「源标识 = 锁文件 baselineSourceId 且
#       版本标签 = 锁文件 importLabel」查 GET $KE_SERVER_URL/api/snapshots；
#       命中 0 个或多个 → 失败（不猜）。
# 令牌：不经命令行——判定器支持环境变量 KE_TOKEN，本脚本把 KE_API_KEY 映射给子进程；
#       判定器输出经脱敏（密钥本体 → ***；令牌形态兜底）后再 tee 到产物与日志。
# 单元判定：判定器输出里的机器行
#       CHECK unit=<单元> result=<PASS|FAIL> objects=N edges=N propsChanged=N
#       与退出码（PASS 0；FAIL 1；用法 / 运行错误 2）一致才记 PASS / FAIL，否则 ERROR。
# 产物（KE_REGRESSION_OUT_DIR，缺省 $PWD/ke-regression-out）：
#       compare-<unit>.log   各单元判定器全量输出（已脱敏）
#       diff-report.json     {schema, run:{…}, keCommit, expected, baselineSnapshot,
#                            compareSnapshot, units:[{unit, result, objects, edges,
#                            propsChanged, exitCode}], result}
# 退出码：所有单元 PASS → 0；否则报告写完后非零退出
# =============================================================================
set -euo pipefail

: "${KE_REPO:?KE_REPO（KE 仓检出目录）is required}"
: "${KE_COMMIT_SHA:?KE_COMMIT_SHA（实际检出的提交号）is required}"
: "${COMPARE_SNAPSHOT:?COMPARE_SNAPSHOT（本次运行的聚合快照标识）is required}"
: "${KE_API_KEY:?KE_API_KEY is required}"
: "${KE_SERVER_URL:?KE_SERVER_URL is required}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LOCK_FILE="$SCRIPT_DIR/../repos.lock.json"
OUT_DIR="${KE_REGRESSION_OUT_DIR:-$PWD/ke-regression-out}"
TMP_BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for tool in jq curl npx; do
  if ! command -v "$tool" >/dev/null 2>&1; then fail "指令 $tool 不可用"; fi
done
[ -f "$LOCK_FILE" ] || fail "锁文件不存在：$LOCK_FILE"
[ -d "$KE_REPO" ] || fail "KE_REPO 不是目录：$KE_REPO"
mkdir -p "$OUT_DIR"

# 仓内相对路径：不得为空、不得以 / 开头、不得含 .. 路径段（ke_commit / expected 来自外部输入）
check_rel_path() {
  case "$2" in
    ""|/*|..|../*|*/..|*/../*) fail "$1 必须是 KE 仓内的相对路径（不含 ..）：$2" ;;
  esac
}

# ---- ① 读锁文件 ----
BASELINE_SRC=$(jq -r '.baselineSourceId // empty' "$LOCK_FILE")
VERSION_LABEL=$(jq -r '.importLabel // empty' "$LOCK_FILE")
JUDGE_ENTRY=$(jq -r '.compare.judgeEntry // empty' "$LOCK_FILE")
DEFAULT_EXPECTED=$(jq -r '.compare.defaultExpected // empty' "$LOCK_FILE")
TSX_VERSION=$(jq -r '.compare.tsxVersion // empty' "$LOCK_FILE")
[ -n "$BASELINE_SRC" ] || fail "$LOCK_FILE 缺少 baselineSourceId（基线快照的源标识）"
[ -n "$VERSION_LABEL" ] || fail "$LOCK_FILE 缺少 importLabel（导入版本标签）"
[ -n "$JUDGE_ENTRY" ] || fail "$LOCK_FILE 缺少 compare.judgeEntry（判定器入口）"
[ -n "$TSX_VERSION" ] || fail "$LOCK_FILE 缺少 compare.tsxVersion（判定器固定使用的 tsx 版本）"
if ! [[ "$TSX_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)*$ ]]; then
  fail "compare.tsxVersion 不是确切的版本号（npx 需要 tsx@<确切版本>）：$TSX_VERSION"
fi
check_rel_path "compare.judgeEntry" "$JUDGE_ENTRY"
[ -f "$KE_REPO/$JUDGE_ENTRY" ] || fail "KE 仓检出里没有判定器入口：${JUDGE_ENTRY}（核对 ke_commit 与锁文件 compare.judgeEntry）"
# 逐行读入评估单元（不用 mapfile——兼容 macOS 自带的 bash 3.2 本地冒烟）
UNIT_ROWS=()
while IFS= read -r row; do
  [ -n "$row" ] && UNIT_ROWS+=("$row")
done < <(jq -r '.compare.units[]? // empty' "$LOCK_FILE")
[ "${#UNIT_ROWS[@]}" -gt 0 ] || fail "$LOCK_FILE 的 compare.units 为空"
for unit in "${UNIT_ROWS[@]}"; do
  if ! [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    fail "compare.units 含非法单元名：$unit"
  fi
done

EXPECTED="${EXPECTED:-$DEFAULT_EXPECTED}"
check_rel_path "expected" "$EXPECTED"
[ -f "$KE_REPO/$EXPECTED" ] || fail "KE 仓检出里没有预期清单：${EXPECTED}（核对 ke_commit 与 expected 输入）"
if ! [[ "$COMPARE_SNAPSHOT" =~ ^[A-Za-z0-9-]+$ ]]; then
  fail "COMPARE_SNAPSHOT 形态不像快照标识：$COMPARE_SNAPSHOT"
fi

# ---- ② 基线快照：输入给定，或按源标识 + 版本标签查（0 个或多个都失败）----
if [ -n "${BASELINE_SNAPSHOT:-}" ]; then
  echo "== 基线快照（输入给定）：$BASELINE_SNAPSHOT =="
else
  SNAP_JSON=$(mktemp "$TMP_BASE/ke-snapshots.XXXXXX")
  trap 'rm -f "$SNAP_JSON"' EXIT
  echo "== 查基线快照：sourceId=${BASELINE_SRC} sourceVersion=${VERSION_LABEL} =="
  if ! curl -sS -f -o "$SNAP_JSON" -H "Authorization: Bearer $KE_API_KEY" \
      "$KE_SERVER_URL/api/snapshots"; then
    fail "GET $KE_SERVER_URL/api/snapshots 失败（HTTP 非 2xx 或网络错误）——检查 KE_API_KEY / KE_SERVER_URL"
  fi
  jq -e '.snapshots | type == "array"' "$SNAP_JSON" >/dev/null \
    || fail "/api/snapshots 的返回里没有 snapshots 数组"
  MATCH_COUNT=$(jq --arg src "$BASELINE_SRC" --arg ver "$VERSION_LABEL" \
    '[.snapshots[] | select(.sourceId == $src and .sourceVersion == $ver)] | length' "$SNAP_JSON")
  if [ "$MATCH_COUNT" != "1" ]; then
    echo "---- 同源标识的全部快照（sourceId=${BASELINE_SRC}）----" >&2
    jq -r --arg src "$BASELINE_SRC" \
      '.snapshots[] | select(.sourceId == $src) | "snapshotId=\(.snapshotId) sourceVersion=\(.sourceVersion) status=\(.status)"' \
      "$SNAP_JSON" >&2 || true
    fail "基线快照命中 ${MATCH_COUNT} 个（期望恰好 1 个）：sourceId=${BASELINE_SRC} sourceVersion=${VERSION_LABEL}——请核对锁文件 baselineSourceId / importLabel，或用 baseline_snapshot 输入直接指定"
  fi
  BASELINE_SNAPSHOT=$(jq -r --arg src "$BASELINE_SRC" --arg ver "$VERSION_LABEL" \
    '.snapshots[] | select(.sourceId == $src and .sourceVersion == $ver) | .snapshotId' "$SNAP_JSON")
  echo "   → ${BASELINE_SNAPSHOT}（$(jq -r --arg id "$BASELINE_SNAPSHOT" '.snapshots[] | select(.snapshotId == $id) | "status=\(.status) objects=\(.stats.objectCount // "未知")"' "$SNAP_JSON")）"
fi

# ---- ③ 逐单元判定（判定器输出先脱敏，再 tee 到日志与产物）----
export KE_TOKEN="$KE_API_KEY"   # 判定器读 KE_TOKEN；命令行不带 --token
UNITS_JSON='[]'
OVERALL=PASS
START_S=$(date +%s)
CHECK_RE='^CHECK[[:space:]]unit=([^[:space:]]+)[[:space:]]result=(PASS|FAIL)[[:space:]]objects=([0-9]+)[[:space:]]edges=([0-9]+)[[:space:]]propsChanged=([0-9]+)$'
for unit in "${UNIT_ROWS[@]}"; do
  LOG_FILE="$OUT_DIR/compare-$unit.log"
  echo "== 判定单元 ${unit}：base=${BASELINE_SNAPSHOT} compare=${COMPARE_SNAPSHOT} expected=${EXPECTED} =="
  UNIT_START_S=$(date +%s)
  set +e
  npx --yes "tsx@$TSX_VERSION" "$KE_REPO/$JUDGE_ENTRY" \
    --expected "$KE_REPO/$EXPECTED" \
    --base "$BASELINE_SNAPSHOT" \
    --compare "$COMPARE_SNAPSHOT" \
    --scope "$unit" \
    --server "$KE_SERVER_URL" \
    2>&1 | KE_SCRUB_KEY="$KE_API_KEY" awk '
      BEGIN { key = ENVIRON["KE_SCRUB_KEY"]; n = length(key) }
      {
        if (n > 0) {
          while ((i = index($0, key)) > 0) $0 = substr($0, 1, i - 1) "***" substr($0, i + n)
        }
        print
      }' | tee "$LOG_FILE"
  RC=${PIPESTATUS[0]}
  set -e
  UNIT_S=$(( $(date +%s) - UNIT_START_S ))
  if grep -qE 'Bearer [A-Za-z0-9_-]{16,}|aos_[A-Za-z0-9]{16,}' "$LOG_FILE"; then
    sed -E 's/Bearer [A-Za-z0-9_-]{16,}/Bearer ***REDACTED***/g; s/aos_[A-Za-z0-9]{16,}/aos_***REDACTED***/g' \
      "$LOG_FILE" > "$LOG_FILE.tmp"
    mv "$LOG_FILE.tmp" "$LOG_FILE"
    echo "::warning::单元 ${unit} 的判定器输出里发现令牌形态的串，已在 compare-${unit}.log 中脱敏（日志正文未回显）"
  fi

  # 机器行与退出码一致才记 PASS / FAIL；其余一律 ERROR
  RESULT=ERROR
  OBJECTS=null
  EDGES=null
  PROPS=null
  CHECK_LINE=$(grep -E '^CHECK unit=' "$LOG_FILE" | tail -n 1 || true)
  if [ -n "$CHECK_LINE" ] && [[ "$CHECK_LINE" =~ $CHECK_RE ]]; then
    CHECK_UNIT="${BASH_REMATCH[1]}"
    CHECK_RESULT="${BASH_REMATCH[2]}"
    OBJECTS="${BASH_REMATCH[3]}"
    EDGES="${BASH_REMATCH[4]}"
    PROPS="${BASH_REMATCH[5]}"
    if [ "$CHECK_UNIT" != "$unit" ]; then
      echo "   单元名不一致：判定器报告 ${CHECK_UNIT}，期望 ${unit}" >&2
    elif [ "$CHECK_RESULT" = "PASS" ] && [ "$RC" -eq 0 ]; then
      RESULT=PASS
    elif [ "$CHECK_RESULT" = "FAIL" ] && [ "$RC" -eq 1 ]; then
      RESULT=FAIL
    else
      echo "   机器行 result=${CHECK_RESULT} 与退出码 ${RC} 不一致" >&2
    fi
  else
    echo "   判定器输出里没有可判读的 CHECK 行（退出码 ${RC}）" >&2
  fi
  echo "   单元 ${unit}：${RESULT}（exit=${RC}，用时 ${UNIT_S} 秒）"
  if [ "$RESULT" != "PASS" ]; then OVERALL=FAIL; fi
  UNITS_JSON=$(jq -c --arg unit "$unit" --arg result "$RESULT" \
    --argjson objects "$OBJECTS" --argjson edges "$EDGES" --argjson props "$PROPS" \
    --argjson exitCode "$RC" --argjson durationSeconds "$UNIT_S" \
    '. + [{unit: $unit, result: $result, objects: $objects, edges: $edges, propsChanged: $props, exitCode: $exitCode, durationSeconds: $durationSeconds}]' \
    <<<"$UNITS_JSON")
done
unset KE_TOKEN

# ---- ④ 汇总报告：任一单元不是 PASS → 写完报告再非零退出 ----
REPORT_FILE="$OUT_DIR/diff-report.json"
jq -n \
  --arg schema "ke-diff-report/v1" \
  --arg runId "${GITHUB_RUN_ID:-}" --arg runNumber "${GITHUB_RUN_NUMBER:-}" \
  --arg runAttempt "${GITHUB_RUN_ATTEMPT:-}" --arg repository "${GITHUB_REPOSITORY:-}" \
  --arg keCommit "$KE_COMMIT_SHA" --arg expected "$EXPECTED" \
  --arg baselineSnapshot "$BASELINE_SNAPSHOT" --arg compareSnapshot "$COMPARE_SNAPSHOT" \
  --arg baselineSourceId "$BASELINE_SRC" --arg versionLabel "$VERSION_LABEL" \
  --arg serverUrl "$KE_SERVER_URL" --arg tsxVersion "$TSX_VERSION" \
  --argjson durationSeconds "$(( $(date +%s) - START_S ))" \
  --argjson units "$UNITS_JSON" --arg result "$OVERALL" \
  '{
    schema: $schema,
    run: { id: $runId, number: $runNumber, attempt: $runAttempt, repository: $repository },
    keCommit: $keCommit,
    expected: $expected,
    baselineSnapshot: $baselineSnapshot,
    compareSnapshot: $compareSnapshot,
    baselineSourceId: $baselineSourceId,
    versionLabel: $versionLabel,
    serverUrl: $serverUrl,
    tsxVersion: $tsxVersion,
    executedAt: { durationSeconds: $durationSeconds },
    units: $units,
    result: $result
  }' > "$REPORT_FILE"
echo "report: $REPORT_FILE"
echo "== 对比判定：${OVERALL}（$(jq -r '[.units[] | "\(.unit)=\(.result)"] | join(" ")' "$REPORT_FILE")）=="

if [ "$OVERALL" != "PASS" ]; then
  echo "::error title=对比判定 ${OVERALL}::$(jq -r '[.units[] | select(.result != "PASS") | "\(.unit)=\(.result)(exit \(.exitCode))"] | join("；")' "$REPORT_FILE")——详见产物 diff-report.json 与 compare-<unit>.log"
  exit 1
fi
