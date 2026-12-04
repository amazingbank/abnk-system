#!/usr/bin/env bash
# =============================================================================
# 对比段门控 + 检出 KE 仓的对比脚本（KE 贯通回归流水线 B——对比段 ①）
# -----------------------------------------------------------------------------
# 用法：KE_REPO_TOKEN=<Azure DevOps 只读 PAT> [KE_COMMIT=<提交号|分支|标签>] \
#         [KE_REPO_URL=<url>] [KE_REGRESSION_OUT_DIR=<dir>] [KE_REPO_DIR=<dir>] \
#         bash ke-regression/scripts/checkout-ke-scripts.sh
# 门控（任一缺失 → 对比段跳过：打一行 ::notice::，退出码 0，GITHUB_OUTPUT enabled=false，
#       作业照常成功——令牌尚未配置期间的运行因此仍然全绿）：
#       - KE_COMMIT 为空：没有对比脚本与预期清单的取用点
#       - KE_REPO_TOKEN 为空：仓库 secret 尚未配置
# 检出（启用时）：
#       git clone --filter=blob:none --sparse <KE_REPO_URL>   → 提交与树全量、blob 按需
#       git sparse-checkout set <compare.sparsePath>          → 只物化 aos/scripts/regression
#       取 KE_COMMIT：提交已在本地（默认分支历史上的提交）→ 直接检出；否则
#       git fetch --depth 1 origin <KE_COMMIT> 失败 → 提示改填分支 / 标签并非零退出
#       git checkout --detach → 记录 git rev-parse HEAD 供报告引用
# 认证（令牌不进 URL、不落盘、不进命令行）：
#       GIT_ASKPASS 指向一个从环境变量 KE_REPO_TOKEN 读令牌的临时脚本（权限 700，
#       本体不含令牌，退出时删除）；GIT_TERMINAL_PROMPT=0 禁止交互；关闭 credential
#       helper（不缓存）。全程不开 set -x。
# 输出：GITHUB_OUTPUT enabled=<true|false> ke_repo_dir=<目录> ke_commit_sha=<40 位哈希>
# 产物：clone-ke-repo.log（clone / sparse-checkout / fetch / checkout 的 stderr，已脱敏）
# 锁文件读取：keRepoUrl、compare.sparsePath（repos.lock.json）
# =============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LOCK_FILE="$SCRIPT_DIR/../repos.lock.json"
OUT_DIR="${KE_REGRESSION_OUT_DIR:-$PWD/ke-regression-out}"
TMP_BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"

out() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi
}
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# ---- ① 门控：缺 ke_commit 或缺 KE_REPO_TOKEN → 跳过（不是失败）----
if [ -z "${KE_COMMIT:-}" ]; then
  echo "::notice title=对比段跳过::未填 ke_commit（KE 仓对比脚本与预期清单的取用点）。启用方法：手动触发时填入 KE 仓（asdm-ontology-research）的提交号 / 分支 / 标签，或经 repository_dispatch 的 client_payload.ke_commit 传入；同时需配置仓库 secret KE_REPO_TOKEN（Azure DevOps 只读令牌，见 ke-regression/README.md）。本次只做导入。"
  out "enabled=false"
  exit 0
fi
if [ -z "${KE_REPO_TOKEN:-}" ]; then
  echo "::notice title=对比段跳过::ke_commit=${KE_COMMIT} 已填，但仓库 secret KE_REPO_TOKEN 未配置。配置方法：Azure DevOps 签发个人访问令牌（范围只给 Code → Read，有效期按组织策略），由仓库管理员在 Settings → Secrets and variables → Actions 新建 KE_REPO_TOKEN 后重新触发。本次只做导入。"
  out "enabled=false"
  exit 0
fi
out "enabled=true"

for tool in git jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then fail "指令 $tool 不可用"; fi
done
[ -f "$LOCK_FILE" ] || fail "锁文件不存在：$LOCK_FILE"
mkdir -p "$OUT_DIR"
REPO_DIR="${KE_REPO_DIR:-$(mktemp -d "$TMP_BASE/ke-repo.XXXXXX")}"

