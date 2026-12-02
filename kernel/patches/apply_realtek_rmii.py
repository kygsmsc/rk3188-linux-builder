#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RTL8201F 的 RMII 主/从模式与采样相位：DTS 描述意图，内核负责执行。

背景（本板实测定案）：
  RMSR = Page7 Reg0x10，上电默认 0x0FFA（bit12=0，PHY 自己输出 50MHz）。
  本板 PHY 主控 + SoC 自有 sclk_macref 是两个不同源的 50MHz，相位持续漂移，
  采样点周期性踩到跳变沿 -> 逐位出错。切到 bit12=1（PHY 收 SoC 的时钟）后两端
  同源，漂移消失；rx_offset 从 15 挪到 4 落在实测稳定窗口。目标值 0x1F4A。

实机时间线（决定了默认值为什么是 7）：
  A) ttl-74：只有一个 .config_init 钩子，probe 时（8.19s）写一次 0x1f4a
     -> 38.53s 链路起来，42.62s DHCP 拿到 192.168.0.102。**能通。**
  B) ttl-76：.config_init + .config_aneg + 守护 3 轮 down/up，共写 5 次
     （8.211 / 8.402 / 29.580 / 42.667 / 55.760，全部 0x1f4a）
     -> RJ45 灯全灭、BMSR 无链路、强制 100F/10M 无效、断电冷启动也不恢复。
  C) rmii_mode=1（完全不写，等链路在 strap 默认档自己起来再切）
     -> 整个开机过程一次没写，**依然没有链路**，连"link up on straps"都没出现。
  => 结论一：本板在 strap 默认档 0x0FFA 下压根不建立链路，所以"先起来再切"
     这条路是死路，永远等不到触发条件。
  => 结论二：A 和 B 在 PHY 侧的唯一差别就是"多写了一次"（8.402 那次在 ANEG
     进行中又写了一遍 RMSR，而写 paged 寄存器要切 page select 0x1F）。
     所以回归点是"多写"，不是"写太早"。默认值因此回到 A 的形状。

因此默认 rmii_mode=7 = 只在 .config_init 写一次，其它钩子一律不碰寄存器，
等价于 ttl-74 那份能工作的镜像。

运行时可以在不刷机的情况下换策略（module_param_cb，built-in 也能写，
写入时会清空内部状态，配合 down/up 即可做一次干净的 A/B）：

  cat /sys/module/realtek/parameters/rmii_mode
  echo 7 > /sys/module/realtek/parameters/rmii_mode   # probe 写一次（默认，= ttl-74）
  echo 0 > /sys/module/realtek/parameters/rmii_mode   # probe + 每次 aneg 都写（= ttl-76，已知失败）
  echo 3 > /sys/module/realtek/parameters/rmii_mode   # 只在 EMAC 使能后第一次 aneg 写一次
  echo 4 > /sys/module/realtek/parameters/rmii_mode   # 同 3，但写之前先 BMCR 软复位
  echo 5 > /sys/module/realtek/parameters/rmii_mode   # 开链路 8 秒后才写（模拟老镜像的"晚写"）
  echo 6 > /sys/module/realtek/parameters/rmii_mode   # 同 5，但写之前先软复位
  echo 1 > /sys/module/realtek/parameters/rmii_mode   # 等链路起来再切（本板死路，留作对照）
  echo 2 > /sys/module/realtek/parameters/rmii_mode   # 完全不写（纯诊断）
  ip link set eth0 down; ip link set eth0 up           # 让新模式跑一遍

注意 1：v6.12 已删除 genphy_config_init()，且 phy_probe() 里已自动调
genphy_read_abilities()。config_init 钩子里不要补任何 genphy 调用，否则
"implicit declaration of function 'genphy_config_init'" 直接编译失败。

注意 2：不要用 genphy_soft_reset()。它内部走 phy_modify() -> mutex_lock(&phydev->lock)，
而 SIOCSMIIREG（mii-tool -F 等）会带着这把锁调 .config_aneg，会死锁。
这里改用 __phy_read/__phy_write 手工做 BMCR 复位（phy_write_paged 本身也不上锁，
见 v6.12 phy-core.c）。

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
 * Where to program RMSR. On this board the strap default never brings the
 * copper link up at all, so "wait until link is up" can never fire; and
 * programming more than once (probe + every aneg) kills the link outright.
 * The only shape that has ever worked on the bench is "once, at probe".
 *
 * 7: probe (.config_init) only, once            <- default, == working image
 * 0: probe + every .config_aneg                 <- the regression, reproducible
 * 3: first .config_aneg only (EMAC already on)
 * 4: as 3, but BMCR-reset the PHY first
 * 5: from .read_status, ~8s after open
 * 6: as 5, but BMCR-reset the PHY first
 * 1: after the copper link came up on straps    <- dead end on this board
 * 2: never program (diagnostic)
 */
static int rmii_mode = 7;

static unsigned int rmii_tries;
static unsigned int rmii_polls;
static unsigned int rmii_down_polls;
static bool rmii_gave_up;

static int rmii_mode_set(const char *val, const struct kernel_param *kp)
{
	int ret;

	ret = kstrtoint(val, 0, &rmii_mode);
	if (ret)
		return ret;

	rmii_tries = 0;
	rmii_polls = 0;
	rmii_down_polls = 0;
	rmii_gave_up = false;

	return 0;
}

