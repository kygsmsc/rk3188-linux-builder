#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
把 RTL8201F 的 RMII 主/从模式与采样相位交给 DTS 描述，由内核在 phy_init_hw() 时写入。

背景（本板实测定案，详见 README 第 39~68 轮）：
  RMSR = Page7 Reg0x10，上电默认 0x0FFA（bit12=0，PHY 自己输出 50MHz）。
  本板 PHY 主控 + SoC 自有 sclk_macref 是两个不同源的 50MHz，相位持续漂移，
  采样点周期性踩到跳变沿 -> 逐位出错 -> 62B 帧丢 50%、1518B 帧丢 85%。
  把 bit12 置 1（PHY 收 SoC 的时钟）后两端同源，漂移消失；再把 rx_offset
  从 15 挪到 4，落在实测的稳定窗口（2~6 都行）。实测 0x1F4A：100 ping 0/100 丢、
  包长 62~1518 全 0 丢、200 ping@10ms 全 0 丢、DHCP 正常。

为什么改内核而不是只改 DTS：
  DTS 只能描述拓扑，无法直接写 PHY 私有页寄存器；但内核里已有先例
  （realtek,aldps-enable / realtek,clkout-disable 都是 of_property_read_bool 驱动）。
  本脚本给 v6.12 的 realtek.c 补一个 .config_init，把 DTS 属性翻译成 phy_write_paged()。
  注意：v6.12 已经删掉 genphy_config_init()，且 phy_probe() 里已自动调
  genphy_read_abilities()，所以这个钩子里不要补任何 genphy 调用。

用法：
  python3 patch/apply_realtek_rmii.py drivers/net/phy/realtek.c

幂等：已注入则直接返回 0；锚点缺失则返回 1（让 CI 立即失败，不产出半成品镜像）。
"""

import os
import sys

MARK = "rtl8201f_rmii_config_init"
ANCHOR_TABLE = "static struct phy_driver realtek_drvs[] = {"
ANCHOR_ID = "PHY_ID_MATCH_EXACT(0x001cc816),"
NAME_LINE = '"RTL8201F Fast Ethernet",'

FUNC = r'''
/*
 * RTL8201F RMII clock direction and sample phase, driven by DT properties.
 *
 * RMSR = Page 7 Register 0x10. Power-on default 0x0FFA means bit12=0:
 * the PHY generates the 50MHz REF_CLK itself. On this board the MAC uses
 * its own sclk_macref, so the two 50MHz sources drift in phase and the
 * PHY samples TXD on moving edges -> bit errors -> 50% loss on 62B frames,
 * 85% loss on 1518B frames.
 *
 * Setting bit12=1 makes the PHY consume the MAC's clock (single source,
 * no drift); moving rx_offset from 15 to 4 puts the sample point in the
 * measured stable window. Result: 0x1F4A.
 *
 * Opt-in per board, so other RTL8201F designs keep their strap defaults:
 *   phy0: ethernet-phy@0 {
 *           compatible = "ethernet-phy-ieee802.3-c22";
 *           reg = <0>;
 *           realtek,rmii-slave;
 *           realtek,rmii-rx-offset = <4>;
 *   };
 */
static int rtl8201f_rmii_config_init(struct phy_device *phydev)
{
	struct device *dev = &phydev->mdio.dev;
	u32 rx_off = 4;
	u16 val;
	int ret, check;

	/* No genphy call needed here.
	 *
	 * Older kernels had genphy_config_init(), and a driver that replaced
	 * .config_init had to call it manually to keep the generic IEEE 802.3
	 * setup. That symbol was removed in the phylib cleanup and does not
	 * exist in v6.12 -- calling it fails the build with
	 * "implicit declaration of function 'genphy_config_init'".
	 *
	 * In v6.12 the ordering is instead handled by phy_probe(), which
	 * already runs genphy_read_abilities() (see the tail of phy_probe()
	 * in drivers/net/phy/phy_device.c) before phy_init_hw() ever calls
	 * .config_init. So this hook only has to program RMSR.
	 */
	if (!of_property_read_bool(dev->of_node, "realtek,rmii-slave"))
		return 0;

	of_property_read_u32(dev->of_node, "realtek,rmii-rx-offset", &rx_off);
	rx_off &= 0xf;

	val = 0x1000 |			/* bit12: REF_CLK is an input (slave) */
	      0x0f00 |			/* bits11:8: tx_offset, keep default 15 */
	      (rx_off << 4) |		/* bits7:4: rx_offset, 4 on this board */
	      0x0008 |			/* bit3: RMII mode */
	      0x0002;			/* bit1: RMII data with SSD error */

	ret = phy_write_paged(phydev, 0x7, 0x10, val);
	if (ret < 0) {
		dev_err(dev, "RTL8201F RMSR write failed: %d\n", ret);
		return ret;
	}

	/* Read back, so a page-select mismatch shows up in dmesg right now
	 * instead of as mysterious packet loss on the bench.
	 */
	check = phy_read_paged(phydev, 0x7, 0x10);
	if (check < 0)
		dev_warn(dev, "RTL8201F RMSR readback failed: %d\n", check);
	else if ((check & 0x1fff) != (val & 0x1fff))
		dev_warn(dev, "RTL8201F RMSR readback 0x%04x != 0x%04x, page select may not work as expected\n",
			 check, val);
	else
		dev_info(dev, "RTL8201F RMSR -> 0x%04x (rmii slave, rx_off=%u)\n",
			 val, rx_off);

	return 0;
}
'''


def die(msg):
    sys.stderr.write("[realtek-patch] ERROR: %s\n" % msg)
    sys.exit(1)


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "drivers/net/phy/realtek.c"

    if not os.path.isfile(path):
        die("file not found: %s (run from the kernel source root)" % path)

    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        src = f.read()

    if MARK in src:
        print("[realtek-patch] already patched, nothing to do")
        return 0

    for anchor, what in (
        (ANCHOR_TABLE, "realtek_drvs[] table"),
        (ANCHOR_ID, "RTL8201F driver id"),
        (NAME_LINE, "RTL8201F driver name"),
    ):
        if anchor not in src:
            die("anchor not found: %s (%s). Kernel source may differ from v6.12."
                % (what, anchor))

    # 1) insert the function right before the driver table
    src = src.replace(ANCHOR_TABLE, FUNC.lstrip("\n") + "\n" + ANCHOR_TABLE, 1)

    # 2) attach .config_init to the RTL8201F entry: find its id, then the
    #    .name line inside that initializer, and insert right after it.
    i = src.index(ANCHOR_ID)
    j = src.index(NAME_LINE, i)
    k = src.index("\n", j)
    entry = "\n\t\t.config_init\t= rtl8201f_rmii_config_init,"
    src = src[:k] + entry + src[k:]

    # 3) verify the insert landed inside the right block
    if not (src.index(ANCHOR_ID) < src.index(".config_init\t= rtl8201f_rmii_config_init,")
            < src.index("RTL8208 Fast Ethernet")):
        die("sanity check failed: .config_init did not land in the RTL8201F entry")

    with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write(src)

    print("[realtek-patch] patched %s" % path)
    print("[realtek-patch]   + rtl8201f_rmii_config_init()")
    print("[realtek-patch]   + .config_init on PHY_ID 0x001cc816 (RTL8201F)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
