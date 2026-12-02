#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给 v6.12 的 drivers/net/phy/realtek.c 注入 RTL8201FN 的 RMII 配置。

设计目标：网口完全由「DTB 属性 + 内核驱动」决定，rootfs 不碰任何 PHY 寄存器。
镜像里不再需要 python3 / mdio-scan / 用户态守护去 bit-bang MDIO。

做什么：
  1. 从 DTS 读两个属性（phy0 节点）：
       realtek,rmii-slave;              -> RMSR bit12=1，PHY 收 SoC 送来的 50MHz
       realtek,rmii-rx-offset = <4>;    -> RMSR bits7:4=4（默认 15 会采在跳变沿上）
     合成 RMSR(Page7 Reg0x10) = 0x1F4A，用 phy_write_paged() 写入并读回校验。
  2. 挂三个钩子（只挂 RTL8201F / 0x001cc816 那一条，别家 PHY 不受影响）：
       .config_init   probe/phy_init_hw 阶段：一个字都不写，只打一行日志
       .config_aneg   每次 phy_start_aneg（= 每次 ip link up）：复位 + 写
       .read_status   只做看门狗，绝不写回 strap 档位
  3. 一个 module_param_cb 旋钮 rmii_mode（built-in 也能写），默认 0，只留三个值：
       0: 每次 aneg 先 BMCR 复位再写（默认，生产用这个）
       1: 每次 aneg 写，但不复位
       2: up 之后约 8s 在 .read_status 里写（对照用）

为什么写入点在 .config_aneg 而不是 .config_init（本板唯一的关键）：
  bit12=1 的语义是"我等 MAC 送 50MHz 过来"。这颗 SoC 的 MAC 要等 arc_emac_open()
  置了 R_CTRL.EN_MASK 才开始输出该时钟，而 .config_init 挂在 phy_probe()/
  phy_init_hw() 上，早于 arc_emac_open()。在"没有时钟"的时候把 PHY 切成从属，
  PHY 的 RMII 接收侧就锁在等时钟的状态：之后时钟来了、把同一个 0x1F4A 重写十遍，
  链路也不会回来（第七十九/八十轮实机：5 次写入全部读回 0x1f4a，RJ45 灯全灭）。
  只有 BMCR bit15 软复位能解，而 reboot 不掉 3.3V，坏状态还会跨软重启继承。
  所以：写入必须发生在 EMAC 已使能之后，且写之前先复位。

注意 1：v6.12 已删除 genphy_config_init()，phy_probe() 里已自动调
genphy_read_abilities()。钩子里绝不能补这个调用，否则
"implicit declaration of function 'genphy_config_init'" 直接编译失败。

注意 2：不要用 genphy_soft_reset()。它内部走 phy_modify() -> mutex_lock(&phydev->lock)，
而 SIOCSMIIREG（mii-tool -F 等）会带着这把锁调 .config_aneg，会死锁。
这里改用 __phy_read/__phy_write 手工做 BMCR 复位（phy_write_paged 本身也不上锁）。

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
 * generates the 50MHz REF_CLK itself). On this board the MAC keeps its own
 * sclk_macref and ext_rmii is left unconnected, so two 50MHz sources drift
 * and the PHY samples TXD on moving edges: 50% loss on 62B frames, 85% on
 * 1518B. bit12=1 makes the PHY consume the MAC clock (one source, no drift)
 * and rx_offset 4 instead of the default 15 puts the sample point in the
 * measured stable window, which gives 0x1F4A.
 *
 * Where the write happens matters as much as the value:
 * bit12=1 means "expect REF_CLK from the MAC", and the SoC only drives that
 * clock once arc_emac_open() sets R_CTRL.EN_MASK. .config_init runs from
 * phy_probe()/phy_init_hw(), i.e. before arc_emac_open(), so programming
 * there latches the PHY's RMII receiver while no clock exists: the link
 * never comes up, and rewriting the same value later does not help, only a
 * BMCR reset does. Hence the write lives in .config_aneg, which
 * phy_start_aneg() reaches on every `ip link up` (always after the MAC clock
 * is running), and it is preceded by a BMCR reset so a PHY left latched by
 * an earlier boot starts from a known state.
 *
 * Opt-in per board; other RTL8201F designs keep their strap defaults:
 *   phy0: ethernet-phy@0 {
 *           compatible = "ethernet-phy-ieee802.3-c22";
 *           reg = <0>;
 *           realtek,rmii-slave;
 *           realtek,rmii-rx-offset = <4>;
 *   };
 */
#define RTL8201F_RMSR_PAGE	0x7
#define RTL8201F_RMSR_REG	0x10

/*
 * Programming point. 0 is the default and the only value needed in
 * production; 1 and 2 exist so a board that thinks differently can be
 * A/B-ed without reflashing:
 *   0: every .config_aneg, BMCR reset first   (default)
 *   1: every .config_aneg, no reset
 *   2: ~8s after open, from .read_status
 */
