# Chipyard 离线环境 打包与恢复说明

目标:把 `/data/z00008191/chipyard` 现有的开发环境(含 conda 环境、RISC-V 工具链、Scala 依赖缓存、已编译的产物)打成离线包,在**没有外网**的 **Ubuntu 22.04 x86_64** 上一键恢复。

## 1. 目录内容

| 文件 | 说明 |
|---|---|
| `pack_chipyard_offline.sh` | 打包脚本(在现有环境的机器上运行) |
| `restore_chipyard_offline.sh` | 恢复脚本(在目标机器上运行),含环境检查、依赖自动安装、离线验证 |
| `README_恢复说明.md` | 本文档 |
| `chipyard-tree.tar.zst.part-NN` | Chipyard 源码树 + `.conda-env`(含 RISC-V 工具链、verilator、JDK、sbt 等),按 1900 MB(适配 GitHub LFS 单文件 2 GB 上限) 分卷 |
| `coursier-cache.tar.zst` | Scala/sbt 依赖缓存(`~/.cache/coursier`) |
| `deps/debs/*.deb` | Ubuntu 22.04 的 `zstd`、`libzstd1`(解包需要,最小化系统可能没有) |
| `MANIFEST.env`、`SHA256SUMS` | 打包清单与校验和 |
| `pack_vlsi_offline.sh` | VLSI 补充打包脚本(ASAP7 PDK + OpenROAD/Yosys/KLayout + Hammer + VLSI 配置) |
| `restore_vlsi_offline.sh` | VLSI 补充恢复脚本(在主环境恢复完成后运行,含离线验证) |
| `vlsi-tools-pdk.tar.zst[.part-NN]` | `/data/z00008191/opt/vlsi`(ASAP7 PDK NLDM/LEF/GDS/ORFS + Yosys + OpenROAD + KLayout) |
| `vlsi-chipyard-overlay.tar.zst` | Chipyard `vlsi/` 增量代码(`example-vlsi-asap7-openroad`、`asap7-openroad*.yml`、`tutorial.mk`)与 `.conda-env` 中的 `hammer-vlsi[asap7]` |
| `MANIFEST_VLSI.env`、`SHA256SUMS_VLSI` | VLSI 补充包清单与校验和 |
| `pack_firemarshal_offline.sh`、`restore_firemarshal_offline.sh` | FireMarshal 补充包的打包/恢复脚本(见 §10) |
| `firemarshal-tree.tar.zst[.part-NN]` | `software/firemarshal` 源码、子模块 git 数据、buildroot 源码包缓存 |
| `deps/firemarshal-debs/*.deb`、`firemarshal-tools/` | 构建镜像所需的系统工具,以及用 `fuse2fs` 实现的 `guestmount`/`guestunmount` 包装 |
| `MANIFEST_FIREMARSHAL.env`、`SHA256SUMS_FIREMARSHAL` | FireMarshal 补充包清单与校验和 |
| `pack-*.log`、`restore-*.log` | 运行日志 |

整个目录一起拷贝(U 盘 / 内网盘),不要只拷其中一部分。

## 2. 包里有什么、没有什么

**已包含**

- `/data/z00008191/chipyard` 全部源码与子模块**工作区**(含未提交的改动,如 `fpga/src/main/scala/a7lite`、`FireSimA7LiteBaremetalConfig`、`sims/firesim` 的 a7lite_eth 平台)
- `.conda-env`:Python 3.10、JDK、sbt、Verilator、CIRCT(firtool)、cmake、ninja、qemu-system-riscv64、GCC 工具链,以及 `riscv-tools`(`riscv64-unknown-elf-*`、`riscv64-unknown-linux-gnu-*`、spike 等)
- 已编译的 Scala 产物(各 `target/` 目录、`.classpath_cache/*.jar`——后者是 `make` 的依赖,tapeout 工程依赖的 play-json 不在 coursier 缓存里,缺了它离线无法重建)、`sims/verilator`、`sims/firesim` 的已生成产物(`generated-src`、`output`),因此恢复后不需要重新全量编译
- sbt 依赖:`.ivy2`、`.sbt`(随源码树)与 `~/.cache/coursier`

