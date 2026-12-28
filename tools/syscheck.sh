#!/bin/sh
# ============================================================================
# syscheck.sh  --  kygs-RK3188_V 4.3.19 系统验收脚本
#
# 用途：刷完系统后，在盒子上跑一遍，逐项确认"硬件都在、驱动都绑上了、
#       用户态都起来了"。只读检查 + 一个 /root 下的临时写测试，不改任何配置。
#
# 用法：
#   sh /root/syscheck.sh             正常跑，结果打屏
#   sh /root/syscheck.sh --save      同时落一份到 /root/syscheck-<时间>.txt
#
# 输出全 ASCII：这块板的 tty1 控制台字体是 8x16、没有中文字形，
# 中文会变成一格一格的方块。所以运行输出只走英文；本文件的注释是中文，
# 只在你 cat 它的时候才看见，不影响判读。
#
# 判读：每行开头是 [PASS] / [FAIL] / [WARN] / [info]
#   [PASS] 符合预期
#   [FAIL] 不符合预期，需要处理（末尾会汇总，有 FAIL 时退出码为 1）
#   [WARN] 不是故障，但和默认配置不一样，值得看一眼
#   [info] 只是把现场值打出来，供你比对，不参与判定
# ============================================================================

if [ "${1:-}" = "--save" ] && [ "${SYSCHK_REEXEC:-}" != "1" ]; then
    LOG="/root/syscheck-$(date +%Y%m%d-%H%M%S).txt"
    SYSCHK_REEXEC=1
    export SYSCHK_REEXEC
    exec sh "$0" 2>&1 | tee "$LOG"
fi

PASS=0
FAIL=0
WARN=0

sec()  { printf '\n== %s ==\n' "$*"; }
ok()   { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$*"; }
warn() { WARN=$((WARN + 1)); printf '  [WARN] %s\n' "$*"; }
inf()  { printf '  [info] %s\n' "$*"; }

has() { command -v "$1" >/dev/null 2>&1; }

# 判断某项是否存在且为真
eq() { [ "$1" = "$2" ] && ok "$3 (=$1)" || bad "$3 (got '$1', want '$2')"; }

rdn() { [ -r "$1" ] && tr -d '\0' < "$1" 2>/dev/null; }

# ---------------------------------------------------------------- 0. 身份
sec "0. identity"
if [ "$(id -u)" = "0" ]; then ok "running as root"; else bad "not root - many checks will be empty"; fi

KR=$(uname -r)
inf "kernel: $KR"
case "$KR" in
    *rk3188*) ok "kernel tag contains rk3188" ;;
    *)        warn "kernel tag has no rk3188 marker: $KR" ;;
esac

inf "uptime: $(uptime | sed 's/^ *//')"
inf "date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
MODEL=$(rdn /proc/device-tree/model)
[ -n "$MODEL" ] && inf "model: $MODEL"

# ---------------------------------------------------------------- 0b. 镜像身份
sec "0b. image identity (is this a kygs-RK3188 rootfs?)"
CE=$(cat /usr/lib/clock-epoch 2>/dev/null)
[ -n "$CE" ] && inf "clock-epoch: $CE   (rootfs build reference date)"
if [ -f /etc/rk3188-release ]; then
    VF=$(sed -n 's/^VERSION_FULL="\(.*\)"$/\1/p' /etc/rk3188-release)
    [ -n "$VF" ] && inf "VERSION_FULL: $VF"
    # 期望值来自构建时写入的 /etc/rk3188-syscheck-expect —— 不在这里写死版本号。
    # 以前写死成 4.3.2，后来版本一路升到 4.3.8 没人改，每次验收都多一条假警报。
    EXP=$(sed -n 's/^EXPECT_VERSION="\(.*\)"$/\1/p' /etc/rk3188-syscheck-expect 2>/dev/null)
    case "$VF" in
        "") bad "/etc/rk3188-release has no VERSION_FULL" ;;
        kygs-RK3188_V\ [0-9]*)
            if [ -z "$EXP" ]; then
                ok "system version is $VF（镜像里没有 syscheck-expect，无法比对期望值）"
            elif [ "$VF" = "$EXP" ]; then
                ok "system version is $VF（与本次构建一致）"
            else
                warn "system version is <$VF>, 镜像记录的期望值是 <$EXP> —— boot.img 与 rootfs 可能不是同一次构建"
            fi ;;
        *) bad "VERSION_FULL 格式不对：<$VF>" ;;
    esac
    BT=$(sed -n 's/^BUILD_TIME="\(.*\)"$/\1/p' /etc/rk3188-release)
    [ -n "$BT" ] && inf "build time (UTC): $BT"
else
    bad "/etc/rk3188-release missing - this is not a kygs-RK3188 image"
    inf "every 4.2.0 build writes that file; its absence means an older image"
fi
MISS=""
[ -x /usr/local/sbin/rtc-hym8563.sh ]            || MISS="$MISS rtc-hym8563.sh"
[ -f /etc/systemd/system/rtc-load.service ]      || MISS="$MISS rtc-load.service"
[ -f /etc/systemd/system/rtc-save.service ]      || MISS="$MISS rtc-save.service"
[ -x /usr/local/sbin/rk3188-usb-mount.sh ]       || MISS="$MISS rk3188-usb-mount.sh"
[ -f /etc/udev/rules.d/99-usb-automount.rules ]  || MISS="$MISS 99-usb-automount.rules"
[ -x /usr/local/sbin/eth0-recover.sh ]           || MISS="$MISS eth0-recover.sh"
if [ -z "$MISS" ]; then
    ok "rootfs carries all six user-space markers"
else
    bad "rootfs is NOT a kygs-RK3188 image, missing:$MISS"
    inf "a clean image must contain every one of those six files"
    inf "if only some are missing, the image is older or was patched by hand"
fi

# ---------------------------------------------------------------- 1. cmdline
sec "1. cmdline (must match flash/parameter.txt)"
CL=$(rdn /proc/cmdline)
inf "cmdline: $CL"
for p in earlyprintk console=ttyS2,115200 console=tty0 fbcon=nodefer \
         root=/dev/mmcblk1p1 rootfstype=ext4 rw rootwait panic=10 cma=64M \
         blkdevparts=mmcblk1: dwc_driver=2 dwc2.power_down=0 clk_ignore_unused; do
    case "$CL" in
        *"$p"*) ok "cmdline has $p" ;;
        *)      bad "cmdline missing $p" ;;
    esac
done
case "$CL" in
    *loglevel=*) bad "cmdline contains loglevel= (forbidden: it hides boot output and looks like a hang)" ;;
    *)           ok "no loglevel= in cmdline" ;;
