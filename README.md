# RK3188 瘦终端 Linux 移植（aDesk-STD-200H-s / WI3310A_V20）

把一台 Lenovo 杂牌 RK3188 瘦终端刷成能跑 CWNAS 的 Ubuntu 22.04 系统：
内核 **6.12.116 armhf** + Ubuntu Base 22.04 armhf + GitHub Actions 在线构建。

**设计原则**：板级差异全部落在 **DTS**，需要驱动配合的落在 **`kernel/patches/`**，**rootfs 里不写任何硬件相关脚本**。

---

## 先看哪里

| 想做什么 | 看这里 |
|---|---|
| 换一块 RK3188 板 / 重新移植 | `docs/移植指南.md`（唯一需要读的文档） |
| 查某个老问题的结论 | `docs/问题档案.md`（现象 → 证据 → 结论 → 修法） |
| 对照原厂 Android 固件怎么跑的 | `docs/原厂固件对照.md`（本次上传的 ttl 跑马逐条解读） |
| 早期 1~76 轮的完整推导 | `docs/历史/部署推导-1至76轮.md` |
| 直接刷机 | 把整个仓库推上去跑 Actions，产物里有 `boot.img` / `rootfs.img` / `parameter.txt` |
| 救砖进 shell | 刷 `parameter-shell.txt`（`init=/bin/sh`） |

---

## 目录结构（第 94 轮整理后）

```
.
├── .github/workflows/build.yml   Actions 主流程（取内核 → 打补丁 → 编内核 → boot.img → rootfs.img → 自检）
├── build_rootfs.sh               rootfs 构建入口（薄壳，调 rootfs/common.sh）
├── kernel/
│   ├── configs/rk3188_defconfig  内核配置（HZ=100、SMP 四核、governor=performance…）
│   ├── dts/rk3188-adesk-std.dts  板级 DTS（唯一真源）
│   └── patches/                  3 个补丁，见下表
├── rootfs/
│   ├── common.sh                 下载 Ubuntu Base → chroot → 审计
│   └── rootfs_inner.sh           chroot 内脚本（用户、服务、网络、zram、瘦身）
├── flash/
│   ├── parameter.txt             主刷 cmdline（唯一来源）
│   └── parameter-shell.txt       救砖（init=/bin/sh）
├── tools/
│   ├── mkinitramfs.py            造/校验 newc cpio+gzip（救援 initramfs）
│   └── inspect_rk_img.sh         镜像体检（ANDROID! 头、CMDLINE、分区）
└── docs/
    ├── 移植指南.md
    ├── 问题档案.md
    ├── 原厂固件对照.md
    ├── 参考/                      PCB 标注图、RK808 引脚参考图
    └── 历史/                      1~76 轮推导（不进构建）
```

---

## 三个补丁

| 文件 | 内容 |
|---|---|
| `0001-net-rk3188-emac.patch` | RTL8201F 的 RMII 主从 + rx 相位（DT 驱动，probe 写一次 / up 按需补写，**不做 BMCR 复位**）+ binding + `arc_emac` 断链日志修正 |
| `0002-mfd-rk8xx-poweroff-and-powerkey-gate.patch` | rk8xx 注册真正的 `POWER_OFF`（`DEV_OFF`）；冷启动门禁：RK808 RTC 域 `0x13` 写标记，插 DC 那次写标记后 `DEV_OFF` 停住，按键后读到标记直通 |
| `0003-usb-dwc2-host-init-delay.patch` | dwc2 的 host 初始化按 DT 延时，规避 FE2.1 hub 上电抖动 |

---

## 当前状态

