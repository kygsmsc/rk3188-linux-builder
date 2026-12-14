#!/bin/bash
# lib/rootfs_inner.sh — chroot 内配置（三发行版兼容）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C LANG=C
export SYSTEMD_OFFLINE=1

DISTRO="${DISTRO:-ubuntu}"

echo "==> [${MODE} / ${DISTRO}] 挂载 tmpfs"
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
mkdir -p /var/cache/apt/archives
mount -t tmpfs tmpfs /var/cache/apt/archives 2>/dev/null || true

cat > /etc/apt/apt.conf.d/99minimize << 'APTCONF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
DPkg::Options:: "--path-exclude=/usr/share/doc/*";
DPkg::Options:: "--path-exclude=/usr/share/man/*";
DPkg::Options:: "--path-exclude=/usr/share/info/*";
DPkg::Options:: "--path-exclude=/usr/share/lintian/*";
DPkg::Options:: "--path-exclude=/usr/share/groff/*";
APTCONF

cat > /etc/apt/apt.conf.d/99locale-keep << 'LOCCONF'
DPkg::Options:: "--path-exclude=/usr/share/locale/*";
DPkg::Options:: "--path-include=/usr/share/locale/en/*";
DPkg::Options:: "--path-include=/usr/share/locale/zh_CN/*";
LOCCONF

cat > /etc/apt/apt.conf.d/99-no-translations << 'APTCONF'
Acquire::IndexTargets::deb::DEP-11::DefaultEnabled "false";
Acquire::IndexTargets::deb::DEP-11-icons::DefaultEnabled "false";
Acquire::IndexTargets::deb::DEP-11-icons-small::DefaultEnabled "false";
Acquire::IndexTargets::deb::DEP-11-icons-large::DefaultEnabled "false";
Acquire::Languages "none";
APTCONF

CODENAME="${UBUNTU_CODENAME:-jammy}"
echo "==> 发行版: $DISTRO  代号: $CODENAME"

case "${DISTRO}" in
  debian)
    cat > /etc/apt/sources.list << SOURCES
deb http://deb.debian.org/debian ${CODENAME} main
deb http://deb.debian.org/debian ${CODENAME}-updates main
deb http://deb.debian.org/debian-security ${CODENAME}-security main
SOURCES
    ;;
  armbian)
    cat > /etc/apt/sources.list << SOURCES
deb http://deb.debian.org/debian ${CODENAME} main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${CODENAME}-updates main contrib non-free non-free-firmware
deb http://deb.debian.org/debian-security ${CODENAME}-security main contrib non-free non-free-firmware
SOURCES
    rm -f /etc/apt/sources.list.d/armbian*.list 2>/dev/null || true
    ;;
  ubuntu|*)
    if [ "$CODENAME" = "noble" ]; then
        mkdir -p /etc/apt/sources.list.d
        cat > /etc/apt/sources.list.d/ubuntu.sources << SOURCES
Types: deb
URIs: ${MIRROR}
Suites: ${CODENAME} ${CODENAME}-updates ${CODENAME}-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: ${MIRROR}
Suites: ${CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
SOURCES
        : > /etc/apt/sources.list
    else
        cat > /etc/apt/sources.list << SOURCES
deb ${MIRROR} ${CODENAME} main restricted universe multiverse
deb ${MIRROR} ${CODENAME}-updates main restricted universe multiverse
deb ${MIRROR} ${CODENAME}-security main restricted universe multiverse
deb ${MIRROR} ${CODENAME}-backports main restricted universe multiverse
SOURCES
    fi
    ;;
esac

if [ "${DISTRO}" = "debian" ]; then
  if ! dpkg -l debian-archive-keyring >/dev/null 2>&1; then
    apt-get install -y -qq debian-archive-keyring 2>/dev/null || true
  fi
fi

apt-get update -qq
apt-get -f install -y -qq 2>&1 || true

# ---- 修改点 A：补 kmod（ttl-11 实证）----
# 原值（保留备查）：
# PKGS="systemd systemd-sysv dbus udev \
#   ifupdown isc-dhcp-client iproute2 iputils-ping iputils-arping procps \
#   openssh-server ssh sudo e2fsprogs ca-certificates \
#   vim-tiny less wget curl cron locales tzdata \
#   file network-manager wpasupplicant iw rfkill iptables systemd-timesyncd"
# 为什么补：缺 kmod 时 /bin/kmod、/sbin/modprobe 都不存在，导致
#   kmod-static-nodes.service 报 "Failed at step EXEC spawning /bin/kmod"，
#   modprobe@configfs/drm/fuse/efi_pstore 全部 "Executable /sbin/modprobe missing, skipping"，
#   文末的 depmod -a 也无法执行（内核模块依赖表建不出来）。
PKGS="systemd systemd-sysv dbus udev kmod python3 \
  ifupdown isc-dhcp-client iproute2 iputils-ping iputils-arping procps \
  openssh-server ssh sudo e2fsprogs ca-certificates \
  vim-tiny less wget curl cron locales tzdata \
  file network-manager wpasupplicant iw rfkill iptables systemd-timesyncd \
  ethtool net-tools"

# 第七十八轮：补 ethtool 与 net-tools。
#   起因：装 CWNAS 后"网卡信息无法获取"。CWNAS 读网卡速率/双工/链路
#   状态走的是 ethtool 和 ifconfig，而 Ubuntu Base 本身不带这两个包，
#   PKGS 里也没列 —— 等于镜像里根本没有。
#   体积代价：ethtool 约 200KB（含 libmnl），net-tools 约 900KB，
#   相对 3.7GB 的 eMMC 可忽略，但对"能不能把网卡信息显示出来"是决定性的。
#   这属于"瘦身过度导致功能缺失"，与"保障现有功能"的前提冲突，必须补回。

# python3：与网口无关（第八十二轮）。
#   网口完全由 DTB + realtek.c 完成，rootfs 里没有 mdio-scan、也不写任何 PHY 寄存器，
#   所以 python3 不是网口依赖。保留它只有一个原因：CWNAS 这类 NAS 面板的脚本要 python3。
#   要瘦身可以直接从 PKGS 里删 python3，网口不受影响。

# 第七十五轮：不再装 rsyslog 与 bash-completion。
#   rsyslog：与 journald 功能完全重复，常驻约 10MB RSS，还额外往 eMMC 双写一份。
#     需要 syslog 协议时再 `apt install rsyslog`，或用 `journalctl -f` 替代。
#   bash-completion：无人值守设备用不上，纯占磁盘。
# 原值（保留备查）：[ "${DISTRO}" = "ubuntu" ] && PKGS="$PKGS rsyslog bash-completion"

apt-get install -y -qq --no-install-recommends $PKGS

if [ -x /usr/sbin/iptables-legacy ]; then
    update-alternatives --set iptables /usr/sbin/iptables-legacy 2>/dev/null || true
    update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy 2>/dev/null || true
fi

# 第 102 轮：补 alsa-utils（aplay / amixer / speaker-test）。
#   起因：刷完第 101 轮包后 aplay 不存在，音频验收做不了（上一轮是手工装的，
#   重刷就没了）。alsa-utils 体积约 600KB，却决定"能不能验证声音"。
apt-get install -y -qq --no-install-recommends \
  util-linux usbutils dosfstools ntfs-3g exfat-fuse eject i2c-tools gpiod \
  alsa-utils

# 音量与开机预热都由内核 + DTS 完成，rootfs 不再装任何音频辅助脚本：
#   默认音量   DTS 的 everest,dac-volume-reg（es8316 驱动 probe 时写寄存器）
#   音量保持   驱动在解除静音时把 regmap 缓存刷回芯片
#   首次播放   驱动在 DAI probe 预热 sclk_i2s0，不再需要开机预热脚本
# 运行时调整仍用标准 ALSA：amixer -c 0 sset 'DAC Playback Volume' N

cat > /etc/udev/rules.d/99-usb-storage-mount.rules << 'UDEV'
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z][0-9]", ENV{SYSTEMD_WANTS}+="usb-mount@%k.service"
ACTION=="remove", SUBSYSTEM=="block", KERNEL=="sd[a-z][0-9]", ENV{SYSTEMD_WANTS}+="usb-umount@%k.service"
UDEV

