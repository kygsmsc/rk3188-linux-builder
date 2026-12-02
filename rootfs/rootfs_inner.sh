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

# 第七十九轮：python3 保留，但已经不是网口必需的。
#   原来镜像里的 python3 只服务于 python 版的 mdio-scan 守护；那个守护已经整段删除，
#   PHY 档位改由内核 .config_init 写。这里继续留着 python3 是因为 CWNAS 这类
#   NAS 面板的依赖脚本普遍要 python3，删掉容易装不上。
#   真要彻底去掉：把上面 PKGS 第一行的 python3 删掉即可，与网口无关。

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

apt-get install -y -qq --no-install-recommends \
  util-linux usbutils dosfstools ntfs-3g exfat-fuse eject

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

echo "$HOSTNAME" > /etc/hostname
hostname "$HOSTNAME" 2>/dev/null || true
cat > /etc/hosts << HOSTS
127.0.0.1 localhost
127.0.1.1 $HOSTNAME
HOSTS
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
echo "$TIMEZONE" > /etc/timezone
dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true

# ---- 修改点 C：刷机后自动把根文件系统扩满 eMMC（第二十一轮）----
# 现象：rootfs.img 是按 rootfs_size=1G 造的，刷进去后 df -h 只有 974M，
#   eMMC 剩下的 2.5G 用不上——因为分区是 blkdevparts 的 "-@24M(rootfs)"
#   （一直延伸到盘尾），但文件系统只有 1G。
# 原值（保留备查）：
# LABEL=rootfs     /              ext4       defaults,noatime,errors=remount-ro 0     1
# 改动：给根分区加 x-systemd.growfs，systemd 挂载时会自动把 ext4 扩到分区大小
#   （systemd-growfs 用 EXT4_IOC_RESIZE_FS 在线扩，不需要 resize2fs 二进制）。
cat > /etc/fstab << 'FSTAB'
LABEL=rootfs     /              ext4       defaults,noatime,errors=remount-ro,x-systemd.growfs 0     1
proc             /proc          proc       defaults                          0     0
sysfs            /sys           sysfs      defaults                          0     0
devtmpfs         /dev           devtmpfs   mode=0755,nosuid                  0     0
# /dev/shm 默认上限是 RAM 的 50%（1GB 机器上 339M）。它不预先占用内存，
# 但一旦被 shm 大文件吃满就等于把 RAM 钉死、page cache 被挤掉。
# 这台机器只跑 CWNAS/少量服务，64M 足够；需要更大就改这里再重编。
tmpfs            /dev/shm       tmpfs      defaults,size=64M,nosuid,nodev    0     0
# /tmp 曾经挂 size=64M 的 tmpfs（最早为了构建期省内存），结果装机后任何安装器都会撞
# "No space left on device"：curl|bash 类脚本把安装包和解压内容全放 /tmp，64M 秒满。
# 1GB 内存的机器上 tmpfs 还会吃 RAM，所以干脆不挂，让 /tmp 落在 rootfs（eMMC，约 3.1GiB 可用）。
# 若以后确实想要内存盘，改成 size=256M 这样的小值，别用默认的 50% RAM。
FSTAB
mkdir -p /tmp
chmod 1777 /tmp

# ---- 磁盘配额：3.6G 的 eMMC 上别让日志和临时文件把盘吃掉 ----
# journald 默认 SystemMaxUse=10% of fs（这里约 360M），小盘上必须收紧。
mkdir -p /etc/systemd/journald.conf.d /etc/tmpfiles.d
cat > /etc/systemd/journald.conf.d/99-size.conf << 'JCONF'
[Journal]
Storage=persistent
# 第七十五轮：32M -> 16M。eMMC 只有 3.6G，日志没必要留 32M；
# 排查网口那类问题 16M（约十几万行）足够，也少占 page cache。
SystemMaxUse=16M
SystemMaxFileSize=4M
RuntimeMaxUse=8M
JCONF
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

# ---- 修改点 D：兜底一次性扩容服务（防止 x-systemd.growfs 在该 systemd 版本上没触发）----
R2F="$(command -v resize2fs 2>/dev/null || true)"
[ -n "$R2F" ] || R2F=/sbin/resize2fs
cat > /etc/systemd/system/rootfs-grow.service << UNIT
[Unit]
Description=First boot: grow root ext4 filesystem to fill the whole eMMC partition
Documentation=man:resize2fs(8)
ConditionPathExists=!/var/lib/.rootfs-grown
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${R2F} /dev/mmcblk1p1
ExecStartPost=/bin/sh -c 'mkdir -p /var/lib && touch /var/lib/.rootfs-grown'

