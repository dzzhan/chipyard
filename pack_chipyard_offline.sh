#!/usr/bin/env bash
# =============================================================================
# pack_chipyard_offline.sh - 把当前已安装的 Chipyard 开发环境打成离线安装包
#
# 在"有环境"的机器上运行,生成的内容都放在本脚本所在目录:
#   chipyard-tree.tar.zst[.part-NN]   Chipyard 源码树 + .conda-env(含 RISC-V 工具链)
#   coursier-cache.tar.zst            Scala/sbt 依赖缓存 (~/.cache/coursier)
#   deps/debs/*.deb                   Ubuntu 22.04 上可能缺的系统包(zstd, libzstd1)
#   MANIFEST.env, SHA256SUMS, pack-*.log
# 然后把整个目录拷到无外网的 Ubuntu 22.04,运行 restore_chipyard_offline.sh。
#
# 默认不打包: .git/modules、software/firemarshal(按需求排除)
#             .conda-env/.condatmp、.conda-env/pkgs、.conda-lock-env、
#             tags 文件、日志、__pycache__ 等可再生/无用内容
#
# 用法: ./pack_chipyard_offline.sh [选项]
#   --cy-dir DIR        Chipyard 目录 (默认 /data/z00008191/chipyard)
#   --coursier-dir DIR  coursier 缓存 (默认 ~/.cache/coursier)
#   --out DIR           输出目录 (默认本脚本所在目录)
#   --level N           zstd 压缩级别 (默认 6)
#   --threads N         压缩线程数 (默认 全部核)
#   --split SIZE        分卷大小, 如 1900M; 0 表示不分卷 (默认 1900M, 兼容 FAT32 U盘)
#   --no-debs           不下载 .deb 依赖包
#   --force             即使有 sbt/java/verilator 进程在用该目录也继续
#   --dry-run           只做检查并打印将要排除的内容
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CY_DIR="/data/z00008191/chipyard"
COURSIER_DIR="$HOME/.cache/coursier"
OUT="$HERE"
LEVEL=6
THREADS=0
SPLIT="1900M"
GET_DEBS=1
FORCE=0
DRY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --cy-dir)       CY_DIR="$2"; shift 2;;
    --coursier-dir) COURSIER_DIR="$2"; shift 2;;
    --out)          OUT="$2"; shift 2;;
    --level)        LEVEL="$2"; shift 2;;
    --threads)      THREADS="$2"; shift 2;;
    --split)        SPLIT="$2"; shift 2;;
    --no-debs)      GET_DEBS=0; shift;;
    --force)        FORCE=1; shift;;
    --dry-run)      DRY=1; shift;;
    -h|--help)      sed -n '2,28p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done

mkdir -p "$OUT"
LOG="$OUT/pack-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m";  c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }

CY_PARENT="$(dirname "$CY_DIR")"
CY_NAME="$(basename "$CY_DIR")"
START_TS=$(date +%s)

# ----------------------------------------------------------------------------
step "1/6 环境检查"
# ----------------------------------------------------------------------------
[ -d "$CY_DIR/.conda-env/bin" ] || die "找不到 $CY_DIR/.conda-env, 请用 --cy-dir 指定 Chipyard 目录"
[ -d "$COURSIER_DIR" ]          || die "找不到 coursier 缓存 $COURSIER_DIR (用 --coursier-dir 指定)"
for t in tar zstd sha256sum split find df awk sed; do
  command -v "$t" >/dev/null 2>&1 || die "缺少命令: $t (zstd 可用 $CY_DIR/.conda-env/bin/zstd, 先 source env.sh)"
done
ok "必需命令齐全: tar zstd sha256sum split find df awk sed"
[ "$THREADS" = "0" ] && THREADS="$(nproc)"
ok "压缩参数: zstd -$LEVEL, ${THREADS} 线程, 分卷=$SPLIT"

# 正在使用该目录的进程会让缓存/编译产物处于不一致状态
busy="$(pgrep -af 'sbt-launch|FireSim-|sim_a7lite|simulator-chipyard|verilator_bin|bloop' 2>/dev/null | grep -F "$CY_DIR" | grep -v pgrep || true)"
if [ -n "$busy" ]; then
  echo "$busy" | cut -c1-160
  [ "$FORCE" = 1 ] && warn "有进程在使用 $CY_DIR, 按 --force 继续" || die "有进程在使用 $CY_DIR, 请先停止, 或加 --force"
else
  ok "没有 sbt/仿真进程在使用 $CY_DIR"
fi

avail_kb=$(df -Pk "$OUT" | awk 'NR==2{print $4}')
ok "输出目录 $OUT 可用空间 $((avail_kb/1024/1024)) GiB (压缩包预计 7~10 GiB)"
[ "$avail_kb" -gt $((15*1024*1024)) ] || warn "可用空间不足 15 GiB, 可能放不下"

# ----------------------------------------------------------------------------
step "2/6 排除规则"
# ----------------------------------------------------------------------------
EXC=(
  # 用户要求先不打包
  "$CY_NAME/.git/modules"
  "$CY_NAME/software/firemarshal/*"
  # 可再生 / 临时 / 无用
  "$CY_NAME/.conda-env/.condatmp"
  "$CY_NAME/.conda-env/pkgs"
  "$CY_NAME/.conda-lock-env"
  "$CY_NAME/.java_tmp"
  "$CY_NAME/.vscode"
  "$CY_NAME/tags"
  "$CY_NAME/sims/firesim/tags"
  "$CY_NAME/build-setup.log"
  "$CY_NAME/build-libfesvr.a.log"
  "$CY_NAME/init-submodules-no-riscv-tools.log"
  "__pycache__"
  "*.pyc"
)
TAR_EXC=()
for e in "${EXC[@]}"; do TAR_EXC+=("--exclude=$e"); printf "  排除: %s\n" "$e"; done