cat > /etc/systemd/system/usb-mount@.service << 'SVC'
[Unit]
Description=Auto-mount USB /dev/%i
After=dev-%i.device
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/usb-mount.sh add %i
ExecStop=/usr/local/sbin/usb-mount.sh remove %i
SVC

cat > /etc/systemd/system/usb-umount@.service << 'SVC'
[Unit]
Description=Auto-unmount USB /dev/%i
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/usb-mount.sh remove %i
SVC

mkdir -p /usr/local/sbin
cat > /usr/local/sbin/usb-mount.sh << 'SCRIPT'
#!/bin/bash
set -euo pipefail
ACTION="$1"; DEV="$2"
DEV_PATH="/dev/$DEV"; MOUNT_POINT="/media/$DEV"
case "$ACTION" in
  add)
    [ -b "$DEV_PATH" ] || exit 0
    sleep 0.5
    FSTYPE=$(blkid -o value -s TYPE "$DEV_PATH" 2>/dev/null || true)
    [ -z "$FSTYPE" ] && exit 0
    mkdir -p "$MOUNT_POINT"
    case "$FSTYPE" in
      vfat|fat|msdos) mount -t vfat -o rw,uid=0,gid=0,umask=000 "$DEV_PATH" "$MOUNT_POINT" || true ;;
      exfat) mount.exfat-fuse -o rw,uid=0,gid=0,umask=000 "$DEV_PATH" "$MOUNT_POINT" 2>/dev/null || mount -t exfat -o rw,uid=0,gid=0,umask=000 "$DEV_PATH" "$MOUNT_POINT" 2>/dev/null || true ;;
      ntfs) mount -t ntfs-3g -o rw,uid=0,gid=0,umask=000 "$DEV_PATH" "$MOUNT_POINT" || true ;;
      *) mount -o rw "$DEV_PATH" "$MOUNT_POINT" 2>/dev/null || true ;;
    esac ;;
  remove)
    umount "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null || true
    rmdir "$MOUNT_POINT" 2>/dev/null || true ;;
esac
SCRIPT
chmod +x /usr/local/sbin/usb-mount.sh

# 日志只放内存：这块板子做移植调试，难免硬断电/panic，一旦 /var/log/journal
# 落盘时被切断就会留下"corrupted or uncleanly shut down"的坏 journal，
# 下次启动 journald 花时间收拾它，系统看起来就像卡在 udevd 上不动。
# 第 99 轮实测踩到过：日志里能看到 renaming and replacing 之后一切正常。
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/10-volatile.conf << 'JCONF'
[Journal]
Storage=volatile
RuntimeMaxUse=64M
SystemMaxUse=64M
JCONF

echo "$HOSTNAME" > /etc/hostname
hostname "$HOSTNAME" 2>/dev/null || true
cat > /etc/hosts << HOSTS
127.0.0.1 localhost
127.0.1.1 $HOSTNAME
HOSTS
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
echo "$TIMEZONE" > /etc/timezone
dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true

# ---- 修改点 C：刷机后扩满 eMMC（第 133 轮改成"手动"）----
# 现象：rootfs.img 是按 rootfs_size=1G 造的，刷进去后 df -h 只有 974M，
#   eMMC 剩下的 2.5G 用不上——因为分区是 blkdevparts 的 "-@24M(rootfs)"
#   （一直延伸到盘尾），但文件系统只有 1G。
#
# 第 21~132 轮的做法是给根分区加 x-systemd.growfs，让 systemd 在挂载点扩。
# 第 133 轮把它从启动关键路径上摘掉，原因是实机出现的硬冻结：
#   开机 9.5s 起 systemd 同时启动
#     systemd-growfs@-.service（在线 EXT4_IOC_RESIZE_FS 大写入 eMMC）
#     systemd-journal-flush.service（把运行日志刷到盘）
#     systemd-sysusers.service（扫 /usr/lib/sysusers.d 建用户）
#   三者抢同一块 eMMC，然后整机在 9.8s 完全静默，ping 不通，
#   等满 5 分钟连 hung-task（120s）和 softlockup（22s）探针都打不出任何栈
#   —— 这不是"任务堵在 I/O 上"（那会打 D 状态栈），而是更底层的冻结。
# 隔离实验：先把这次大写入挪出启动路径，看能否正常进系统。
#   · 能进 login  → 卡死就出在"扩盘 + 并发写 eMMC"这一步，之后改用延后执行；
#   · 照样卡死    → 与扩盘无关，另行定位（内核已加了开机显示自检打印）。
# 空间不会丢：进系统后手动跑一次 /usr/local/sbin/grow-rootfs.sh 即可扩满。
cat > /etc/fstab << 'FSTAB'
LABEL=rootfs     /              ext4       defaults,noatime,errors=remount-ro 0     1
proc             /proc          proc       defaults                          0     0
sysfs            /sys           sysfs      defaults                          0     0
devtmpfs         /dev           devtmpfs   mode=0755,nosuid                  0     0
# /dev/shm 默认上限是 RAM 的 50%（1GB 机器上 339M）。它不预先占用内存，
# 但一旦被 shm 大文件吃满就等于把 RAM 钉死、page cache 被挤掉。
# 这台机器只跑 CWNAS/少量服务，64M 足够；需要更大就改这里再重编。
tmpfs            /dev/shm       tmpfs      defaults,size=64M,nosuid,nodev    0     0
# /tmp 曾经挂 size=64M 的 tmpfs（最早为了构建期省内存），结果装机后任何安装器都会撞
# "No space left on device"：curl|bash 类脚本把安装包和解压内容全放 /tmp，64M 秒满。
# 1GB 内存的机器上 tmpfs 还会吃 RAM，所以干脆不挂，让 /tmp 落在 rootfs（eMMC）。
# 若以后确实想要内存盘，改成 size=256M 这样的小值，别用默认的 50% RAM。
FSTAB

# 手动扩盘脚本：进系统后执行一次 grow-rootfs 即可把根 fs 扩到分区大小。
# 用 systemd 自带的 systemd-growfs（走 EXT4_IOC_RESIZE_FS ioctl，在线扩，
# 不需要 resize2fs 二进制）；万一没有这个 helper 就退回 resize2fs。
cat > /usr/local/sbin/grow-rootfs.sh << 'GROW'
#!/bin/sh
# 把根文件系统扩到分区末尾。只跑一次，跑完 df -h / 应从 974M 变成约 3.5G。
set -e
df -h / | tail -1
grow() {
        if [ -x /usr/lib/systemd/systemd-growfs ]; then
                /usr/lib/systemd/systemd-growfs /
        elif command -v resize2fs >/dev/null 2>&1; then
                dev=$(findmnt -no SOURCE /)
                resize2fs "$dev"
        else
                echo "两个工具都没有：systemd-growfs / resize2fs" >&2
                return 1
        fi
}
grow
echo "--- 扩完 ---"
df -h / | tail -1
GROW
chmod +x /usr/local/sbin/grow-rootfs.sh
mkdir -p /tmp
chmod 1777 /tmp

