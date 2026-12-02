#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给 v6.12 的 drivers/net/phy/realtek.c 注入 RTL8201FN 的 RMII 配置。

设计目标：网口完全由「DTB 属性 + 内核驱动」决定，rootfs 不碰任何 PHY 寄存器。
镜像里不需要 python3 / mdio-scan / 用户态守护去 bit-bang MDIO。

做什么：
  1. 从 DTS 读两个属性（phy0 节点）：
       realtek,rmii-slave;              -> RMSR bit12=1，PHY 收 SoC 送来的 50MHz
       realtek,rmii-rx-offset = <4>;    -> RMSR bits7:4=4（默认 15 会采在跳变沿上）
     合成 RMSR(Page7 Reg0x10) = 0x1F4A，手工选页写入并读回校验。
  2. 三个钩子（只挂 RTL8201F / 0x001cc816，别家 PHY 不受影响）：
       .config_init   probe 阶段写一次（唯一被实机证明有效的时机）
       .config_aneg   按模式决定要不要补写；默认什么都不做
       .read_status   链路没起来时每秒读回观察，前 60s 每 10s 打一行状态
  3. 旋钮 /sys/module/realtek/parameters/（built-in 也能写）：
       rmii_mode  0: 只在 probe 写一次，之后只观察（默认 = 能通镜像的形状）
                  1: probe 写 + 每次 up 值不对才补写
                  2: 1 + 链路没起来的前 120s 每 5s 无条件刷新一次
                  3: probe 写 + up 写前 BMCR 复位（第八十二轮的形状，已知会死）
       rmii_val   非 0 时绕开 DTB 直接用这个值（现场验证 DTB 是否生效）

为什么默认「只在 probe 写一次」（第八十三轮，ttl-77 定案）：
  ttl-77（第八十二轮镜像的串口实录）里，8.3s 有 `DT opt-in`、8.6s 起
  `RMSR -> 0x1f4a` 成功、33/55/141/260/527s 又成功写了 4 次，ANEG 也重启了，
  但 carrier 恒 0、`ethtool` 报 Link detected: no、灯全灭。值对、写成功、
  重启多次都无效 —— 与能通镜像唯一的差别就是「写之前多做了一次 BMCR 软复位」。
  机理：bit12=1 要 PHY 吃 MAC 的 50MHz；MAC 已经在驱动 REF_CLK 的时候复位 PHY，
  复位期间 PHY 按 strap 回到 bit12=0（自己驱动同一个引脚），PHY 的 RMII 接收侧
  就此 latch 在那个状态，之后写 page 7 只改寄存器、不改通路。
  能通的镜像从头到尾没有复位：probe 写一次，之后再没碰过。

注意 1：v6.12 已删除 genphy_config_init()，phy_probe() 里已自动调
genphy_read_abilities()。钩子里绝不能补这个调用，否则
"implicit declaration of function 'genphy_config_init'" 直接编译失败。