esac
case "$CL" in
    *oops=panic*) bad "cmdline contains oops=panic (withdrawn: it turns a recoverable oops into a reboot)" ;;
    *)            ok "no oops=panic in cmdline" ;;
esac
case "$CL" in
    *keep_bootcon*) bad "cmdline contains keep_bootcon (removed: it garbles the serial console)" ;;
    *)              ok "no keep_bootcon in cmdline" ;;
esac

# ---------------------------------------------------------------- 2. CPU
sec "2. CPU (4x Cortex-A9)"
N=$(nproc 2>/dev/null || echo 0)
eq "$N" "4" "cpu count"
inf "model: $(awk -F: '/^model name|^Processor|^Hardware/{gsub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo)"
ONLINE=$(cat /sys/devices/system/cpu/online 2>/dev/null)
inf "cpu online list: $ONLINE"

# 与镜像记录交叉核对：boot.img（dtb 里有没有 OPP 表）和 rootfs（记录构建开关）
# 必须来自同一次构建。只换了 boot.img 就是"混刷"，功能正常但记录会打架 —— 报出来。
REL_CPU=$(awk -F'"' '/^CPU_AUTO_FREQ=/{print $2}' /etc/rk3188-release 2>/dev/null)
if [ -d /sys/devices/system/cpu/cpu0/cpufreq ]; then
    [ "$REL_CPU" = "off" ] && inf "note: cpufreq is registered but /etc/rk3188-release says off -> boot.img 与 rootfs 不是同一次构建（只换了 boot？）"
else
    [ "$REL_CPU" = "on" ] && inf "note: release says on but no cpufreq -> boot.img 与 rootfs 不是同一次构建"
fi

if [ -d /sys/devices/system/cpu/cpu0/cpufreq ]; then
    warn "cpufreq registered -> DVFS is ON (cpu_auto_freq checked)"
    inf "governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
    inf "cur_freq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)"
    inf "avail=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies 2>/dev/null)"
else
    ok "cpufreq not registered -> DVFS off as designed (cpu_auto_freq unchecked)"
    inf "armclk is fixed by loader; see clock section for the actual rate"
fi

# 4.3.17：硬件性能计数器。没有它 perf 只剩软件计数，"改完快了多少"答不了。
if [ -e /sys/bus/event_source/devices/armv7_cortex_a9 ]; then
    ok "perf PMU present (cycles/instructions countable)"
    # 设计如此，不是故障：PMU 中断号没有可靠出处，故意没写 interrupts，
    # 所以采样（perf record）不可用，计数（perf stat）可用。
    inf "note: 'no irqs for PMU, sampling events not supported' in dmesg is by design"
else
    warn "perf PMU absent (dts pmu node missing or CONFIG_ARM_PMU off) - perf stat falls back to software events"
fi

# ---------------------------------------------------------------- 3. 内存 / zram
sec "3. memory / zram swap"
MT=$(awk '/^MemTotal/{print $2}' /proc/meminfo)
if [ "$MT" -gt 900000 ] 2>/dev/null && [ "$MT" -lt 1100000 ] 2>/dev/null; then
    ok "MemTotal ${MT} kB (~1GB DDR3)"
else
    warn "MemTotal ${MT} kB, expected about 1GB"
fi

if [ -e /sys/block/zram0/disksize ]; then
    ok "zram0 present, disksize=$(cat /sys/block/zram0/disksize) bytes"
else
    bad "zram0 missing"
fi

if grep -q '^/dev/zram0' /proc/swaps 2>/dev/null; then
    ok "zram0 is an active swap device"
    inf "$(grep '^/dev/zram0' /proc/swaps)"
else
    bad "zram0 is not in /proc/swaps (no swap)"
fi

if [ -r /sys/block/zram0/comp_algorithm ]; then
    # 4.3.17：内核补了 lz4 后端，脚本里的 "echo lz4" 才真正能生效。
    # 判定分三层，别把"没切"和"没编"混成一条：
    #   有 lz4 且已选中  -> PASS
    #   有 lz4 但没选中  -> WARN（内核有，脚本那一步没成功）
    #   压根没有 lz4     -> WARN（内核没编 lz4 后端，退回 lzo-rle 能正常工作）
    ZA=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null)
    inf "zram algo: $ZA"
    case "$ZA" in
        *\[lz4\]*) ok "zram compressor is lz4" ;;
        *lz4*)    warn "zram has lz4 backend but lzo-rle is active - rootfs script did not switch (harmless)" ;;
        *)        warn "zram has no lz4 backend (CONFIG_ZRAM_BACKEND_LZ4 off) - staying on lzo-rle" ;;
    esac
fi

eq "$(cat /proc/sys/vm/swappiness)" "10" "vm.swappiness"
inf "dirty_background_ratio=$(cat /proc/sys/vm/dirty_background_ratio) dirty_ratio=$(cat /proc/sys/vm/dirty_ratio) vfs_cache_pressure=$(cat /proc/sys/vm/vfs_cache_pressure)"

# 4.3.16：两把尺子。缺了不影响运行，只是下次查瓶颈又得靠猜
if [ -r /proc/pressure/memory ]; then
    ok "PSI available (/proc/pressure/{cpu,io,memory})"
    inf "$(tr '\n' ' ' < /proc/pressure/memory)"
else
    warn "PSI missing (/proc/pressure absent) - kernel built without CONFIG_PSI"
