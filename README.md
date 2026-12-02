# RK3188 瘦终端 Linux 移植（aDesk-STD-200H-s）

把一台杂牌 RK3188 瘦终端刷成能跑 CWNAS 的 Ubuntu 22.04 系统：
内核 6.12.116 armhf + Ubuntu Base 22.04 armhf + GitHub Actions 在线构建。

---

## 现在从哪看

| 你想做什么 | 看这里 |
|---|---|
| **直接刷机** | `fix/` 整个目录推到仓库，跑 Actions，产物里有 `boot.img` / `rootfs.img` / `parameter.txt` |
| **网口不通** | `fix/00-网口速查.md`（四步救急 + 判据） |
| **刷完机验收** | `fix/net-verify.txt`（网口）、`fix/cpufreq-diag.txt`（CPU 四核与频率） |
| **搞不清每个文件放哪** | `fix/文件归位清单.md` |
| **想读完整推导过程** | `fix/README-部署说明.md`（七十六轮，138KB） |
| **想找早期调试脚本** | `archive/INDEX.md` |

---

## 目录结构

```
.
├── fix/            构建工程本体 —— 打包成 zip 推仓库，就是它
│   ├── build.yml            GitHub Actions 工作流（9 个 step）
│   ├── build_rootfs.sh      rootfs 构建入口（薄壳）
│   ├── kernel/              内核侧：配置 / 设备树 / 驱动补丁
│   ├── rootfs/              rootfs 侧：构建核心 + chroot 内脚本
│   ├── flash/               刷机参数 parameter*.txt
│   ├── tools/               构建与排查工具
│   └── docs/                说明文档
├── docs/           方案对比与早期诊断报告
├── archive/        历史调试物，不进构建，仅备查（见 archive/INDEX.md）
├── .src/           内核源码片段副本，用于查证驱动行为，不参与构建
└── rk3188-linux-fix.zip    上面 fix/ 的打包产物
```

---

## `fix/` 里有什么

第七十九轮按"内核侧 / rootfs 侧 / 刷机侧 / 工具 / 文档"重组，一层一个目录，改哪层就只开那个目录。

**入口（仓库根）**

| 文件 | 作用 |
|---|---|
| `build.yml` | GitHub Actions 主流程：取内核 → 配置 → 打补丁 → 编内核 → 做 boot.img → 做 rootfs.img → 自检 → 归档 |
| `build_rootfs.sh` | rootfs 构建入口，`source rootfs/common.sh` 后调 `main` |

**内核侧 `kernel/`**

| 文件 | 作用 |
|---|---|
| `kernel/configs/rk3188_defconfig` | 内核配置。`HZ=100`、`JUMP_LABEL`、`governor=performance`、`SMP`、`NR_CPUS=4` 都有守卫校验 |
| `kernel/dts/rk3188-adesk-std.dts` | **网口的唯一真源**：`realtek,rmii-slave` + `realtek,rmii-rx-offset = <4>` 声明 PHY 档位，`local-mac-address` 给固定 MAC，`vdd_cpu` 给满频电压范围 |
| `kernel/patches/0001-net-phy-realtek-rtl8201f-rmii.patch` | 标准统一 diff：给 `drivers/net/phy/realtek.c` 加 RTL8201F 的三个钩子，把 DTS 声明的档位翻成寄存器写。`patch -p1` 应用，打不上即失败 |
| `kernel/patches/0002-dt-bindings-realtek-rtl8201f-rmii.patch` | 上面两个属性的 binding 文档（`Documentation/devicetree/bindings/net/`） |

**rootfs 侧 `rootfs/`**

| 文件 | 作用 |
|---|---|
| `rootfs/common.sh` | 构建核心：下载 Ubuntu Base → 解压 → 挂 chroot → 调 `rootfs_inner.sh` → 审计 |
| `rootfs/rootfs_inner.sh` | chroot 内脚本（822 行）。用户、服务、网络起链、zram、瘦身全在这里 |

**刷机侧 `flash/`**

| 文件 | 作用 |
|---|---|
| `flash/parameter.txt` | **主刷**，`init=/sbin/init` |
| `flash/parameter-rescue.txt` | 救援，多一个 `initrd=`，配 `boot-rescue.img` |
| `flash/parameter-shell.txt` | 进 `#` shell 救砖 |
| `flash/parameter-debug.txt` | 最全调试日志 |

**工具 `tools/`**

| 文件 | 作用 |
|---|---|
| `tools/mdio_scan.py` | 用户态 MDIO 工具（779 行）。**仅离线排查用，不再打进镜像** |
| `tools/mkinitramfs.py` | 造/校验 newc cpio+gzip，用于救援 initramfs |
| `tools/inspect_rk_img.sh` | 镜像体检：查 `ANDROID!` 头、CMDLINE、分区 |