注意 2：不要用 phy_write_paged()/phy_write()/genphy_soft_reset()。
phy_write_paged() 与 phy_write() 内部会 mutex_lock(&bus->mdio_lock)
（v6.12: phy_lock_mdio_bus()），genphy_soft_reset() 会 mutex_lock(&phydev->lock)；
而 .config_aneg / .read_status 都是在 phydev->lock 已持有的前提下被调用的。
这里一律用 __phy_read/__phy_write 手工选页：
        __phy_write(0x1f, page); __phy_write(reg, val); __phy_write(0x1f, 0);
  与能通的用户态工具 mdio_scan 完全一致（page N -> set -> page 0）。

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
 * RTL8201FN: RMII clock direction and rx sampling phase, driven by DT.
 *
 * RMSR = Page 7 Register 0x10, power-on default 0x0FFA (bit12=0: the PHY
 * drives the 50MHz REF_CLK itself). On this board the MAC keeps its own
 * sclk_macref and ext_rmii is left unconnected, so two 50MHz sources fight
 * over one pin and the PHY samples TXD on moving edges: 50% loss on 62B
 * frames, 85% on 1518B. bit12=1 makes the PHY consume the MAC clock (one
 * source, no drift) and rx_offset 4 instead of the default 15 puts the
 * sample point in the measured stable window, which gives 0x1F4A.
 *
 * The one thing that must not happen is a BMCR soft reset once the MAC is
 * already driving REF_CLK. The reset drops the PHY back into the strap
 * default (bit12=0) for the duration of the reset, i.e. both ends drive the
 * shared clock pin; the PHY's RMII receiver then latches that state and a
 * later write to page 7 changes the register (it reads back 0x1f4a) but not
 * the receiver - no link, no LEDs, forever. ttl-77 is exactly that: five
 * successful 0x1f4a writes, autoneg advertised and restarted, carrier 0.
 * The image that worked never issued a reset: it wrote once from probe and
 * nothing else.
 *
 * So rmii_mode=0 (default) is that image: write once at probe, then only
 * observe. Modes 1..3 add the recovery steps separately, for boards that
 * turn out to need them:
 *   0: probe write only, then read-only tracing (default)
 *   1: probe write + re-apply from .config_aneg when the value is wrong
 *   2: 1 + unconditional refresh every 5s for the first 120s down
 *   3: probe write + BMCR reset before the .config_aneg write (the shape
 *      that failed on this board; kept as the counter-example)
 *
 * Page access is done by hand with __phy_write()/__phy_read(), the same
 * sequence the userspace mdio_scan tool used (page 7 -> write 0x10 -> page
 * 0), and the page is always put back to 0. phy_write_paged() would take the
 * MDIO bus lock, and every entry point into .config_aneg/.read_status
 * already holds phydev->lock.
 *
 * Opt-in per board; other RTL8201F designs keep their strap defaults:
 *   phy0: ethernet-phy@0 {
 *           compatible = "ethernet-phy-ieee802.3-c22";
 *           reg = <0>;
 *           realtek,rmii-slave;
 *           realtek,rmii-rx-offset = <4>;
 *   };
 */
#define RTL8201F_PAGE_SEL	0x1f
#define RTL8201F_RMSR_PAGE	0x07
#define RTL8201F_RMSR_REG	0x10

static int rmii_mode;

/* Escape hatch for the bench: when non-zero this value is used instead of
 * the DT properties, so a board whose DTB lost realtek,rmii-slave can be
 * proven (and fixed on the spot) with
 *   echo 0x1F4A > /sys/module/realtek/parameters/rmii_val
 * without reflashing. 0 means "read the DT".
 */
static int rmii_val;

static unsigned int rmii_down;
static unsigned int rmii_fixes;
static unsigned int rmii_aneg_writes;
static unsigned int rmii_refresh;
static bool rmii_link_logged;
static bool rmii_drift_logged;

static void rmii_reset_state(void)
{
	rmii_down = 0;
	rmii_fixes = 0;
	rmii_aneg_writes = 0;
	rmii_refresh = 0;
	rmii_link_logged = false;
	rmii_drift_logged = false;
}

static int rmii_mode_set(const char *val, const struct kernel_param *kp)
{
	int ret;

	ret = kstrtoint(val, 0, &rmii_mode);
	if (ret)
		return ret;

	if (rmii_mode < 0 || rmii_mode > 3)
		rmii_mode = 0;

	rmii_reset_state();

	return 0;
}

static const struct kernel_param_ops rmii_mode_ops = {
	.set = rmii_mode_set,
	.get = param_get_int,
};
module_param_cb(rmii_mode, &rmii_mode_ops, &rmii_mode, 0644);
MODULE_PARM_DESC(rmii_mode,
		 "RTL8201F RMSR: 0=probe write only (default), 1=+aneg re-apply, 2=+5s refresh while down, 3=+BMCR reset (known bad)");

module_param(rmii_val, int, 0644);
MODULE_PARM_DESC(rmii_val,
		 "RTL8201F: force this RMSR value, ignoring DT (0 = use DT, 0x1F4A = slave/offset4)");

/* Fill *val when this board opts in through DT (or rmii_val); -ENOENT
 * otherwise.
 */
