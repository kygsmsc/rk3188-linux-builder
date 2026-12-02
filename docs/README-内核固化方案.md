# 把网口最终解法固化成内核行为（替代 python3 + mdio-scan 守护）

> 结论先说：**纯改 DTS 做不到，但「DTS 属性 + 十几行 realtek.c」可以。**
> 本文是那种做法的完整代码与注意事项。**现有守护方案不需要马上换掉**（见文末「共存」）。
>
> ---
>
> **第八十三轮定案（先看这段，再看 §3 的代码）**
>
> 网口是标准做法：**DTB 声明 + 驱动执行，rootfs 完全不碰 PHY。**
> 镜像里没有 `mdio-scan`、没有 `phy_tune`、不需要 python3。
>
> 但"写一次"不够。第八十二轮把写入挪到 `.config_aneg`、并在写前 BMCR 复位，
> 实机是**灯全灭、carrier 恒 0、只有 MAC 没有 IP**。RTL8201F 在自协商过程中
> 会按 strap 默认值重建 page 7，单次写入被冲掉；软复位又把 page 7 打回
> `0x0FFA`，紧跟其后的写入落在 PHY 初始化过程中被吃掉。
>
> 现在的实现（`kernel/patches/apply_realtek_rmii.py`，默认 `rmii_mode=0`）：
> - `.config_init`（probe ≈8.2s）写一次 —— 能通的镜像就是这个时机，它 hold 住了；
> - `.config_aneg`（每次 `ip link up`）再写一次，**不复位**；
> - `.read_status` 链路没起来时每秒读回核对，被冲回 `0x0FFA` 就补写；
>   前 60s 每 10s 打一行 `BMCR/BMSR/RMSR`。
>
> §3 的代码（在 `.config_init` 里写、且只写一次）只保留作原理参考，以脚本为准。
> §7「共存」是第八十一轮的历史建议，已不采用：驱动自己就干了用户态兜底那件事。

## 0. 为什么纯 DTS 不行

| 想做的事 | DTS 能不能表达 | 原因 |
|---|---|---|
| MAC 用 RMII 引脚 | 能，`phy-mode = "rmii"` | 已有 binding |
| 50MHz 时钟由谁输出 | **不能** | `phy-mode` 只有 `rmii` / `rev-rmii`，后者是引脚交换，没有「slave」取值 |
| 写 PHY Page7 Reg0x10 = 0x1F4A | **不能** | Realtek 私有页寄存器，Rockchip emac 没有任何 binding 映射到它 |
| MAC 侧时钟源选 ext_rmii | 理论能，实际不行 | `ext_rmii` 在 rk3188 clk 驱动里未注册，且本板外部时钟**空接** |

所以剩下的 `bit12`（时钟方向）与 `rx_offset`（采样相位）只能靠代码写。区别只在「代码跑在哪」：
用户态 python（现状） vs 内核 PHY 驱动（本文）。

## 1. 内核里已有的同款范式

`drivers/net/phy/realtek.c`（v6.12）里：

```c
if (of_property_read_bool(dev->of_node, "realtek,aldps-enable"))
        priv->phycr1 |= RTL8211F_ALDPS_PLL_OFF | RTL8211F_ALDPS_ENABLE | RTL8211F_ALDPS_XTAL_OFF;
if (of_property_read_bool(dev->of_node, "realtek,clkout-disable"))
        priv->phycr2 &= ~RTL8211F_CLKOUT_EN;
```

DTS 属性 → 私有寄存器写入，就是靠 `of_property_read_bool` + `phy_modify_paged`。照这个抄。

## 2. 关键事实：RTL8201F 条目是「空壳」

v6.12 的 `realtek_drvs[]` 里：

```c
}, {
        PHY_ID_MATCH_EXACT(0x001cc816),
        .name           = "RTL8201F Fast Ethernet",
        .config_intr    = &rtl8201_config_intr,
        .handle_interrupt = rtl8201_handle_interrupt,
        .suspend        = genphy_suspend,
        .resume         = genphy_resume,
        .read_page      = rtl821x_read_page,
        .write_page     = rtl821x_write_page,
}, {
```

**没有 `.probe`、没有 `.config_init`、没有 `.soft_reset`**，全靠 `genphy_*` 默认。
好消息：`.read_page`/`.write_page` 已注册 → `phy_write_paged()` 直接可用。
好消息二：没有 `.soft_reset`，所以 `phy_init_hw()` 不会在 `config_init` 之后再软复位一次把值冲掉
（顺序是 soft_reset → config_init，而这里根本没 soft_reset）。

## 3. 改动一：realtek.c 加一个 config_init

在 `realtek_drvs[]` 数组**前面**插入这个函数（放在 `rtl8211f_config_init` 之后即可）：