# ---- 磁盘配额：3.6G 的 eMMC 上别让日志和临时文件把盘吃掉 ----
# journald 默认 SystemMaxUse=10% of fs（这里约 360M），小盘上必须收紧。
mkdir -p /etc/systemd/journald.conf.d /etc/tmpfiles.d
cat > /etc/systemd/journald.conf.d/99-size.conf << 'JCONF'
[Journal]
# 第 132 轮修正：这里原本写的是 Storage=persistent，会把上面
# 10-volatile.conf 的 Storage=volatile 覆盖掉（systemd 按文件名字典序读
# drop-in，99- 在 10- 之后）。后果是"日志只放内存"从第 99 轮起实际没生效，
# journald 一直往 /var/log/journal 落盘；硬断电/panic 一次就留一份坏 journal，
# 下次启动就要花时间收拾，表现成"卡在 Grow File System 之后完全静默"。
# ttl-88（b126）里 journald 自己打的
#   File /var/log/journal/.../system.journal corrupted or uncleanly shut down
# 就是证据。下面的大小上限保留，Storage 统一改成 volatile。
Storage=volatile
# 第七十五轮：32M -> 16M。eMMC 只有 3.6G，日志没必要留 32M；
# 排查网口那类问题 16M（约十几万行）足够，也少占 page cache。
SystemMaxUse=16M
SystemMaxFileSize=4M
RuntimeMaxUse=8M
JCONF
# 第 132 轮：镜像里不要留 /var/log/journal。Storage=volatile 之后 journald
# 根本不会读它，但留着只会白占 eMMC，还会误导下次排查（以为日志是持久的）。
rm -rf /var/log/journal
# /tmp 现在落在 eMMC 上（不再挂 tmpfs），加个温和回收：3 天没动过的清掉，
# 避免装软件的残留越积越多（ttl-73 的 CWNAS 安装就撞过空间）。
cat > /etc/tmpfiles.d/tmp-clean.conf << 'TCONF'
d /tmp 1777 root root 3d
TCONF

# ---- 第七十五轮：低内存机器的内核参数 ----
# 默认 dirty_ratio=20%（1GB 上就是 200MB）意味着一口气攒 200MB 脏页再刷，
# eMMC 写入带宽只有几十 MB/s，攒得越多、刷的时候卡得越久（表现为整机顿一下）。
# 压到 10%/5% 让写盘更平滑；vfs_cache_pressure=50 让 dentry/inode 缓存留久一点，
# NAS 反复扫目录时少读元数据。
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-lowmem.conf << 'SYSCTL'
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10
vm.vfs_cache_pressure = 50
SYSCTL

# ---- 第七十六轮：zram 交换（1GB 跑 CWNAS 的救命项）----
# 1GB DDR3 跑 NAS 服务时，内存回收会把活跃页反复换出/换入到 eMMC，
# 那种抖动就是"卡得不行"的直接体感；再严重点就 OOM 杀进程。
# zram 用压缩内存当 swap：512M 的 zram 在 lz4 下通常能装 1.2~1.5G 数据，
# 代价是压缩/解压占 CPU——而这台机器现在只用过 1 个核，4 核放开后
# CPU 有余量，拿一点换"不卡"是划算的。
# 不想要就 `touch /etc/zram.disabled && systemctl disable zram-swap`。
cat > /usr/local/sbin/zram-swap.sh << 'ZRAMSH'
#!/bin/sh
# zram swap 开关。SIZE 可用 /etc/zram.conf 覆盖。
SIZE=512M
[ -f /etc/zram.conf ] && . /etc/zram.conf

case "$1" in
  start)
    modprobe zram num_devices=1 2>/dev/null || exit 0
    [ -e /dev/zram0 ] || exit 0
    # 选中 lz4：压缩比略低于 zstd，但延迟低得多，适合当 swap
    echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    echo "$SIZE" > /sys/block/zram0/disksize 2>/dev/null || exit 0
    mkswap /dev/zram0 >/dev/null 2>&1 || exit 0
    swapon -p 100 /dev/zram0 2>/dev/null || exit 0
    echo "zram-swap: ${SIZE} lz4 已启用"
    ;;
  stop)
    swapoff /dev/zram0 2>/dev/null || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    ;;
esac
ZRAMSH
chmod 755 /usr/local/sbin/zram-swap.sh

cat > /etc/systemd/system/zram-swap.service << 'ZRAMUNIT'
[Unit]
Description=zram compressed swap
After=local-fs.target
ConditionPathExists=!/etc/zram.disabled

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/zram-swap.sh start
ExecStop=/usr/local/sbin/zram-swap.sh stop

[Install]
WantedBy=multi-user.target
ZRAMUNIT
systemctl enable zram-swap.service 2>/dev/null || true

# ---- 修改点 D：兜底一次性扩容服务（第 133 轮停用，与 fstab 的 growfs 重复）----
# 历史：第 21 轮加 x-systemd.growfs，后来担心某些 systemd 版本不触发，又加了
#   这个 rootfs-grow.service（ExecStart=resize2fs /dev/mmcblk1p1，
#   WantedBy=multi-user.target）。两条路径做的是同一件事：给根分区做
#   EXT4_IOC_RESIZE_FS 在线扩容。
# 第 133 轮把两条都从启动路径摘掉，只留手动脚本 grow-rootfs.sh：
#   - 若 boot 仍冻结 → 说明与扩盘无关（单变量隔离才有效，留着这条就分不清）；
#   - 若 boot 正常   → 确认罪魁是"扩盘 + 并发写 eMMC"，再改成延后执行。
# 原代码（保留备查）：
# R2F="$(command -v resize2fs 2>/dev/null || true)"
# [ -n "$R2F" ] || R2F=/sbin/resize2fs
# cat > /etc/systemd/system/rootfs-grow.service << UNIT
# [Unit]
# Description=First boot: grow root ext4 filesystem to fill the whole eMMC partition
# ConditionPathExists=!/var/lib/.rootfs-grown
# After=local-fs.target
# [Service]
# Type=oneshot
# RemainAfterExit=yes
# ExecStart=${R2F} /dev/mmcblk1p1
# ExecStartPost=/bin/sh -c 'mkdir -p /var/lib && touch /var/lib/.rootfs-grown'
# [Install]
# WantedBy=multi-user.target
# UNIT
# systemctl enable rootfs-grow.service 2>/dev/null || true
rm -f /etc/systemd/system/rootfs-grow.service

echo "root:$ROOT_PASSWORD" | chpasswd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config 2>/dev/null || true
# 第七十五轮：登录时不做反向 DNS（UseDNS yes 会让每次 SSH 登录等 PTR 解析超时，
# 在没有内网 DNS 的家庭网络里经常卡 3~5 秒），并关掉不用的 GSSAPI。
cat >> /etc/ssh/sshd_config << 'SSHD'
UseDNS no
GSSAPIAuthentication no
SSHD

printf '%s\n' "$ROOT_PASSWORD" > /etc/firstboot-pwd.txt
chmod 600 /etc/firstboot-pwd.txt
cat > /usr/local/sbin/firstboot-password.sh << 'SH'
#!/bin/bash
PWDFILE=/etc/firstboot-pwd.txt
[ -f "$PWDFILE" ] || exit 0
if { printf 'root:'; cat "$PWDFILE"; } | chpasswd; then
    rm -f "$PWDFILE"; touch /var/lib/firstboot-password.done
else
    exit 1
fi
SH
chmod +x /usr/local/sbin/firstboot-password.sh

# ---------- 第 167 轮：printk 死了之后，用户态直写 ttyS2 还能不能出字 ----------
# 实测已确认：卡住那会儿网口灯还在 3 秒循环 ⇒ emac-netd 活着 ⇒ 用户态没死，
# 死的只是 printk。所以下一刀要先分清"是 printk 被 console_lock 抱死"还是
# "8250 串口本身被卡住"。用户态写 /dev/ttyS2 走的是 tty 层（tty_lock + port->lock），
# 不碰 console_lock：
#   还能看到 TTYTEST ⇒ console_lock 被抱死（凶手是 fbcon/fbdev 那条）；
#   也看不到        ⇒ 8250 的 port->lock 被占死，问题在串口控制台自身。
cat > /usr/local/sbin/tty-selftest.sh << 'SH'
#!/bin/sh
# 第 167 轮：三次探针，故意跨过 10~11s 那个卡点
sleep 15; echo "TTYTEST 15s" > /dev/ttyS2 2>&1
sleep 15; echo "TTYTEST 30s" > /dev/ttyS2 2>&1
sleep 30; echo "TTYTEST 60s" > /dev/ttyS2 2>&1
exit 0
SH
chmod +x /usr/local/sbin/tty-selftest.sh

