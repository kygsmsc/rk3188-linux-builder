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
| 直接刷机 | 把整个仓库推上去跑 Actions，产物里有 `boot.img` / `rootfs.img` / `parameter.txt`（第 171 轮起默认 `init=/usr/local/sbin/preinit.sh`） |
| 救砖进 shell | 刷 `parameter-shell.txt`（`init=/bin/sh`） |
| 验证 preinit 有没有用 | 刷 `parameter-normal.txt`（`init=/sbin/init`，其余与主参数逐字节相同） |

---

## 目录结构（第 111 轮整合后）

```
.
├── .github/workflows/build.yml   Actions 主流程（取内核 → 打补丁 → 编内核 → boot.img → rootfs.img → 自检）
├── build_rootfs.sh               rootfs 构建入口（薄壳，调 rootfs/common.sh）
├── kernel/
│   ├── configs/rk3188_defconfig  内核配置（HZ=100、SMP 四核、governor=performance…）
│   ├── dts/rk3188-adesk-std.dts  板级 DTS（唯一真源）
│   └── patches/                  6 个补丁（一驱动一份），见下表
├── rootfs/
│   ├── common.sh                 下载 Ubuntu Base → chroot → 审计
│   └── rootfs_inner.sh           chroot 内脚本（用户、服务、网络、zram、瘦身）
├── flash/
│   ├── parameter.txt             主刷 cmdline（唯一来源，init=preinit.sh）
│   ├── parameter-normal.txt      对照件（init=/sbin/init）
│   └── parameter-shell.txt       救砖（init=/bin/sh）
├── tools/
│   ├── mkinitramfs.py            造/校验 newc cpio+gzip（救援 initramfs）
│   └── inspect_rk_img.sh         镜像体检（ANDROID! 头、CMDLINE、分区）
└── docs/
    ├── 移植指南.md
    ├── 问题档案.md
    ├── 原厂固件对照.md
    └── 参考/                      PCB 标注图、RK808 引脚参考图
```

---

## 三个补丁（第 122 轮把 6 个收敛成 3 个）

| 文件 | 内容 |
|---|---|
| `0001-board-platform.patch` | 板级平台使能，三块合一：① RTL8201F 的 RMII 主从 + rx 相位（DT 驱动，probe 写一次 / up 按需补写，**不做 BMCR 复位**）+ binding + `arc_emac` 断链日志修正；② rk8xx 注册真正的 `POWER_OFF`（`DEV_OFF`）+ 冷启动门禁（RK808 RTC 域 `0x13` 写标记）；③ dwc2 host 初始化按 DT 延时，规避 FE2.1 hub 上电抖动 |
| `0002-audio-es8316-i2s.patch` | 音频，两块合一：① ES8316 板级支持（HPMIX DAC 开关、DT 默认音量、去陈旧采样率约束、MCLK 倍数退档、芯片掉电后按 regmap 缓存补回音量并「记住」amixer 设置，默认档 DAC 0 dB / Mixer 0 dB / HP -12 dB）；② rockchip I2S 预热 `sclk_i2s0` + 同一套 MCLK 倍数退档 |
| `0003-hdmi-ms7210-optional.patch` | `drivers/video/ms7210/`：MS7210 只做 I2C 配置，DRM 侧走主线 VOP + `rockchip_rgb` + `panel-dpi`，1280x720@60。**第 124 轮确认芯片是贴了的**（RK3188 左侧 QFN-64，丝印 MS7210；HDMI 座上方那块空焊盘是可选替代件 IT66121 的位号），DTS `hdmi@2b` 为 `okay`。故意不做 Kconfig：补丁在 `olddefconfig` 之后才打 |

---

## 当前状态

| 功能 | 状态 | 关键实现 |
|---|---|---|
| eMMC 启动 / 串口 / 四核调频 | ✅ | DTS + defconfig |
| 网口（RTL8201FN 百兆） | ✅ 实机验收 | DTS `realtek,rmii-*` + `0001` |
| USB 5V 供电 | ✅ 实机验收 | DTS `usb_5v`（`gpio0-3`） |
| 前 5 个 USB 口（FE2.1 七口 hub） | ✅ 实机验收（延时收到 4000，6.69s 认出 7 口） | DTS `snps,host-init-delay-ms` + `0001` |
| 第 6 个 USB 口（OTG 直连） | ✅ | 原生 |
| `poweroff` 写 `DEV_OFF` | ✅ 实机验收：真的保持断电，短按才回来 | `0001` 的 `SYS_OFF_MODE_POWER_OFF` |
| ↳ 但**能否真断电取决于板子** | ⚠ 见下方“硬件铁律” | 锁存电路 |
| 电源键开机门禁（冷启动停住） | ✅ 第 107 轮实机验收三条全过 | `0001` + DTS `adesk,cold-boot-gate;`（RK808 `0x13=0x5a`） |
| ES8316 音频 | ✅ 实机验收：8000/11025/16000/22050/32000/44100/48000 全通；第 116 轮把 DT 默认音量真正落到 probe（此前一直停在上电默认 -20 dB） | `0002` 补丁；默认音量、HP 混音器开关都写在 DTS；rootfs 无音频脚本 |
| MS7210 HDMI | ⏳ **芯片在板上**（RK3188 左侧 QFN-64，丝印 MS7210/N154RDN0U826）；原厂 Android 下 720p60 输出正常，原厂日志 `ms7210 chip reg0=0xa2 … probe success`。本内核 `i2c-2@0x2b` 读 CHIPID 无应答，第 124 轮起 probe 连读 3 次并打印排查顺序（供电 3.3V/1.2V → RSTN 电平 → SDA/SCL 上拉 → 原厂 `vga_ctl`） | 主线 `rk3188-vop` + `0003` |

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
