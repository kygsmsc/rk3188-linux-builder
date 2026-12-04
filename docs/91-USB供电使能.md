# 第九十一轮：USB 供电使能脚（gpio0-3）

## 一、这一轮之前排除了什么

### 1. PMIC 电压假设（已排除，但留下了实测数据）

运行时的八路 LDO 电压实测如下，和 DTS 里写的一一对应，说明内核确实按 DTS 改了寄存器：

| 路 | sysfs 实测 | 我们 DTS 写的 |
|---|---|---|
| LDO1 `vcc_33` | 3300000 | 3.3V |
| LDO2 `vcc_18` | 1800000 | 1.8V |
| LDO3 `vcc_10` | 1000000 | 1.0V |
| LDO4 `vcc_18_2` | 1800000 | 1.8V |
| LDO5 `vcc_28` | 2800000 | 2.8V |
| LDO6 `vcc_12` | 1200000 | 1.2V |
| LDO7 `vcc_18_3` | 1800000 | 1.8V |
| LDO8 `vcc_33_2` | 3300000 | 3.3V |

运行时把 LDO2 临时拉到 3.3V（寄存器 0x3d = 0x0f）、LDO4 拉到 2.8V（0x41 = 0x0a），
USB 侧都没有任何新设备出现。**结论：hub 的供电不在这两路。**

顺带确认一个硬件事实：LDO3 的硬件范围只有 0.8–2.1V（外加一个 2.5V 特殊档），
驱动 `rk808_ldo3_voltage_ranges` 里写得明明白白，所以“LDO3 会回到 3.0V”这个说法不成立。

### 2. DT / 驱动侧（已排除）

- `rk3xxx.dtsi` 里两个控制器自带 `phys = <&usbphy0/1>`，我们只写了 `status = "okay"`；
- dwc2 这版是 `devm_phy_get()`（非 optional），PHY 拿不到会直接 probe 失败，
  而实机两个控制器都成功注册，说明 `rockchip,rk3188-usb-phy` 已绑定且 `phy_power_on` 跑过；
- `CONFIG_USB_DWC2_HOST=y`、`CONFIG_PHY_ROCKCHIP_USB=y` 都在配置里。

所以“漏配 PHY / 缺驱动”这条路可以划掉。

## 二、真正的发现

`gpioset 0 3=1` 拉高后，用万用表在 USB 口测得 **5V**；进程结束后 5V 消失。

→ **gpio0-3（GPIO0_A3）就是这 6 个 USB 口的总电源使能脚，高电平有效。**

此前“U 盘灯不亮 / hub 不枚举”的第一个原因就在这里：内核从来没把这根脚拉高，口上一直是 0V。

同 SoC 的 Radxa Rock 主线板也是这么设计的（`vcc_host` 用 gpio0 pin3 + `enable-active-high`），
可以互相印证。

## 三、这一轮改了什么

只改一个文件：`kernel/dts/rk3188-adesk-std.dts`

在根节点里、`vcc_io` 之后新增：

```dts
usb_pwr: usb-pwr-regulator {
    compatible = "regulator-fixed";
    regulator-name = "vcc5v0_usb";
    regulator-min-microvolt = <5000000>;
    regulator-max-microvolt = <5000000>;
    gpio = <&gpio0 RK_PA3 GPIO_ACTIVE_HIGH>;
    enable-active-high;
    regulator-always-on;
    regulator-boot-on;
};
```

效果：内核初始化阶段自动把 gpio0-3 拉高，开机口上就有 5V，不再需要手动 `gpioset`。

`regulator-always-on` 是必要的：固定 regulator 默认不会自己 enable，
不写这一行内核注册完就放掉了。

## 四、还没解决的问题（hub 依旧不枚举）

拉高 5V 后实测：

- 口上有稳定 5V；
- 插 U 盘时灯闪一下就灭；
- `ls /sys/bus/usb/devices/` 依然只有 `usb1` `usb2` 两个根 hub；
- 开机日志仍是 `usb usb2-port1: connect-debounce failed` + `Suspend wasn't generated`。

“检测到连接、100ms 内又掉”是供电塌陷或芯片未就绪的典型指纹。下一步用万用表量三个点
（都对地），三个数就能把方向定死：

| 测点 | 期望 | 读到异常说明 |
|---|---|---|
| 插着 U 盘时的口上 VBUS | 仍 5V | 塌到 3V 以下 = 5V 路径带不动负载 |
| FE2.1 pin 9（VDD5） | 5V | 0V = 5V 只给了口，没给芯片 |
| FE2.1 pin 16/22（VD33） | 3.3V | 0V = 3.3V 那路没接到芯片 |
| FE2.1 pin 50（XRSTJ） | ≈3.3V | 0V = 芯片被按在复位里 |

## 五、补充实测：控制器本身已排除

把 U 盘依次插到 6 个口，逐个看 `dmesg | tail -3`：

- 前 5 口（在 FE2.1 hub 后面）：完全没有任何反应；
- 第 6 口（直连 RK3188 OTG 控制器）：立刻认出，日志出现
  `sd 0:0:0:0: [sda]`、`sda: sda1`、`Attached SCSI removable disk`。

这一条把 dwc2 控制器、PHY、usb-storage 整条软件栈全部洗清：
主机侧能力是完好的，**问题只剩 FE2.1 这一颗 hub 芯片自己没有工作**。

## 六、回滚方式

删掉上面那段 `usb_pwr` 节点即可，或者把 `regulator-always-on` 去掉，
口上就不再自动上电（回到本轮之前的状态）。