cat > /etc/systemd/system/tty-selftest.service << 'SVC'
[Unit]
Description=Round167: userland ttyS2 probe (distinguish console_lock from 8250 lock)
After=local-fs.target
[Service]
Type=simple
ExecStart=/usr/local/sbin/tty-selftest.sh
[Install]
WantedBy=multi-user.target
SVC
systemctl enable tty-selftest.service 2>/dev/null || true

# ============================================================
# 第一百六十九轮：把"10 秒那一步"拆成 7 步手动复现
# ============================================================
# 用 flash/parameter-stress.txt（init=/usr/local/sbin/stress.sh）启动，
# 完全不经过 systemd，按顺序做 7 件事，每步前后各打一条标记。
#
# 关键设计：每步打**两条**标记
#   "## NN"    走用户态 echo -> tty 层 -> 8250，不经过 printk
#   "KMSG-NN"  走 /dev/kmsg -> printk -> console_lock -> 8250
# 卡死时这两条停的位置不一样，就能一刀切开两种死法：
#   * 两条都在、后面的步骤没有  -> 凶手在下一步里
#   * "## " 有、"KMSG-" 没有    -> printk/console_lock 被抱死，CPU 还活着
#   * 两条都没有                -> CPU 整个停了（总线/时钟/电源级）
#
# 七步的顺序按嫌疑排序（不是按 systemd 的顺序）：
#   00 空闲 60s        —— 排除"到点就死的定时器/外部看门狗"
#   01 eMMC 顺序读 200MB —— 原厂 48MHz，本机实测只跑到 31.8MHz，先压读
#   02 64KB 写 + fsync ×20 —— systemd 在 10s 干的正是这种小同步写
#   03 8MB 连写 + fsync   —— 大块写，EDMAC 压力
#   04 小文件 fsync 风暴 ×200 —— 元数据/journal 写，原厂日志里 38.9s 干的活
#   05 i2c 读 MS7210 ×200 —— 排除 i2c 总线被谁拖死
#   06 udevd + 冷插拔    —— systemd 死在 10.0s 时正在跑这个
#   07 exec /sbin/init  —— 前六步都过，说明凶手在 systemd 自己那套里
cat > /usr/local/sbin/stress.sh << 'STRESS'
#!/bin/sh
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t tmpfs tmpfs /run 2>/dev/null
mkdir -p /run/udev

say()  { echo; echo "## $*"; }
ds()   { echo "KMSG-$1" > /dev/kmsg 2>/dev/null || true; }
step() { say "$1 开始"; ds "$1 开始"; }
pass() { say "$1 通过"; ds "$1 通过"; }

echo
echo "########## 第 169 轮：卡点七步复现 ##########"

step 00-idle60
sleep 60
pass 00-idle60

step 01-read200m
dd if=/dev/mmcblk1 of=/dev/null bs=1M count=200 2>&1 | tail -1
pass 01-read200m

step 02-wr64k
i=0
while [ $i -lt 20 ]; do
  dd if=/dev/zero of=/root/st.bin bs=64k count=1 conv=fsync 2>/dev/null
  i=$((i+1))
done
pass 02-wr64k

step 03-wr8m
dd if=/dev/zero of=/root/st8.bin bs=1M count=8 conv=fsync 2>&1 | tail -1
grep -E "mmc|dma" /proc/interrupts 2>/dev/null
pass 03-wr8m

step 04-fsync200
i=0
while [ $i -lt 200 ]; do
  echo x > /root/f$i 2>/dev/null
  i=$((i+1))
done
sync
rm -f /root/f*
pass 04-fsync200

step 05-i2c200
I2CGET=$(command -v i2cget || echo /usr/sbin/i2cget)
i=0
while [ $i -lt 200 ]; do
  "$I2CGET" -y -f 2 0x2b 0x0003 >/dev/null 2>&1
  i=$((i+1))
done
pass 05-i2c200

step 06-coldplug
UD=/lib/systemd/systemd-udevd
ADM=$(command -v udevadm || echo /usr/bin/udevadm)
"$UD" --daemon
"$ADM" monitor --udev >/dev/ttyS2 2>&1 &
sleep 2
"$ADM" trigger --type=subsystems --action=add
"$ADM" trigger --type=devices --action=add
"$ADM" settle --timeout=300
pass 06-coldplug

step 07-exec-systemd
exec /sbin/init
STRESS
chmod +x /usr/local/sbin/stress.sh

# ============================================================
# 第一百七十二轮：preinit 只留"挂载 + 两条打点"，一行文件 I/O 都不做
# ============================================================
# 171 的教训：171 版 preinit 里我加了
#     echo "... " >> /boot-ping.txt    （每 5 秒写一次根文件系统）
#     sync                             （i=0 时立刻来一次全局 sync）
# 结果 170 那套 4/4 不卡的配置，到 171 变成"刷完第一次能进，之后每次必卡"。
# 开机 7.3~10 秒这段，ext4 刚做完 journal replay、systemd 正准备 remount，
# 这时候再往里塞写 + sync，是最不该干的事。
#
# 所以这一版 preinit 只干两件事：
#   ① 把 proc / sysfs / devtmpfs / tmpfs(/run) 提前挂好（不改 systemd 的 unit 编排）；
#   ② 起两条"打点"进程，专门回答那个悬了 40 多轮的问题：
#        - 1 号走 /dev/ttyS2（只过 tty 层，绕开 printk / console_lock）
#        - 2 号走 /dev/kmsg （必过 printk / console_lock）
#      卡住时如果 1 号还在涨、2 号不涨 ⇒ 机器活着，死的是 printk/控制台；
#      两条一起停 ⇒ CPU/总线真死了。这比任何猜测都硬。
#   ③ 打完点就 exec /sbin/init，PID 1 仍然是 systemd，行为和原生启动一致。
# 注意：这里不写任何文件、不 sync、不碰 eMMC —— 这条纪律是本轮的重点。
#
# 第一百七十三轮：172 的第一手结果已经把"两条通道一起停"验证出来了
# （ttl-102.txt 死在 7.85s，tty 与 kmsg 同时断）。但这两条通道都走 tty/printk
# 这一套内核设施，只要 8250 / console_lock 这条路被别的东西占死，两条照样
# 一起停。所以这一轮再加第三条通道：LED 心跳。它写的是 sysfs -> GPIO，
# 与串口、printk、console_lock、eMMC 全部无关 —— 这是唯一"完全不经过内核
# 日志链"的判据，也是唯一肉眼就能看的一手证据。
cat > /usr/local/sbin/preinit.sh << 'PING'
#!/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t tmpfs tmpfs /run 2>/dev/null
mkdir -p /run/udev

# 1 号：tty 通道（只过 tty 层，绕开 printk / console_lock）
(
  i=0
  while [ $i -lt 30 ]; do
    echo "P t=$(cut -d. -f1 /proc/uptime 2>/dev/null)" > /dev/ttyS2 2>&1
    i=$((i+1))
    sleep 2
  done
) &

# 2 号：printk 通道（带 <3> 电平前缀，必过 console_lock；写失败就把错误码回报给 tty 通道）
(
  i=0
  while [ $i -lt 6 ]; do
    msg="<3>KMSG-P t=$(cut -d. -f1 /proc/uptime 2>/dev/null)"
    if echo "$msg" > /dev/kmsg 2>/dev/null; then
      :
    else
      echo "KMSG-FAIL rc=$? t=$(cut -d. -f1 /proc/uptime 2>/dev/null)" > /dev/ttyS2 2>&1
    fi
    i=$((i+1))
    sleep 10
  done
) &