static int rmii_mode;

/* RMSR still has to be applied on the next .config_aneg. Cleared once the
 * write happened, set again when the link goes away, so that every
 * `ip link up` re-applies it.
 */
static bool rmii_armed = true;
static unsigned int rmii_polls;
static unsigned int rmii_down_polls;
static unsigned int rmii_wait = 25;

static void rmii_reset_state(void)
{
	rmii_armed = true;
	rmii_polls = 0;
	rmii_down_polls = 0;
	rmii_wait = 25;
}

static int rmii_mode_set(const char *val, const struct kernel_param *kp)
{
	int ret;

	ret = kstrtoint(val, 0, &rmii_mode);
	if (ret)
		return ret;

	if (rmii_mode < 0 || rmii_mode > 2)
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
		 "RTL8201F RMSR programming point: 0=aneg with BMCR reset (default), 1=aneg without reset, 2=8s after open");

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
	       0x0f00 |		/* bits11:8: tx_offset, keep the default 15 */
	       (rx_off << 4) |	/* bits7:4: rx_offset, 4 on this board */
	       0x0008 |		/* bit3: RMII mode */
	       0x0002;		/* bit1: RMII data with SSD error */
	return 0;
}

/* Write the value and read it back, so a page-select mismatch shows up in
 * dmesg right away instead of as mysterious packet loss on the bench.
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
 *
 * The reset is not cosmetic: page 7 content survives a reboot (3.3V never
 * drops), so a PHY left latched by an earlier boot stays latched until
 * BMCR bit15 is written.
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

	/* Nothing to do here: no REF_CLK exists yet, see the comment block at
	 * the top of this file. The write happens in .config_aneg.
	 */
	dev_info(dev,
		 "RTL8201F rmii: DT opt-in, RMSR deferred until EMAC is up (mode %d)\n",
		 rmii_mode);

	return 0;
}

static int rtl8201f_rmii_config_aneg(struct phy_device *phydev)
{
	u16 val;

	if ((rmii_mode == 0 || rmii_mode == 1) && rmii_armed) {
		if (!rtl8201f_rmii_wanted(phydev, &val)) {
			/* arc_emac_open() sets R_CTRL.EN_MASK and only then
			 * calls phy_start(), whose phy_start_aneg() gets here:
			 * the MAC clock is running by now, which is the only
			 * moment bit12=1 can be programmed safely.
			 */
			rmii_armed = false;
			rmii_down_polls = 0;
			if (rmii_mode == 0)
				rtl8201f_rmii_reset(phydev);
			rtl8201f_rmii_set(phydev, val, "config_aneg (EMAC up)");
		}
	}

	return genphy_config_aneg(phydev);
}

static int rtl8201f_rmii_read_status(struct phy_device *phydev)
{
	u16 want;
	unsigned int waited;
	int ret;

	ret = genphy_read_status(phydev);
	if (ret < 0)
		return ret;

	rmii_polls++;

	if (rtl8201f_rmii_wanted(phydev, &want))
		return 0;

	if (rmii_mode == 2 && rmii_armed) {
		/* One poll per second, so 8 polls is roughly 8s after open:
		 * the timing the old userspace tool effectively used.
		 */
		if (rmii_polls < 8)
			return 0;
		rmii_armed = false;
		rtl8201f_rmii_set(phydev, want, "8s after open (mode 2)");
		genphy_config_aneg(phydev);
		return 0;
	}

	if (phydev->link) {
		rmii_down_polls = 0;
		rmii_wait = 25;
		return 0;
	}

	rmii_down_polls++;

	/* Re-arm quietly after ~2s so a following `ip link up` (or any
	 * phy_start_aneg) reprograms RMSR before ANEG restarts. No register
	 * is touched in this branch.
	 */
	if (!rmii_armed && rmii_down_polls == 2)
		rmii_armed = true;

	/* Link stayed down: reprogram ourselves, with a doubling backoff so a
	 * board with the cable pulled is not reset every 25s forever.
	 * Never write 0x0FFA back: that strap value is the 50-85% loss state
	 * here, i.e. "give up" would equal "break the port".
	 */
	if (rmii_down_polls < rmii_wait)
		return 0;

	waited = rmii_wait;
	rmii_down_polls = 0;
	rmii_wait *= 2;
	if (rmii_wait > 600)
		rmii_wait = 600;
	rmii_armed = true;

	dev_info(&phydev->mdio.dev,
		 "RTL8201F rmii: no link for %us, re-programming (next retry in %us)\n",
		 waited, rmii_wait);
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
    print("[realtek-patch]   + .config_init   (no write at probe: REF_CLK not running yet)")
    print("[realtek-patch]   + .config_aneg   (BMCR reset + write 0x1F4A on every ip link up)")
    print("[realtek-patch]   + .read_status   (watchdog: re-arm / re-program, 25s doubling backoff)")
    print("[realtek-patch]   + rmii_mode sysfs knob (default 0 = reset+write)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
