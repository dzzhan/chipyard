#!/usr/bin/env bash
# =============================================================================
# restore_chipyard_offline.sh - 在无外网的 Ubuntu 22.04 上恢复 Chipyard 开发环境
#
# 前提: 本脚本所在目录里有 pack_chipyard_offline.sh 生成的数据文件
#   chipyard-tree.tar.zst[.part-NN]  coursier-cache.tar.zst  deps/debs/*.deb
#   MANIFEST.env  SHA256SUMS
#
# 流程: 1 环境检查 -> 2 依赖自动安装 -> 3 路径准备 -> 4 解包 -> 5 离线配置 -> 6 离线验证
#
# 用法: ./restore_chipyard_offline.sh [选项]
#   --check-only      只做环境检查(第 1 步), 不改动系统
#   --prefix DIR      安装到任意目录: 解到 DIR/chipyard (不改动 /data、/home, 自动重定位路径;
#                     coursier 缓存仍在 $HOME/.cache/coursier)
#   --target DIR      试装模式: 解到 DIR/chipyard, 不动 /data、/home;
#                     验证时在用户命名空间里把它挂载到标准路径(见 README)
#   --force           目标目录已存在时, 先改名为 <dir>.bak.<时间戳> 再恢复
#   --skip-checksum   跳过 SHA256 校验(大文件校验耗时数分钟)
#   --no-verify       跳过第 6 步离线验证
#   --deep            验证时额外跑一次 Rocket RTL 生成 (几分钟)
#   --yes             所有询问都回答 yes (自动化)
#   -h, --help        显示本说明
#
# 恢复后的标准路径(由打包机决定, 不能随意更改, 原因见 README):
#   Chipyard      /data/z00008191/chipyard   (并建软链接 /home/z00008191/chipyard)
#   coursier 缓存 $HOME/.cache/coursier      (并保证 /home/z00008191/.cache/coursier 可达)
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_ONLY=0; PREFIX=""; STAGE=""; FORCE=0; SKIP_SUM=0; DO_VERIFY=1; DEEP=0; YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check-only)    CHECK_ONLY=1; shift;;
    --prefix)        PREFIX="$(readlink -m "$2")"; shift 2;;
    --target)        STAGE="$(readlink -m "$2")"; shift 2;;
    --force)         FORCE=1; shift;;
    --skip-checksum) SKIP_SUM=1; shift;;
    --no-verify)     DO_VERIFY=0; shift;;
    --deep)          DEEP=1; shift;;
    --yes|-y)        YES=1; shift;;
    -h|--help)       sed -n '2,29p' "$0"; exit 0;;
    *) echo "未知参数: $1"; exit 2;;
  esac
done
[ -n "$PREFIX" ] && [ -n "$STAGE" ] && { echo "--prefix 与 --target 不能同时使用"; exit 2; }

LOG="$HERE/restore-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

c_ok="\033[32m"; c_warn="\033[33m"; c_err="\033[31m"; c_off="\033[0m"
NWARN=0; NFAIL=0
ok()   { printf "${c_ok}[ OK ]${c_off} %s\n" "$*"; }
warn() { printf "${c_warn}[WARN]${c_off} %s\n" "$*"; NWARN=$((NWARN+1)); }
bad()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; NFAIL=$((NFAIL+1)); }
die()  { printf "${c_err}[FAIL]${c_off} %s\n" "$*"; exit 1; }
step() { printf "\n==== %s ====\n" "$*"; }
ask()  { [ "$YES" = 1 ] && return 0; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }

[ -f "$HERE/MANIFEST.env" ] || die "找不到 $HERE/MANIFEST.env, 请确认拷贝了完整的 chipyard_env 目录"
# shellcheck disable=SC1091
. "$HERE/MANIFEST.env"

CANON_PARENT="$(dirname "$CANON_CY_DIR")"     # /data/z00008191
CANON_NAME="$(basename "$CANON_CY_DIR")"      # chipyard
if [ -n "$PREFIX" ]; then
  MODE="prefix"
  CY_PARENT="$PREFIX"; CY_DIR="$PREFIX/$CANON_NAME"; CS_PARENT="$HOME/.cache"
elif [ -n "$STAGE" ]; then
  MODE="stage"
  CY_PARENT="$STAGE"; CY_DIR="$STAGE/$CANON_NAME"; CS_PARENT="$STAGE/home/.cache"