# 3 号：LED 通道（第 173 轮）。这是唯一不经过 UART / printk / console_lock 的判据：
#   /sys/class/leds/.../brightness 写下去就是一次 GPIO 电平翻转，中间只有 sysfs。
#   卡住时用户看一眼盒子：
#     红灯仍在 1 秒一闪  ⇒ 机器活着，死的只是串口/printk 那条路（下一轮直接换掉
#                         console 路线，不再跟 8250 较劲）；
#     红灯一动不动      ⇒ CPU/总线真死了（那就往 DDR/L2/电源/中断风暴那边查）。
#   闪 300 次（约 5 分钟）后把红灯点亮常亮（当电源灯）、蓝灯灭，不影响后续使用。
#   为什么从 60 次加到 300 次：60 秒够盖住"开机头十几秒"的卡死窗口，但盖不住
#   "进 shell 后空转 5 分钟"那个对照实验 —— 那个实验里 LED 就是唯一的判据。
#   173 实测（用户回读）：看得见的那只灯其实挂在 red 这个节点上（GPIO1_B7，
#   物理上看着是蓝白，不是红），所以"闪完转常亮"正好对上 red 末尾写 1；
#   蓝节点（GPIO0_B4）在板上另有一只，不一定看得见。两只都翻，谁被看见都能用。
#
#   173 的第一手结论已经出来了：进 login 后这灯 1 秒一闪、60 次后转常亮；
#   而卡住时它**一动不动** ⇒ 这次是"机器真死"，不是 console 哑。
(
  if [ -w /sys/class/leds/adesk:red:power/brightness ]; then
    n=0
    while [ $n -lt 300 ]; do
      if [ $((n % 2)) -eq 0 ]; then
        echo 0 > /sys/class/leds/adesk:red:power/brightness 2>/dev/null
        echo 1 > /sys/class/leds/adesk:blue:status/brightness 2>/dev/null
      else
        echo 1 > /sys/class/leds/adesk:red:power/brightness 2>/dev/null
        echo 0 > /sys/class/leds/adesk:blue:status/brightness 2>/dev/null
      fi
      n=$((n + 1))
      sleep 1
    done
    echo 1 > /sys/class/leds/adesk:red:power/brightness 2>/dev/null
    echo 0 > /sys/class/leds/adesk:blue:status/brightness 2>/dev/null
    echo "LED-RUN t=$(cut -d. -f1 /proc/uptime 2>/dev/null)（300 次闪完，红灯常亮）" > /dev/ttyS2 2>&1
  else
    echo "NOLED t=$(cut -d. -f1 /proc/uptime 2>/dev/null)（/sys/class/leds 没出现，心跳只能靠串口）" > /dev/ttyS2 2>&1
  fi
) &

exec /sbin/init
PING
chmod +x /usr/local/sbin/preinit.sh

cat > /etc/systemd/system/firstboot-password.service << 'SVC'
[Unit]
Description=First boot: reset root password
ConditionPathExists=/etc/firstboot-pwd.txt
After=local-fs.target
Before=ssh.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/firstboot-password.sh
[Install]
WantedBy=multi-user.target
SVC
systemctl enable firstboot-password.service 2>/dev/null || true

rm -f /etc/network/interfaces.d/eth0
cat > /etc/network/interfaces << 'NETIF'
auto lo
iface lo inet loopback
NETIF

rm -f /usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/10-globally-managed-devices.conf << 'NMOVERRIDE'
[keyfile]
unmanaged-devices=
NMOVERRIDE

mkdir -p /etc/NetworkManager/system-connections
ETH_UUID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "8a8b4b7a-1e6d-4a6c-9b1a-1a2b3c4d5e6f")
if [ -n "${CUSTOM_MAC:-}" ]; then
  cat > /etc/NetworkManager/system-connections/eth0.nmconnection << NMETH0
[connection]
id=eth0
uuid=$ETH_UUID
type=ethernet
interface-name=eth0
autoconnect=true
[ethernet]
cloned-mac-address=$CUSTOM_MAC
[ipv4]
method=auto
[ipv6]
method=auto
NMETH0
else
  cat > /etc/NetworkManager/system-connections/eth0.nmconnection << NMETH0
[connection]
id=eth0
uuid=$ETH_UUID
type=ethernet
interface-name=eth0
autoconnect=true
[ipv4]
method=auto
[ipv6]
method=auto
NMETH0
fi
chmod 600 /etc/NetworkManager/system-connections/eth0.nmconnection

cat > /etc/locale.gen << 'LGEN'
en_US.UTF-8 UTF-8
zh_CN.UTF-8 UTF-8
LGEN
locale-gen 2>/dev/null || true
cat > /etc/default/locale << 'LOCALE'
LANG=en_US.UTF-8
LC_ALL=en_US.UTF-8
LOCALE
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 >/dev/null 2>&1 || true

systemd-machine-id-setup 2>/dev/null || true
rm -f /etc/ssh/ssh_host_*
for _t in rsa ecdsa ed25519; do
  ssh-keygen -t "$_t" -N '' -f "/etc/ssh/ssh_host_${_t}_key" -C "root@${HOSTNAME}" -q >/dev/null 2>&1 || true
done

systemctl enable ssh networking NetworkManager systemd-timesyncd 2>/dev/null || true
systemctl mask motd-news.timer apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer 2>/dev/null || true
# tmp.mount：Ubuntu 自带一个"把 /tmp 挂成 tmpfs"的 unit（默认 50% RAM）。
# 我们的 fstab 已经不挂 /tmp 的 tmpfs，但如果这个 unit 被 enable 就会覆盖 fstab，
# 1GB 机器上又变成几百 MB 内存盘、还可能写满 -> 装机后装大软件报 No space left on device。
# 所以这里显式 disable（不用 mask，留个后路：真想要内存盘可以手动 systemctl start）。
systemctl disable tmp.mount 2>/dev/null || true
rm -f /etc/systemd/system/local-fs.target.wants/tmp.mount 2>/dev/null || true
systemctl set-default multi-user.target 2>/dev/null || true
systemctl enable serial-getty@ttyS2.service 2>/dev/null || true

# ---- 第八十八~九十四轮：电源轻触开关（最终语义：开机门禁，已内核化）----
# 硬件事实（第 100 轮实测定稿，此前"锁存电路"的判断已被推翻）：
#   * 面板键是瞬时轻触开关：运行中短按只让 gpio0-4 出现一个脉冲，PMIC 不响应，
#     系统毫无反应；poweroff（DEV_OFF bit0）之后板子真的黑着，短按才回来。
#   * 板上没有"这次是谁开的机"这根信号（原厂 system_on_flags 未接到 SoC）。
#
# 第一百轮：门禁在内核（DTB + 驱动），rootfs 完全不参与，这里只留说明。
#   * DTS：rk808 节点带 adesk,cold-boot-gate;
#   * 驱动：0002 补丁读 RK808 的 RTC 域 0x13（吃 VIN，扛得住 DEV_OFF、拔 DC 才清）：
#     读到 0x5a 直接放行；读不到就写 0x5a 再 DEV_OFF，盒子黑着等短按。
#   * 临时关掉：cmdline 加 rk8xx_core.cold_boot_gate=0，或删掉 DTS 那一行属性。
#   * 进系统后按键无任何作用（DTS 无 gpio-keys，内核没有输入驱动绑这根线）。
#   * 长按 10 秒以上会触发 RK808 芯片内部的硬件关机/复位定时器（软件关不掉），
#     属已知边界，建议短按。
mkdir -p /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/90-powerkey.conf << 'LOGIND'
[Login]
HandlePowerKey=ignore
HandlePowerKeyLongPress=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
HandleLidSwitch=ignore
LOGIND


