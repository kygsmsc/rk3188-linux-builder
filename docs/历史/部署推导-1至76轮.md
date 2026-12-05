> **文件位置提示（2026-12-01 整理）**：本文历史章节里提到的 `phy-*.txt`、`pc5-*.txt`、
> `clk-*.txt`、`shell-*.txt`、`dhcp-*.txt` 等一次性串口脚本，已全部移到仓库外的
> `archive/serial/`；三个历史 DTS 变体在 `archive/dts/`；冗余 parameter 在
> `archive/parameter/`。`fix/` 下只保留构建必需的 18 个文件。
> 索引见 `archive/INDEX.md`。

---

# 修复文件部署说明（串口 ttyS2 / UART2，MMIO 0x20064000）

## 一、仓库目录结构（按脚本里的实际引用路径摆放）

```
你的 GitHub 仓库/
├── build.yml                  ← 用 fix/build.yml 整体替换
├── parameter.txt              ← 新增，放仓库根目录（fix/parameter.txt）
├── build_rootfs.sh            ← 已在包内（第七十七轮补入）
├── configs/
│   └── rk3188_defconfig       ← 新增（Armbian rk3188 配置，作为 3188_defconfig）
├── lib/
│   ├── common.sh              ← 已在包内（第七十七轮补入）
│   ├── rootfs_inner.sh         ← 原附件 rootfs_inner.sh.txt 改名
│   └── rootfs_inner.sh        ← chroot 内配置（已按 RK3188 大改）
├── dts/
│   └── rk3188-adesk-std.dts    ← 原附件 rk3188-adesk-std.dts.txt 改名放入
└── tools/
    └── inspect_rk_img.sh       ← 新增（镜像格式体检/对比脚本，仅 bash+python3）
```

> `build_rootfs.sh` 通过 `source "$SCRIPT_DIR/lib/common.sh"` 找 lib；
> `common.sh` 通过 `$LIB_DIR/rootfs_inner.sh` 找内部脚本，所以这两个 sh 都在 `lib/`。

## 二、本次需要替换 / 新增的文件

| 文件 | 处理方式 | 说明 |
|---|---|---|
| `build.yml` | **整体替换** | 步骤 7 用仓库 `configs/rk3188_defconfig`；步骤 8 用 Rockchip mkbootimg 打 Android boot image；产物附带未封装 zImage/zImage-dtb |
| `configs/rk3188_defconfig` | **新增到 `configs/`** | Armbian rk3188 调过的内核配置（定时器/时钟/GRF/RK808 PMIC/eMMC/以太网/DWC2 全套）；workflow 拷贝为 `arch/arm/configs/rk3188_defconfig` 后 `make rk3188_defconfig`，olddefconfig 适配 6.12 |
| `parameter.txt` | **新增到仓库根** | cmdline `root=/dev/mmcblk1p1` + `blkdevparts=mmcblk1:-@28M(rootfs)`（实测落点）+ `-@0x0000C000(rootfs)`（工具标称，工具会再+4MiB），console=`ttyS2`；mtdparts（烧写布局）与 dwc_driver 保留（loader/刷机工具需要，主线内核忽略） |
| `lib/mkkrnlimg.c` | **已弃用，仅备查** | KRNL tag 封装不被老 SDK loader 接受；workflow 改用 mkbootimg，此文件不再调用 |
| `tools/inspect_rk_img.sh` | **新增** | 对比原厂镜像与产物头结构，判断封装格式（详见诊断报告第四节） |

## 三、串口：ttyS2（UART2，MMIO 0x20064000）

实机 TTL 日志证据：earlycon 地址 `0x20064000`（= uart2），8250 probe 的 `0x10124000`（= uart0）；TTL 接在 uart2。设备树与 cmdline 三处对齐到 ttyS2：

- `aliases { serial2 = &uart2; }`（dtsi 默认 serial2→uart2，已显式列出）✓
- `chosen { stdout-path="serial2:..."；bootargs="console=ttyS2,115200 ..." }` ✓
- `&uart2 { status = "okay"; }` ✓

与 `parameter.txt` 的 `console=ttyS2,115200` 一致。（早期误改成 ttyS0/uart0，会导致 console 切到未接线的 uart0、后续日志全部丢失，表现为"切换后假死"。）

## 四、本次修复点对照（对照编译教程 + Armbian rk3188 config 复核）

1. **boot.img 打包格式**（致命）：教程用 Rockchip mkbootimg 打 **Android boot image**（`ANDROID!` header，kernel_addr=0x60408000）；项目原来自写 KRNL tag 封装，老 SDK loader 按 Android boot header 解析会错位，卡在加载阶段。步骤 8 已改为 clone `neo-technologies/rockchip-mkbootimg` 编译并调用 `mkbootimg --kernel zImage-dtb -o boot.img`。
2. **内核配置**（重要）：教程直接用 Armbian rk3188 config 作为 defconfig。项目原来用 `multi_v7_defconfig` + 零散补项，缺定时器、时钟、GRF、RK808 PMIC MFD、IOMMU、DWC2、以太网等。步骤 7 已改为把 `configs/rk3188_defconfig` 拷为 `arch/arm/configs/rk3188_defconfig`，`make rk3188_defconfig` 后 `olddefconfig` 适配 6.12；再显式锁定 APPENDED_DTB / ATAG_COMPAT / EARLYCON / FROM_BOOTLOADER。
3. **dtb 编译不再吞错**：去掉 `2>/dev/null || true`，DTS 报错会让 CI 直接失败；找不到本机 dtb 直接退出，不再回退到别的板子的 dtb。
4. **根分区挂载**（第五轮修正 / 第八轮把起点改为 24MiB）：eMMC 上**根本没有分区表**（老 SDK 按 parameter 绝对扇区裸写，扇区 0 就是 loader，没有 MBR/GPT；第五轮日志 `unknown-block(179,1)` + 分区列表只有整盘即为此证）。因此"擦 MBR 让 loader 重建分区表"不成立，改由内核自己建分区：cmdline 加 `blkdevparts=mmcblk1:-@24M(rootfs)`（6.12 `block/partitions/cmdline.c`，源码注释原文即"for fixed block (eMMC) embedded devices. It has no MBR"），在 mmcblk1 上从 28MiB 到盘尾建 1 个 rootfs 分区，即 `/dev/mmcblk1p1`。只建 rootfs 一个分区（不建 boot），分区号天然是 p1，`root=` 无需改成 p2。依赖 `CONFIG_PARTITION_ADVANCED=y` + `CONFIG_CMDLINE_PARTITION=y`，步骤 6 已强制校验并在产物里附 `kernel.config`。
5. **dtb 选择**：按型号精确匹配 `dtb_out/*rk3188*.dtb`。

## 五、刷机后看串口的判断标准

对照同一代 RK3188 loader 的成功日志，正常顺序是：

```
start_linux=====28658
4419477 Starting kernel...@0x60408000   ← 跳转前这一行必须出现
[ 0.000000] Booting Linux on physical CPU ...
```

- `start_linux` 之后出现 `Starting kernel...@0x60408000` → loader 已完成加载；再出现 `Booting Linux on physical CPU` 即封装问题已解决。
- **只到 `start_linux=====...`、没有 `Starting kernel...` 这一行** → 卡在 loader 解析头/拷贝内核阶段：先用 `tools/inspect_rk_img.sh` 对比原厂镜像头格式（诊断报告第四节），对齐封装格式。
- 有 `Starting kernel...` 但仍无内核日志 → loader(ATAG) 与主线内核(DTB) 跨代兼容问题，可打开 `build.yml` 步骤 7 的 DEBUG_LL 注释块观察解压输出，最终方案是换 mainline U-Boot。
- 内核日志正常但最后报 `unknown-block(179,x)` / 找不到根分区 → eMMC 无标准分区表，且 cmdline 里没有 `blkdevparts`（或内核没编 `CONFIG_CMDLINE_PARTITION`）。正确表现是先打印 `mmcblk1: p1`，再 `EXT4-fs (mmcblk1p1): mounted filesystem`（详见诊断报告第十节、第十三节）。

## 六、本地体检产物镜像

```bash
chmod +x tools/inspect_rk_img.sh
tools/inspect_rk_img.sh 原厂_kernel.img 产物/boot.img 产物/unpacked/zImage-dtb
```

脚本输出每个镜像的 magic、size 字段、CRC 位置、fdt 偏移与头尾 hexdump，用于判断 loader 期望的
封装格式（Android boot.img / KRNL 封装 / 老 SDK 2KB 头）。

## 七、备查：旧 KRNL 封装器（已弃用，workflow 不调用）

`lib/mkkrnlimg.c` 仅留作格式对照；boot.img 由步骤 8 的 Rockchip mkbootimg 打包。
如需本地编译备查：

```bash
gcc lib/mkkrnlimg.c -o mkkrnlimg
# ./mkkrnlimg zImage-dtb boot.img   # 旧 KRNL 格式，本项目不再使用
```

旧格式结构：`tag(4) + size(4) + 内核内容 + CRC(4)`，CRC 为标准 zlib/u-boot CRC32。

---

## 第八轮结论（ttl-rz8 救援 init 实测）

救援 init 用 `dd` 逐偏移读 ext4 超级块，唯一命中在 **24MiB（25165824 字节）**：

```
25165824 字节 (= 24 MiB) : ext4 ✅ 卷标=[rootfs]
20971520 字节 (= 20 MiB) : 无 ext4 (magic=0000)   ← 前 64 字节是 "ANDROID!"（残留 boot.img 头）
```

`losetup -o 25165824 /dev/loop0 /dev/mmcblk1` + `mount -t ext4` 成功挂载，
`df -h` 显示 973.4M 总容量 / 288.8M 已用，与 CI 打印的 `rootfs 实际 289MB` 吻合
→ **盘上那份就是本包的 rootfs.img，且内容完整**。

由此确定：前七轮 "No filesystem could mount root, tried: ext4" 的根因不是镜像、
不是 DTS、也不是分区表机制，而是 **工具把 rootfs 写在了 24MiB，内核却去 20MiB 找**。
20MiB 不是 8MiB 对齐点，24MiB 是它之后最近的 8MiB 边界（RK 烧写工具按分区粒度对齐）。

本轮三处同步改为 24MiB：`blkdevparts ... @24M`、`mtdparts ... -@0x0000C000(rootfs)`、
DTS `bootargs` 同一份 CMDLINE；CI 增加"两处偏移必须一致"的硬校验。

另外修掉救援 init 的两个误判：

1. `mount -o rw,loop,offset=$FO` 在 busybox 下把 `offset` 当 ext4 选项传给内核
   （日志里 `ext4: Unknown parameter 'offset'`），改为优先 `losetup -o` 再 mount；
   若找到的起点等于 p1 起点（`/sys/class/block/mmcblk1p1/start`），直接挂 p1。
2. `[ -e /newroot/sbin/init ]` 是误判：Ubuntu 的 `/sbin` 是指向 `/usr/sbin` 的绝对软链，
   未 chroot 时按 initramfs 的 `/` 解析必然失败。改为检查 `/newroot/etc/os-release`
   与 `/newroot/usr/lib/systemd/systemd`（不带软链的实体文件）。

---

## 第九轮结论（ttl-rz9 已能进救援 init，但挂载失败）

```
mmcblk1: p1(rootfs)
[rescue]  25165824 字节 (= 24 MiB) : ext4 超级块 ✅ 卷标=[rootfs]
[rescue]  29360128 字节 (= 28 MiB) : ext4 超级块 ✅ 卷标=[rootfs]
JBD2: no valid journal superblock found
EXT4-fs (mmcblk1p1): Could not load journal inode
mount: mounting /dev/mmcblk1p1 on /newroot failed: Invalid argument
```

盘上出现两份 rootfs 头（相差 4MiB）。ext4 备份超级块按 128MiB 分组，
4MiB 间隔只能是两份拷贝 → 24MiB 是旧拷贝（超级块还在、日志区被后一次写入覆盖，
所以挂不上），新写入落在 28MiB。

规律（两轮实测吻合）：**工具写盘位置 = parameter 里 rootfs 偏移 + boot 偏移 4MiB**
（0xA000→24MiB，0xC000→28MiB）。

本轮改动：

1. `blkdevparts=mmcblk1:-@28M(rootfs)`，mtdparts 仍写 `0xC000`（差值 4MiB 是正常配置）。
2. rescue init 判定标准从 "magic=53ef" 改为 **"能真正挂上 + 有 /etc/os-release"**，
   旧拷贝挂不上自动跳过，选可用那份 switch_root。
3. CI 增加按上述规则自动推导的硬校验（`blkdevparts = mtdparts ×512 + 4MiB`）。

用户看到的 `/ #` 是 initramfs 里的 BusyBox ash（`sh: can't access tty` 即为其特征），
不是 Ubuntu 系统提示符 —— 所以没有登录提示、没有密码输入。进系统后才会出现
`Ubuntu 22.04 ... login:`。

---

## 第十轮（对照教程截图后的修正）

教程（`rk3188自行编译linux刷机包教程.txt`）第 7 步打包方式：

```
./mkbootimg --kernel ../3188/kernel-dtb -o ../3188/boot.img
```

**没有 --ramdisk，也没有 --cmdline**。教程 TTL 截图里的启动路径是：

```
mmcblk0: p1
EXT4-fs (mmcblk0p1): mounted filesystem 7c...
Freeing unused kernel image (initmem) memory: 1024K
Run /sbin/init as init process
systemd[1]: systemd 247.3-7+deb11u4 running in system mode
Welcome to Debian GNU/Linux 11 (bullseye)!
```

即：**内核自己挂 `/dev/mmcblk0p1`，自己 exec `/sbin/init`，中间没有任何脚本**。

前几轮我们把救援 initramfs 塞进 `boot.img`，内核就不会自己挂根了，全部交给
`/init`；它挂不上就落进 BusyBox（`sh: can't access tty`），于是用户看到
"`/ #` 提示符、没有登录提示"。这不是登录被禁用，是**根本没进系统**。

据此本版改正：

| 产物 | 内容 | 用途 |
|---|---|---|
| `boot.img` | 纯内核 + dtb，无 ramdisk | **主刷件**（教程路线，内核自己挂根） |
| `boot-rescue.img` | 带救援 initramfs | 仅诊断：需要看 eMMC 里哪段有 ext4 时刷它 |

同时保留上一轮的 `blkdevparts=mmcblk1:-@28M(rootfs)`（数据实测落在 28MiB）
与救援 init 的"试挂"判定（挂得上 + 有 /etc/os-release 才认）。

差异说明（教程设备 vs 本机）：

| 项 | 教程盒子 | 本机 |
|---|---|---|
| eMMC 设备名 | `mmcblk0`（mmc0） | `mmcblk1`（mmc1，1021c000.mmc） |
| 分区表 | 有 `p1`（原厂 GPT/MBR 还在） | **无** MBR/GPT，必须 `blkdevparts` 现造 p1 |
| 根分区 | `/dev/mmcblk0p1` | `/dev/mmcblk1p1`（内核按 blkdevparts 建） |
| boot.img | 无 ramdisk | 本版同样改为无 ramdisk |

---

## 第十一轮：本机没有 SD/TF 卡槽 → 关掉 &mmc0

`ttl-rz9` 里这一行就是空探测：

```
[    2.555985] mmc_host mmc0: Bus speed (slot 0) = 31821429Hz (slot req 400000Hz ...)
```

之后没有任何 `mmc0: new SD card` —— 因为板子没有卡槽。这不是启动失败原因，
但保持 `status="okay"` 有两个副作用：每次启动多注册一个不可能有卡的 host；
并且 pinctrl 会把 `sd0_clk/cmd/d0~d3/cd` 那组脚按 SD 功能配置掉，若这块
瘦客户机把这些脚复用成了别的用途，就是潜在冲突。所以本轮：

```diff
 &mmc0 {
 	...
-	status = "okay";
+	status = "disabled";
 };
```

**关键：关掉 mmc0 不会让 eMMC 变成 mmcblk0。** mmc 控制器编号不是按 probe
顺序，而是按 aliases（本地核过 v6.12 源码 `drivers/mmc/core/host.c`）：

```c
alias_id = of_alias_get_id(dev->of_node, "mmc");
if (alias_id >= 0) index = alias_id;
```

dts 里 `aliases { mmc1 = &emmc; }` 保留，eMMC 就固定是 `mmc1` → `/dev/mmcblk1`，
`parameter.txt` 的 `root=/dev/mmcblk1p1` 继续有效。CI 已加守卫：`&mmc0` 必须
disabled、`&emmc` 必须 okay+non-removable、`mmc1 = &emmc` 必须存在，任一不满足
直接失败，避免"编号漂移 → 刷完挂不上根"这种要烧一次 eMMC 才能发现的错。

---

## 第十二轮：教程日志里的 4MiB 是什么，偏移能不能"对齐"

### 1. 教程日志那两个 `4.00 MiB` 与本偏移无关
```
mmcblk0boot0: mmc0:0001 Biwin 4.00 MiB
mmcblk0boot1: mmc0:0001 Biwin 4.00 MiB
```
这是 eMMC 的**两个硬件 boot 分区**（Boot Partition 1/2，给 SoC 当备用启动区用）。
教程那片 Biwin 是 4MiB 一片；本机 004GA1 是 **2.00 MiB** 一片
（`mmcblk1boot0/1 2.00 MiB`）。它们是独立的硬件分区，不在 `mmcblk1`（user area）
的地址空间里，rootfs 写读完全不经过它们 —— 所以**不需要"对齐"，也不构成问题**。

### 2. 与偏移真正相关的那个 4MiB 是 `0x2000`
RK 的 parameter 用**扇区**记地址：`0x2000 × 512 = 4 MiB`。这一块是加载器
（loader + parameter）自家占的地盘，所以：

| 区间 | 扇区 | 大小 |
|---|---|---|
| loader / parameter | `0x0000 ~ 0x2000` | 0 ~ 4 MiB |
| boot.img | `0x2000` 起，长 `0x8000` | 4 ~ 20 MiB（容量 16 MiB） |
| rootfs | 教程写 `0xA000` | 从 20 MiB 起，**紧接 boot 结束，无空洞** |

教程的 `mtdparts` 就是 `...,-@0x0000A000(rootfs)`，与 boot 首尾相接。

### 3. 我们为什么会错位：声明被叠了两次 4MiB
前一轮为了躲开"数据不在声明处"的现象，把声明挪到了 `0xC000`(24MiB)：

```
声明 0xA000(20MiB) → 实测数据落 24MiB   （ttl-rz8，且 mount 成功 df 973.4M）
声明 0xC000(24MiB) → 实测数据落 28MiB   （ttl-rz9，从未挂载验证过）
```

规律是死的：**工具写盘位置 = 声明 + 0x2000 扇区(4MiB)**。也就是说
"改声明 → 数据跟着跑"，靠调声明永远追不上，反而把中间的空档越撑越大。

### 4. 本轮：三处数字固定成一条线
```
boot        0x2000 .. 0xA000    4 ~ 20 MiB，16 MiB 容量
rootfs 声明  0xA000 (20 MiB)  →  工具 +4 MiB  →  实际落 24 MiB
内核 blkdevparts @24M         →  p1 起点 = 24 MiB = 数据起点
```

- **对齐是成立的**：p1 起点 24 MiB 正好是数据的起点，也是 4 MiB 整数倍，
  对 eMMC 擦除块/页大小都是对齐的；
- 声明区间 20 ~ 24 MiB 那 4 MiB 是工具叠加出来的空档，文件系统不使用它，
  内核直接从 24 MiB 开始读 —— 视觉上有 4 MiB 空隙，功能上无影响；
- 24 MiB 是**唯一被实机成功挂载过**的偏移（rz8：`losetup -o 25165824` +
  `mount -t ext4` 成功，`df` 报 973.4M 总 / 288.8M 已用），比 28 MiB 可靠。

### 5. 想彻底消掉这 4 MiB 空档，只有一条路
必须让"谁来挂根"这件事不依赖绝对偏移 —— 也就是 initramfs 自动探测后
`switch_root`（本包的 `boot-rescue.img` 就是这个思路，它会试挂 24/28/20/32 MiB
并直接进系统）。代价是内核不再自己挂根，一旦所有候选都挂不上就落到 BusyBox。
所以推荐：**正常启动用纯内核 `boot.img` + 24 MiB 对齐**，`boot-rescue.img`
只当诊断件。

### 6. 本轮必须整段重刷 rootfs
上一轮写入落在 28 MiB，把 24 MiB 那份的日志区碾坏了（`JBD2: no valid journal
superblock found`）。现在内核指向 24 MiB，只有重新写一份到 24 MiB 才是干净的：

| 行 | 地址 | 文件 |
|---|---|---|
| #1 Loader | `0x00000000` | 原厂 loader（不动） |
| #2 Parameter | `0x00000000` | 本包 `parameter.txt` |
| #3 boot | `0x00002000` | 本包 `boot.img`（纯内核） |
| #4 rootfs | `0x0000A000` | 本包 `rootfs.img`（约 1GiB，1~3 分钟） |

---

## 第十三轮：`rootfs_size` 输入项此前是死的，已接回

现象：workflow 里明明有 `rootfs_size`（默认 `2G`），但产物永远是 ~1GiB。

原因：该输入只被导出成环境变量 `ROOTFS_SIZE: ${{ inputs.rootfs_size }}`，
**全文件没有任何步骤读它**；镜像大小实际由步骤 7 自己算：

```sh
IMG_MB=$(( ROOTFS_MB * 130 / 100 ))   # 内容 ×130%
[ "$IMG_MB" -lt 1024 ] && IMG_MB=1024  # 硬压下限 1024
```

所以填 2G / 3G 都不生效，等于写死 1024MiB（E1 自检里那句
`assert size_mb >= 1024` 也是硬编码，反而掩盖了这个问题）。

现在改成：

```
镜像 = max(内容×1.3, 你填的 rootfs_size)，仍保留 1024MiB 硬下限
单位：1G / 1536M / 1024（纯数字按 MiB）/ 留空 = 只用自动值
```

- 输入非法（如 `abc`）直接构建失败并提示正确写法；
- 填得比 1024M 小（如 `512M`）会打印告警并按 1024 处理（内容 289MB，再小装不下）；
- E1 自检改为对比"本步骤算出的 IMG_MB"，不再硬编码 1024，避免输入失效时还"校验通过"；
- 默认值从 `2G` 改成 `1G`，与你之前接受的"镜像 1024MiB"保持一致；需要更大就填 `2G`/`3G`。

---

## 第十四轮：ttl-rz10 的 panic —— 根分区根本没被挂载，是 `initrd=` 惹的

日志关键段（`ttl-rz10.txt`）：

```
Kernel command line: ... initrd=0x62000000,0x00030000 ...
Trying to unpack rootfs image as initramfs...
Initramfs unpacking failed: junk within compressed archive
Freeing initrd memory: 192K
mmcblk1: p1(rootfs)
Run /init as init process
Failed to execute /init (error -2)
Run /sbin/init as init process
Kernel panic - not syncing: Requested init /sbin/init failed (error -2).
```

逐句翻译：

| 日志 | 含义 |
|---|---|
| `initrd=0x62000000,0x00030000` | loader 在 0x62000000 交了一段 **192K** 的"initrd"，但主刷 boot.img 没有 ramdisk，这 192K 是**残留垃圾** |
| `Trying to unpack rootfs image as initramfs` | 内核以为有早期用户态，去解这段 cpio/gz |
| `junk within compressed archive` | 果然是垃圾，解包失败 |
| `Freeing initrd memory: 192K` | 失败后释放 |
| `mmcblk1: p1(rootfs)` | 分区本身建对了（blkdevparts 生效） |
| 没有 `EXT4-fs ... mounted` | **根分区从头到尾没被尝试挂载** |
| `Run /init` → `error -2` → `Run /sbin/init` → panic | 空 ramfs 里没有 /init，也没有 /sbin/init（ENOENT），直接 panic |

**所以这不是 rootfs 数据坏，是内核在挂根之前就 panic 了。** 触发点就是 CMDLINE 里
那条 `initrd=`：有它，内核就走"解 initramfs + 不挂根"的路；没了它，内核才会执行
`prepare_namespace()` 去挂 `/dev/mmcblk1p1`。

