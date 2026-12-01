#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RK3188 MDIO 引脚探测工具 v3（直接读写 GPIO / GRF 寄存器，绕过 pinctrl 与 mdio-gpio 驱动）

v3 相对 v2 的改动（重要）：
  1) 修掉 safe/hold/free/pin/dump 没有 return 导致的 TypeError 崩溃。
  2) 安全脚判定不再解析 /sys/kernel/debug/pinctrl/*/pinmux-pins 的文本
     （6.12 的 pinctrl_pins_show 根本不打印 "UNCLAIMED"，v2 永远只能匹配到 0 个脚，
       ctl 于是空转，sweep 则退化成"全部 128 脚"从而写崩 GPIO0/1 上的闪存与 PMIC）。
     改为：自己读 GRF 的 iomux 寄存器，mux==0 才是"当前就是 GPIO"的脚，才允许碰。
  3) hold 前把该脚的 复用值/方向/输出值 存到 /tmp/mdio-scan-orig.json，
     free 时原样恢复；free all 可一次恢复全部。Ctrl-C 打断也不会留下"常高脚"。
  4) bank0 / bank1 默认整组拉黑（闪存、PMIC、eMMC、UART2 都在里面），要碰必须 --force。

为什么要有它：
  ttl-17（硬件 MDIO）和 ttl-19（GPIO bit-bang，D1/D0）在 RTL8201FN 上都是 0~7 地址全 missing；
  ttl-20 的 62 条总线扫频版又因为 pinctrl 占用（gpiod 返回 -EBUSY）只有 7 条真的跑到了。
  要不受 pinctrl 限制地逐脚试，只能直接写寄存器。

寄存器依据：
  RK3188 TRM V1.3 §38.4 —— GPIO_SWPORTA_DR 0x00 / GPIO_SWPORTA_DDR 0x04 / GPIO_EXT_PORTA 0x50，
  每个 port 一个 32 位寄存器（不是 _L/_H 拆分）。
  GRF（基址 0x20008000）iomux：GRF_GPIOxA_IOMUX 起于 0x60，每 bank 0x10、每 8 脚一组 4 字节，
  每脚 2 bit，值 0 = GPIO。

用法（root 下）：
  mdio-scan                      # 打印帮助
  mdio-scan safe                 # 列出 bank3 里可安全操作的引脚（含 mux/dir/level）
  mdio-scan safe --list          # 只打印脚号，方便 shell 循环
  mdio-scan safe --bank=2 --any  # 放宽：连 mux!=0 的也算进来（危险，会抢别人的功能脚）
  mdio-scan pin 120              # 看某个脚：复用值/方向/电平
  mdio-scan scan 121 120         # 默认在 MDC=121(GPIO3_D1)/MDIO=120(GPIO3_D0) 上扫 0~7
  mdio-scan wake                 # 先把 GPIO3_D2(122) 拉高给 PHY 上电，再扫 121/120 的 0~7
  mdio-scan regs 3               # 读 PHY 地址 3 的 0~5 号寄存器（ID/状态/控制）
  mdio-scan wake --clk           # 拉高 122 + 把 GPIO3_C5(117) 切到 rmii_clkout（给 PHY 送 50MHz）
  mdio-scan probe                # 按住 122 后，逐个把候选脚拉高/拉低，每次扫 D1/D0（找 PHY 供电脚）
  mdio-scan mux 117 2            # 直接改某只脚的 iomux（0=GPIO / 2=功能2，仅限 bank3）
  mdio-scan sweep --adj          # 只扫相邻脚对（v4 的旧行为），默认扫全组合
  mdio-scan hold 96              # 把某个脚拉高并保持（配合"看 RJ45 灯"判定复位/供电脚）
  mdio-scan hold 96 low          # 拉低并保持
  mdio-scan hold 0 low --force   # 对 bank0/bank1 的脚放行（已实测 GPIO0_A0 是 PHY 使能脚）
  mdio-scan free 96              # 恢复到 hold 之前的状态
  mdio-scan free all             # 恢复全部（Ctrl-C 打断后跑这个收尾）
  mdio-scan ctl                  # 逐个把安全脚拉高，再看 D1/D0 上有没有 PHY 应答
  mdio-scan sweep                # 相邻安全脚对正反极性扫 0~7（只在 bank3）
  mdio-scan dump                 # 打印 4 个 bank 的 DR/DDR/EXT
"""

import glob
import json
import mmap
import os
import sys
import time

GPIO_BASE = [0x2000A000, 0x2003C000, 0x2003E000, 0x20080000]
GRF_BASE = 0x20008000
REG_DR = 0x00
REG_DDR = 0x04
REG_EXT = 0x50
PAGE = 4096

D = 3e-6
BAD_IDS = (0x00000000, 0x0000FFFF, 0xFFFFFFFF, 0xFFFF0000, 0x0000FFFE)

STATE_FILE = "/tmp/mdio-scan-orig.json"

# 整组拉黑：bank0 有 SPI Flash / PMIC(I2C)，bank1 有 eMMC / UART2(console)
BLACK_BANKS = (0, 1)
# bank3 上正在被我们 DTS 使用的脚：C0~C7 是 RMII，D0/D1 是 MDC/MDIO，都不当控制脚
EMAC_RMII = tuple(range(112, 120))
MDIO_PINS = (120, 121)


def pin_name(num):
    bank = num // 32
    grp = "ABCD"[(num % 32) // 8]
    idx = num % 8
    return "GPIO%d_%s%d" % (bank, grp, idx)


class Mem(object):
    def __init__(self):
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.maps = {}

    def _page(self, addr):
        base = addr & ~(PAGE - 1)
        m = self.maps.get(base)
        if m is None:
            m = mmap.mmap(self.fd, PAGE, mmap.MAP_SHARED,
                          mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
            self.maps[base] = m
        return m, addr - base

    def rd(self, addr):
        m, o = self._page(addr)
        return int.from_bytes(m[o:o + 4], "little")

    def wr(self, addr, val):
        m, o = self._page(addr)
        m[o:o + 4] = (val & 0xFFFFFFFF).to_bytes(4, "little")


class Pin(object):
    def __init__(self, mem, num):
        self.mem = mem
        self.num = num
        self.bank = num // 32
        self.idx = num % 32
        self.base = GPIO_BASE[self.bank]

    def set_dir(self, out):
        a = self.base + REG_DDR
        v = self.mem.rd(a)
        if out:
            v |= (1 << self.idx)
        else:
            v &= ~(1 << self.idx)
        self.mem.wr(a, v)

    def set(self, val):
        a = self.base + REG_DR
        v = self.mem.rd(a)
        if val:
            v |= (1 << self.idx)
        else:
            v &= ~(1 << self.idx)
        self.mem.wr(a, v)

    def get(self):
        return (self.mem.rd(self.base + REG_EXT) >> self.idx) & 1

    def _iomux_addr_bit(self):
        off = 0x60 + (self.bank * 4 + self.idx // 8) * 4
        return GRF_BASE + off, (self.idx % 8) * 2

    def mux_get(self):
        a, b = self._iomux_addr_bit()
        return (self.mem.rd(a) >> b) & 3

    def mux_set(self, val):
        a, b = self._iomux_addr_bit()
        v = self.mem.rd(a)
        self.mem.wr(a, (v & ~(3 << b)) | ((val & 3) << b))

    def mux_gpio(self):
        self.mux_set(0)

    def dir_out(self):
        return bool((self.mem.rd(self.base + REG_DDR) >> self.idx) & 1)

    def snapshot(self):
        return {"mux": self.mux_get(), "out": self.dir_out(), "dr": self.get()}

    def restore(self, s):
        self.mux_set(s["mux"])
        if s["out"]:
            self.set(1 if s["dr"] else 0)
            self.set_dir(True)
        else:
            self.set_dir(False)


def load_state():
    try:
        return json.load(open(STATE_FILE))
    except Exception:
        return {}


def save_state(st):
    try:
        json.dump(st, open(STATE_FILE, "w"))
    except Exception:
        pass


def parse_banks(args, default=(3,)):
    banks = default
    if "--all" in args:
        banks = (0, 1, 2, 3)
    for a in args:
        if a.startswith("--bank="):
            banks = tuple(int(x) for x in a.split("=", 1)[1].split(","))
    return banks


def held_pins():
    out = set()
    for k in load_state().keys():
        if str(k).isdigit():
            out.add(int(k))
    return out


def safe_pins(mem, banks, any_mux=False, force=False, with_mdio=True):
    """自己读 iomux 判断：mux==0（当前就是 GPIO）且在允许的 bank 内才返回。
    with_mdio=True 时把 D0/D1(120/121) 也算进候选 —— 它们是 MDC/MDIO 的首要嫌疑，
    必须能被当成"待测脚对"的一部分（反极性 120/121 以前从没测过）。"""
    held = held_pins()
    pins = []
    for b in banks:
        if b in BLACK_BANKS and not force:
            continue
        for p in range(b * 32, b * 32 + 32):
            if p in EMAC_RMII or p in held:
                continue
            if p in MDIO_PINS and not with_mdio:
                continue
            if not any_mux and Pin(mem, p).mux_get() != 0:
                continue
            pins.append(p)
    return sorted(pins)


MUX_FILE = "/tmp/mdio-scan-mux.json"


def load_mux():
    try:
        return json.load(open(MUX_FILE))
    except Exception:
        return {}


def save_mux(st):
    try:
        json.dump(st, open(MUX_FILE, "w"))
    except Exception:
        pass


def bb_read(mdc, mdio, phy, reg):
    """标准 Clause 22 读：preamble + ST(01) + OP(10) + PHYAD(5) + REGAD(5) + TA + 16 数据位"""
    mdio.mux_gpio()
    mdc.mux_gpio()
    mdc.set_dir(True)
    mdc.set(0)
    mdio.set_dir(True)

    def clk_write(bit):
        mdio.set(bit)
        time.sleep(D)
        mdc.set(1)
        time.sleep(D)
        mdc.set(0)
        time.sleep(D)

    for _ in range(32):
        clk_write(1)

    bits = [0, 1, 1, 0]
    for i in range(4, -1, -1):
        bits.append((phy >> i) & 1)
    for i in range(4, -1, -1):
        bits.append((reg >> i) & 1)
    for b in bits:
        clk_write(b)

    mdio.set_dir(False)
    time.sleep(D)
    mdc.set(1)
    time.sleep(D)
    mdc.set(0)
    time.sleep(D)

    val = 0
    for _ in range(16):
        time.sleep(D)
        mdc.set(1)
        time.sleep(D)
        val = (val << 1) | mdio.get()
        mdc.set(0)
        time.sleep(D)
    return val


def bb_write(mdc, mdio, phy, reg, val):
    """标准 Clause 22 写：preamble + ST(01) + OP(01) + PHYAD(5) + REGAD(5) + TA(10) + 16 数据位"""
    mdio.mux_gpio()
    mdc.mux_gpio()
    mdc.set_dir(True)
    mdc.set(0)
    mdio.set_dir(True)

    def clk_write(bit):
        mdio.set(bit)
        time.sleep(D)
        mdc.set(1)
        time.sleep(D)
        mdc.set(0)
        time.sleep(D)

    for _ in range(32):
        clk_write(1)

    bits = [0, 1, 0, 1]                       # ST=01, OP=01(写)
    for i in range(4, -1, -1):
        bits.append((phy >> i) & 1)
    for i in range(4, -1, -1):
        bits.append((reg >> i) & 1)
    bits.append(1)                            # TA: 先 MDIO 输出 1
    bits.append(0)                            #    再释放（写操作 TA=10）
    for b in bits:
        clk_write(b)

    mdio.set_dir(True)
    for i in range(15, -1, -1):
        clk_write((val >> i) & 1)

    mdio.set_dir(False)
    time.sleep(D)
    return 0


def rd_stable(mdc, mdio, phy, reg, tries=3):
    """连读几次取多数，抵消 Python 在用户态跑 bit-bang 时的偶发时序抖动。"""
    vals = [bb_read(mdc, mdio, phy, reg) for _ in range(tries)]
    for v in vals:
        if vals.count(v) >= 2:
            return v
    return vals[-1]


def parse_phy_args(args, defaults):
    nums = [int(a, 0) for a in args if a.lower().startswith("0x") or a.isdigit()]
    vals = list(defaults)
    for i, v in enumerate(nums[:len(vals)]):
        vals[i] = v
    return vals


def phy_id(mem, mdc_num, mdio_num, addr):
    mdc = Pin(mem, mdc_num)
    mdio = Pin(mem, mdio_num)
    hi = bb_read(mdc, mdio, addr, 2)
    lo = bb_read(mdc, mdio, addr, 3)
    return (hi << 16) | lo


def is_valid(pid):
    if pid in BAD_IDS:
        return False
    hi = (pid >> 16) & 0xFFFF
    lo = pid & 0xFFFF
    if hi in (0x0000, 0xFFFF) and lo in (0x0000, 0xFFFF):
        return False
    return True


def cmd_pin(mem, args):
    for a in args:
        p = Pin(mem, int(a))
        print("pin %-3d %-10s mux=%d dir=%s level=%d" % (
            p.num, pin_name(p.num), p.mux_get(),
            "out" if p.dir_out() else "in", p.get()))
    return 0


def cmd_safe(mem, args):
    banks = parse_banks(args)
    any_mux = "--any" in args
    force = "--force" in args
    pins = safe_pins(mem, banks, any_mux, force)
    if "--list" in args:
        for p in pins:
            print(p)
        return 0
    print("bank %s 里可安全操作的引脚共 %d 个（mux==0 且未被排除）：" % (
        ",".join(str(b) for b in banks), len(pins)))
    for p in pins:
        q = Pin(mem, p)
        print("  %-3d %-10s mux=%d dir=%s level=%d" % (
            p, pin_name(p), q.mux_get(), "out" if q.dir_out() else "in", q.get()))
    if not pins:
        print("  （一个都没有。可能这些 bank 的脚全被占用了，试试 --bank=2 或 --any）")
    return 0


def cmd_scan(mem, args):
    nums = [int(a) for a in args if a.isdigit()]
    mdc_num = nums[0] if len(nums) >= 1 else 121
    mdio_num = nums[1] if len(nums) >= 2 else 120
    lo = nums[2] if len(nums) >= 3 else 0
    hi = nums[3] if len(nums) >= 4 else 7
    print("扫 %s(MDC) / %s(MDIO) 地址 %d~%d" % (
        pin_name(mdc_num), pin_name(mdio_num), lo, hi))
    hit = 0
    for addr in range(lo, hi + 1):
        pid = phy_id(mem, mdc_num, mdio_num, addr)
        flag = "  <== 有应答" if is_valid(pid) else ""
        print("  addr %d : id=0x%08X%s" % (addr, pid, flag))
        if is_valid(pid):
            hit += 1
    print("合计命中 %d 个地址。" % hit)
    return hit


def cmd_sweep(mem, args):
    banks = parse_banks(args)
    adj = "--adj" in args
    pins = safe_pins(mem, banks)
    pairs = []
    if adj:
        for p in pins:
            if p + 1 in pins:
                pairs.append((p, p + 1))
                pairs.append((p + 1, p))
        print("bank %s 内相邻安全脚对 %d 组（含正反极性），开始扫描 ..." % (
            ",".join(str(b) for b in banks), len(pairs)))
    else:
        for a in pins:
            for b in pins:
                if a != b:
                    pairs.append((a, b))
        print("bank %s 内 %d 只候选脚的两两组合 %d 组（含正反极性），开始扫描 ..." % (
            ",".join(str(b) for b in banks), len(pins), len(pairs)))
        print("约需 30~60 秒，进度行会一直刷新，命中会停下来打印。")
    if not pairs:
        print("没有可扫的相邻脚对，直接退出。")
        return 0
    hits = []
    for n, (a, b) in enumerate(pairs):
        sys.stdout.write("\r  [%d/%d] MDC=%d MDIO=%d      " % (n + 1, len(pairs), a, b))
        sys.stdout.flush()
        for addr in range(8):
            pid = phy_id(mem, a, b, addr)
            if is_valid(pid):
                hits.append((a, b, addr, pid))
    print("")
    if not hits:
        print("结果：没有任何一对 + 任何地址有应答。")
    else:
        print("结果：找到 %d 处应答：" % len(hits))
        for a, b, addr, pid in hits:
            print("  MDC=%s(%d) MDIO=%s(%d) PHY地址=%d id=0x%08X" % (
                pin_name(a), a, pin_name(b), b, addr, pid))
    return len(hits)


def cmd_ctl(mem, args):
    banks = parse_banks(args)
    nums = [int(a) for a in args if a.isdigit()]
    mdc_num = nums[0] if len(nums) >= 1 else 121
    mdio_num = nums[1] if len(nums) >= 2 else 120
    pins = safe_pins(mem, banks)
    print("bank %s：%s/%s 上先扫一遍基线 ..." % (
        ",".join(str(b) for b in banks), pin_name(mdc_num), pin_name(mdio_num)))
    for addr in range(8):
        pid = phy_id(mem, mdc_num, mdio_num, addr)
        print("  基线 addr %d : id=0x%08X" % (addr, pid))
    if not pins:
        print("没有可操作的控制脚，退出（先跑 mdio-scan safe）。")
        return 0
    print("逐个把 %d 个安全脚拉高，同时扫 0~7 ..." % len(pins))
    hits = []
    for n, p in enumerate(pins):
        sys.stdout.write("\r  [%d/%d] 拉高 %d (%s)      " % (n + 1, len(pins), p, pin_name(p)))
        sys.stdout.flush()
        ctl = Pin(mem, p)
        orig = ctl.snapshot()
        ctl.mux_gpio()
        ctl.set_dir(True)
        ctl.set(1)
        for addr in range(8):
            pid = phy_id(mem, mdc_num, mdio_num, addr)
            if is_valid(pid):
                hits.append((p, addr, pid))
        ctl.restore(orig)
    print("")
    if not hits:
        print("结果：这 %d 个脚逐个拉高，D1/D0 上都没有 PHY 应答。" % len(pins))
    else:
        print("结果：找到 %d 处应答：" % len(hits))
        for p, addr, pid in hits:
            print("  控制脚=%s(%d) PHY地址=%d id=0x%08X" % (pin_name(p), p, addr, pid))
    return len(hits)


def cmd_hold(mem, args):
    nums = [int(a) for a in args if a.isdigit()]
    low = "low" in args
    for n in nums:
        if n // 32 in BLACK_BANKS and "--force" not in args:
            print("拒绝：GPIO%d 是闪存/PMIC/eMMC/UART 区。确认无误可加 --force 放行。" % (n // 32))
            continue
        p = Pin(mem, n)
        st = load_state()
        key = str(n)
        if key not in st:
            st[key] = p.snapshot()
            save_state(st)
        p.mux_gpio()
        p.set(0 if low else 1)
        p.set_dir(True)
        print("已把 %s(%d) 拉%s并保持输出。看 RJ45 灯；不亮就 mdio-scan free %d。原状态=%s" % (
            pin_name(n), n, "低" if low else "高", n, st[key]))
    return 0


def cmd_free(mem, args):
    st = load_state()
    if "all" in args:
        mst = load_mux()
        for k in list(mst.keys()):
            Pin(mem, int(k)).mux_set(mst[k])
            print("已恢复 %s(%d) iomux -> %d" % (pin_name(int(k)), int(k), mst[k]))
        save_mux({})
        for k in list(st.keys()):
            Pin(mem, int(k)).restore(st[k])
            print("已恢复 %s(%d) -> %s" % (pin_name(int(k)), int(k), st[k]))
        save_state({})
        return 0
    for a in args:
        n = int(a)
        p = Pin(mem, n)
        if str(n) in st:
            p.restore(st[str(n)])
            print("已把 %s(%d) 恢复到 hold 之前：%s" % (pin_name(n), n, st[str(n)]))
            del st[str(n)]
            save_state(st)
        else:
            p.set(0)
            p.set_dir(False)
            print("已把 %s(%d) 放开（输入、低电平）。" % (pin_name(n), n))
    return 0


def cmd_wake(mem, args):
    """先给 PHY 使能脚（默认 GPIO3_D2=122）上电并保持，再扫 D1/D0 的 0~7。
    这条命令就是"ttl-23 发现的那只脚 + 立刻找地址"的合并版，122 会一直保持高电平，
    结束后可以用 mdio-scan free 122 放开。"""
    nums = [int(a) for a in args if a.isdigit()]
    en = nums[0] if len(nums) >= 1 else 122
    mdc_num = nums[1] if len(nums) >= 2 else 121
    mdio_num = nums[2] if len(nums) >= 3 else 120
    p = Pin(mem, en)
    st = load_state()
    key = str(en)
    if key not in st:
        st[key] = p.snapshot()
        save_state(st)
        print("使能脚 %s(%d) 原状态=%s" % (pin_name(en), en, st[key]))
    p.mux_gpio()
    p.set(1)
    p.set_dir(True)
    if "--clk" in args:
        c = Pin(mem, 117)
        mst = load_mux()
        if "117" not in mst:
            mst["117"] = c.mux_get()
            save_mux(mst)
        c.mux_set(2)
        print("GPIO3_C5(117) iomux 0 -> 2（rmii_clkout，给 PHY 送 50MHz），原值=%d" % mst["117"])
    time.sleep(0.3)
    print("已把 %s(%d) 拉高（PHY 上电），等 300ms，开始扫 %s/%s 的 0~7 ..." % (
        pin_name(en), en, pin_name(mdc_num), pin_name(mdio_num)))
    hits = []
    for addr in range(8):
        pid = phy_id(mem, mdc_num, mdio_num, addr)
        ok = is_valid(pid)
        print("  addr %d : id=0x%08X%s" % (addr, pid, "  <== 有应答" if ok else ""))
        if ok:
            hits.append((addr, pid))
    if not hits:
        print("结果：PHY 已上电但 0~7 全无应答 —— 说明 MDC/MDIO 不在 D1/D0，")
        print("      接着跑 mdio-scan sweep（会自动跳过被 hold 的脚）去找真正的 MDC/MDIO 脚对。")
    else:
        print("结果：PHY 地址 = %d（id=0x%08X）。下一步 mdio-scan regs %d 复读寄存器确认。" % (
            hits[0][0], hits[0][1], hits[0][0]))
        print("      %s(%d) 保持高电平，结束时 mdio-scan free %d。" % (
            pin_name(en), en, en))
    return len(hits)


def cmd_probe(mem, args):
    """找"PHY 供电/使能脚"：按住 122 高电平，逐个把候选脚拉高、拉低，
    每个状态扫一遍 D1/D0 的 0~7。哪个脚一拉就有应答，那个就是让 PHY 真正通电的脚。"""
    nums = [int(a) for a in args if a.isdigit()]
    en = nums[0] if len(nums) >= 1 else 122
    banks = parse_banks(args, default=(2, 3))
    force = "--force" in args
    keep = Pin(mem, en)
    st = load_state()
    if str(en) not in st:
        st[str(en)] = keep.snapshot()
        save_state(st)
    keep.mux_gpio()
    keep.set(1)
    keep.set_dir(True)
    time.sleep(0.3)
    cands = [q for q in safe_pins(mem, banks, force=force, with_mdio=False) if q != en]
    print("已按住 %s(%d) 高电平；bank %s 里 %d 只候选脚，每只试 高/低 两种，各扫 0~7 ..." % (
        pin_name(en), en, ",".join(str(b) for b in banks), len(cands)))
    print("预计 %d 秒，进度会一直刷新，命中会停下来打印。" % (len(cands) * 2 * 0.3))
    hits = []
    for n, q in enumerate(cands):
        for val in (1, 0):
            ctl = Pin(mem, q)
            orig = ctl.snapshot()
            ctl.mux_gpio()
            ctl.set(val)
            ctl.set_dir(True)
            sys.stdout.write("\r  [%d/%d] %s(%d)=%d      " % (
                (n * 2 + (0 if val else 1) + 1), len(cands) * 2, pin_name(q), q, val))
            sys.stdout.flush()
            time.sleep(0.25)
            for addr in range(8):
                pid = phy_id(mem, 121, 120, addr)
                if is_valid(pid):
                    hits.append((q, val, addr, pid))
                    print("")
                    print("  命中！控制脚=%s(%d) 拉%s PHY地址=%d id=0x%08X" % (
                        pin_name(q), q, "高" if val else "低", addr, pid))
            ctl.restore(orig)
    print("")
    if not hits:
        print("结果：bank %s 这 %d 只脚，无论拉高还是拉低，D1/D0 上都没有 PHY 应答。" % (
            ",".join(str(b) for b in banks), len(cands)))
        print("      说明 PHY 不在 D1/D0 上，或者 PHY 根本没供电（下一步查 bank0/bank1 的空闲脚）。")
    else:
        print("结果：找到 %d 处应答，见上面列表。" % len(hits))
    print("收尾：mdio-scan free all")
    return len(hits)


def cmd_mux(mem, args):
    """直接改某只脚的 iomux 值（0=GPIO，1/2/3=该脚的功能号）。只允许 bank2/bank3。"""
    nums = [int(a) for a in args if a.isdigit()]
    if len(nums) < 2:
        print("用法：mdio-scan mux <脚号> <值>   例如 mdio-scan mux 117 2")
        return 1
    n, val = nums[0], nums[1]
    if n // 32 in BLACK_BANKS and "--force" not in args:
        print("拒绝：GPIO%d 是闪存/PMIC/eMMC 区，不允许改 iomux。" % (n // 32))
        return 1
    p = Pin(mem, n)
    mst = load_mux()
    key = str(n)
    if key not in mst:
        mst[key] = p.mux_get()
        save_mux(mst)
    p.mux_set(val)
    print("%s(%d) iomux %d -> %d（原值 %d，可用 mdio-scan free all 恢复）" % (
        pin_name(n), n, mst[key], val, mst[key]))
    return 0


def cmd_rd(mem, args):
    """读单个寄存器：rd <phy> <reg> [mdc] [mdio]"""
    phy, reg, mdc_num, mdio_num = parse_phy_args(args, (0, 0, 121, 120))
    v = rd_stable(Pin(mem, mdc_num), Pin(mem, mdio_num), phy, reg)
    print("PHY%d reg0x%02X (%d) = 0x%04X" % (phy, reg, reg, v))
    if reg == 0:
        print("  BMCR: 自协商=%s  速率=%s  双工=%s  重启自协商=%s" % (
            "开" if v & 0x1000 else "关",
            "100M" if v & 0x2000 else "10M",
            "全双工" if v & 0x0100 else "半双工",
            "是" if v & 0x0200 else "否"))
    return 0


def cmd_set(mem, args):
    """写单个寄存器：set <phy> <reg> <value> [mdc] [mdio]

    常用值（reg0 = BMCR）：
      0x2100 强制 100M 全双工、关闭自协商
      0x0100 强制 10M  全双工、关闭自协商
      0x3300 重启自协商、重走 100M 全双工（恢复默认）
    """
    phy, reg, val, mdc_num, mdio_num = parse_phy_args(args, (0, 0, 0, 121, 120))
    print("写 PHY%d reg0x%02X (%d) = 0x%04X" % (phy, reg, reg, val))
    mdc = Pin(mem, mdc_num)
    mdio = Pin(mem, mdio_num)
    for n in range(3):
        bb_write(mdc, mdio, phy, reg, val)
        back = rd_stable(mdc, mdio, phy, reg)
        if back == val:
            print("回读 = 0x%04X  <== 写入成功（第 %d 次）" % (back, n + 1))
            return 0
    print("回读 = 0x%04X  <== 与写入值 0x%04X 不一致，寄存器可能没写进" % (back, val))
    return 1


def cmd_page(mem, args):
    """选页：page <n> [phy] [mdc] [mdio]
    寄存器 31（0x1F）的低 8 位就是页地址，RTL8201FN 文档 Table 23。
    选页后再用 rd/set 访问该页的寄存器；用完记得 page 0 回到默认页。
    """
    nums = [int(a, 0) for a in args if a.lower().startswith("0x") or a.isdigit()]
    page = nums[0] if nums else 0
    phy = nums[1] if len(nums) >= 2 else 0
    mdc_num = nums[2] if len(nums) >= 3 else 121
    mdio_num = nums[3] if len(nums) >= 4 else 120
    mdc = Pin(mem, mdc_num)
    mdio = Pin(mem, mdio_num)
    bb_write(mdc, mdio, phy, 0x1F, page & 0xFF)
    back = rd_stable(mdc, mdio, phy, 0x1F)
    print("PHY%d 选页 -> %d（回读 0x%04X%s）" % (
        phy, page, back, "" if (back & 0xFF) == (page & 0xFF) else "  <== 回读不一致，重试"))
    return 0


def cmd_regs(mem, args):
    """读某个 PHY 地址的 0~5 号寄存器，用于确认 PHY 真的活着。"""
    nums = [int(a) for a in args if a.isdigit()]
    addr = nums[0] if len(nums) >= 1 else 0
    mdc_num = nums[1] if len(nums) >= 2 else 121
    mdio_num = nums[2] if len(nums) >= 3 else 120
    names = ["BMCR", "BMSR", "PHYID1", "PHYID2", "ANAR", "ANLPAR"]
    print("读 %s/%s 上 PHY 地址 %d 的寄存器：" % (
        pin_name(mdc_num), pin_name(mdio_num), addr))
    vals = []
    mdc_p = Pin(mem, mdc_num)
    mdio_p = Pin(mem, mdio_num)
    for r in range(6):
        v = rd_stable(mdc_p, mdio_p, addr, r)
        vals.append(v)
        print("  reg%d %-7s = 0x%04X" % (r, names[r], v))
    pid = (vals[2] << 16) | vals[3]
    print("  PHY ID = 0x%08X%s" % (pid, "  <== 有效" if is_valid(pid) else "  <== 无效/无应答"))
    if is_valid(pid):
        print("  OUI=0x%06X  型号=0x%03X  版本=%d" % (
            (pid >> 10) & 0xFFFFFF, (pid >> 4) & 0x3F, pid & 0xF))
        if (pid >> 10) & 0xFFFFFF == 0x001CC0:
            print("  OUI 0x001CC0 = Realtek，与你板上的 RTL8201FN 吻合")
    bmsr = vals[1]
    if is_valid(pid):
        print("  BMSR: 链路=%s 自协商完成=%s 10M=%s 100M=%s" % (
            "up" if bmsr & 0x0004 else "down",
            "是" if bmsr & 0x0020 else "否",
            "支持" if bmsr & 0x0800 else "不支持",
            "支持" if bmsr & 0x1000 else "不支持"))
    return 0


def cmd_dump(mem, args):
    for b, base in enumerate(GPIO_BASE):
        print("GPIO%d base=0x%08X DR=0x%08X DDR=0x%08X EXT=0x%08X" % (
            b, base,
            mem.rd(base + REG_DR), mem.rd(base + REG_DDR), mem.rd(base + REG_EXT)))
    return 0


CMDS = {
    "pin": cmd_pin,
    "safe": cmd_safe,
    "scan": cmd_scan,
    "sweep": cmd_sweep,
    "ctl": cmd_ctl,
    "hold": cmd_hold,
    "free": cmd_free,
    "wake": cmd_wake,
    "mux": cmd_mux,
    "probe": cmd_probe,
    "regs": cmd_regs,
    "rd": cmd_rd,
    "set": cmd_set,
    "page": cmd_page,
    "dump": cmd_dump,
}


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in CMDS:
        print(__doc__ or "")
        print("可用命令：" + " / ".join(sorted(CMDS)))
        return 2
    mem = Mem()
    r = CMDS[sys.argv[1]](mem, sys.argv[2:])
    if r is None:
        return 0
    return 0 if r >= 0 else 1


if __name__ == "__main__":
    sys.exit(main())