fi
CMA_T=$(awk '/^CmaTotal:/{print $2}' /proc/meminfo 2>/dev/null)
CMA_F=$(awk '/^CmaFree:/{print $2}' /proc/meminfo 2>/dev/null)
if [ -n "${CMA_T:-}" ]; then
    inf "CMA total=${CMA_T}kB free=${CMA_F:-?}kB"
    if [ -d /sys/kernel/debug/cma ]; then
        for d in /sys/kernel/debug/cma/*/; do
            [ -f "$d/used" ] || continue
            inf "CMA $(basename "$d"): used=$(cat "$d/used" 2>/dev/null)B maxchunk=$(cat "$d/maxchunk" 2>/dev/null)B"
        done
    else
        warn "CMA debugfs absent (CONFIG_CMA_DEBUGFS off, or debugfs not mounted) - cannot tell who holds CMA"
    fi
fi

# ---------------------------------------------------------------- 4. eMMC
sec "4. eMMC (48MHz SDR, no-sd/no-sdio, no vmmc regulator)"
[ -b /dev/mmcblk1 ]   && ok "/dev/mmcblk1 exists"   || bad "/dev/mmcblk1 missing"
[ -b /dev/mmcblk1p1 ] && ok "/dev/mmcblk1p1 exists" || bad "/dev/mmcblk1p1 missing"

ROOTSRC=$(findmnt -n -o SOURCE / 2>/dev/null)
ROOTFS=$(findmnt -n -o FSTYPE / 2>/dev/null)
ROOTOPT=$(findmnt -n -o OPTIONS / 2>/dev/null)
inf "root: source=$ROOTSRC fstype=$ROOTFS options=$ROOTOPT"
case "$ROOTSRC" in
    /dev/mmcblk1p1|/dev/root) ok "root device is the eMMC rootfs" ;;
    *)                        bad "root device unexpected: $ROOTSRC" ;;
esac
eq "$ROOTFS" "ext4" "root fstype"
case "$ROOTOPT" in
    *rw*) ok "root mounted read-write" ;;
    *)    bad "root is read-only" ;;
esac
inf "$(df -h / | tail -1)"

BS=$(dmesg 2>/dev/null | grep -o 'Bus speed (slot [0-9]*) = [0-9]*' | tail -1 | sed 's/.*= //')
if [ "$BS" = "48000000" ]; then
    ok "eMMC bus speed 48MHz SDR"
else
    warn "eMMC bus speed = ${BS:-unknown} (expect 48000000)"
fi

# IO 队列：调度器应为 none，预读 1MB（4.2.0 起从 512K 提到 1M）
SCHED=$(cat /sys/block/mmcblk1/queue/scheduler 2>/dev/null)
RA=$(cat /sys/block/mmcblk1/queue/read_ahead_kb 2>/dev/null)
case "$SCHED" in
    *"[none]"*) ok "eMMC io scheduler none ($SCHED)" ;;
    "")         warn "cannot read eMMC io scheduler" ;;
    *)          warn "eMMC io scheduler is not none: $SCHED" ;;
esac
eq "$RA" "1024" "eMMC read_ahead_kb"

if dmesg 2>/dev/null | grep -qE 'mmc1:.*(SD card|SDIO)'; then
    bad "SD/SDIO enumeration seen on the eMMC host (no-sd/no-sdio not effective)"
else
    ok "no SD/SDIO enumeration on the eMMC host"
fi

if [ "$(id -u)" != "0" ]; then
    inf "write test skipped (not root)"
elif touch /root/.syscheck.tmp 2>/dev/null && rm -f /root/.syscheck.tmp; then
    ok "root filesystem is writable"
else
    bad "root filesystem is NOT writable"
fi

# ---------------------------------------------------------------- 5. PMIC
sec "5. PMIC rk808 (i2c1 @0x1b)"
if [ -d /sys/bus/i2c/devices/1-001b ]; then
    ok "i2c device 1-001b (rk808) bound"
    [ -d /sys/bus/i2c/devices/1-001b/regulator ] && inf "rk808 regulator child directory present"
else
    bad "i2c device 1-001b (rk808) not bound"
fi

REG=""
for f in /sys/class/regulator/regulator.*/name; do
    [ -r "$f" ] && REG="$REG $(cat "$f" 2>/dev/null)"
done
inf "regulators:$REG"
case "$REG" in
    *vdd_arm*)  ok "regulator vdd_arm (DCDC1, cpu supply) registered" ;;
    *)          bad "regulator vdd_arm missing" ;;
esac
case "$REG" in
    *vdd_core*) ok "regulator vdd_core registered" ;;
    *)          bad "regulator vdd_core missing" ;;
esac
case "$REG" in
    *vcc_io*)   ok "regulator vcc_io registered" ;;
    *)          bad "regulator vcc_io missing" ;;
esac
case "$REG" in
    *usb-5v*)   ok "regulator usb-5v (VBUS enable) registered" ;;
    *)          bad "regulator usb-5v missing - USB ports may have no 5V" ;;
esac

if has i2cdetect; then
    inf "i2cdetect -y 1:"
    i2cdetect -y -r 1 2>/dev/null | sed -n '1,9p' | sed 's/^/         /'
fi

# ---------------------------------------------------------------- 6. RTC
sec "6. RTC (AT8563S / hym8563, rk808 RTC must be absent)"
RTCS=""
HY=""
RKD=""
for d in /sys/class/rtc/rtc*; do
    [ -e "$d/name" ] || continue
    n=$(cat "$d/name" 2>/dev/null)
    b=$(basename "$d")
    inf "$b = $n"
    RTCS="$RTCS $n"
    case "$n" in
        *hym8563*|*HYM8563*) HY="$b" ;;
        *rk808*)             RKD="$b" ;;
    esac
done

if [ -n "$HY" ]; then
    ok "AT8563S registered as $HY"
else
    bad "no hym8563 RTC registered - battery-backed clock unavailable"
fi
if [ -n "$RKD" ]; then
    bad "rk808 RTC registered as $RKD - it steals rtc0 and reports 2013"
    inf "kernel was built with CONFIG_RTC_DRV_RK808 on; this build turns it off"
else
    ok "rk808 internal RTC not registered (as designed)"
fi
case "$(cat /sys/class/rtc/rtc0/name 2>/dev/null)" in
    *hym8563*) ok "rtc0 is the AT8563S (the battery-backed one)" ;;
    *rk808*)   bad "rtc0 is the rk808 RTC (no coin cell on this board: gives 2013)" ;;
    "")        bad "no rtc0 at all" ;;
    *)         warn "rtc0 is $(cat /sys/class/rtc/rtc0/name 2>/dev/null), expected hym8563" ;;
esac

if [ -n "$HY" ] && has hwclock; then
    RT=$(hwclock -r -f "/dev/$HY" 2>/dev/null)
    if [ -n "$RT" ]; then
        inf "hwclock -r -f /dev/$HY : $RT"
        RTS=$(date -d "$RT" +%s 2>/dev/null)
        SYS=$(date +%s)
        if [ -n "$RTS" ]; then
            D=$((RTS - SYS))
            [ "$D" -lt 0 ] && D=$((-D))
            if [ "$D" -le 5 ]; then
                ok "RTC and system clock agree within ${D}s"
            else
                bad "RTC and system clock differ by ${D}s"
                inf "the RTC chip itself is fine; nothing loaded it into the system clock"
                inf "check rtc-load.service and /usr/local/sbin/rtc-hym8563.sh"
                [ -f /usr/lib/clock-epoch ] && inf "systemd fell back to clock-epoch: $(cat /usr/lib/clock-epoch)"
            fi
        fi
        Y=$(date -d "$RT" +%Y 2>/dev/null)
        if [ "${Y:-0}" -ge 2020 ] 2>/dev/null; then
            ok "RTC year looks sane: $Y"
        else
            bad "RTC year is $Y - chip lost power or never set"
        fi
    else
        bad "cannot read /dev/$HY with hwclock"
    fi
