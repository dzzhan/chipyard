#!/usr/bin/env bash
# =============================================================================
# restore_vlsi_offline.sh - 在无外网的 Ubuntu 22.04 上补充恢复 Chipyard VLSI 环境
#                           (ASAP7 PDK + ORFS + Yosys + OpenROAD + KLayout + Hammer)
#
# 前提:
#   1. 已通过 restore_chipyard_offline.sh 恢复主 Chipyard 环境 (/data/z00008191/chipyard)
#   2. 本脚本所在目录包含 pack_vlsi_offline.sh 生成的数据文件:
#        vlsi-tools-pdk.tar.zst[.part-NN]  vlsi-chipyard-overlay.tar.zst
#        MANIFEST_VLSI.env  SHA256SUMS_VLSI
#
# 流程: 1 环境检查 -> 2 校验和 -> 3 路径准备 -> 4 解包工具与覆盖包 -> 5 离线验证
#
# 用法: ./restore_vlsi_offline.sh [选项]
#   --check-only      只做环境检查, 不改动系统
#   --prefix DIR      安装到任意目录: 解到 DIR/opt/vlsi 与 DIR/chipyard (自动重定位路径)
#   --target DIR      试装模式: 解到 DIR/opt/vlsi 与 DIR/chipyard (不覆盖标准路径)
#   --force           目标 opt/vlsi 目录已存在时, 先改名备份再恢复
#   --skip-checksum   跳过 SHA256 校验
#   --no-verify       跳过离线验证
#   --yes             所有询问都回答 yes
#   -h, --help        显示本说明
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_ONLY=0; PREFIX=""; STAGE=""; FORCE=0; SKIP_SUM=0; DO_VERIFY=1; YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check-only)    CHECK_ONLY=1; shift;;
    --prefix)        PREFIX="$(readlink -m "$2")"; shift 2;;
    --target)        STAGE="$(readlink -m "$2")"; shift 2;;
    --force)         FORCE=1; shift;;
    --skip-checksum) SKIP_SUM=1; shift;;
    --no-verify)     DO_VERIFY=0; shift;;
    --yes|-y)        YES=1; shift;;
    -h|--help)       sed -n '2,24p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done
[ -n "$PREFIX" ] && [ -n "$STAGE" ] && { echo "--prefix 与 --target 不能同时使用"; exit 2; }

LOG="$HERE/restore-vlsi-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m"; c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
NWARN=0; NFAIL=0
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; NWARN=$((NWARN+1)); }
bad()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; NFAIL=$((NFAIL+1)); }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }

[ -f "$HERE/MANIFEST_VLSI.env" ] || die "找不到 $HERE/MANIFEST_VLSI.env"
# shellcheck disable=SC1091
. "$HERE/MANIFEST_VLSI.env"

VLSI_PARENT_CANON="$(dirname "$CANON_VLSI_DIR")"   # /data/z00008191/opt
VLSI_NAME="$(basename "$CANON_VLSI_DIR")"          # vlsi
if [ -n "$PREFIX" ]; then
  MODE="prefix"
  VLSI_PARENT="$PREFIX/opt"
  VLSI_DIR="$PREFIX/opt/$VLSI_NAME"
  CY_DIR="$PREFIX/$(basename "$CANON_CY_DIR")"
elif [ -n "$STAGE" ]; then
  MODE="stage"
  VLSI_PARENT="$STAGE/opt"
  VLSI_DIR="$STAGE/opt/$VLSI_NAME"
  CY_DIR="$STAGE/$(basename "$CANON_CY_DIR")"
else
  MODE="canonical"
  VLSI_PARENT="$VLSI_PARENT_CANON"
  VLSI_DIR="$CANON_VLSI_DIR"
  CY_DIR="$CANON_CY_DIR"
fi

OVERLAY_FILE="$HERE/vlsi-chipyard-overlay.tar.zst"

have_sudo() {
  [ "$(id -u)" = 0 ] && return 0
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n true 2>/dev/null && return 0
  [ "$YES" = 1 ] && return 1
  sudo -v 2>/dev/null
}
run_priv() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

