# 第 91 轮：USB 5V 开关 / 电源键开机门禁

## 一、这一轮解决了什么

两条独立的结论，都来自实测，不是推测。

### 1. 找到并修复了「USB 口没有 5V」的直接原因

实测：把 `gpio0-3` 拉高，6 个 USB 口的 VBUS 立刻有 5V；拉低则全灭。

也就是说 `gpio0-3` 是这颗负载开关的使能脚。Rockchip 自家参考板
（`rk3188-radxarock.dts` 的 `vcc_host`）就是用同一颗 SoC 的 `gpio0` pin3
干这件事，我们这块板显然沿用了同一套设计。

Linux 侧此前没有任何代码去拉它 → 口上一直是 0V → U 盘灯不亮、插了也没反应。

本轮在 DTS 里加了一个 `regulator-fixed`：

```
usb_5v: usb-5v-regulator {
    compatible = "regulator-fixed";
    enable-active-high;
    gpio = <&gpio0 RK_PA3 GPIO_ACTIVE_HIGH>;
    regulator-name = "usb-5v";
    regulator-min-microvolt = <5000000>;
    regulator-max-microvolt = <5000000>;
    regulator-always-on;
    regulator-boot-on;
};
```

内核 probe 时自动拉高并保持，不再依赖手动 `gpioset`。

### 2. 确认 USB 控制器本身是好的（重要排除）

第 6 口（直连 RK3188 OTG 的那个口）插 U 盘 → 系统识别为 `sda` 并打印
`Attached SCSI removable disk`。

这一条把范围彻底缩小了：
- dwc2 控制器、PHY（`rockchip,rk3188-usb-phy`）、480MHz PLL、时钟全部正常；
- `devm_phy_get()` 是必选调用，PHY 拿不到 dwc2 会 probe 失败，而它没失败；
- 剩下 5 个口全部挂在 FE2.1 七口 hub 后面，故障只可能在 hub 这一颗。

目前 hub 的未解症状：口上有 5V、U 盘插着，但主机零枚举，U 盘灯只闪一下。
下一步需要量 FE2.1 的三个脚（详见文末「待验证」）。

### 3. 电源键改成「开机门禁」

按用户描述的目标行为实现：

| 阶段 | 行为 |
|---|---|
| 插拔 DC | 跑码一小段（到 systemd 早期）后主动断电停住 |
| 短按电源键（红灯亮） | PMIC 上电 → 本次启动检测到按键 → 放行，跑到登录 |
| 已进系统 | 按键不再有任何作用（`gpio-keys` 节点已删，不产生事件） |
| 想再来一次 | 只能拔插 DC（latch 只有整机断电才复位） |

实现分三处：

1. **DTS 删掉 `gpio-keys` 节点**。两个理由：系统内按键不该有动作；更关键的是
   该节点一注册，`gpio0-4` 就被内核独占，用户态 `gpioget` 读它会报
   `Device or resource busy`，门禁就没法判断按键状态。删掉后这条线被释放，
   同时按键在 Linux 里彻底不产生事件。
2. **`/usr/local/sbin/powerkey-gate` + `powerkey-gate.service`**。开机早期读
   `gpio0-4`：读到低（已按过）→ 放行；连续 5 秒读到高（没人按键）→ 写
   `/var/lib/powerkey-gate.once`，然后写 PMIC `DEV_OFF`（`0x4b` bit0）断电。
   此刻 latch 未置位、PWRON 为高，PMIC 停在 OFF 不会自己起来。
3. **防呆**：下次开机只要看到 `.once` 就先删掉并直接放行。万一这条线读不到
   低电平，也不会出现「永远开不了机」的死循环，最多每次冷启动多停一次。
   任何工具缺失、读线报错，一律正常启动，绝不把机器锁死。

## 二、本轮改了哪些文件（共 2 个）

| 文件 | 改动 |
|---|---|
| `kernel/dts/rk3188-adesk-std.dts` | ① 注释掉 `gpio-keys` 电源键节点；② 新增 `usb_5v` 固定 regulator（`gpio0` pin3，常开） |
| `rootfs/rootfs_inner.sh` | ① `apt` 增加 `i2c-tools gpiod`；② logind 由 `reboot` 改为 `ignore`；③ 新增 `powerkey-gate` 脚本与 systemd 服务；④ `powerkey-mode` 改为 `gate/off/show` |

（`docs/91-USB5V与开机门禁.md` 为本说明文件。）

## 三、刷入后怎么用

刷完第一次上电：**跑码几秒后会自动停住**，这是门禁在工作，不是死机。
此时短按电源开关（红灯亮），盒子重新跑码并进入登录。

进系统后按键无任何作用，要重启就拔插 DC。

不想要门禁（插电直接进系统）：

```
powerkey-mode off
```

想恢复门禁：

```
powerkey-mode gate
```

查看状态：

```
powerkey-mode show
```

## 四、待验证（USB hub）

口上有 5V 之后 hub 仍未枚举，需要万用表量 FE2.1（LQFP-64）三个脚：

| 测点 | 期望 | 读到 0V 意味着 |
|---|---|---|
| pin 9（VDD5，5V 输入，供内部 3.3V 稳压） | 5V | 5V 开关只喂了口，没喂芯片 |
| pin 16/22/28/34/40/46/56（VD33，3.3V 输入） | 3.3V | 芯片没电或内部稳压没起来 |
| pin 50（XRSTJ，复位，低有效） | ≈3.3V | 芯片被按在复位里，永远不会枚举 |

三个数出来之后，方向就唯一了。
