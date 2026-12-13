#!/usr/bin/env bash
# =============================================================================
# 黄金链路贯通率检查（KE 贯通回归流水线 B——贯通率段）
# -----------------------------------------------------------------------------
# 用法：KE_REPO=<KE 仓检出目录> COVERAGE_SNAPSHOT=<本次运行的聚合快照标识> \
#         KE_API_KEY=<key> KE_SERVER_URL=<url> [KE_REGRESSION_OUT_DIR=<dir>] \
#         bash ke-regression/scripts/check-golden-chains.sh
# 检查：用 KE 仓的检查脚本 aos/scripts/regression/check-golden-chains.ts（固定 tsx 版本：
#       npx --yes tsx@<版本>），在本次运行的聚合快照上逐条检查本仓的标准答案
#       ke-regression/golden-chains.yaml——每条链路按顺序经过哪些接口与方法、到哪张表，
#       相邻锚点之间逐段判断能否走到。判定器入口只依赖 Node 内置模块与同目录的
#       golden-chains-core.ts / expected-diff.ts / compare-core.ts，不安装 KE 仓的依赖。
# 令牌：不经命令行——检查脚本支持环境变量 KE_TOKEN，本脚本把 KE_API_KEY 映射给子进程；
#       检查脚本的输出经脱敏（密钥本体 → ***；令牌形态兜底）后再 tee 到产物与日志。
# 判定：产物 chain-coverage.json 的 coverage（通过条数 / 总条数）不低于锁文件
#       coverage.minCoverage（缺省 0.9）→ 通过。导入刚完成时图库投影还在建设（几分钟），
#       建设期间查到的贯通率偏低——所以本脚本在时限内反复检查（缺省最多等 900 秒、每隔 30 秒
#       重查；可用 COVERAGE_WAIT_MAX_SECONDS / COVERAGE_WAIT_STEP_SECONDS 覆盖），达到阈值即通过，
#       过了时限仍低于阈值 → 写完产物后非零退出。
#       检查脚本自身出错（退出码非 0、没有产物、产物形状不对）→ 非零退出。
#       检查脚本在贯通率高低两种情况下都退出 0（是否达标由本脚本按阈值判定）。
# 产物（KE_REGRESSION_OUT_DIR，缺省 $PWD/ke-regression-out）：
#       chain-coverage.json   检查脚本原样写出的产物 {total, passed, coverage, failed:[{id, reason}]}
#       golden-chains.log     检查脚本全量输出（每一轮检查一段：逐链一行 CHAIN …、末行 COVERAGE …；已脱敏）
# 退出码：等待时限内有一次检查达到阈值 → 0；否则非零
# 锁文件读取：coverage.entry、coverage.chainsFile、coverage.minCoverage、compare.tsxVersion（repos.lock.json）
# =============================================================================
set -euo pipefail

: "${KE_REPO:?KE_REPO（KE 仓检出目录）is required}"
: "${COVERAGE_SNAPSHOT:?COVERAGE_SNAPSHOT（本次运行的聚合快照标识）is required}"
: "${KE_API_KEY:?KE_API_KEY is required}"
: "${KE_SERVER_URL:?KE_SERVER_URL is required}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LOCK_FILE="$SCRIPT_DIR/../repos.lock.json"
OUT_DIR="${KE_REGRESSION_OUT_DIR:-$PWD/ke-regression-out}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for tool in jq npx; do
  if ! command -v "$tool" >/dev/null 2>&1; then fail "指令 $tool 不可用"; fi
done
[ -f "$LOCK_FILE" ] || fail "锁文件不存在：$LOCK_FILE"
[ -d "$KE_REPO" ] || fail "KE_REPO 不是目录：$KE_REPO"
mkdir -p "$OUT_DIR"

