#!/usr/bin/env bash
# ============================================================
# leads-background 一键更新脚本（GitHub API + 本地基线保护版）
#
# 数据源：GitHub Contents API（无需认证即可读公开仓库）
#   - 元数据：GET /repos/<repo>/contents/<file>  -> sha / size / download_url
#   - 内容：优先 Accept: application/vnd.github.raw，失败回退 download_url
#   - 下载内容一律校验 git blob SHA 与 API 返回的 sha 一致，防止截断/代理页污染
#
# 同步策略（由同目录 update-config.json 控制）：
#   - baseline = 本地副本所基于的上游 SHA
#   - 上游 SHA 未变：本地有定制则保留，不覆盖
#   - 上游 SHA 变化：protect 文件保存为 <file>.new 不覆盖；sync 文件备份 <file>.bak 后替换
#   - update.sh 始终强制 protect，运行中的脚本不会把自己覆盖掉
#   - 任何接口异常都保留本地文件并返回退出码 2
#
# 用法（与旧版保持一致，另加两个可选参数）:
#   bash update.sh                       更新所有已安装 Agent 的 skill 目录
#   bash update.sh -q                    静默模式（仅真更新时才输出）
#   bash update.sh codex                 只更新指定 Agent（workbuddy/codex/claude/cursor）
#   bash update.sh --dir /自定义路径      更新自定义目录
#   bash update.sh --repo owner/name     临时改用其他上游仓库（适合自建 fork）
#   bash update.sh --branch main         临时改用其他分支
# 也可用环境变量 LEADS_BACKGROUND_REPO / LEADS_BACKGROUND_BRANCH 覆盖 source。
# 依赖: curl、python3（macOS 自带 bash 3.2 兼容，未用关联数组）
# ============================================================
set -uo pipefail

QUIET=0
TARGETS=()
CLI_REPO=""
CLI_BRANCH=""
FILES=(SKILL.md README.md update.sh)

info() { if [ "$QUIET" -eq 0 ]; then echo "$@"; fi; }

if ! command -v curl >/dev/null 2>&1; then
  echo "❌ 未找到 curl，无法调用 GitHub API" >&2
  exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "❌ 未找到 python3，无法解析 GitHub API 返回内容" >&2
  exit 2
fi

# 已知 Agent 的 skill 目录（并行数组，兼容 bash 3.2）
AGENT_NAMES=(workbuddy codex claude cursor)
AGENT_DIRS=(
  "$HOME/.workbuddy/skills/leads-background"
  "$HOME/.codex/skills/leads-background"
  "$HOME/.claude/skills/leads-background"
  "$HOME/.cursor/skills/leads-background"
)

resolve_agent_dir() {
  local name="$1" i
  for i in "${!AGENT_NAMES[@]}"; do
    if [ "${AGENT_NAMES[$i]}" = "$name" ]; then
      echo "${AGENT_DIRS[$i]}"
      return 0
    fi
  done
  return 1
}

# 解析参数
ARGS=("$@")
i=0
while [ "$i" -lt "${#ARGS[@]}" ]; do
  a="${ARGS[$i]}"
  case "$a" in
    -q|--quiet) QUIET=1 ;;
    --dir)
      i=$((i+1))
      if [ "$i" -lt "${#ARGS[@]}" ]; then TARGETS+=("${ARGS[$i]}"); fi
      ;;
    --repo)
      i=$((i+1))
      if [ "$i" -lt "${#ARGS[@]}" ]; then CLI_REPO="${ARGS[$i]}"; fi
      ;;
    --branch)
      i=$((i+1))
      if [ "$i" -lt "${#ARGS[@]}" ]; then CLI_BRANCH="${ARGS[$i]}"; fi
      ;;
    *)
      d=$(resolve_agent_dir "$a")
      if [ -n "$d" ]; then
        TARGETS+=("$d")
      else
        echo "⚠️  未知 Agent: $a（可用: ${AGENT_NAMES[*]}）" >&2
      fi
      ;;
  esac
  i=$((i+1))
done

if [ "${#TARGETS[@]}" -eq 0 ]; then
  for i in "${!AGENT_NAMES[@]}"; do
    d="${AGENT_DIRS[$i]}"
    if [ -d "$d" ]; then TARGETS+=("$d"); fi
  done
  if [ "${#TARGETS[@]}" -eq 0 ]; then
    TARGETS+=("${AGENT_DIRS[0]}")
  fi