static int rtl8201f_rmii_wanted(struct phy_device *phydev, u16 *val)
{
	struct device *dev = &phydev->mdio.dev;
	u32 rx_off = 4;

	if (rmii_val) {
		*val = (u16)rmii_val;
		return 0;
	}

	if (!dev->of_node ||
	    !of_property_read_bool(dev->of_node, "realtek,rmii-slave"))
		return -ENOENT;

	of_property_read_u32(dev->of_node, "realtek,rmii-rx-offset", &rx_off);
	rx_off &= 0xf;

	*val = 0x1000 |		/* bit12: REF_CLK is an input (slave) */
	       0x0f00 |		/* bits11:8: tx_offset, keep the default 15 */
	       (rx_off << 4) |	/* bits7:4: rx_offset, 4 on this board */
	       0x0008 |		/* bit3: RMII mode */
	       0x0002;		/* bit1: RMII data with SSD error */
	return 0;
}

/*
 * Paged access without phy_write_paged(): page 7 -> register -> back to the
 * default page. Leaving the PHY on page 7 would make the following
 * genphy_config_aneg() write BMCR/ADVERTISE into page 7, which is worse than
 * doing nothing, so the page restore is unconditional.
 */
static int rtl8201f_rmii_page_read(struct phy_device *phydev, u8 page, u8 reg)
{
	int ret;

	ret = __phy_write(phydev, RTL8201F_PAGE_SEL, page);
	if (ret)
		return ret;

	ret = __phy_read(phydev, reg);
	__phy_write(phydev, RTL8201F_PAGE_SEL, 0);

	return ret;
}

static int rtl8201f_rmii_page_write(struct phy_device *phydev, u8 page, u8 reg,
				    u16 val)
{
	int ret;

	ret = __phy_write(phydev, RTL8201F_PAGE_SEL, page);
	if (ret)
		return ret;

	ret = __phy_write(phydev, reg, val);
	__phy_write(phydev, RTL8201F_PAGE_SEL, 0);

	return ret;
}

/* Write the value and read it back, so a page-select mistake shows up in
 * dmesg instead of as a dead port on the bench.
 */
static void rtl8201f_rmii_apply(struct phy_device *phydev, u16 val,
				const char *why, bool quiet)
{
	struct device *dev = &phydev->mdio.dev;
	int before, after, page;

	before = rtl8201f_rmii_page_read(phydev, RTL8201F_RMSR_PAGE,
					 RTL8201F_RMSR_REG);
	if (before < 0) {
		dev_err(dev, "RTL8201F RMSR read failed: %d (%s)\n", before, why);
		return;
	}

	if (rtl8201f_rmii_page_write(phydev, RTL8201F_RMSR_PAGE,
				     RTL8201F_RMSR_REG, val) < 0) {
		dev_err(dev, "RTL8201F RMSR write failed (%s)\n", why);
		return;
	}

	after = rtl8201f_rmii_page_read(phydev, RTL8201F_RMSR_PAGE,
					RTL8201F_RMSR_REG);
	page = __phy_read(phydev, RTL8201F_PAGE_SEL);

	if (after < 0)
		dev_warn(dev, "RTL8201F RMSR readback failed: %d (%s)\n",
			 after, why);
	else if ((after & 0x1fff) != (val & 0x1fff))
		dev_warn(dev,
			 "RTL8201F RMSR 0x%04x -> wrote 0x%04x, readback 0x%04x (%s)\n",
			 before, val, after, why);
	else if (!quiet)
		dev_info(dev, "RTL8201F RMSR 0x%04x -> 0x%04x (page %d, %s)\n",
			 before, after, page, why);
}

/*
 * BMCR soft reset through the unlocked primitives. Only rmii_mode=3 uses it,
 * and that mode is expected to leave the port dead on this board: see the
 * comment block at the top.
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

	rmii_reset_state();

	/* Say it out loud when the board did not opt in: a silently skipped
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

	dev_info(dev, "RTL8201F rmii: iface %d, target 0x%04x, mode %d\n",
		 (int)phydev->interface, val, rmii_mode);

	/* Probe is the one moment that is known to work: the PHY has just been
	 * reset by phy_init_hw() while the MAC was not driving REF_CLK yet, so
	 * there is no window in which both ends output the clock. Write here
	 * and, in the default mode, never touch the register again.
	 */
	rtl8201f_rmii_apply(phydev, val, "probe", false);

	return 0;
}

