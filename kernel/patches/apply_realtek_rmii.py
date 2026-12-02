#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RTL8201F 的 RMII 主/从模式与采样相位：DTS 描述意图，内核负责执行 + 自愈。

背景（本板实测定案）：
  RMSR = Page7 Reg0x10，上电默认 0x0FFA（bit12=0，PHY 自己输出 50MHz）。
  本板 PHY 主控 + SoC 自有 sclk_macref 是两个不同源的 50MHz，相位持续漂移，
  采样点周期性踩到跳变沿 -> 逐位出错 -> 62B 帧丢 50%、1518B 帧丢 85%。
  把 bit12 置 1（PHY 收 SoC 的时钟）后两端同源，漂移消失；再把 rx_offset
  从 15 挪到 4，落在实测的稳定窗口（2~6 都行）。实测 0x1F4A：100 ping 0/100 丢、
  包长 62~1518 全 0 丢、200 ping@10ms 全 0 丢、DHCP 正常。

为什么需要三个钩子（第八十轮回归修正）：
  第七十九轮只挂 .config_init，在 phy_init_hw()（probe 阶段，arc_emac_probe()
  里的 of_phy_connect() 触发，早于 register_netdev 和 ip link up）写一次就完事。
  实机证明这不够：
    * reboot 不会让 3.3V 掉电，PHY 的 page7 状态和内部 RMII 状态会跨 warm
      reboot 存活；
    * 所以只要某一次开机写歪/写漏，之后每次开机都继承这个坏状态，表现为
      "Link detected: no + RJ45 灯全灭"，软重启永远不恢复，只有拔 DC 才行。
  旧方案（rootfs 里的 python3 + mdio-scan 守护）之所以一直能用，是因为它
  每次开机都无条件 down/up 一次再重写 RMSR —— 等于每开机修一次。
  现在把这件事搬进内核，且不需要 down/up：
    .config_init   —— probe 时写一次
    .config_aneg   —— 每次 phy_start()（即 ip link set eth0 up）前再写一次
    .read_status   —— 链路 down 时回读比对，不一致就重写并重启 ANEG（自愈）

注意：v6.12 已删除 genphy_config_init()，且 phy_probe() 里已自动调
genphy_read_abilities()。config_init 钩子里不要补任何 genphy 调用，否则
"implicit declaration of function 'genphy_config_init'" 直接编译失败。
config_aneg / read_status 里调用 genphy_config_aneg() / genphy_read_status()
是必须的，用来保留默认的 IEEE 802.3 行为（realtek.c 的 rtlgen_read_status
就是这个写法）。

用法：
  python3 kernel/patches/apply_realtek_rmii.py drivers/net/phy/realtek.c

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
#define RTL8201F_RMSR_PAGE	0x7
#define RTL8201F_RMSR_REG	0x10

/* Fill *val when this board opts in through DT; -ENOENT otherwise. */
static int rtl8201f_rmii_wanted(struct phy_device *phydev, u16 *val)
{
	struct device *dev = &phydev->mdio.dev;
	u32 rx_off = 4;

	if (!dev->of_node ||
	    !of_property_read_bool(dev->of_node, "realtek,rmii-slave"))
		return -ENOENT;

	of_property_read_u32(dev->of_node, "realtek,rmii-rx-offset", &rx_off);
	rx_off &= 0xf;

	*val = 0x1000 |		/* bit12: REF_CLK is an input (slave) */
	       0x0f00 |		/* bits11:8: tx_offset, keep default 15 */
	       (rx_off << 4) |	/* bits7:4: rx_offset, 4 on this board */
	       0x0008 |		/* bit3: RMII mode */
	       0x0002;		/* bit1: RMII data with SSD error */
	return 0;
}

/* Program + read back. Logs on every call: this is the one line that tells
 * "our value is in" apart from "PHY still running on straps".
 */
static int rtl8201f_rmii_program(struct phy_device *phydev, const char *why)
{
	struct device *dev = &phydev->mdio.dev;
	u16 val;
	int ret, check;

	if (rtl8201f_rmii_wanted(phydev, &val))
		return 0;

	ret = phy_write_paged(phydev, RTL8201F_RMSR_PAGE, RTL8201F_RMSR_REG, val);
	if (ret < 0) {
		dev_err(dev, "RTL8201F RMSR write failed: %d\n", ret);
		return ret;
	}

	/* Read back, so a page-select mismatch shows up in dmesg right now
	 * instead of as mysterious packet loss on the bench.
	 */
	check = phy_read_paged(phydev, RTL8201F_RMSR_PAGE, RTL8201F_RMSR_REG);
	if (check < 0)
		dev_warn(dev, "RTL8201F RMSR readback failed: %d\n", check);
	else if ((check & 0x1fff) != (val & 0x1fff))
		dev_warn(dev, "RTL8201F RMSR readback 0x%04x != 0x%04x (%s)\n",
			 check, val, why);
	else
		dev_info(dev, "RTL8201F RMSR -> 0x%04x (%s)\n", val, why);

	return 0;
}

