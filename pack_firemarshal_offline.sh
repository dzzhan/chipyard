#!/usr/bin/env bash
# =============================================================================
# pack_firemarshal_offline.sh - 把 FireMarshal 打成离线补充包, 使无外网机器能从源码
#                               完整构建 Linux 镜像 (OpenSBI + Linux + busybox + buildroot rootfs)
#
# 在"有环境、有外网"的机器上运行, 生成的内容放在本脚本所在目录:
#   firemarshal-tree.tar.zst[.part-NN]   software/firemarshal 源码(含未提交改动、buildroot 下载缓存)
#                                        + .git/modules/software/firemarshal
#   deps/firemarshal-debs/*.deb          目标机可能缺少的系统工具 (cpio/kmod/gawk/fuse2fs/fuse3/file)
#   MANIFEST_FIREMARSHAL.env, SHA256SUMS_FIREMARSHAL, pack-firemarshal-*.log
#
# 打包前会在源目录做两件"只增不改"的准备 (均不影响已有构建产物):
#   - 初始化 boards/firechip/drivers/{iceblk,icenet}-driver 子模块 (若未初始化)
#   - 把三种板级配置 (prototype/chipyard/firechip) 所需的 buildroot 源码包补齐到 buildroot/dl
#
# 不打包: images/ logs/ 及所有编译产物 (离线机器上重新构建); fedora/ubuntu 发行版基础镜像。
#
# 用法: ./pack_firemarshal_offline.sh [选项]
#   --cy-dir DIR     Chipyard 目录 (默认 /data/z00008191/chipyard)
#   --out DIR        输出目录 (默认本脚本所在目录)
#   --level N        zstd 压缩级别 (默认 6)
#   --threads N      压缩线程数 (默认 全部核)
#   --split SIZE     分卷大小; 0 表示不分卷 (默认 1900M, 适配 GitHub LFS 2GB 上限)
#   --dry-run        只做检查并打印将要打包的内容, 不联网、不改动源目录
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CY_DIR="/data/z00008191/chipyard"
OUT="$HERE"; LEVEL=6; THREADS=0; SPLIT="1900M"; DRY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --cy-dir)    CY_DIR="$2"; shift 2;;
    --out)       OUT="$2"; shift 2;;
    --level)     LEVEL="$2"; shift 2;;
    --threads)   THREADS="$2"; shift 2;;
    --split)     SPLIT="$2"; shift 2;;
    --dry-run)   DRY=1; shift;;
    -h|--help)   sed -n '2,27p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done

mkdir -p "$OUT"
LOG="$OUT/pack-firemarshal-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m"; c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }

FM_REL="software/firemarshal"
GM_REL=".git/modules/software/firemarshal"
FM="$CY_DIR/$FM_REL"
BR_REL="boards/default/distros/br/buildroot"
BOARDS=(prototype chipyard firechip)
SUBS=(boards/default/linux boards/default/firmware/opensbi "$BR_REL" wlutil/busybox
      boards/firechip/drivers/iceblk-driver boards/firechip/drivers/icenet-driver)
DEBS=(cpio kmod libkmod2 gawk libsigsegv2 libmpfr6 libgmp10 libreadline8 readline-common
      fuse2fs libext2fs2 libcom-err2 libfuse2 fuse3 libfuse3-3
      file libmagic1 libmagic-mgc)
DEB_DIR="$OUT/deps/firemarshal-debs"
START_TS=$(date +%s)
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fm-pack.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ----------------------------------------------------------------------------
step "1/6 环境检查"
# ----------------------------------------------------------------------------
[ -x "$FM/marshal" ]              || die "找不到 $FM/marshal"
[ -d "$CY_DIR/$GM_REL" ]          || die "找不到 $CY_DIR/$GM_REL"
[ -f "$FM/marshal-config.yaml" ]  || die "找不到 $FM/marshal-config.yaml"
[ -x "$HERE/firemarshal-tools/guestmount" ] || die "找不到 $HERE/firemarshal-tools/guestmount"
# 固定 PATH: 使用 Chipyard 的 conda 环境 (与目标机一致), 避免受当前 shell 影响
export PATH="$CY_DIR/.conda-env/riscv-tools/bin:$CY_DIR/.conda-env/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export RISCV="$CY_DIR/.conda-env/riscv-tools"
for t in tar zstd sha256sum split git make apt-get unshare riscv64-unknown-linux-gnu-gcc; do
  command -v "$t" >/dev/null 2>&1 || die "缺少命令: $t"
done
[ "$THREADS" = 0 ] && THREADS="$(nproc)"
ok "FireMarshal $(git -C "$FM" rev-parse --short HEAD), 压缩参数 zstd -$LEVEL ${THREADS} 线程, 分卷=$SPLIT"
echo "  FireMarshal 本地改动 (会原样入包):"
git -C "$FM" status --short --ignore-submodules=all | sed 's/^/    /'
for s in "${SUBS[@]}"; do
  if [ -e "$FM/$s/.git" ]; then
    n="$(git -C "$FM/$s" status --porcelain | wc -l)"
    printf "    %-46s %s%s\n" "$s" "$(git -C "$FM/$s" rev-parse --short HEAD)" "$([ "$n" = 0 ] || echo "  (有 $n 处改动)")"
  else printf "    %-46s %s\n" "$s" "未初始化"; fi