else
  MODE="canonical"
  CY_PARENT="$CANON_PARENT"; CY_DIR="$CANON_CY_DIR"; CS_PARENT="$HOME/.cache"
fi
TREE_FILES=("$HERE"/chipyard-tree.tar.zst "$HERE"/chipyard-tree.tar.zst.part-*)
CS_FILE="$HERE/coursier-cache.tar.zst"

SUDO=""
have_sudo() {
  [ "$(id -u)" = 0 ] && return 0
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n true 2>/dev/null && return 0
  [ "$YES" = 1 ] && return 1
  sudo -v 2>/dev/null
}
run_priv() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

# ----------------------------------------------------------------------------
step "1/6 环境检查  (模式: $MODE, 目标: $CY_DIR)"
# ----------------------------------------------------------------------------
echo "包信息: 打包于 $PACK_DATE ($PACK_HOST, $PACK_OS, glibc $PACK_GLIBC), Chipyard $CHIPYARD_COMMIT"

# 1.1 平台
[ "$(uname -s)" = Linux ]  || bad "只支持 Linux (当前 $(uname -s))"
[ "$(uname -m)" = x86_64 ] && ok "CPU 架构 x86_64" || bad "需要 x86_64 (当前 $(uname -m))"
if [ -r /etc/os-release ]; then
  . /etc/os-release
  if [ "${ID:-}" = ubuntu ] && [ "${VERSION_ID:-}" = "22.04" ]; then ok "操作系统 $PRETTY_NAME"
  else warn "目标环境应为 Ubuntu 22.04 (当前 ${PRETTY_NAME:-unknown}); 包内工具链基于 glibc $PACK_GLIBC, 其他系统未验证"; fi
fi
glibc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
if [ "$(printf '%s\n%s\n' "$PACK_GLIBC" "$glibc" | sort -V | head -1)" = "$PACK_GLIBC" ]; then ok "glibc $glibc (>= 打包机 $PACK_GLIBC)"
else warn "glibc $glibc 低于打包机 $PACK_GLIBC, conda 内的二进制可能无法运行"; fi

# 1.2 资源
mem_gb=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
[ "$mem_gb" -ge 16 ] && ok "内存 ${mem_gb} GiB" || warn "内存 ${mem_gb} GiB < 16 GiB: sbt 默认 -Xmx8G, 生成 RTL 可能 OOM"
ok "CPU 核数 $(nproc)"
need_gb=$(( (TREE_RAW_BYTES + COURSIER_RAW_BYTES) / 1024 / 1024 / 1024 * 11 / 10 + 5 ))
probe="$CY_PARENT"; while [ ! -e "$probe" ]; do probe="$(dirname "$probe")"; done
free_gb=$(df -Pk "$probe" | awk 'NR==2{printf "%d", $4/1024/1024}')
[ "$free_gb" -ge "$need_gb" ] && ok "磁盘: $probe 可用 ${free_gb} GiB (需要约 ${need_gb} GiB)" || bad "磁盘: $probe 可用 ${free_gb} GiB < 需要 ${need_gb} GiB"

# 1.3 数据文件
miss=0
[ -e "${TREE_FILES[0]}" ] || [ -e "${TREE_FILES[1]}" ] || { bad "缺少 chipyard-tree.tar.zst[.part-*]"; miss=1; }
[ -f "$CS_FILE" ] || { bad "缺少 coursier-cache.tar.zst"; miss=1; }
[ "$miss" = 0 ] && ok "数据文件齐全: $(ls "$HERE"/chipyard-tree.tar.zst* | wc -l) 个源码树分卷 + coursier 缓存"