fi

# 自动检测本地代理（沿用旧版行为）
detect_proxy() {
  local p=""
  p=$(git config --global --get http.proxy 2>/dev/null)
  if [ -n "$p" ]; then echo "$p"; return 0; fi
  for port in 7890 7897 10809 1080 8080; do
    if curl -s -o /dev/null --connect-timeout 2 -x "http://127.0.0.1:${port}" "http://www.gstatic.com/generate_204" 2>/dev/null; then
      echo "http://127.0.0.1:${port}"
      return 0
    fi
  done
  return 1
}
PROXY=""
PROXY=$(detect_proxy) || true
CURL_EXTRA=""
if [ -n "$PROXY" ]; then
  CURL_EXTRA="-x $PROXY"
  export http_proxy="$PROXY" https_proxy="$PROXY"
  info "   已检测到本地代理: $PROXY"
fi

# ---------- Python 辅助：读配置 / 写基线 / 算 git blob SHA ----------
read_source() {
  python3 - "$1" "$CLI_REPO" "$CLI_BRANCH" <<'PY'
import json, sys, os
cfg, cli_repo, cli_branch = sys.argv[1], sys.argv[2], sys.argv[3]
repo = os.environ.get("LEADS_BACKGROUND_REPO", "")
branch = os.environ.get("LEADS_BACKGROUND_BRANCH", "")
try:
    d = json.load(open(cfg, encoding="utf-8"))
    s = d.get("source", {}) if isinstance(d, dict) else {}
    repo = repo or s.get("repo", "")
    branch = branch or s.get("branch", "")
except Exception:
    pass
print(cli_repo or repo or "782809534-pixel/leads-background")
print(cli_branch or branch or "main")
PY
}

create_config() {
  python3 - "$1" <<'PY'
import json, sys, os, tempfile
cfg = sys.argv[1]
d = {
    "version": 1,
    "source": {"repo": "782809534-pixel/leads-background", "branch": "main"},
    "files": {f: {"mode": "sync", "baseline": ""}
              for f in ("SKILL.md", "README.md", "update.sh")},
}
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(cfg) or ".", prefix=".update-config.")
with os.fdopen(fd, "w", encoding="utf-8") as out:
    json.dump(d, out, ensure_ascii=False, indent=2)
    out.write("\n")
os.replace(tmp, cfg)
PY
}

read_file_config() {
  python3 - "$1" "$2" <<'PY'
import json, sys
cfg, name = sys.argv[1], sys.argv[2]
baseline, mode = "", "sync"
try:
    d = json.load(open(cfg, encoding="utf-8"))
    e = (d.get("files", {}) or {}).get(name, {}) or {}
    baseline = str(e.get("baseline") or "")
    mode = str(e.get("mode") or "sync")
except Exception:
    pass
print(baseline)
print(mode)
PY
}

set_baseline() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys, os, tempfile
cfg, name, sha = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    d = json.load(open(cfg, encoding="utf-8"))
except Exception:
    d = {"version": 1, "source": {}, "files": {}}
d.setdefault("files", {}).setdefault(name, {})["baseline"] = sha
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(cfg) or ".", prefix=".update-config.")
with os.fdopen(fd, "w", encoding="utf-8") as out:
    json.dump(d, out, ensure_ascii=False, indent=2)
    out.write("\n")
os.replace(tmp, cfg)
PY
}

blob_sha() {
  python3 - "$1" <<'PY'
import hashlib, sys
try:
    b = open(sys.argv[1], "rb").read()
except Exception:
    sys.exit(1)
sys.stdout.write(hashlib.sha1(b"blob " + str(len(b)).encode() + b"\0" + b).hexdigest())
PY
}

fetch_api() {
  local url="$1" accept="$2" dest="$3"
  curl -sSL --http1.1 --connect-timeout 10 --max-time 90 $CURL_EXTRA \
    -H "Accept: ${accept}" -o "$dest" -w '%{http_code}' "$url"
}

parse_meta() {
  python3 - "$1" 2>/dev/null <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        data = json.load(fh)
except Exception:
    data = {}
for key in ("sha", "size", "download_url", "message"):
    value = data.get(key)
    text = "" if value is None else str(value).replace("\n", " ").replace("\r", " ")
    print("%s=%s" % (key, text))
PY
}