```c
/*
 * RTL8201F RMII 时序/时钟方向，由 DTS 属性驱动。
 *
 * 背景（本板实测，勿改）：
 *   RMSR = Page7 Reg0x10，默认 0x0FFA = bit12=0（PHY 自己输出 50MHz）。
 *   本板 PHY 主控 + SoC 自有 sclk_macref 两个 50MHz 不同源，相位一直漂，
 *   采样点周期性踩跳变沿 -> 逐位出错 -> 62B 帧丢 50%、1518B 丢 85%。
 *   把 bit12 置 1（PHY 收 SoC 的时钟）后两端同源，漂移消失；
 *   再把 rx_offset 从 15 挪到 4，踩到稳定采样窗口。
 *   实测 0x1F4A：100 ping 0/100 丢、包长 62~1518 全 0 丢、200@10ms 全 0 丢。
 *
 * DTS 用法（只对声明了属性的板子生效，别的 RTL8201F 板子不受影响）：
 *   phy0: ethernet-phy@0 {
 *           compatible = "ethernet-phy-ieee802.3-c22";
 *           reg = <0>;
 *           realtek,rmii-slave;              // PHY 吃 SoC 的 50MHz
 *           realtek,rmii-rx-offset = <4>;    // 采样窗口 2~6 都行，4 最居中
 *   };
 */
static int rtl8201f_rmii_config_init(struct phy_device *phydev)
{
        struct device *dev = &phydev->mdio.dev;
        u32 rx_off = 15;
        u16 val;
        int ret;

        if (!of_property_read_bool(dev->of_node, "realtek,rmii-slave"))
                return 0;       /* 主模式板子：保持 strap/默认 0x0FFA 不动 */

        if (of_property_read_u32(dev->of_node, "realtek,rmii-rx-offset", &rx_off))
                rx_off = 4;     /* 有属性但没写值，兜底 4 */

        val = 0x1000 |                  /* bit12 = 1  REF_CLK 由 MAC 输入 */
              0x0F00 |                  /* bit11:8 tx_offset = 15（保持默认） */
              ((rx_off & 0xF) << 4) |   /* bit7:4  rx_offset，本板取 4 */
              0x0008 |                  /* bit3    RMII 模式 */
              0x0002;                   /* bit1    RMII data with SSD error */

        ret = phy_write_paged(phydev, 0x7, 0x10, val);
        if (ret < 0) {
                dev_err(dev, "RTL8201F RMSR write failed: %pe\n", ERR_PTR(ret));
                return ret;
        }

        phydev_dbg(phydev, "RTL8201F RMSR -> 0x%04x (rmii slave, rx_off=%u)\n",
                   val, rx_off);
        return 0;
}
```

然后在数组里那条驱动加一行：

```c
 }, {
         PHY_ID_MATCH_EXACT(0x001cc816),
         .name           = "RTL8201F Fast Ethernet",
+        .config_init    = rtl8201f_rmii_config_init,   /* 新增，DTS 属性驱动 */
         .config_intr    = &rtl8201_config_intr,
         .handle_interrupt = rtl8201_handle_interrupt,
```

## 4. 改动二：DTS 里 phy0 节点加两行

```diff
 	phy0: ethernet-phy@0 {
 		compatible = "ethernet-phy-ieee802.3-c22";
 		reg = <0>;
+		realtek,rmii-slave;
+		realtek,rmii-rx-offset = <4>;
 	};
```

`&emac` 那段的 `phy = <&phy0>`、`phy-mode = "rmii"` 都不用动。

## 5. 时机安全性（这是最容易担心的一点）

`.config_init` 被 `phy_init_hw()` 调用，触发点有两处：
1. mdio-gpio 总线 probe 时扫到 phy0 → 早期执行一次
2. emac 模块加载（9.26s，udev 延迟）后再 `phy_init_hw` → 再执行一次

~~第 1 次执行时 MAC 侧 `sclk_macref` 可能还没开……短时缺失只是不工作，不会损坏。~~

**上面这句是错的，第八十一轮已用实机推翻。** 第 1 次（probe 8.2s）执行时 MAC 时钟
确实还没输出，而 RMII 下把 PHY 切到"从属"（bit12=1）之后，PHY 会一直等一个不存在的
REF_CLK，RMII 接收侧就此锁死：之后 MAC 时钟起来了、第 2 次把同一个值重写进去，
链路也不会回来（第七十九/八十轮的 5 次写入全部 `0x1f4a`，依然无链路）。
也就是说 PHY 不是"没配置"，而是"被配置进了坏状态"，只有 BMCR bit15 软复位能解。

因此 **.config_init 阶段不能写**，写入必须发生在 EMAC 使能之后（`.config_aneg`），
且写之前先复位。这两条正是 `rmii_mode=4` 的内容。

（顺带说明：`.config_init` 确实落在第 8 轮那个 4~6s 的 systemd 死锁窗口之外，
"不卡 PID1"这点仍然成立，问题只在 PHY 侧。）