# ----------------------------------------------------------------------------
step "1/5 环境检查  (模式: $MODE, VLSI: $VLSI_DIR, Chipyard: $CY_DIR)"
# ----------------------------------------------------------------------------
echo "包信息: 打包于 $VLSI_PACK_DATE ($VLSI_PACK_HOST, $VLSI_PACK_OS, glibc $VLSI_PACK_GLIBC)"
echo "工具版本: Yosys=[$YOSYS_VER] | OpenROAD=[$OPENROAD_VER] | KLayout=[$KLAYOUT_VER] | hammer-vlsi=[$HAMMER_VER]"

[ "$(uname -s)" = Linux ]  || bad "只支持 Linux"
[ "$(uname -m)" = x86_64 ] && ok "CPU 架构 x86_64" || bad "需要 x86_64"

if [ "$MODE" = canonical ] || [ "$MODE" = prefix ]; then
  [ -d "$CY_DIR/.conda-env/bin" ] && ok "已找到主 Chipyard 环境: $CY_DIR" \
    || bad "找不到 $CY_DIR/.conda-env (请先运行 restore_chipyard_offline.sh$([ "$MODE" = prefix ] && echo " --prefix $PREFIX"))"
  if [ -e "$VLSI_DIR" ] && [ -n "$(ls -A "$VLSI_DIR" 2>/dev/null)" ]; then
    [ "$FORCE" = 1 ] && warn "$VLSI_DIR 已存在, --force: 将改名备份" || bad "$VLSI_DIR 已存在且非空 (加 --force 备份后覆盖)"
  fi
fi

need_gb=$(( (VLSI_TOOLS_RAW_BYTES + VLSI_OVERLAY_RAW_BYTES) / 1024 / 1024 / 1024 + 3 ))
probe="$VLSI_PARENT"; while [ ! -e "$probe" ]; do probe="$(dirname "$probe")"; done
free_gb=$(df -Pk "$probe" | awk 'NR==2{printf "%d", $4/1024/1024}')
[ "$free_gb" -ge "$need_gb" ] && ok "磁盘: $probe 可用 ${free_gb} GiB (需要约 ${need_gb} GiB)" || bad "磁盘不足: 可用 ${free_gb} GiB < 需要 ${need_gb} GiB"

TOOLS_PARTS=()
for f in "$HERE"/vlsi-tools-pdk.tar.zst "$HERE"/vlsi-tools-pdk.tar.zst.part-*; do
  [ -e "$f" ] && TOOLS_PARTS+=("$f")
