#!/usr/bin/env bash
# =============================================================================
# pack_vlsi_offline.sh - 把 Chipyard VLSI (ASAP7 + Hammer + Yosys + OpenROAD + KLayout)
#                        相关代码、Python 依赖和工具链打成离线补充包
#
# 在"有环境"的机器上运行, 生成的内容放在本脚本所在目录 (与 Chipyard 主包同目录):
#   vlsi-tools-pdk.tar.zst[.part-NN]  /data/z00008191/opt/vlsi (ASAP7 PDK + ORFS + Yosys/OpenROAD/KLayout)
#   vlsi-chipyard-overlay.tar.zst     Chipyard vlsi/ 增量代码 + .conda-env 中的 hammer-vlsi[asap7]
#   MANIFEST_VLSI.env, SHA256SUMS_VLSI, pack-vlsi-*.log
#
# 默认排除:
#   opt/vlsi/asap7/.git (2.7 GiB git 历史)
#   opt/vlsi/asap7/asap7sc7p5t_27/LIB/CCS (2.6 GiB 未使用的 CCS 库; Hammer/OpenROAD 使用 LIB/NLDM)
#   __pycache__、*.pyc、conda 临时缓存
#
# 用法: ./pack_vlsi_offline.sh [选项]
#   --cy-dir DIR     Chipyard 目录 (默认 /data/z00008191/chipyard)
#   --vlsi-dir DIR   VLSI 工具与 PDK 目录 (默认 /data/z00008191/opt/vlsi)
#   --out DIR        输出目录 (默认本脚本所在目录)
#   --level N        zstd 压缩级别 (默认 6)
#   --threads N      压缩线程数 (默认 全部核)
#   --split SIZE     分卷大小, 如 1900M; 0 表示不分卷 (默认 1900M, 适配 GitHub LFS 2GB 上限)
#   --dry-run        只做检查并打印将要打包/排除的内容
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CY_DIR="/data/z00008191/chipyard"
VLSI_DIR="/data/z00008191/opt/vlsi"
OUT="$HERE"
LEVEL=6
THREADS=0
SPLIT="1900M"
DRY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --cy-dir)    CY_DIR="$2"; shift 2;;
    --vlsi-dir)  VLSI_DIR="$2"; shift 2;;
    --out)       OUT="$2"; shift 2;;
    --level)     LEVEL="$2"; shift 2;;
    --threads)   THREADS="$2"; shift 2;;
    --split)     SPLIT="$2"; shift 2;;
    --dry-run)   DRY=1; shift;;
    -h|--help)   sed -n '2,24p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done

mkdir -p "$OUT"
LOG="$OUT/pack-vlsi-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m"; c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }

VLSI_PARENT="$(dirname "$VLSI_DIR")"
VLSI_NAME="$(basename "$VLSI_DIR")"
START_TS=$(date +%s)

# ----------------------------------------------------------------------------
step "1/5 环境检查"
# ----------------------------------------------------------------------------
[ -d "$CY_DIR/vlsi" ]                      || die "找不到 $CY_DIR/vlsi"
[ -x "$CY_DIR/vlsi/example-vlsi-asap7-openroad" ] || die "找不到 $CY_DIR/vlsi/example-vlsi-asap7-openroad"
[ -d "$VLSI_DIR/asap7/asap7sc7p5t_27/LIB/NLDM" ]  || die "找不到 ASAP7 NLDM 库: $VLSI_DIR/asap7"
[ -x "$VLSI_DIR/conda-yosys/bin/yosys" ]          || die "找不到 yosys: $VLSI_DIR/conda-yosys/bin/yosys"
[ -x "$VLSI_DIR/conda-openroad/bin/openroad" ]    || die "找不到 openroad: $VLSI_DIR/conda-openroad/bin/openroad"
[ -x "$VLSI_DIR/conda-klayout/bin/klayout" ]      || die "找不到 klayout: $VLSI_DIR/conda-klayout/bin/klayout"

for t in tar zstd sha256sum split find df awk sed; do
  command -v "$t" >/dev/null 2>&1 || die "缺少命令: $t"
done
[ "$THREADS" = "0" ] && THREADS="$(nproc)"
ok "必需命令与 VLSI 工具齐全"
ok "压缩参数: zstd -$LEVEL, ${THREADS} 线程, 分卷=$SPLIT"