**文档 `docs/`**

| 文件 | 作用 |
|---|---|
| `docs/00-网口速查.md` | 网口救急四步 + 判据 |
| `docs/README-内核固化方案.md` | 为什么纯 DTS 写不了 RMSR、内核同款范式、三方案对比 |
| `docs/README-部署说明.md` | 七十六轮完整推导 |
| `docs/文件归位清单.md` | 每个文件在仓库里的位置（第七十九轮新版） |
| `docs/net-verify.txt` | 设备上跑：网口五项验收 |
| `docs/cpufreq-diag.txt` | 设备上跑：CPU 十段诊断 |

---

## 网口方案（DTB + 驱动，probe 写一次 + up 按需补写，不复位）

**网口只由两样东西决定：DTS 的属性、驱动在 bring-up 时的动作。rootfs 不碰 PHY。**

1. **DTB**：`phy0` 写 `realtek,rmii-slave`、`realtek,rmii-rx-offset = <4>`；`&emac` 写
   `phy-mode = "rmii"`、`phy = <&phy0>`、`local-mac-address`。RMII 时钟方向、采样相位、
   MAC 地址全部来自这里。
2. **驱动**：`kernel/patches/0001-*.patch` 打进 `realtek.c`（`patch -p1`），只挂 RTL8201F 那一条：
   - `.config_init`（probe ≈8.2s）写一次 `0x1F4A` 并读回校验；
   - `.config_aneg`（每次 `ip link up`）**默认读回不是 `0x1F4A` 就补写一次**（本板 ifdown 会把
     page7 复位回 strap `0x0FFA`，实机 dmesg 已见 `drifted ... t=1s`），然后 `genphy_config_aneg()`；
   - `.read_status` 每秒读回**只观察**，漂移只记一行日志；前 60s 每 10s 打一行 `BMCR/BMSR/RMSR`。
3. **rootfs**：`emac-net.service` 只做 modprobe、拉起 eth0、DHCP/静态 IP、DNS，
   以及长断链后重启一次链路。没有 `mdio-scan`、没有 `phy_tune`、不需要 python3。

为什么不是"写一次"：第八十二轮的串口实录（ttl-77）显示写入全部成功、读回都是 `0x1f4a`、
ANEG 重启 5 次，链路 8 分钟没起来 —— 与能通镜像唯一的差别就是**写之前多做了一次 BMCR 软复位**。
REF_CLK 已经在跑时复位 PHY，RMII 接收侧会按复位那一刻重新 latch，之后寄存器读回对、通路还是错的。
所以默认路径一次复位都不能有；驱动改成"probe 写 + up 按需补写 + 前两分钟每 5s 无条件刷新"，
这就是原来用户态 `phy_tune()` 干的事，现在全在驱动里，rootfs 依旧干净。

现场手段（不刷机）：`/sys/module/realtek/parameters/` 下 `rmii_mode`
（0 = 只 probe 写一次；1 = +up 按需补写，默认；2 = +前 120s 每 5s 刷新；3 = +复位，仅对照）、
`rmii_val`（绕开 DTB 直接给值，验证 DTB 属性是否生效）。
细节见 `docs/00-网口速查.md`。

## 几条踩过的坑（刷机前值得看）

1. **console 是 `ttyS2`，不是 `ttyS0`**。日志与源码反复证明过，别再改。
2. **`maxcpus=1` 已经全部删掉**。早期为了缩小启动面加进去，代价是四核只起一核，跑 NAS 卡到不可用。
3. **`arc_emac` 必须留 `=m`**。改成 `=y` 会回到 PID1 枚举 unit 阶段硬卡死 4~6 秒。
4. **不要用 `dhclient -t <秒>`**。那是 dhcpcd 的参数，ISC 版会直接退出。正确是 `dhclient -4 -1 -q eth0`。
5. **别多行粘贴脚本**。这台机器的终端会吞换行，挤成一行必然报语法错。一律 `wget` 后执行。
6. **网口物理上限 11.8MB/s**。RTL8201FN 是百兆 PHY，传文件慢是物理限制，CPU 再快也突破不了。

---

## 硬件事实

| 项 | 值 |
|---|---|
| SoC | RK3188，4×Cortex-A9 r3p0 |
| 内存 | 1GB DDR3 |
| 存储 | eMMC `mmcblk1` 3.69GiB，**无 SD 槽** |
| 电源管理 | RK808-B（i2c1 @0x1b） |
| HDMI | MS7210（`No available vop found`，暂未驱动） |
| 音频 | ES8316（`ASoC error -6`，暂未驱动） |
| 网口 | RTL8201FN 百兆，RMII **从属模式** |
| 串口 | `ttyS2`，115200 8N1 |

> （注：部分内容由豆包 AI 生成）