### 本轮改动

| 文件 | 改动 |
|---|---|
| `parameter.txt` | CMDLINE **删掉** `initrd=0x62000000,0x00800000`（251 → 222 字节） |
| `parameter-rescue.txt`（新增） | 与主参数唯一差别：保留 `initrd=`，只给 `boot-rescue.img` 用 |
| `dts/rk3188-adesk-std.dts` | 兜底 `bootargs` 同步去掉 `initrd=`（loader 不传 ATAG 时的路径） |
| `build.yml` | CI 改成**禁止**主参数带 `initrd=`（带了直接失败并提示改用救援参数）；新增校验 `parameter-rescue.txt` 必须存在且带 `initrd=`；救援参数一起进产物与 `MANIFEST.sha256` |

### 这次怎么刷

| 行 | 地址 | 文件 |
|---|---|---|
| #2 Parameter | `0x00000000` | `parameter.txt`（已去 initrd） |
| #3 boot | `0x00002000` | `boot.img`（纯内核） |

rootfs 先不用刷：rz10 里内核没挂根就 panic，24MiB 那份到底好不好还没被验证过。
刷完只看一行：`EXT4-fs (mmcblk1p1): mounted filesystem ...` 出现即说明根挂上了。
若它报 `JBD2`/`EXT4-fs ... Could not load journal inode` 之类，再整段刷一次 rootfs。

### 顺带确认的好消息

`ttl-rz10` 里已经**没有** `mmc_host mmc0` 那几行了 —— 说明"无 SD/TF 卡槽 → `&mmc0`
改成 disabled"的 DTS 改动生效了，而且 `mmcblk1` 依然是 `mmcblk1`（aliases 那条
`mmc1 = &emmc` 起作用），`root=/dev/mmcblk1p1` 没漂移。

---

## 第十五轮：ttl-rz11 —— 内核这一层全部通了，卡点搬到了用户态

这一轮的日志是**分水岭**：从 loader 到 `systemd` 一整条链路第一次全部走通。

```
Machine model: aDesk-STD-200H-s RK3188 TV Box
Kernel command line: ... root=/dev/mmcblk1p1 ... blkdevparts=mmcblk1:-@24M(rootfs) ...   ← 无 initrd=
mmcblk1: mmc1:0001 004GA1 3.69 GiB
 mmcblk1: p1(rootfs)                                          ← 分区建对
EXT4-fs (mmcblk1p1): mounted filesystem c1d9a817-... r/w ...  ← ★根分区挂上了
VFS: Mounted root (ext4 filesystem) on device 179:1
devtmpfs: mounted
Freeing unused kernel image (initmem) memory: 1024K
Run /sbin/init as init process                                ← ★内核把系统交给 systemd
systemd[1]: systemd 249.11-0ubuntu3.23 running in system mode
systemd[1]: Detected architecture arm.
systemd[1]: Hostname set to <rk3188>.
                                                              ← 到这里之后静默
```

对照前十四轮，这次一次性补齐了四件事：

1. `initrd=` 去掉了 → 日志里**再没有** `Trying to unpack rootfs image as initramfs` /
   `junk within compressed archive`（全文 `initramfs` 出现 0 次）；
2. `rootfs.img` 被内核真正挂上了，UUID `c1d9a817-...`（新一轮构建），r/w 挂载；
3. 内核自己 `exec /sbin/init`，不再靠我们的救援 `/init`；
4. `systemd` 进 system mode、认出 arm、设好 hostname —— 也就是 Ubuntu Base 22.04
   这套用户态**本身是完好的**。

### 现在卡在哪：`Hostname set to <rk3188>` 之后没有下文

`Hostname set` 之后 systemd 正常会紧接着打：

```
systemd[1]: Created slice system-modprobe.slice.
systemd[1]: Created slice system-getty.slice.
...（几十条 [  OK  ] ...）
```
然后 `serial-getty@ttyS2` 打出 `login:`。这一轮这些**一条都没有**，说明卡点在
systemd 内部（unit 加载 / journald / udev）或者串口输出在中途停了 —— 两者表现一样，
得用更细的日志区分。

### 三种可能，按可能性排

| # | 可能 | 判断方法 |
|---|---|---|
| 1 | 某个 unit 等 90 秒 job 超时（常见：`dev-`/`sys-`/网络类 unit 等设备出现） | 静默后再等 **120 秒**，若出现 `Job ... timed out` 或 `[ TIME ] Timed out`，名字就是元凶 |
| 2 | `systemd-journald` / `systemd-udevd` 没起来，整个后续 unit 全堵住 | 用 `parameter-debug.txt` 抓日志，会看到最后一条停在哪个 unit |
| 3 | 串口输出中途丢了（`/etc/issue` 式的半行、之后其实在继续跑） | 按回车、等一会儿；若打出 `login:` 就是纯粹没显示全 |

### 本轮新增：`parameter-debug.txt`

与 `parameter.txt` **唯一差别**是 CMDLINE 末尾多了：

```
systemd.log_level=debug systemd.log_target=kmsg
```

这样 systemd 会把每一条 unit 的加载/依赖/job 都写进内核日志，也就等于写到串口。
**最后一条日志停在哪，卡的就是那一步** —— 这是最快、最便宜的定位手段（只刷
Parameter 一行，20KB，不用重刷 rootfs）。

用法：`#2 Parameter` 选 `parameter-debug.txt`，`#3 boot` 选 `boot.img`，抓
3~5 分钟日志后改回 `parameter.txt` 正式启动。

---

## 第十五轮补：debug 参数没变化 → 先排除"参数没写进去 / 被 loader 截断"

现象：换上 `parameter-debug.txt` 后日志与 rz11 一模一样。两个可能，都要先排掉：

1. **Parameter 行没真正写进去**。RKDevTool 的「下载镜像」模式下，Parameter 行里的
   文件路径是"上一次选中的"，换文件后必须**重新点选一次**，并且该行要打勾；
   有些版本还会缓存路径。
2. **loader 截断了 CMDLINE 尾部**。RK31 loader 对 CMDLINE 有自己的长度上限，
   把调试项加在**末尾**时可能被截掉，等于没加。

因此本版把 `systemd.log_level=debug` 与 `systemd.log_target=kmsg` **挪到 CMDLINE
的最前面**（紧跟 `earlyprintk`），只要开头能进去，就一定生效：

```
earlyprintk systemd.log_level=debug systemd.log_target=kmsg console=ttyS2,115200 ...
```

**刷完第一件事**：看日志里 `Kernel command line:` 那一行有没有 `systemd.log_level=debug`。
看不到 → 就是参数没写进去，不是 systemd 的问题。

### 同时给出 `parameter-shell.txt`：绕过 systemd 的断点测试

把 `init=/sbin/init` 换成 `init=/bin/sh`（CMDLINE 219 字节）。

- 如果出现 `#` 提示符 → 内核挂根、执行用户态、串口输出**三件事全好**，问题 100% 在
  systemd；在 shell 里依次跑 `mount -t proc proc /proc`、`mount -t sysfs sysfs /sys`、
  `cat /proc/cmdline`、`exec /sbin/init`，看它卡前最后打哪条。
- 如果连 `#` 都没有、照样静默 → 问题不在 systemd，而在更早的地方（串口输出或
  挂根后的执行），方向完全变了，届时把日志发我。

---

## 第十六轮：ttl-rz12 —— `#` 提示符出来了，范围缩到 systemd

`parameter-shell.txt`（`init=/bin/sh`）生效了，CMDLINE 完整传进来（`init=/bin/sh`
那一项清楚可见），并且：

```
EXT4-fs (mmcblk1p1): recovery complete
EXT4-fs (mmcblk1p1): mounted filesystem c1d9a817-... r/w ...
VFS: Mounted root (ext4 filesystem) on device 179:1
devtmpfs: mounted
Run /bin/sh as init process
/bin/sh: 0: can't access tty; job control turned off
#
```

**`#` 出现 = 内核挂根 + 执行用户态 + 串口输出 三件事全部正常**，而且
`recovery complete` 说明 ext4 日志回放正常、文件系统健康。

所以问题 **100% 在 systemd**，不在内核、不在 rootfs 数据、不在分区偏移。
（`can't access tty; job control turned off` 是 PID1 没有控制终端的正常提示，
 不代表出错。）

### 上一轮 `parameter-debug.txt` 为什么"没变化"

rz12 的 CMDLINE 长度约 264 字节（219 + loader 追加的 bootver/firmware_ver），完整
通过了；而旧的 debug 版是 270 + 45 ≈ 315 字节，`systemd.log_level=debug` 加在
**末尾**，被 loader 的长度上限截掉了 —— 等于没加。新版已把它挪到 CMDLINE 最前面。

### 两个并行动作

1. **再刷一次新版 `parameter-debug.txt`**（调试项在开头，不会再被截），会看到
   systemd 逐条 unit 的日志，最后停在哪条就是元凶。
2. **就现在这个 `#` 提示符**，粘贴 `diagnose-in-shell.txt` 里的命令，先拿 8 组事实
   （`/sbin/init` 指向、machine-id、fstab、启用的 unit、/dev/console 等）。

### 如果确认是"日志被 journald 吃了"而不是真卡

给 `patch-rootfs-serial-log.sh`：在 rootfs 里写两个配置，让 systemd 的日志
**永远**同时打到 console（串口），下次重建 rootfs 后持久生效，不再依赖 CMDLINE。

---

## 第十七轮：ttl-rz13 —— debug 参数根本没被写进机器

把机器实际收到的 CMDLINE 与两份文件逐字对比：

```
机器实际收到（rz13 第 39 行）:
earlyprintk console=ttyS2,115200 ... blkdevparts=... mtdparts=... dwc_driver=2

parameter.txt（交付件）:
earlyprintk console=ttyS2,115200 ... blkdevparts=... mtdparts=... dwc_driver=2      ← 完全一致

parameter-debug.txt（v3 交付件）:
earlyprintk ignore_loglevel systemd.log_level=debug systemd.log_target=kmsg console=...   ← 不在机器里
```

证据链：机器的 CMDLINE 里**还有 `dwc_driver=2`**（v3 特意删掉了它），
**没有 `systemd.log_level=debug`**。所以这次写进 flash 的仍然是 `parameter.txt`，
不是 `parameter-debug.txt` —— 刷机工具那一行没真正换成新文件。

对比 `ttl-rz12` 是反证：那一次机器 CMDLINE 里明确出现了 `init=/bin/sh`，
说明"只刷 Parameter 行"这个操作本身是可行的，问题只在"选没选中对的文件"。

### 判定方法（刷完第一眼就要看）

TTL 日志里 `Kernel command line:` 那一行：

- 有 `systemd.log_level=debug` → 参数进去了，接着看最后一条日志停在哪个 unit；
- 没有 → 参数没进去，跟 systemd 无关，重刷 Parameter 行（确认路径显示
  `parameter-debug.txt`，并确认该行打勾）。

### 兜底路线（绕开刷机工具选文件的问题）

上一轮 `parameter-shell.txt` 是**确认能写进去**的（rz12 的 CMDLINE 有 `init=/bin/sh`）。
所以：

1. 刷 `parameter-shell.txt` + `boot.img`，启动到 `#`；
2. 整段粘贴 `shell-once.txt`：先采集 6 组事实（init 指向 / machine-id / fstab /
   已启用 unit / 设备节点 / 空间），再把 debug 配置直接写进 rootfs，最后 `exec /sbin/init`。

这样 debug 就**不经过 loader 的 CMDLINE**，刷机工具选错文件这个变量被彻底消掉。

---

## 第十八轮：CI 报 `unexpected end of file` —— 是 heredoc 缩进，不是启动问题

**现象**（第 45525873989 次 run，step 8 第 925 行之后）：

```
/home/runner/work/_temp/xxxx.sh: line 678: warning: here-document at line 469
              delimited by end-of-file (wanted `PY')
/home/runner/work/_temp/xxxx.sh: line 679: syntax error: unexpected end of file
Error: Process completed with exit code 2.
```

**关键判读**：行号 469 / 678 / 679 是**该步骤生成出来的临时 .sh 的行号**，不是 `build.yml` 的行号；而 `wanted \`PY'` 说明有一个 `<< 'PY'` 开着的 heredoc 一直到脚本末尾都没闭合。

**根因**：`7. 打包刷机镜像` 里「仓库没提供 `parameter-rescue.txt` 时自动派生」的 `else` 分支，两个 `python3 ... << 'PY'` 的正文**和终止符 `PY` 都被多缩进了 2 格**。bash 的 heredoc 终止符必须**顶格（列 0）**，带任何前导空格都不算终止符 → 于是它一路吃到脚本 EOF，报 `unexpected end of file`。

注意：这一步的报错与「是否真的执行了 else 分支」无关——bash 是**解析**阶段就要配对 heredoc，所以即使仓库里有 `parameter-rescue.txt`（走 if 分支），也照样报错。

**修复**（最小改动，只动缩进，不动任何逻辑）：把 `build.yml` 里这两段（原第 922~953 行）整体左移 2 格，使 `python3`、Python 正文、终止符 `PY` 全部与 `else` / `fi` 对齐在同一列。

**验证方式**（本地就能做，不用等 CI）：

```bash
python3 - <<'PY'
import yaml, subprocess
wf = yaml.safe_load(open('build.yml'))
for jn, job in wf['jobs'].items():
    for i, st in enumerate(job.get('steps', [])):
        if not st.get('run'): continue
        p = f'/tmp/s{i}.sh'; open(p,'w').write(st['run'])
        r = subprocess.run(['bash','-n',p], capture_output=True, text=True)
        print(i, st.get('name'), 'OK' if r.returncode==0 else 'FAIL\n'+r.stderr)
PY
```

结果：6 个 run 步骤全部 `OK`（其中 `7. 打包刷机镜像` 678 行，即报错的那一段）。
并且把 `else` 分支单独拎出来实跑（临时清空 `parameter-rescue.txt`），派生结果校验通过、CMDLINE 251 字节、含 `initrd=0x62000000,0x00800000`，与仓库自带的 `parameter-rescue.txt` 逐字一致。

**结论**：这次 CI 失败与启动卡死无关，修完之后 boot.img / boot-rescue.img / rootfs.img 的产物与之前完全相同（日志里已经确认两个 boot 头都对：`boot.img` ramdisk_size=0，`boot-rescue.img` ramdisk_size=869272）。

---

## 第十九轮：`login:` 出来了 —— 十几轮"卡住"的根因是 `systemd-resolved`

### 实机证据（ttl-11，`parameter-shell.txt` + `shell-hb.txt`）

```
[  1976 行] rk3188 login:                          ← getty 终于被 spawn
[  2056 行] rk3188 login: root                     ← 你输入的用户名
[  2284 行] root@rk3188:~# [HB] 108.07 92.50       ← 真系统的 root shell
```

同时心跳证明机器全程活着（18 / 48 / 78 / 108 秒四次 `[HB]`），不是内核死锁。
`systemd` 也确认认到了掩码：

```
wpa_supplicant.service: Cannot add dependency job, ignoring: Unit wpa_supplicant.service is masked.
NetworkManager.service: Cannot add dependency job, ignoring: Unit NetworkManager.service is masked.
networking.service:     Cannot add dependency job, ignoring: Unit networking.service is masked.
```

### 真正的原因链

```
multi-user.target
  └─ getty.target
      └─ serial-getty@ttyS2.service        ← login: 在这一层
          └─ systemd-user-sessions.service
              └─ network.target
                  └─ systemd-resolved.service   ← 起来了，但永远不 ready
```

`systemd-resolved` 的最后三条日志是 `Changed dead -> start`、`User lookup succeeded: uid=102 gid=103`、
`Watching D-Bus name 'org.freedesktop.resolve1'.`，之后再无 `Job ... finished`——
**它永远不 acquire 自己的 D-Bus 名字**，于是 `network.target` 永远完不成，
`systemd-user-sessions` 起不来，串口 getty 不 spawn，`login:` 永远不出现。

这解释了之前所有"卡住"：不是内核、不是分区、不是 CMDLINE，而是**一个用户态 unit 的 ready 通知没等到**。
之前的日志看不到这一段，是因为默认 `LogTarget=journal`，journald 一起来串口就静默了（"假静默"）。

### 两处永久修复（已写进 `lib/rootfs_inner.sh`）

**修改点 A：补 `kmod`**

```
PKGS="systemd systemd-sysv dbus udev kmod \ ...
```

缺 kmod 时 `/bin/kmod`、`/sbin/modprobe` 都不存在，导致 `kmod-static-nodes.service` 失败、
`modprobe@configfs/drm/fuse/efi_pstore` 全部 `Executable /sbin/modprobe missing, skipping`、
文末 `depmod -a` 也无法执行（模块依赖表建不出来，网口驱动以后会受影响）。

**修改点 B：串口优先，默认屏蔽网络栈**

```
SERIAL_ONLY="${SERIAL_ONLY:-yes}"
if [ "${SERIAL_ONLY}" = "yes" ]; then
  systemctl mask systemd-resolved.service NetworkManager.service networking.service wpa_supplicant.service
fi
```

刷机即得 `login:`。要网络时把 `SERIAL_ONLY` 设成 `no` 重新构建，或在跑起来的系统里删掉那四个 mask 符号链接。
撤销命令写在脚本注释里。

### 备注

- `mount -o remount,rw /` 报 `can't find LABEL=rootfs` 是无害的：fstab 用 `LABEL=rootfs`，那一刻 blkid 还没缓存。
  根分区本来就是 rw，可直接忽略。
- 现存 eMMC 上已经有那四个 mask（上一轮写进去的），所以**现在直接刷 `parameter.txt`（不带 shell）也应该直接出 `login:`**，
  可以用来验证"不依赖手工步骤"。

---

## 第二十轮：纯净启动静默卡死的真因 —— PID1 卡在 `getrandom` 等熵

### 先确认 rootfs 侧已经彻底干净（ttl-15 实测）

```
root@rk3188:~# systemctl is-system-running
running                                  ← 不是 degraded
root@rk3188:~# systemctl --failed
0 loaded units listed.                   ← 零失败单元
root@rk3188:~# journalctl -b -p warning | tail -20
（只有内核级无害告警：no vop / emac -19 / cpufreq-dt deferred / gpio base deprecated）
root@rk3188:~# ls -l /bin/kmod /sbin/modprobe
-rwxr-xr-x 108100 /bin/kmod
lrwxrwxrwx /sbin/modprobe -> /bin/kmod
root@rk3188:~# systemctl is-enabled serial-getty@ttyS2.service
enabled
```

结论：`kmod`、四个 mask、串口 getty 全部到位，systemd 侧没有任何待办。

### 但纯净 `parameter.txt` 启动仍然停在

```
systemd[1]: Hostname set to <rk3188>.
```

之后**一行都没有**，一个 unit 都没起，回车无反应。而 `init=/bin/sh` 之后再 `exec /sbin/init` 却能一路到 login。

### 对照三份成功日志，找到唯一的差异 —— 熵

| 日志 | systemd 被启动的 uptime | `random: crng init done` 出现时刻 |
|---|---|---|
| ttl-11 | ~25 s | **25.203189** |
| ttl-14 | ~68 s | **70.676510**（晚 2.4 s） |
| ttl-13 | ~141 s | **141.016596** |
| ttl-12（纯净启动） | **2.69 s** | **从未出现** |

`crng init done` 每次都恰好出现在 systemd 启动那一刻 —— 说明它是由 systemd 自己第一次 `getrandom()` 触发的。纯净启动时内核才跑了 2.7 秒，熵池还没攒够 256 bit，PID1 就卡在 `getrandom` 里等；此时连 manager 都还没建起来，所以**一个 unit 都不会起、串口一片死寂、按回车毫无反应**。这就是十几轮里"纯净启动必卡、shell 路径必通"的物理原因。

### 源码依据（6.12.116，已逐一核对）

```
drivers/char/random.c:976
    void __init add_bootloader_randomness(const void *buf, size_t len)
    {
            mix_pool_bytes(buf, len);
            if (trust_bootloader)
                    credit_init_bits(len * 8);
    }

drivers/char/random.c:   static bool trust_bootloader __initdata = true;   ← 默认可信
drivers/of/fdt.c:early_init_dt_scan_chosen()
    rng_seed = of_get_flat_dt_prop(node, "rng-seed", &l);
    if (rng_seed && l > 0) {
            add_bootloader_randomness(rng_seed, l);
            fdt_nop_property(initial_boot_params, node, "rng-seed");   ← 用完即抹掉
    }
```

也就是说：**DTB 的 `/chosen` 里给 64 字节 `rng-seed`，内核在解析 DT 的那一刻（远早于 init）就把 CRNG 初始化完成**，systemd 的 `getrandom()` 立刻返回，纯净启动不再卡。

### 为什么这台机器只能走这条路

```
fix/configs/rk3188_defconfig
2063  CONFIG_HW_RANDOM=y            ← 只有一个框架开关
2064  CONFIG_HW_RANDOM_TIMERIOMEM   (未开)
2067  CONFIG_HW_RANDOM_OPTEE=m      ← 无关设备
2078  # CONFIG_RANDOM_TRUST_BOOTLOADER is not set   ← 本方案不依赖它
5764  CONFIG_CRYPTO_DEV_ROCKCHIP=y  ← 只提供 crypto 算法，不注册 hwrng
```

Cortex-A9 没有 RDRAND，板子上也没有任何可用 HWRNG，冷启动 2.7 秒内攒不够熵。所以用「启动器给种子」这一条路。

### 本轮改动（只改 `build.yml`，`dts/` 源文件不动）

在步骤 6 的

```
cp "$GITHUB_WORKSPACE/dts/"*.dts "arch/${ARCH}/boot/dts/rockchip/"
```

之后，新增一段 python（heredoc 终止符 `PY` 顶格）给**拷进内核树的那份 dts** 注入 64 字节随机 `rng-seed`：

```
chosen {
        rng-seed = [3a 4a 1b 3c ... 64 字节 ...];
        ...
```

- 仓库里的 `dts/rk3188-adesk-std.dts` 保持干净可读，不写死种子；
- 每次构建种子不同；
- 已实测：注入成功、二次运行幂等（`already has rng-seed`）、`bash -n` 全通过、YAML 解析通过。

唯一残留弱点：**同一份固件每次启动用的是同一个种子**（因为种子烧进了 DTB）。对这类串口调试用途的机器可以接受；若以后要更严格，可改成在启动时由 bootloader 注入，或用 hwrng。

### 重建后怎么确认修好了

纯净 `parameter.txt` 启动，预期在 2.7 秒左右出现

```
[    2.6xxxxx] random: crng init done
[    2.7xxxxx] systemd[1]: Hostname set to <rk3188>.
[    2.7xxxxx] systemd[1]: Queued start job for default target Multi-User System.
...
rk3188 login:
```

只要 `crng init done` 出现在 `Queued start job` **之前**（并且 uptime 是 2~3 秒而不是 25 秒），就说明种子生效了。

---

## 第二十二轮：网口不起来（`/sys/class/net` 只有 `lo sit0`）

### 现象

进系统后 `ls /sys/class/net/` 只有两项：

```
lo      # 回环
sit0    # IPv6-in-IPv4 隧道占位设备，sit 模块编译进内核就会自动出现，不是网口
```

### 两个独立的原因，别混在一起

**原因一：以太网控制器 probe 失败，属性名写错了一个词**

6.12 的 `drivers/net/ethernet/arc/emac_main.c:869`（`arc_emac_probe()` 第一件事）：

```c
phy_node = of_parse_phandle(dev->of_node, "phy", 0);
if (!phy_node) {
        dev_err(dev, "failed to retrieve phy description from device tree");
        return -ENODEV;
}
```

驱动读的属性名是 **`phy`**，不是 `phy-handle`。我们 DTS 里原来抄的是 `phy-handle`（那是 stmmac 等驱动的写法），驱动找不到 → 直接 `return -ENODEV`，返回码正好是 **-19**（`ENODEV` 的数值），所以实机日志是：