# 1.4 命令
need_cmds=(bash tar zstd sha256sum cat find sed awk df ln mkdir chmod mktemp xargs)
MISSING_CMDS=()
for t in "${need_cmds[@]}"; do command -v "$t" >/dev/null 2>&1 || MISSING_CMDS+=("$t"); done
if [ ${#MISSING_CMDS[@]} -eq 0 ]; then ok "必需命令齐全: ${need_cmds[*]}"
else warn "缺少命令: ${MISSING_CMDS[*]} (将在第 2 步尝试自动安装)"; fi

# 1.5 路径与权限
if [ "$MODE" = prefix ]; then
  if [ -e "$CY_DIR" ] && [ -n "$(ls -A "$CY_DIR" 2>/dev/null)" ]; then
    [ "$FORCE" = 1 ] && warn "$CY_DIR 已存在, --force: 将改名备份" || bad "$CY_DIR 已存在且非空 (加 --force 备份后覆盖)"
  fi
  probe_w="$CY_PARENT"; while [ ! -e "$probe_w" ]; do probe_w="$(dirname "$probe_w")"; done
  if [ -w "$probe_w" ]; then ok "可写: $CY_PARENT (无需 sudo)"
  elif have_sudo; then ok "需要 sudo 创建 $CY_PARENT (已具备 sudo 权限)"
  else bad "$CY_PARENT 不可写且没有 sudo 权限"; fi
elif [ "$MODE" = canonical ]; then
  if [ -e "$CY_DIR" ] && [ -n "$(ls -A "$CY_DIR" 2>/dev/null)" ]; then
    [ "$FORCE" = 1 ] && warn "$CY_DIR 已存在, --force: 将改名备份" || bad "$CY_DIR 已存在且非空 (加 --force 备份后覆盖)"
  fi
  if [ -w "$CANON_PARENT" ] || { [ ! -e "$CANON_PARENT" ] && [ -w "$(dirname "$CANON_PARENT")" ]; }; then ok "可写: $CANON_PARENT"
  elif have_sudo; then ok "需要 sudo 创建 $CANON_PARENT (已具备 sudo 权限)"
  else bad "$CANON_PARENT 不可写且没有 sudo 权限, 请让管理员执行: mkdir -p $CANON_PARENT && chown $(id -un) $CANON_PARENT"; fi
  CANON_HOME_DIR="$(dirname "$CANON_HOME")/$(basename "$CANON_HOME")"
  if [ "$HOME" = "$CANON_HOME_DIR" ]; then ok "HOME=$HOME 与打包机一致, 无需兼容软链接"
  else
    warn "HOME=$HOME 与打包机 $CANON_HOME_DIR 不同: 需要创建兼容路径 $CANON_HOME_DIR (conda 前缀与 coursier 缓存路径写在文件里)"
    if [ -w "$CANON_HOME_DIR" ] 2>/dev/null || { [ ! -e "$CANON_HOME_DIR" ] && [ -w "$(dirname "$CANON_HOME_DIR")" ]; }; then ok "可创建 $CANON_HOME_DIR"
    elif have_sudo; then ok "将用 sudo 创建 $CANON_HOME_DIR"
    else bad "无法创建 $CANON_HOME_DIR (需要 sudo): mkdir -p $CANON_HOME_DIR && chown $(id -un) $CANON_HOME_DIR"; fi
  fi
fi

# 1.6 验证能力
if unshare -Urn true 2>/dev/null; then ok "支持用户命名空间: 离线验证将在断网命名空间中进行"; NS_OK=1
else warn "不支持 unshare -Urn: 验证将不做网络隔离 (仅设置 sbt/coursier 离线模式)"; NS_OK=0; fi

if [ "$CHECK_ONLY" = 1 ]; then
  echo; echo "==== --check-only 结束: $NFAIL 项失败, $NWARN 项警告 ===="; [ "$NFAIL" = 0 ] && exit 0 || exit 1
fi
[ "$NFAIL" = 0 ] || die "环境检查有 $NFAIL 项失败, 请先处理 (只检查可加 --check-only)"

# ----------------------------------------------------------------------------
step "2/6 依赖自动安装"
# ----------------------------------------------------------------------------
# 目标机只依赖 glibc(系统自带)与基础命令; git/make/gcc/java/python/riscv 工具链都在 conda 环境里。
# 唯一可能缺的是 zstd(用来解包)。顺序: ① 随包 .deb + dpkg -i (sudo)  ② .deb 解到用户目录  ③ apt-get
DEPS_PREFIX="$HOME/.local/share/chipyard-offline-deps"
install_zstd() {
  local debs=("$HERE"/deps/debs/libzstd1_*.deb "$HERE"/deps/debs/zstd_*.deb)
  if [ -e "${debs[1]}" ]; then
    if have_sudo; then
      echo "  使用随包 .deb 安装 zstd (dpkg -i)"
      run_priv dpkg -i "${debs[@]}" && return 0
    fi
    if command -v dpkg-deb >/dev/null 2>&1; then
      echo "  没有 sudo, 把 zstd 解到用户目录 $DEPS_PREFIX"
      mkdir -p "$DEPS_PREFIX"; dpkg-deb -x "${debs[1]}" "$DEPS_PREFIX"; dpkg-deb -x "${debs[0]}" "$DEPS_PREFIX"
      export PATH="$DEPS_PREFIX/usr/bin:$PATH"
      export LD_LIBRARY_PATH="$DEPS_PREFIX/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
      command -v zstd >/dev/null 2>&1 && return 0
    fi
  fi
  if have_sudo && command -v apt-get >/dev/null 2>&1; then
    echo "  尝试 apt-get install zstd (需要软件源可达)"
    run_priv apt-get install -y zstd && return 0
  fi
  return 1
}
if [ ${#MISSING_CMDS[@]} -eq 0 ]; then ok "无需安装任何系统依赖"
else
  for t in "${MISSING_CMDS[@]}"; do
    case "$t" in
      zstd) install_zstd && ok "zstd 已就绪: $(zstd --version | head -1)" || die "无法安装 zstd: 请手动安装 (sudo dpkg -i $HERE/deps/debs/*.deb)";;
      *)    if have_sudo && command -v apt-get >/dev/null 2>&1 && run_priv apt-get install -y "$t" 2>/dev/null; then ok "已安装 $t"
            else die "缺少基础命令 $t, 且无法离线安装 (Ubuntu 22.04 默认自带, 请检查系统是否为最小化镜像)"; fi;;
    esac
  done
fi
if [ "$SKIP_SUM" = 0 ]; then
  echo "  校验 SHA256 (大文件, 约几分钟; 可用 --skip-checksum 跳过) ..."
  ( cd "$HERE" && sha256sum --quiet -c SHA256SUMS ) && ok "SHA256 校验通过" || die "SHA256 校验失败: 拷贝过程中文件损坏, 请重新拷贝"
else warn "已跳过 SHA256 校验"; fi

# ----------------------------------------------------------------------------
step "3/6 路径准备"
# ----------------------------------------------------------------------------
if [ "$MODE" = canonical ]; then
  if [ ! -d "$CANON_PARENT" ]; then run_priv mkdir -p "$CANON_PARENT"; fi
  [ -w "$CANON_PARENT" ] || run_priv chown "$(id -un):$(id -gn)" "$CANON_PARENT"
  if [ "$HOME" != "$CANON_HOME" ]; then
    [ -d "$CANON_HOME" ] || run_priv mkdir -p "$CANON_HOME"
    [ -w "$CANON_HOME" ] || run_priv chown "$(id -un):$(id -gn)" "$CANON_HOME"
  fi
fi
if [ -e "$CY_DIR" ] && [ -n "$(ls -A "$CY_DIR" 2>/dev/null)" ]; then
  bak="$CY_DIR.bak.$(date +%Y%m%d-%H%M%S)"; echo "  备份已有目录 -> $bak"; mv "$CY_DIR" "$bak"
fi
mkdir -p "$CY_PARENT" "$CS_PARENT"
ok "目录就绪: $CY_PARENT, $CS_PARENT"

# ----------------------------------------------------------------------------
step "4/6 解包 (源码树约 $((TREE_RAW_BYTES/1024/1024/1024)) GiB, 需要数分钟)"
# ----------------------------------------------------------------------------
t0=$(date +%s)
parts=("$HERE"/chipyard-tree.tar.zst "$HERE"/chipyard-tree.tar.zst.part-*)
files=(); for f in "${parts[@]}"; do [ -e "$f" ] && files+=("$f"); done
cat "${files[@]}" | zstd -dc -T0 | tar -x --no-same-owner -C "$CY_PARENT"
ok "源码树解包完成 ($(( $(date +%s)-t0 ))s)"
t0=$(date +%s)
zstd -dc -T0 "$CS_FILE" | tar -x --no-same-owner -C "$CS_PARENT"
ok "coursier 缓存解包完成 ($(( $(date +%s)-t0 ))s) -> $CS_PARENT/coursier"

# ----------------------------------------------------------------------------
step "5/6 路径兼容与离线配置"
# ----------------------------------------------------------------------------
# 打包时被排除的目录, 建空目录保持结构
mkdir -p "$CY_DIR/.java_tmp" "$CY_DIR/.classpath_cache" "$CY_DIR/.conda-env/pkgs" "$CY_DIR/software/firemarshal"
cat > "$CY_DIR/software/firemarshal/README.OFFLINE" <<'EOF'
firemarshal 未随离线包一起打包(.git/modules 与 software/firemarshal 按需求排除)。
需要构建 Linux 镜像时, 再单独拷入 software/firemarshal。
EOF

if [ "$MODE" = prefix ]; then
  OLD_CY="$CANON_CY_DIR"
  OLD_HOME_CY="$CANON_HOME/$CANON_NAME"
  # 1) 入口脚本路径替换
  for f in "$CY_DIR/env.sh" "$CY_DIR/sims/firesim/env.sh"; do
    [ -f "$f" ] && sed -i "s|$OLD_CY|$CY_DIR|g; s|$OLD_HOME_CY|$CY_DIR|g" "$f"
  done
  # 2) .conda-env/bin/* 首行 shebang 替换 (内核解析 #! 不看 PATH)
  for f in "$CY_DIR/.conda-env/bin"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    head -c 2 "$f" 2>/dev/null | grep -q '^#!' || continue
    head -n 1 "$f" 2>/dev/null | grep -q "$OLD_HOME_CY\|$OLD_CY" || continue
    sed -i "1s|$OLD_HOME_CY|$CY_DIR|g; 1s|$OLD_CY|$CY_DIR|g" "$f"
  done
  # 3) .conda-env 内部文本配置 (activate.d / _sysconfigdata / pkgconfig)
  for f in "$CY_DIR/.conda-env/etc/conda/activate.d"/* \
           "$CY_DIR/.conda-env/lib/python3.10"/_sysconfigdata*.py \
           "$CY_DIR/.conda-env/lib/pkgconfig"/*.pc; do
    [ -f "$f" ] && grep -q "$OLD_HOME_CY\|$OLD_CY" "$f" 2>/dev/null && \
      sed -i "s|$OLD_HOME_CY|$CY_DIR|g; s|$OLD_CY|$CY_DIR|g" "$f" || true
  done
  ok "已完成 --prefix 路径重定位 -> $CY_DIR"
elif [ "$MODE" = canonical ]; then
  # conda 前缀写在 5000+ 个文件里: /home/z00008191/chipyard/.conda-env, env.sh 里是 /data/z00008191/chipyard
  CANON_HOME_CY="$CANON_HOME/$CANON_NAME"
  if [ ! -e "$CANON_HOME_CY" ] && [ ! -L "$CANON_HOME_CY" ]; then ln -s "$CY_DIR" "$CANON_HOME_CY"; fi
  [ "$(readlink -f "$CANON_HOME_CY")" = "$(readlink -f "$CY_DIR")" ] && ok "$CANON_HOME_CY -> $CY_DIR" || warn "$CANON_HOME_CY 已存在但不指向 $CY_DIR, 请检查"
  if [ "$HOME" != "$CANON_HOME" ]; then
    mkdir -p "$CANON_HOME/.cache"
    [ -e "$CANON_HOME/.cache/coursier" ] || ln -s "$CS_PARENT/coursier" "$CANON_HOME/.cache/coursier"
    ok "$CANON_HOME/.cache/coursier -> $CS_PARENT/coursier"
  fi
fi

if [ "$MODE" = prefix ]; then
  cat > "$CY_DIR/env-offline.sh" <<EOF
# 离线环境入口 (--prefix 模式):  source $CY_DIR/env-offline.sh
export CY_DIR="$CY_DIR"
export CONDA_PREFIX="\$CY_DIR/.conda-env"
export RISCV="\$CONDA_PREFIX/riscv-tools"
export PATH="\$CONDA_PREFIX/bin:\$RISCV/bin:\$PATH"
export GIT_EXEC_PATH="\$CONDA_PREFIX/libexec/git-core"
export PERL5LIB="\$CONDA_PREFIX/lib/perl5/site_perl:\$CONDA_PREFIX/lib/perl5/vendor_perl:\$CONDA_PREFIX/lib/perl5/core_perl:\$CONDA_PREFIX/lib/perl5/5.32\${PERL5LIB:+:\$PERL5LIB}"
[ -f "\$CONDA_PREFIX/ssl/cacert.pem" ] && export SSL_CERT_FILE="\$CONDA_PREFIX/ssl/cacert.pem"
[ -f "\$CY_DIR/scripts/fix-open-files.sh" ] && source "\$CY_DIR/scripts/fix-open-files.sh"
export COURSIER_CACHE="\$HOME/.cache/coursier/v1"
export COURSIER_MODE=offline
export SBT_OPTS="-Dsbt.ivy.home=\$CY_DIR/.ivy2 -Dsbt.global.base=\$CY_DIR/.sbt -Dsbt.boot.directory=\$CY_DIR/.sbt/boot/ -Dsbt.color=always -Dsbt.supershell=false -Dsbt.server.forcestart=true -Dsbt.offline=true"
[ -n "\${JAVA_TOOL_OPTIONS:-}" ] || export JAVA_TOOL_OPTIONS="-Xmx8G -Xss8M -Duser.home=\$HOME -Djava.io.tmpdir=\$CY_DIR/.java_tmp"
unset https_proxy http_proxy HTTPS_PROXY HTTP_PROXY
EOF
else
  cat > "$CY_DIR/env-offline.sh" <<EOF
# 离线环境入口:  source $CANON_CY_DIR/env-offline.sh
# 先加载 Chipyard 自带的 env.sh(激活 .conda-env, 设置 RISCV/PATH), 再强制 sbt/coursier 离线。
export CY_DIR=$CANON_CY_DIR
source "\$CY_DIR/env.sh"
export COURSIER_MODE=offline
export SBT_OPTS="-Dsbt.ivy.home=\$CY_DIR/.ivy2 -Dsbt.global.base=\$CY_DIR/.sbt -Dsbt.boot.directory=\$CY_DIR/.sbt/boot/ -Dsbt.color=always -Dsbt.supershell=false -Dsbt.server.forcestart=true -Dsbt.offline=true"
[ -n "\${JAVA_TOOL_OPTIONS:-}" ] || export JAVA_TOOL_OPTIONS="-Xmx8G -Xss8M -Duser.home=\$HOME -Djava.io.tmpdir=\$CY_DIR/.java_tmp"
unset https_proxy http_proxy HTTPS_PROXY HTTP_PROXY
EOF
fi
ok "已生成 $CY_DIR/env-offline.sh"

# ----------------------------------------------------------------------------
step "6/6 离线验证"
# ----------------------------------------------------------------------------
if [ "$DO_VERIFY" = 0 ]; then warn "按 --no-verify 跳过验证"; else
  VDIR="$(mktemp -d)"
  cat > "$VDIR/inner.sh" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
export HOME="$REAL_HOME"
cd "$CHECK_CY_DIR"
export PATH="$CHECK_CY_DIR/.conda-env/bin:$CHECK_CY_DIR/.conda-env/riscv-tools/bin:/usr/bin:/bin"
export RISCV="$CHECK_CY_DIR/.conda-env/riscv-tools"
export GIT_EXEC_PATH="$CHECK_CY_DIR/.conda-env/libexec/git-core"
export PERL5LIB="$CHECK_CY_DIR/.conda-env/lib/perl5/site_perl:$CHECK_CY_DIR/.conda-env/lib/perl5/vendor_perl:$CHECK_CY_DIR/.conda-env/lib/perl5/core_perl:$CHECK_CY_DIR/.conda-env/lib/perl5/5.32"
export COURSIER_CACHE="$HOME/.cache/coursier/v1"
export COURSIER_MODE=offline
pass=0; fail=0
chk() { local name="$1"; shift; if out="$("$@" 2>&1)"; then printf "  [ OK ] %-28s %s\n" "$name" "$(echo "$out" | head -1 | cut -c1-80)"; pass=$((pass+1)); else printf "  [FAIL] %-28s\n%s\n" "$name" "$(echo "$out" | tail -5)"; fail=$((fail+1)); fi; }
echo "  网络: $(curl -s -m 3 -o /dev/null https://repo1.maven.org 2>&1 && echo '可达(未隔离)' || echo '不可达')"
chk "java"              java -version
chk "python3"           python3 --version
chk "git / make"        bash -c 'git --version && make --version | head -1'
chk "cmake"             cmake --version
chk "verilator"         verilator --version
chk "firtool"           firtool --version
chk "riscv64-elf-gcc"   riscv64-unknown-elf-gcc --version
chk "riscv64-linux-gcc" riscv64-unknown-linux-gnu-gcc --version
chk "spike"             bash -c 'spike --help 2>&1 | head -1; true'
chk "qemu-riscv64"      qemu-system-riscv64 --version
T="$(mktemp -d)"
cat > "$T/t.c" <<'C'
int main(void){ volatile int a=0; for(int i=0;i<10;i++) a+=i; return a==45?0:1; }
C
chk "riscv 裸机编译"    bash -c "riscv64-unknown-elf-gcc -march=rv64imac -mabi=lp64 -nostdlib -ffreestanding -Wl,-e,main -o $T/t.elf $T/t.c && file $T/t.elf | cut -c1-70"
cat > "$T/t.v" <<'V'
module t; initial begin $display("verilator-ok"); $finish; end endmodule
V
chk "verilator+g++ 编译" bash -c "cd $T && verilator --binary --timing t.v >/dev/null 2>&1 && ./obj_dir/Vt"
SBT="java -jar scripts/sbt-launch.jar -Dsbt.ivy.home=$CHECK_CY_DIR/.ivy2 -Dsbt.global.base=$CHECK_CY_DIR/.sbt -Dsbt.boot.directory=$CHECK_CY_DIR/.sbt/boot/ -Dsbt.color=false -Dsbt.supershell=false -Dsbt.offline=true"
export JAVA_TOOL_OPTIONS="-Xmx8G -Xss8M -Duser.home=$HOME -Djava.io.tmpdir=$CHECK_CY_DIR/.java_tmp"
chk "sbt 离线解析(chipyard)" bash -c "$SBT 'project chipyard' update 'exit' > \$0 2>&1; tail -3 \$0 | grep -q success && echo 'success (project chipyard update)' || { tail -15 \$0; false; }" "$T/sbt.log"
if [ "${DEEP:-0}" = 1 ]; then
  chk "生成 Rocket RTL" bash -c "make -C sims/verilator verilog CONFIG=TinyRocketConfig >/tmp/deep_verilog.log 2>&1 && tail -1 /tmp/deep_verilog.log"
fi
echo "  汇总: 通过 $pass, 失败 $fail"
[ "$fail" = 0 ]
INNER
  chmod +x "$VDIR/inner.sh"
  CHECK_CY_DIR="$CANON_CY_DIR"
  [ "$MODE" = prefix ] && CHECK_CY_DIR="$CY_DIR"
  export REAL_HOME="$HOME" CANON_CY_DIR CHECK_CY_DIR DEEP
  rc=0
  if [ "$MODE" = stage ]; then
    # 试装: 在命名空间里把试装目录 bind 到标准路径
    [ "$NS_OK" = 1 ] || die "试装模式需要 unshare -Urmn 支持"
    cat > "$VDIR/outer.sh" <<OUTER
set -e
mount --bind "$CY_DIR" "$CANON_CY_DIR"
mkdir -p "$CANON_HOME/.cache" 2>/dev/null || true
mount --bind "$CS_PARENT/coursier" "$CANON_HOME/.cache/coursier"
exec bash "$VDIR/inner.sh"
OUTER
    echo "  [试装模式] 在断网命名空间内, 把 $CY_DIR 挂载到 $CANON_CY_DIR 后验证"
    unshare -Urmn bash "$VDIR/outer.sh" || rc=$?
  elif [ "$NS_OK" = 1 ]; then
    echo "  在断网命名空间 (unshare -Urn) 内验证"
    unshare -Urn bash "$VDIR/inner.sh" || rc=$?
  else
    bash "$VDIR/inner.sh" || rc=$?
  fi
  rm -rf "$VDIR"
  [ "$rc" = 0 ] && ok "离线验证全部通过" || { bad "离线验证有失败项 (见上)"; }
fi

echo
echo "=================================================================="
if [ "$NFAIL" = 0 ]; then
  echo "恢复完成 ($NWARN 项警告)。使用方法:"
  if [ "$MODE" = canonical ] || [ "$MODE" = prefix ]; then
    echo "    source $CY_DIR/env-offline.sh"
    echo "    cd $CY_DIR/sims/verilator && make CONFIG=RocketConfig ..."
  else
    echo "  试装目录 $CY_DIR 仅用于验证, 正式使用请不带 --target 重新运行。"
  fi
else
  echo "恢复结束但有 $NFAIL 项失败, 请查看日志 $LOG"; exit 1
fi