**主包没有打包**

- `.git/modules`(各子模块的 git 历史)—— 子模块目录里的文件完整,但 `git log/status` 在子模块内不可用;顶层仓库的 `.git`(67 MB)保留
- `software/firemarshal`(只留空目录和 `README.OFFLINE`)—— 由 FireMarshal 补充包提供,见 §10

**可再生/无用,也没有打包**

`.conda-env/.condatmp`(500 MB 临时文件)、`.conda-env/pkgs`(包缓存)、`.conda-lock-env`、`tags`、`*.log`、`__pycache__`

**离线环境里依然需要自备**

- Vivado(Xilinx 工具,自行安装)
- 从网络下载内容的流程:`git submodule update`、`conda install`、`pip install` 等

## 3. 打包(在现有环境机器上)

```bash
cd /data/z00008191/chipyard_env
./pack_chipyard_offline.sh               # 默认: zstd -6, 全部核, 分卷 1900M
./pack_chipyard_offline.sh --dry-run     # 只检查并打印排除项
```

常用选项:`--level N`(压缩级别)、`--split 0`(不分卷)、`--no-debs`(不下载 .deb)、`--force`(忽略 sbt/仿真进程检查)。

脚本会:检查工具、确认没有 sbt/仿真进程在使用目录、下载 `zstd`/`libzstd1` 的 .deb、`tar | zstd | split` 打包源码树、打包 coursier 缓存、生成 `MANIFEST.env` 与 `SHA256SUMS`。

## 4. 恢复(在目标 Ubuntu 22.04 上)

目标机最低要求:x86_64、glibc ≥ 2.35(Ubuntu 22.04 自带)、内存 ≥ 16 GiB(建议)、可用磁盘约 **25 GiB**(源码树解开约 17 GiB + coursier 0.3 GiB + 余量)。

```bash
cd chipyard_env                                   # 拷过去的目录
./restore_chipyard_offline.sh --check-only        # 先只做环境检查, 不改动系统
./restore_chipyard_offline.sh                     # 一键恢复
```

恢复脚本的 6 个步骤:

| 步骤 | 内容 |
|---|---|
| 1 环境检查 | OS/架构/glibc、内存、磁盘、数据文件是否齐全、必需命令、目标路径与 sudo 权限、是否支持断网命名空间验证 |
| 2 依赖自动安装 | 缺 `zstd` 时:① 有 sudo → 用随包 `.deb` `dpkg -i`;② 无 sudo → 把 `.deb` 解到 `~/.local/share/chipyard-offline-deps` 并加入 `PATH`;③ 仍不行再试 `apt-get`(需要软件源)。然后校验 SHA256 |
| 3 路径准备 | 创建 `/data/z00008191`(必要时 sudo);若当前用户 HOME 不是 `/home/z00008191`,创建兼容目录 |
| 4 解包 | 源码树 → `/data/z00008191/chipyard`;coursier 缓存 → `$HOME/.cache/coursier` |
| 5 路径兼容与离线配置 | 建软链接 `/home/z00008191/chipyard -> /data/z00008191/chipyard`;生成 `env-offline.sh`;为被排除的目录建空目录 |
| 6 离线验证 | 在断网命名空间内检查 java/python/git/make/cmake/verilator/firtool/riscv 工具链/qemu,编译一个 RISC-V 裸机程序,用 Verilator 编译运行一个小模块,并让 sbt 以离线模式解析 `chipyard` 工程 |

其他选项:`--force`(目标已存在时先改名备份)、`--skip-checksum`、`--no-verify`、`--deep`(验证时再生成一份 `TinyRocketConfig` 的 RTL,数分钟)、`--yes`(全部确认,适合自动化)。