```
rockchip_emac 10204000.ethernet: failed to retrieve phy description from device tree
rockchip_emac 10204000.ethernet: failed to probe arc emac (-19)
```

网卡从来没注册上，`eth0` 自然不存在。

同时出现的 `no regulator found` 来自 `emac_rockchip.c:162` 的 `devm_regulator_get_optional(dev, "phy")`，是**可选**电源，没有就打印一行然后继续，无害。

修复：`dts/rk3188-adesk-std.dts` 的 `&emac` 节点里

```diff
-	phy-handle = <&phy0>;
+	phy = <&phy0>;
```

`phy-mode` 不用加：基节点 `arch/arm/boot/dts/rockchip/rk3xxx.dtsi:203` 已经写了 `phy-mode = "rmii"`，而 `emac_rockchip.c:121` 明确只接受 RMII（`if (interface != PHY_INTERFACE_MODE_RMII) → ENOTSUPP`），继承下来正好。`clocks = <&cru HCLK_EMAC>, <&cru SCLK_MAC>`、`rockchip,grf = <&grf>` 也都在基节点里，不用重复。

**原因二：这台机器没有 WiFi 硬件**

DTS 里没有任何 SDIO/WiFi 节点，`&mmc0` 是 SD 卡控制器（本机无卡槽，已 disabled），启动日志里 mmc0 只有一行 `Bus speed ... 400000Hz` 然后无下文（空控制器扫描超时）。所以不会有 `wlan0`，这不是配置问题。

### 改完要重刷什么

**只改了 DTS** → 内核 `zImage` 一字未变，只需重新出 `boot.img`（DTB 在 boot.img 里），**rootfs 不用重刷**，你之前做的 `resize2fs`、装的软件、改的配置都保留。

### 刷完怎么判成功

串口里必须看到新增这三行（顺序大致如下）：

```
rockchip_emac 10204000.ethernet: connected to Generic PHY phy with id 0x...
arc_emac 10204000.ethernet eth0: Link is Up - 100Mbps/Full - flow control ...
```

进系统后：

```
ip -br link          # 应该出现 eth0，状态 UP 或 DOWN
```

- 若出现 `unsupported phy interface mode N` → 说明 `phy-mode` 没继承到（检查是否被覆盖）；
- 若出现 `of_phy_connect() failed` → `phy` 找到了，但 MDIO 总线上那个地址没有 PHY 应答：`phy0: ethernet-phy@0` 的 `reg = <0>` 与实际 PHY 地址不符。用 `ls /sys/bus/mdio_bus/devices/` 看实际扫到的地址（形如 `mdio-bus:01`），把 `reg` 改成那个数字（常见 0/1/3/4）。

### 网卡起来之后，还要让它拿到 IP

`lib/rootfs_inner.sh` 在 `SERIAL_ONLY=yes`（默认）时 mask 了四个网络相关 unit（`systemd-resolved` / `NetworkManager` / `networking` / `wpa_supplicant`），这是上一轮为了让 `serial-getty@ttyS2` 不被 `network.target` 卡住、能正常出 `login:` 而做的取舍。所以 `eth0` 有了也不会自动拿 IP。

临时手动（不改镜像、重启失效）：

```sh
ip link set eth0 up
dhclient -v eth0
ip -br addr
ping -c 2 223.5.5.5
```

要开机自动获取，二选一：

1. 构建时 `SERIAL_ONLY=no`，四个 unit 全部恢复 → 但 `systemd-resolved` 那个"永不 acquire D-Bus 名字"的老问题会回来，可能又卡在 `login:` 之前（根因至今未查明，只做了 mask 绕过）。不推荐。
2. 更稳的做法：只解 mask `NetworkManager`（不碰 `systemd-resolved`），并让它自己写 `/etc/resolv.conf`：

```sh
systemctl unmask NetworkManager
systemctl enable --now NetworkManager
nmcli device status
```

若这样起 `login:` 又变慢/卡住，就再 `systemctl mask NetworkManager` 回退，改用上面的手动 `dhclient`。

### 附：与朋友那版 `rk3188-adesk.dts` 的交叉核对

朋友那份 DTS（271 行）的 `&emac` 段是：

```dts
&emac {
        phy-handle = <&phy0>;      /* ← 同一个错 */
        phy-mode = "rmii";
        phy-supply = <&vcc_io>;
        pinctrl-0 = <&emac_xfer>, <&emac_mdio>;
        status = "okay";
        mdio { phy0: ethernet-phy@0 { reg = <0>; }; };
};
```

**同样写的是 `phy-handle`**，所以这份 DTS 拿到主线 6.x 上编译，网口一定报同一个 `-ENODEV(-19)`——两边独立写、错在同一个地方，恰好说明这是"通用写法习惯"与"arc_emac 用老式 `phy` 属性"之间的坑，不是我们的个例。

我核了四个版本的驱动源码，属性名从未变过：

| 内核版本 | 文件 | 行号 | 读的属性 |
|---|---|---|---|
| v6.6 | `arc/emac_main.c` | 864 | `of_parse_phandle(np, "phy", 0)` |
| v6.12（我们在用） | 同上 | 869 | 同上 |
| v6.14（教程作者那套） | 同上 | 869 | 同上 |
| v6.15 / master | 同上 | 869 | 同上 |

采纳了他两行（值与我们原继承值一致，属于"写了不改行为"的保险）：

- `phy-mode = "rmii";`（原本靠 `rk3xxx.dtsi:203` 继承）
- `phy-supply = <&vcc_io>;`（消掉 `no regulator found` 那行噪音）

不采纳的（避免无谓改动）：

| 他那版写法 | 我们的选择 | 原因 |
|---|---|---|
| `aliases { mmc0 = &emmc; }` → eMMC 是 `mmcblk0` | 保持 `mmc1 = &emmc` | 实机已验证 `mmcblk1`，改过去 `root=/dev/mmcblk1p1`、`blkdevparts=mmcblk1` 全要重写，风险大于收益 |
| `chosen { bootargs = "...loglevel=8" }` | 保持完整 CMDLINE 版 | 我们靠它带 `root=`、`blkdevparts=`，不能被精简（`maxcpus=1` 已于第七十六轮删除） |
| `vqmmc-supply = <&vcc_io>;`（eMMC） | 未加 | 可选，加了也无害；不想在网口这轮掺入存储侧的改动 |
| `&usb_otg { dr_mode = "host"; vbus-supply = <&vcc_otg>; }` | 未加 | 日志里本就 `dwc2 ... dr_mode forced to host`；`vcc_otg` 那个 GPIO 他自己也注释掉了，属装饰性配置 |

**一个两边都给不出的信息**：PHY 的 MDIO 地址。他填的也是 `reg = <0>`，说明同样是假设值、没实测。所以如果新 boot 报 `of_phy_connect() failed`，那不是写法问题，是地址问题——只能进系统后 `ls /sys/bus/mdio_bus/devices/` 看真实扫到的地址（形如 `mdio-bus:04`），再把 `reg` 改过去。

---

## 第二十二轮·续：PHY 地址枚举（ttl-16 之后）

ttl-16 证明上一轮改动**生效了**：DTB 里已经有 `phy`、`phy-mode`、`phy-supply`（脚本 NET4 的目录列表可见），驱动也走过了 `failed to retrieve phy description`，卡在了下一步：

```
mdio_bus Synopsys MII Bus: MDIO device at address 0 is missing.
rockchip_emac 10204000.ethernet: of_phy_connect() failed
rockchip_emac 10204000.ethernet: failed to probe arc emac (-19)
```

含义：`phy` 属性找到了、指向 `phy0`，但**地址 0 上没有任何 MDIO 芯片应答**，`get_phy_device()` 返回 NULL，于是这一跳不过去。

为什么不能"让内核自己扫全部地址"：`drivers/net/mdio/of_mdio.c:214`，`__of_mdiobus_register()` 里第一件事是

```c
mdio->phy_mask = ~0;   /* Mask out all PHYs from auto probing */
```

即关掉 32 地址自动扫描，只读 DTS 里声明的那几个。我们只声明了 `@0`，就只读 0 号。读到全 1 → 打印 `MDIO device at address 0 is missing.`。顺带说明：这也是为什么 `NET5`（`ls /sys/bus/mdio_bus/devices/`）是空的——probe 失败后 `arc_mdio_remove()` 把整条总线都注销了，运行时没法再扫。

### 诊断办法：声明 0~7 八个候选地址，看哪一行 missing 缺席

文件：`dts/rk3188-adesk-std-physcan.dts`（与主线 dts 唯一差别是 `mdio` 下多了 `phy1..phy7`）。

判读：

| dmesg 现象 | 结论 | 下一步 |
|---|---|---|
| 7 行 missing，缺 1 行（如缺 `address 4`） | PHY 在 4 号 | 主线 dts 把 `phy0: ethernet-phy@N { reg = <N>; }` 改成真地址，其余删掉 |
| 8 行 missing 全出现 | MDIO 根本读不到 | 查 PHY 供电/复位 GPIO、MDIO 引脚 mux、板上有无该 PHY |

用法：把 `dts/rk3188-adesk-std-physcan.dts` 临时顶替仓库里的 `dts/rk3188-adesk-std.dts`（或把 dispatch 的 `board` 输入填成 `rk3188-adesk-std-physcan`），`distros` 只填 `ubuntu` 省时间；刷 `boot.img` 后看串口开头 1.5s 附近那几行。

---

## 第二十三轮：网口改用 GPIO 软件模拟 MDIO（`mdio-gpio`）

### 这一轮的依据不是猜，是两条硬证据

**证据一：原厂固件里的字符串。** 从原机 `2-kernel.img`（KRNL 头，8MB）里按 ASCII 串扫描，落在 6.5MB 附近的原生网口驱动日志全部指向"软件 bit-bang"：

| 偏移 | 字符串 | 说明 |
|---|---|---|
| 5 602 684 | `mdio_bb_write` | bb = bit-bang，原厂就是软件时序 |
| 5 602 700 | `mdio_bb_read` | 同上 |
| 6 370 543 | `<3>kobe mdio %s ---request mdio pin fail!` | 把 MDIO 当 **GPIO** 申请 |
| 6 370 632 | `<3>kobe mdio %s ---request mdc pin fail!` | 把 MDC 当 **GPIO** 申请 |
| 6 524 548 | `output mdio ctl pin ok , enable rtl8201f ethernet function !` | 另有一只"mdio ctl"控制脚 |
| 6 525 204 | `%s: set phy addr: reg4004=0x%x, reg4005=0x%x, reg4006=0x%x` | 用 GRF 寄存器配合 |
| 6 574 741 | `PHY ADDR : %x:%x:%x:%x:%x:%x` | 地址从 IDB（闪存）里读 |

一句话：**这块板的 PHY 管理接口在原厂就是 GPIO 模拟的，不是 SoC 的 MAC_MDC/MAC_MDIO 硬件口。**

**证据二：实机两轮实测。** ttl-16 / ttl-17 里，SoC 硬件 MDIO 对 RTL8201FN 的 0~7 号地址全部 `missing`，每次约 33ms 超时，读到的是上拉出来的 `0xffff`。而 RTL8201FN 数据手册明确：

- PHY 地址只可能取 `000b~111b`（RTL8201FN，8 个），我们已经全扫过了；
- `MDC` 最高 2.5MHz；
- 掉电模式（PWD）下"除 MDC/MDIO 管理接口外全部关闭" —— 也就是说地址扫不到与 PHY 是否 link 无关。

RJ45 指示灯亮＝PHY 有电、链路正常 → 问题只在管理口这条通路，不在 PHY 本身。

### 引脚对应关系（不是猜的）

RK3188 TRM V1.3 第 1.3.2 节引脚表原文：

```
GPIO3_D[0] G23 GPIO3_D[0] sdmmc1_pwr_en / mii_md  I/O 2 Down
```

`mii_md` = MDIO，落在 **GPIO3_D0**；那么 MDC 就是 **GPIO3_D1**（`mii_mdc`）。

注意：mainline `rk3188.dtsi` 的 `emac_mdio` 组写成 `<3 RK_PD0 2>, <3 RK_PD1 2>`，两只脚都复用成功能 2，**那个书写顺序不能拿来判断谁是 MDC**。

### 改了什么

1. `dts/rk3188-adesk-std.dts`
   - 新增 root 级节点 `mdio_gpio: mdio-gpio { compatible = "virtual,mdio-gpio"; ... }`
     - `gpios = <&gpio3 RK_PD1 ...>, <&gpio3 RK_PD0 ...>`（第 1 个 MDC，第 2 个 MDIO）
     - 下挂 `phy0..phy7` 八个地址（RTL8201FN 的合法范围）
   - `&emac`：`pinctrl-0` 去掉 `&emac_mdio`（这两只脚改由 GPIO 组占用）；删掉内部 `mdio` 子节点；`phy` 指向新总线上的 `phy0`
   - `&pinctrl` 新增 `emac_mdio_gpio` 组：`D1` → GPIO、`pull_none`（输出）；`D0` → GPIO、`pull_up`（双向）
   - `aliases` 增加 `mdio-gpio0 = &mdio_gpio;`（驱动靠它取 bus id）
2. `build.yml` 关键符号校验追加 `CONFIG_ARC_EMAC_CORE` / `CONFIG_MDIO_BITBANG` / `CONFIG_MDIO_GPIO`
3. `configs/rk3188_defconfig`：**无需改动**，`CONFIG_MDIO_BITBANG=y`（1624 行）、`CONFIG_MDIO_GPIO=y`（1626 行）、`CONFIG_EMAC_ROCKCHIP=y`（1524 行）本来就都在

### 为什么不需要额外解决"驱动加载顺序"

emac 的 `of_phy_connect()` 找不到 PHY 时返回 `-ENODEV`，**不会 defer 重试**，所以谁先 probe 很关键。这里的顺序是安全的：

- `drivers/net/Makefile`：第 28 行 `obj-y += mdio/`，第 55 行 `obj-$(CONFIG_ETHERNET) += ethernet/` → mdio-gpio 驱动先注册、先把总线和 PHY 挂好；
- 以太网驱动后注册、后 probe，此时 `of_phy_find_device()` 能按 fwnode 找到 `phy0`（跨总线查找，不要求同一总线）。

### 刷完怎么判读

串口 1~2 秒附近的 `mdio_bus gpio-0: ...` 行：

| 现象 | 结论 |
|---|---|
| 出现 7 行 `MDIO device at address N is missing.` | bit-bang 通路通了，缺的那号就是 PHY 真地址 → 主线只留那一个 `ethernet-phy@N` |
| 出现 `arc_emac ... eth0: Link is Up - 100Mbps/Full` | 直接成功，`ip -br link` 能看到 eth0 |
| 8 行全 missing | 引脚不是 D0/D1（或本板 MDIO 上还串了 `mdio ctl` 那只控制脚），需要换方案 |
| `mdio-gpio` 节点没被驱动接管（日志里没有 `mdio_bus gpio-...`） | 内核没编 `CONFIG_MDIO_GPIO`（CI 校验会先拦下来） |

### 若 8 个地址仍全 missing 的两条后续路

1. 把 `gpios` 里两只脚互换再验证一次（虽然 TRM 写明 `D0 = mii_md`，但板级走线可能加反相/缓冲）；
2. 原厂还有一只 `mdio ctl` 控制脚（字符串 `output mdio ctl pin ok , enable rtl8201f ethernet function`）。它若控制的是 MDIO 通路上的模拟开关，那必须先拉高才能通信 —— 这只脚具体是哪个 GPIO，只能从原厂 kernel 的板级数据或 PCB 上找；必要时我按你提供的板子照片/原理图继续定位。

---

## 第二十四轮：ttl-18 的失败不在"bit-bang"，而在 pinctrl 分组位置写错

### 先看 ttl-18 抓到了什么

```
[    1.465405] rockchip-pinctrl pinctrl: unable to find group for node emac-mdio-gpio
[    1.475733] rockchip_emac 10204000.ethernet: ARC EMAC detected with id: 0x7fd02
[    1.499215] rockchip_emac 10204000.ethernet: of_phy_connect() failed
[    1.506849] rockchip_emac 10204000.ethernet: failed to probe arc emac (-19)
```

两个要点：

1. **`MDIO device at address 0..7 is missing.` 一行都没有** → mdio-gpio 这个驱动根本没 probe 起来，八地址扫描压根没跑过。所以这一轮的失败不能说明"bit-bang 也不行"，它只是没被启动。
2. 那条 `unable to find group for node emac-mdio-gpio` 就是它没起来的直接原因。

### 根因（源码级）

`drivers/pinctrl/pinctrl-rockchip.c`：

- `rockchip_pinctrl_parse_functions()`（3267 行）把 **pinctrl 顶层每个子节点当成"一个引脚功能函数"**：
  ```c
  func->name = np->name;
  func->ngroups = of_get_child_count(np);   /* 该节点的子节点数量 = 组数量 */
  if (func->ngroups <= 0)
          return 0;                          /* 没有子节点 → 整个函数被跳过 */
  ```
  也就是说，**真正的 group 必须是函数节点的子节点**，像 dtsi 里那样：
  ```
  &pinctrl {
          emac {                       ← 函数节点
                  emac_xfer: emac-xfer { rockchip,pins = ...; };   ← 组
                  emac_mdio: emac-mdio { rockchip,pins = ...; };   ← 组
          };
  };
  ```
- `rockchip_dt_node_to_map()`（358 行）在应用 pinctrl 状态时按 **节点名** 查组：
  ```c
  grp = pinctrl_name_to_group(info, np->name);
  if (!grp) {
          dev_err(dev, "unable to find group for node %pOFn\n", np);
          return -EINVAL;
  }
  ```
  上一版我把 `emac-mdio-gpio` 直接写成了 `&pinctrl` 的子节点，于是它被当成"函数"、`ngroups = 0` 被跳过，组从未注册；mdio-gpio 节点应用 `pinctrl-0` 时查不到 → `-EINVAL` → 设备 probe 失败 → 总线和 PHY 都不存在 → emac 拿着 `phy = <&phy0>` 去找人，自然 `-19`。

### 改法（只动 `&pinctrl` 里的嵌套层级）

```dts
&pinctrl {
	emac {                                   /* ← 复用 dtsi 里已有的 emac 函数节点 */
		emac_mdio_gpio: emac-mdio-gpio {     /* ← 组挂在函数节点下面 */
			rockchip,pins = <3 RK_PD1 RK_FUNC_GPIO &pcfg_pull_none>,
			                <3 RK_PD0 RK_FUNC_GPIO &pcfg_pull_up>;
		};
	};
};
```

同一个 `&pinctrl` 块里 `pmic { ... }`、`hym8563 { ... }`、`ir-receiver { ... }` 本来就是这种写法，本次只是把新组也改成一致。

另外确认：`rockchip_pmx_set()`（2887 行）真正写寄存器用的是 `data[cnt].func`，也就是 pin spec 里那个 `RK_FUNC_GPIO`（0），**与它挂在哪个函数节点下无关**，所以借 `emac` 这个节点不会把引脚误复用成 RMII。

### 这一版刷完应该看到什么

| 串口现象 | 含义 |
|---|---|
| `mdio_bus gpio-0: ...` 或 7 行 `MDIO device at address N is missing.` | bit-bang 通了——缺的那号就是真 PHY 地址 |
| `eth0: Link is Up - 100Mbps/Full` | 一次到位，网口可用 |
| 8 行全 missing | 引脚不对（见下文降级路径） |
| 还是 `unable to find group` | DTS 没换进去（boot.img 没重刷） |

### 为什么之前"硬件 MDIO 读不到"是有合理解释的（补充判断）

ttl-17 那八次读是"**有完成、数据是 0xffff**"，不是 MDIO 超时报错（日志里没有任何 timeout 字样）。电路上 MDC 在走、MDIO 被上拉成 1，只是 PHY 不应答。合理解释是 **MDC 频率超了 RTL8201FN 的 2.5MHz 上限**（arc_emac 的 MDC 分频由 `R_POLLRATE` 决定，`clock_frequency/1e6`，在 24MHz MAC 时钟下容易偏高），PHY 根本解不出时序。这也正好解释厂商为何改用软件 bit-bang —— 软件可以把 MDC 压到几百 kHz。所以 bit-bang 这条路在电气上是站得住的。

### PCB 照片核对（本次上传）

- RJ45 变压器右侧那顆 QFN32 就是 **RTL8201FN**（丝印 `RTL8201FN / M5F01N1 / GM27B`）；
- 它左侧有一颗 **25MHz 晶振**（丝印 `25M`）→ PHY 有自己的参考时钟，RMII 的 REF_CLK 方向 strap（`RXD[3]/CLK_CTL`）需要留意；
- 供电侧有 `4R7` 电感与 3.3V 滤波，无独立 PHY 复位三极管可辨认。

### 若这一版仍是八地址全 missing 的降级路径

1. 交换 `gpios` 两只脚（D0/D1 互换）再刷一次 —— 排除板级反相/缓冲；
2. 追厂商那只 `mdio ctl` 控制脚（字符串 `output mdio ctl pin ok , enable rtl8201f ethernet function`）—— 它很可能是 MDIO 通路的模拟开关或 PHY 复位，不拉高就不通。定位它需要原理图或用万用表在 PHY 的 `MDIO/MDC/PHYRSTB` 三只脚上反向找网络。

---

## 第二十五轮：MDIO 引脚扫频诊断版（`rk3188-adesk-std-mdiosweep.dts`）

### ttl-19 说明什么

```
[1.444794] mdio_bus gpio-0: MDIO device at address 0 is missing.
...
[1.498085] mdio_bus gpio-0: MDIO device at address 7 is missing.
```

- `mdio_bus gpio-0` 出现了 → pinctrl 分组修对了，mdio-gpio 驱动起来了，bit-bang 时序真的在跑；
- 八行全 missing → PHY 在 GPIO3_D1/D0 这两只脚上一个地址都不应答。

结合 RJ45 指示灯亮（PHY 有电、链路正常、有 25MHz 晶振），只剩两种可能：

1. **MDC/MDIO 走的不是 D0/D1**（板级把这两只脚留空或挪作他用，PHY 的管理脚接到了别的 GPIO）；
2. 板上有闸门/复位类控制脚（原厂字符串 `output mdio ctl pin ok , enable rtl8201f ethernet function`）没被拉起来。

注意电学上说得通：硬件 MDIO（ttl-17）和 bit-bang（ttl-19）读到的是同一结果，说明"MDC 在走、MDIO 一直是高"，即这两只脚的网络上没有 PHY 应答。

### 诊断做法：一次启动扫遍 GPIO3 相邻引脚对

`rk3188-adesk-std-mdiosweep.dts`（1551 行）在 GPIO3 组（pin 96~127，即 A0~D7）内：

- 把**所有相邻引脚对**（96/97、97/98 … 126/127）**正反两种极性**各挂一条 `mdio-gpio` 总线，共 **62 条**；
- 每条总线都声明 `phy 0~7` 八个地址（RTL8201FN 全部合法地址）；
- 总线 0（`gpio-0`）固定是 **MDC=GPIO3_D1 / MDIO=GPIO3_D0**，并保留上拉配置 —— 与 ttl-19 完全同条件，用来做对照复现；
- 其它 61 条不加 pinctrl：RK3188 绝大多数未使用焊盘的复位默认功能就是 GPIO，因此不会误改 eMMC/UART 的复用，**零风险**；被别的外设占用的脚会在 gpiod 申请时失败，也只是那一条总线不 probe，无害。

### 判读方法

刷入后串口会多出约 500 行 `MDIO device at address N is missing.`，这是**正常的**。只找例外：

| 现象 | 结论 |
|---|---|
| 某条总线下出现 `mdio_bus gpio-N: ...` 之外的 `PHY ID ... / phy N: ...` 或 `eth0` | 那两只脚就是真 MDC/MDIO，N 号对应 dts 注释里的引脚对 |
| 只有 62×8 行全 missing | 不在 GPIO3 相邻对上，下一轮扩到 GPIO0/1/2 或查闸门/复位脚 |
| 出现 `gpio-N: probe failed / busy` | 该总线两只脚被外设占用，跳过即可 |