# ---- 第九十二轮：禁止 USB 自动挂起（dwc2 hibernation 修复的运行时兜底） ----
# 背景见 docs/92-USB休眠与更早门禁.md。cmdline 已经加了
#   usbcore.autosuspend=-1 dwc2.power_down=0
# 这里再在系统侧钉一遍，双保险（cmdline 优先，此处只是运行期兜底/可现场调整）。
cat > /usr/local/sbin/usb-no-autosuspend << 'USBPF'
#!/bin/bash
# 禁止 USB 设备自动挂起：避免根 hub autosuspend 触发 dwc2 的 hibernation，
# 一旦进入 hibernation，0x101c0000 整块寄存器读回 0、写入被丢弃、端口再也回不来。
echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null
for d in /sys/bus/usb/devices/usb*; do
    [ -d "$d/power" ] || continue
    echo on > "$d/power/control" 2>/dev/null
done
exit 0
USBPF
chmod +x /usr/local/sbin/usb-no-autosuspend

cat > /etc/systemd/system/usb-no-autosuspend.service << 'USBSVC'
[Unit]
Description=USB 禁止自动挂起（第92轮）
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/usb-no-autosuspend
[Install]
WantedBy=multi-user.target
USBSVC
systemctl enable usb-no-autosuspend.service 2>/dev/null || true


# ---- 第三十四~三十七轮：网口迟到初始化 + 自愈网络守护 ----
# 实测时间线（ttl-27 ~ ttl-36）：
#   * emac =y 内建时，eth0 在启动早期就存在 → PID1 在 4~6s 的 manager_preset_all()
#     阶段硬卡死。改 =m 后由 udev 在 9.4s 自动加载，能正常进 login（ttl-33/34）。
#   * ttl-34: eth0 up、静态 IP + 网关 ping 通，但 RX errors 持续增长。
#   * ttl-36: 运行约 40 分钟后出现
#       [2393.387] speed 4294967295 not supported   ← phydev->speed = SPEED_UNKNOWN
#       [2393.392] eth0: Link is Down               ← PHY 真的掉了链，不是 ICMP 丢包
#       [2397.497] eth0: Link is Up - 100Mbps/Full  ← 4 秒后自己回来
#       [2436.168] 又一次 Down → Up
#     说明链路本身在 flapping（phy_stop/phy_start 时 speed 被置为 SPEED_UNKNOWN，
#     arc_emac_adjust_link 见 speed 变化就调 set_mac_speed(0xFFFFFFFF) → 打这行错，
#     本身只是噪音，但它是"链路掉过"的铁证）。
#   * ttl-36 里 `ip -br addr` 显示 eth0 = 192.168.0.104/24 metric 1024 →
#     **DHCP 其实是能用的**（先前"DHCP 完全无应答"是链路质量差时的假象）。
#     但 ISC dhclient 在链路 down 时会执行 dhclient-script 把地址撤掉，
#     于是每次 flap 都变成"彻底没 IP" → 只能靠串口救。
# 做法：
#   1) blacklist 掉模块，让 udev 不再早期自动加载（彻底避开卡死窗口）；
#   2) 一个常驻守护进程 emac-netd.sh：上模块 → 拉起链路 → 配 IP（先 DHCP，
#      连败 3 次就锁死用静态）→ 监视 carrier，掉了就自己重启链路；
#      不依赖 dhclient 常驻，所以 flap 后能自动恢复，不用再插串口。
mkdir -p /etc/modprobe.d
cat > /etc/modprobe.d/emac-late.conf << 'EMACMOD'
# 禁止 udev 按设备别名自动加载网口驱动，
# 改由 emac-net.service 在系统启动完成后再 modprobe（避开 PID1 早期卡死窗口）。
blacklist emac_rockchip
blacklist arc_emac
EMACMOD

cat > /etc/emac-net.conf << 'EMACCONF'
# emac-net.service 的运行参数。改完 systemctl restart emac-net 就生效，不用重编内核。
#
# 网口现在是标准的「DTB + 驱动」方式：
#   * DTS 里 phy0 带 realtek,rmii-slave / realtek,rmii-rx-offset，&emac 带
#     local-mac-address；内核 realtek.c 在每次 ip link up（.config_aneg）先 BMCR
#     复位、再写 RMSR=0x1F4A；RMII 时钟方向与采样相位全部由 DTB 决定。
#   * 这个守护不碰任何 PHY 寄存器，不装 python，只做三件事：
#     modprobe -> 把 eth0 拉起来 -> 配 IP/DNS，并在长断链后重启一次链路。
#     重启链路是安全的：下次 up 时驱动会自己复位 + 重写。
DHCP_TRY=1
STATIC_IP=192.168.0.88
STATIC_MASK=24
STATIC_GW=192.168.0.254
DNS1=223.5.5.5
DNS2=223.6.6.6

# 开机等 carrier 的上限（秒）。本板实测 30s 上下才 Link Up（历史镜像 38.5s），
# 给到 45s。别在这里过早 down/up：那会把还在自协商的 PHY 打断。
BOOT_WAIT=45

# 运行期链路连续断开多久才动手（秒）。小于这个数只记日志：
# 拔插网线、对端重启都会短暂掉链，一掉就 down/up 会打断 ANEG。
DOWN_RECOVER_SEC=60

# 轮询周期。前 60 秒（TICK<=30）用 2 秒粒度，把"carrier 0->1"这个时刻抓准；
# 之后 30 秒一轮，只读一次 sysfs（read 是内建命令，零 fork）。
LOOP_SEC=30
EMACCONF

cat > /usr/local/sbin/emac-netd.sh << 'EMACD'
#!/bin/sh
# 网口(RTL8201FN) 常驻守护：modprobe / 拉起链路 / 配 IP / 配 DNS / 长断链重启
#
# 第八十二轮：收敛成普通盒子的做法 —— DTB 声明 + 驱动执行。
#   本脚本不再读写任何 PHY 寄存器，也不需要 python3 / mdio-scan：
#     * RMII 主从、RX 采样相位 = DTS 的两个 realtek,rmii-* 属性；
#     * 写入时机 = realtek.c 的 .config_aneg（每次 ip link up，EMAC 时钟已输出），
#       且写之前先 BMCR 复位，所以每次 down/up 都是一次干净的重配；
#     * 掉链、warm reboot 继承坏状态，都由驱动那条路径自愈。
#   这里只负责"系统层面"的事：模块、链路、地址、DNS，以及卡死时重启一次链路。
CFG=/etc/emac-net.conf
[ -f "$CFG" ] && . "$CFG"
: "${DHCP_TRY:=1}"
: "${STATIC_IP:=192.168.0.88}"
: "${STATIC_MASK:=24}"
: "${STATIC_GW:=192.168.0.254}"
: "${DNS1:=223.5.5.5}"
: "${DNS2:=223.6.6.6}"
: "${BOOT_WAIT:=45}"
: "${DOWN_RECOVER_SEC:=60}"
: "${LOOP_SEC:=30}"

IPCMD=/usr/sbin/ip
[ -x "$IPCMD" ] || IPCMD=/bin/ip
[ -x "$IPCMD" ] || IPCMD=ip

log() { echo "emac-netd: $*" > /dev/kmsg 2>/dev/null || true; }

has_ip() { $IPCMD -4 addr show eth0 2>/dev/null | grep -q " inet "; }

wait_eth0() {
  i=0
  while [ ! -d /sys/class/net/eth0 ] && [ $i -lt 15 ]; do i=$((i+1)); sleep 1; done
  [ -d /sys/class/net/eth0 ]
}

load_mod() {
  log "modprobe emac_rockchip"
  modprobe emac_rockchip 2>/dev/null || modprobe arc_emac 2>/dev/null || true
}

link_cycle() {
  # 只做链路层面的事：down 之后 up，驱动会在下一次 ip link up 里
  # 先 BMCR 复位、再按 DTB 重写 RMSR，不需要用户态关心寄存器。
  $IPCMD link set eth0 down 2>/dev/null || true
  sleep 2
  $IPCMD link set eth0 up 2>/dev/null || true
}