## 6. 三种方案对比

| | 现状：python3 + mdio-scan 守护 | 本方案：DTS + realtek.c | 纯 DTS |
|---|---|---|---|
| 要重编内核 | 否 | **是** | 否 |
| rootfs 里要 python3 | **是**（27KB base64 + 解释器） | 否（第八十二轮已删） | 否 |
| 生效时刻 | 开机 ~31s（模块+3 次重试） | 每次 `ip link up`（EMAC 已使能） | — |
| PHY 复位后自动恢复 | **是**（每 20s 核对） | **是**（`.config_aneg` + `.read_status` 看门狗） | — |
| probe 阶段写 PHY | 不写 | **写**（第八十三轮实机：probe 写才是能通那一刻） | — |
| 同款板子照抄 | 刷 rootfs 即得 | 改 DTS 两行 + 打补丁 | — |
| 能不能做到 | 已验收 | 可行，需验证 | **不行** |

注意表格第 4 行：**本方案在「PHY 掉电复位」这一项上反而弱于现状**。PHY 只有在硬件复位
（重新上电 / BMCR bit15 软复位）后才回 0x0FFA；`phy_init_hw` 是被触发时才调用，不是周期性的。
所以最稳的组合是**两个都要**。

## 7. 共存（历史记录，第八十二轮已不采用）

第八十一轮曾把 `mdio-scan` / `phy_tune()` 留在镜像里做兜底，理由是"内核写成功时它读回
即返回、零成本"。第八十二轮按"普通盒子"的形态把它整段去掉了，依据是：

- 原兜底真正做的事只有两件——**在 EMAC 起来之后写一次**、**被复位后补写**；
- 这两件事现在都由 `.config_aneg` 覆盖：它每次 `ip link up` 都跑，且先复位再写；
  掉链由 `.read_status` 看门狗补，最长 600s 一次；
- 保留用户态工具反而引入竞态（驱动持有 mdio-gpio 时直写 `/dev/mem` 抢总线）。

所以现在只有一条路径，出问题就看 `dmesg | grep RTL8201F`，跟普通盒子一样。
`tools/mdio_scan.py` 仍留在仓库里，仅作离线排查。

## 8. 已经接进 build.yml（第七十四轮已落地）

同目录的 `apply_realtek_rmii.py` 就是那个幂等注入脚本，`build.yml` 里已插好调用，
位置在 `cp "$GITHUB_WORKSPACE/dts/"*.dts ...` 之后、`make ... rockchip/${BOARD}.dtb` 之前：

```yaml
echo "==> 打补丁：RTL8201F RMII 主/从 + 采样相位（DTS 属性驱动）"
python3 "$GITHUB_WORKSPACE/patch/apply_realtek_rmii.py" drivers/net/phy/realtek.c
grep -q "rtl8201f_rmii_config_init" drivers/net/phy/realtek.c || exit 1
grep -A3 "PHY_ID_MATCH_EXACT(0x001cc816)" drivers/net/phy/realtek.c \
  | grep -q "config_init.*rtl8201f_rmii_config_init" || exit 1
```

脚本的三条锚点：

| 锚点 | 用途 |
|---|---|
| `static struct phy_driver realtek_drvs[] = {` | 在驱动表前插入函数定义 |
| `PHY_ID_MATCH_EXACT(0x001cc816),` | 定位 RTL8201F 条目起点 |
| `"RTL8201F Fast Ethernet",` | 定位 `.name` 行，在它后面挂 `.config_init` |

任一缺失 → 打印 `anchor not found: ...` 并 `exit 1`，CI 立刻红，不产出半成品镜像。
已在模拟源码上验证：注入位置正确、重复执行打印 `already patched` 后返回 0、
`.config_init` 确实落在 `0x001cc816` 与 `"RTL8208 Fast Ethernet"` 之间。

两个前提已确认：
- `CONFIG_REALTEK_PHY=y` + `CONFIG_PHYLIB=y`（都内建），`genphy_config_init` 可见；
- 内核源是 v6.12 主线，条目里确实没有 `.probe` / `.config_init` / `.soft_reset`，
  所以 `phy_init_hw()` 的 soft_reset → config_init 顺序不会把写入冲掉。

## 9. 一句话答案

**DTS 本身写不进 PHY 私有寄存器，但「DTS 声明意图 + 十几行 realtek.c 执行」是正统做法，
而且内核里已经有 `realtek,aldps-enable` 这个先例。** 代价是重编内核；收益是甩掉 python3
和 27KB base64、开机更早通网。

第七十四轮已按本文落地，第八十三轮把"写一次"改成"probe 写 + up 再写 + 每秒核对补写"，
并把用户态兜底彻底清掉：DTS 加两个属性、`apply_realtek_rmii.py` 注入驱动、
`build.yml` 加调用与 17 条自检。下一次编译出来的 `boot.img` 即可验收。
