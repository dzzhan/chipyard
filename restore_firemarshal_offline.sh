#!/usr/bin/env bash
# =============================================================================
# restore_firemarshal_offline.sh - 在无外网的 Ubuntu 22.04 上恢复 FireMarshal,
#                                  恢复后可离线从源码构建 Linux 镜像
#
# 前提:
#   1. 已用 restore_chipyard_offline.sh 恢复主环境 (编译器/RISC-V 工具链/qemu 都在主包里)
#   2. 本目录含 firemarshal-tree.tar.zst[.part-NN]  MANIFEST_FIREMARSHAL.env
#      SHA256SUMS_FIREMARSHAL  deps/firemarshal-debs/  firemarshal-tools/
#
# 流程: 1 环境检查 -> 2 校验和 -> 3 解包 -> 4 系统工具与环境脚本 -> 5 离线验证
#
# 用法: ./restore_firemarshal_offline.sh [选项]
#   --check-only      只做环境检查, 不改动系统
#   --prefix DIR      安装到任意目录: 解到 DIR/chipyard (需先用主脚本 --prefix DIR 恢复主环境)
#   --target DIR      试装模式: 解到 DIR/chipyard (需先用主脚本 --target DIR 试装主环境)
#   --force           目标已有 firemarshal 时, 先改名备份再恢复
#   --skip-checksum   跳过 SHA256 校验
#   --no-verify       跳过离线验证
#   --build           验证时断网完整构建一次 Linux 镜像 (磁盘版 + nodisk 版) 并用 QEMU 启动
#   --board NAME      --build 使用的板级配置: prototype(默认) | chipyard | firechip
#   -h, --help        显示本说明
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_ONLY=0; PREFIX=""; STAGE=""; FORCE=0; SKIP_SUM=0; DO_VERIFY=1; DO_BUILD=0; BOARD=""

while [ $# -gt 0 ]; do
  case "$1" in
    --check-only)    CHECK_ONLY=1; shift;;
    --prefix)        PREFIX="$(readlink -m "$2")"; shift 2;;
    --target)        STAGE="$(readlink -m "$2")"; shift 2;;
    --force)         FORCE=1; shift;;
    --skip-checksum) SKIP_SUM=1; shift;;
    --no-verify)     DO_VERIFY=0; shift;;
    --build)         DO_BUILD=1; shift;;
    --board)         BOARD="$2"; shift 2;;
    --yes|-y)        shift;;
    -h|--help)       sed -n '2,25p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done
[ -n "$PREFIX" ] && [ -n "$STAGE" ] && { echo "--prefix 与 --target 不能同时使用"; exit 2; }

LOG="$HERE/restore-firemarshal-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m"; c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
NWARN=0; NFAIL=0
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; NWARN=$((NWARN+1)); }
bad()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; NFAIL=$((NFAIL+1)); }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }
have_sudo() { [ "$(id -u)" = 0 ] || sudo -n true 2>/dev/null || { [ -t 0 ] && sudo -v 2>/dev/null; }; }
run_priv()  { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

[ -f "$HERE/MANIFEST_FIREMARSHAL.env" ] || die "找不到 $HERE/MANIFEST_FIREMARSHAL.env"
# shellcheck disable=SC1091
. "$HERE/MANIFEST_FIREMARSHAL.env"
BOARD="${BOARD:-$FM_BOARD_DEFAULT}"
case " $FM_BOARDS " in *" $BOARD "*) ;; *) die "--board 只能是: $FM_BOARDS";; esac

if [ -n "$PREFIX" ]; then MODE=prefix; CY_DIR="$PREFIX/$(basename "$CANON_CY_DIR")"; RUN_CY_DIR="$CY_DIR"
elif [ -n "$STAGE" ]; then MODE=stage; CY_DIR="$STAGE/$(basename "$CANON_CY_DIR")"; RUN_CY_DIR="$CANON_CY_DIR"
else MODE=canonical; CY_DIR="$CANON_CY_DIR"; RUN_CY_DIR="$CANON_CY_DIR"; fi
FM="$CY_DIR/software/firemarshal"
GM="$CY_DIR/.git/modules/software/firemarshal"
TOOLS="$CY_DIR/.firemarshal-offline"