拿到 N 号后告诉我，我把正式版收敛成单条总线 + 单个 PHY 地址。

### 怎么编

`workflow_dispatch` 里 **board 填 `rk3188-adesk-std-mdiosweep`**，其余输入不用改；产物刷 `boot.img` 即可（rootfs、parameter 都不用动）。

---

## 第二十六轮：ttl-20 扫频版的结论 + 交付 `mdio-scan` 实机探测工具

### ttl-20 为什么"看着失败、其实是方法被卡住"

日志里 62 条总线只有 7 条真的扫到了（`gpio-0/5/9/21/29/38` 和一个 id 未解析的 `gpio-`），其余全部：

```
mdio-gpio mdio-gpio-2: probe with driver mdio-gpio failed with error -16
```

`-16` = `EBUSY`。原因不是引脚"没有"，而是 **gpiod 申请被 pinctrl 挡下来了**：`gpiod_get` 会走 `pinctrl_gpio_request()`，只要该脚已经被某个 pinctrl 状态复用（uart2、emmc、lcd、rmii…）就直接 `-EBUSY`。也就是说"扫频版不加 pinctrl"这个前提是错的 —— 大多数脚原本就被别的设备占着，压根没机会 bit-bang。

能扫到的那 7 条（含 `gpio-0` = MDC 3_D1 / MDIO 3_D0）依旧 0~7 全 missing。另外 `mdio_bus gpio-` 那 8 行是最后一条总线别名没解析出 id（`gpio--1`），属噪声。

**结论：DTS 扫频这条路走不通**，因为"要扫的脚"和"被占用的脚"高度重叠，而 pinctrl 的所有权绕不开。要绕开，只能直接写寄存器。

### 交付：`/usr/local/bin/mdio-scan`

一个 python3 脚本（已内联进 `lib/rootfs_inner.sh`，随 rootfs 一起装好），**直接 mmap `/dev/mem` 读写 GPIO 与 GRF 寄存器**，完全绕开 pinctrl 与 mdio-gpio 驱动：

- 寄存器依据 RK3188 TRM V1.3 §38.4：`GPIO_SWPORTA_DR` 0x00 / `DDR` 0x04 / `EXT_PORTA` 0x50（整 32 位，非 _L/_H 拆分）；
- GRF iomux：`GRF_GPIOxA_IOMUX` 从 0x60 起，每 bank 0x10，每 8 脚一组 4 字节，每脚 2 bit，0 = GPIO；
- **安全边界**：`sweep` / `ctl` 只操作 `/sys/kernel/debug/pinctrl/*/pinmux-pins` 里标 `GPIO UNCLAIMED` 的脚，eMMC / UART2 / RMII 等在用的脚全部排除，不会改复用、不会把根分区搞挂。

命令：

```
mdio-scan dump                 # 四个 GPIO bank 的 DR/DDR/EXT 快照
mdio-scan pin 120              # 单脚：复用值/方向/电平
mdio-scan safe                 # 列出所有可安全操作的脚
mdio-scan scan 121 120         # 在 D1(MDC)/D0(MDIO) 上扫 0~7 并打印 ID
mdio-scan sweep                # 所有相邻安全脚对、正反极性、各扫 0~7
mdio-scan ctl                  # 逐个把安全脚拉高，再看 D1/D0 是否应答（查闸门/复位脚）
```

`scan` 会打印每个地址的 32 位 ID（`reg2<<16 | reg3`），`0xFFFFFFFF`/`0x00000000` 即无人应答；真实 PHY 会给出非全 0/全 1 的 ID（RTL8201FN 应为 `0x0000xxxx` 形式、OUI 0x000732xx 附近）。

### 这一轮要编什么

- `lib/rootfs_inner.sh` 改动（PKGS 加 python3 + 装工具）→ **需要重建 rootfs.img 并刷 rootfs**；
- boot 侧把 `board` 填回 `rk3188-adesk-std`（扫频版用完就退），boot.img 可沿用当前版本，不必重刷。

### 拿到结果后怎么收敛

| `mdio-scan` 输出 | 下一步 |
|---|---|
| `sweep` 报某对脚有 ID | 那对就是真 MDC/MDIO，改正式 DTS 单总线 + 该地址 |
| `sweep` 无应答、`ctl` 有应答 | 存在闸门/复位脚，正式版需加 `gpio-hog` 或 `reset-gpios` 把它拉起来 |
| 两个都无应答 | MDIO 网络在硬件上真的不通（断线/未布/PHY 管理脚未接），转 `fixed-link` 补丁方案让 MAC 不依赖 PHY 管理 |

---

## 第二十七轮：`sweep` 把盒子扫崩的原因 + RJ45 灯给出的决定性线索

### 一、为什么会 `mmc1: cache flush error -110` 然后重启

`mdio-scan sweep` 默认在全 128 脚里找相邻对，跑到 `MDC=19 MDIO=20`（GPIO0_C3/C4）时把存储写崩了：

```
[125.921670] mmc1: cache flush error -110
```

-110 是 ETIMEDOUT。GPIO0 这一组里混着 **SPI Flash / PMIC（I2C0/I2C4）/ 复位类引脚**，
把这些脚设成输出并翻转，等价于给闪存或电源管理总线灌垃圾；跑到 `MDC=39 MDIO=40`（GPIO1_B7/1_C0）时直接触发复位。
结论：**全 bank 扫频这条路是危险的，不要再跑 `sweep`（默认版）**。

同时提醒：这次写崩过存储，`rootfs` 文件系统可能已经不干净，**下一轮请重建并重刷 rootfs**，别在可能损坏的根分区上继续玩。

### 二、RJ45 灯的时序才是关键证据

用户观察：**开机时绿灯亮 → 内核跑一半绿灯灭 → 到登录提示符都没再亮；橙灯从头到尾没亮过。**

这条观察把问题彻底改写了：

| 阶段 | 绿灯 | 说明 |
|---|---|---|
| loader / 早期 boot | 亮 | PHY 有电、有 25MHz 晶振、和对端协商成功 → **硬件是好的** |
| 内核接管之后 | 灭 | 有人把 PHY 弄停了 |

PHY 的 LED 是它自己驱动的，跟 SoC 的 MAC、MDIO 一点关系都没有。所以"灯在内核启动过程中灭掉"只可能是：

1. **PHY 被复位/掉电**（PHYRSTB 被拉住，或供电被关）；
2. PHY 被置入 power-down。

这两种都只会由一根 **控制脚**造成 —— 正好对上原厂固件里的那句
`output mdio ctl pin ok , enable rtl8201f ethernet function`：
厂商在初始化时把这只脚拉起来"enable rtl8201f"，而我们的主线 DTS 从头到尾没碰过它，
内核把这根脚当成普通 GPIO 输入（默认电平），于是 PHY 一路被摁着。

也就是说：**ttl-16/17/19/20 的"MDIO 读不到 PHY"很可能不是 MDC/MDIO 接错脚，而是 PHY 根本不在工作状态。**
这也解释了为什么硬件 MDIO 与软件 bit-bang 结果一模一样 —— 电气通路正常，只是对面没人应答。

### 三、工具调整（`tools/mdio_scan.py` 已更新，rootfs 内联同步）

- `sweep` / `ctl` **默认只操作 GPIO3**（`--bank=3`），`--all` 才是全 bank（带警告）；
- 新增 `hold <pin>` / `free <pin>`：单脚拉高并保持 / 改回输入，配合"看 RJ45 灯"做人工判定 —— 这是**唯一零风险**的判定方式（灯亮=猜对了）；
- `safe` 也支持 `--bank=3`，先看清哪些脚是 UNCLAIMED 再动手。

### 四、下一轮的安全操作顺序

1. 重建并刷 `rootfs.img`（清理上一轮被写崩的文件系统）；
2. `mdio-scan safe --bank=3` —— 记下 GPIO3 里可安全操作的脚；
3. `mdio-scan ctl --bank=3` —— 逐个把 GPIO3 安全脚拉高，同时扫 D1/D0，若某脚让 PHY 应答，直接命中；
4. 若 `ctl` 无命中，改人工判定：
   - `mdio-scan hold <pin>` → 抬头看 RJ45 绿灯有没有亮（2 秒内能看出来）
   - `mdio-scan free <pin>` → 放开，试下一个
   这一步是在找"PHY 复位/供电脚"，灯亮的那个就是；
5. 找到后正式版 DTS 用 `gpio-hog { gpio-hog; gpios = <&gpioX ...>; output-high; };` 把它在上电时拉高，
   再回到单条 mdio-gpio 总线扫 0~7 定 PHY 地址。

### 五、如果最后证明是供电/复位脚且找不到

兜底仍是 `fixed-link` 补丁（让 `arc_emac` 不依赖 PHY 管理），但那条路要求 PHY 至少是活的，
所以先把"灯亮"这件事解决，优先级高于找 MDC/MDIO。

---

## 第二十八轮：GPIO3_D2(122) = PHY 使能脚（决定性发现）

### 一、ttl-22 暴露的两个脚本 bug（已修，v3）

1. `cmd_safe/cmd_hold/cmd_free/cmd_pin/cmd_dump` 结尾没有 `return` → `main()` 里 `None >= 0` 抛 `TypeError`；
   动作其实已执行，只是结尾崩。
2. "安全脚"判定依赖 `/sys/kernel/debug/pinctrl/*/pinmux-pins` 里出现 `(GPIO UNCLAIMED)`
   —— 核对 6.12 `drivers/pinctrl/core.c::pinctrl_pins_show()`，这一版输出只有
   `pin 96 (gpio3-0) 0:gpio3`，**根本不存在该字符串**；rockchip 驱动也没有 `pin_dbg_show`。
   → 匹配永远 0 条，`safe` 空、`ctl` 空转；旧版更会退化成"全部 128 脚"从而写崩 GPIO0/1（ttl-21 的 -110 与重启）。
   修法：直接读 GRF iomux，`mux==0` 才算安全脚；bank0/bank1 整组拉黑。

### 二、ttl-23 实测结论

- `mdio-scan safe --bank=3` 列出 22 只：96~111、122~127（C 组 RMII 与 D0/D1 被排除）；
- **`hold 122` → RJ45 绿灯亮；`free 122` → 灯灭**；
- `safe` 里 122 的原始状态是 `dir=out level=0` —— **内核/loader 一直把它驱动为低**。

结论：GPIO3_D2 是 PHY 的使能/复位脚，全程被拉低 → RTL8201FN 一直处于断电/复位状态。
ttl-16/17/19/20 四轮"MDIO 读不到 PHY"的根因**不是 MDC/MDIO 接错脚**，而是 PHY 从来没上电。
（同一现象对应原厂固件字符串 `output mdio ctl pin ok , enable rtl8201f ethernet function`。）

### 三、v4 工具新增

- `mdio-scan wake`：把 122 拉高（保持）→ 等 300ms → 扫 121/120 的 0~7，直接给出 PHY 地址；
- `mdio-scan regs <addr>`：读 0~5 号寄存器，打印 ID/OUI/型号/BMSR（链路、自协商、10M/100M）；
  OUI 0x001CC0 会明确提示"与 RTL8201FN 吻合"；
- `sweep` / `ctl` / `safe` 自动跳过处于 hold 状态的脚，避免扫描时把自己的使能脚关掉。

### 四、下一轮（等 PHY 地址回传后）

1. 正式版 DTS 在 `&gpio3` 里加 hog，让 PHY 从开机起就上电：
   ```dts
   &gpio3 {
       phy_en: phy-en {
           gpio-hog;
           gpios = <RK_PD2 GPIO_ACTIVE_HIGH>;
           output-high;
           line-name = "phy-en";
       };
   };
   ```
2. `phy = <&phyN>`（N = 实测地址）；MDC/MDIO 若 bit-bang 能通就保留 `mdio-gpio`，
   也可改回硬件 `&emac_mdio`（之前失败同样是 PHY 未上电导致，需重新验证）。
3. 只需重刷 `boot.img`（DTB 在 boot 分区），rootfs 不必重刷，除非要顺带更新工具。

---

## 第二十九轮：PHY 上电后仍全 F —— 转向时钟与全组合扫频

### 一、ttl-24 实测

```
mdio-scan wake        -> addr 0~7 全部 0xFFFFFFFF（122 已拉高，PHY 上电）
mdio-scan sweep       -> 38 组相邻脚对，全无应答
mdio-scan regs 1      -> reg0~5 全 0xFFFF
```

### 二、两条新怀疑

1. **PHY 没有参考时钟**：RTL8201FN 走 RMII 需要 SoC 从 `rmii_clkout`（GPIO3_C5=117）
   送 50MHz REF_CLK。我们的 emac 探测一直失败，这只脚可能从未被切到功能 2（mux=0），
   PHY 数字部分不跑 → MDIO 不应答（正好表现为全 F）。
   → v5 新增 `wake --clk`（拉高 122 + 把 117 切到 mux=2）与 `mux <脚> <值>` 手改 iomux。
2. **旧 sweep 只扫相邻脚对**：反向的 (120,121) 与非相邻组合（如 96/104）从未测过。
   → v5 的 `sweep` 默认改成**全组合**（24 只候选 = 552 组极性，30~60 秒）；
   `sweep --adj` 保留旧行为。D0/D1 重新纳入候选脚（`safe_pins(with_mdio=True)`）。

### 三、v5 命令

- `mdio-scan wake --clk`：122 拉高 + 117 切 rmii_clkout + 等 300ms + 扫 0~7；
- `mdio-scan mux 117 2`：手改某只脚 iomux（仅 bank2/bank3，bank0/1 拒绝）；
- `mdio-scan sweep`：全组合扫频（默认），`--adj` 为旧的相邻对；
- `free all` 现在会先恢复 iomux 再恢复引脚电平。

### 四、后续分支

- 若 `wake --clk` 命中 → 根因 = REF_CLK 缺失。DTS 侧要保证 emac 的 `pinctrl-0=<&emac_xfer>`
  在 MDIO 扫描前已生效（driver core 的 `pinctrl_bind_pins()` 会在 probe 前应用 default 状态），
  并确认 mac 时钟门控被打开（`emac_rockchip.c` 里 `clk_set_rate(refclk, 50MHz)` + enable）。
- 若全组合仍无命中 → MDC/MDIO 不在 GPIO3，改用 `safe --bank=2` / `sweep --bank=2` 在 bank2 上找。
- 再不行 → 回到厂商 `2-kernel.img` 反汇编，直接从 `mdio_ctrl_drv_module_init` 里读回真实脚号。

---

## 第三十轮：D1/D0 与 bank2/bank3 全组合都无应答 → 转向"PHY 供电脚"

### 一、ttl-25 实测（全部否决）

```
mdio-scan pin 117         -> mux=2（rmii_clkout 早已被 pinctrl 应用）
mdio-scan wake --clk      -> addr 0~7 全 0xFFFFFFFF
mdio-scan sweep           -> 23 只候选 506 组极性，全无应答
mdio-scan safe --bank=2   -> 32 只全 mux=0！bank2 基本是整组空闲
mdio-scan sweep --bank=2  -> 992 组极性，全无应答
```

### 二、由此排除

- 不是"RMII 时钟没送"（117 本来就是 mux=2）；
- 不是"MDC/MDIO 接反或非相邻"（506+992 组极性已覆盖 bank2/bank3 所有组合）；
- 只剩下两种：① **PHY 根本没通电**（122 只是复位/LED，不是供电）；② **MDC/MDIO 在 bank0 或 bank1**（这两组被一刀切拉黑，从没测过）。

### 三、v6 新增 `probe`：找 PHY 供电脚

`probe` 与 `sweep` 的区别很关键：`sweep` 把候选脚当 MDC/MDIO 用；`probe` 把候选脚当**控制脚**用 ——
先按住 122 高电平，再逐只把候选脚拉高、拉低各一次，每次静置 250ms 后扫 D1/D0 的 0~7。
哪只脚一拉（高或低）就有应答，那只就是真正让 PHY 工作的脚。

- `mdio-scan probe` —— bank2+bank3（默认，0 风险）
- `mdio-scan probe --bank=0,1 --force` —— 扩展到 bank0/bank1（仅 mux==0 的脚，仍有小概率碰到电源类脚）

### 四、下一步分支

1. `probe` 命中 → 用命中的脚做 hog（高或低由实测决定），DTS 收尾；
2. `probe` 全灭、且 bank0/1 也没有 → MDC/MDIO 与 PHY 供电都不在这 128 个脚上，
   或 PHY 焊接/供电故障；转为逐行反汇编厂商 `2-kernel.img` 的 `mdio_ctrl_drv_module_init`；
   注意该镜像里的 `mdio_bb_read` 等串更像 kallsyms 符号名（用绝对地址字面量反查 7 种基址全 0 命中），
   需要先按 kallsyms 结构解析出符号地址再反汇编。

---

## 第三十一轮：找到 PHY 使能脚 GPIO0_A0 —— 网口根因收口

### 一、ttl-26 的决定性命中

`mdio-scan probe`（按住 122 高电平，逐脚拉高/拉低并扫 D1/D0）：

```
[2/74] GPIO0_A0(0)=0
  命中！控制脚=GPIO0_A0(0) 拉低 PHY地址=0 id=0x001CC816
```

`0x001CC816` = Realtek RTL8201F/FN 的 PHY ID，且是在 **D1(121)/D0(120)** 上读到的。
→ MDC/MDIO 从一开始就接在 D1/D0，ttl-16~25 全部失败只是因为 **PHY 没被这只脚打开**。

副作用（不是新问题，已停止触碰）：
- `[14/74] GPIO0_A6(6)` → `mmc1: cache flush error -110`（A6 是 eMMC 引脚）
- `[56/74] GPIO1_A6(38)` → 盒子重启（同理）
结论：`probe --bank=0,1` 前 2 步即命中，bank0/bank1 不允许再整组扫。

### 二、TRM 依据

`GPIO0_A[0] AC4 GPIO0_A[0]`（复用功能栏全空，2bit，默认 Down）——纯 GPIO，
不参与 Flash/PMIC/eMMC/UART，可安全固定为输出低。

### 三、DTS 改动（`dts/rk3188-adesk-std.dts`，502 行）

```dts
&gpio0 { phy_en: phy-en { gpio-hog; gpios = <RK_PA0 GPIO_ACTIVE_HIGH>; output-low; line-name = "phy-en"; }; };
&gpio3 { phy_pwr: phy-pwr { gpio-hog; gpios = <RK_PD2 GPIO_ACTIVE_HIGH>; output-high; line-name = "phy-pwr"; }; };
```

- `gpio-hog` 在 `gpiochip_add_data()` 时应用，早于 mdio-gpio / emac probe，时序安全；
- `phy = <&phy0>` 不变（实测地址 0）；
- 122 的 hog 只让绿灯常亮，若确认与 PHY 无关可整段删除。

### 四、验收要点（只刷 boot.img）

期望启动日志：
```
mdio_bus gpio-0: ...                      ← 只应有一行（其余地址 missing 的应该消失）
rockchip_emac 10204000.ethernet: ARC EMAC detected with id: 0x7fd02
... MAC address is now ...
```
登录后 `ip link` 应能看到 `eth0`；插网线后 `ethtool eth0` 的 Link detected: yes。

若日志仍是 `MDIO device at address 0 is missing`，把 8 行 missing 列表发我——
它同时告诉我们真实地址（DTS 里 phy0~phy7 都声明了，哪个不 missing 就是它）。

---

# 第三十二轮：打开内核卡死自检（hung_task + softlockup + WQ watchdog）

## 本轮结论（来自 ttl-31 的 debug 日志）

1. `loglevel=8 systemd.log_level=debug` 生效后，PID1 依次走完：
   - `2.97~2.99` 回环 127.0.0.1 / ::1 添加成功、`lo` 拉起成功
   - `3.7~4.3` 12 个 system-generator 全部 succeeded
   - `4.25` `Looking for unit files in (higher priority first):` 列出 13 个搜索路径
   - `4.33` `Modification times have changed, need to update cache.`
   - `4.4~6.10` 逐条打印 `/lib/systemd/system/*`（约 11ms/条，是串口打印速度）
   - 最后一行 `6.102553 unit_file_build_name_map: normal unit file: /lib/systemd/system/systemd-network-generator.service` 之后彻底静止
   → 卡点在 `manager_preset_all()` → `unit_file_build_name_map()` 全量枚举 unit 文件的过程中。

2. ttl-30（init=/bin/sh）证明了两件事，排除两个嫌疑：
   - 12 个 generator 手动逐个执行全部 `rc=0`，没有超时 → generator 阶段不是元凶
   - `ip link set eth0 up` 后 `Link is Up - 100Mbps/Full - flow control off`，随后 sleep 3/8、operstate、carrier、dmesg 全部正常 → emac/PHY 在运行时完全健康

3. 之所以卡住后“一声不吭”，是内核配置问题：
   - `CONFIG_SOFTLOCKUP_DETECTOR` 未编入
   - `CONFIG_DETECT_HUNG_TASK` 未编入
   两者缺失 → 任务卡住后永远不会打印调用栈 → 表现为永久静默（先前误判为“硬件死透”）。

## 本轮改动（仅一个文件）

`fix/configs/rk3188_defconfig`（6096 → 6098 行，第 5986~5990 与 6023 行）：

```
-CONFIG_SOFTLOCKUP_DETECTOR is not set
+CONFIG_SOFTLOCKUP_DETECTOR=y
-CONFIG_DETECT_HUNG_TASK is not set
+CONFIG_DETECT_HUNG_TASK=y
+CONFIG_DEFAULT_HUNG_TASK_TIMEOUT=120
+# CONFIG_BOOTPARAM_HUNG_TASK_PANIC is not set
-CONFIG_WQ_WATCHDOG is not set
+CONFIG_WQ_WATCHDOG=y
-CONFIG_STACKTRACE is not set
+CONFIG_STACKTRACE=y
```

预期三类自动诊断（看到哪条就发哪条）：

- 卡 22 秒：`BUG: soft lockup - CPU#0 stuck for 22s! [xxx:pid]` + 调用栈（CPU 在自旋）
- 卡 30 秒：`workqueue: ... hogging CPU`（workqueue 里某项跑不完）
- 卡 120 秒：`INFO: task systemd:1 blocked for more than 122 seconds.` + `Call trace:`（PID1 阻塞在某个系统调用里）

## 复现步骤

1. 仓库里替换 `configs/rk3188_defconfig`，推 CI，取新 `boot.img`
2. **Parameter 改回原始 `parameter.txt`**（不要再用带 `systemd.log_level=debug` 的版本，避免串口被刷屏拖慢）
3. 只刷 `boot@0x2000`（`rootfs` 不动）
4. 卡住后**等 3 分钟**，把新出现的调用栈拍照发回

---

# 第三十三轮：因果实验 —— 关掉 emac 的 A/B 版 DTS

## 上一轮（hung_task 内核）的结果

`ttl-32`：内核确实换成了新的（`#1 SMP Fri Nov 27 08:09:17 UTC 2026`），
卡在 `[2.842138] systemd[1]: Hostname set to <rk3188>.` 之后，**等满 5 分钟零输出**：

- 没有 `BUG: soft lockup`（22s 应报）
- 没有 `workqueue: ... hogging CPU`（30s 应报）
- 没有 `INFO: task systemd:1 blocked for more than 122 seconds`（120s 应报）

结论：CPU 很可能卡在**关闭中断的硬自旋**（三种检测器都依赖定时器中断，全部失明），
而不是“某个任务在等 I/O”。软件侧抓栈手段到此为止（串口 BREAK 也因 PL2303HX
驱动问题未确认可用）。

## 本轮思路：不再抓栈，改用二分因果

`ttl-16~21`（emac probe 失败、无 eth0）都能进 login；
`ttl-27/29/31/32`（emac probe 成功、有 eth0）全部卡死。
唯一变量就是「eth0 是否被注册」。所以先把它关掉，看是否恢复：

`dts/rk3188-adesk-std-noemac.dts`（518 行）= 主线 502 行 + 文件末尾追加：

```
&emac {
	status = "disabled";
};
```