static int rtl8201f_rmii_config_init(struct phy_device *phydev)
{
	struct device *dev = &phydev->mdio.dev;

	/* Say out loud when the board did not opt in: a silently skipped
	 * write looks exactly like a write that did nothing.
	 */
	if (!dev->of_node) {
		dev_info(dev, "RTL8201F rmii: no of_node, straps kept\n");
		return 0;
	}
	if (!of_property_read_bool(dev->of_node, "realtek,rmii-slave")) {
		dev_info(dev, "RTL8201F rmii: no realtek,rmii-slave, straps kept\n");
		return 0;
	}

	return rtl8201f_rmii_program(phydev, "config_init");
}

static int rtl8201f_rmii_config_aneg(struct phy_device *phydev)
{
	/* Re-assert RMSR before every negotiation start. A PHY keeps its
	 * private page registers across a warm reboot, so probe-time
	 * programming alone leaves one bad boot sticky forever.
	 */
	rtl8201f_rmii_program(phydev, "config_aneg");

	return genphy_config_aneg(phydev);
}

static int rtl8201f_rmii_read_status(struct phy_device *phydev)
{
	static unsigned int skip, cooldown;
	u16 val;
	int ret;

	ret = genphy_read_status(phydev);
	if (ret < 0)
		return ret;

	if (rtl8201f_rmii_wanted(phydev, &val))
		return 0;

	if (phydev->link) {
		/* Healthy: sample the private register once every 10 polls. */
		if (skip++ < 9)
			return 0;
		skip = 0;
	} else if (cooldown) {
		cooldown--;
		return 0;
	}

	if (phy_read_paged(phydev, RTL8201F_RMSR_PAGE, RTL8201F_RMSR_REG) == val)
		return 0;

	/* RMSR drifted back to the strap default. Re-program it, then restart
	 * autoneg so the corrected clocking is actually used. Throttled, so a
	 * write that cannot stick shows up in dmesg instead of spinning.
	 */
	cooldown = 5;
	rtl8201f_rmii_program(phydev, "drifted, link was down");
	genphy_config_aneg(phydev);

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

    # 1) insert the helpers right before the driver table
    src = src.replace(ANCHOR_TABLE, FUNC.lstrip("\n") + "\n" + ANCHOR_TABLE, 1)

    # 2) attach the three hooks to the RTL8201F entry: find its id, then the
    #    .name line inside that initializer, and insert right after it.
    i = src.index(ANCHOR_ID)
    j = src.index(NAME_LINE, i)
    k = src.index("\n", j)
    entry = ("\n\t\t.config_init\t= rtl8201f_rmii_config_init,"
             "\n\t\t.config_aneg\t= rtl8201f_rmii_config_aneg,"
             "\n\t\t.read_status\t= rtl8201f_rmii_read_status,")
    src = src[:k] + entry + src[k:]

    # 3) verify the inserts landed inside the right block
    if not (src.index(ANCHOR_ID) < src.index(".config_init\t= rtl8201f_rmii_config_init,")
            < src.index("RTL8208 Fast Ethernet")):
        die("sanity check failed: .config_init did not land in the RTL8201F entry")
    for hook in (".config_aneg\t= rtl8201f_rmii_config_aneg,",
                 ".read_status\t= rtl8201f_rmii_read_status,"):
        if not (src.index(ANCHOR_ID) < src.index(hook)
                < src.index("RTL8208 Fast Ethernet")):
            die("sanity check failed: %s did not land in the RTL8201F entry" % hook)

    with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write(src)

    print("[realtek-patch] patched %s" % path)
    print("[realtek-patch]   + rtl8201f_rmii_program() / _wanted()")
    print("[realtek-patch]   + .config_init   (probe-time program)")
    print("[realtek-patch]   + .config_aneg   (re-assert before every aneg)")
    print("[realtek-patch]   + .read_status   (self-heal when RMSR drifted)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
