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
| `kernel/patches/apply_realtek_rmii.py` | 给 `drivers/net/phy/realtek.c` 注入 `rtl8201f_rmii_config_init()`，把 DTS 里声明的档位写成帧动作。幂等，锚点缺失即失败 |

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

## 网口方案（第七十九轮定案）

**只留一条路：DTS 声明 + 内核执行。**

1. `kernel/dts` 里 `phy0` 写 `realtek,rmii-slave`、`realtek,rmii-rx-offset = <4>`，`&emac` 写 `local-mac-address`。
2. `kernel/patches/apply_realtek_rmii.py` 往 `realtek.c` 注入 `rtl8201f_rmii_config_init()`，在 `.config_init` 阶段把 RMSR 写成 `0x1F4A`（RMII 从属 + rx_offset 4），并把 MAC 交给内核。
3. rootfs 里**不再有** python 版 `mdio-scan`、**不再有** PHY 寄存器写入、**不再有** ping 探测和 `ip link down/up`。`emac-net.service` 只负责 modprobe + 拉起链路 + DHCP/静态 IP + DNS。

为什么砍掉运行时那套：`ip link set eth0 down/up` 会让 EMAC 重新 open、PHY 复位，把内核刚写好的 `0x1F4A` 打回默认 `0x0FFA`，而默认值在这块板上就是丢包 50%~85% 的坏状态。守护在 NAS 满载时靠 ping 超时误判，就会周期性地把自己修好的网口打坏。实机 `dmesg` 里 `RTL8201F RMSR` 只有开机一条，已经验证内核侧稳定生效。

---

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
