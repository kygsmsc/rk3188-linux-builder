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
| `0002-mfd-rk8xx-poweroff-and-powerkey-gate.patch` | rk8xx 注册真正的 `POWER_OFF`（`DEV_OFF`），外加 DT 驱动的开机门禁（`rk8xx_probe()` 里轮询电源键，超时 `DEV_OFF`） |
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
| `poweroff` 写 `DEV_OFF` | ✅ 寄存器层面生效 | `0002` 的 `SYS_OFF_MODE_POWER_OFF` |
| ↳ 但**能否真断电取决于板子** | ⚠ 见下方“硬件铁律” | 锁存电路 |
| 电源键开机门禁 | ⏸ 第 98 轮**暂停**（按键=整机掉电重启，任何等按键的门禁都会卡死） | 代码在 `0002`，DTS 属性注释 |
| ↳ 找原厂 `system_on_flags` 脚 | 🔬 用户态 `cat /sys/kernel/debug/gpio` 抓 A/B 两份对比 | 内核侧裸读寄存器已禁用（会 panic） |
| ES8316 音频 | ❌ 未动（`ASoC error -6`） | 见 `移植指南` 第 9 节 |
| MS7210 HDMI | ❌ 未动（`No available vop found`） | 同上 |

---

## 硬件铁律（比任何代码都硬）

**这块板子不存在“软件关机”。** 面板电源键是锁存电路，按一下就把 RK808 的 `PWRON` 永久拉低、红灯常亮，只有**拔 DC** 才复位。只要锁存还在，任何软件主动断电（`poweroff`、门禁超时）都会让 PMIC 立刻把它当按键请求重新上电 —— 于是变成 4 秒一轮的重启循环（第 94 轮实机印证，ttl-79 也是同一现象）。

推论：① `poweroff` 只在“本次上电后没按过键”时才真断电；② 想要断电 = 拔 DC；③ 所以门禁必须先判断“锁存是否已置位”——已置位就只能放行、绝不能断电（见 `0002` 补丁里的 `key already asserted` 分支），这是第 96 轮的定案。

## 启动形态（第 95 轮实测定稿）

插 DC → 内核跑码 → 直接进 login，**中间不停、不需要按电源键**。长按电源键 ≥10 秒是 RK808 芯片内部的硬件复位定时器，会整机重启并同样一气呵成跑进系统，软件关不掉这个行为。

## 刷机前值得知道的三条

1. **console 是 `ttyS2`，不是 `ttyS0`。**
2. **`arc_emac` 必须 `=m`**（改成 `=y` 会卡在 PID1 枚举 unit 阶段 4~6 秒）。
3. **别多行粘贴脚本**：这台机器的串口会吞换行；一律 `wget` 下来再执行。
4. **刷完先确认镜像对不对**：Actions 产物里带了 `BUILD-INFO.txt`（构建编号 / 提交 / USB 延时 / 门禁状态 / 补丁指纹），内核版本号也带构建编号（`uname -r` → `6.12.116-rk3188-b123`）。两者对不上就是刷错了产物——第 96 轮就因为刷到第 94 轮的 boot.img 白折腾了一轮。

> 注：部分内容由豆包 AI 生成。