YOSYS_VER="$("$VLSI_DIR/conda-yosys/bin/yosys" -V 2>&1 | head -1)"
OPENROAD_VER="$("$VLSI_DIR/conda-openroad/bin/openroad" -version 2>&1 | head -1)"
KLAYOUT_VER="$("$VLSI_DIR/conda-klayout/bin/klayout" -v 2>&1 | head -1)"
HAMMER_VER="$("$CY_DIR/.conda-env/bin/python" -c "import importlib.metadata; print(importlib.metadata.version('hammer-vlsi'))" 2>/dev/null || echo unknown)"
ok "工具版本: Yosys=[$YOSYS_VER] | OpenROAD=[$OPENROAD_VER] | KLayout=[$KLAYOUT_VER] | hammer-vlsi=[$HAMMER_VER]"

avail_kb=$(df -Pk "$OUT" | awk 'NR==2{print $4}')
ok "输出目录 $OUT 可用空间 $((avail_kb/1024/1024)) GiB"

# ----------------------------------------------------------------------------
step "2/5 打包清单与排除规则"
# ----------------------------------------------------------------------------
EXC=(
  "$VLSI_NAME/asap7/.git"
  "$VLSI_NAME/asap7/asap7_pdk_r1p7/.git"
  "$VLSI_NAME/asap7/asap7sc7p5t_27/.git"
  "$VLSI_NAME/asap7/asap7sc7p5t_27/LIB/CCS"
  "__pycache__"
  "*.pyc"
  "*.pyo"
  "pkgs"
  ".condatmp"
)
TAR_EXC=()
for e in "${EXC[@]}"; do TAR_EXC+=("--exclude=$e"); printf "  排除: %s\n" "$e"; done

# Chipyard 侧增量文件 (相对于 $CY_DIR)
SITE_REL=".conda-env/lib/python3.10/site-packages"
OVERLAY_ITEMS=(
  "vlsi/tutorial.mk"
  "vlsi/example-vlsi-asap7-openroad"
  "vlsi/example-designs/asap7-openroad.yml"
  "vlsi/example-designs/asap7-openroad-rocket.yml"
)
# 追加 .conda-env 中安装的 hammer-vlsi[asap7] 及相关依赖包与入口脚本
shopt -s nullglob
for p in \
  "$CY_DIR/$SITE_REL"/hammer \
  "$CY_DIR/$SITE_REL"/hammer_vlsi-*.dist-info \
  "$CY_DIR/$SITE_REL"/gdspy \
  "$CY_DIR/$SITE_REL"/gdspy-*.dist-info \
  "$CY_DIR/$SITE_REL"/ruamel \
  "$CY_DIR/$SITE_REL"/ruamel.yaml-*.dist-info \
  "$CY_DIR/$SITE_REL"/numpy \
  "$CY_DIR/$SITE_REL"/numpy-*.dist-info \
  "$CY_DIR/$SITE_REL"/numpy.libs \
  "$CY_DIR/.conda-env/bin"/asap7_gds_scale \
  "$CY_DIR/.conda-env/bin"/f2py \
  "$CY_DIR/.conda-env/bin"/get-config \
  "$CY_DIR/.conda-env/bin"/hammer-generate-mdf \
  "$CY_DIR/.conda-env/bin"/hammer-shell-test \
  "$CY_DIR/.conda-env/bin"/hammer-vlsi \
  "$CY_DIR/.conda-env/bin"/readlink-array \
  "$CY_DIR/.conda-env/bin"/yaml2json
do
  OVERLAY_ITEMS+=("${p#"$CY_DIR/"}")
done
shopt -u nullglob

echo "  Chipyard 增量覆盖项 (${#OVERLAY_ITEMS[@]} 项):"
for item in "${OVERLAY_ITEMS[@]}"; do printf "    + %s\n" "$item"; done

[ "$DRY" = 1 ] && { ok "--dry-run 结束"; exit 0; }

# ----------------------------------------------------------------------------
step "3/5 打包 VLSI 工具与 ASAP7 PDK ($VLSI_DIR)"
# ----------------------------------------------------------------------------
rm -f "$OUT"/vlsi-tools-pdk.tar.zst "$OUT"/vlsi-tools-pdk.tar.zst.part-*
RAW_FILE="$(mktemp)"
t0=$(date +%s)
if [ "$SPLIT" = "0" ]; then
  tar --create --file=- --directory="$VLSI_PARENT" "${TAR_EXC[@]}" "$VLSI_NAME" \
    | tee >(wc -c > "$RAW_FILE") \
    | zstd -q -T"$THREADS" -"$LEVEL" -o "$OUT/vlsi-tools-pdk.tar.zst"