wait_carrier() {
  _lim=${1:-15}
  w=0
  while [ $w -lt "$_lim" ]; do
    _c=""; read -r _c < /sys/class/net/eth0/carrier 2>/dev/null || _c=""
    [ "$_c" = "1" ] && return 0
    w=$((w+1)); sleep 1
  done
  return 1
}

fix_dns() {
  # DHCP 成功时保留路由器下发的 DNS；只有静态回落才写公共 DNS。
  # Ubuntu Base 的 /etc/resolv.conf 是指向已 mask 的 systemd-resolved 的悬空
  # 符号链接，直接重定向会 ENOENT，所以先删链接再建普通文件。
  if [ "${DHCP_OK:-0}" = "1" ] && grep -q '^nameserver' /etc/resolv.conf 2>/dev/null; then
    _cur=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)
    if [ "$_cur" != "${DNS_LOGGED:-}" ]; then
      log "keep DHCP nameserver $_cur"
      DNS_LOGGED="$_cur"
    fi
    return 0
  fi
  if ! grep -q "$DNS1" /etc/resolv.conf 2>/dev/null; then
    rm -f /etc/resolv.conf
    { echo "nameserver $DNS1"; echo "nameserver $DNS2"; } > /etc/resolv.conf 2>/dev/null || true
    log "resolv.conf -> $DNS1 $DNS2"
  fi
}

DHCP_LOG=/tmp/dhclient-run.log

dhcp_reason() { tail -3 "$DHCP_LOG" 2>/dev/null | tr '\n' ' '; }

dhcp_run() {
  # 用法：dhcp_run <最多等几秒>；返回 dhclient 退出码，124 表示被我们掐掉
  # ISC dhclient 4.4.1 没有 -t（那是 dhcpcd 的参数），加了会 "Unknown command: -t"
  # 立刻退 1、一个包都不发。只能用 -1 加 shell 计时兜底。
  rm -f "$DHCP_LOG"
  /usr/sbin/dhclient -4 -1 -q eth0 >"$DHCP_LOG" 2>&1 &
  _dp=$!
  _n=0
  while kill -0 "$_dp" 2>/dev/null && [ $_n -lt "$1" ]; do
    _n=$((_n+1)); sleep 1
  done
  if kill -0 "$_dp" 2>/dev/null; then
    kill "$_dp" 2>/dev/null; sleep 1; kill -9 "$_dp" 2>/dev/null
    wait "$_dp" 2>/dev/null
    echo "dhclient 超过 $1 秒未返回，已终止" >> "$DHCP_LOG" 2>/dev/null
    return 124
  fi
  wait "$_dp"
  return $?
}

try_dhcp() {
  wait_carrier 15 || { log "carrier 一直不是 1，跳过 dhclient"; return 1; }
  sleep 3
  mkdir -p /var/lib/dhcp 2>/dev/null || true
  log "dhclient 尝试"
  if dhcp_run 15 && has_ip; then
    DHCP_OK=1
    log "DHCP 成功: $($IPCMD -4 -br addr show eth0 2>/dev/null)"
    return 0
  fi
  log "dhclient 失败: $(dhcp_reason)"
  return 1
}

ensure_ip() {
  DHCP_FAIL=0
  if [ "${DHCP_TRY:-1}" = "1" ]; then
    try_dhcp && return 0
    sleep 5
    if try_dhcp; then DHCP_FAIL=0; return 0; fi
    DHCP_FAIL=$((DHCP_FAIL+1))
    log "dhclient 连续失败（$DHCP_FAIL/2）"
  fi
  has_ip && return 0
  log "回落静态 $STATIC_IP/$STATIC_MASK 网关 $STATIC_GW"
  $IPCMD -4 addr add "$STATIC_IP/$STATIC_MASK" dev eth0 2>/dev/null || true
  $IPCMD -4 route replace default via "$STATIC_GW" dev eth0 2>/dev/null || true
  has_ip
}

# 清掉可能残留的常驻 dhclient：它会在链路 down 时把地址撤掉（历史踩过的坑）
pkill -f "dhclient.*eth0" 2>/dev/null || true

[ -d /sys/class/net/eth0 ] || { load_mod; wait_eth0; }

# 拉起链路。DTB 里 local-mac-address 由驱动在 register_netdev 时生效，
# 这里不碰 MAC，也不碰 PHY 寄存器。
$IPCMD link set eth0 up 2>/dev/null || true

# 开机首轮：安静等 carrier（本板 30s 上下才 Link Up，给到 BOOT_WAIT）。
# 等不到才重启一次链路 —— 重启后驱动会复位 PHY 并按 DTB 重写，是安全的自愈。
if ! wait_carrier "$BOOT_WAIT"; then
  log "开机 ${BOOT_WAIT}s 仍无 carrier，重启一次链路"
  link_cycle
  wait_carrier 25 >/dev/null 2>&1 || true
fi

DHCP_FAIL=0
DHCP_OK=0
DOWN_SEC=0
RECOVER_AT=$DOWN_RECOVER_SEC
TICK=0

while :; do
  TICK=$((TICK+1))
  if [ $TICK -le 30 ]; then _iv=2; else _iv=$LOOP_SEC; fi

  if [ ! -d /sys/class/net/eth0 ]; then
    load_mod
    wait_eth0
    $IPCMD link set eth0 up 2>/dev/null || true
  fi

  C=""
  read -r C < /sys/class/net/eth0/carrier 2>/dev/null || C=""

  if [ "$C" = "1" ]; then
    DOWN_SEC=0
    RECOVER_AT=$DOWN_RECOVER_SEC
    if ! has_ip; then
      log "eth0 没有 IPv4，开始配置"
      ensure_ip
      fix_dns          # 刚配完立刻写 DNS，别等下一轮
    fi
    # 租约续期。dhclient -1 拿完就退，不常驻，所以隔一段时间主动续一次；
    # 续期失败不动已配好的地址。40 轮 x 30 秒 = 20 分钟，远小于租约一半。
    if [ "$DHCP_OK" = "1" ] && [ $((TICK % 40)) -eq 0 ]; then
      if dhcp_run 15; then
        log "DHCP 租约已续期"
      else
        log "DHCP 续期失败（地址保留）: $(dhcp_reason)"
      fi
    fi
  else
    DOWN_SEC=$((DOWN_SEC + _iv))
    # 每 30 秒记一条，别每轮刷 dmesg
    if [ $((DOWN_SEC % 30)) -lt "$_iv" ]; then
      log "carrier=${C:-?}（已断开 ${DOWN_SEC}s）"
    fi
    # 动手间隔递减（60s → 120 → 240 → 480 → 600 封顶）：
    # 网线拔着的时候频繁重启链路没有意义，只会刷 dmesg。
    if [ "$DOWN_SEC" -ge "$RECOVER_AT" ]; then
      log "链路持续断开 ${DOWN_SEC}s（阈值 ${RECOVER_AT}s），重启 eth0（驱动会重写 PHY）"
      link_cycle
      wait_carrier 25 >/dev/null 2>&1 || true
      DOWN_SEC=0
      RECOVER_AT=$((RECOVER_AT * 2))
      [ "$RECOVER_AT" -gt 600 ] && RECOVER_AT=600
    fi
  fi

  sleep "$_iv"
done
EMACD
chmod 755 /usr/local/sbin/emac-netd.sh

cat > /etc/systemd/system/emac-net.service << 'EMACUNIT'
[Unit]
Description=Rockchip EMAC (RTL8201FN) link bring-up and address configuration
Documentation=file:///etc/emac-net.conf
After=local-fs.target
Wants=local-fs.target
Before=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/emac-netd.sh
Restart=always
RestartSec=10
# 不往串口写：115200 的 ttyS2 上一条日志能阻塞几毫秒，守护一天的日志会排队。
# 要看历史用 journalctl -u emac-net -b，或 dmesg（log() 仍写 /dev/kmsg）。
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EMACUNIT

