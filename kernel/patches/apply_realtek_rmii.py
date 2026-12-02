#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RTL8201F 的 RMII 主/从模式与采样相位：DTS 描述意图，内核负责执行 + 自愈。

背景（本板实测定案）：
  RMSR = Page7 Reg0x10，上电默认 0x0FFA（bit12=0，PHY 自己输出 50MHz）。
  本板 PHY 主控 + SoC 自有 sclk_macref 是两个不同源的 50MHz，相位持续漂移，
  采样点周期性踩到跳变沿 -> 逐位出错。切到 bit12=1（PHY 收 SoC 的时钟）后两端
  同源，漂移消失；rx_offset 从 15 挪到 4 落在实测稳定窗口。目标值 0x1F4A。

第八十轮实机结论（三次对照，决定了本文件的形状）：
  1) 老镜像（内核不碰 RMSR，rootfs 守护在 ip link up 之后用 mdio-scan 写）
     -> 每次开机都通
  2) 新镜像只在 .config_init（probe，8.2s，EMAC 未使能）写
     -> RJ45 灯全灭、BMSR 无链路、ANEG 永不完成、强制 100F/10M 无效、
        断电冷启动也修不回来
  3) 新镜像在 .config_init + .config_aneg + 守护 3 轮 down/up 共写 5 次
     -> 时间戳 8.211 / 8.402 / 29.580 / 42.667 / 55.760 全部 0x1f4a，仍然无链路
  =>「值对 + 写在 ip link up 之后」都不够。8.211 那一次一旦在 EMAC 使能之前
     把 REF_CLK 方向翻过去，PHY 的 RMII 侧就锁死在坏状态，后续重写同一个值
     无法恢复（arc_emac_open() 才置 R_CTRL.EN_MASK，见 emac_main.c）。

所以默认策略（rmii_mode=1）改成「先起来，再切换」：
  开机保持 strap 默认 0x0FFA -> 链路先在主控档建立 -> 在 .read_status 里看到
  link=1 才动手：先做一次 PHY 软复位清掉之前的状态，再写 0x1F4A，再重启自协商。
  切换后若链路在 20 秒内没回来，自动退回 0x0FFA 并放弃（至少留一条能用的链路）。

运行时可以在不刷机的情况下换策略（module_param，built-in 也能写）：
  cat /sys/module/realtek/parameters/rmii_mode
  echo 0 > /sys/module/realtek/parameters/rmii_mode   # 只在 probe 写（旧行为）
  echo 1 > /sys/module/realtek/parameters/rmii_mode   # 先起来再切（默认）
  echo 2 > /sys/module/realtek/parameters/rmii_mode   # 完全不写，验证 strap 默认
  改完 ip link set eth0 down; ip link set eth0 up 生效。

注意：v6.12 已删除 genphy_config_init()，且 phy_probe() 里已自动调
genphy_read_abilities()。config_init 钩子里不要补任何 genphy 调用，否则
"implicit declaration of function 'genphy_config_init'" 直接编译失败。

用法：
  python3 kernel/patches/apply_realtek_rmii.py drivers/net/phy/realtek.c

幂等：已注入则返回 0；锚点缺失则返回 1（让 CI 立即失败，不产出半成品镜像）。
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
#define RTL8201F_RMSR_STRAP	0x0ffa

/*
 * 0: program in .config_init/.config_aneg only (what failed on the bench:
 *    probe runs before arc_emac_open() sets R_CTRL.EN_MASK, and flipping the
 *    REF_CLK direction there latches the RMII side dead)
 * 1: leave the strap default until the copper link is actually up, then soft
 *    reset + program + restart aneg (default)
 * 2: never program, keep the strap default (diagnostic)
 */
static int rmii_mode = 1;
module_param(rmii_mode, int, 0644);
MODULE_PARM_DESC(rmii_mode,
		 "RTL8201F RMII switch timing: 0=probe, 1=after link up (default), 2=never");