api_message() {
  python3 - "$1" 2>/dev/null <<'PY' || true
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        data = json.load(fh)
    msg = data.get("message")
    if msg:
        print(str(msg).replace("\n", " ").replace("\r", " ")[:200])
except Exception:
    pass
PY
}

# API_BASE / REPO / BRANCH 在 update_dir 内按目录配置刷新
REPO=""
BRANCH=""
API_BASE=""

fetch_content() {
  local f="$1" dl="$2" dest="$3" code rc
  LAST_HTTP=""
  : > "$dest"
  code=$(fetch_api "${API_BASE}/${f}?ref=${BRANCH}" "application/vnd.github.raw" "$dest"); rc=$?
  LAST_HTTP="$code"
  if [ "$rc" -eq 0 ] && [ "$code" = "200" ] && [ -s "$dest" ]; then return 0; fi
  if [ -n "$dl" ]; then
    : > "$dest"
    code=$(fetch_api "$dl" "application/vnd.github.raw" "$dest"); rc=$?
    LAST_HTTP="$code"
    if [ "$rc" -eq 0 ] && [ "$code" = "200" ] && [ -s "$dest" ]; then return 0; fi
  fi
  return 1
}

update_dir() {
  local TARGET_DIR="$1"
  local cfg="$TARGET_DIR/update-config.json"
  local changed=0 had_error=0
  local f local_path old_size meta_tmp remote_tmp code rc
  local meta_sha meta_size meta_download_url meta_message msg new_size new_sha local_sha baseline mode

  mkdir -p "$TARGET_DIR" || { echo "❌ 无法创建目标目录: $TARGET_DIR" >&2; return 2; }
  if [ ! -f "$cfg" ]; then
    create_config "$cfg" || { echo "❌ 无法创建配置文件: $cfg" >&2; return 2; }
    info "   已生成默认配置: $cfg"
  fi

  { read -r REPO; read -r BRANCH; } < <(read_source "$cfg")
  API_BASE="https://api.github.com/repos/${REPO}/contents"

  meta_tmp=$(mktemp 2>/dev/null) || return 2
  remote_tmp=$(mktemp 2>/dev/null) || { rm -f "$meta_tmp"; return 2; }

  info "   源: ${REPO}@${BRANCH}"

  for f in "${FILES[@]}"; do
    rm -f "$meta_tmp" "$remote_tmp"
    : > "$meta_tmp"; : > "$remote_tmp"
    local_path="$TARGET_DIR/$f"
    old_size=0
    if [ -f "$local_path" ]; then old_size=$(wc -c < "$local_path" | tr -d ' '); fi

    # 1) 元数据
    code=$(fetch_api "${API_BASE}/${f}?ref=${BRANCH}" "application/vnd.github+json" "$meta_tmp"); rc=$?
    if [ "$rc" -ne 0 ] || [ "$code" != "200" ]; then
      msg=$(api_message "$meta_tmp")
      echo "  ❌ 获取 $f 版本信息失败 (HTTP ${code:-无响应}${msg:+: $msg})，保留本地文件" >&2
      had_error=1
      continue
    fi

    meta_sha="" meta_size="" meta_download_url="" meta_message=""
    while IFS='=' read -r key value; do
      case "$key" in
        sha) meta_sha="$value" ;;
        size) meta_size="$value" ;;
        download_url) meta_download_url="$value" ;;
        message) meta_message="$value" ;;
      esac
    done < <(parse_meta "$meta_tmp")

    case "$meta_size" in
      ''|*[!0-9]*) meta_size="" ;;
    esac
    if [ -z "$meta_sha" ] || [ -z "$meta_size" ] || [ -n "$meta_message" ]; then
      msg=${meta_message:-"API 返回缺少 sha/size 字段"}
      echo "  ❌ $f 版本信息解析失败 ($msg)，保留本地文件" >&2
      had_error=1
      continue
    fi

    # 2) 内容（即便字节数一致也下载校验，防止同长度不同内容）
    if ! fetch_content "$f" "$meta_download_url" "$remote_tmp"; then
      echo "  ❌ $f 内容下载失败 (HTTP ${LAST_HTTP:-无响应})，保留本地文件" >&2
      had_error=1
      continue
    fi
    new_size=$(wc -c < "$remote_tmp" | tr -d ' ')
    if [ "$new_size" -lt 100 ]; then
      echo "  ⚠️  $f 远端内容异常小 (${new_size} 字节)，保留本地文件" >&2
      had_error=1
      continue
    fi
    new_sha=$(blob_sha "$remote_tmp")
    if [ "$new_sha" != "$meta_sha" ]; then
      echo "  ❌ $f 内容 SHA 校验失败 (期望 ${meta_sha:0:8}，实际 ${new_sha:0:8})，保留本地文件" >&2
      had_error=1
      continue
    fi

    # 3) 按本地策略决定如何处理
    { read -r baseline; read -r mode; } < <(read_file_config "$cfg" "$f")
    if [ "$f" = "update.sh" ]; then mode="protect"; fi   # 运行中的脚本绝不自我覆盖

    if [ ! -f "$local_path" ]; then
      if mv -f "$remote_tmp" "$local_path"; then
        set_baseline "$cfg" "$f" "$meta_sha"
        echo "  ✅ $f 本地缺失，已安装 -> ${new_size} 字节 (sha ${meta_sha:0:8})"
        changed=1
      else
        echo "  ❌ $f 安装失败，保留现状" >&2
        had_error=1
      fi
      continue
    fi

    if [ "$meta_sha" = "$baseline" ]; then
      local_sha=$(blob_sha "$local_path")
      if [ "$local_sha" = "$meta_sha" ]; then
        info "  ✅ $f 已是最新 (${new_size} 字节, sha ${meta_sha:0:8})，跳过"
      else
        info "  🔒 $f 检测到本地定制，保留本地版本（上游 sha ${meta_sha:0:8} 未变化）"
      fi
      continue
    fi

    # 上游出现新版本；若远端内容与本地完全一致（例如本地已推送），只刷新基线
    local_sha=$(blob_sha "$local_path")
    if [ "$local_sha" = "$meta_sha" ]; then
      if set_baseline "$cfg" "$f" "$meta_sha"; then
        info "  ✅ $f 内容与远端一致 (sha ${meta_sha:0:8})，仅刷新基线"
      else
        info "  ✅ $f 内容与远端一致 (sha ${meta_sha:0:8})，基线写入失败"
      fi
      continue
    fi

    # 上游出现新版本
    if [ "$mode" = "protect" ]; then
      if cp -f "$remote_tmp" "$local_path.new" && set_baseline "$cfg" "$f" "$meta_sha"; then
        echo "  ⚠️  $f 上游有新版本 (sha ${meta_sha:0:8})，已存为 ${f}.new，未覆盖本地；请人工比对后决定是否替换"
        changed=1
      else
        echo "  ❌ $f 新版本暂存失败，保留本地文件" >&2
        had_error=1
      fi
    else
      if cp -p "$local_path" "$local_path.bak" && mv -f "$remote_tmp" "$local_path" && set_baseline "$cfg" "$f" "$meta_sha"; then
        echo "  🔄 $f 已按上游更新 -> ${new_size} 字节 (sha ${meta_sha:0:8})，旧版备份为 ${f}.bak"
        changed=1
      else
        echo "  ❌ $f 替换失败，保留本地文件" >&2
        had_error=1
      fi
    fi
  done

  rm -f "$meta_tmp" "$remote_tmp"
  if [ "$had_error" -eq 1 ]; then return 2; fi
  if [ "$changed" -eq 1 ]; then
    echo "📍 $TARGET_DIR 状态已变化，重启对应 Agent 对话即可加载。"
    return 1
  fi
  info "📍 $TARGET_DIR 全部已是最新。"
  return 0
}

OVERALL=0
for t in "${TARGETS[@]}"; do
  echo ""
  echo "==> $t"
  update_dir "$t"
  rc=$?
  if [ "$rc" -eq 1 ]; then OVERALL=1; fi
  if [ "$rc" -eq 2 ]; then exit 2; fi
done

echo ""
if [ "$OVERALL" -eq 0 ]; then
  info "🎉 全部已是最新，无需更新！"
else
  for t in "${TARGETS[@]}"; do
    for f in "${FILES[@]}"; do
      if [ -f "$t/$f.new" ]; then
        echo "📌 待人工审核: $t/$f.new"
      fi
    done
  done
fi