fi

for u in rtc-load.service rtc-save.service; do
    if systemctl is-enabled --quiet "$u" 2>/dev/null; then
        ok "$u is enabled"
    else
        bad "$u is not enabled"
    fi
done
systemctl is-active --quiet rtc-load.service 2>/dev/null && ok "rtc-load.service active" \
    || warn "rtc-load.service not active right now (oneshot, may have exited)"
[ -x /usr/local/sbin/rtc-hym8563.sh ] && ok "rtc-hym8563.sh present" || bad "rtc-hym8563.sh missing"

# ---------------------------------------------------------------- 7. 网络
sec "7. ethernet (RTL8201F + arc_emac)"
if [ -e /sys/class/net/eth0 ]; then
    ok "eth0 exists"
    CAR=$(cat /sys/class/net/eth0/carrier 2>/dev/null)
    if [ "$CAR" = "1" ]; then ok "carrier=1 (cable link up)"; else bad "carrier=$CAR (no cable link)"; fi
    inf "operstate=$(cat /sys/class/net/eth0/operstate 2>/dev/null)"
    if has ethtool; then
        ES=$(ethtool eth0 2>/dev/null | grep -E 'Speed|Duplex|Link detected' | tr '\n' ' ')
        case "$ES" in
            *"Link detected: yes"*) ok "ethtool: $ES" ;;
            *)                      bad "ethtool: $ES" ;;
        esac
    fi
    IP4=$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | head -1)
    if [ -n "$IP4" ]; then ok "eth0 has IPv4 $IP4"; else bad "eth0 has no IPv4 address"; fi
    GW=$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')
    if [ -n "$GW" ]; then
        ok "default gateway $GW"
        if ping -c 3 -W 2 "$GW" >/dev/null 2>&1; then
            ok "ping gateway OK"
        else
            bad "ping gateway failed"
        fi
    else
        bad "no default route"
    fi
else
    bad "eth0 does not exist"
fi

inf "resolv.conf: $(tr '\n' ' ' < /etc/resolv.conf 2>/dev/null)"
if getent hosts mirrors.aliyun.com >/dev/null 2>&1; then
    ok "DNS resolution works"
else
    warn "DNS resolution failed (external network or DNS server issue)"
fi

# ---- which network stack is this image? (4.3.19) ----
# networkd (默认) 与 networkmanager 是两套互斥的方案：镜像里只会有一套在跑。
# 判据取"谁在管 eth0"，不取 release 文件，这样热切换过的机器也能判对。
if systemctl is-active --quiet NetworkManager.service 2>/dev/null; then
    NETSTACK=networkmanager
else
    NETSTACK=networkd
fi
inf "network stack: $NETSTACK"

if [ "$NETSTACK" = "networkmanager" ]; then
    ok "NetworkManager active"
    if has nmcli; then
        NMSTATE=$(nmcli -t -f RUNNING general 2>/dev/null)
        [ "$NMSTATE" = "running" ] && ok "nmcli: running" || warn "nmcli: ${NMSTATE:-no answer}"
        # eth0 必须被 NM 接管。unmanaged 是 NM 模式最常见的一种"配了不生效"：
        # 多半是 Ubuntu 自带的 10-globally-managed-devices.conf 没删干净。
        ETHST=$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: '$1=="eth0"{print $2}')
        case "$ETHST" in
            connected) ok "eth0 connected under NetworkManager" ;;
            "")        warn "nmcli has no eth0 entry" ;;
            *)         bad "eth0 state under NetworkManager: $ETHST (want connected)" ;;
        esac
        # keyfile 权限不对时 NM 会静默跳过这个连接
        KF=/etc/NetworkManager/system-connections/eth0-dhcp.nmconnection
        if [ -f "$KF" ]; then
            KM=$(stat -c '%a' "$KF" 2>/dev/null)
            [ "$KM" = "600" ] && ok "eth0 keyfile mode 600" || bad "eth0 keyfile mode $KM (NM skips it if not 600)"
        else
            warn "no eth0-dhcp.nmconnection (wired profile missing)"
        fi
    else
        bad "NetworkManager is active but nmcli is missing"
    fi
    # 反方向：dns-sync 在 NM 模式下必须不在跑，否则每 30 秒覆盖一次 NM 写的 DNS
    if systemctl is-active --quiet rk3188-dns-sync.timer 2>/dev/null; then
        bad "rk3188-dns-sync.timer is active under NetworkManager - it overwrites NM's resolv.conf every 30s"
    else
        ok "rk3188-dns-sync.timer not active (correct for NetworkManager)"
    fi
    # wait-online 必须被 mask：它的 [Install] 会被 NM 的 Also= 一起拉起来
    WL=$(systemctl is-enabled NetworkManager-wait-online.service 2>/dev/null)
    [ "$WL" = "masked" ] && ok "NetworkManager-wait-online masked"         || warn "NetworkManager-wait-online is '$WL' (mask it, or boot can stall when no wifi card is plugged)"
else
    for u in rk3188-dns-sync.timer eth0-recover.timer; do
        systemctl is-active --quiet "$u" 2>/dev/null && ok "$u active" || warn "$u not active"
    done
    # 4.3.16：这次开机有没有被"等网络就绪"拖住。
    # 4.3.14 的现场是 wait-online 死等 wlan0 的 DHCP 到 120 秒上限，开机 2 分 12 秒。
    # 判定依据：该单元处于 failed 就说明有链路始终没就绪。
    if systemctl is-failed --quiet systemd-networkd-wait-online.service 2>/dev/null; then
        warn "systemd-networkd-wait-online FAILED this boot - a link never came online; boot was likely delayed by the 120s timeout. Check RequiredForOnline=no in /etc/systemd/network/25-wlan.network"
    else
        ok "systemd-networkd-wait-online not failed"
    fi
fi

# ---------------------------------------------------------------- 8. USB
sec "8. USB (dwc2 + FE2.1 hub + automount)"
if has lsusb; then
    USB=$(lsusb 2>/dev/null)
    if [ -n "$USB" ]; then
        inf "lsusb:"
        printf '%s\n' "$USB" | sed 's/^/         /'
        case "$USB" in
            *Hub*|*hub*) ok "a USB hub is enumerated (FE2.1)" ;;
            *)           warn "no hub found on the USB bus" ;;
        esac
    else
        bad "lsusb returned nothing (no USB bus at all)"
    fi