done
if [ "$DRY" = 1 ]; then ok "--dry-run 结束 (未联网, 未改动源目录)"; exit 0; fi

# ----------------------------------------------------------------------------
step "2/6 子模块完整性"
# ----------------------------------------------------------------------------
for s in "${SUBS[@]}"; do
  [ -e "$FM/$s/.git" ] || { echo "  初始化 $s"; git -C "$FM" submodule update --init "$s"; }
  # 部分克隆 (--filter) 缺少的对象会在离线时按需联网, 必须排除
  if git -C "$FM/$s" config --get-regexp '^remote\..*\.promisor$' >/dev/null 2>&1; then
    die "$s 是部分克隆, 离线时会缺对象; 请先执行: git -C $FM/$s fetch --refetch --no-filter"
  fi
  git -C "$FM/$s" fsck --connectivity-only --no-dangling >/dev/null 2>"$WORK/fsck" || { cat "$WORK/fsck"; die "$s 的 git 对象不完整"; }
done
ok "${#SUBS[@]} 个子模块齐全且对象完整"

# ----------------------------------------------------------------------------
step "3/6 buildroot 源码包 (${BOARDS[*]})"
# ----------------------------------------------------------------------------
# 在临时克隆里生成与 br.py 相同的 .config, 不触碰源目录现有的 .config/output
DL="$FM/$BR_REL/dl"; mkdir -p "$DL"
git clone -q --no-hardlinks "$FM/$BR_REL" "$WORK/br" 2>/dev/null
lv="$(echo '#include <linux/version.h>
LINUX_VERSION_MAJOR LINUX_VERSION_PATCHLEVEL' | riscv64-unknown-linux-gnu-gcc -E -xc - | tail -1)"
lmaj="${lv% *}"; lmin="${lv#* }"; gccv="$(riscv64-unknown-linux-gnu-gcc -dumpfullversion | cut -d. -f1)"
cat > "$WORK/tool.kfrag" <<EOF
BR2_TOOLCHAIN_EXTERNAL_HEADERS_${lmaj}_${lmin}=y
BR2_TOOLCHAIN_HEADERS_AT_LEAST_${lmaj}_${lmin}=y
BR2_TOOLCHAIN_HEADERS_AT_LEAST="${lmaj}.${lmin}"
BR2_TOOLCHAIN_GCC_AT_LEAST_${gccv}=y
BR2_TOOLCHAIN_GCC_AT_LEAST="${gccv}"
BR2_TOOLCHAIN_EXTERNAL_GCC_${gccv}=y
BR2_PACKAGE_HOST_E2FSPROGS=y
EOF
unset PERL_MM_OPT
export BR2_DL_DIR="$DL"
for b in "${BOARDS[@]}"; do
  export BR_BASE_PATH="$FM/boards/$b/base-workloads/br-base"
  ( cd "$WORK/br" && make defconfig && cp .config ../defconfig \
      && "$FM/boards/default/distros/br/merge_config.sh" ../defconfig ../tool.kfrag "$BR_BASE_PATH/buildroot-config" ) \
      >"$WORK/cfg-$b.log" 2>&1 || { tail -20 "$WORK/cfg-$b.log"; die "$b 的 buildroot 配置失败"; }
  # 先断网检查, 缺源码包时才联网下载, 下载后再断网复查
  if ! unshare -rn make -C "$WORK/br" source >"$WORK/src-$b.log" 2>&1; then
    echo "  $b: 联网下载缺少的源码包 ..."
    make -C "$WORK/br" source >"$WORK/src-$b.log" 2>&1 || { tail -20 "$WORK/src-$b.log"; die "$b 源码包下载失败"; }
    unshare -rn make -C "$WORK/br" source >"$WORK/src-$b.log" 2>&1 || { tail -20 "$WORK/src-$b.log"; die "$b 源码包离线复查失败"; }
  fi
  ok "$b: $(make -s -C "$WORK/br" external-deps 2>/dev/null | wc -l) 个源码包齐全, 断网 'make source' 通过"
done
unset BR2_DL_DIR BR_BASE_PATH

# ----------------------------------------------------------------------------
step "4/6 系统工具 .deb"
# ----------------------------------------------------------------------------
mkdir -p "$DEB_DIR"
for p in "${DEBS[@]}"; do
  compgen -G "$DEB_DIR/${p}_*.deb" >/dev/null && continue
  ( cd "$DEB_DIR" && apt-get download "$p" >"$WORK/apt.log" 2>&1 ) || { cat "$WORK/apt.log"; die "下载 $p 失败"; }
done
ok "$(ls "$DEB_DIR" | wc -l) 个 .deb ($(du -sh "$DEB_DIR" | cut -f1))"