其余全部保留：两个 gpio-hog（`phy-en` / `phy-pwr`）、`mdio_gpio` 位炸弹总线、
`phy0~phy7` 候选节点、`emac_xfer`/`emac_mdio_gpio` pinctrl、`&mmc0 disabled`、
`mmc1 = &emmc` 别名。build.yml 的四道守卫（pinctrl 深度、mdio-gpio 节点、
DTB 反查关键字、mmc 别名）都仍然满足。

## 判据

| 结果 | 含义 | 下一步 |
|---|---|---|
| 正常进 `rk3188 login:`，`/sys/class/net` 只有 `lo` | 元凶 = emac 驱动激活（中断/NAPI/PHY attach 之一） | 把 `CONFIG_EMAC_ROCKCHIP` 改 `=m`，开机后 `modprobe` 再拉起网口，把网口初始化推到 systemd 早期之后 |
| 依旧卡在 Hostname 之后 | 与 eth0 无关，是 eMMC/rootfs 层面 | 重新生成 `rootfs.img` 并整盘刷写，排查 eMMC 状态 |

## 操作

1. 仓库 `dts/` 目录新增 `rk3188-adesk-std-noemac.dts`（主线 `rk3188-adesk-std.dts` 不要动）
2. `configs/rk3188_defconfig` 保持第三十二轮的检测器版本（不影响本次判据）
3. Run workflow 时 `board` 输入填 `rk3188-adesk-std-noemac`，其余输入不变
4. 只刷 `boot@0x2000`；Parameter 用原始 `parameter.txt`

---

# 第三十四轮：emac 改模块 + 迟到加载（把网口推到 systemd 早期之后）

## 第三十三轮 A/B 的结论（实测）

刷 `rk3188-adesk-std-noemac.dts`（只把 `&emac` 设 disabled）：

- **正常进 `rk3188 login:`**
- `ls /sys/class/net` → `lo sit0`（没有 eth0）
- `dmesg | grep -i emac` → 无任何输出（驱动根本没 probe）
- 但 RJ45 **绿灯长亮、橙灯偶尔闪 2~3 下**

→ 因果坐实：**「emac 被 probe 成功、eth0 被注册」就是启动硬卡死的唯一触发条件**。
→ 绿灯长亮说明 PHY 自己的自协商已完成（PHY 的 autoneg 不依赖 MAC），即
  `phy_en`(GPIO0_A0 低) + `phy_pwr`(GPIO3_D2 高) 这组 hog 是对的，PHY 上电正常。

## 本轮改动（两个文件）

### 1. `configs/rk3188_defconfig`（第 1523~1524 行）

```
-CONFIG_ARC_EMAC_CORE=y
-CONFIG_EMAC_ROCKCHIP=y
+CONFIG_ARC_EMAC_CORE=m
+CONFIG_EMAC_ROCKCHIP=m
```

产物里会出现 `arc_emac.ko` 与 `emac_rockchip.ko`（内核树
`drivers/net/ethernet/arc/Makefile`：`obj-$(CONFIG_EMAC_ROCKCHIP) += emac_rockchip.o`）。
build.yml 第 438~439 行本来就会 `modules_install` 到 `usb_pure_rootfs` 并 `depmod -a`，
所以不需要改 build.yml；**但 rootfs.img 必须重刷**，否则盘上没有 .ko。

### 2. `lib/rootfs_inner.sh`（第 322~349 行新增）

在 `systemctl enable serial-getty@ttyS2` 之后新增 `/etc/systemd/system/emac-late.service`，
**默认不 enable**（先手工验证，确认不卡再 enable）：

```
[Unit]  Description=Late-load Rockchip EMAC (RTL8201FN) and bring eth0 up
        After=systemd-udevd.service local-fs.target
        ConditionPathExists=!/sys/class/net/eth0
[Service] Type=oneshot, RemainAfterExit=yes
        modprobe emac_rockchip → 等 eth0 出现（最多 10s）→ ip link set eth0 up → dhclient -4 -1 -t 20 eth0
[Install] WantedBy=multi-user.target
```

### 3. DTS 不变

用主线 `rk3188-adesk-std.dts`（`&emac` 仍是 okay，`phy=<&phy0>`，两个 hog 都在），
构建时 `board` 输入保持默认，**不要再用 `-noemac` 那个变体**。

## 实测步骤（刷完开机后，在 login shell 里按顺序做）

```
1) ls /sys/class/net                      # 期望：lo sit0（此时还没有 eth0）
2) modprobe emac_rockchip                 # 手工加载 → 观察是否卡死
3) dmesg | tail -20                       # 期望：ARC EMAC detected / connected to RTL8201F
4) ls /sys/class/net                      # 期望：出现 eth0
5) systemctl start emac-late              # 自动 up + DHCP（也可跳过 2，直接跑这一步）
6) ip -br addr                            # 期望：eth0 拿到 192.168.x.x
7) ping -c1 223.5.5.5
8) systemctl enable emac-late             # 全部正常后，让它随系统自启
```

判据：

| 结果 | 含义 | 下一步 |
|---|---|---|
| 1~8 全绿 | 时机问题，方案成立 | 把 `enable` 写进 rootfs_inner.sh 固化 |
| `modprobe` 这一步就卡死 | 触发与时机无关，是 emac probe 自身 | 在驱动里逐段裁剪（先只 probe 不 request_irq / 不进 NAPI）定位 |
| boot 阶段就卡住（还没到 login） | 模块仍被早期加载（被别名/依赖带起） | 查 `/etc/modules-load.d`、`systemd-modules-load`，删掉自动加载 |

## 第三十四轮补丁：修 build.yml 的符号校验（编译直接失败）

第一次编译就挂在这里：

```
❌ CONFIG_ARC_EMAC_CORE 未启用
Error: Process completed with exit code 1.
```

原因不是配置没生效 —— 是 `build.yml` 的「关键符号校验」写死了 `grep -q "^${sym}=y"`，
改成 `=m` 之后自然匹配不上。这个校验是保护机制（防止产出注定 panic 的包），只是没跟上本轮改动。

改了两处：

1. **符号校验**（原 362~368 行）：拆成两个名单
   - 必须 `=y`：`PARTITION_ADVANCED`、`CMDLINE_PARTITION`、`MMC_DW_ROCKCHIP`、`EXT4_FS`、`DEVTMPFS`、`ATAG_DTB_COMPAT_CMDLINE_FROM_BOOTLOADER`、`MDIO_BITBANG`、`MDIO_GPIO`
   - `=y` 或 `=m` 均可：`ARC_EMAC_CORE`、`EMAC_ROCKCHIP`（`=m` 时额外要求 `CONFIG_MODULES=y`）
2. **新增网口模块入盘校验**（`depmod` 之后）：
   - `find .../lib/modules -name arc_emac.ko*` 与 `emac_rockchip.ko*` 必须存在
   - `modules.dep` 里必须登记 `emac_rockchip`

第二条是给下一轮省时间的：如果 `.ko` 没装进 rootfs，登录后 `modprobe` 会直接
`module not found`，串口上看起来跟「又卡死了」几乎一样，很容易误判。

---

# 第三十五轮：网口固化为开机自动（emac-net.service）

## 第三十四轮实测（ttl-34）结论

```
lsmod | grep emac     → emac_rockchip 12288 0 / arc_emac 16384 1 emac_rockchip
operstate: down → up
ip -br addr           → eth0 UP fe80::48f1:6ff:fe15:3f75/64
dhclient -4 -v eth0   → 连发 7 次 DHCPDISCOVER，0 个 OFFER，无地址
静态 192.168.0.88/24 + 网关 .254 → ping 通，0% 丢包
```

**硬件层通关**：EMAC 寄存器、IRQ、MAC、RTL8201FN(0x1cc816)、MDIO bit-bang、RMII
全部工作；`ip link up` 后能收能发。

**DHCP 没应答**：局域网侧问题（广播能收能发，ARP 通、ICMP 通，说明不是本机收包问题）。

## 本轮改动（只改 `lib/rootfs_inner.sh` 一处，替换旧 emac-late 块）

### 1. `/etc/modprobe.d/emac-late.conf`

```
blacklist emac_rockchip
blacklist arc_emac
```

udev coldplug 不再自动加载 → 彻底避开 PID1 早期卡死窗口（不再依赖「9.42 秒刚好够晚」这个巧合）。
显式 `modprobe emac_rockchip` 不受 blacklist 影响（blacklist 只挡别名自动加载）。

### 2. `/usr/local/sbin/emac-net-up.sh`

```
modprobe emac_rockchip
→ 等 eth0（最多 15s）
→ ip link set eth0 up，等 carrier=1（最多 10s）
→ dhclient -4 -1 -t 15 eth0，最多 3 次
→ 拿不到地址就回落静态 IP（读 /etc/emac-net.conf）
→ DNS 直接写 /etc/resolv.conf（systemd-resolved 在 SERIAL_ONLY 下被 mask）
```

每一步都往 `/dev/kmsg` 打一行 `emac-net: ...`，串口和 `dmesg` 都能看到进度。

### 3. `/etc/emac-net.conf`

```
DHCP_TRY=1
STATIC_IP=192.168.0.88
STATIC_MASK=24
STATIC_GW=192.168.0.254
DNS1=223.5.5.5
DNS2=223.6.6.6
```

改 IP 只改这个文件，不用重编内核；改完 `systemctl restart emac-net` 即可。

### 4. `/etc/systemd/system/emac-net.service`（**已 enable**）

`Type=oneshot`、`RemainAfterExit=yes`、`TimeoutStartSec=180`、
`StandardOutput=journal+console`、`WantedBy=multi-user.target`。

## 刷机后预期串口输出

```
[  12.x] emac-net: modprobe emac_rockchip
[  12.x] rockchip_emac 10204000.ethernet: ARC EMAC detected with id: 0x7fd02
[  12.x] rockchip_emac 10204000.ethernet: connected to RTL8201F Fast Ethernet phy with id 0x1cc816
[  13.x] emac-net: eth0 已出现
[  13.x] emac-net: carrier=1 speed=100M
[  14.x] emac-net: dhclient 第 1 次尝试
[  29.x] emac-net: DHCP 无应答，回落静态 192.168.0.88/24 网关 192.168.0.254
[  29.x] emac-net: 最终: eth0 UP 192.168.0.88/24
```

## 验收命令

```
systemctl status emac-net
ip -br addr
ip route
ping -c4 192.168.0.254
ping -c2 223.5.5.5
ping -c2 www.baidu.com
```

## 如果以后局域网修好了 DHCP

把 `/etc/emac-net.conf` 里 `DHCP_TRY=1` 保持即可，脚本优先走 DHCP，拿到地址就不会回落静态。
若想强制静态：`DHCP_TRY=0`。

---

# 第三十六轮：eth0 已 up 但收包大面积损坏（RX errors 47%）

## 实测数据（ttl-34 第二轮）

```
/sys/class/net/eth0: speed=100  duplex=full  carrier=1     ← 自协商完全正常
ip -br addr: eth0 UP 192.168.0.88/24
ip route:    default via 192.168.0.254 dev eth0
ip neigh:    .254 / .101 / .102 三条邻居都在（ARP 正常）

ip -s link show eth0:
  RX: 49605 bytes  355 packets  166 errors  23 dropped
  TX: 70757 bytes  278 packets    0 errors   0 dropped  0 carrier  0 colls

ping -c20 -i 0.2 192.168.0.254 → 20 发 8 收，60% 丢包，RTT 0.57~1.06ms（通的包很干净）
dmesg: Link is Up - 100Mbps/Full - flow control off
```

## 判读

| 观察 | 结论 |
|---|---|
| speed/duplex/carrier 全对 | 自协商没问题，排除「10M/半双工」类错误配置 |
| TX errors = 0、colls = 0 | 发送侧计数器干净；MAC 不认为自己在冲突或出错 |
| RX errors = 166 / 355 好包（约 32% 帧损坏） | **接收方向（PHY→MAC）在丢/坏帧** |
| 通了的包 RTT 0.57~1.06ms、抖动 0.15ms | 链路本身能跑，不是完全错位，是**边缘性**损坏 |
| ARP 三条邻居都在、默认路由在 | L3 配置正确，跟路由/掩码/DHCP 无关 |

典型成因排序：

1. **RMII 参考时钟**：RK3188 侧 `macref` 由 `emac_rockchip.c` 里 `clk_set_rate(refclk, 50MHz)`
   设定并输出到 PC5(mac_clk)；板上 PHY 旁有 25MHz 晶振。若两颗时钟同时参与采样
   （或 SoC 侧 50MHz 由 PLL 分频得到、存在周期性抖动），表现就是 RX 帧随机损坏，
   而 TX 侧因 PHY 会重新定时而计数器干净。
2. **网线/交换机端口/变压器**接触不良 —— 但双向同缆，RX-only 不对称说明概率较低，
   仍值得先花 2 分钟换线换口排除。
3. PHY 工作在异常模式（如 RMII 与 MII 混淆），但那样通常整链不通，不符合 68% 成功率。

## 本轮工具改动：`mdio-scan` 增加 PHY 寄存器写

原版只能读 0~5 号寄存器，没法做「强制 10M / 100M」对比实验。新增：

```
mdio-scan rd  0 0x10            # 读 PHY 专用状态寄存器（速度/双工/链路）
mdio-scan set 0 0x00 0x2100     # 强制 100M 全双工、关自协商
mdio-scan set 0 0x00 0x0100     # 强制 10M  全双工、关自协商
mdio-scan set 0 0x00 0x3300     # 重启自协商（恢复）
```

`set` 写完会自动回读比对，打印「写入成功 / 回读不一致」。

`lib/rootfs_inner.sh` 内联的 base64 blob 已同步为这一版（25930 字节，逐字节一致）。

## 下一轮实验设计（新镜像刷入后做）

| 步骤 | 命令 | 判据 |
|---|---|---|
| 1 | `ping -c40 -i 0.05 192.168.0.102` | 换一个对端，排除只是路由器侧问题 |
| 2 | `ping -c10 192.168.0.254` 与 `ping -c10 -s 1400 192.168.0.254` | 大包近乎全丢、小包 40% 通过 → 逐字节误码，属电气/时钟 |
| 3 | `mdio-scan set 0 0x00 0x0100` 后 `ip link set eth0 down/up` + ping | 10M 下 RX errors 归零 → 100M 时钟抖动问题，需调 MACREF 时钟源 |
| 4 | `mdio-scan rd 0 0x10`；`mdio-scan rd 0 0x1F` | 看 PHY 自报的实际速度/双工是否与 MAC 认知一致 |

---

# 第三十七轮：链路会自己掉（flapping）+ dhclient 撤地址

## ttl-36 的三条铁证

```
[2393.387] speed 4294967295 not supported      ← phydev->speed = SPEED_UNKNOWN
[2393.392] rockchip_emac ... eth0: Link is Down
[2397.497] rockchip_emac ... eth0: Link is Up - 100Mbps/Full
[2436.168] speed 4294967295 not supported
[2436.173] eth0: Link is Down
[2440.270] eth0: Link is Up - 100Mbps/Full
```

1. **链路真的掉过**，不是 ICMP 丢包。`speed 0xFFFFFFFF` 是 `arc_emac_adjust_link`
   在 `phy_dev->speed == SPEED_UNKNOWN` 时调用 `set_mac_speed` 打出来的噪音
   （`emac_rockchip_set_mac_speed` 只认 10/100），但它出现就代表这一刻 phy 状态被复位过。
2. 掉了 4 秒后自己回来，43 秒内又掉一次 → **link flap**，成因在物理层/PHY 侧
   （线、对端交换机端口、RJ45 接触、供电或温度），不是 IP 配置问题。
3. `ip -br addr` 显示 `192.168.0.104/24 metric 1024` →
   **DHCP 其实是工作的**，先前"7 次 DISCOVER 全无应答"是链路质量差时期的假象。
   但 ISC dhclient 常驻进程在链路 down 时会跑 dhclient-script **把地址撤掉**，
   所以每次 flap 都升级成"彻底没 IP、只能插串口救"——这是"网络不通"的直接原因。

## 本轮改动（`lib/rootfs_inner.sh` 里替换掉上一版 emac-net 块）

### 1. `emac-net.service` 从 oneshot 改成常驻守护

`Type=simple`、`Restart=always`、`RestartSec=10`，运行 `/usr/local/sbin/emac-netd.sh`。

守护逻辑（每 20 秒一轮，`LOOP_SEC` 可调）：

```
模块没加载 → modprobe emac_rockchip
eth0 不存在 → 等 15s
ip link set eth0 up
carrier != 1 → 计数；连续 3 次（约 60s）→ ip link down/up 重启链路
carrier == 1 且没有 IPv4 → dhclient -1 一次（失败累计 3 次后锁定静态）
                         → 仍无地址就 ip addr add 静态 + ip route replace default
PING_WATCH=1 时 ping 网关，连续 3 次失败（链路 up 但不通）→ 重启链路
resolv.conf 缺失/不含 DNS1 → 删悬空符号链接、重建普通文件
```

### 2. 启动时清掉残留的常驻 dhclient

`pkill -f "dhclient.*eth0"`。这是 ttl-36 的直接教训：常驻 dhclient 在链路抖动时
会撤掉地址，比"拿不到地址"更致命。

### 3. `/etc/emac-net.conf` 新增两个开关

```
PING_WATCH=1   # 网关屏蔽 ICMP 时改成 0
LOOP_SEC=20
```

## 刷入后的预期串口输出

```
emac-netd: modprobe emac_rockchip
emac-netd: dhclient 尝试
emac-netd: DHCP 成功: eth0 UP 192.168.0.xxx/24
（若 40 分钟后链路抖动）
emac-netd: carrier=0（连续 1 次）
emac-netd: 链路已恢复
emac-netd: eth0 没有 IPv4，开始配置
emac-netd: 回落静态 192.168.0.88/24 网关 192.168.0.254
```

即使链路继续 flap，IP 会在恢复后 20 秒内自动补回，不需要再插串口。

## 仍未结案的根因（需要现场证据）

link flap 的物理成因。建议的现场验证顺序：

1. 换路由器另一个口 + 换一根已知好的网线，跑 1 小时看 `dmesg | grep -c "Link is Down"`
2. 摸 PHY（RTL8201FN，QFN32）和 25MHz 晶振的温度；吹风扇降温后再跑 1 小时对比
3. 掉链瞬间看 RJ45 绿灯：灭了 = PHY 侧掉链（线/对端/供电）；仍亮 = MAC 侧问题

对照基线：ttl-36 里 52 分钟内 `Link is Down` 出现了 3 次（含人工一次）。

---

# 第三十八轮：根因定位到 RMII 时钟/采样相位（有官方寄存器旋钮可调）

## 现场结论（ttl-38）

A/B 两组换线换口，结果一样：60 包 → 11 收（81.7% 丢）/ 20 收（66.7% 丢），
`icmp_seq` 散着跳（5,6,11,24,30,32...），`carrier` 一直 = 1，没有 `Link is Down`。
TX errors 全程 0，RX errors 76→96→104 持续增长。

→ 排除：网线、交换机端口、链路 flap、焊点（用户确认原厂固件下此口正常）。
→ 剩下的唯一解释：**RX 方向的采样时刻不对**（PHY 输出数据与 MAC 采样时钟之间存在相位差），
  TX 方向正常（对端能收到并回包，说明 MAC→PHY 发送时序正确）。

## 决定性证据（RTL8201F/FN 数据手册）

### 1. REF_CLK 方向由硬件 strap 决定

`RXD[3]/CLK_CTL` 引脚：
- **1 = REF_CLK 输入模式**（由 MAC/SoC 提供 50MHz）
- **0 = REF_CLK 输出模式（默认）**（PHY 用板上 25MHz 晶振自产 50MHz，输出给 MAC）

本板有 25MHz 晶振，默认即"PHY 输出"模式。而 RK3188 侧
`emac_rockchip.c` 会 `clk_set_rate(refclk, 50MHz)`，把 SoC 的 50MHz 也往 PC5 上送。
两个时钟源争一条线，加上 PHY 的 RX 数据是按自己的时钟变化的、MAC 却用自己的时钟采样
→ 只有 RX 坏、TX 好的现象。

### 2. Page 7 Register 16（RMSR）里有三个可直接调的旋钮

| 位 | 名称 | 默认 | 含义 |
|---|---|---|---|
| 12 | `Rg_rmii_clkdir` | 0 | 0 = REF_CLK 输出，**1 = REF_CLK 输入** |
| 11~8 | `Rg_rmii_tx_offset` | 0xF | RMII TX 时序偏移 |
| 7~4 | `Rg_rmii_rx_offset` | 0xF | **RMII RX 时序偏移**（正是我们的病） |
| 3 | RMII Mode | 1 | 1 = RMII |
| 2 | `Rg_rmii_rxdv_sel` | 0 | 0 = CRS_DV |
| 1 | `Rg_rmii_rxdsel` | 1 | 1 = RMII data with SSD Error |

访问方式（数据手册 Table 23）：**寄存器 31（0x1F）低 8 位 = 页地址**。
所以 `set 0 0x1F 0x0007` 选页 7，之后 `rd/set 0 0x10` 就是 RMSR。

## 工具改动（`tools/mdio_scan.py` + 内联 base64 已同步）

1. 新增 `page <n>`：写寄存器 31 选页并回读校验
2. 新增 `rd`、`set`（上一轮加的），`set` 现在最多重试 3 次直到回读一致
3. 所有读操作改为 **三次取值取多数（rd_stable）** —— 用户态 bit-bang 偶发时序抖动
   会导致单次读错（ttl-36 里把 PHYID1 读成 0x003F，实际是 0x001C）

## 实验顺序（刷入新固件后）

```
# 0) 先备份原值，出问题能退回去
mdio-scan page 7
mdio-scan rd 0 0x10          # 记下这四位数，默认应为 0xFFFB 或类似
mdio-scan page 0

# 1) 实验一：让 REF_CLK 改成输入（SoC 提供唯一时钟）
mdio-scan page 7
mdio-scan set 0 0x10 0x1FFB   # bit12=1，其余保持默认
mdio-scan page 0
ip link set eth0 down; ip link set eth0 up; sleep 5
ping -D -c60 -i 0.25 192.168.0.254

# 2) 实验二：若无效，扫 RX 时序偏移（bit7~4）
mdio-scan page 7
mdio-scan set 0 0x10 0x1F0B   # rx_offset=0（其余同默认）
mdio-scan page 0
ip link set eth0 down; ip link set eth0 up; sleep 5
ping -D -c60 -i 0.25 192.168.0.254
#    依次试 rx_offset = 1,2,3,...,14（把 0x?0B 里的 ? 换成 1~E）

# 3) 恢复
mdio-scan page 7
mdio-scan set 0 0x10 <备份值>
mdio-scan page 0
```

判据：哪一组把丢包率打到 0，就是那一项。

## 安全提示

- 写 RMSR 后链路可能短暂断开（PHY 内部时钟切换），等 5 秒再 ping
- 万一彻底失联：`mdio-scan set 0 0x00 0x8000` 对 PHY 做软复位，恢复默认
- 全程只碰 GPIO3_D1/D0（MDC/MDIO），不碰 eMMC、UART

---

# 第三十九 ~ 六十八轮：网口丢包根因收口 —— 最终解法

> 上面第 31~38 轮的记录停在"怀疑 RX 时序偏移"的假设阶段，其中若干判断后来被实测推翻。
> **这一节是最终结论，以本节为准；第 38 节及之前的假设请当历史存档看。**
> 同款板子（RK3188 + RTL8201FN，25MHz 有源晶振，单网口）照本节抄一遍即可通。

## 一句话结论

PHY 的 `RMSR`（Page 7, Register 16）要写 **`0x1F4A`**：

```
bit12 = 1    Rg_rmii_clkdir  = 1   → 从属模式，PHY 收 SoC 送的 50MHz，不再自产
bit11:8 = 1111 (tx_offset = 15)   保持默认
bit7:4  = 0100 (rx_offset  = 4)   ← 关键，默认 15 是错的
bit3    = 1                        RMII 模式
bit1    = 1                        RMII data with SSD Error
```