else
    warn "lsusb not installed, skipping device list"
fi

if [ -e /sys/bus/usb/devices/usb1 ]; then ok "usb1 root hub present"; else warn "usb1 root hub missing"; fi
inf "dmesg dwc2: $(dmesg 2>/dev/null | grep -i dwc2 | tail -3 | tr '\n' '|')"

[ -x /usr/local/sbin/rk3188-usb-mount.sh ] && ok "rk3188-usb-mount.sh present and executable" \
    || bad "rk3188-usb-mount.sh missing or not executable"
[ -f /etc/udev/rules.d/99-usb-automount.rules ] && ok "99-usb-automount.rules present" \
    || bad "99-usb-automount.rules missing"
[ -f /etc/systemd/system/rk3188-usb-mount@.service ] && ok "rk3188-usb-mount@.service present" \
    || bad "rk3188-usb-mount@.service missing"
# 冷插兜底：开机前就插着的盘靠这个一次性扫描，缺了就会出现"热插能挂、冷插不挂"
if [ -f /etc/systemd/system/rk3188-usb-scan.service ]; then
    if systemctl is-enabled rk3188-usb-scan.service >/dev/null 2>&1; then
        ok "rk3188-usb-scan.service enabled (cold-plug fallback)"
    else
        bad "rk3188-usb-scan.service present but NOT enabled"
    fi
    inf "usb-scan last result: $(systemctl show -p Result --value rk3188-usb-scan.service 2>/dev/null)"
else
    bad "rk3188-usb-scan.service missing (plugged-before-boot sticks will not mount)"
fi
# 分区规则不能挂 ID_FS_USAGE：冷插时 blkid 还没就绪，条件不命中就整条失效
RUL=/etc/udev/rules.d/99-usb-automount.rules
if [ -f "$RUL" ] && grep -q 'KERNEL=="sd\[a-z\]\[0-9\]\*".*ID_FS_USAGE' "$RUL" 2>/dev/null; then
    bad "usb rule gates on ID_FS_USAGE -> cold-plug will be missed"
else
    ok "usb rule does not gate partitions on blkid"
fi
inf "udisks-like helper: $(command -v udisksctl >/dev/null 2>&1 && echo present || echo absent)"

if [ -f /etc/rk3188-usb-force-rw ]; then
    inf "/etc/rk3188-usb-force-rw EXISTS -> dirty NTFS volumes get forced rw mount"
else
    inf "/etc/rk3188-usb-force-rw absent -> dirty NTFS volumes mount read-only (safe default)"
fi

inf "mounted removable: $(mount 2>/dev/null | awk '$3 ~ /^\/media\//{printf "%s(%s) ", $3, $5}')"
inf "/media content: $(ls /media 2>/dev/null | tr '\n' ' ')"

# USB 无线网卡（可选）：装了工具就报接口与固件状态；没装就完全不出现，不干扰默认验收
if command -v wpa_supplicant >/dev/null 2>&1; then
    WL=$(ls -d /sys/class/net/wl* 2>/dev/null | wc -l)
    if [ "$WL" -gt 0 ]; then
        for w in /sys/class/net/wl*; do
            _wn=$(basename "$w")
            inf "wireless $_wn: $(cat "$w/operstate" 2>/dev/null)"
            # systemd 会按 MAC 起 wlxXXXXXXXX 这种名字；名字一变，wpa_supplicant@实例名
            # 与 /etc/wpa_supplicant/*.conf 就对不上，重启不会自动连。
            case "$_wn" in
                wlan0) ;;
                wlx*|wlp*|wl[0-9]*) warn "$_wn 不是 wlan0：按 MAC 命名了，重启后可能不自动重连（4.3.15 起由 99-wlan0.rules 压成 wlan0）" ;;
            esac
        done
        if [ -f /etc/udev/rules.d/99-wlan0.rules ]; then
            ok "99-wlan0.rules present（所有无线网卡统一命名 wlan0）"
        else
            warn "缺 /etc/udev/rules.d/99-wlan0.rules —— 插不同网卡会得到不同名字"
        fi
        if [ "$NETSTACK" = "networkmanager" ]; then
            inf "connect with: wifi-connect.sh <SSID> <password>  (nmcli inside; also editable in CWNAS WiFi page)"
        else
            inf "connect with: wifi-connect.sh <SSID> <password>  (wpa_supplicant; CWNAS WiFi page stays read-only)"
        fi
    else
        inf "wpa_supplicant present but no wlan interface (dongle not plugged?)"
    fi
    NFW=0
    for d in rtlwifi rtw88 mt76 rtl_nic; do
        [ -d "/lib/firmware/$d" ] && NFW=$((NFW + $(find "/lib/firmware/$d" -type f 2>/dev/null | wc -l)))
    done
    for f in regulatory.db mt7601u.bin htc_7010.fw htc_9271.fw; do
        [ -f "/lib/firmware/$f" ] && NFW=$((NFW + 1))
    done
    REL_WIFI=$(awk -F'"' '/^USB_WIFI=/{print $2}' /etc/rk3188-release 2>/dev/null)
    if [ "$NFW" -gt 0 ]; then
        ok "wireless firmware present: ${NFW} files（rtw88=$([ -d /lib/firmware/rtw88 ] && echo yes || echo no) rtlwifi=$([ -d /lib/firmware/rtlwifi ] && echo yes || echo no)）"
        # regulatory.db 来自 wireless-regdb 包，和 linux-firmware 不是一回事；
        # 缺了它 cfg80211 只用 00 世界域：2.4G 能连，5G 多数信道判非法。
        if [ -f /lib/firmware/regulatory.db ]; then
            ok "regulatory.db present（法规域正常，5G 信道可用）"
        else
            warn "缺 regulatory.db —— 只能用 00 世界域，5G 多数信道会被判非法（装上 wireless-regdb 即解决）"
        fi
    elif [ "$REL_WIFI" = "on" ]; then
        bad "USB_WIFI=on 但这台机器 /lib/firmware 里一个无线固件都没有 —— 插卡会卡在 'Direct firmware load failed'"
        inf "   这是构建期没装进去（rootfs 空间不足或软件源取不到固件包），不是网卡坏了"
        # 顺手把"为什么装不进"的现场数据打出来：以后不用再手敲一堆命令去问
        inf "   df: / $(df -h / | awk 'NR==2{print $2" 总 / "$4" 可用"}') ; /dev/shm $(df -h /dev/shm 2>/dev/null | awk 'NR==2{print $2}')"
        inf "   mem: $(free -m 2>/dev/null | awk '/Mem:/{print "总"$2"MB 可用"$7"MB"}')"
        for pkg in linux-firmware firmware-realtek firmware-misc-nonfree; do
            if command -v apt-cache >/dev/null 2>&1; then
                CAND=$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2; exit}')
                SZ=$(apt-cache show "$pkg" 2>/dev/null | awk '/^Size:/{printf "%.0fMB", $2/1048576; exit}')
                inf "   apt: $pkg -> ${CAND:-（无输出）}${SZ:+  ($SZ)}"
            else
                inf "   apt: apt-cache 不存在"
            fi
        done
        inf "   组件: $(grep -h '^deb ' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ' ' | cut -c1-100)"
    else
        inf "firmware: 未安装（本次构建 USB_WIFI=off）"
    fi