done
[ ${#TOOLS_PARTS[@]} -gt 0 ] && ok "找到 VLSI 工具与 PDK 归档 (${#TOOLS_PARTS[@]} 个文件)" || bad "缺少 vlsi-tools-pdk.tar.zst[.part-*]"
[ -f "$OVERLAY_FILE" ]       && ok "找到 Chipyard VLSI 增量覆盖包" || bad "缺少 vlsi-chipyard-overlay.tar.zst"

# 若系统没有 zstd 但用户目录已由主恢复脚本解出 zstd, 加入 PATH
DEPS_PREFIX="$HOME/.local/share/chipyard-offline-deps"
if ! command -v zstd >/dev/null 2>&1 && [ -x "$DEPS_PREFIX/usr/bin/zstd" ]; then
  export PATH="$DEPS_PREFIX/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$DEPS_PREFIX/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
fi
for t in tar zstd sha256sum cat; do
  command -v "$t" >/dev/null 2>&1 || bad "缺少命令: $t"
done

if unshare -Urn true 2>/dev/null; then NS_OK=1; ok "支持用户命名空间: 将在断网命名空间内验证"
else NS_OK=0; warn "不支持 unshare -Urn: 验证将不做网络隔离"; fi

if [ "$CHECK_ONLY" = 1 ]; then
  echo; echo "==== --check-only 结束: $NFAIL 项失败, $NWARN 项警告 ===="; [ "$NFAIL" = 0 ] && exit 0 || exit 1
fi
[ "$NFAIL" = 0 ] || die "环境检查有 $NFAIL 项失败, 请先处理"

# ----------------------------------------------------------------------------
step "2/5 校验 SHA256"
# ----------------------------------------------------------------------------
if [ "$SKIP_SUM" = 0 ]; then
  ( cd "$HERE" && sha256sum --quiet -c SHA256SUMS_VLSI ) && ok "SHA256SUMS_VLSI 校验通过" || die "SHA256SUMS_VLSI 校验失败"
else
  warn "已跳过 SHA256 校验"
fi

# ----------------------------------------------------------------------------
step "3/5 路径准备"
# ----------------------------------------------------------------------------
if [ "$MODE" = canonical ]; then
  if [ ! -d "$VLSI_PARENT" ]; then
    mkdir -p "$VLSI_PARENT" 2>/dev/null || { run_priv mkdir -p "$VLSI_PARENT" && run_priv chown "$(id -un):$(id -gn)" "$VLSI_PARENT"; }
  fi
fi
if [ -e "$VLSI_DIR" ] && [ -n "$(ls -A "$VLSI_DIR" 2>/dev/null)" ]; then
  bak="$VLSI_DIR.bak.$(date +%Y%m%d-%H%M%S)"; echo "  备份已有目录 -> $bak"; mv "$VLSI_DIR" "$bak"
fi
mkdir -p "$VLSI_PARENT" "$CY_DIR"
ok "目录就绪: $VLSI_PARENT, $CY_DIR"

# ----------------------------------------------------------------------------
step "4/5 解包 VLSI 工具/PDK 与 Chipyard 增量覆盖包"
# ----------------------------------------------------------------------------
t0=$(date +%s)
cat "${TOOLS_PARTS[@]}" | zstd -dc -T0 | tar -x --no-same-owner -C "$VLSI_PARENT"
ok "VLSI 工具与 ASAP7 PDK 解包完成 ($(( $(date +%s)-t0 ))s) -> $VLSI_DIR"

# 清理 .conda-env 中可能存在的旧版本 .dist-info / 包目录, 避免覆盖后元数据重复
SITE_DIR="$CY_DIR/.conda-env/lib/python3.10/site-packages"
if [ -d "$SITE_DIR" ]; then
  rm -rf \
    "$SITE_DIR"/hammer "$SITE_DIR"/hammer_vlsi-*.dist-info \
    "$SITE_DIR"/gdspy "$SITE_DIR"/gdspy-*.dist-info \
    "$SITE_DIR"/ruamel "$SITE_DIR"/ruamel.yaml-*.dist-info \
    "$SITE_DIR"/numpy "$SITE_DIR"/numpy-*.dist-info "$SITE_DIR"/numpy.libs
fi
t0=$(date +%s)
zstd -dc -T0 "$OVERLAY_FILE" | tar -x --no-same-owner -C "$CY_DIR"
ok "Chipyard VLSI 代码与 Hammer 覆盖包解包完成 ($(( $(date +%s)-t0 ))s) -> $CY_DIR"

if [ "$MODE" = prefix ]; then
  # 1) 重定位 Hammer/ASAP7 YAML 配置中的 VLSI 路径
  for f in "$CY_DIR/vlsi/example-designs"/asap7-openroad*.yml; do
    [ -f "$f" ] && sed -i "s|$CANON_VLSI_DIR|$VLSI_DIR|g" "$f"
  done
  # 2) 重定位 opt/vlsi/conda-*/bin/* 与新解入的 hammer CLI shebang
  for d in "$VLSI_DIR"/conda-*/bin "$CY_DIR/.conda-env/bin"; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      head -c 2 "$f" 2>/dev/null | grep -q '^#!' || continue
      if head -n 1 "$f" 2>/dev/null | grep -q "$CANON_VLSI_DIR"; then
        sed -i "1s|$CANON_VLSI_DIR|$VLSI_DIR|g" "$f"
      fi
      if head -n 1 "$f" 2>/dev/null | grep -q "/home/z00008191/chipyard\|$CANON_CY_DIR"; then
        sed -i "1s|/home/z00008191/chipyard|$CY_DIR|g; 1s|$CANON_CY_DIR|$CY_DIR|g" "$f"
      fi
    done
  done
  ok "已完成 VLSI --prefix 路径重定位 -> $VLSI_DIR, $CY_DIR"
fi

# ----------------------------------------------------------------------------
step "5/5 离线验证"
# ----------------------------------------------------------------------------
if [ "$DO_VERIFY" = 0 ]; then
  warn "按 --no-verify 跳过验证"
else
  VDIR="$(mktemp -d)"
  cat > "$VDIR/inner.sh" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
pass=0; fail=0
chk() { local name="$1"; shift; if out="$("$@" 2>&1)"; then printf "  [ OK ] %-28s %s\n" "$name" "$(echo "$out" | head -1 | cut -c1-80)"; pass=$((pass+1)); else printf "  [FAIL] %-28s\n%s\n" "$name" "$(echo "$out" | tail -5)"; fail=$((fail+1)); fi; }
chk "yosys"             "$CHECK_VLSI_DIR/conda-yosys/bin/yosys" -V
chk "openroad"          "$CHECK_VLSI_DIR/conda-openroad/bin/openroad" -version
chk "klayout"           "$CHECK_VLSI_DIR/conda-klayout/bin/klayout" -v
chk "ASAP7 NLDM libs"   bash -c "n=\$(ls '$CHECK_VLSI_DIR/asap7/asap7sc7p5t_27/LIB/NLDM'/*.lib.gz | wc -l); [ \$n -ge 20 ] && echo \"\$n .lib.gz files\""
chk "ASAP7 ORFS files"  bash -c "ls '$CHECK_VLSI_DIR/asap7-orfs/asap7_4x.lyt' '$CHECK_VLSI_DIR/asap7-orfs/rcx_patterns_4x.rules' '$CHECK_VLSI_DIR/asap7-orfs/setRC_4x.tcl' >/dev/null && echo 'lyt + rcx + setRC present'"
chk "VLSI configs"      bash -c "test -x '$CHECK_CY_DIR/vlsi/example-vlsi-asap7-openroad' && test -f '$CHECK_CY_DIR/vlsi/example-designs/asap7-openroad.yml' && echo 'driver + yml present'"
if [ -x "$CHECK_CY_DIR/.conda-env/bin/python" ]; then
  chk "hammer-vlsi + gdspy" "$CHECK_CY_DIR/.conda-env/bin/python" -c "import hammer, gdspy, ruamel.yaml, numpy; from hammer.technology.asap7 import gds_scale; import importlib.metadata as m; print('hammer-vlsi', m.version('hammer-vlsi'), 'gdspy', gdspy.__version__, 'numpy', numpy.__version__)"
  chk "hammer-vlsi CLI"     bash -c "PATH='$CHECK_CY_DIR/.conda-env/bin':\"\$PATH\" '$CHECK_CY_DIR/.conda-env/bin/hammer-vlsi' --help >/dev/null && echo 'hammer-vlsi --help ok'"
fi
echo "  汇总: 通过 $pass, 失败 $fail"
[ "$fail" = 0 ]
INNER
  chmod +x "$VDIR/inner.sh"
  export CHECK_VLSI_DIR="$VLSI_DIR" CHECK_CY_DIR="$CY_DIR"
  rc=0
  if [ "$NS_OK" = 1 ]; then
    unshare -Urn bash "$VDIR/inner.sh" || rc=$?
  else
    bash "$VDIR/inner.sh" || rc=$?
  fi
  rm -rf "$VDIR"
  [ "$rc" = 0 ] && ok "VLSI 离线验证全部通过" || bad "VLSI 离线验证有失败项 (见上)"
fi

echo
echo "=================================================================="
if [ "$NFAIL" = 0 ]; then
  echo "VLSI 补充环境恢复完成 ($NWARN 项警告)。使用方法:"
  if [ "$MODE" = canonical ] || [ "$MODE" = prefix ]; then
    echo "    source $CY_DIR/env-offline.sh"
    echo "    cd $CY_DIR/vlsi"
    echo "    make buildfile tutorial=asap7-openroad"
    echo "    make syn       tutorial=asap7-openroad"
    echo "    make par       tutorial=asap7-openroad"
  else
    echo "  试装目录 $STAGE 仅用于验证, 正式使用请不带 --target 重新运行。"
  fi
else
  echo "恢复结束但有 $NFAIL 项失败, 请查看日志 $LOG"; exit 1
fi