static const struct kernel_param_ops rmii_mode_ops = {
	.set = rmii_mode_set,
	.get = param_get_int,
};
module_param_cb(rmii_mode, &rmii_mode_ops, &rmii_mode, 0644);
MODULE_PARM_DESC(rmii_mode,
		 "RTL8201F RMSR programming point: 7=probe once (default), 0=probe+aneg, 3/4=at open, 5/6=delayed, 1=after link up, 2=never");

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

/*
 * BMCR soft reset through the unlocked primitives.
 * genphy_soft_reset() would take phydev->lock, but SIOCSMIIREG reaches
 * .config_aneg with that lock already held, so calling it here can deadlock.
 */
static void rtl8201f_rmii_reset(struct phy_device *phydev)
{
	int i;

	__phy_write(phydev, MII_BMCR, BMCR_RESET);
	for (i = 0; i < 100; i++) {
		if (!(__phy_read(phydev, MII_BMCR) & BMCR_RESET))
			break;
		msleep(20);
	}
	__phy_write(phydev, MII_BMCR, BMCR_ANENABLE | BMCR_ANRESTART);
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
	if (rmii_mode != 0 && rmii_mode != 7) {
		dev_info(dev, "RTL8201F rmii: mode %d, not programmed at probe\n",
			 rmii_mode);
		return 0;
	}

	return rtl8201f_rmii_set(phydev, val,
				 rmii_mode == 7 ? "config_init (mode 7, once)"
						: "config_init (mode 0)");
}

static int rtl8201f_rmii_config_aneg(struct phy_device *phydev)
{
	u16 val;

	if (rmii_mode == 0) {
		/* ttl-76 shape: writing again while ANEG is running is what
		 * broke the link. Kept so the failure stays reproducible.
		 */
		if (!rtl8201f_rmii_wanted(phydev, &val))
			rtl8201f_rmii_set(phydev, val, "config_aneg (mode 0)");
	} else if ((rmii_mode == 3 || rmii_mode == 4) &&
		   !rmii_gave_up && !rmii_tries) {
		/* arc_emac_open() sets R_CTRL.EN_MASK right before phy_start(),
		 * and this runs from the aneg the state machine kicks off after
		 * that, so the MAC clock is running by now.
		 */
		if (!rtl8201f_rmii_wanted(phydev, &val)) {
			rmii_tries = 1;
			dev_info(&phydev->mdio.dev,
				 "RTL8201F rmii: programmed at open (mode %d)\n",
				 rmii_mode);
			if (rmii_mode == 4)
				rtl8201f_rmii_reset(phydev);
			rtl8201f_rmii_set(phydev, val, "config_aneg (post-EMAC)");
		}
	}

	return genphy_config_aneg(phydev);
}

static int rtl8201f_rmii_read_status(struct phy_device *phydev)
{
	u16 want;
	int ret;

	ret = genphy_read_status(phydev);
	if (ret < 0)
		return ret;

	/* Modes that program once from probe have nothing to supervise here:
	 * the working image never touched RMSR again either.
	 */
	if (rmii_mode == 0 || rmii_mode == 2 || rmii_mode == 7 || rmii_gave_up)
		return 0;

	if (rtl8201f_rmii_wanted(phydev, &want))
		return 0;

	if (rmii_mode == 1) {
		if (!rmii_tries) {
			if (!phydev->link)
				return 0;	/* never happens on this board */
			rmii_tries = 1;
			dev_info(&phydev->mdio.dev,
				 "RTL8201F rmii: link up on straps, switching\n");
			rtl8201f_rmii_reset(phydev);
			rtl8201f_rmii_set(phydev, want, "switched after link up");
			genphy_config_aneg(phydev);
			return 0;
		}
	} else if ((rmii_mode == 5 || rmii_mode == 6) && !rmii_tries) {
		/* "Write late", like the old userspace mdio-scan did. One poll
		 * per second, so 8 polls is roughly 8 seconds after open.
		 */
		if (++rmii_polls < 8)
			return 0;
		rmii_tries = 1;
		dev_info(&phydev->mdio.dev,
			 "RTL8201F rmii: programmed %us after open (mode %d)\n",
			 rmii_polls, rmii_mode);
		if (rmii_mode == 6)
			rtl8201f_rmii_reset(phydev);
		rtl8201f_rmii_set(phydev, want, "delayed program");
		genphy_config_aneg(phydev);
		return 0;
	}

	if (!rmii_tries)
		return 0;

	/* We programmed: if the link never comes back, undo it so the box at
	 * least keeps a PHY in its power-on state instead of a dead one.
	 */
	if (phydev->link) {
		rmii_down_polls = 0;
		return 0;
	}
	if (++rmii_down_polls <= 25)
		return 0;

	rmii_gave_up = true;
	dev_warn(&phydev->mdio.dev,
		 "RTL8201F rmii: no link 25s after programming (mode %d), back to strap default\n",
		 rmii_mode);
	rtl8201f_rmii_set(phydev, RTL8201F_RMSR_STRAP, "revert to strap default");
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
    print("[realtek-patch]   + rtl8201f_rmii_wanted() / _set() / _reset()")
    print("[realtek-patch]   + .config_init   (modes 0/7: probe-time program)")
    print("[realtek-patch]   + .config_aneg   (mode 0: re-write; modes 3/4: at open)")
    print("[realtek-patch]   + .read_status   (modes 5/6 delayed, 1 after link, supervision)")
    print("[realtek-patch]   + realtek.rmii_mode sysfs knob (default 7)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