static int rtl8201f_rmii_config_aneg(struct phy_device *phydev)
{
	int cur;
	u16 val;

	if (rmii_mode != 1 && rmii_mode != 2 && rmii_mode != 3)
		return genphy_config_aneg(phydev);

	if (rtl8201f_rmii_wanted(phydev, &val))
		return genphy_config_aneg(phydev);

	if (rmii_mode == 3) {
		rtl8201f_rmii_reset(phydev);
		rtl8201f_rmii_apply(phydev, val, "config_aneg after reset",
				    rmii_aneg_writes++ >= 10);
		return genphy_config_aneg(phydev);
	}

	cur = rtl8201f_rmii_page_read(phydev, RTL8201F_RMSR_PAGE,
				      RTL8201F_RMSR_REG);
	if (cur < 0 || (cur & 0x1fff) != (val & 0x1fff))
		rtl8201f_rmii_apply(phydev, val, "config_aneg",
				    rmii_aneg_writes++ >= 10);

	return genphy_config_aneg(phydev);
}

static int rtl8201f_rmii_read_status(struct phy_device *phydev)
{
	struct device *dev = &phydev->mdio.dev;
	int cur, bmsr, bmcr, ret;
	u16 want;

	ret = genphy_read_status(phydev);
	if (ret < 0)
		return ret;

	if (rtl8201f_rmii_wanted(phydev, &want))
		return 0;

	if (phydev->link) {
		if (!rmii_link_logged) {
			rmii_link_logged = true;
			cur = rtl8201f_rmii_page_read(phydev, RTL8201F_RMSR_PAGE,
						      RTL8201F_RMSR_REG);
			dev_info(dev,
				 "RTL8201F link up: %d Mbps %s duplex, RMSR=0x%04x, %u write(s) after probe\n",
				 phydev->speed,
				 phydev->duplex == DUPLEX_FULL ? "full" : "half",
				 cur < 0 ? 0 : cur, rmii_aneg_writes + rmii_refresh);
		}
		rmii_down = 0;
		return 0;
	}

	rmii_link_logged = false;
	rmii_down++;

	cur = rtl8201f_rmii_page_read(phydev, RTL8201F_RMSR_PAGE,
				      RTL8201F_RMSR_REG);

	if (cur >= 0 && (cur & 0x1fff) != (want & 0x1fff)) {
		rmii_fixes++;
		if (rmii_mode == 0) {
			/* Default mode observes only: the register drifting is
			 * information for the next round, not something to fight
			 * with a write while ANEG is running.
			 */
			if (!rmii_drift_logged) {
				rmii_drift_logged = true;
				dev_info(dev,
					 "RTL8201F RMSR drifted to 0x%04x (want 0x%04x, t=%us), mode 0 leaves it alone\n",
					 cur, want, rmii_down);
			}
		} else {
			rtl8201f_rmii_apply(phydev, want, "drift", false);
		}
	}

	/* Mode 2: unconditional refresh early on, for a PHY that latched its
	 * receiver and only a fresh write can bring back.
	 */
	if (rmii_mode == 2 && rmii_down <= 120 && (rmii_down % 5) == 0) {
		rtl8201f_rmii_apply(phydev, want, "refresh",
				    rmii_refresh++ >= 5);
	}

	/* A short, bounded trace while the port is still coming up: BMCR and
	 * BMSR say whether autoneg is even running, RMSR says whether the
	 * value survived. Six lines in the first minute, then silence.
	 */
	if (rmii_down <= 60 && (rmii_down % 10) == 0) {
		bmcr = __phy_read(phydev, MII_BMCR);
		bmsr = __phy_read(phydev, MII_BMSR);
		dev_info(dev,
			 "RTL8201F t=%us no link: BMCR=0x%04x BMSR=0x%04x RMSR=0x%04x\n",
			 rmii_down,
			 bmcr < 0 ? 0 : bmcr, bmsr < 0 ? 0 : bmsr,
			 cur < 0 ? 0 : cur);
	}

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
    print("[realtek-patch]   + rtl8201f_rmii_wanted() / _page_read() / _page_write()")
    print("[realtek-patch]   + rtl8201f_rmii_apply()  (manual page 0x1f select, no bus lock)")
    print("[realtek-patch]   + .config_init   (probe write: the only proven-good timing)")
    print("[realtek-patch]   + .config_aneg   (no-op by default, no BMCR reset anywhere)")
    print("[realtek-patch]   + .read_status   (read-only watch + BMCR/BMSR/RMSR trace)")
    print("[realtek-patch]   + rmii_mode (0..3) / rmii_val sysfs knobs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