即 `mdio-scan page 7 && mdio-scan set 0 0x10 0x1F4A`。

改完实测：**100 ping 100/100、包长 62~1518 字节全 0% 丢、200 ping @10ms 0% 丢、
DHCP 拿到 192.168.0.103、`wget` 能出网**。速度、双工、`carrier` 全程 100M/Full/1。

## 两个变量必须一起改，这也是前面三十多轮没找到的原因

只改 `bit12`（切从属）→ **100% 丢**（ttl-44 就是这么否掉的）。
只改 `rx_offset`（不动 bit12）→ 45%~100% 乱跳（ttl-40 的十六档全扫，结论是"RX 偏移不是根因"）。
**两个一起改才有 0% 丢**。前两次实验各自改了一个、各自失败，于是把正确组合否掉了。

## 为什么主模式（PHY 自产时钟）永远好不了

- 主模式下 PHY 用它自己的 25MHz 晶振倍出 50MHz 发给 MAC，而 MAC 发 TXD 用的是
  SoC 内部的 `sclk_macref`（DPLL 300MHz ÷ 6 = 50MHz）。
- 两个 50MHz 只差几个 ppm，但**相位一直在相对滑动**，20ns 一个位周期，几秒走完一遍。
- 于是 PHY 采样 TXD 的时刻周期性踩在跳变沿上 → 逐位出错、帧越长踩中越多 →
  62 字节丢 50%、1518 字节丢 85%（ttl-65 的包长曲线）。
- **任何固定的 offset 都救不了漂移的相位**，这就是 `tx_offset` 十六档全废（ttl-64）的原因。
- 从属模式把两端合成一个时钟源，漂移消失，剩下的只有固定的往返走线延迟 →
  才轮到 `rx_offset` 这个静态旋钮起作用。

## 证据链（按时间，全部实机实测）

| 轮次 | 脚本 | 关键数据 | 结论 |
|---|---|---|---|
| ttl-62 | phy-10m | 四段每轮 CRC 只涨 1~3 个；10M 协商后 0 收 | **RX 侧其实是干净的**，之前"RX 坏"判反了；10M 是黑洞 |
| ttl-63 | phy-flap | `carrier transitions = 1`；`tx+44 / rx+17` | 链路不抖；MAC 发 44 帧、交换机只认 13～17 个 → **丢在 TX 方向** |
| ttl-64 | phy-txoffset | 16 档全在 40%~100%，没有一档能让 `rx` 追上 `tx` | 不是采样相位，是**相位在漂** |
| ttl-65 | phy-len | 62B→50%、246B→75%、546B→85%、1046B→85%、1518B→85%；回包 CRC 全对 | **按位错**（模拟/时序），排除 DMA/缓存按帧写坏 |
| ttl-66 | phy-slave2 | 从属模式 5×5 扫：`tx=12/15 + rx=4` → **10/10 收、CRC 0** | **找到组合** |
| ttl-67 | phy-fix-verify | 100 ping 100/100；`rx=2~6` 五档全 0%；包长全 0%；200@10ms 0%；DHCP .103 | 窗口十几纳秒宽，可量产 |
| ttl-68 | net-verify | 新镜像开机 `[1] RMSR=0x1F4A`（守护自动写）、250 ping 0%、`wget OK` | 固化生效，端到端可用 |

## 固化位置：`lib/rootfs_inner.sh` 里的 `emac-netd.sh`

`RMSR` 是 PHY 内部寄存器，**PHY 一复位（掉电 / `BMCR` 位15 软复位 / 驱动 `phy_init_hw`）就回默认 `0x0FFA`**。
所以不能只在装机时写一次，必须由开机守护反复核对。已实现：

1. `PHY_RMSR=0x1F4A` + `phy_tune()`：读 `page7 reg0x10`，不是 `0x1F4A` 就写、写后回读校验、最多 3 次
2. 主循环里 `ip link set eth0 up` 之后，`PHY_TUNED != 1` 就调一次 `phy_tune`
3. 链路掉线、或 ping 连续 3 次失败重启 `eth0` 时，`PHY_TUNED=0`，下一轮重新写

## 开机 DHCP：真正的坑是 `-t` 这个参数不存在（ttl-68/69/70）

前三轮一直以为 DHCP 失败是"链路起得太早"，其实都不是。真实原因在 ttl-70 抓到：

```
ICS DHCP Client 4.4.1
Unknown command: -t
Usage: dhclient [-4|-6] [-SNTPRI1dvrxi] [-nw] [-p <port>] [-D LL|LLT] ...
```

**ISC dhclient 根本没有 `-t <秒>`**（那是 `dhcpcd` 的参数）。脚本里写了
`dhclient -4 -1 -t 12 -q eth0`，dhclient 一看到 `-t` 就报 "Unknown command" 退出 1，
**连 interface 都没解析，一个 DHCPDISCOVER 都没发**。所以日志里是 45~125 毫秒就"失败"，
远短于任何超时 —— 这个现象本身就是"参数/启动错误"的指纹，当时没抓住。

正确写法：

```sh
dhclient -4 -1 -q eth0        # -1 = 只尝试一轮，拿到就走
```

**`-1` 的等待时间由 `dhclient.conf` 的 `timeout` 决定（默认约 60 秒），不能靠命令行调短**，
所以要么在 `/etc/dhcp/dhclient.conf` 里加 `timeout 12;`，要么用 shell 记时兜底。
本工程选后者（不改发行版配置文件）：

```sh
dhclient -4 -1 -q eth0 >/tmp/dhclient-run.log 2>&1 &
_dp=$!
_n=0
while kill -0 "$_dp" 2>/dev/null && [ $_n -lt 15 ]; do _n=$((_n+1)); sleep 1; done
kill -0 "$_dp" 2>/dev/null && { kill -9 "$_dp"; return 124; }   # 超时掐掉
wait "$_dp"                                                      # 返回 dhclient 的退出码
```

配套保留的三件事（都是对的，只是当时不是主因）：

- 先 `wait_carrier`（最多 15 秒到 `carrier=1`），再多等 3 秒
- `mkdir -p /var/lib/dhcp`
- 一轮两次机会、隔 5 秒；两次都败才回落静态
- 守护**不常驻 dhclient**（那个进程会在链路 down 时把地址撤掉，ttl-36 的坑）；
  每 15 轮（约 5 分钟）主动续期一次，续期失败不动已配好的地址

另外把 dhclient 的 stderr 也留下来了：失败时 dmesg 里会直接写
`emac-netd: dhclient 失败: <真实报错>`，下次不用再猜。

**排查教训（值得记）**：日志显示"启动后几十毫秒就失败"，不要当成时序/链路问题，
先怀疑**命令行参数或二进制本身**（`ldd`、`--help`、直接前台跑一次看输出），
那比推断链路状态快一个数量级。

### ttl-71 实机验证（不刷机，就在旧系统上跑 `dhcp-test.txt`）

去掉 `-t` 之后第一次跑就通了：

```
DHCPDISCOVER on eth0 to 255.255.255.255 port 67
DHCPOFFER of 192.168.0.106 from 192.168.0.254
DHCPREQUEST for 192.168.0.106 on eth0
DHCPACK of 192.168.0.106 from 192.168.0.254
bound to 192.168.0.106 -- renewal in 2870 seconds
```

`inet 192.168.0.106/24 ... dynamic`、`default via 192.168.0.253`、
网关 10 ping 全收、`wget OK`、`EXIT=0`。租约续期时间 2870 秒（约 48 分钟）。

**注意**：租约文件名是 `/var/lib/dhcp/dhclient.leases`（ISC 的默认名，不带接口后缀），
不是 `dhclient.eth0.leases`；找租约看文件内容要看前者。

### 顺带修掉的问题：DHCP 成功后 DNS 被守护覆盖

ttl-71 的 `[8]` 段显示，`dhclient` 已经按租约写好路由器下发的 DNS，但守护下一轮
又把 `/etc/resolv.conf` 改成了 `223.5.5.5 223.6.6.6`。外网照样通，但**局域网内网域名
（路由器管理页、NAS 名字）会解析不到**。改法：`fix_dns()` 里先判断 `DHCP_OK=1` 且
`resolv.conf` 已有 `nameserver`，就原样保留、只打一行日志；只有静态回落时才写阿里 DNS。

### ttl-72：刷机后正式验收（全部通过）

新镜像真机冷启动，`net-verify.txt` 七项一次过：

```
[1] PHY0 reg0x10 (16) = 0x1F4A                      <- 守护自动写入
[2] 20.17 eth0 无 IPv4 -> 23.22 dhclient 尝试
    25.33 DHCP 成功: eth0 UP 192.168.0.103/24       <- 2.1 秒拿到，无回落静态
    25.44 resolv.conf 保留 DHCP 下发的 nameserver 61.178.0.93
[3] inet 192.168.0.103/24 dynamic, default via 192.168.0.253
    carrier=1 speed=100 duplex=full
[4] 50 packets, 50 received, 0% loss, avg 0.266ms
[5] 200 packets @10ms, 200 received, 0% loss, avg 0.385ms
[6] rx=298 tx=275 rx_errors=1 tx_errors=0 collisions=0 tx_carrier_errors=0
[7] wget OK
```

至此**网口 + DHCP 全链路闭环**：从冷启动到出网无需任何人工干预。
`61.178.0.93` 是运营商下发的地域 DNS，说明 DNS 保留逻辑也生效（没被阿里 DNS 覆盖）。

### ttl-72 附带修的小毛病：日志刷屏

`fix_dns()` 里"保留 DHCP 下发的 nameserver"原来**每轮循环（20 秒）都打一条**，
一小时 180 条把 dmesg 挤满。改成用 `DNS_LOGGED` 记住上次的值，**只在首个
nameserver 真的变了（续租换了 DNS）时才打一次**。纯日志卫生，不影响功能，
不重建镜像也不影响使用。

## 新板子照抄步骤（约 5 分钟）

```sh
# 1) 看默认值，记下来（应该是 0x0FFA）
mdio-scan page 7
mdio-scan rd 0 0x10

# 2) 切从属 + rx_offset=4（这一条就是全部）
mdio-scan set 0 0x10 0x1F4A
mdio-scan rd 0 0x10            # 必须回 0x1F4A
mdio-scan page 0

# 3) 不用 down/up，直接测（ttl-66 实测写完后链路不掉）
ping -c 100 -i 0.05 -q 192.168.0.254    # 期望 100/100、0% 丢
ping -c 10 -s 1400 -q 192.168.0.254     # 长帧也要 0% 丢

# 4) 想测得更彻底：DHCP
ip addr flush dev eth0; dhclient -v eth0
```

判据：**`0x1F4A` 读回 + 100 ping 0% 丢 + 1518 字节长帧 0% 丢**，三条同时满足才算通。
若某台板子 `rx=4` 不理想，`2~6` 都试一遍（实测这个窗口十几纳秒宽，基本都是 4 附近通）。
都不通就退回去：`mdio-scan set 0 0x10 0x0FFA`。

## 验收（刷完新镜像后）

跑 `fix/net-verify.txt`，七项看三处：

1. `[1] PHY RMSR` 必须是 `0x1F4A` —— 固化是否生效的唯一判据
2. `[4]` 50 ping、`[5]` 200 ping @10ms —— 都该 0% 丢
3. `[7] wget OK` —— 有外网说明 TCP/DNS 也通，不只是 ICMP

## 已知残留（都不是网口本身）

- `speed 4294967295 not supported`：`arc_emac_adjust_link` 遇到 `SPEED_UNKNOWN` 打的噪音，无害
- MAC 地址每次启动随机（`eth_hw_addr_random`），原厂从 IDB 读 —— 未修；
  需要固定的话在 DTS 的 `&emac` 里加 `local-mac-address`
- `rx_errors` 累计值偏高是历史污染（前几十轮的实验写入留下的），看**每轮 CRC 增量**才准

## 本轮改动文件

- `lib/rootfs_inner.sh`：`emac-netd.sh` 内新增 `phy_tune()` 与 `PHY_RMSR=0x1F4A`（网口最终解法）、
  DHCP 重试与续期、`PING_WATCH` 改用路由表实际网关（DHCP 下网关是 `.253` 而非 `.254`）
- `fix/` 下新增调查脚本：`phy-10m.txt`、`phy-flap.txt`、`phy-txoffset.txt`、`phy-len.txt`、
  `phy-slave2.txt`、`phy-fix-verify.txt`、`net-verify.txt`
- `boot.img` 无需改动，只需重建 `rootfs.img`

## 勘误：第 38 节里被推翻的三条

1. "TX 方向正常，只有 RX 坏" —— 错。ttl-63 用 `tx_packets` 与回包数对账，
   证明 MAC 发了 44 帧而交换机只认 13~17 个，**丢在 TX**；RX 的 CRC 增量只有 1~3 个/轮。
2. "PHY 与 SoC 两个时钟争一条线导致 RX 坏" —— 方向对了一半：确实是两个时钟源，
   但症状是 TX 逐位出错；且争线不是主因，**改成从属模式后才消掉漂移**。
3. "实验二扫 `rx_offset`（`0x1F0B` 系列）" —— 那些值把 bit3/bit1 也一起改掉了
   （`0x?0B` 只有 bit3+bit0），不是干净的 `rx_offset` 单变量；正确基线是 `0x1FFA`/`0x1F4A`。
   另外 `BMCR` 在自协商开启时**位13（速率）与位8（双工）是只读**的，写 `0x3300` 读回 `0x1000`
   是正常现象，不是写失败。

---

# 第七十三轮：磁盘空间不足 —— 根因与编译期修复

## 现象

装 CWNAS 时：

```
# curl -fsSL https://down.cwnas.com/CWNAS/Server/install.sh | sudo bash
cat: write error: No space left on device

# df -h
/dev/root       3.6G  317M  3.1G  10% /
tmpfs            64M   64M     0 100% /tmp      <== 元凶
```

根分区剩 3.1GiB，满的是 `/tmp`。

## 根因：fstab 里给 /tmp 挂了 64M 的 tmpfs

这是最早为「构建期省内存」写进 `rootfs_inner.sh` 的一行，装机后遗症：

```
tmpfs  /tmp  tmpfs  defaults,nosuid,size=64M  0  0
```

`curl | bash` 类安装器习惯把安装包、解压产物全放 `/tmp`，几百 MB 一写就满。
更糟的是 tmpfs 占的是 **RAM**：1GB 内存的机器上给它 64M 是浪费，给大了又会 OOM。

## 编译期四处修复（都在 `lib/rootfs_inner.sh`）

| 位置 | 改动 | 效果 |
|---|---|---|
| `/etc/fstab` | **删掉** `tmpfs /tmp ... size=64M` 那行，并写明原因 | `/tmp` 落在 eMMC 上，与根分区共享 3.1GiB |
| fstab 之后 | `mkdir -p /tmp; chmod 1777 /tmp` | 保证不挂 tmpfs 时目录仍可用、权限正确 |
| systemd 区 | `systemctl disable tmp.mount` + 删 `local-fs.target.wants/tmp.mount` | **关键保险**：Ubuntu 自带一个 tmp.mount（默认 50% RAM），被 enable 会覆盖 fstab 又把 /tmp 变内存盘 |
| `/etc/systemd/journald.conf.d/99-size.conf` | `SystemMaxUse=32M` / `SystemMaxFileSize=8M` / `RuntimeMaxUse=16M` | journald 默认能吃 10% 文件系统（这里约 360M），小盘必须收紧 |
| `/etc/tmpfiles.d/tmp-clean.conf` | `d /tmp 1777 root root 3d` | /tmp 落盘后不会自动清空，加 3 天温和回收，避免安装残留越积越多 |

## 为什么 `tmp.mount` 那条最容易被忽略

`/etc/fstab` 不挂 tmpfs ≠ /tmp 一定在磁盘上。systemd 里有独立的 `tmp.mount`，
一旦被 `systemctl enable`（或被某个包开启），它会**优先于 fstab** 把 /tmp 挂成 tmpfs，
大小默认 `50%` 内存。也就是说：只改 fstab 而不管 tmp.mount，问题会以另一种形式复现
（不再是 64M 写满，而是吃内存 + 到 50% 才满）。所以两处都得改。

## 已有镜像上怎么救（不重刷）

```sh
mount -o remount,size=768M /tmp        # 立刻提上限，tmpfs 按实写占用
```

想持久化就改 fstab（重启后 /tmp 落到 rootfs）：

```sh
sed -i 's|^tmpfs.*/tmp|# &|' /etc/fstab
```

## 空间预算（1G DDR3 / 3.69GiB eMMC）

- 根分区 3.6G，系统占 317M，可用 **3.1G**
- 装 CWNAS 服务端后大致还剩 2.5G 以上
- **数据盘只能靠 USB**：eMMC 装完系统就没余量了；6 个 USB2.0（理论 480Mbps，
  实际 30~40MB/s）挂硬盘盒做轻量文件共享够用，大规模拷贝会慢
- 若以后确实不够：`apt clean`、清 `/var/cache/apt`、`journalctl --vacuum-size=16M`

## 一个容易踩的传输坑

串口/剪贴板粘多行脚本时换行可能被吞，整段挤成一行，报
`sed: invalid option -- 'h'`、`syntax error near unexpected token 'then'` 这类怪错
（ttl-70 / ttl-71 / ttl-73 都出现过）。绕法：把脚本 `wget` 到本地再 `sh` 执行，
或走 SSH 传文件，别直接粘长脚本。

---

# 第七十四轮：网口主方案搬到内核（DTS 描述 + 驱动执行）

## 为什么改

第 39~68 轮把网口修好，但执行者是 rootfs 里的 `python3` + `mdio-scan` 守护：
开机 20s 后 modprobe，再等 carrier、再 bit-bang 写 PHY 私有寄存器。能通，代价是：

- rootfs 里要装 python3（约 30MB）和一个 27KB 的 base64 内嵌脚本
- 生效时刻在 ~31s，且要 3 次重试
- 用户态直接 mmap GPIO 寄存器绕过总线锁，理论上与内核 PHY 访问有竞态

而内核本身完全有能力写这个寄存器——`phy_write_paged()` 就是 `page 7 + reg 0x10`，
和 `mdio-scan page 7; set 0 0x10` 等价。当初没用，是因为没想过改内核。

## 新架构：三层，职责分明

```
DTS（描述意图） → 内核驱动（执行） → 守护（兜底）
```

**第一层：DTS 只声明"这块板子要什么"**

```dts
phy0: ethernet-phy@0 {
        compatible = "ethernet-phy-ieee802.3-c22";
        reg = <0>;
        realtek,rmii-slave;              /* PHY 收 MAC 送的 50MHz */
        realtek,rmii-rx-offset = <4>;    /* 采样窗口 2~6 都行，4 最居中 */
};
```

**第二层：内核 realtek.c 把它翻译成寄存器写**

> 下面这段是**历史记录**（第七十四轮的形状，用 python 注入、带复位、调 `phy_write_paged`）。
> 第八十五轮起改为 `kernel/patches/0001-*.patch` + `patch -p1`，内容也改成
> “probe 写一次 / up 按需补写 / 不复位”。看当前实现请直接看补丁文件。

`patch/apply_realtek_rmii.py` 在编译前给 v6.12 的 `realtek.c` 注入：

```c
static int rtl8201f_rmii_config_init(struct phy_device *phydev)
{
        ret = genphy_config_init(phydev);   /* 保留标准 IEEE 802.3 配置 */
        if (!of_property_read_bool(dev->of_node, "realtek,rmii-slave"))
                return 0;                   /* 不加属性就不动 */
        val = 0x1000 | 0x0f00 | (rx_off << 4) | 0x0008 | 0x0002;   /* = 0x1F4A */
        return phy_write_paged(phydev, 0x7, 0x10, val);
}
```

并挂到 `PHY_ID_MATCH_EXACT(0x001cc816)` 那条驱动上。`phy_init_hw()` 在 probe 时
就会调用它，**开机即生效**，不等模块、不等重试。

两个设计要点：

- **`genphy_config_init()` 必须自己调**。因为一旦设置了 `.config_init`，
  phylib 就不再走默认的 `genphy_config_init()`，标准自协商配置会丢。
- **用 DTS 属性做开关**。别的 RTL8201F 板子（PHY 主控、25M 晶振直接输出 50M）
  不加属性就完全不受影响，保持 strap 默认 `0x0FFA`。不给所有 RTL8201F 硬编码，
  否则会把别人的板子改坏。

**第三层：守护降级为兜底**

`rootfs_inner.sh` 里的 `emac-netd.sh` / `mdio-scan` **保留不动**。它的 `phy_tune()`
第一步是读回 `page7 reg0x10`，发现已经是 `0x1F4A` 就 `PHY_TUNED=1; return 0`——
一个寄存器都不写，零开销。

为什么还要留：内核方案只在 `phy_init_hw()`（probe / resume）时写。如果 PHY 因
掉电或 `BMCR` bit15 软复位回到 `0x0FFA`，内核不会周期性发现。守护每 20 秒核对一次，
能把这种情况拉回来。**主方案内核，兜底守护，两者不冲突。**

## 编译项目的新布局

```
仓库根/
├── .github/workflows/build.yml        ← fix/build.yml
├── configs/rk3188_defconfig           ← fix/configs/
├── dts/rk3188-adesk-std.dts           ← fix/dts/（phy0 已加两个属性）
├── lib/rootfs_inner.sh                ← fix/lib/（守护降级为兜底）
├── patch/                             ← fix/patch/（新增，编进主流程）
│   ├── apply_realtek_rmii.py          ← 幂等注入脚本
│   └── README-内核固化方案.md          ← 方案与原理存档
├── tools/mdio_scan.py                 ← fix/tools/
└── ...（串口调查脚本、README 等）
```

build.yml 里插在 `cp dts/*.dts` 之后、`make dtb` 之前：

```yaml
echo "==> 打补丁：RTL8201F RMII 主/从 + 采样相位（DTS 属性驱动）"
python3 "$GITHUB_WORKSPACE/patch/apply_realtek_rmii.py" drivers/net/phy/realtek.c
grep -q "rtl8201f_rmii_config_init" drivers/net/phy/realtek.c || exit 1
grep -A3 "PHY_ID_MATCH_EXACT(0x001cc816)" drivers/net/phy/realtek.c \
  | grep -q "config_init.*rtl8201f_rmii_config_init" || exit 1
```

两道 grep 是故意加的：**补丁没打上就立刻失败**，不产出"看着编译成功、刷进去网口还是坏"的镜像。

## 怎么确认生效

刷完新镜像，串口开机日志里应该出现（`dev_info` 级别，默认可见）：

```
rtl8201f_config... RTL8201F RMSR -> 0x1f4a (rmii slave, rx_off=4)
```

对应 `dmesg | grep -i "RMSR"`。同时 `net-verify.txt` 的 `[1]` 仍应读回 `0x1F4A`，
但这次是**内核写的**，不是守护写的（守护会打印跳过而不是写入）。

再跑 `net-verify.txt`，`[4]` 50 ping、`[5]` 200 ping@10ms 都该 0% 丢。

## 编译前必须核对的三件事

1. **内核源码是 v6.12 主线**。补丁的锚点是 `PHY_ID_MATCH_EXACT(0x001cc816)` 和
   `"RTL8201F Fast Ethernet"`。如果换成 rockchip 分支或更老/更新的版本，锚点可能变，
   脚本会报 `anchor not found` 并退出——这是好事，说明没瞎改。
2. **`CONFIG_REALTEK_PHY=y`**（内建）。已确认本工程是 `=y`；若是 `=m`，
   `genphy_config_init` 的符号可见性要另外确认。
3. **DTS 里 phy0 有 `compatible = "ethernet-phy-ieee802.3-c22"`**。
   原来只有 `reg = <0>`，虽然能靠 `phy = <&phy0>` 工作，但加上 compatible 更规范，
   也确保 `of_mdio` 把该节点当标准 PHY 处理、属性可被驱动读到。

## 回退办法

万一新镜像网口反而不通：

1. 先把 DTS 里两个属性注释掉，重编译 —— 内核回到纯 strap 默认，路由到第三层兜底，
   和第七十四轮之前的行为完全一致。