else
  # 若压缩后不超过分卷阈值, 仅保留单个 .tar.zst 避免产生无意义的 .part-00
  TMP_ZST="$OUT/.vlsi-tools-pdk.tar.zst.tmp"
  tar --create --file=- --directory="$VLSI_PARENT" "${TAR_EXC[@]}" "$VLSI_NAME" \
    | tee >(wc -c > "$RAW_FILE") \
    | zstd -q -T"$THREADS" -"$LEVEL" -o "$TMP_ZST"
  SPLIT_BYTES=$(numfmt --from=iec "$SPLIT" 2>/dev/null || echo 1992294400)
  ACTUAL_BYTES=$(stat -c%s "$TMP_ZST")
  if [ "$ACTUAL_BYTES" -gt "$SPLIT_BYTES" ]; then
    split -b "$SPLIT" -d -a 2 "$TMP_ZST" "$OUT/vlsi-tools-pdk.tar.zst.part-"
    rm -f "$TMP_ZST"
  else
    mv "$TMP_ZST" "$OUT/vlsi-tools-pdk.tar.zst"
  fi
fi
for _ in $(seq 1 50); do [ -s "$RAW_FILE" ] && break; sleep 0.2; done
VLSI_TOOLS_RAW=$(cat "$RAW_FILE"); rm -f "$RAW_FILE"
ok "VLSI 工具与 PDK 完成: 原始 $((VLSI_TOOLS_RAW/1024/1024)) MiB, 用时 $(( $(date +%s)-t0 ))s"

# ----------------------------------------------------------------------------
step "4/5 打包 Chipyard VLSI 代码与 Hammer 依赖覆盖包"
# ----------------------------------------------------------------------------
rm -f "$OUT/vlsi-chipyard-overlay.tar.zst"
RAW_FILE="$(mktemp)"
t0=$(date +%s)
tar --create --file=- --directory="$CY_DIR" --exclude='__pycache__' --exclude='*.pyc' "${OVERLAY_ITEMS[@]}" \
  | tee >(wc -c > "$RAW_FILE") \
  | zstd -q -T"$THREADS" -"$LEVEL" -o "$OUT/vlsi-chipyard-overlay.tar.zst"
for _ in $(seq 1 50); do [ -s "$RAW_FILE" ] && break; sleep 0.2; done
VLSI_OVERLAY_RAW=$(cat "$RAW_FILE"); rm -f "$RAW_FILE"
ok "Chipyard VLSI 增量包完成: 原始 $((VLSI_OVERLAY_RAW/1024/1024)) MiB, 用时 $(( $(date +%s)-t0 ))s"

# ----------------------------------------------------------------------------
step "5/5 清单与校验和"
# ----------------------------------------------------------------------------
glibc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
cat > "$OUT/MANIFEST_VLSI.env" <<EOF
# 由 pack_vlsi_offline.sh 生成, restore_vlsi_offline.sh 读取
VLSI_PACK_DATE="$(date '+%F %T')"
VLSI_PACK_HOST="$(hostname)"
VLSI_PACK_OS="$(. /etc/os-release; echo "$PRETTY_NAME")"
VLSI_PACK_GLIBC="$glibc"
CANON_CY_DIR="$CY_DIR"
CANON_VLSI_DIR="$VLSI_DIR"
VLSI_TOOLS_RAW_BYTES=$VLSI_TOOLS_RAW
VLSI_OVERLAY_RAW_BYTES=$VLSI_OVERLAY_RAW
YOSYS_VER="$YOSYS_VER"
OPENROAD_VER="$OPENROAD_VER"
KLAYOUT_VER="$KLAYOUT_VER"
HAMMER_VER="$HAMMER_VER"
VLSI_EXCLUDED="$(printf '%s;' "${EXC[@]}")"
EOF

( cd "$OUT" && find . -maxdepth 2 -type f \( -name 'vlsi-*.tar.zst*' -o -name MANIFEST_VLSI.env \) | sort | xargs sha256sum > SHA256SUMS_VLSI )
ok "SHA256SUMS_VLSI 已生成 ($(wc -l < "$OUT/SHA256SUMS_VLSI") 个文件)"

echo
echo "VLSI 补充包产物:"
ls -lh "$OUT"/vlsi-*.tar.zst* "$OUT"/MANIFEST_VLSI.env "$OUT"/SHA256SUMS_VLSI | sed 's/^/  /'
echo "总耗时: $(( $(date +%s)-START_TS ))s"
echo "下一步: 在目标机完成 restore_chipyard_offline.sh 后, 运行 ./restore_vlsi_offline.sh"