[Install]
WantedBy=multi-user.target
UNIT
systemctl enable rootfs-grow.service 2>/dev/null || true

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
# Runtime parameters for emac-net.service.
# Apply changes with: systemctl restart emac-net   (no kernel rebuild needed)
#
# Round 79: all PHY hardware setup moved into the kernel, so this file only
# deals with addressing.
#   PHY timing (RMSR = Page7 Reg0x10 = 0x1F4A, RMII slave + rx_offset 4)
#     -> kernel drivers/net/phy/realtek.c, rtl8201f_rmii_config_init(),
#        driven by the DTS properties realtek,rmii-slave / realtek,rmii-rx-offset
#   MAC address -> DTS local-mac-address
# Nothing here touches PHY registers, and no python or mdio-scan is involved.
DHCP_TRY=1
STATIC_IP=192.168.0.88
STATIC_MASK=24
STATIC_GW=192.168.0.254
DNS1=223.5.5.5
DNS2=223.6.6.6
# Poll period. Only carrier is checked; no ping probe, no link down/up.
# A down/up reopens EMAC and resets the PHY, which can push RMSR back to the
# power-on default 0x0FFA - the state that loses 50% of 62B frames and 85% of
# 1518B frames on this board.
LOOP_SEC=30
EMACCONF

cat > /usr/local/sbin/emac-netd.sh << 'EMACD'
#!/bin/sh
# 网口(RTL8201FN) 常驻守护：modprobe / 拉起链路 / 配 IP / 配 DNS
#
# 第七十九轮：职责收缩到"把网络起起来"，不再"调硬件"。
#   PHY 档位与 MAC 都由内核在 probe / .config_init 阶段按 DTS 写好，
#   这里一行都不碰 PHY 寄存器、不改 MAC、不做 ping 探测、不 down 链路，
#   因此不再依赖 python3 与 mdio-scan。
CFG=/etc/emac-net.conf
[ -f "$CFG" ] && . "$CFG"
: "${DHCP_TRY:=1}"
: "${STATIC_IP:=192.168.0.88}"
: "${STATIC_MASK:=24}"
: "${STATIC_GW:=192.168.0.254}"
: "${DNS1:=223.5.5.5}"
: "${DNS2:=223.6.6.6}"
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