# 每个排除目录的当前大小(便于核对)
for d in .git/modules software/firemarshal .conda-env/.condatmp .conda-env/pkgs .conda-lock-env; do
  [ -e "$CY_DIR/$d" ] && printf "  %-34s %s\n" "$d" "$(du -sh "$CY_DIR/$d" 2>/dev/null | cut -f1)"
done
[ "$DRY" = 1 ] && { ok "--dry-run 结束"; exit 0; }

# ----------------------------------------------------------------------------
step "3/6 系统依赖包 (.deb, Ubuntu 22.04)"
# ----------------------------------------------------------------------------
# 目标机器只需要 glibc(Ubuntu 自带)和 zstd。其余工具(git/make/gcc/java/python/...)都在 .conda-env 里。
DEB_DIR="$OUT/deps/debs"
mkdir -p "$DEB_DIR"
if [ "$GET_DEBS" = 1 ]; then
  if ls "$DEB_DIR"/zstd_*.deb "$DEB_DIR"/libzstd1_*.deb >/dev/null 2>&1; then
    echo "  已有 .deb, 跳过下载"
  elif command -v apt-get >/dev/null 2>&1; then
    ( cd "$DEB_DIR" && apt-get download zstd libzstd1 2>&1 | grep -v "^W:" | tail -3 ) || warn "apt-get download 失败, 将不带 .deb(目标机需自备 zstd)"
  else
    warn "本机没有 apt-get, 不能下载 .deb"
  fi
fi
ls -1 "$DEB_DIR" 2>/dev/null | sed 's/^/  deb: /' || true

# ----------------------------------------------------------------------------
step "4/6 打包 Chipyard 源码树 + conda 环境"
# ----------------------------------------------------------------------------
rm -f "$OUT"/chipyard-tree.tar.zst "$OUT"/chipyard-tree.tar.zst.part-*
RAW_FILE="$(mktemp)"
t0=$(date +%s)
if [ "$SPLIT" = "0" ]; then
  tar --create --file=- --directory="$CY_PARENT" "${TAR_EXC[@]}" "$CY_NAME" \
    | tee >(wc -c > "$RAW_FILE") \
    | zstd -q -T"$THREADS" -"$LEVEL" -o "$OUT/chipyard-tree.tar.zst"
else
  tar --create --file=- --directory="$CY_PARENT" "${TAR_EXC[@]}" "$CY_NAME" \
    | tee >(wc -c > "$RAW_FILE") \
    | zstd -q -T"$THREADS" -"$LEVEL" \
    | split -b "$SPLIT" -d -a 2 - "$OUT/chipyard-tree.tar.zst.part-"
fi
# 不能用无参 wait: 日志用的 exec > >(tee) 也是后台作业, 会死等
for _ in $(seq 1 50); do [ -s "$RAW_FILE" ] && break; sleep 0.2; done
TREE_RAW=$(cat "$RAW_FILE"); rm -f "$RAW_FILE"
ok "源码树完成: 原始 $((TREE_RAW/1024/1024)) MiB, 用时 $(( $(date +%s)-t0 ))s"

# ----------------------------------------------------------------------------
step "5/6 打包 coursier 缓存"
# ----------------------------------------------------------------------------
rm -f "$OUT/coursier-cache.tar.zst"
CS_RAW=$(du -sb "$COURSIER_DIR" | cut -f1)
tar --create --file=- --directory="$(dirname "$COURSIER_DIR")" "$(basename "$COURSIER_DIR")" \
  | zstd -q -T"$THREADS" -"$LEVEL" -o "$OUT/coursier-cache.tar.zst"
ok "coursier 缓存完成: 原始 $((CS_RAW/1024/1024)) MiB"

# ----------------------------------------------------------------------------
step "6/6 清单与校验和"
# ----------------------------------------------------------------------------
glibc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
cat > "$OUT/MANIFEST.env" <<EOF
# 由 pack_chipyard_offline.sh 生成, restore 脚本读取
PACK_DATE="$(date '+%F %T')"
PACK_HOST="$(hostname)"
PACK_OS="$(. /etc/os-release; echo "$PRETTY_NAME")"
PACK_GLIBC="$glibc"
CANON_CY_DIR="$CY_DIR"
CANON_HOME="$HOME"
CANON_COURSIER_REL=".cache/$(basename "$COURSIER_DIR")"
TREE_RAW_BYTES=$TREE_RAW
COURSIER_RAW_BYTES=$CS_RAW
CHIPYARD_COMMIT="$(git -C "$CY_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
EXCLUDED="$(printf '%s;' "${EXC[@]}")"
EOF
# 只校验数据文件(脚本和文档可以事后修改)
( cd "$OUT" && find . -maxdepth 3 -type f \( -name '*.tar.zst*' -o -name '*.deb' -o -name MANIFEST.env \) | sort | xargs sha256sum > SHA256SUMS )
ok "SHA256SUMS 已生成 ($(wc -l < "$OUT/SHA256SUMS") 个文件)"

echo
echo "输出目录: $OUT"
ls -lh "$OUT" | sed 's/^/  /'
du -sh "$OUT" | sed 's/^/总大小: /'
echo "总耗时: $(( $(date +%s)-START_TS ))s"
echo "下一步: 把整个 $OUT 目录拷到目标 Ubuntu 22.04, 按 README_恢复说明.md 运行 restore_chipyard_offline.sh"