# 仓内相对路径：不得为空、不得以 / 开头、不得含 .. 路径段（锁文件内容也要防一手）
check_rel_path() {
  case "$2" in
    ""|/*|..|../*|*/..|*/../*) fail "$1 必须是仓内的相对路径（不含 ..）：$2" ;;
  esac
}

# ---- ① 读锁文件 ----
TSX_VERSION=$(jq -r '.compare.tsxVersion // empty' "$LOCK_FILE")
ENTRY=$(jq -r '.coverage.entry // "aos/scripts/regression/check-golden-chains.ts"' "$LOCK_FILE")
CHAINS_FILE=$(jq -r '.coverage.chainsFile // "ke-regression/golden-chains.yaml"' "$LOCK_FILE")
MIN_COVERAGE=$(jq -r '.coverage.minCoverage // 0.9' "$LOCK_FILE")
[ -n "$TSX_VERSION" ] || fail "$LOCK_FILE 缺少 compare.tsxVersion（判定器固定使用的 tsx 版本）"
if ! [[ "$TSX_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)*$ ]]; then
  fail "compare.tsxVersion 不是确切的版本号（npx 需要 tsx@<确切版本>）：$TSX_VERSION"
fi
check_rel_path "coverage.entry" "$ENTRY"
check_rel_path "coverage.chainsFile" "$CHAINS_FILE"
[ -f "$KE_REPO/$ENTRY" ] || fail "KE 仓检出里没有贯通率检查脚本：${ENTRY}（核对 ke_commit 与锁文件 coverage.entry）"
CHAINS_PATH="$(cd "$SCRIPT_DIR/../.." && pwd)/$CHAINS_FILE"
[ -f "$CHAINS_PATH" ] || fail "本仓没有黄金链路标准答案：${CHAINS_FILE}（核对锁文件 coverage.chainsFile）"
# 阈值：0 到 1 的小数（含两端）
if ! [[ "$MIN_COVERAGE" =~ ^(0(\.[0-9]+)?|1(\.0+)?)$ ]]; then
  fail "coverage.minCoverage 须是 0 到 1 的小数：$MIN_COVERAGE"
fi
if ! [[ "$COVERAGE_SNAPSHOT" =~ ^[A-Za-z0-9-]+$ ]]; then
  fail "COVERAGE_SNAPSHOT 形态不像快照标识：$COVERAGE_SNAPSHOT"
fi

# ---- ② 逐条检查（带等待重试）----
# 导入刚完成时，服务端还在往图库里建这份快照的投影（几分钟）；建设期间查询仍走图加速路径，
# 读到的是建到一半的图，贯通率会偏低甚至为 0（2026-12-14 运行 49177304525 实证：0/20，
# 投影建完后同一快照 18/20）。所以在时限内反复检查：达到阈值即通过；过了时限仍不达标才判失败。
# 等待参数可用环境变量覆盖（本地冒烟用来缩短时限）。
COVERAGE_FILE="$OUT_DIR/chain-coverage.json"
LOG_FILE="$OUT_DIR/golden-chains.log"
WAIT_MAX_S="${COVERAGE_WAIT_MAX_SECONDS:-900}"
WAIT_STEP_S="${COVERAGE_WAIT_STEP_SECONDS:-30}"
[[ "$WAIT_MAX_S" =~ ^[0-9]+$ ]] || fail "COVERAGE_WAIT_MAX_SECONDS 须是整数秒：$WAIT_MAX_S"
[[ "$WAIT_STEP_S" =~ ^[0-9]+$ ]] || fail "COVERAGE_WAIT_STEP_SECONDS 须是整数秒：$WAIT_STEP_S"
echo "== 黄金链路贯通率：snapshot=${COVERAGE_SNAPSHOT} chains=${CHAINS_FILE}（$(basename "$ENTRY")）=="
echo "   导入完成后图库投影还要建几分钟，建设期间查到的是不完整的图：最多等 ${WAIT_MAX_S} 秒，未达标时每隔 ${WAIT_STEP_S} 秒重查，达到阈值 ${MIN_COVERAGE} 即通过"
: > "$LOG_FILE"
START_S=$(date +%s)
ATTEMPT=0
RESULT=FAIL
while :; do
  ATTEMPT=$((ATTEMPT + 1))
  ELAPSED_S=$(( $(date +%s) - START_S ))
  echo "---- 第 ${ATTEMPT} 次检查（开始于等待计时 ${ELAPSED_S} 秒）----" | tee -a "$LOG_FILE"
  rm -f "$COVERAGE_FILE"
  CHECK_START_S=$(date +%s)
  set +e
  KE_TOKEN="$KE_API_KEY" npx --yes "tsx@$TSX_VERSION" "$KE_REPO/$ENTRY" \
    --server "$KE_SERVER_URL" \
    --snapshot "$COVERAGE_SNAPSHOT" \
    --chains "$CHAINS_PATH" \
    --out "$COVERAGE_FILE" \
    2>&1 | KE_SCRUB_KEY="$KE_API_KEY" awk '
    BEGIN { key = ENVIRON["KE_SCRUB_KEY"]; n = length(key) }
    {
      if (n > 0) {
        while ((i = index($0, key)) > 0) $0 = substr($0, 1, i - 1) "***" substr($0, i + n)
      }
      print
    }' | tee -a "$LOG_FILE"
  RC=${PIPESTATUS[0]}
  set -e
  echo "检查脚本退出码：${RC}（用时 $(( $(date +%s) - CHECK_START_S )) 秒）"
  if grep -qE 'Bearer [A-Za-z0-9_-]{16,}|aos_[A-Za-z0-9]{16,}' "$LOG_FILE"; then
    sed -E 's/Bearer [A-Za-z0-9_-]{16,}/Bearer ***REDACTED***/g; s/aos_[A-Za-z0-9]{16,}/aos_***REDACTED***/g' \
      "$LOG_FILE" > "$LOG_FILE.tmp"
    mv "$LOG_FILE.tmp" "$LOG_FILE"
    echo "::warning::贯通率检查脚本的输出里发现令牌形态的串，已在 golden-chains.log 中脱敏（日志正文未回显）"
  fi

  # ---- ③ 读这一轮的结果：先确认产物在且形状对（不对即出错，不重试），再按阈值比较 ----
  if [ "$RC" -ne 0 ]; then
    fail "贯通率检查脚本运行出错（退出码 ${RC}）——详见 golden-chains.log 与 chain-coverage.json"
  fi
  [ -s "$COVERAGE_FILE" ] || fail "贯通率检查脚本没有写出产物 chain-coverage.json"
  jq -e '(.total | type == "number") and (.passed | type == "number") and (.coverage | type == "number") and (.failed | type == "array") and .total > 0' \
    "$COVERAGE_FILE" >/dev/null \
    || fail "chain-coverage.json 的形状不对（须含数值 total、passed、coverage 与数组 failed）"
  PASSED=$(jq -r '.passed' "$COVERAGE_FILE")
  TOTAL=$(jq -r '.total' "$COVERAGE_FILE")
  COVERAGE=$(jq -r '.coverage' "$COVERAGE_FILE")
  ELAPSED_S=$(( $(date +%s) - START_S ))
  if jq -e --argjson min "$MIN_COVERAGE" '.coverage >= $min' "$COVERAGE_FILE" >/dev/null; then
    RESULT=PASS
    break
  fi
  if [ $((ELAPSED_S + WAIT_STEP_S)) -ge "$WAIT_MAX_S" ]; then
    echo "   第 ${ATTEMPT} 次检查：${PASSED}/${TOTAL} = ${COVERAGE}，低于阈值 ${MIN_COVERAGE}；已到等待时限（${WAIT_MAX_S} 秒）"
    break
  fi
  echo "   第 ${ATTEMPT} 次检查：${PASSED}/${TOTAL} = ${COVERAGE}，低于阈值 ${MIN_COVERAGE}——${WAIT_STEP_S} 秒后重查（已等 ${ELAPSED_S} 秒，最多等 ${WAIT_MAX_S} 秒）"
  sleep "$WAIT_STEP_S"
done
echo "== 贯通率：${PASSED}/${TOTAL} = ${COVERAGE}（阈值 ${MIN_COVERAGE}；共检查 ${ATTEMPT} 次，等待计时 $(( $(date +%s) - START_S )) 秒）：${RESULT} =="
if [ "$RESULT" != "PASS" ]; then
  FAILED_IDS=$(jq -r '[.failed[].id] | join(" ")' "$COVERAGE_FILE")
  [ -n "$FAILED_IDS" ] && echo "   未通过的链路：${FAILED_IDS}"
  echo "::error title=黄金链路贯通率 ${RESULT}::${PASSED}/${TOTAL} = ${COVERAGE}，低于阈值 ${MIN_COVERAGE}（已等待重试 ${ATTEMPT} 次）——详见产物 chain-coverage.json 与 golden-chains.log"
  exit 1
fi