### 4.1 使用

```bash
source /data/z00008191/chipyard/env-offline.sh   # 激活 conda、设置 RISCV/PATH, 强制 sbt/coursier 离线
cd /data/z00008191/chipyard/sims/verilator
make CONFIG=RocketConfig                         # 示例
```

`env-offline.sh` 先加载 Chipyard 自带的 `env.sh`,再设置:`COURSIER_MODE=offline`、`SBT_OPTS` 增加 `-Dsbt.offline=true`、清除代理变量、设置 JVM 内存参数。

## 5. 为什么路径不能改

| 路径 | 原因 |
|---|---|
| `/data/z00008191/chipyard` | `env.sh`、sbt/zinc 增量编译的分析文件、FireSim 平台文件都写了这个绝对路径;换路径会触发全量重编译,部分脚本会直接失效 |
| `/home/z00008191/chipyard` | conda 环境的前缀写在 5000+ 个文件里(含 634 个 ELF 二进制,无法 sed 替换),`conda activate` 与 `.conda-env/bin` 下的脚本依赖它 |
| `/home/z00008191/.cache/coursier` | sbt 的 classpath 直接引用该路径下的 jar |

因此目标机**应使用同样的路径**。用户名不同也可以:脚本会用 `sudo` 创建 `/home/z00008191` 作为兼容目录,并把其中的 `chipyard`、`.cache/coursier` 软链接到真实位置。**没有 sudo 且 `/data/z00008191`、`/home/z00008191` 不可写时无法恢复**,请让管理员先执行:

```bash
sudo mkdir -p /data/z00008191 /home/z00008191
sudo chown $(id -un):$(id -gn) /data/z00008191 /home/z00008191
```

## 6. 试装/演练模式

在同一台机器上不覆盖现有环境,验证包可用:

```bash
./restore_chipyard_offline.sh --target /data/z00008191/restore_test --yes
```

解到 `restore_test/chipyard`,验证时在用户命名空间(`unshare -Urmn`)里把它绑定挂载到标准路径并断网运行,验证完即可删除该目录。

## 7. 常见问题

| 现象 | 处理 |
|---|---|
| `缺少命令: zstd` 且没有 sudo | 脚本会自动解到用户目录;若报 `dpkg-deb` 不存在,请管理员 `sudo dpkg -i deps/debs/*.deb` |
| `$CANON_PARENT 不可写` | 见 §5,让管理员创建目录并授权 |
| 磁盘不足 | 源码树解开约 17 GiB;把包放在别的盘,目标盘留 25 GiB 以上 |
| `SHA256 校验失败` | 拷贝损坏,重新拷贝出错的文件(`sha256sum -c SHA256SUMS` 可定位) |
| sbt 提示要联网 | 确认已 `source env-offline.sh`;检查 `~/.cache/coursier` 是否存在且 `/home/z00008191/.cache/coursier` 指向它 |
| 第一次编译很慢 | sbt 增量编译命中缓存时很快;若用户名/路径不同导致 classpath 变化,会重编译一遍 |
| `unshare` 不可用 | 只影响验证的断网隔离,不影响使用;可 `--no-verify` |
| 需要 `git log` / 子模块历史 | 本包不含 `.git/modules`,需要时从原环境另行拷贝 `.git/modules` |
| 需要 FireMarshal / Linux 镜像构建 | 主包不含,恢复主包后运行 `./restore_firemarshal_offline.sh`,见 §10 |

## 8. 验证记录