fi

# ---------------------------------------------------------------- 9. 显示
sec "9. display (VOP0 -> panel-dpi -> MS7210)"
if [ -e /dev/fb0 ]; then
    ok "/dev/fb0 exists"
    inf "fb0 virtual_size=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null) stride=$(cat /sys/class/graphics/fb0/stride 2>/dev/null)"
    VS=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null)
    case "$VS" in
        1920,1080) ok "framebuffer is 1920x1080 (1080p60 pack)" ;;
        1280,720)  warn "framebuffer is 1280x720 (720p pack)" ;;
        *)         warn "framebuffer size unexpected: $VS" ;;
    esac
else
    bad "/dev/fb0 missing"
fi

inf "dri nodes: $(ls /dev/dri 2>/dev/null | tr '\n' ' ')"

if [ -d /sys/bus/i2c/devices/2-002b ]; then
    ok "MS7210 bound on i2c2 @0x2b"
else
    bad "MS7210 (i2c2 @0x2b) not bound"
fi
inf "dmesg ms7210: $(dmesg 2>/dev/null | grep -i ms7210 | tail -3 | tr '\n' '|')"

if has i2cdetect; then
    inf "i2c-2 scan (a bound chip shows as UU, that is the healthy case):"
    i2cdetect -y -r 2 2>/dev/null | sed -n '1,9p' | sed 's/^/         /'
fi

if [ -e /dev/fb0 ] && [ -w /dev/fb0 ]; then
    inf "screen content: run   cat /dev/urandom > /dev/fb0   to force visible noise"
fi

# ---------------------------------------------------------------- 10. 音频
sec "10. audio (ES8316 codec + i2s0)"
if [ -d /sys/bus/i2c/devices/4-0010 ]; then
    ok "ES8316 bound on i2c4 @0x10"
else
    bad "ES8316 (i2c4 @0x10) not bound"
fi
[ -e /proc/asound/card0 ] && ok "/proc/asound/card0 exists" || bad "/proc/asound/card0 missing"
if has aplay; then
    inf "aplay -l:"
    aplay -l 2>/dev/null | sed -n '1,6p' | sed 's/^/         /'
fi
if has amixer; then
    CNT=$(amixer -c 0 scontrols 2>/dev/null | wc -l)
    if [ "$CNT" -gt 0 ] 2>/dev/null; then ok "mixer has $CNT controls"; else bad "mixer has no controls"; fi
fi
[ -f /var/lib/alsa/asound.state ] && ok "asound.state present (volume will be restored at boot)" \
    || warn "asound.state absent (first boot writes it)"
systemctl is-active --quiet rk3188-audio-init.service 2>/dev/null && ok "rk3188-audio-init.service active" \
    || warn "rk3188-audio-init.service not active"

# ---------------------------------------------------------------- 11. GPU
sec "11. GPU (Mali-400 / lima)"
if [ -e /dev/dri/renderD128 ]; then ok "/dev/dri/renderD128 present"; else bad "renderD128 missing - lima not enabled in this build"; fi
if dmesg 2>/dev/null | grep -qi 'lima 10090000'; then
    ok "lima probed (10090000.gpu)"
    inf "$(dmesg 2>/dev/null | grep -i lima | tail -3 | tr '\n' '|')"
else
    bad "no 'lima 10090000' in dmesg"