2. 或直接在设备上跑 `mdio-scan page 7; mdio-scan set 0 0x10 0x1F4A` 临时救活。

两条路都不需要改回 rootfs。

## 一句话

**网口的"意图"现在写在 DTS 里，"执行"在内核里，"兜底"在守护里。**
同款板子照着 DTS 抄两行、把 `patch/` 放进仓库，编译出来就是通的，不用再装 python3。

---

# 第七十五轮：全项目瘦身 + 固定 MAC

## 先说结论

两件事都做完了：**MAC 不再随机**（一行 DTS，没改驱动），**常驻开销降了一档**
（少一个重复的 syslog 守护、少一次每 20 秒的进程风暴、少 2/3 的调度 tick、
串口不再被日志占着）。

全部改动都是配置与脚本层面，没有动任何已经验证过的网口逻辑、
没有动分区/启动链路。

## 一、体检发现的 12 个问题

| # | 问题 | 影响 |
|---|---|---|
| 1 | DTS 不给 MAC，驱动 fallback 到 `eth_hw_addr_random()` | 每次重启换地址 |
| 2 | workflow 的 `custom_mac` 只写进 NetworkManager 配置 | **完全无效**：NM 被 mask 了 |
| 3 | `CONFIG_HZ_300` | 每秒 300 次 tick 中断，单核 A9 上 2/3 是白跑的 |
| 4 | `CONFIG_JUMP_LABEL` 关闭 | 网络/安全/tracepoint 热路径的静态分支退化成普通判断 |
| 5 | `CONFIG_SLUB_DEBUG=y` | 每个 slab cache 挂一份调试元数据。**后来发现关不掉，见下方第七十七轮修正** |
| 6 | 默认 governor 是 `performance` | 一旦 cpufreq 起来就永远满频 |
| 7 | 守护每 20 秒一轮、每轮 fork 6~8 个进程 | 一天约 3 万次进程创建 |
| 8 | `StandardOutput=journal+console` | 每行日志复制给 115200 的串口，阻塞几毫秒 |
| 9 | 装了 `rsyslog` | 与 journald 完全重复，常驻约 10MB，还双写 eMMC |
| 10 | `systemd-networkd` 没被 mask | 常驻 3MB，且可能和 emac-netd 抢 eth0 |
| 11 | `/dev/shm` 上限 50% RAM（339M）、journald 32M | 内存与磁盘的隐形上限偏大 |
| 12 | `dirty_ratio=20%`、sshd `UseDNS` 未关 | 写盘一次攒 200MB 脏页；SSH 登录等 PTR 超时 |

## 二、MAC 固定：一行 DTS，零驱动改动

**为什么不用改驱动**（6.12 源码，已逐行核对）：

```
drivers/net/ethernet/arc/emac_main.c:949
    err = of_get_ethdev_address(dev->of_node, ndev);
    if (err) eth_hw_addr_random(ndev);

net/core/of_net.c:126  of_get_mac_address()
    依次找 "mac-address" -> "local-mac-address" -> "address" -> nvmem cell
net/core/of_net.c:50   of_get_mac_addr()
    要求 length == ETH_ALEN(6) 且 is_valid_ether_addr()（自动拒绝全 00 / 组播）
```

本板没有 nvmem MAC 单元，所以 **`local-mac-address` 就是唯一来源**，写进
`&emac` 节点，驱动 probe 时直接用它，`eth_hw_addr_random()` 根本不会执行。

```dts
&emac {
        local-mac-address = [02 ad 3e 31 88 01];
        ...
};
```

取值规则：`02` 开头 = 本地管理地址（locally administered）+ 单播，不与任何
厂商 OUI 冲突。**同一局域网里有多台同型号时，用 workflow 的 `eth_mac`
输入逐台区分**，build.yml 会用 python 改掉这一行并校验格式
（拒绝组播、全 0、全 F、长度不对），编完再用 dtc 反编译确认 DTB 里真有这个属性。

三道防线：

1. DTS（内核 probe 生效，最早）
2. build.yml 校验 + DTB 反编译验证（编译期拦截）
3. `emac-netd.sh` 的 `set_mac()`（运行时兜底：读到地址不对才 down/改/交给主循环 up）

第 2 条顺便修掉了原来的一个死配置：`custom_mac` 以前写进
`/etc/NetworkManager/system-connections/eth0.nmconnection` 的
`cloned-mac-address`，但 `SERIAL_ONLY=yes` 时 NetworkManager 被 mask，
那份配置从来没被读过。

## 三、CPU：少掉 2/3 的定时器与进程创建

**1) tick 300Hz → 100Hz**

`CONFIG_HZ_300=y` 是当年从 5.10 配置继承下来的。单核 A9 上每秒 300 次
调度 tick，而 `CONFIG_NO_HZ_IDLE=y` 只在空闲时免 tick，一旦有负载
（比如 CWNAS 传文件）就是实打实的每秒 300 次中断。改成 100Hz，
中断次数降到 1/3，调度精度 10ms 对这种设备完全够。

注意：用户态的 `usleep`/`nanosleep` 走 hrtimer，不受 HZ 影响，
所以 `mdio-scan` 的微秒级 bit-bang 时序一点不变。

**2) 打开 `CONFIG_JUMP_LABEL`**

内核里 `static_branch_likely/unlikely` 遍布热路径（网络收包、
tracepoint、LSM 钩子、debug 检查）。不开时这些变成"读内存 + 分支"，
开了之后是运行时改写的 nop/跳转。`CONFIG_HAVE_ARCH_JUMP_LABEL=y`
本来就成立，只是 defconfig 里被关掉了。

**3) 关掉 `CONFIG_SLUB_DEBUG` —— ⚠️ 当时以为关掉了，实际没有**

不开 `slub_debug=` 参数时它不启用 redzone，但每个 slab cache 仍挂一份
调试结构。这台机器不需要 slab 级调试。

**但这一步实际无效**（第七十七轮构建时暴露）：
`mm/Kconfig.debug` 里写的是 `bool "Enable SLUB debugging support" if EXPERT`，
而 defconfig 里 `# CONFIG_EXPERT is not set`。**EXPERT 没开时这一项不可见**，
defconfig 里的 `# CONFIG_SLUB_DEBUG is not set` 会被 Kconfig 直接丢弃，
`olddefconfig` 再按 `default y` 重设。

要真关必须同时开 `CONFIG_EXPERT`，但那会解锁一批 `if EXPERT` 选项、
在重新评估时翻动其它内核行为，风险大于收益，所以**最终决定保留 y**。
真正有运行期开销的是 `CONFIG_SLUB_DEBUG_ON`（每 slab 默认开调试）和
`CONFIG_SLUB_STATS`（每次分配计数），这两个已经是 `not set`，
`SLUB_DEBUG=y` 只是把调试能力编进去，不传 `slub_debug` 参数就不走慢路径。

**4) governor 从 performance 改 schedutil —— ⚠️ 这一步后来被推翻了**

> **第七十六轮修正**：改成 schedutil 是"省电"思路，与本机实际需求相反
> （用户要的是"发挥最大性能、不卡"）。已改回 `performance`。下面这段保留
> 是为了记录当时的判断过程。

`CONFIG_CPU_FREQ_DEFAULT_GOV_PERFORMANCE=y` 意味着只要 cpufreq 能起来，
CPU 就钉在最高频。改成 schedutil 后按负载升降频。
（当前 `cpufreq-dt` 还在 deferred probe，说明 cpufreq 本身没起来，
所以这条现在是"备着"——等哪天把 vdd_cpu 供电路由补上就自动生效。）

**5) 守护脚本：20 秒一轮 → 30 秒一轮，且不再 fork**

原来的每一轮要做这些事：

```sh
cat /sys/class/net/eth0/carrier     # fork cat
ip link set eth0 up                  # fork ip（每轮都跑，其实没必要）
ip -4 addr show eth0 | grep inet     # fork ip + fork grep
ip route | awk ...                   # fork ip + fork awk
ping -c1 -W3 <gw>                    # fork ping，最长阻塞 3 秒
grep/awk 修 resolv.conf              # fork 2~3 个
```

一天 4320 轮、约 3 万次进程创建。现在：

```sh
read -r C < /sys/class/net/eth0/carrier     # 内建命令，零 fork
```

并且按重要性分了频率：

| 动作 | 原来 | 现在 |
|---|---|---|
| 读 carrier | 每 20 秒 | 每 30 秒（`read` 内建） |
| `ip link set up` | 每轮 | 仅首次与链路被 down 之后 |
| 查 IP 在不在 | 每轮 2~3 次 | 每 2 轮一次 |
| ping 网关 | 每轮 | 每 5 轮（2.5 分钟） |
| 修 resolv.conf | 每轮 | 每 5 轮，以及刚配好 IP 时立刻一次 |
| DHCP 续租 | 每 15 轮（5 分钟） | 每 15 轮（7.5 分钟） |

功能没有削弱：**真断链仍由 carrier 在 30 秒内发现**（拔网线、对端掉电），
IP 丢了最迟 60 秒补回，DNS 在配好 IP 的同一轮就写。

**6) 商业日志不再往串口复制**

`StandardOutput=journal+console` 会让每一行都再写一遍 115200 的 ttyS2，
一条日志阻塞几毫秒，几十条就在串口排队。改成 `journal`，
要看时用 `journalctl -u emac-net -b`；`log()` 仍写 `/dev/kmsg`，
所以 `dmesg | grep emac-netd` 照样能看到。

## 四、内存：砍掉重复守护，收紧隐形上限

| 改动 | 收益 |
|---|---|
| 不装 `rsyslog` | −8~12MB RSS，不再双写日志 |
| 不装 `bash-completion` | −1.5MB 磁盘 |
| mask `systemd-networkd` + `.socket` + `wait-online` | −3MB，消除抢 eth0 的隐患 |
| mask `getty@tty1` | −1MB（无显示器的盒子用不上） |
| `/dev/shm` 限 64M（原 50% RAM = 339M） | 防 shm 吃满内存 |
| journald 32M→16M、单文件 8M→4M、runtime 16M→8M | 少占 page cache |
| `dirty_background_ratio=5` / `dirty_ratio=10` | 写盘更平滑，不再一次攒 200MB 脏页 |
| `vfs_cache_pressure=50` | 目录元数据缓存留久一点，NAS 扫目录少读盘 |
| sshd `UseDNS no` + `GSSAPIAuthentication no` | SSH 登录不再等 PTR 超时 |

预计常驻内存减少 **15~25MB**，空闲时 CPU 中断减少约 **2/3**。
（这是按配置推算的量级，具体数字要刷机后 `free -m`、`vmstat 1` 实测。）

## 五、怎么验证

刷完新镜像，串口或 SSH 里：

```sh
# 1. MAC 固定：重启三次，三次必须一样
cat /sys/class/net/eth0/address

# 2. MAC 来自 DTS 而不是随机：开机日志里应有
dmesg | grep "MAC address is now"

# 3. tick 已是 100Hz
grep CONFIG_HZ= /boot/config-* 2>/dev/null || zcat /proc/config.gz | grep ^CONFIG_HZ=

# 4. 守护不再刷串口，日志在 journal
journalctl -u emac-net -b --no-pager | tail -20

# 5. 网络功能未受影响
ping -c 50 -i 0.05 -q 192.168.0.253
ip -br addr show eth0

# 6. 进程数与内存
ps -eo rss,comm --sort=-rss | head -12
free -m
```

## 六、还想再瘦可以做什么（本轮没动，怕影响功能）

| 项 | 收益 | 风险 |
|---|---|---|
| 关 `CONFIG_DRM`（HDMI 本来就 `No available vop found`） | −3~4MB | 以后修 HDMI 要重开 |
| 关 `CONFIG_SOUND`（ES8316 现在报 `ASoC error -6`） | −2MB | 想要音频要重开 |
| 用 C 写一个 30 行的 `phyreg` 替掉 python `mdio-scan` | 每次调用 12MB→1MB、120ms→5ms，可删 python3（−30MB 磁盘） | 时序要重新标定，得实机验证 |
| 把 `arc_emac` 从 `=m` 改回 `=y` | 省一次模块加载 | **绝对不要**：会回到 4~6s PID1 卡死 |
| 加 zram（256M, lz4） | 缓解 1GB 内存压力 | 吃 CPU，与"降占用"目标相反 |

前两条要改内核镜像，建议等这一版跑稳再说；第三条只有在
`phy_tune` 变得很频繁时才值得做（现在开机只调用一次）。

## 一句话

**MAC 交给 DTS 一行属性，CPU 交给更低的 tick 和更懒的守护，
内存交给少一个重复守护和更紧的上限——网口那条已经验证过的链路一行没动。**


---

# 第七十六轮：四核放开 + CPU 满频（性能问题的真正根因）

## 一、先说结论：之前一直只跑一个核

刷 ttl-72 那版（网口已验证通过）时，串口日志里有一行被忽略了：

```
smp: Brought up 1 node, 1 CPU
```

`1 CPU` 不是笔误，是**四个 Cortex-A9 里只起来了 cpu0**。

原因在 `parameter.txt` 的 CMDLINE 里：

```
... dwc_driver=2 maxcpus=1
```

`maxcpus=1` 是内核参数，含义是"最多启用 1 个 CPU"。于是：

| | hi3798mv100（对比机） | RK3188（本机，改之前） |
|---|---|---|
| 核心数 | 4×A7 @1.2GHz | **1×A9** @约1GHz |
| 单核性能 | 较弱 | 较强 |
| 多核总算力 | 4 核 | **1 核** |

单核 A9 打不过四核 A7 是必然的。CWNAS 是典型的多线程/多进程负载
（SMB 会话、索引、Web 后端），只有一个核时所有线程排一队，
表现出来就是"点什么都要等"。

**这一条就是"卡得不行"的首要原因，跟内存、跟 governor 都没关系。**

### 已做的修改

7 个 parameter 文件全部删掉 `maxcpus=1 `（含尾随空格）：

```
parameter.txt  parameter-rescue.txt  parameter-debug.txt
parameter-debug2.txt  parameter-debug3.txt  parameter-diag.txt  parameter-shell.txt
```

每个文件删 1 处，删后全项目 `maxcpus` 计数为 0，新 CMDLINE 已确认：

```
CMDLINE:earlyprintk console=ttyS2,115200 root=/dev/mmcblk1p1 \
rootfstype=ext4 rw rootwait init=/sbin/init \
blkdevparts=mmcblk1:-@24M(rootfs) \
mtdparts=rk29xxnand:0x00008000@0x00002000(boot),-@0x0000A000(rootfs) dwc_driver=2
```

删掉后 CMDLINE 变短，不会顶到 parameter 的长度上限。

## 二、第二个坑：vdd_cpu 被锁在 1.1V，等于把 CPU 钉在 1.0GHz

就算四核起来了，还有一层限制。DTS 里 CPU 供电是这么写的：

```dts
vdd_cpu: DCDC_REG1 {
    regulator-min-microvolt = <1100000>;
    regulator-max-microvolt = <1100000>;   /* min == max，锁死 */
    regulator-name = "vdd_arm";
};
```

而 `rk3188.dtsi` 的 OPP 表是：

| 频率 | 需要电压 | 1.1V 够不够 |
|---|---|---|
| 312 MHz | 875 mV | ✅ |
| 504 MHz | 925 mV | ✅ |
| 600 MHz | 950 mV | ✅ |
| 816 MHz | 975 mV（suspend 用） | ✅ |
| 1008 MHz | 1075 mV | ✅ |
| 1200 MHz | 1150 mV | ❌ |
| 1416 MHz | 1250 mV | ❌ |
| **1608 MHz** | **1350 mV** | ❌ |

`opp-microvolt` 超过 regulator 上限的档位，**cpufreq 在扫描表时会直接丢掉**。
所以哪怕 cpufreq 正常工作，最高也只能到 **1.008GHz**。

### 已做的修改

```dts
/* RK808 DCDC1 硬件范围 712.5mV~1.5V
 * （drivers/regulator/rk808-regulator.c: min_uV=712500, uV_step=12500, n_voltages=64）
 * 1.35V 在能力范围内，放开后 OPP 表 8 档全部可用。 */
vdd_cpu: DCDC_REG1 {
    regulator-min-microvolt = <850000>;
    regulator-max-microvolt = <1400000>;
    regulator-name = "vdd_arm";
};
```

下限取 850mV（低于 OPP 表最低的 875mV，留一点余量），
上限取 1.4V（比 1.6GHz 需要的 1.35V 高一点，不在 OPP 表里实际使用，
只是避免边界判断把 1.35V 判成"超范围"）。**不会真的把 1.4V 加给 CPU。**

## 三、governor 改回 performance（上一轮改反了）

第七十五轮把 `CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y` 是"省电"思路，
和本机实际需求相反。已改回：

```
CONFIG_CPU_FREQ_DEFAULT_GOV_PERFORMANCE=y
# CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL is not set
```

`build.yml` 里的符号守卫同步改成"PERFORMANCE 必须为 y"，
并新增 `CONFIG_CPUFREQ_DT=y` 守卫（没有它根本不会创建 cpufreq 设备）。

### 关于 HZ=100 与 performance 是否矛盾

不矛盾。HZ 管的是"每秒多少次定时器中断"，
performance 管的是"频率降不降"。

HZ 从 300 降到 100 省的是 200 次/秒的中断开销，
而这台机器现在有 4 个核，省下来的中断时间直接变成应用可用的算力；
高性能负载下 CFS 不依赖 tick 做抢占（有 `sched_wakeup` 等事件驱动），
所以 HZ=100 在高负载时**不会**让调度变迟钝。

如果要更激进，可以把 `CONFIG_HZ` 再降到 24（`CONFIG_HZ_24`），
但收益已经很小，且会影响一些 timeout 精度，本轮不动。

## 四、zram：1GB 跑 NAS 的救命项

`rootfs_inner.sh` 新增：

- `/usr/local/sbin/zram-swap.sh`：`modprobe zram num_devices=1`、
  选 `lz4`、`disksize=512M`、`mkswap`、`swapon -p 100`
- `/etc/systemd/system/zram-swap.service`：开机启用
- 开关：`touch /etc/zram.disabled && systemctl disable zram-swap`

为什么用 lz4 不用 zstd：zstd 压缩比高 30% 左右，
但单次压缩延迟是 lz4 的 3~5 倍；swap 是在内存紧张的热路径上，
延迟比压缩比重要。512M 的 zram 在 lz4 下通常能装 1.2~1.5G 数据。

为什么现在敢加：之前只有 1 个核，压缩/解压会跟应用抢 CPU；
四核放开后有余量，拿一点 CPU 换"不卡"是划算的。
如果刷完发现 CPU 占用偏高，把 `/etc/zram.conf` 里 `SIZE=256M` 调小即可。

## 五、还有一个没确诊的：cpufreq-dt 为什么 deferred

所有历史日志里都有：

```
cpufreq-dt: deferred probe pending: (reason unknown)
```

这说明 **cpufreq 从未 probe 成功**，CPU 频率一直由 bootloader 决定，
上层无法调节。已排除的：

- `rockchip,rk3188` 在 `cpufreq-dt-platdev.c` 白名单里（v6.12 第 73 行）✅
- `CONFIG_CPUFREQ_DT=y` / `CONFIG_CPUFREQ_DT_PLATDEV=y` ✅
- `CONFIG_MFD_RK8XX_I2C=y` / `CONFIG_REGULATOR_RK808=y` / `CONFIG_I2C_RK3X=y` ✅
  （**第八十六轮更正**：原来这里写的是 `CONFIG_MFD_RK808=y` 并打了 ✅，
  但 6.12 已经把该符号改名为 `MFD_RK8XX_I2C`，旧写法会被 Kconfig 静默丢弃，
  等于从来没打开过 —— 见本节末尾的结案）
- `&cpu0..cpu3` 都写了 `cpu-supply = <&vdd_cpu>` ✅
- `vcc_sys`、`vcc_io` 都是独立 `regulator-fixed`，无循环依赖 ✅

剩两个可能没排除：

1. **rk808 挂在 i2c1 上没 probe 成功**（日志里完全没有 rk808 的 probe 输出，
   但手头日志多为片段，不能据此断定 i2c1 不通）；
2. **regulator 注册比 cpufreq-dt 晚，且 deferred 重试没命中**。

### 结案（第八十六轮）：符号名过期，驱动根本没编进内核

实机证据（ttl-78 之后）：

```
ls /sys/bus/i2c/drivers/ | grep -i rk      →  空
cat /sys/kernel/debug/devices_deferred     →  只有 cpufreq-dt
zcat /proc/config.gz | grep RK808          →  空
i2cdetect -y -r 1                          →  0x1b 有应答（芯片和总线都正常）
```

也就是说：**i2c1 是通的、PMIC 芯片是活的，但镜子里压根没有 rk8xx-i2c 驱动**。
原因在 `drivers/mfd/Kconfig:1251`：v6.12 把符号改名了

```
config MFD_RK8XX_I2C
        tristate "Rockchip RK805/RK808/RK809/RK816/RK817/RK818 Power Management Chip"
        depends on I2C && OF
        select MFD_RK8XX
```

而 `CONFIG_REGULATOR_RK808` / `CONFIG_COMMON_CLK_RK808` / `CONFIG_RTC_DRV_RK808`
全都 `depends on MFD_RK8XX`。defconfig 里写的是旧名字 `CONFIG_MFD_RK808=y`，
Kconfig 不认识、直接丢弃、构建照常成功 —— 于是三件事同时发生：

- 没有 `pm_power_off` → `reboot: Power off not available: System halted instead`
- 12 路 DCDC/LDO 一个都没注册 → FE2.1 hub 的 3.3V 没打开 → 6 个 USB 口全灭
- `cpufreq-dt` 一直 deferred（等 `vdd_arm`），频率停在 bootloader 设的值

修法：defconfig 换成 `CONFIG_MFD_RK8XX_I2C=y`，并在 CI 里加"符号存活检查"
（defconfig 写了但 `.config` 里没有的符号全部列出来）+ 三个 PMIC 符号硬校验。

**改完还有第二道坎（第八十七轮）**：驱动进去以后，RK808 的 MFD 层 probe 成功
（`/sys/bus/i2c/drivers/rk8xx-i2c/1-001b` 出现软链），但 regulator 子设备失败：

```
rk808-regulator rk808-regulator.1.auto: error -EINVAL: failed to register 2 regulator
rk808-regulator rk808-regulator.1.auto: probe with driver rk808-regulator failed with error -22
```

`2` 是 `rk808_reg[]` 的下标，对应 **DCDC_REG3（vcc_ddr）**。它是固定 1.2V 轨：
`type=VOLTAGE / n_voltages=1 / ops=rk808_switch_ops`，**没有 `list_voltage`**。
DTS 里给它写 `regulator-min-microvolt/max-microvolt = <1200000>` 之后，regulator
core 会去 map 这个电压，找不到可用的 `list_voltage` → `-EINVAL`，整个子设备
probe 中止，12 路轨一个都不注册。上游 `rk3288-evb-rk808.dts` 的 `vcc_ddr` 就
只写 `regulator-always-on` 和名字，没有 min/max。CI 里已加守卫禁止再写。

### 用 `cpufreq-diag.txt` 一次问清楚

纯 ASCII、无 CR、`sh -n` 通过，只读（第 9 步会尝试设 governor）。

```sh
wget -O /tmp/d.sh <你的地址>/cpufreq-diag.txt && sh /tmp/d.sh
```

> 千万别多行粘贴，这台机器的串口/终端会吞换行，
> 挤成一行会报 `syntax error near unexpected token`。一律 wget 后执行。

输出怎么读：

| 段落 | 正常 | 有问题 |
|---|---|---|
| `[1]` online | `0-3` | 仍是 `0` → parameter 没生效 |
| `[2]` Brought up | `4 CPUs` | `1 CPU` → 同上 |
| `[2b]` BogoMIPS | 约 800（≈1.6GHz） | 约 500 → 只跑到 1GHz |
| `[3]` cpufreq dirs | `cpu0/cpufreq` … `cpu3/cpufreq` | `NONE` → cpufreq 没起来 |
| `[5]` vdd_arm | `= 1100000 uV`（旧镜像锁死值） | 完全没有 → rk808 没 probe |
| `[6]` rk808 | `rk808 present at 1-001b` | `NOT at 1-001b` → i2c1 通信问题 |
| `[7]` deferred | 空 | 有 `cpufreq-dt` → 仍在 defer |