- 打包产物:源码树 2 个分卷(3.7 GiB + 2.6 GiB)+ coursier 缓存 231 MiB + deb,共约 6.6 GiB;解开后源码树约 16 GiB。
- 在打包机上用试装模式(`--target ... --deep`)恢复到另一个目录,并在**断网命名空间**中通过全部 14 项检查,包括 sbt 离线解析和 `make -C sims/verilator verilog CONFIG=TinyRocketConfig` 离线生成 RTL。
- **还没有**在另一台全新的 Ubuntu 22.04 上验证,也没有验证 `.git/modules` 缺失对子模块内 git 操作的影响。
- 试装验证时发现:`unshare -r` 下 Java 的 `user.home` 会变成 `/root`,导致 coursier 访问 `/root/.cache`。`env-offline.sh` 已加入 `-Duser.home=$HOME`;正常用户登录不受影响。

## 9. VLSI 补充包 (ASAP7 7nm + Hammer + Yosys + OpenROAD + KLayout)

主包(`chipyard-tree.tar.zst.part-*`)不包含开源 VLSI 工具链与 ASAP7 PDK。补充包独立打包,可在不重打主包的前提下叠加恢复。

### 9.1 补充包内容

- **`vlsi-tools-pdk.tar.zst`** → `/data/z00008191/opt/vlsi`
  - `asap7/`(`asap7_pdk_r1p7`、`asap7sc7p5t_27` 的 NLDM `.lib.gz`、LEF、GDS、CDL、Verilog、qrc;排除 2.7 GiB `.git` 历史与 2.6 GiB 未使用的 `LIB/CCS`)
  - `asap7-orfs/`(`asap7_4x.lyt`、`asap7.lyp`、`rcx_patterns_4x.rules`、`setRC_4x.tcl`、`asap7_drc.py`)
  - `conda-yosys/`(Yosys 0.27)、`conda-openroad/`(OpenROAD 2.0)、`conda-klayout/`(KLayout 0.28.5)
- **`vlsi-chipyard-overlay.tar.zst`** → `/data/z00008191/chipyard`
  - `vlsi/tutorial.mk`、`vlsi/example-vlsi-asap7-openroad`、`vlsi/example-designs/asap7-openroad.yml`、`vlsi/example-designs/asap7-openroad-rocket.yml`
  - `.conda-env` 中的 `hammer-vlsi[asap7]==1.2.0`、`gdspy==1.4`、`ruamel.yaml==0.17.40`、`numpy==1.26.4` 及 CLI 入口(`hammer-vlsi`、`asap7_gds_scale` 等)

### 9.2 打包与恢复

```bash
# 打包 (在现有环境机器上)
cd /data/z00008191/chipyard_env
./pack_vlsi_offline.sh

# 恢复 (目标机先完成 restore_chipyard_offline.sh 后运行)
./restore_vlsi_offline.sh --check-only
./restore_vlsi_offline.sh
```

### 9.3 离线运行 ASAP7 + OpenROAD 完整流程

```bash
source /data/z00008191/chipyard/env-offline.sh
cd /data/z00008191/chipyard/vlsi
make buildfile tutorial=asap7-openroad   # 生成 TinyRocketConfig RTL 与 Hammer 配置
make syn       tutorial=asap7-openroad   # Yosys 逻辑综合
make par       tutorial=asap7-openroad   # OpenROAD 布局布线 + OpenRCX + KLayout GDSII + 4x→1x 缩放
```

## 10. FireMarshal 补充包(离线构建 Linux 镜像)

在主包恢复完成后叠加恢复。恢复后可断网从源码构建 OpenSBI、Linux 6.16、busybox 和 buildroot 根文件系统。编译器、RISC-V 工具链和 QEMU 来自主包。

### 10.1 内容

- `software/firemarshal` 源码,含未提交改动、`workloads/arty-rocket-linux.json`、`marshal-config.yaml`
- 6 个子模块的工作区与 git 数据:linux、opensbi、buildroot、busybox、iceblk-driver、icenet-driver。FireMarshal 用 git 状态判断是否需要重建,所以 git 数据不能省
- `buildroot/dl`:`prototype`(默认)、`chipyard`、`firechip` 三种板级配置所需的全部源码包