fi
DRI=$(ls -d /usr/lib/*-linux-gnueabihf/dri 2>/dev/null | head -1)
if [ -n "$DRI" ] && [ -e "$DRI/lima_dri.so" ]; then
    ok "Mesa lima driver present: $DRI/lima_dri.so"
else
    bad "lima_dri.so missing (Mesa lima not installed)"
fi
if has kmscube; then
    ok "kmscube present - run it to see the spinning cube"
else
    warn "kmscube missing - cannot do visual GL test"
fi

# ---------------------------------------------------------------- 12. VPU
sec "12. VPU (hantro H.264 decode)"
if ls /dev/video* >/dev/null 2>&1; then
    ok "/dev/video* present: $(ls /dev/video* | tr '\n' ' ')"
    for d in /sys/class/video4linux/video*; do
        [ -e "$d/name" ] && inf "$(basename "$d") = $(cat "$d/name")"
    done
else
    bad "no /dev/video* - hantro not enabled in this build"
fi
if dmesg 2>/dev/null | grep -qiE 'hantro|verisilicon|rk3066-vpu'; then
    ok "hantro/vpu driver probed"
    inf "$(dmesg 2>/dev/null | grep -iE 'hantro|verisilicon' | tail -3 | tr '\n' '|')"
else
    bad "no hantro probe message in dmesg"
fi
if lsmod 2>/dev/null | grep -q hantro; then
    inf "module: $(lsmod | grep hantro)"
else
    inf "hantro is built into the kernel (no module entry) or not loaded"
fi

# ---------------------------------------------------------------- 13. LED
sec "13. LEDs"
for l in 'adesk:red:power' 'adesk:blue:status'; do
    if [ -d "/sys/class/leds/$l" ]; then
        ok "led $l registered, brightness=$(cat "/sys/class/leds/$l/brightness" 2>/dev/null)"
    else
        bad "led $l missing"
    fi
done
# 蓝灯终态：login 出现后应该是"常亮"。
# 判据不看 trigger 的具体字符串（内核在无触发器时可能打 "none" 也可能打 "[none]"），
# 只看两件确定的事：还挂着会闪的触发器吗？亮度是不是 1？
BL=/sys/class/leds/adesk:blue:status
if [ -d "$BL" ]; then
    BTRG=$(cat "$BL/trigger" 2>/dev/null)
    BBR=$(cat "$BL/brightness" 2>/dev/null)
    case "$BTRG" in
        *"[timer]"*|*"[heartbeat]"*|*"[activity]"*)
            bad "blue led still blinking: trigger=$(printf '%s' "$BTRG" | tr -d '\n' | cut -c1-50)" ;;
        *)
            if [ "$BBR" = "1" ]; then
                ok "blue led steady on (brightness=1, no blinking trigger)"
            else
                bad "blue led brightness=${BBR:-?} (expected 1 = steady on)"
            fi ;;
    esac
fi
if systemctl is-enabled rk3188-led-status.service >/dev/null 2>&1; then
    ok "rk3188-led-status.service enabled"
else
    bad "rk3188-led-status.service not enabled (blue led would keep blinking)"
fi

# ---------------------------------------------------------------- 14. 看门狗 / 取证
sec "14. watchdog / pstore / forensics"
[ -e /dev/watchdog ] && ok "/dev/watchdog present" || bad "/dev/watchdog missing"
WD=$(grep -rhs '^RuntimeWatchdogSec=' /etc/systemd/system.conf /etc/systemd/system.conf.d/ 2>/dev/null | head -1)
if [ -n "$WD" ]; then
    ok "systemd $WD"
else
    bad "RuntimeWatchdogSec not set (looked in system.conf and system.conf.d)"
fi
inf "effective: $(systemctl show -p RuntimeWatchdogUSec 2>/dev/null)"
[ -d /sys/fs/pstore ] && ok "/sys/fs/pstore exists" || warn "/sys/fs/pstore missing"
if [ -d /proc/device-tree/reserved-memory ]; then
    R=$(ls /proc/device-tree/reserved-memory 2>/dev/null | tr '\n' ' ')
    inf "reserved-memory nodes: $R"
    case "$R" in
        *ramoops*) ok "ramoops reserved-memory node present" ;;
        *)         bad "ramoops node missing - no crash log after a hang" ;;
    esac
fi
inf "pstore content: $(ls /sys/fs/pstore 2>/dev/null | tr '\n' ' ')"

# ---------------------------------------------------------------- 15. 服务
sec "15. systemd services"
# 网络相关单元按栈切换：NM 模式下 systemd-networkd / dns-sync 本来就该是 inactive，
# 把它们写进这张表只会每次都报 WARN，把真正的异常淹掉。
if [ "$NETSTACK" = "networkmanager" ]; then
    UNITS="NetworkManager.service ssh.service rk3188-modorder.service rk3188-growfs.service rk3188-usb-scan.service eth0-recover.timer irq-affinity.service rk3188-audio-restore.service systemd-timesyncd.service"
else
    UNITS="systemd-networkd.service ssh.service rk3188-modorder.service rk3188-growfs.service rk3188-usb-scan.service rk3188-dns-sync.timer eth0-recover.timer irq-affinity.service rk3188-audio-restore.service systemd-timesyncd.service"
fi
[ -d /sys/devices/system/cpu/cpu0/cpufreq ] && UNITS="$UNITS cpu-governor.service"
for u in $UNITS; do
    if systemctl is-enabled --quiet "$u" 2>/dev/null; then EN="enabled"; else EN="disabled"; fi
    if systemctl is-active  --quiet "$u" 2>/dev/null; then AC="active";  else AC="inactive"; fi
    case "$AC" in
        active) ok "$u $AC / $EN" ;;
        *)      warn "$u $AC / $EN" ;;
    esac
done
# 每周 TRIM：保证 4G eMMC 用久了写入不掉速
if systemctl is-enabled --quiet rk3188-fstrim.timer 2>/dev/null; then
    ok "rk3188-fstrim.timer enabled (weekly eMMC TRIM)"
else
    warn "rk3188-fstrim.timer not enabled - long-term write speed will degrade"
fi
FAILED=$(systemctl --failed --no-legend --no-pager 2>/dev/null | wc -l)
if [ "$FAILED" -eq 0 ] 2>/dev/null; then ok "no failed units"; else warn "$FAILED failed unit(s):"; systemctl --failed --no-legend --no-pager 2>/dev/null | sed 's/^/         /'; fi

# ---------------------------------------------------------------- 16. 时钟 / 中断
sec "16. clocks and interrupts"
# clk_summary 依赖 debugfs；没挂就挂一下（只读操作，不改任何配置）
if [ ! -d /sys/kernel/debug/clk ] && [ "$(id -u)" = "0" ]; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
fi
clk() { awk -v n="$1" '$0 ~ n {for(i=2;i<=NF;i++) if ($i+0>1000000){print $i; exit}}' /sys/kernel/debug/clk/clk_summary 2>/dev/null; }
if [ -d /sys/kernel/debug/clk ]; then
    DC=$(clk dclk_lcdc0)
    if [ "$DC" = "148500000" ]; then ok "dclk_lcdc0 = 148.5MHz (1080p60)"; else warn "dclk_lcdc0 = ${DC:-unreadable} (expect 148500000)"; fi
    inf "aclk_gpu = $(clk aclk_gpu)"
    inf "sclk_emmc = $(clk sclk_emmc)"
    # armclk 这条容易误读：clk_summary 里 armclk 可能是 mux/div，第一列精确匹配才对；
    # 以前只 awk 出"第一个 >1MHz 的数字"，DVFS 开着时可能拿到父 PLL 的 891MHz，
    # 看着像"调频没生效"。这里精确取值，并与 cpufreq 交叉核对，矛盾就报出来。
    CF=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)
    AC=$(awk '$1=="armclk"{print $5; exit}' /sys/kernel/debug/clk/clk_summary 2>/dev/null)
    inf "armclk = ${AC:-unreadable}（clk_summary 首列精确匹配 armclk）"
    if [ -n "$CF" ]; then
        inf "cpufreq cur_freq = ${CF} kHz"
        if [ -n "$AC" ] && [ "$AC" -gt 0 ] 2>/dev/null; then
            D=$(( AC > CF*1000 ? AC - CF*1000 : CF*1000 - AC ))
            if [ "$D" -gt 50000000 ]; then
                warn "armclk(${AC}) 与 cpufreq(${CF}kHz) 差 $((D/1000000))MHz —— 先看原始行再判断，别急着说调频没生效"
                grep -E 'armclk' /sys/kernel/debug/clk/clk_summary 2>/dev/null | sed 's/^/         /' | head -6
            fi
        fi
    fi
else
    warn "/sys/kernel/debug/clk unreadable - is debugfs mounted?"
fi

inf "interrupts (mmc / eth):"
grep -iE 'mmc|eth|dw-mci' /proc/interrupts 2>/dev/null | sed 's/^/         /' | head -6

# ---------------------------------------------------------------- 17. 温度
sec "17. thermal"
for z in /sys/class/thermal/thermal_zone*; do
    [ -e "$z/temp" ] || continue
    T=$(cat "$z/temp" 2>/dev/null)
    case "$T" in
        ''|*[!0-9-]*) continue ;;
    esac
    C=$((T / 1000))
    if [ "$C" -gt 0 ] 2>/dev/null; then
        N=$(cat "$z/type" 2>/dev/null)
        if [ "$C" -ge 65 ]; then warn "thermal $N = ${C}C (hot)"; else ok "thermal $N = ${C}C"; fi
    fi
done

# ---------------------------------------------------------------- 18. Docker 底座
# 4.3.18：内核补了 netfilter / bridge。这里只验"内核给不给面子"，不验 docker 有没有装。
sec "18. container prerequisites (netfilter / bridge / overlay)"
if [ -r /proc/net/ip_tables_names ]; then
    ok "ip_tables registered (legacy iptables path available)"
else
    warn "no /proc/net/ip_tables_names -> CONFIG_IP_NF_IPTABLES missing or module not loaded"
    inf "try: modprobe ip_tables; then re-run"
fi
if [ -d /sys/module/nf_tables ] || grep -q '^nf_tables' /proc/modules 2>/dev/null; then
    ok "nf_tables present (iptables-nft / nft backend)"
else
    inf "nf_tables not loaded yet (loads on first iptables -L; not an error)"
fi
if [ -n "$(lsmod 2>/dev/null | awk '$1=="bridge"{print $1}')" ] || [ -d /sys/class/net/docker0 ]; then
    ok "bridge module/docker0 present"
else
    inf "bridge module not loaded yet (dockerd loads it; harmless before that)"
fi
if [ -e /proc/filesystems ] && grep -qw overlay /proc/filesystems; then
    ok "overlay filesystem supported"
else
    warn "overlay not in /proc/filesystems -> CONFIG_OVERLAY_FS missing, docker storage driver will fail"
fi
if command -v iptables >/dev/null 2>&1; then
    if iptables -L -n >/dev/null 2>&1; then
        ok "iptables -L works (kernel tables reachable)"
    else
        warn "iptables binary present but kernel tables unreachable -> netfilter incomplete"
    fi
    # 只查 -L（filter 表）会漏掉 nat：nft 后端缺 nft_chain_nat.ko（CONFIG_NFT_NAT）时，
    # filter 表一切正常，唯独 nat 报
    #   iptables v1.8.7 (nf_tables): CHAIN_ADD failed (No such file or directory): chain PREROUTING
    # 表现就是 dockerd 卡在 "Error initializing network controller"、CWNAS 只显示"启动超时"。
    # 4.3.18 第一版就栽在这个坑里，所以这里必须单独验 nat 表。
    if iptables -t nat -S >/dev/null 2>&1; then
        ok "iptables -t nat reachable (port mapping / MASQUERADE can work)"
    else
        warn "iptables -t nat FAILED -> nft 后端缺 CONFIG_NFT_NAT，或 legacy 缺 CONFIG_IP_NF_NAT；dockerd 必然 exit 1"
        inf "临时绕过: update-alternatives --set iptables /usr/sbin/iptables-legacy"
        inf "           update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy"
    fi
else
    inf "iptables binary not installed (dockerd needs it; apt install iptables docker.io)"
fi

# ---------------------------------------------------------------- 19. 语言
# 4.3.18：只留中英文，并且第一次真正跑了 locale-gen。
sec "19. locale (zh_CN / en_US only)"
if [ -d /usr/lib/locale/zh_CN.utf8 ]; then
    ok "zh_CN.utf8 generated"
else
    warn "zh_CN.utf8 missing -> Chinese filenames may show as '?'"
fi
if [ -d /usr/lib/locale/en_US.utf8 ]; then
    ok "en_US.utf8 generated"
else
    warn "en_US.utf8 missing"
fi
inf "LANG=${LANG:-<unset>}"
# 4.3.18 起默认中文。这里判断的是"默认值对不对"，不是"能不能用"：
# 临时 export 成英文是允许的，所以只报 WARN 不报 FAIL。
case "${LANG:-}" in
    zh_CN.UTF-8|zh_CN.utf8) ok "default language is Chinese (zh_CN.UTF-8)";;
    "") warn "LANG is unset -> console falls back to C/POSIX";;
    *)  warn "LANG=${LANG} (image default is zh_CN.UTF-8)";;
esac
if [ -f /etc/timezone ]; then
    TZ_F=$(cat /etc/timezone 2>/dev/null)
    if [ "$TZ_F" = "Asia/Shanghai" ]; then ok "timezone = Asia/Shanghai"; else warn "timezone = ${TZ_F} (expected Asia/Shanghai)"; fi
else
    warn "/etc/timezone missing (timedatectl / some tools read it)"
fi
if [ -f /etc/locale.gen ]; then
    N=$(grep -cE '^[a-z]{2}_[A-Z]{2}\.UTF-8 UTF-8' /etc/locale.gen 2>/dev/null || echo 0)
    if [ "$N" -le 3 ]; then
        ok "locale.gen has ${N} entries (zh_CN + en_US as designed)"
    else
        warn "locale.gen has ${N} entries (expected 2)"
    fi
fi

# ---------------------------------------------------------------- 20. apt 源索引
# 4.3.18 起索引随镜像走（KEEP_APT_LISTS=1），目的是"刷完机直接 apt install"。
# 索引不在不算故障（apt update 一下就有了），所以只 WARN。
sec "20. apt package index (offline install)"
if ls /var/lib/apt/lists/*_Packages* >/dev/null 2>&1; then
    ok "package index present ($(du -sh /var/lib/apt/lists 2>/dev/null | cut -f1)) -> apt install works without update"
else
    warn "no package index -> run 'apt update' before the first 'apt install'"
fi

# ---------------------------------------------------------------- 汇总
sec "summary"
printf '  PASS=%s  FAIL=%s  WARN=%s\n' "$PASS" "$FAIL" "$WARN"
if [ "$FAIL" -eq 0 ]; then
    printf '  RESULT: hardware acceptance PASSED\n'
else
    printf '  RESULT: %s check(s) FAILED - see [FAIL] lines above\n' "$FAIL"
fi
printf '  note: a single green run does not prove long-term stability\n'
printf '        (intermittent hangs need hours of uptime, check: uptime)\n\n'

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
