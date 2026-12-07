#!/usr/bin/env python3
"""RK3188 GPIO bank register snapshot (read-only, userspace /dev/mem).

RK3188 的四个 bank 不是连续页：
  gpio0 0x2000a000   gpio1 0x2003c000   gpio2 0x2003e000   gpio3 0x20080000

已实测确认的偏移（用已知引脚反推）：
  +0x00 = DR   输出值（1=高）
  +0x04 = DDR  方向（1=输出，0=输入）
  +0x44 = 未定，两次启动之间会变化，语义待定

只读，不申请引脚、不改方向：万一读到未实现偏移，挂掉的只是这个进程（SIGBUS），
不会像内核里盲读那样把 init 打死。

用法：
  python3 gpio-bank-dump.py              # 全量：每个 bank 20 行
  python3 gpio-bank-dump.py --brief      # 紧凑：每个 bank 一行（循环抓取时用）
  python3 gpio-bank-dump.py > x.txt      # 存文件，两次启动各存一份再 diff
"""
import mmap
import os
import struct
import sys
import time

BANKS = [("gpio0", 0x2000a000), ("gpio1", 0x2003c000),
         ("gpio2", 0x2003e000), ("gpio3", 0x20080000)]
OFF_MAX = 0x50
BRIEF_OFFS = (0x00, 0x04, 0x30, 0x34, 0x40, 0x44)


def words(base, fd):
    window = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=base)
    val = {}
    for off in range(0, OFF_MAX, 4):
        val[off] = struct.unpack_from("<I", window, off)[0]
    window.close()
    return val


def main():
    brief = "--brief" in sys.argv
    try:
        fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    except OSError as exc:
        print("open /dev/mem failed: %s" % exc)
        return 1

    if brief:
        print("t=%.2f" % time.time(), end="", flush=True)
        for name, base in BANKS:
            try:
                val = words(base, fd)
            except (OSError, ValueError) as exc:
                print("  %s=ERR(%s)" % (name, exc), end="", flush=True)
                continue
            print("  %s" % name, end="", flush=True)
            for off in BRIEF_OFFS:
                print(" %02x:%08x" % (off, val[off]), end="", flush=True)
        print(flush=True)
        return 0

    for name, base in BANKS:
        print("%s @ 0x%08x" % (name, base), flush=True)
        try:
            val = words(base, fd)
        except (OSError, ValueError) as exc:
            print("  read failed: %s" % exc, flush=True)
            continue
        for off in range(0, OFF_MAX, 4):
            print("  +0x%02x = 0x%08x" % (off, val[off]), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