systemctl enable emac-net.service 2>/dev/null || true
if [ -L /etc/systemd/system/multi-user.target.wants/emac-net.service ]; then
  echo "✅ emac-net.service 已启用（modprobe + 配 IP + 配 DNS）"
else
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -snf /etc/systemd/system/emac-net.service /etc/systemd/system/multi-user.target.wants/emac-net.service
  echo "✅ emac-net.service 已启用（手工建符号链接兜底）"
fi

if [ "${DISTRO}" = "ubuntu" ]; then
  systemctl enable systemd-resolved 2>/dev/null || true
  mkdir -p /etc/systemd/resolved.conf.d
  cat > /etc/systemd/resolved.conf.d/99-dns.conf << 'DNS'
[Resolve]
DNS=223.5.5.5 223.6.6.6
FallbackDNS=119.29.29.29 1.1.1.1
DNS
else
  cat > /etc/resolv.conf << 'RESOLV'
nameserver 223.5.5.5
nameserver 223.6.6.6
RESOLV
fi

cat > /etc/systemd/timesyncd.conf << 'NTP'
[Time]
NTP=ntp.aliyun.com ntp.tencent.com cn.pool.ntp.org
NTP

apt-get autoremove -y --purge
apt-get clean
rm -rf /var/tmp/* /tmp/* /root/.cache 2>/dev/null || true
rm -rf /usr/share/doc /usr/share/man /usr/share/info /usr/share/lintian /usr/share/groff 2>/dev/null || true
find /usr/lib -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
find /usr/lib -name '*.pyc' -delete 2>/dev/null || true
rm -rf /usr/share/consolefonts /usr/share/keymaps 2>/dev/null || true
rm -f /etc/udev/hwdb.bin 2>/dev/null || true

if [ "${MINIMAL_MODE:-no}" = "yes" ]; then
    # 注意：net-tools / ethtool 不在 purge 列表里。
    # 它们被 CWNAS 用来读网卡信息，purge 掉会导致"网卡信息无法获取"。
    apt-get purge -y htop bash-completion rsyslog 2>/dev/null || true
    rm -rf /usr/share/bash-completion 2>/dev/null || true
fi

if [ -d /lib/modules ] && [ -n "$(ls -A /lib/modules 2>/dev/null)" ]; then
  depmod -a 2>/dev/null || true
fi

find /root -mindepth 1 -maxdepth 1 \
    ! -name '.bashrc' ! -name '.profile' ! -name '.bash_logout' \
    ! -name '.cache' ! -name '.local' -exec rm -rf {} + 2>/dev/null || true
find /tmp  -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
find /home -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

# ---- 修改点 B：串口优先，默认屏蔽网络栈（ttl-11 实证）----
# 现象（ttl-9 / ttl-11 的 debug 日志）：
#   systemd-resolved.service 起来了，但永远不 acquire "org.freedesktop.resolve1"，
#   于是 network.target 永远完不成 →
#   systemd-user-sessions.service 被压住 →
#   serial-getty@ttyS2.service 被压住 →
#   屏幕永远不出 login:（这就是十几轮"卡住"的真正原因）。
# 做法：默认整条网络栈 mask 掉，刷机即得 login:。
# 要用网络时把 SERIAL_ONLY 设成 no 再构建，或在跑起来的系统里执行撤销：
#   rm -f /etc/systemd/system/systemd-resolved.service \
#         /etc/systemd/system/NetworkManager.service \
#         /etc/systemd/system/networking.service \
#         /etc/systemd/system/wpa_supplicant.service
#   systemctl daemon-reload
SERIAL_ONLY="${SERIAL_ONLY:-yes}"
if [ "${SERIAL_ONLY}" = "yes" ]; then
  # 先走 systemctl（脚本开头已 export SYSTEMD_OFFLINE=1，chroot 内可离线生效）
  # 第七十五轮补两个：
  #   systemd-networkd            Ubuntu Base 里默认 enable，会常驻约 3MB；
  #                               没有 .network 文件时它不配接口，但会和我们的
  #                               emac-netd.sh 抢 eth0 的 up/down，属于隐患。
  #   systemd-networkd-wait-online 会拖长启动（等一个永远不来的"网络就绪"）。
  #   另外 getty@tty1 在无显示器的盒子上没有意义，白占一个 agetty（约 1MB）。
  # 第七十八轮：补 NetworkManager-wait-online。
  #   实机 systemctl --failed 上有一条 NetworkManager-wait-online.service failed：
  #   NetworkManager 本身已经被 mask 了，但它这个"等网络就绪"的单元仍是 enabled，
  #   开机等一个永远不来的就绪信号，超时后报 failed。没有功能影响，但每次开机
  #   都留一条失败记录，排查别的故障时容易被误认。一并 mask。
  systemctl mask systemd-resolved.service NetworkManager.service networking.service \
                 wpa_supplicant.service systemd-networkd.service \
                 systemd-networkd.socket systemd-networkd-wait-online.service \
                 NetworkManager-wait-online.service \
                 getty@tty1.service 2>/dev/null || true
  # 兜底：systemctl 在 chroot 里万一降级失败，就直接手工建符号链接，保证一定落盘
  for u in systemd-resolved NetworkManager networking wpa_supplicant \
           systemd-networkd systemd-networkd.socket systemd-networkd-wait-online \
           NetworkManager-wait-online \
           getty@tty1; do
    # 注意：socket 单元不能补 .service 后缀，否则会造出 systemd-networkd.socket.service
    case "$u" in
      *.socket) UNIT="$u" ;;
      *)        UNIT="${u}.service" ;;
    esac
    if [ ! -L "/etc/systemd/system/${UNIT}" ]; then
      mkdir -p /etc/systemd/system
      ln -snf /dev/null "/etc/systemd/system/${UNIT}" 2>/dev/null || true
    fi
    if [ -L "/etc/systemd/system/${UNIT}" ]; then
      echo "   masked: ${UNIT} -> $(readlink /etc/systemd/system/${UNIT})"
    else
      echo "❌ 无法 mask ${UNIT}（构建产物可能仍会卡在 network.target）"
    fi
  done
  echo "✅ SERIAL_ONLY=yes：已 mask 网络栈（systemd-resolved / NetworkManager / networking / wpa_supplicant / systemd-networkd）与 getty@tty1"
else
  echo "ℹ️  SERIAL_ONLY=no：保留网络栈（若 systemd-resolved 不 ready，串口 getty 会被压住）"
fi

echo "========== 审计 =========="
echo "DISTRO=$DISTRO CODENAME=$CODENAME"
cat /etc/apt/sources.list 2>/dev/null || cat /etc/apt/sources.list.d/ubuntu.sources 2>/dev/null
iptables --version 2>/dev/null | grep -q legacy || { echo "❌ iptables 非 legacy"; exit 1; }
[ -f /etc/firstboot-pwd.txt ] || { echo "❌ 密码文件缺失"; exit 1; }
systemctl is-enabled firstboot-password.service >/dev/null 2>&1 || { echo "❌ 服务未启用"; exit 1; }
echo "✅ 审计通过"

# ---------- 网口不再需要用户态 PHY 工具（第八十二轮） ----------
# 第八十一轮曾在镜像里放一份 mdio-scan 做兜底；这一轮收敛成「DTB + 驱动」，
# RMSR 的写入完全由 realtek.c 在 .config_aneg 里完成，用户态一个寄存器都不碰。
# 所以 /usr/local/bin/mdio-scan 不再打进 rootfs，python3 也不再是网口依赖
# （仍保留在 PKGS 里，是因为 CWNAS 这类 NAS 面板的脚本需要它）。
# 排查用的原始工具还在仓库 tools/mdio_scan.py，需要时单独拷进设备即可，
# 但不要做成开机脚本：驱动持有 MDIO 总线时直写 /dev/mem 会和驱动抢同一组寄存器。
echo "✅ 网口为 DTB + 驱动方式（rootfs 不含 mdio-scan）"