static unsigned int rmii_tries;
static unsigned int rmii_down_polls;
static bool rmii_gave_up;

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

/* Write an explicit value + read back. Logs on every call: this is the one
 * line that tells "our value is in" apart from "PHY still on straps".
 */
static int rtl8201f_rmii_set(struct phy_device *phydev, u16 val, const char *why)
{
	struct device *dev = &phydev->mdio.dev;
	int ret, check;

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
	u16 val;

	/* Say out loud when the board did not opt in: a silently skipped
	 * write looks exactly like a write that did nothing.
	 */
	if (!dev->of_node) {
		dev_info(dev, "RTL8201F rmii: no of_node, straps kept\n");
		return 0;
	}
	if (rtl8201f_rmii_wanted(phydev, &val)) {
		dev_info(dev, "RTL8201F rmii: no realtek,rmii-slave, straps kept\n");
		return 0;
	}
	if (rmii_mode != 0) {
		dev_info(dev, "RTL8201F rmii: mode %d, deferred until link is up\n",
			 rmii_mode);
		return 0;
	}

	return rtl8201f_rmii_set(phydev, val, "config_init (mode 0)");
}

static int rtl8201f_rmii_config_aneg(struct phy_device *phydev)
{
	u16 val;

	/* Only mode 0 writes here; it is kept so the failing configuration can
	 * still be reproduced from the command line (realtek.rmii_mode=0).
	 */
	if (rmii_mode == 0 && !rtl8201f_rmii_wanted(phydev, &val))
		rtl8201f_rmii_set(phydev, val, "config_aneg (mode 0)");

	return genphy_config_aneg(phydev);
}

static int rtl8201f_rmii_read_status(struct phy_device *phydev)
{
	u16 want;
	int cur, ret;

	ret = genphy_read_status(phydev);
	if (ret < 0)
		return ret;

	if (rmii_mode == 2 || rmii_gave_up)
		return 0;
	if (rtl8201f_rmii_wanted(phydev, &want))
		return 0;

	cur = phy_read_paged(phydev, RTL8201F_RMSR_PAGE, RTL8201F_RMSR_REG);
	if (cur < 0)
		return 0;

	/* Already switched: watch whether the link survives the new clocking. */
	if (rmii_tries && (cur & 0x1fff) == (want & 0x1fff)) {
		if (phydev->link) {
			rmii_down_polls = 0;
		} else if (++rmii_down_polls > 20) {
			rmii_gave_up = true;
			dev_warn(&phydev->mdio.dev,
				 "RTL8201F rmii: link gone 20s after switch, back to strap default\n");
			rtl8201f_rmii_set(phydev, RTL8201F_RMSR_STRAP,
					  "revert to strap default");
			genphy_config_aneg(phydev);
		}
		return 0;
	}

	if ((cur & 0x1fff) == (want & 0x1fff))
		return 0;		/* already there */

	if (rmii_mode != 1)
		return 0;
	if (!phydev->link)
		return 0;		/* wait for the first link on straps */
	if (rmii_tries >= 3)
		return 0;

	/* Link is up on the strap default. Soft reset clears whatever state the
	 * PHY latched before the MAC was enabled, then program the new clock
	 * direction with the MAC clock actually running, then renegotiate.
	 */
	rmii_tries++;
	dev_info(&phydev->mdio.dev,
		 "RTL8201F rmii: link up on straps, switching (try %u/3)\n",
		 rmii_tries);
	genphy_soft_reset(phydev);
	rtl8201f_rmii_set(phydev, want, "switched after link up");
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
    print("[realtek-patch]   + rtl8201f_rmii_wanted() / _set()")
    print("[realtek-patch]   + .config_init   (mode 0 only: probe-time program)")
    print("[realtek-patch]   + .config_aneg   (mode 0 only: re-assert)")
    print("[realtek-patch]   + .read_status   (mode 1: switch after link up)")
    print("[realtek-patch]   + realtek.rmii_mode sysfs knob")
    return 0


if __name__ == "__main__":
    sys.exit(main())
