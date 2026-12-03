# 第 88 轮：电源键行为 + USB 供电/复位定位

## 一、本轮从 PCB 实物上确认的事实

板号 `WI3310A_V20 / 2018.04.23 / Lenovo`，元件面朝上、USB 口朝上时：

| 器件 | 位置 | 说明 |
|---|---|---|
| 电源轻触开关 | 右上角黑色八角形模块 | 中间是 6×6 四脚轻触开关，模块内嵌红色 LED，四周 4 个金手指是 LED 焊盘 |
| FE2.1 | 开关正下方 | 丝印 `FE2.1 / USB 2.0 HUB / LD35E29A7313`，LQFP-64，旁边 12.000 MHz 晶振 |
| RK808-B | 板中央偏右 | 丝印 `HHC547019 2346 / RK808-B / Rockchip`，**QFN68 7×7**，右侧 2R2、下方 1R0 为 buck 电感 |
| MS7210 / RTL8201FN / ES8316 | 上、左、右下 | HDMI / 网口 PHY / 音频 |
| RESET 按键 | 右侧 USB 口之间 | 独立复位键，不是电源键 |

结论：**电源轻触开关只有一个 make 触点**（按下 = 把一路信号短接到 GND），这一路信号现在接的是 SoC 的 `gpio0-4`。

## 二、重要纠正：之前"PWRON 没接"的结论不成立

第 87 轮用 `i2cget 0x4c`（INT_STS_REG1）读到 `0x00`，据此判断开关没接到 PMIC 的 PWRON。这条证据链是坏的：

1. `rk8xx-core.c` 在 probe 时把 PMIC 的所有中断源 mask 掉，只放行有 consumer 的那几路；PWRON 没有 consumer，所以 INT 引脚根本不会拉低 —— `/proc/interrupts` 里 `rk808` 计数恒为 0 是必然结果，不能作为证据。
2. 反过来，如果它没被 mask，驱动里的 irq handler 读到状态后会立刻写回清除，我们用 `i2cget` 事后去读，同样读不到。

所以：**PWRON 到底接没接，目前是"未知"，不是"否"。** 这一点决定了电源键能不能真正恢复，值得先花 1 分钟测掉。

RK808 datasheet（Rev1.6）原文要点：
- `PWRON` = **pin 51**，类型 I，描述 "External switch-on control (ON button)"，**PU/PD = NO**（没有内部上下拉，板上必须有外部 10K 上拉到 VCCRTC）。
- 上电条件之一是"EN 保持高 + PWRON 按下"。
- 长按 PWRON 超过 TdPWRONLP 时，PMIC 自己会切断输出（不经过 SoC）。

## 三、三步验证（都不用拆机，逐条执行）

### 步骤 1：长按 8 秒（判定 PWRON 是否接到开关）

先停掉 logind，避免它抢着处理按键：

    systemctl stop systemd-logind

然后**按住电源键 8~10 秒不松手**，盯着串口。

- 串口**毫无预告地立刻断掉、没有任何内核关机日志** → PMIC 被 PWRON 拉低硬切了电源 → **PWRON 是接通的**，按键功能可以纯软件恢复。
- 串口继续输出、板子照常运行 → PWRON 没接，按键只能走以下两种方案之一。

测完恢复：

    systemctl start systemd-logind

### 步骤 2：量开关的 4 个焊点

万用表直流档，黑笔接板子上的螺丝孔金属（GND），红笔点开关四角焊点：

- 不按时读 **3.3 V**、按下读到 **0 V** 的那一对 = 接 `gpio0-4` 的信号端。
- 另一对恒为 0 V = GND。
- 如果四角里出现一个"不按时约 3 V、按下 0 V"但和上面那对不同路的点（四脚轻触开关通常两两内部短接，只会有一个 make 触点），说明开关同时并到了第二处 —— 那第二处很可能就是 PWRON。

### 步骤 3：量 FE2.1 的三个条件（USB 为什么全灭）

FE2.1 是 LQFP-64，datasheet Rev1.4 的引脚：

| 脚 | 名称 | 作用 | 正常值 |
|---|---|---|---|
| 9 | VDD5 | 5 V 输入（内部再稳到 3.3 V）。**若板子直接供 3.3 V，此脚应为 NC** | 5 V 或悬空 |
| 10 | VD33_O | 内部 5→3.3 输出，需 10 µF | 3.3 V |
| 16/22/28/34/40/46/56 | VD33 | 3.3 V 电源输入 | **3.3 V（关键）** |
| 29 | VD_PLL | PLL 的 1.8 V | 1.8 V |
| 33 | VD18_O | 内部 3.3→1.8 输出，需 10 µF | 1.8 V |
| 30/31 | XIN/XOUT | 12 MHz 晶振 | 起振时约 1.2~1.6 V 直流偏置 |
| 50 | XRSTJ | 外部复位，低有效，**需上拉到 3.3 V** | 3.3 V |
| 35 | REXT | 2.7 kΩ 到地 | — |

判定逻辑很干脆：

- `VD33` 没有 3.3 V → hub 根本没电，先查它从哪一路来（SWITCH1/vcc_io？）。
- `VD33` 有 3.3 V 但 `XRSTJ` 是 0 V → hub 被按在复位里，这是"完全看不到 hub"的典型症状，加一个 10 kΩ 上拉就能救。
- 两个都对但 12 MHz 不起振 → 换晶振或查负载电容。

如果不想一个脚一个脚数，**直接量芯片四边紧贴的那些小电容**：3.3 V 的电容一定在 VD33 脚旁边。

## 四、本轮代码改动

只改了一个文件：`rootfs/rootfs_inner.sh`（在 `serial-getty@ttyS2` 之后插入一段）。

1. 新增 `/etc/systemd/logind.conf.d/90-powerkey.conf`：

```
[Login]
HandlePowerKey=reboot
HandlePowerKeyLongPress=reboot
HandleSuspendKey=ignore
HandleHibernateKey=ignore
HandleLidSwitch=ignore
```

效果：**按一下电源键 = 重启**（串口重新跑码，等于"按一下开机"），不会再进入 halt 死机态。

2. 新增 `/usr/local/sbin/powerkey-mode`，一键切换：

```
powerkey-mode show     # 看当前设置
powerkey-mode reboot   # 按一下 = 重启（默认）
powerkey-mode off      # 按一下 = 关机（本机会 halt，需拔 DC 才能再开）
```

## 五、下一步分支

- 步骤 1 判定 PWRON 已接通 → 第 89 轮把 `rk808` 的 sys_off 从 `POWER_OFF_PREPARE` 升级成真正的 `POWER_OFF`（写 `DEV_OFF`），实现"关机真断电 + 按键开机"，彻底对齐原厂 Android 的行为。
- 步骤 1 判定 PWRON 未接 → 只有两条路：飞线到 RK808 pin51（0.4 mm 间距，需放大镜），或接受"按一下 = 重启"。
- USB：等步骤 3 的三个电压读数。