**判读逻辑**：如果 `[5]` 里有 `vdd_arm`，说明 rk808 是好的，
cpufreq 的 defer 另有原因（大概率是时序），新镜像里有 4 核兜底；
如果 `[5]` 里没有 `vdd_arm`，那问题在 i2c1，需要单独查
`i2cdetect -y 1` 和 `dmesg | grep -i rk808`。

## 六、刷这一版之后应当看到

```sh
# 1. 四个核都在
cat /sys/devices/system/cpu/online          # 0-3
nproc                                        # 4
dmesg | grep "Brought up"                    # 4 CPUs

# 2. 频率能爬满（前提 cpufreq 这次起来了）
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies
# 312000 504000 600000 816000 1008000 1200000 1416000 1608000
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq   # 负载下应到 1608000
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor   # performance

# 3. 电压跟着上了（rk808 通的话）
cat /sys/class/regulator/regulator.*/name | grep -n arm
# 对应 vdd_arm 的 microvolts 应在 1150000~1350000 之间变动

# 4. zram 在跑
zramctl
swapon --show

# 5. 温度别爆（A9 满频发热不小，散热片还在的话）
cat /sys/class/thermal/thermal_zone*/temp

# 6. 实测负载下的表现
uptime
free -m
```

## 七、如果四核起来了还是慢

按可能性排序：

1. **cpufreq 仍 deferred** → 频率还在 bootloader 定的档位。
   跑 `cpufreq-diag.txt` 的 `[7]`，把 `devices_deferred` 内容发我。
2. **内存真的不够** → `free -m` 看 available。
   1GB 跑 CWNAS + 索引，掉到 100MB 以下就是硬瓶颈，
   再加 zram 也只能缓解。可考虑关掉不用的 CWNAS 模块。
3. **eMMC 是瓶颈** → `iostat -x 1` 看 `%util` 长期 90%+ 就是存储卡住了。
   RK3188 的 eMMC 是 HS200 单通道，随机小 IO 很弱，
   NAS 场景下这个可能比 CPU 更致命。
4. **网络限速在 100M** → RTL8201FN 是百兆 PHY，物理上限 11.8MB/s。
   如果用户体感是"传文件慢"而不是"点界面慢"，那是百兆网口的锅，
   CPU 再快也突破不了。要靠 USB 千兆网卡（`RTL8152B`，驱动已编入 `=m`）。

## 八、本轮改动清单

| 文件 | 改动 |
|---|---|
| `parameter.txt` 等 7 个 | 删 `maxcpus=1 ` |
| `dts/rk3188-adesk-std.dts` | `vdd_cpu` 电压 1.1V/1.1V → 850mV/1.4V，附 OPP 对照注释 |
| `configs/rk3188_defconfig` | governor schedutil → performance |
| `build.yml` | 符号守卫反转 PERFORMANCE 要求，新增 `CPUFREQ_DT=y` 守卫 |
| `lib/rootfs_inner.sh` | 新增 zram-swap.sh + zram-swap.service |
| `cpufreq-diag.txt` | 新增，10 段诊断脚本 |

## 一句话

**四核只起一核（`maxcpus=1`）是"卡"的主因，电压锁死 1.1V 是第二层天花板，
两个都拆掉，governor 改 performance，再用 zram 兜住 1GB 内存——
这次不是"省"，是把这台机器本来就有的算力全放出来。**

---

# 第八十一轮：网口回归修复（灯全灭 / DHCP 拿不到地址）

## 症状

`rk3188-linux-builder-main` 编出来的镜像刷进去后：RJ45 指示灯不亮、`carrier=0`、
`BMSR` 里没有 link、`dhclient` 一个包都发不出去、强制 `100baseTx-FD/10baseT` 也没用。
同一块板子刷 `rk3188-linux-fix` 那份（ttl-74 血统）是通的。

## 根因一：PHY 在"没有 REF_CLK"的时刻被写了 bit12=1（内核侧）

`RMSR`（Page7 Reg0x10）的 `bit12=1` 意思是"PHY 从 MAC 收 50MHz REF_CLK"。
这块板子的 MAC 侧时钟由 `arc_emac_open()` 置 `R_CTRL.EN_MASK` 之后才输出，
而 `.config_init` 挂在 `phy_probe()` / `phy_init_hw()` 上，发生在 `arc_emac_open()` **之前**。

于是：probe 时把 PHY 切成"从属"，PHY 就进入"等一个还不存在的时钟"的状态，
RMII 接收侧锁死。之后 MAC 时钟起来了、即使把同一个 `0x1F4A` 再写十遍，
链路也不回来 —— 第七十九、八十轮的 5 次写入全部读回 `0x1f4a`，依然灯灭。
只有 **BMCR bit15 软复位**能把 PHY 从这个状态里解出来。

而 `reboot` 不掉 3.3V，PHY 的 page7 内容跨软重启存活，所以"一次写歪就永远坏"。

**为什么 ttl-74 那份是通的？** 它的内核同样在 probe 写了一次，但那份 rootfs 里
`emac-netd.sh` 还有 `phy_tune()`：每轮用 `mdio-scan` 读回 RMSR，不是 `0x1F4A` 就补写。
真正生效的那次写入发生在 `ip link up` **之后**，是用户态写的。第七十九轮把这段删掉，
等于删掉了唯一起作用的那次写入，只留下有害的那次。

## 根因二：守护脚本在 28 秒时把还在自协商的链路按下去（rootfs 侧）

第八十轮的守护逻辑：`ip link up` → 等 20s → 再等 8s → 还没有 carrier 就
`ip link down` + `up`。而本板实测 carrier 要 **30s 上下**才起来（ttl-74 是 38.5s）。
等于每次冷启动都必然触发一次"把正在协商的链路打断"，而当时内核 `rmii_mode=7`
只在 probe 写过一次、没有第二次机会。

## 修法

| 侧 | 改动 | 一句话理由 |
|---|---|---|
| 内核 | 默认 `rmii_mode=4`：`.config_init` 一个字都不写；`.config_aneg`（每次 `ip link up`，EMAC 已使能）先 BMCR 复位、再写 `0x1F4A` | 把写入挪到"时钟已经出来"之后，并用复位清掉继承的坏状态 |
| 内核 | `.read_status` 只做看门狗：链路 25s 不回来就重新武装 + 再写一次；**删除"回退 0x0FFA"** | `0x0FFA` 是 50%~85% 丢包的坏档位，回退等于自废网口 |
| rootfs | 恢复 `mdio-scan` 与 `phy_tune()`/`phy_force()`（`PHY_FALLBACK=1`） | 内核写成功时读回即返回、零成本；没写成时兜住 |
| rootfs | 开机等 carrier 改 `BOOT_WAIT=45s`，删掉"8 秒就 down/up"；运行期只在连续断链 `DOWN_RECOVER_SEC=60s` 后动手，且动手前先复位+重写 | 别打断自协商；动手时保证不会停在坏档位 |
| rootfs | 恢复 `set_mac` 兜底（`MAC_ADDR`），DTS 生效时直接返回 | 防 DTB 换掉后 MAC 变成随机地址 |
| CI | 守卫改成默认值 4 + "probe 不写"分支 + rootfs 三项兜底件检查 | 缺一个就编译失败，不产出"只有一条路"的镜像 |

## 刷机后怎么确认

```sh
dmesg | grep -E "RTL8201F (RMSR|rmii)"
# 期望两行，顺序如下：
#   RTL8201F rmii: mode 4, deferred until EMAC is up
#   RTL8201F RMSR -> 0x1f4a (config_aneg (EMAC up))

cat /sys/class/net/eth0/{carrier,speed,duplex}
ip -4 -br addr show eth0
ping -c 100 -i 0.05 -q 192.168.0.254
```

## 不想刷机、在设备上快速 A/B

```sh
cat /sys/module/realtek/parameters/rmii_mode
echo 4 > /sys/module/realtek/parameters/rmii_mode     # 默认：aneg 时先复位再写
echo 5 > /sys/module/realtek/parameters/rmii_mode     # 晚 8 秒（最接近老用户态）
ip link set eth0 down && sleep 1 && ip link set eth0 up
sleep 40; cat /sys/class/net/eth0/carrier; dmesg | tail -20
```

如果某个模式还不起链路，先 `mdio-scan set 0 0x00 0x8000`（BMCR 复位）再试 —— 这能证明
"PHY 是被上一个坏状态锁住了"，而不是新值本身不对。

---

# 第八十二轮：网口收敛为标准「DTB + 驱动」

## 为什么改

第八十一轮为了保险，在内核写 RMSR 之外又保留了用户态兜底（镜像里的 `mdio-scan`
+ `emac-netd.sh` 的 `phy_tune()` / `phy_force()`）。功能上是通的，但形态不像普通盒子：
rootfs 要带 python3、27KB base64 工具，还要在驱动持有 mdio-gpio 的时候直写 `/dev/mem` 抢总线。
这一轮把这层拿掉，只留「DTS 属性 + `realtek.c`」一条路。

## 拿掉兜底之后，原来靠它兜的两件事谁来兜

| 原兜底的职责 | 现在由谁承担 |
|---|---|
| EMAC 起来之后再写一次 RMSR | `.config_aneg`：每次 `ip link up`（`phy_start_aneg()`）都跑，此刻 `R_CTRL.EN_MASK` 已置位、50MHz 已输出 |
| 被 PHY 复位冲回 `0x0FFA` 后补写 | 同上（每次 up 必写一次）+ `.read_status` 看门狗（链路一直不起来时 25s 起翻倍重写，600s 封顶） |
| warm reboot 继承坏状态 | `.config_aneg` 里写之前先 BMCR 复位，每次 up 都从干净状态开始 |
| 固定 MAC | DTS 的 `local-mac-address`（`of_get_ethdev_address()` 唯一来源），`build.yml` 的 `eth_mac` 输入负责逐台替换 |

## 改动清单

| 文件 | 改动 |
|---|---|
| `kernel/patches/apply_realtek_rmii.py` | 重写为单一正确路径：默认 `rmii_mode=0`（每次 aneg 先复位再写）；`.config_init` 只打日志；`.read_status` 看门狗退避 25→600s；只留 0/1/2 三个模式做现场 A/B |
| `rootfs/rootfs_inner.sh` | 删掉 `mdio-scan` 安装块、`PHY_FALLBACK`、`phy_tune()`/`phy_force()`、`set_mac()`/`MAC_ADDR`；`emac-netd.sh` 只做 modprobe / 拉起 eth0 / IP / DNS / 长断链重启；python3 注释改为「与网口无关」 |
| `.github/workflows/build.yml` | 守卫改为：`rmii_mode` 存在、probe 不写、`config_aneg` 里有 BMCR 复位；rootfs 反向守卫：出现 `MDIOSCAN_B64` / `phy_tune` / `phy_force` / `PHY_FALLBACK` 就让 CI 失败 |
| `kernel/dts/rk3188-adesk-std.dts` | 只改注释：写明写入时机在 `.config_aneg` |
| `README.md` / `docs/00-网口速查.md` / `docs/README-内核固化方案.md` / `docs/文件归位清单.md` | 统一改为「DTB + 驱动」叙述，删掉兜底相关内容 |

## 刷机后的期望输出

```sh
dmesg | grep RTL8201F
#  RTL8201F rmii: DT opt-in, RMSR deferred until EMAC is up (mode 0)   ← probe 不写
#  RTL8201F RMSR -> 0x1f4a (config_aneg (EMAC up))                     ← up 之后写

cat /sys/class/net/eth0/{carrier,speed,duplex}    # 1 / 100 / full
ls /usr/local/bin/mdio-scan                       # 应该不存在
```

若 `dmesg` 里出现 `no realtek,rmii-slave, straps kept`，说明 DTB 没带上那两个属性
（`build.yml` 在 `rockchip/${BOARD}.dtb` 之后可以用 `dtc -I dtb -O dts` 反查确认）。

## 现场 A/B（仍然不需要 python）

```sh
echo 1 > /sys/module/realtek/parameters/rmii_mode   # 只写不复位
echo 2 > /sys/module/realtek/parameters/rmii_mode   # up 之后约 8s 再写
ip link set eth0 down && sleep 1 && ip link set eth0 up
```

三个值都只改「什么时候写」，写的内容永远是 DTS 决定的 `0x1F4A`。

---

# 第八十三轮：修「灯全灭、只有 MAC 没有 IP」

## 现象

刷第八十二轮镜像后：RJ45 指示灯一个都不亮，`ip a` 能看到 `eth0` 但只有 MAC、没有 IP。
这说明驱动已经把 `eth0` 注册起来了（MAC 来自 DTB 的 `local-mac-address`），
但 PHY 侧完全没有链路——carrier 恒 0，`emac-netd.sh` 因此不会去发 DHCP。

## 与能通镜像的对照

| | `rk3188-linux-fix`（能通） | 第八十二轮（不通） |
|---|---|---|
| RMSR 写入时机 | probe ≈8.2s，写一次 | 每次 `.config_aneg`，写前 BMCR 复位 |
| 写后有没有人再核对 | **有**：`phy_tune()` 每轮读 `page7/0x10`，不是 `0x1F4A` 就补写 | 没有，靠 25s 起翻倍的看门狗 |
| 页恢复 | `mdio-scan page 0` 显式收尾 | 依赖 `phy_write_paged()` 的自动 restore |

## 三个可能的机制（都指向「值没在」）

1. **单次写入被冲掉**：RTL8201F 在自协商推进过程中按 strap 默认值重建 page 7，
   写完一次之后又被改回 `0x0FFA`；
2. **复位把值清掉**：`BMCR=0x8000` 让 page 7 回到 `0x0FFA`，紧跟其后的写入落在
   PHY 初始化过程中，被静默丢弃；
3. **页没恢复**：若写完之后 PHY 停在 page 7，接下来 `genphy_config_aneg()` 的
   `BMCR/ADVERTISE` 全部写进了 page 7 —— 自协商根本没跑起来，灯自然全灭。

三种情况的表现完全一样，这也是为什么必须让驱动把「写完之后到底怎样」打进 dmesg。

## 这一轮改了什么（3 个文件）

| 文件 | 改动 |
|---|---|
| `kernel/patches/apply_realtek_rmii.py` | 重写：`.config_init` 恢复 probe 写；`.config_aneg` 写但不复位；`.read_status` 每秒读回核对、漂移即补写；页访问改手工 `0x1f` 选页并显式恢复 0，**不再用 `phy_write_paged()`**；新增 `rmii_val` 逃生口；默认 `rmii_mode=0` |
| `.github/workflows/build.yml` | 守卫改成第 83 轮口径：三个编程点缺一不可、必须手工选页、禁止 `phy_write_paged()`、复位只能出现在 `mode==1` 分支、`rmii_val` 必须在；共 17 条 |
| `docs/00-网口速查.md`、`README.md`、`docs/README-内核固化方案.md`、`docs/文件归位清单.md` | 叙述改为「值必须一直在」，补第八十二轮失败原因与 `rmii_val` 逃生口 |

未改：DTS（属性值一个字节没动）、`rootfs/rootfs_inner.sh`（仍是纯链路 + IP）、
`defconfig`、`parameter*.txt`。

## 刷完先看这三行

```sh
dmesg | grep RTL8201F | head -6
```

期望：

```
RTL8201F RMSR 0x0ffa -> 0x1f4a (page 0, probe)
RTL8201F RMSR 0x1f4a -> 0x1f4a (page 0, config_aneg)
RTL8201F link up: 100 Mbps full duplex, RMSR=0x1f4a, 0 rewrite(s)
```

三种异常各对应一个方向：

- 出现 `no realtek,rmii-slave, straps kept` → DTB 属性没进内核，现场用
  `echo 0x1F4A > /sys/module/realtek/parameters/rmii_val` 先验证硬件，再回头修 DTB；
- 出现 `RMSR drifted to 0x0ffa, rewrote 0x1f4a (t=Ns)` → 值确实被 PHY 冲掉，
  第八十二轮那种单次写必然失败，这一轮的每秒核对正是为它准备的；
- 出现 `(page N, ...)` 里 **N 不是 0** → 选页泄漏，`genphy_config_aneg()` 写到了错误页。

## 现场 A/B（仍然不刷机）

```sh
ls /sys/module/realtek/parameters/
# rmii_drift  rmii_mode  rmii_val
echo 3 > /sys/module/realtek/parameters/rmii_mode   # 只靠每秒核对
echo 2 > /sys/module/realtek/parameters/rmii_mode   # probe 不写，up 后 8s 写
echo 1 > /sys/module/realtek/parameters/rmii_mode   # 写前先复位（第八十二轮的形状）
echo 0 > /sys/module/realtek/parameters/rmii_mode   # 默认
ip link set eth0 down && sleep 1 && ip link set eth0 up
```

## 第八十三轮（续）：ttl-77 把矛头指向 BMCR 复位

`ttl-77.txt` 是第八十二轮镜像的串口实录，13 行 `dmesg | grep -i rtl8201f`：

```
[ 8.301] RTL8201F rmii: DT opt-in, RMSR deferred until EMAC is up (mode 0)
[ 8.304] rockchip_emac 10204000.ethernet: connected to RTL8201F Fast Ethernet phy with id 0x1cc816
[ 8.563] RTL8201F RMSR -> 0x1f4a (config_aneg (EMAC up))
[33.529] RTL8201F rmii: no link for 25s, re-programming (next retry in 50s)
[55.831] RTL8201F RMSR -> 0x1f4a (config_aneg (EMAC up))
[106.809] no link for 50s  -> [141.142] RMSR -> 0x1f4a
[244.089] no link for 100s -> [260.322] RMSR -> 0x1f4a
[467.289] no link for 200s -> [527.511] RMSR -> 0x1f4a
```

读出来的事实：

| 怀疑点 | 结论 |
|---|---|
| DTB 属性没进内核 | 排除，是 `DT opt-in` |
| 写入失败 / 页不对 | 排除，每次都是 `RMSR -> 0x1f4a`，无 readback 警告 |
| 写得太早（probe 阶段没时钟） | 排除，最早一次写入在 8.563s（`ip link up` 之后） |
| 写得太晚 / 只写一次 | 排除，33.5s 起又写了 4 次，间隔递增 |
| 值被 PHY 冲回 0x0FFA | 无证据，每次读回都是 0x1f4a |

值对、ANEG 重启了 5 次、链路 8 分钟没起来 —— 与能通镜像唯一的差别就是
**第八十二轮每次写之前多做了一次 BMCR 软复位**。

所以这轮再收紧两点（都在 `apply_realtek_rmii.py` 里）：

1. `.config_aneg` 改成「读回已经对就不重写」，只在不对时补写；
2. `.read_status` 在链路没起来的**前 120 秒，每 5 秒无条件刷新一次** RMSR——
   万一 PHY 已经把接收侧 latch 住，只有"之后再写一次"能把它拉回来，
   而这个写入不能依赖"寄存器漂移"这个条件；
3. `.config_init` 额外打印 `phy-mode iface N`（`4` = `PHY_INTERFACE_MODE_RMII`），
   用来确认 DTB 的 `phy-mode` 真的落到驱动里。

刷完的期望：`RTL8201F rmii: phy-mode iface 4, target RMSR 0x1f4a` → `probe` →
`refresh`×N → `link up: 100 Mbps full duplex`。若 `iface` 不是 4，问题在 DTB 的
`phy-mode`，与 PHY 寄存器无关。

### 第八十三轮（再收紧）：默认只写一次

`ethtool eth0` 在同一台机器上给出：`Advertised link modes` 全都有、`Advertised auto-negotiation: Yes`、
`Link detected: no`。说明 `BMCR/ADVERTISE` 确实落在 page 0（没有选页泄漏）、自协商在跑，
但 PHY 侧没有链路 —— 与上面的 BMCR 复位结论一致。

因此默认模式改为**只在 probe 写一次，之后只读不写**（等于能通镜像的形状），
其余动作全部收进 `rmii_mode` 旋钮：

| rmii_mode | 行为 |
|---|---|
| 0（默认） | probe 写一次，之后只观察（每秒读回 + 前 60s 每 10s 打 BMCR/BMSR/RMSR） |
| 1 | 0 + 每次 up 读回不对才补写 |
| 2 | 1 + 链路没起来的前 120s 每 5s 无条件刷新 |
| 3 | 0 + up 写前 BMCR 复位（第八十二轮形状，已知会死，保留作反证） |

**刷完请拔 DC 电源冷启动 10 秒再上电**（`reboot` 不掉 3.3V，PHY 的 latch 状态会跨软重启存活）。

### 第八十三轮（收尾）：默认改回 mode 1

实机 one loop 证据：`ip link set eth0 down/up` 后 dmesg 出现

```
eth0: Link is Down
RTL8201F RMSR drifted to 0x0ffa (want 0x1f4a, t=1s), mode 0 leaves it alone
RTL8201F link up: 100 Mbps full duplex, RMSR=0x0ffa
```

即：PHY 在 ifdown 时被复位并按 strap 重装，page7 的 `0x1f4a` 丢了；链路仍然起得来
（所以 `carrier=1`、`Link detected: yes` 看着一切正常），但采样点退回 15，错帧多。

因此默认 `rmii_mode` 从 0 改为 **1**：probe 写一次 + 每次 up 读回不对补写一次，仍不做任何复位。
`rmii_mode=0` 保留给"只冷启动、不 ifdown"的场景；2/3 不变。

### 第八十四轮（更正）：第八十二版其实能用，灯全灭是链路伙伴卡住

实测：`第82轮-dtb+驱动` 那一版**可以正常上网**。此前"灯全灭、只有 MAC 没有 IP"的场景，
换网线、换路由器网口后恢复；换回原网线/原网口又不通；**重启路由器后正常**。

因此更正两条早先结论：

1. "BMCR 软复位是元凶"**不成立**（未证实）——第 82 版带着复位也能用；
2. 那次故障的真因是**链路伙伴（路由器/光猫端口）没有重新跑自协商**，与本驱动无关。

保留的改动仍有两个独立理由，与上述结论无关：

- `ip link set eth0 down/up` 会让 PHY 复位并按 strap 重装，`page7` 的 `0x1f4a` 丢失
  （dmesg 实测 `RMSR drifted to 0x0ffa ... t=1s`），所以 `.config_aneg` 需要按需补写；
- 默认路径不做复位，纯粹是"没必要 + 理论风险"，不是修 bug。

现场遇到灯全灭，按 `ethtool -r eth0` → 拔插网线 → 换口/换线 → 重启路由器 的顺序处理。

### 第八十五轮：按盒子 Linux 的常规做法合规化

这一轮**不改任何硬件行为**，只把工程形态对齐常规盒子/发行版构建：

| # | 之前 | 现在 |
|---|---|---|
| 1 | `kernel/patches/apply_realtek_rmii.py`（497 行文本注入） | `kernel/patches/0001-net-phy-realtek-rtl8201f-rmii.patch`，`patch -p1` 应用；`0002-*.patch` 带 binding 文档 |
| 2 | `make rockchip/${BOARD}.dtb` 单独编，`make dtbs` 不认识它 | 往 `arch/${ARCH}/boot/dts/rockchip/Makefile` 追加 `dtb-$(CONFIG_ARCH_ROCKCHIP) += ${BOARD}.dtb`，`make dtbs` 自动包含 |
| 3 | `.config` 用 `sed -i` 改文本兜底 | 统一 `scripts/config --enable` + `olddefconfig`，依赖交给 Kconfig 算 |

补丁是对 `linux-${KERNEL_VERSION}` 生成的，先 `--dry-run`，打不上直接红。

现场行为与第八十四轮完全一致：probe 写一次 `0x1F4A`、每次 up 读回不对补写一次、
不做 BMCR 复位、`rmii_mode` / `rmii_val` 两个旋钮照旧。