# ----------------------------------------------------------------------------
step "1/5 环境检查  (模式: $MODE, 目标: $FM)"
# ----------------------------------------------------------------------------
echo "包信息: 打包于 $FM_PACK_DATE ($FM_PACK_HOST, $FM_PACK_OS), FireMarshal $FM_COMMIT, 板级: $FM_BOARDS (默认 $FM_BOARD_DEFAULT)"
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] && ok "Linux x86_64" || bad "只支持 Linux x86_64"
if [ -x "$CY_DIR/.conda-env/riscv-tools/bin/riscv64-unknown-linux-gnu-gcc" ] && [ -f "$CY_DIR/env-offline.sh" ]; then ok "已找到主 Chipyard 环境: $CY_DIR"
else bad "找不到主 Chipyard 环境 $CY_DIR (请先运行 restore_chipyard_offline.sh$([ "$MODE" = stage ] && echo " --target $STAGE"))"; fi

HAVE_OLD=0
if [ -e "$FM/marshal" ] || [ -e "$GM" ]; then
  HAVE_OLD=1
  [ "$FORCE" = 1 ] && warn "$FM 已存在, --force: 将改名备份" || bad "$FM 已存在 (加 --force 备份后覆盖)"
fi

parts=(); for f in "$HERE"/firemarshal-tree.tar.zst "$HERE"/firemarshal-tree.tar.zst.part-*; do [ -e "$f" ] && parts+=("$f"); done
[ ${#parts[@]} -gt 0 ] && ok "找到归档 (${#parts[@]} 个文件)" || bad "缺少 firemarshal-tree.tar.zst[.part-*]"
[ -d "$HERE/deps/firemarshal-debs" ] && [ -d "$HERE/firemarshal-tools" ] && ok "找到系统工具 .deb 与挂载包装" || bad "缺少 deps/firemarshal-debs 或 firemarshal-tools"

need_gb=$(( FM_RAW_BYTES / 1024 / 1024 / 1024 + 8 ))   # 源码 + 一次完整构建的产物
probe="$CY_DIR"; while [ ! -e "$probe" ]; do probe="$(dirname "$probe")"; done
free_gb=$(df -Pk "$probe" | awk 'NR==2{printf "%d", $4/1024/1024}')
[ "$free_gb" -ge "$need_gb" ] && ok "磁盘可用 ${free_gb} GiB (需要约 ${need_gb} GiB)" || bad "磁盘不足: 可用 ${free_gb} GiB < ${need_gb} GiB"

DEPS_PREFIX="$HOME/.local/share/chipyard-offline-deps"   # 主恢复脚本可能把 zstd 解到这里
if ! command -v zstd >/dev/null 2>&1 && [ -x "$DEPS_PREFIX/usr/bin/zstd" ]; then
  zstd() { LD_LIBRARY_PATH="$DEPS_PREFIX/usr/lib/x86_64-linux-gnu" "$DEPS_PREFIX/usr/bin/zstd" "$@"; }
fi
for t in tar zstd sha256sum dpkg-deb mountpoint e2fsck resize2fs; do command -v "$t" >/dev/null 2>&1 || PATH="$PATH:/usr/sbin:/sbin" command -v "$t" >/dev/null 2>&1 || bad "缺少命令: $t"; done

# FireMarshal 启动时固定调用 /usr/bin/sudo 探测免密权限; 不需要真的有权限, 但文件必须存在
[ -x /usr/bin/sudo ] || bad "缺少 /usr/bin/sudo (Ubuntu server/desktop 自带; 精简容器镜像没有, 需先安装 sudo 包)"

# 以下两类必须装进系统路径 (Ubuntu server/desktop 一般自带), 缺少时在第 4 步用随包 .deb 安装, 需要 sudo
SYS_DEBS=()
if [ -x /usr/bin/file ]; then ok "/usr/bin/file 存在 (buildroot 写死了这个路径)"
else SYS_DEBS+=(libmagic-mgc libmagic1 file); warn "缺少 /usr/bin/file (buildroot 写死了这个路径), 将用随包 .deb 安装"; fi

# 应用 overlay 时要挂载镜像: 免密 sudo > firesim-mount > guestmount > 随包 fuse2fs
MOUNT_OK=1
if [ "$(id -u)" != 0 ] && sudo -n true 2>/dev/null; then ok "镜像挂载: 使用免密 sudo"
elif [ "$(id -u)" = 0 ] && [ -w /dev/fuse ]; then ok "镜像挂载: root + FUSE"
elif [ -w /dev/fuse ] && command -v fusermount3 >/dev/null 2>&1; then ok "镜像挂载: 使用 FUSE (/dev/fuse + fusermount3), 不需要 sudo"
elif [ -w /dev/fuse ]; then SYS_DEBS+=(libfuse3-3 fuse3); warn "缺少 fusermount3, 将用随包 .deb 安装 fuse3"
else MOUNT_OK=0; warn "没有免密 sudo 且 /dev/fuse 不可用, 构建时无法挂载镜像: 请管理员执行 sudo modprobe fuse"; fi
if [ ${#SYS_DEBS[@]} -gt 0 ] && ! have_sudo; then
  bad "需要管理员先执行: cd $HERE/deps/firemarshal-debs && sudo dpkg -i $(printf '%s_*.deb ' "${SYS_DEBS[@]}")"
fi
# 断网命名空间: 保持真实 uid (buildroot 以 root 解包会 chown 失败), 仅保留挂载所需的 capability
if [ "$(id -u)" = 0 ]; then NS=(unshare -mn); else NS=(unshare -U --map-user="$(id -u)" --map-group="$(id -g)" --keep-caps -mn); fi
if "${NS[@]}" true 2>/dev/null; then NS_OK=1; ok "支持命名空间隔离: 将断网验证"
else NS_OK=0; warn "不支持命名空间隔离: 验证时不断网"; fi

if [ "$CHECK_ONLY" = 1 ]; then
  echo; echo "==== --check-only 结束: $NFAIL 项失败, $NWARN 项警告 ===="; [ "$NFAIL" = 0 ] && exit 0 || exit 1
fi
[ "$NFAIL" = 0 ] || die "环境检查有 $NFAIL 项失败, 请先处理"

# ----------------------------------------------------------------------------
step "2/5 校验 SHA256"
# ----------------------------------------------------------------------------
if [ "$SKIP_SUM" = 0 ]; then
  ( cd "$HERE" && sha256sum --quiet -c SHA256SUMS_FIREMARSHAL ) && ok "校验通过" || die "校验失败, 请重新拷贝"
else warn "已跳过 SHA256 校验"; fi

# ----------------------------------------------------------------------------
step "3/5 解包"
# ----------------------------------------------------------------------------
if [ "$HAVE_OLD" = 1 ]; then
  ts="$(date +%Y%m%d-%H%M%S)"
  for d in "$FM" "$GM"; do if [ -e "$d" ]; then echo "  备份 $d -> $d.bak.$ts"; mv "$d" "$d.bak.$ts"; fi; done
fi
rm -f "$FM/README.OFFLINE"
t0=$(date +%s)
cat "${parts[@]}" | zstd -dc | tar -x --no-same-owner -C "$CY_DIR"
ok "解包完成 ($(( $(date +%s)-t0 ))s) -> $FM"

# ----------------------------------------------------------------------------
step "4/5 系统工具与环境脚本"
# ----------------------------------------------------------------------------
if [ ${#SYS_DEBS[@]} -gt 0 ]; then
  sys=(); for p in "${SYS_DEBS[@]}"; do sys+=("$HERE"/deps/firemarshal-debs/"$p"_*.deb); done
  run_priv dpkg -i "${sys[@]}" && ok "已安装到系统: ${SYS_DEBS[*]}" || die "dpkg -i 失败: ${SYS_DEBS[*]}"
fi
# 其余 .deb 只解到 $TOOLS, 不安装进系统; 每个命令一个包装, 库路径只对该命令生效。PATH 放末尾, 系统自带的优先
rm -rf "$TOOLS"; mkdir -p "$TOOLS/root" "$TOOLS/bin"
for d in "$HERE"/deps/firemarshal-debs/*.deb; do dpkg-deb -x "$d" "$TOOLS/root"; done
cp "$HERE"/firemarshal-tools/* "$TOOLS/bin/"; chmod +x "$TOOLS"/bin/*
CANON_TOOLS="$RUN_CY_DIR/.firemarshal-offline"
for spec in cpio:bin/cpio depmod:bin/kmod gawk:usr/bin/gawk fuse2fs:usr/bin/fuse2fs; do
  n="${spec%%:*}"; p="${spec#*:}"
  [ -x "$TOOLS/root/$p" ] || die ".deb 中找不到 $p"
  cat > "$TOOLS/bin/$n" <<EOF
#!/bin/bash
R="$CANON_TOOLS/root"
export LD_LIBRARY_PATH="\$R/usr/lib/x86_64-linux-gnu:\$R/lib/x86_64-linux-gnu\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec -a $n "\$R/$p" "\$@"
EOF
  chmod +x "$TOOLS/bin/$n"
done
cat > "$CY_DIR/env-firemarshal-offline.sh" <<EOF
# FireMarshal 离线构建入口:  source $RUN_CY_DIR/env-firemarshal-offline.sh
source $RUN_CY_DIR/env-offline.sh
export PATH="\$PATH:/usr/sbin:/sbin:$CANON_TOOLS/bin"
# br.py 会先尝试从 GitHub 下载缓存镜像且没有超时; 指向本机关闭的端口让它立即失败, 转为本地完整构建
export https_proxy=http://127.0.0.1:9 http_proxy=http://127.0.0.1:9
EOF
ok "工具目录 $TOOLS, 环境脚本 $CY_DIR/env-firemarshal-offline.sh"

# ----------------------------------------------------------------------------
step "5/5 离线验证$([ "$DO_BUILD" = 1 ] && echo " + 完整构建 ($BOARD)")"
# ----------------------------------------------------------------------------
if [ "$DO_VERIFY" = 0 ]; then warn "按 --no-verify 跳过验证"; else
  VDIR="$(mktemp -d)"
  cat > "$VDIR/inner.sh" <<'INNER'
#!/usr/bin/env bash
set -eo pipefail
export HOME="$REAL_HOME"
set +e; source "$CANON_CY_DIR/env-firemarshal-offline.sh" >/dev/null 2>&1; set -e
cd "$CANON_CY_DIR/software/firemarshal"
pass=0; fail=0
chk() { local name="$1"; shift; if out="$("$@" 2>&1)"; then printf "  [ OK ] %-26s %s\n" "$name" "$(echo "$out" | tail -1 | cut -c1-90)"; pass=$((pass+1)); else printf "  [FAIL] %-26s\n%s\n" "$name" "$(echo "$out" | tail -15)"; fail=$((fail+1)); fi; }
T="$(mktemp -d)"; export T

tools() { for t in cpio depmod gawk fuse2fs /usr/bin/file mke2fs e2fsck resize2fs mountpoint readelf git make gcc bison flex bc rsync file unzip perl xz dtc riscv64-unknown-linux-gnu-gcc qemu-system-riscv64; do command -v $t >/dev/null || { echo "缺少 $t"; return 1; }; done
          cpio --version >/dev/null && gawk --version >/dev/null && depmod --version >/dev/null && echo "全部可用"; }
subs() { local s; s="$(git submodule status)" || return 1; if grep -q '^[-+U]' <<<"$s"; then echo "$s"; return 1; fi
         for d in boards/default/linux boards/default/distros/br/buildroot; do [ -z "$(git -C $d status --porcelain)" ] || { echo "$d 工作区不干净"; return 1; }; done
         echo "$(wc -l <<<"$s") 个子模块版本一致, linux/buildroot 干净"; }
mnt() { truncate -s 16M $T/i.img && mke2fs -q -t ext2 $T/i.img && mkdir -p $T/m $T/src && echo hello > $T/src/f || return 1
        python3 -c "
import sys, pathlib; sys.path.insert(0, '.')
import wlutil.wlutil as w
with w.mountImg(pathlib.Path('$T/i.img'), pathlib.Path('$T/m')) as m:
    w.run(['cp', '-a', '$T/src/f', str(m)])
" >$T/mnt.log 2>&1 || { cat $T/mnt.log; return 1; }
        [ "$(debugfs -R 'cat /f' $T/i.img 2>/dev/null)" = hello ] && e2fsck -fn $T/i.img >/dev/null 2>&1 && echo "mountImg 写入并回读成功"; }
export -f tools subs mnt
echo "  网络: $(timeout 5 bash -c 'exec 3<>/dev/tcp/github.com/443' 2>/dev/null && echo '可达(未隔离)' || echo '不可达 (github.com:443)')"
chk "构建工具"          tools
chk "子模块"            subs
if [ "$MOUNT_OK" = 1 ]; then chk "镜像挂载" mnt; fi
chk "marshal"           bash -c './marshal --help >/dev/null && echo "marshal --help 正常"'

if [ "$DO_BUILD" = 1 ] && [ "$fail" = 0 ]; then
  if [ "$BOARD" = "$FM_BOARD_DEFAULT" ] && [ -f workloads/arty-rocket-linux.json ]; then W=arty-rocket-linux; WF=workloads/$W.json
  else W=br-base; WF=br-base.json; fi
  # 板级不是默认值时用临时配置文件, 不改 marshal-config.yaml
  export MARSHAL_BOARD_DIR="$PWD/boards/$BOARD"
  echo "  构建 $WF ($BOARD); 详细日志: $PWD/logs/"
  boot() { # $1=镜像类型 $2=ELF; 其余为 qemu 参数
    # OpenSBI 是位置无关的, ELF 链接在地址 0, qemu 不能直接 -kernel 加载; 转成裸镜像由 -bios 放到 0x80000000
    local kind="$1" elf="$2"; shift 2; local L="$T/boot-$kind.log"
    riscv64-unknown-linux-gnu-objcopy -S -O binary "$elf" "$T/$kind.bin" || return 1
    timeout 300 qemu-system-riscv64 -nographic -machine virt -smp 1 -m 1G -bios "$T/$kind.bin" "$@" </dev/null >"$L" 2>&1 &
    local q=$!
    while kill -0 $q 2>/dev/null; do grep -qaE 'login: *$|login:' "$L" && break; grep -qa 'Kernel panic' "$L" && break; sleep 1; done
    kill $q 2>/dev/null || true; wait $q 2>/dev/null || true
    if grep -qa 'login:' "$L"; then grep -a -m1 'Linux version' "$L" | tr -d '\r' | cut -c1-70 | sed 's/$/ ... login:/'; else tail -20 "$L"; return 1; fi
  }
  O="images/$BOARD/$W"
  t0=$(date +%s); chk "marshal build"    bash -c "./marshal build $WF && echo ok"
  echo "         用时 $(( $(date +%s)-t0 ))s"
  t0=$(date +%s); chk "marshal -d build" bash -c "./marshal -d build $WF && echo ok"
  echo "         用时 $(( $(date +%s)-t0 ))s"
  if [ "$fail" = 0 ]; then
    ls -lh "$O" | sed 's/^/         /'
    chk "QEMU 启动 (nodisk)" boot nodisk "$O/$W-bin-nodisk"
    cp "$O/$W.img" "$T/disk.img"
    chk "QEMU 启动 (disk)"   boot disk "$O/$W-bin" -device virtio-blk-device,drive=hd0 -drive "file=$T/disk.img,format=raw,id=hd0"
  fi
fi
rm -rf "$T"
echo "  汇总: 通过 $pass, 失败 $fail"
[ "$fail" = 0 ]
INNER
  export REAL_HOME="$HOME" CANON_CY_DIR="$RUN_CY_DIR" MOUNT_OK DO_BUILD BOARD FM_BOARD_DEFAULT
  rc=0
  if [ "$MODE" = stage ]; then
    [ "$NS_OK" = 1 ] || die "试装模式需要命名空间支持"
    echo "  [试装模式] 在断网命名空间内把 $CY_DIR 挂载到 $CANON_CY_DIR 后验证"
    "${NS[@]}" bash -c 'mount --bind "$1" "$2" && exec bash "$3"' _ "$CY_DIR" "$CANON_CY_DIR" "$VDIR/inner.sh" || rc=$?
  elif [ "$NS_OK" = 1 ]; then "${NS[@]}" bash "$VDIR/inner.sh" || rc=$?
  else bash "$VDIR/inner.sh" || rc=$?; fi
  rm -rf "$VDIR"
  [ "$rc" = 0 ] && ok "离线验证全部通过" || bad "离线验证有失败项 (见上)"
fi

echo
echo "=================================================================="
if [ "$NFAIL" = 0 ]; then
  echo "FireMarshal 恢复完成 ($NWARN 项警告)。"
  if [ "$MODE" = canonical ] || [ "$MODE" = prefix ]; then
    echo "    source $RUN_CY_DIR/env-firemarshal-offline.sh"
    echo "    cd $RUN_CY_DIR/software/firemarshal"
    echo "    ./marshal build    workloads/arty-rocket-linux.json    # 磁盘版: *-bin + *.img"
    echo "    ./marshal -d build workloads/arty-rocket-linux.json    # nodisk 版: 单个 *-bin-nodisk"
  else echo "  试装目录 $STAGE 仅用于验证, 正式使用请不带 --target 重新运行。"; fi
else
  echo "恢复结束但有 $NFAIL 项失败, 请查看日志 $LOG"; exit 1
fi