dhcp_run() {
  # 用法：dhcp_run <最多等几秒>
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

dhcp_reason() {
  if [ -s "$DHCP_LOG" ]; then
    tail -2 "$DHCP_LOG" | tr '\n' ' '
  else
    echo "无输出(可能是 exec 失败)"
  fi
}

wait_carrier() {
  w=0
  _lim=${1:-15}
  while [ $w -lt $_lim ]; do
    _c=""; read -r _c < /sys/class/net/eth0/carrier 2>/dev/null || _c=""
    [ "$_c" = "1" ] && return 0
    w=$((w+1)); sleep 1
  done
  return 1
}

try_dhcp() {
  wait_carrier || { log "carrier still 0, skip dhclient"; return 1; }
  sleep 3
  mkdir -p /var/lib/dhcp 2>/dev/null || true
  log "dhclient start"
  if dhcp_run 15 && has_ip; then
    DHCP_OK=1
    log "DHCP ok: $($IPCMD -4 -br addr show eth0 2>/dev/null)"
    return 0
  fi
  log "dhclient failed: $(dhcp_reason)"
  return 1
}

ensure_ip() {
  has_ip && return 0
  if [ "$DHCP_TRY" = "1" ] && [ $DHCP_FAIL -lt 2 ] && [ -x /usr/sbin/dhclient ]; then
    # 一轮里给两次机会，中间隔 5 秒；两次都败才回落静态，避免开机被拖太久
    if try_dhcp; then DHCP_FAIL=0; return 0; fi
    DHCP_FAIL=$((DHCP_FAIL+1))
    sleep 5
    if try_dhcp; then DHCP_FAIL=0; return 0; fi
    DHCP_FAIL=$((DHCP_FAIL+1))
    log "dhclient failed $DHCP_FAIL/2"
  fi
  has_ip && return 0
  log "fallback static $STATIC_IP/$STATIC_MASK gw $STATIC_GW"
  $IPCMD -4 addr add "$STATIC_IP/$STATIC_MASK" dev eth0 2>/dev/null || true
  $IPCMD -4 route replace default via "$STATIC_GW" dev eth0 2>/dev/null || true
  has_ip
}

# 清掉可能残留的常驻 dhclient：它会在链路 down 时把地址撤掉（历史踩过的坑）
pkill -f "dhclient.*eth0" 2>/dev/null || true

[ -d /sys/class/net/eth0 ] || { load_mod; wait_eth0; }

# 只 up，不 down（开机这第一次）。DTS 已经给了正确的 MAC，内核已经给了正确的 PHY 档位。
$IPCMD link set eth0 up 2>/dev/null || true

# 第七十九轮补：先把 carrier 等到 1 再进主循环。
#   实机时间线（ttl-74）：8.0s modprobe、8.2s 内核写 RMSR、8.4s carrier=0，
#   而我们第一轮就在 8.4s 查了 carrier，查完直接 sleep 30 —— 等醒来已经 38.5s，
#   DHCP 到 42.6s 才拿到地址。用户开机就看 ip a，自然以为 DHCP 失败。
#   这里用 1 秒粒度最多等 20 秒，正常情况下 10 秒内就能开始 DHCP。
wait_carrier 20 >/dev/null 2>&1 || true

# ============================================================================
# 第八十轮（回归修复）：RMSR 必须在「接口已 up、EMAC 已使能」之后写才有效。
#
# 实机对照结论：
#   旧镜像 = 内核不碰 RMSR，守护在 ip link up 之后用 mdio-scan 写 0x1F4A
#            -> 每次开机都通，稳定
#   新镜像 = 内核只在 phy_init_hw()（probe，8.5s）写一次
#            -> RJ45 灯全灭、BMSR 无链路、ANEG 永不完成、强制 100F/10M 都没用、
#               断电冷启动也修不回来；把旧镜像刷回去立刻正常
#
# 源码层面的原因（v6.12）：
#   arc_emac_probe() -> of_phy_connect() -> phy_init_hw() -> .config_init
#     这一步在 register_netdev 之前，EMAC 还没 open，
#     R_CTRL 的 EN_MASK 还没置位（arc_emac_open() 才写）。
#   arc_emac_open() 里是先 arc_reg_or(R_CTRL, EN_MASK) 使能 EMAC，然后才 phy_start()。
#   在 EMAC 还没使能时把 PHY 的 REF_CLK 方向翻成 slave（bit12=1），
#   PHY 的 RMII 侧锁不上，之后的 ANEG 全部失败，而且不会自己恢复。
#
# 修法（不引入 python、不用 mdio-scan）：
#   1) 内核 .config_aneg 在 phy_start() 内部写一次 —— 那一刻 EN_MASK 已经置位
#      （见 kernel/patches/apply_realtek_rmii.py）
#   2) 这里再做最多 3 轮 down/up：每轮都走 arc_emac_open -> 先使能 EMAC ->
#      phy_start -> .config_aneg -> 重写 RMSR + 重启自协商，
#      等于「晚一点再写一次」，复现旧守护最多重试 3 次的节奏。
#   down/up 现在是安全的：RMSR 每次都会被内核重写，而且 phy_start() 内部有
#   __phy_resume()，不会把 PHY 留在 power-down。
# ============================================================================
if [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" != "1" ]; then
  for RMII_TRY in 1 2 3; do
    log "no link after up, re-assert PHY clocking (round $RMII_TRY/3)"
    $IPCMD link set eth0 down 2>/dev/null || true
    sleep 1
    $IPCMD link set eth0 up 2>/dev/null || true
    wait_carrier 12 >/dev/null 2>&1 && break
  done
fi

DHCP_FAIL=0
DHCP_OK=0
DOWN_CNT=0
TICK=0

while :; do
  TICK=$((TICK+1))

  if [ ! -d /sys/class/net/eth0 ]; then
    load_mod
    wait_eth0
    $IPCMD link set eth0 up 2>/dev/null || true
  fi

  C=""
  read -r C < /sys/class/net/eth0/carrier 2>/dev/null || C=""

  if [ "$C" = "1" ]; then
    if [ $DOWN_CNT -gt 0 ]; then
      log "link up"
      DOWN_CNT=0
    fi
    if ! has_ip; then
      log "no IPv4 on eth0, configuring"
      ensure_ip
      fix_dns
    fi
    # 租约续期。dhclient -1 拿完就退，不常驻，所以隔一段时间主动续一次；
    # 续期失败不动已配好的地址。40 轮 x 30 秒 = 20 分钟，远小于租约一半。
    if [ "$DHCP_OK" = "1" ] && [ $((TICK % 40)) -eq 0 ]; then
      if dhcp_run 15; then
        log "DHCP lease renewed"
      else
        log "DHCP renew failed, address kept: $(dhcp_reason)"
      fi
    fi
  else
    DOWN_CNT=$((DOWN_CNT+1))
    if [ $((DOWN_CNT % 3)) -eq 1 ]; then
      log "carrier=${C:-?} (down x$DOWN_CNT)"
    fi
    # 运行期链路断了（拔线 / 对端关电 / 网线接触不良）。只补一次 up，不 down：
    # 这一条只针对"开机之后才断"的情况，开机首轮的重试已经在上面单独做过了。
    $IPCMD link set eth0 up 2>/dev/null || true
  fi

  # 开机前 20 轮用 2 秒间隔，把"carrier 从 0 变 1"这个时刻抓准。
  # 否则这个瞬间会掉进 30 秒的空档里，续一次地址就要多等半分钟。
  if [ $TICK -le 20 ]; then
    sleep 2
  else
    sleep "$LOOP_SEC"
  fi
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

# ---------- mdio-scan 已从镜像移除（第七十九轮） ----------
# 网口的 PHY 档位现在由内核在 .config_init 里写（参数来自 DTS），运行时不需要
# 任何工具去 bit-bang MDIO，所以 /usr/local/bin/mdio-scan 不再打进 rootfs。
# 排查工具本身仍保留在仓库 tools/mdio_scan.py，换板子/量 MDIO 引脚时单独拷进去用，
# 不要再用它做运行时调参：驱动持有 MDIO 总线时直写 /dev/mem 会和驱动抢总线。