| 功能 | 状态 | 关键实现 |
|---|---|---|
| eMMC 启动 / 串口 / 四核调频 | ✅ | DTS + defconfig |
| 网口（RTL8201FN 百兆） | ✅ 实机验收 | DTS `realtek,rmii-*` + `0001` |
| USB 5V 供电 | ✅ 实机验收 | DTS `usb_5v`（`gpio0-3`） |
| 前 5 个 USB 口（FE2.1 七口 hub） | ✅ 实机验收（延时收到 4000，6.69s 认出 7 口） | DTS `snps,host-init-delay-ms` + `0003` |
| 第 6 个 USB 口（OTG 直连） | ✅ | 原生 |
| `poweroff` 写 `DEV_OFF` | ✅ 实机验收：真的保持断电，短按才回来 | `0002` 的 `SYS_OFF_MODE_POWER_OFF` |
| ↳ 但**能否真断电取决于板子** | ⚠ 见下方“硬件铁律” | 锁存电路 |
| 电源键开机门禁 | ⏸ 第 98 轮**暂停**（按键=整机掉电重启，任何等按键的门禁都会卡死） | 代码在 `0002`，DTS 属性注释 |
| ↳ 找原厂 `system_on_flags` 脚 | 🔬 用户态 `cat /sys/kernel/debug/gpio` 抓 A/B 两份对比 | 内核侧裸读寄存器已禁用（会 panic） |
| ES8316 音频 | ✅ 已出声（`0004` 补丁 + `everest,hp-mixer-dac-default-on;`：HP 混音器 DAC 开关默认接通，DAPM 才能自动上电；第 104 轮加 `0006` + `audio-warmup`：每次播放把音量按缓存刷回芯片、开机预热掉首次 open 失败；第 105 轮加 `0007` 给 DAC 音量可听默认、`audio-vol` 改成以芯片 `0x33` 为准校验；第 107 轮 `0008` 去掉 es8316 陈旧采样率约束、`0009` MCLK 请求重试（实测无效，保留）、`0010` codec 侧 MCLK 被拒时退到下一档整数倍、`0011` i2s 侧同样回退（修 16000）、音量默认抬到 10 级） | 见 `移植指南` 第 9 节 |
| MS7210 HDMI | ❌ 未动（`No available vop found`） | 同上 |

---

## 硬件事实（第 100 轮实测定稿）

**面板键是瞬时按键，不是锁存。** 运行中短按只让 `gpio0-4` 出现一个脉冲，PMIC 不响应，系统毫无反应；`poweroff`（`DEV_OFF`，bit0）之后板子**真的黑着**，不会自己回来，短按才上电。此前"按一下无限重启"是用了 `DEV_OFF_RST`（bit3，顺带复位所有 PMIC 寄存器）叠加误判造成的。

**板上没有"这次是谁开的机"这根信号。** 原厂靠 `system_on_flags` 那根锁存脚，本板没接到 SoC；PMIC 状态/中断、GPIO 电平、所有易失寄存器在两种启动之间都没有静态差异（否证过程见 `docs/问题档案.md` §5）。

**于是用 RK808 的 RTC 域当自己的锁存**：`0x00–0x14` 吃 VIN，扛得住 `DEV_OFF`，拔 DC 才复位。门禁用 `0x13`（补偿低字节，树里没人写）：

| 事件 | `0x13` |
|---|---|
| `poweroff` / `reboot` / 长按 10s 之后 | `0x5a`（保留） |
| 拔 DC 再插回 | `0x00`（复位） |

## 启动形态（第 100 轮定稿）

- **插 DC**：内核跑到 `rk8xx_probe`（1~2 秒），打 `cold-boot-gate: no marker ... marking and cutting power`，写完标记 `DEV_OFF`，盒子黑着等短按；
- **短按**：上电，读到 `0x5a`，打 `cold-boot-gate: marker 0x5a present, warm boot`，直通到 login；
- **长按 ≥10s**：RK808 硬件复位，标记仍在 → 直通；
- **`reboot` / `poweroff` 后再短按**：标记仍在 → 直通。

## 刷机前值得知道的三条

1. **console 是 `ttyS2`，不是 `ttyS0`。**
2. **`arc_emac` 必须 `=m`**（改成 `=y` 会卡在 PID1 枚举 unit 阶段 4~6 秒）。
3. **别多行粘贴脚本**：这台机器的串口会吞换行；一律 `wget` 下来再执行。
4. **刷完先确认镜像对不对**：Actions 产物里带了 `BUILD-INFO.txt`（构建编号 / 提交 / USB 延时 / 门禁状态 / 补丁指纹），内核版本号也带构建编号（`uname -r` → `6.12.116-rk3188-b123`）。两者对不上就是刷错了产物——第 96 轮就因为刷到第 94 轮的 boot.img 白折腾了一轮。

> 注：部分内容由豆包 AI 生成。