# ---- ② 读锁文件：KE 仓地址与稀疏检出目录 ----
KE_REPO_URL="${KE_REPO_URL:-$(jq -r '.keRepoUrl // empty' "$LOCK_FILE")}"
SPARSE_PATH=$(jq -r '.compare.sparsePath // empty' "$LOCK_FILE")
[ -n "$KE_REPO_URL" ] || fail "$LOCK_FILE 缺少 keRepoUrl（KE 仓地址）"
[ -n "$SPARSE_PATH" ] || fail "$LOCK_FILE 缺少 compare.sparsePath（稀疏检出目录）"
# 地址必须是 HTTPS（或本地冒烟用的 file://）且不含 userinfo（凭证不得进 URL）；目录必须是仓内相对路径
if { [[ "$KE_REPO_URL" != https://* ]] && [[ "$KE_REPO_URL" != file://* ]]; } || [[ "$KE_REPO_URL" == *@* ]]; then
  fail "keRepoUrl 必须是不含用户信息的 HTTPS 地址（本地冒烟可用 file://）"
fi
if ! [[ "$SPARSE_PATH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ "$SPARSE_PATH" == *..* ]]; then
  fail "compare.sparsePath 不是合法的仓内相对路径：$SPARSE_PATH"
fi
# ke_commit 来自工作流输入 / client_payload：只允许 git 引用名与哈希的字符集（防选项注入）
if ! [[ "$KE_COMMIT" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
  fail "ke_commit 含非法字符（只允许字母、数字、. _ / -）：$KE_COMMIT"
fi

# ---- ③ 临时 askpass 脚本：从环境变量读令牌（本体不含令牌），权限 700，退出即删 ----
ASKPASS=$(mktemp "$TMP_BASE/ke-askpass.XXXXXX")
ERR_LOG=$(mktemp "$TMP_BASE/ke-clone-err.XXXXXX")
trap 'rm -f "$ASKPASS" "$ERR_LOG"' EXIT
cat > "$ASKPASS" <<'EOF'
#!/usr/bin/env bash
# git 凭证助手：口令取自环境变量 KE_REPO_TOKEN；本脚本不含令牌、不写日志
case "$1" in
  *[Uu]sername*) echo "pat" ;;
  *[Pp]assword*) echo "${KE_REPO_TOKEN:-}" ;;
  *) echo "" ;;
esac
EOF
chmod 700 "$ASKPASS"
export GIT_ASKPASS="$ASKPASS"
export GIT_TERMINAL_PROMPT=0

# stderr 一律先落临时文件，脱敏（密钥本体 → ***；令牌形态兜底）后再进产物
save_log() {
  KE_SCRUB_KEY="$KE_REPO_TOKEN" awk '
    BEGIN { key = ENVIRON["KE_SCRUB_KEY"]; n = length(key) }
    {
      if (n > 0) {
        while ((i = index($0, key)) > 0) $0 = substr($0, 1, i - 1) "***" substr($0, i + n)
      }
      print
    }' "$ERR_LOG" > "$OUT_DIR/clone-ke-repo.log"
  if grep -qE 'Bearer [A-Za-z0-9_-]{16,}|aos_[A-Za-z0-9]{16,}' "$OUT_DIR/clone-ke-repo.log"; then
    sed -E 's/Bearer [A-Za-z0-9_-]{16,}/Bearer ***REDACTED***/g; s/aos_[A-Za-z0-9]{16,}/aos_***REDACTED***/g' \
      "$OUT_DIR/clone-ke-repo.log" > "$OUT_DIR/clone-ke-repo.log.tmp"
    mv "$OUT_DIR/clone-ke-repo.log.tmp" "$OUT_DIR/clone-ke-repo.log"
    echo "::warning::KE 仓检出输出里发现令牌形态的串，已在 clone-ke-repo.log 中脱敏"
  fi
  tail -n 20 "$OUT_DIR/clone-ke-repo.log" >&2 || true
}
gitx() {
  git -c credential.helper= "$@" 2>>"$ERR_LOG"
}

# ---- ④ 稀疏检出：blobless clone → 只物化 compare.sparsePath ----
echo "== clone KE 仓（blobless + sparse）→ $REPO_DIR =="
if ! gitx clone --quiet --filter=blob:none --sparse "$KE_REPO_URL" "$REPO_DIR"; then
  save_log
  fail "clone KE 仓失败（${KE_REPO_URL}）——检查 KE_REPO_TOKEN 是否有效、是否有该项目的 Code → Read 权限"
fi
if ! gitx -C "$REPO_DIR" sparse-checkout set "$SPARSE_PATH"; then
  save_log
  fail "稀疏检出 $SPARSE_PATH 失败"
fi

# ---- ⑤ 取 ke_commit：本地已有则直接检出，否则向服务端按提交号抓取 ----
echo "== 取 ke_commit=${KE_COMMIT} =="
if gitx -C "$REPO_DIR" rev-parse --verify --quiet "${KE_COMMIT}^{commit}" >/dev/null; then
  TARGET="$KE_COMMIT"
else
  if ! gitx -C "$REPO_DIR" fetch --quiet --depth 1 origin "$KE_COMMIT"; then
    save_log
    echo "FAIL: 服务端未能提供 ${KE_COMMIT}——服务端不一定允许按提交号抓取；请改填该提交所在的分支或标签（ke_commit）" >&2
    exit 1
  fi
  TARGET="FETCH_HEAD"
fi
if ! gitx -C "$REPO_DIR" checkout --quiet --detach "$TARGET"; then
  save_log
  fail "检出 $KE_COMMIT 失败"
fi
KE_COMMIT_SHA=$(gitx -C "$REPO_DIR" rev-parse HEAD)
[ -d "$REPO_DIR/$SPARSE_PATH" ] || { save_log; fail "稀疏目录不存在：${SPARSE_PATH}（请核对锁文件 compare.sparsePath 与 ke_commit）"; }
save_log
echo "== KE 仓检出完成：ke_commit=${KE_COMMIT} → ${KE_COMMIT_SHA}（稀疏目录 ${SPARSE_PATH}）=="

out "ke_repo_dir=$REPO_DIR"
out "ke_commit_sha=$KE_COMMIT_SHA"