# ----------------------------------------------------------------------------
step "5/6 生成文件清单并打包"
# ----------------------------------------------------------------------------
# 用 git 列出"已跟踪 + 未跟踪且未被忽略"的文件, 这样编译产物/日志/镜像自动排除, 本地改动自动包含
LIST="$WORK/list0"; : > "$LIST"
add_repo() { # $1 = 相对 CY_DIR 的仓库目录
  git -C "$CY_DIR/$1" ls-files -z -c -o --exclude-standard | while IFS= read -r -d '' f; do
    p="$1/$f"
    if [ -L "$CY_DIR/$p" ] || [ -f "$CY_DIR/$p" ]; then printf '%s\0' "$p"; fi
  done >> "$LIST"
  printf '%s\0' "$1/.git" >> "$LIST"
}
add_repo "$FM_REL"
for s in "${SUBS[@]}"; do add_repo "$FM_REL/$s"; done
printf '%s\0' "$FM_REL/marshal-config.yaml" >> "$LIST"
( cd "$CY_DIR" && find "$FM_REL/$BR_REL/dl" -type f ! -name '.lock' -print0
  find "$GM_REL" \( -name logs -o -name '*.lock' \) -prune -o -print0 ) >> "$LIST"
sort -zu "$LIST" -o "$LIST"
NFILES="$(tr -cd '\0' < "$LIST" | wc -c)"
ok "清单: $NFILES 项"

# 代理口令等凭据不得入包 (构建日志里曾出现过)
secrets="$(env | grep -iE '^(https?_proxy|java_tool_options)=' | grep -oE '//[^/@ ]+:[^/@ ]+@' | sed -E 's#^//[^:]+:##; s#@$##' | sort -u || true)"
if [ -n "$secrets" ]; then
  if ( cd "$CY_DIR" && xargs -0 grep -slF -- "$secrets" < "$LIST" ) > "$WORK/leak"; then :; fi
  [ -s "$WORK/leak" ] && { sed 's/^/    /' "$WORK/leak"; die "以上文件含代理凭据, 已中止"; }
  ok "未发现代理凭据"
fi

rm -f "$OUT"/firemarshal-tree.tar.zst "$OUT"/firemarshal-tree.tar.zst.part-*
TMP_ZST="$OUT/.firemarshal-tree.tar.zst.tmp"; t0=$(date +%s)
tar --create --file=- --directory="$CY_DIR" --no-recursion --null --files-from="$LIST" \
  | tee >(wc -c > "$WORK/raw") | zstd -q -f -T"$THREADS" -"$LEVEL" -o "$TMP_ZST"
for _ in $(seq 1 50); do [ -s "$WORK/raw" ] && break; sleep 0.2; done
RAW="$(cat "$WORK/raw")"
if [ "$SPLIT" != 0 ] && [ "$(stat -c%s "$TMP_ZST")" -gt "$(numfmt --from=iec "$SPLIT")" ]; then
  split -b "$SPLIT" -d -a 2 "$TMP_ZST" "$OUT/firemarshal-tree.tar.zst.part-"; rm -f "$TMP_ZST"
else mv "$TMP_ZST" "$OUT/firemarshal-tree.tar.zst"; fi
ok "打包完成: 原始 $((RAW/1024/1024)) MiB, 用时 $(( $(date +%s)-t0 ))s"

# ----------------------------------------------------------------------------
step "6/6 清单与校验和"
# ----------------------------------------------------------------------------
cat > "$OUT/MANIFEST_FIREMARSHAL.env" <<EOF
# 由 pack_firemarshal_offline.sh 生成, restore_firemarshal_offline.sh 读取
FM_PACK_DATE="$(date '+%F %T')"
FM_PACK_HOST="$(hostname)"
FM_PACK_OS="$(. /etc/os-release; echo "$PRETTY_NAME")"
CANON_CY_DIR="$CY_DIR"
FM_RAW_BYTES=$RAW
FM_NFILES=$NFILES
FM_COMMIT="$(git -C "$FM" rev-parse --short HEAD)"
FM_BOARDS="${BOARDS[*]}"
FM_BOARD_DEFAULT="$(sed -n "s/^board-dir:.*boards\/\([a-z]*\).*/\1/p" "$FM/marshal-config.yaml")"
FM_SUBMODULES="$(for s in "${SUBS[@]}"; do printf '%s@%s;' "$s" "$(git -C "$FM/$s" rev-parse --short HEAD)"; done)"
EOF
( cd "$OUT" && { find . -maxdepth 1 -type f \( -name 'firemarshal-tree.tar.zst*' -o -name MANIFEST_FIREMARSHAL.env \)
    find ./deps/firemarshal-debs ./firemarshal-tools -type f; } | sort | xargs -d '\n' sha256sum > SHA256SUMS_FIREMARSHAL )
ok "SHA256SUMS_FIREMARSHAL 已生成 ($(wc -l < "$OUT/SHA256SUMS_FIREMARSHAL") 个文件)"
ls -lh "$OUT"/firemarshal-tree.tar.zst* | sed 's/^/  /'
echo "总耗时: $(( $(date +%s)-START_TS ))s"
echo "下一步: 在目标机先运行 restore_chipyard_offline.sh, 再运行 ./restore_firemarshal_offline.sh"