**不包含**:

- 已有的镜像、日志和编译产物
- Fedora/Ubuntu 发行版基础镜像,所以 `fedora-base`、`ubuntu-base` 类 workload 不能离线构建
- 自行在 buildroot 配置中新增的软件包。需在有网机器上加好配置后重新打包

### 10.2 恢复与构建

```bash
./restore_firemarshal_offline.sh --check-only   # 只检查
./restore_firemarshal_offline.sh                # 恢复 + 快速验证
./restore_firemarshal_offline.sh --build        # 恢复 + 断网完整构建 + QEMU 启动(8 核实测约 15~21 分钟)

source /data/z00008191/chipyard/env-firemarshal-offline.sh
cd /data/z00008191/chipyard/software/firemarshal
./marshal build    workloads/arty-rocket-linux.json   # 磁盘版: *-bin + *.img
./marshal -d build workloads/arty-rocket-linux.json   # nodisk 版: 单个 *-bin-nodisk
```

产物在 `images/prototype/arty-rocket-linux/`。已恢复过时加 `--force`(先改名备份)。`--build --board chipyard|firechip` 可验证其他板级。

构建时会出现 3 次 `Attempting to download cached image`,这是 FireMarshal 尝试下载预构建镜像,离线时失败后自动转为本地构建,属正常现象。

### 10.3 目标机要求

- **请用普通用户构建,不要用 root**:root 下 buildroot 解包会尝试修改文件属主,在受限环境中会失败
- `/usr/bin/sudo` 文件必须存在(FireMarshal 启动时固定调用),但不要求有 sudo 权限
- `/usr/bin/file` 必须存在(buildroot 写死了路径);没有免密 sudo 时还需要 `/dev/fuse` 和 `fusermount3`。缺少时脚本用随包 `.deb` 安装,没有 sudo 权限则打印需要管理员执行的命令
- `cpio`、`depmod`、`gawk`、`fuse2fs` 缺少时使用 `/data/z00008191/chipyard/.firemarshal-offline` 里的随包版本,不安装进系统

### 10.4 用 QEMU 手动启动

本机主包的 QEMU 8.2 不能用 `-bios none -kernel` 加载这些 ELF(链接地址为 0,与 QEMU 的 ROM 重叠),因此 `marshal launch` 不可用。需先转成裸镜像:

```bash
O=images/prototype/arty-rocket-linux
riscv64-unknown-linux-gnu-objcopy -S -O binary $O/arty-rocket-linux-bin-nodisk /tmp/fw.bin
qemu-system-riscv64 -nographic -machine virt -smp 1 -m 1G -bios /tmp/fw.bin
```

### 10.5 重新打包

```bash
./pack_firemarshal_offline.sh --dry-run
./pack_firemarshal_offline.sh
```

打包会在源目录初始化缺少的驱动子模块,并把缺少的源码包下载到 `buildroot/dl`,不影响已有产物。文件中若含当前代理的口令则中止打包。

### 10.6 验证记录

2026-12-23/24,在 Ubuntu 22.04.5 最小根文件系统(ubuntu-base,chroot)中,以无 sudo 权限的普通用户、断网、从恢复到构建完整执行:

| 板级 | workload | `marshal build` | `marshal -d build` | QEMU 启动到 `login:` |
|---|---|---|---|---|
| prototype | `arty-rocket-linux` | 803 s | 55 s | 磁盘版、nodisk 版均通过 |
| chipyard | `br-base` | 977 s | 56 s | 磁盘版、nodisk 版均通过 |
| firechip | `br-base` | 1130 s | 68 s | 磁盘版、nodisk 版均通过 |

**未验证**:另一台物理机;FPGA 实板启动;测试共用打包机的内核(含 `/dev/fuse`);测试中 `/usr/bin/sudo` 是始终返回失败的占位脚本,`file`、`fuse3` 由随包 `.deb` 预先装入。
