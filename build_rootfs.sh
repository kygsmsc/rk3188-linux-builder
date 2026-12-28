#!/bin/bash
# =============================================================================
# build_rootfs.sh — rootfs.img 一条龙（单文件，三部分）
#
#   一、公用层      环境变量、下载与校验、建 ext4 镜像、挂载、发货前审计
#   二、chroot 内   全部系统配置：apt 源与基础包、发行版精简、串口/网络/看门狗、
#                   性能与内存十二项调优、模块补装、SSH
#   三、外层主流程  拉基础包 → 建镜像 → 挂载 → 进 chroot 配系统 → 装内核模块 →
#                   写构建戳 → 容量检查 → 审计 → 卸载 → fsck
#
# 为什么合成一个文件：内层配置原本是 rootfs/rootfs_inner.sh，靠 cp 进 chroot 再执行；
# 合并后同一个脚本带 --inner 参数进 chroot 执行自己，参数与配置只有一份，
# 不会出现"外层改了、内层没跟上"的错位。
#
# 用法（CI 里由 build.yml 调用；本地只要 loop 挂载可用也能跑）：
#   DISTRO=ubuntu CODENAME=jammy UBUNTU_VERSION=22.04.5 \
#   ROOTFS_IMG=out/rootfs.img ROOTFS_SIZE=1G ROOT_PASSWORD=root123 \
#   KERNEL_DIR=linux-6.12.117 ARCH=arm INSTALL_MESA=yes CPU_MAX_MHZ=1416 bash build_rootfs.sh
#   DISTRO=debian DEBIAN_SUITE=bookworm DEBIAN_SNAPSHOT=latest …同上（留空 = 自动取最新日期）
#
# 本地自检（不需要 root、不碰宿主机，只写文件并回显命令）：
#   TARGET_DIR=/tmp/rt DRY_RUN=1 bash build_rootfs.sh --inner
# =============================================================================
set -euo pipefail

# 一律以脚本所在目录为相对基准：CACHE_DIR / out / KERNEL_DIR 都是相对它的。
# --inner 时 $0 是 chroot 里的 /tmp/build_rootfs.sh，cd 到 /tmp 也无副作用（内层全用绝对路径）。
cd "$(dirname "$0")"

# =============================================================================
# 一、公用层：环境变量、下载校验、镜像挂载、发货前审计
#
# 两种发行版共用同一套流程，只在"拿基础 rootfs"这一步分叉：
#   ubuntu  cdimage.ubuntu.com 的 ubuntu-base tar.gz（官方 SHA256SUMS 校验）
#   debian  images.linuxcontainers.org 的 LXC rootfs.tar.xz（同目录 SHA256SUMS 校验）
# Debian 走 LXC 是因为官方不提供现成的 armhf 最小 rootfs tar，debootstrap 在
# 境外 runner 上又慢又不稳；LXC 的快照目录名本身就是版本号，钉死就不漂。
# =============================================================================

ROOTFS_IMG="${ROOTFS_IMG:-out/rootfs.img}"
ROOTFS_SIZE="${ROOTFS_SIZE:-1G}"
ROOTFS_LABEL="${ROOTFS_LABEL:-rootfs}"
ROOTFS_DIR="${ROOTFS_DIR:-build_rootfs}"

DISTRO="${DISTRO:-ubuntu}"                    # ubuntu | debian
DISTRO_VER="${DISTRO_VER:-}"                  # 显示用：22.04.5 / bookworm

UBUNTU_VERSION="${UBUNTU_VERSION:-22.04.5}"
UBUNTU_ARCH="${UBUNTU_ARCH:-armhf}"

DEBIAN_SUITE="${DEBIAN_SUITE:-bookworm}"
DEBIAN_ARCH="${DEBIAN_ARCH:-armhf}"
DEBIAN_SNAPSHOT="${DEBIAN_SNAPSHOT:-}"        # 空/latest = 现取最新；否则 YYYYMMDD_HH:MM
DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://mirrors.aliyun.com/debian}"
LXC_BASE="${LXC_BASE:-https://images.linuxcontainers.org/images}"

MIRROR="${MIRROR:-http://repo.huaweicloud.com/ubuntu-ports}"
# 国内源在境外 runner 上偶发超时，失败自动退回官方源
MIRROR_FALLBACK="${MIRROR_FALLBACK:-http://ports.ubuntu.com/ubuntu-ports}"

TARGET_HOSTNAME="${TARGET_HOSTNAME:-rk3188}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
ROOT_PASSWORD="${ROOT_PASSWORD:-root123}"

CPU_MAX_MHZ="${CPU_MAX_MHZ:-}"
INSTALL_MESA="${INSTALL_MESA:-no}"
INSTALL_SSH="${INSTALL_SSH:-yes}"
# 4.3.18 起默认 1：源索引随镜像走，刷完机可直接 apt install（代价约 25~40MB）
KEEP_APT_LISTS="${KEEP_APT_LISTS:-1}"
DRY_RUN="${DRY_RUN:-0}"

# 外层也要有默认值：main() 里判断过 $WITH_WIFI，set -u 下变量不存在会直接炸。
# CI 每次都显式传，本地跑不带这个变量时就会踩到。
WITH_WIFI="${WITH_WIFI:-no}"

CACHE_DIR="${CACHE_DIR:-$(pwd)/cache}"
SUDO="${SUDO:-sudo}"

# 代号：Ubuntu 由版本号推，Debian 直接用 suite（bookworm/trixie）
if [ -z "${CODENAME:-}" ]; then
  case "$DISTRO" in
    debian) CODENAME="${DEBIAN_SUITE}" ;;
    *)
      case "$UBUNTU_VERSION" in
        20.04*) CODENAME="focal" ;;
        22.04*) CODENAME="jammy" ;;
        24.04*) CODENAME="noble" ;;
        *)      CODENAME="jammy" ;;
      esac
      ;;
  esac
fi
export CODENAME
UBUNTU_CODENAME="$CODENAME"   # 旧名，--inner 里还有引用
export UBUNTU_CODENAME

BASE_URL="${BASE_URL:-https://cdimage.ubuntu.com/ubuntu-base/releases/${CODENAME}/release}"
BASE_TARBALL="${BASE_TARBALL:-}"   # 由 fetch_base 解析出真实文件名

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
# 进 chroot 的"身份"变量全部显式导出，别让 --inner 拿到默认值
export DISTRO DEBIAN_SUITE DEBIAN_MIRROR MIRROR MIRROR_FALLBACK
export ROOT_PASSWORD TARGET_HOSTNAME TIMEZONE INSTALL_MESA INSTALL_SSH CPU_MAX_MHZ
export KEEP_APT_LISTS NET_STACK WITH_WIFI

log()  { echo "==> $*"; }
die()  { echo "❌ $*" >&2; exit 1; }
# 4.3.19 修：fetch_wifi_firmware 里两处调用了 warn，但这个函数从来没定义过。
# 命中那段就是 "warn: command not found"，在 set -e 下等于构建直接失败，
# 而它本意只是"少个固件，继续走"。补齐定义。
warn() { echo "⚠️  $*" >&2; }
# 4.3.19：网络由谁管 —— 值域校验放在这里，是因为上面 die()/warn() 才刚定义好，
# 早于它调用会出现 "die: command not found"（仍然失败，但报错看不出原因）。
# 默认 networkd = 4.3.18 原样（省内存）；networkmanager = 按 Armbian 带界面镜像的做法，
# NM 同时管有线与无线，上层只调 NM 的应用（如 CWNAS 的 WiFi 页面）才改得动配置。
NET_STACK="${NET_STACK:-networkd}"
case "$NET_STACK" in
  networkd|networkmanager) ;;
  *) die "NET_STACK 只能是 networkd 或 networkmanager（收到 '${NET_STACK}'）" ;;
esac

# ---------------------------------------------------------------- 下载与校验
# Ubuntu：按 SHA256SUMS 里真实存在的文件名选包，不靠"版本号猜文件名"
# 注意：这里不能用 ( cd ... ) 子 shell。BASE_TARBALL 必须赋值给调用者（mount_fs_img 用它
# 决定 .tar.gz / .tar.xz 怎么解包），而子 shell 里的赋值一出版本就丢了 ——
# CI 曾因此报「❌ 不认识的包类型：」，即 BASE_TARBALL 是空串。
fetch_ubuntu_base() {
  local sums="$CACHE_DIR/SHA256SUMS.ubuntu"
  local oldpwd="$PWD"
  local pat files expected url actual
  mkdir -p "$CACHE_DIR"
  cd "$CACHE_DIR" || die "进不去 $CACHE_DIR"

  # 清单文件小但偶发抖动，重试几次；连不上就直接失败（后面没法校哈希）
  wget -q --tries=3 --waitretry=5 --timeout=60 -O "$sums" "${BASE_URL}/SHA256SUMS" \
    || die "取不到 ${BASE_URL}/SHA256SUMS（网络问题，稍后重跑；已下好的包在缓存里不会重下）"

  if echo "$UBUNTU_VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    # 精确点版本：必须存在，不存在就明确报错（不静默退化成别的版本）
    pat="^ubuntu-base-${UBUNTU_VERSION}-base-${UBUNTU_ARCH}\.tar\.gz$"
    files=$(awk '{n=$2; sub(/^\*/,"",n); print n}' "$sums" | grep -E "$pat" || true)
    [ -n "$files" ] || die "源里没有 ubuntu-base-${UBUNTU_VERSION}-base-${UBUNTU_ARCH}.tar.gz（试试只写 22.04）"
    BASE_TARBALL="$files"
  else
    # 只给系列号：取该系列最大点版本（22.04 → 22.04.5）
    pat="^ubuntu-base-${UBUNTU_VERSION}\.[0-9]+-base-${UBUNTU_ARCH}\.tar\.gz$"
    BASE_TARBALL=$(awk '{n=$2; sub(/^\*/,"",n); print n}' "$sums" | grep -E "$pat" | sort -V | tail -1 || true)
    [ -n "$BASE_TARBALL" ] || die "源里找不到 ${UBUNTU_VERSION}.x 的 armhf base 包"
    log "按系列取到最新点版本：$BASE_TARBALL"
  fi

  expected=$(awk -v f="$BASE_TARBALL" '{n=$2; sub(/^\*/,"",n); if (n==f) print $1}' "$sums")
  [ -n "$expected" ] || die "SHA256SUMS 里没有 $BASE_TARBALL 的哈希"

  url="${BASE_URL}/${BASE_TARBALL}"
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry] 将下载 $url"
    log "[dry] 期望 sha256 $expected"
    cd "$oldpwd" || true
    return 0
  fi

  log "下载 ${BASE_TARBALL}"
  # 缓存里先验完整性：截断的包解到一半才报错，最费时间
  if [ -f "$BASE_TARBALL" ] && ! tar -tzf "$BASE_TARBALL" >/dev/null 2>&1; then
    rm -f "$BASE_TARBALL"
  fi
  # 必须显式 -O 指定落地文件名：wget 默认按 URL 末段命名，Ubuntu 恰好同名才没出事，
  # Debian 的 URL 末段是 rootfs.tar.xz，不用 -O 就会存成另一个名字、后面 sha256sum 找不到。
  if [ ! -s "$BASE_TARBALL" ]; then
    wget -q --tries=3 --timeout=120 -O "$BASE_TARBALL" "$url" \
      || die "下载失败：$url（重跑会复用缓存，已下好的不会重下）"
  fi
  actual=$(sha256sum "$BASE_TARBALL" | cut -d' ' -f1)
  [ "$actual" = "$expected" ] || die "sha256 不符：期望 $expected 实际 $actual"
  log "sha256 校验通过"

  cd "$oldpwd" || die "回不到 $oldpwd"
  [ -s "$CACHE_DIR/$BASE_TARBALL" ] || die "base tar 缺失：$CACHE_DIR/$BASE_TARBALL"
}

# Debian：LXC 预构建 rootfs，快照目录钉死；同目录 SHA256SUMS 校验
# 这里不再用 ( cd ... ) 子 shell：子 shell 里的 die/exit 要额外 || exit 1 才冒泡，
# 而且文件名、缓存判断都得靠 PWD，出过事。统一用 $CACHE_DIR 绝对路径，一条道走到底。
fetch_debian_rootfs() {
  local base="${LXC_BASE}/debian/${DEBIAN_SUITE}/${DEBIAN_ARCH}/default"
  local snap="$DEBIAN_SNAPSHOT"

  if [ -z "$snap" ] || [ "$snap" = "latest" ]; then
    log "解析 LXC 最新快照：$base/"
    # 目录名在页面上是 %3A 形式，取出来还原成冒号。
    # 主站偶尔连不上（限流 / 代理），同一个路径在 CDN 节点上结构完全一致，兜底再抓一次。
    snap=$(wget -q -O - "$base/" 2>/dev/null \
             | grep -oE '[0-9]{8}_[0-9]{2}%3A[0-9]{2}' | sort -uV | tail -1 | sed 's/%3A/:/' || true)
    if [ -z "$snap" ]; then
      log "主站目录列表取不到，换 CDN 节点"
      base="https://sgp1mirror01.do.images.linuxcontainers.org/images/debian/${DEBIAN_SUITE}/${DEBIAN_ARCH}/default"
      snap=$(wget -q -O - "$base/" 2>/dev/null \
               | grep -oE '[0-9]{8}_[0-9]{2}%3A[0-9]{2}' | sort -uV | tail -1 | sed 's/%3A/:/' || true)
    fi
    [ -n "$snap" ] || die "取不到 ${base}/ 的快照列表（网络或路径不对）"
    log "→ 最新快照 $snap（要可复现就在 debian_snapshot 里填死这个值）"
  fi

  local enc="${snap//:/%3A}"
  local dir_url="${base}/${enc}"
  local url="${dir_url}/rootfs.tar.xz"
  local tag="debian-${DEBIAN_SUITE}-${DEBIAN_ARCH}-$(echo "$snap" | tr ':' '_')"
  BASE_TARBALL="${tag}.rootfs.tar.xz"          # 必须赋值给调用者，mount_fs_img 靠它选解包方式
  local tar="$CACHE_DIR/$BASE_TARBALL"
  local sums="$CACHE_DIR/SHA256SUMS.${tag}"

  if [ "$DRY_RUN" = "1" ]; then
    log "[dry] 将下载 $url"
    log "[dry] 落地为 $tar"
    log "[dry] 快照 $snap"
    return 0
  fi

  mkdir -p "$CACHE_DIR"
  # images.linuxcontainers.org 偶尔抖；取不到清单就换 CDN 节点，URL 结构完全相同
  if ! wget -q -O "$sums" "${dir_url}/SHA256SUMS"; then
    local fb="https://sgp1mirror01.do.images.linuxcontainers.org/images/debian/${DEBIAN_SUITE}/${DEBIAN_ARCH}/default/${enc}"
    log "主站拿不到 SHA256SUMS，换 CDN 节点"
    if wget -q -O "$sums" "${fb}/SHA256SUMS"; then
      dir_url="$fb"; url="${dir_url}/rootfs.tar.xz"
    else
      die "取不到 SHA256SUMS：${dir_url} 与 CDN 节点都失败（快照名对吗？）"
    fi
  fi
  local expected actual
  expected=$(awk '{n=$2; sub(/^\*/,"",n); if (n=="rootfs.tar.xz") print $1}' "$sums")
  [ -n "$expected" ] || die "SHA256SUMS 里没有 rootfs.tar.xz 的哈希"

  # 缓存先自检：xz -t 过不了就是上次下坏了，删掉重下
  if [ -f "$tar" ] && ! xz -t "$tar" >/dev/null 2>&1; then
    log "缓存里的 $BASE_TARBALL 解不开，删掉重下"
    rm -f "$tar"
  fi
  if [ ! -s "$tar" ]; then
    log "下载 Debian $DEBIAN_SUITE $DEBIAN_ARCH rootfs（快照 $snap）"
    # 显式 -O：URL 末段是 rootfs.tar.xz，不指定就会落成这个名字，和 $BASE_TARBALL 对不上
    if ! wget -q --tries=3 --timeout=300 -O "$tar" "$url"; then
      echo "❌ 下载失败：$url" >&2
      echo "   该 suite 现有快照（挑一个填进 debian_snapshot）：" >&2
      wget -q -O - "$base/" 2>/dev/null \
        | grep -oE '[0-9]{8}_[0-9]{2}%3A[0-9]{2}' | sort -V | tail -5 | sed 's/%3A/:/;s/^/     /' >&2
      rm -f "$tar"
      exit 1
    fi
  fi
  actual=$(sha256sum "$tar" | cut -d' ' -f1)
  [ "$actual" = "$expected" ] || { rm -f "$tar"; die "sha256 不符：期望 $expected 实际 ${actual:-空}（已删除坏缓存，重跑会重下）"; }
  xz -t "$tar" >/dev/null 2>&1 || { rm -f "$tar"; die "$BASE_TARBALL 解压自检失败（下载被截断，已删除）"; }
  log "sha256 + xz 自检通过（$BASE_TARBALL）"
}

fetch_base() {
  log "发行版：$DISTRO ${DISTRO_VER}（codename=$CODENAME）"
  case "$DISTRO" in
    ubuntu) fetch_ubuntu_base ;;
    debian) fetch_debian_rootfs ;;
    *) die "DISTRO=$DISTRO 不认识（ubuntu / debian）" ;;
  esac
}

# ---------------------------------------------------------------- 仿真
# x86_64 runner 上 chroot 进 armhf 根文件系统，必须靠 qemu-arm-static 做指令翻译；
# runner 默认不带，缺了整个 chroot 一步都跑不动（报 Exec format error）。
setup_qemu() {
  if [ ! -x /usr/bin/qemu-arm-static ]; then
    log "安装 qemu-user-static"
    $SUDO apt-get update -qq >/dev/null 2>&1 || true
    $SUDO apt-get install -y -qq qemu-user-static >/dev/null 2>&1 || \
      die "qemu-user-static 装不上，armhf chroot 无法执行"
  fi
  $SUDO cp /usr/bin/qemu-arm-static "$MNT/usr/bin/" || die "拷贝 qemu-arm-static 失败"
  command -v update-binfmts >/dev/null 2>&1 && $SUDO update-binfmts --enable qemu-arm 2>/dev/null || true
  log "qemu-arm-static 就位"
}

# ---------------------------------------------------------------- 无线固件（宿主机侧）
# 为什么放在宿主机、而不是 chroot 里：linux-firmware 的 deb 在 Ubuntu 22.04 上约 430MB，
# 塞进 1G 的 rootfs 里下载，十有八九中途 ENOSPC —— 而 apt 只回一行错，看着像"源里没这个包"。
# 宿主机（runner）磁盘 14GB+，在这里取、筛、再拷进 $MNT/lib/firmware，rootfs 只花约 30MB。
fetch_wifi_firmware() {
  # 4.3.18 修：原来用 `apt-get download linux-firmware`，那个 deb 有 250MB+，
  # 在 CI 上要下好几分钟，日志一行不动，看起来就像卡死（实际确实在下载）。
  # 我们真正需要的只有十来个小文件（总共 < 1MB），直接按路径取单个文件即可。
  #
  # 两个来源（互为备份）：
  #   主：https://git.kernel.org/.../linux-firmware.git/plain/<路径>
  #   备：https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main/<路径>
  # regulatory.db 不在 linux-firmware 里 —— 它是 wireless-regdb 的东西。
  # 少了它 cfg80211 只会用 00 世界域：2.4G 还能连，5G 大多数信道直接判非法。
  local fw="$MNT/lib/firmware"
  local m1="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain"
  local m2="https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main"
  local rg="https://git.kernel.org/pub/scm/linux/kernel/git/sforshee/wireless-regdb.git/plain"
  # 只取本板相关：rtl8192cu(8188CUS/8192CU)、rtl8xxxu、rtw88(8821CU)、mt7601u、mt76x2(7612U)
  # 格式：上游路径:落盘路径 —— 固件在仓库里挪过位置（mt7601u/mt7662 现在在 mediatek/ 下），
  # 但驱动 request_firmware 要的是老名字（根目录 "mt7601u.bin"），所以必须改名落盘。
  local pairs="rtlwifi/rtl8192cufw.bin:rtlwifi/rtl8192cufw.bin
rtlwifi/rtl8192cufw_A.bin:rtlwifi/rtl8192cufw_A.bin
rtlwifi/rtl8192cufw_B.bin:rtlwifi/rtl8192cufw_B.bin
rtlwifi/rtl8188efw.bin:rtlwifi/rtl8188efw.bin
rtlwifi/rtl8188eufw.bin:rtlwifi/rtl8188eufw.bin
rtw88/rtw8821c_fw.bin:rtw88/rtw8821c_fw.bin
rtw88/rtw8822b_fw.bin:rtw88/rtw8822b_fw.bin
mediatek/mt7601u.bin:mt7601u.bin
mediatek/mt7662.bin:mt7662.bin
mediatek/mt7662_rom_patch.bin:mt7662_rom_patch.bin"
  local ok=0 bad=0 src dst url tmp
  $SUDO mkdir -p "$fw"
  log "取无线固件（只取需要的十来个文件，不走 250MB 的 deb）"
  for pr in $pairs; do
    src=${pr%%:*}; dst=${pr##*:}
    $SUDO mkdir -p "$fw/$(dirname "$dst")"
    tmp=$(mktemp)
    for url in "$m1/$src" "$m2/$src"; do
      if curl -fsSL --connect-timeout 8 --max-time 40 -o "$tmp" "$url" && [ -s "$tmp" ]; then
        $SUDO cp "$tmp" "$fw/$dst"; ok=$((ok+1))
        echo "  → $dst（$(du -h "$tmp" | cut -f1)）"
        break
      fi
    done
    [ -s "$fw/$dst" ] || { bad=$((bad+1)); echo "  ⚠️ $dst 没取到（两个源都失败，跳过）"; }
    rm -f "$tmp"
  done
  # 监管域数据库（决定 5G 哪些信道能用）
  for f in regulatory.db regulatory.db.p7s; do
    tmp=$(mktemp)
    if curl -fsSL --connect-timeout 8 --max-time 40 -o "$tmp" "$rg/$f" && [ -s "$tmp" ]; then
      $SUDO cp "$tmp" "$fw/$f"; ok=$((ok+1)); echo "  → $f（$(du -h "$tmp" | cut -f1)）"
    else
      echo "  ⚠️ $f 没取到"
    fi
    rm -f "$tmp"
  done

  if [ ! -f "$fw/rtlwifi/rtl8192cufw.bin" ]; then
    warn "  rtl8192cufw.bin 没取到：RTL8188CUS 能识别但连不上（缺固件）"
  fi
  if [ ! -f "$fw/regulatory.db" ]; then
    warn "  缺 regulatory.db（cfg80211 只能用 00 世界域，5G 多数信道不可用）"
  fi
  log "  固件就位：${ok} 个文件，失败 ${bad} 个，共 $(du -sh "$fw" 2>/dev/null | cut -f1)"
}

# ---------------------------------------------------------------- 镜像
mk_fs_img() {
  log "创建 ${ROOTFS_SIZE} 的 ext4 镜像（label=${ROOTFS_LABEL}）"
  mkdir -p "$(dirname "$ROOTFS_IMG")"
  truncate -s "$ROOTFS_SIZE" "$ROOTFS_IMG"
  mkfs.ext4 -F -q -L "$ROOTFS_LABEL" "$ROOTFS_IMG"
}

mount_fs_img() {
  MNT="${MNT:-/mnt/rkrootfs}"

  # 先验包、再挂载：不然挂上了才发现包名不对，会留一个挂着 loop 的目录
  [ -n "${BASE_TARBALL:-}" ] || die "BASE_TARBALL 为空（fetch_base 没把文件名交出来，检查它的 cd 是否写在子 shell 里）"
  [ -s "$CACHE_DIR/$BASE_TARBALL" ] || die "找不到 rootfs 包：$CACHE_DIR/$BASE_TARBALL"
  # 两种包按后缀解：ubuntu 是 .tar.gz，debian(LXC) 是 .tar.xz
  case "$BASE_TARBALL" in
    *.tar.gz) local tarflag=z comp=gzip ;;
    *.tar.xz) local tarflag=J comp=xz ;;
    *)        die "不认识的包类型：<$BASE_TARBALL>" ;;
  esac
  # 完整性再挡一道：sha256 保证内容对，这里保证流本身可解（截断的包解到一半才炸最亏）
  $comp -t "$CACHE_DIR/$BASE_TARBALL" >/dev/null 2>&1 || die "压缩包损坏，解不开：$BASE_TARBALL"

  $SUDO mkdir -p "$MNT"
  $SUDO mount -o loop "$ROOTFS_IMG" "$MNT" || die "loop 挂载失败"
  $SUDO tar --numeric-owner -x"${tarflag}"f "$CACHE_DIR/$BASE_TARBALL" -C "$MNT" || die "解包失败：$BASE_TARBALL"
  $SUDO chown root:root "$MNT"

  # 之前踩过：resolv.conf 是符号链接时 cp 会写到宿主机去
  $SUDO rm -f "$MNT/etc/resolv.conf"
  $SUDO cp /etc/resolv.conf "$MNT/etc/resolv.conf"

  setup_qemu
  $SUDO mount -t proc  proc  "$MNT/proc"
  $SUDO mount -t sysfs sysfs "$MNT/sys"
  $SUDO mount -o bind /dev  "$MNT/dev"
  $SUDO mount -o bind /dev/pts "$MNT/dev/pts"
  $SUDO mkdir -p "$MNT/tmp"
  $SUDO chmod 1777 "$MNT/tmp"
}

umount_fs_img() {
  local m
  for m in dev/pts dev sys proc; do
    $SUDO umount -lf "$MNT/$m" 2>/dev/null || true
  done
  $SUDO umount -lf "$MNT" 2>/dev/null || true
}

# ---------------------------------------------------------------- 发货前审计
audit_rootfs() {
  log "rootfs 发货前审计"
  local FAIL=0
  local suspect=(qemu-arm-static build_rootfs.sh)
  for s in "${suspect[@]}"; do
    [ -e "$MNT/$s" ] && { echo "❌ 残留脚本/仿真器：/$s"; FAIL=1; }
    # /root 是 700，审计是普通用户跑的 —— 不加 $SUDO 这里永远为假，
    # 等于"残留检查睁眼瞎"（不报错，但也没在查）。
    $SUDO test -e "$MNT/root/$s" && { echo "❌ 残留脚本/仿真器：/root/$s"; FAIL=1; }
  done
  [ -e "$MNT/usr/bin/qemu-arm-static" ] && { echo "❌ 仿真器留在 /usr/bin"; FAIL=1; }
  # /root 只允许骨架文件
  # 注意 find 在目录不存在时返回非 0，而它是命令替换（赋值）的一部分 ——
  # set -e 会因此让整个构建静默退出（没有 ❌ 也没有原因）。所以先查目录、
  # 再给 find 兜 `|| true`。
  local BAD=""
  if [ ! -d "$MNT/root" ]; then
    echo "❌ 缺 /root 目录"
    FAIL=1
  else
    BAD=$($SUDO find "$MNT/root" -mindepth 1 -maxdepth 1 \
          ! -name '.bashrc' ! -name '.profile' ! -name '.bash_logout' 2>/dev/null || true)
  fi
  [ -n "$BAD" ] && {
    echo "❌ /root 非标准（只允许 .bashrc/.profile/.bash_logout）："
    echo "$BAD"
    echo "   基础镜像带来的 /root/.ssh 由 3b 段删除；这里还报就是 3b 段没跑到，别放行"
    FAIL=1
  }
  # 关键文件必须在
  # 注意：dns-sync 那三个文件是 networkd 方案的东西，4.3.19 起按 NET_STACK 单独查，
  # 不能再写进这张"所有方案都必须有"的表里，否则 NM 版会永远审计失败。
  for f in etc/fstab etc/hostname etc/systemd/system/rk3188-modorder.service \
           usr/local/sbin/zram-swap.sh usr/local/sbin/irq-affinity.sh \
           usr/local/sbin/cpu-governor.sh etc/sysctl.d/99-lowmem.conf \
           usr/local/sbin/grow-rootfs.sh etc/systemd/system/rk3188-growfs.service \
           etc/udev/rules.d/99-watchdog.rules \
           etc/systemd/system.conf.d/50-watchdog.conf \
           usr/local/sbin/rk3188-audio.sh \
           etc/systemd/system/rk3188-audio-init.service \
           etc/systemd/system/rk3188-audio-restore.service \
           usr/local/sbin/rk3188-usb-mount.sh \
           etc/systemd/system/rk3188-usb-mount@.service \
           etc/systemd/system/rk3188-usb-scan.service \
           etc/udev/rules.d/99-usb-automount.rules \
           usr/local/sbin/rk3188-led-status.sh \
           etc/systemd/system/rk3188-led-status.service \
           usr/local/sbin/rtc-hym8563.sh \
           etc/systemd/system/rtc-load.service \
           etc/systemd/system/rtc-save.service \
           usr/local/sbin/eth0-recover.sh \
           etc/systemd/system/eth0-recover.timer \
           etc/rk3188-release; do
    [ -e "$MNT/$f" ] || { echo "❌ 缺 /$f"; FAIL=1; }
  done
  # 可执行位：unit 里 ExecStart 直接跑脚本，少了 x 位就是 203/EXEC，
  # 而单元只报"Failed at step EXEC spawning ...: Permission denied"，
  # 极容易被当成"没装上"或"udev 没触发"。这里一次性卡死这类问题。
  for f in "$MNT"/usr/local/sbin/*.sh; do
    [ -e "$f" ] || continue
    if [ ! -x "$f" ]; then
      echo "❌ /usr/local/sbin/$(basename "$f") 没有执行位（会 203/EXEC）"
      FAIL=1
    fi
  done

  # 看门狗：键名必须是 Sec。写成 RuntimeWatchdogUSec 时 systemd 249 会
  # "Unknown key name ... ignoring" 静默丢掉，看门狗等于没开。
  local WCF="$MNT/etc/systemd/system.conf.d/50-watchdog.conf"
  if [ -f "$WCF" ]; then
    if ! grep -q '^RuntimeWatchdogSec=' "$WCF"; then
      echo "❌ 看门狗缺 RuntimeWatchdogSec=（旧写法 USec 会被 systemd 静默忽略）"
      FAIL=1
    fi
    if ! grep -q '^RebootWatchdogSec=' "$WCF"; then
      echo "❌ 看门狗缺 RebootWatchdogSec="
      FAIL=1
    fi
    if grep -q 'WatchdogUSec' "$WCF"; then
      echo "❌ 看门狗配置里还留着 *USec 旧键名，会被静默忽略"
      FAIL=1
    fi
  fi
  # modorder 里不许再出现 dwmac-rk：本板以太网是内建的 arc emac，
  # dwmac-rk 是 stmmac 的 glue（给 rk3288），加载了也不绑任何设备。
  if grep -q 'dwmac-rk' "$MNT/usr/local/sbin/rk3188-modorder.sh" 2>/dev/null; then
    echo "❌ modorder 里还有 dwmac-rk（本板用内建 arc emac，这条是空转）"
    FAIL=1
  fi
  # 音频的两个 unit 条件互补，必须都挂了 multi-user.target.wants
  for u in rk3188-audio-init.service rk3188-audio-restore.service; do
    [ -L "$MNT/etc/systemd/system/multi-user.target.wants/$u" ] \
      || { echo "❌ $u 没被 enable（缺 multi-user.target.wants 软链）"; FAIL=1; }
  done
  # U 盘自动挂载：udev 规则必须把事件转给 systemd（不能写成 RUN+=mount）
  if [ -f "$MNT/etc/udev/rules.d/99-usb-automount.rules" ]; then
    grep -q 'SYSTEMD_WANTS' "$MNT/etc/udev/rules.d/99-usb-automount.rules" \
      || { echo "❌ usb-automount 规则没走 SYSTEMD_WANTS（udev 的 RUN 里 mount 不进主命名空间）"; FAIL=1; }
    if grep -q 'RUN+=' "$MNT/etc/udev/rules.d/99-usb-automount.rules"; then
      echo "❌ usb-automount 规则里出现 RUN+=（mount 会被 udev 的 mount namespace 吞掉）"
      FAIL=1
    fi
    # 分区规则不能再挂 ID_FS_USAGE：冷插时 udev 的 blkid 可能还没读出类型，
    # 条件不命中就整条失效 —— 现象正是"热插能挂、开机就插着不挂"。
    if grep -q 'KERNEL=="sd\[a-z\]\[0-9\]\*"' "$MNT/etc/udev/rules.d/99-usb-automount.rules" \
       && grep 'KERNEL=="sd\[a-z\]\[0-9\]\*"' "$MNT/etc/udev/rules.d/99-usb-automount.rules" | grep -q 'ID_FS_USAGE'; then
      echo "❌ 分区规则又加了 ID_FS_USAGE 门槛（冷插时会漏挂）"
      FAIL=1
    fi
  fi
  # 蓝灯单元必须已 enable，否则灯会一直闪（用户看不到"启动完成"）
  [ -L "$MNT/etc/systemd/system/multi-user.target.wants/rk3188-led-status.service" ] \
    || { echo "❌ rk3188-led-status.service 没被 enable（蓝灯不会转常亮）"; FAIL=1; }
  # 冷插补扫服务必须已 enable，否则"开机就插着"的盘没人管
  [ -L "$MNT/etc/systemd/system/multi-user.target.wants/rk3188-usb-scan.service" ] \
    || { echo "❌ rk3188-usb-scan.service 没被 enable（冷插 U 盘会不挂）"; FAIL=1; }
  # 首次启动自动扩盘：服务必须已 enable（multi-user.target.wants 下的软链），
  # 否则刷完还是 1G，用户还得手动跑一次
  [ -L "$MNT/etc/systemd/system/multi-user.target.wants/rk3188-growfs.service" ] \
    || { echo "❌ rk3188-growfs.service 没被 enable（缺 multi-user.target.wants 软链）"; FAIL=1; }
  grep -q 'ConditionPathExists=!/var/lib/rk3188/rootfs-grown' \
    "$MNT/etc/systemd/system/rk3188-growfs.service" 2>/dev/null \
    || { echo "❌ growfs 服务缺「只做一次」的条件（应看 /var/lib/rk3188/rootfs-grown）"; FAIL=1; }
  if [ -L "$MNT/etc/resolv.conf" ]; then
    echo "❌ /etc/resolv.conf 是符号链接（应是由 dns-sync 或 NetworkManager 维护的普通文件）"
    FAIL=1
  fi
  grep -q '^nameserver' "$MNT/etc/resolv.conf" 2>/dev/null || { echo "❌ /etc/resolv.conf 里没有 nameserver"; FAIL=1; }
  grep -q '^/dev/mmcblk1p1' "$MNT/etc/fstab" || { echo "❌ fstab 根分区不是 mmcblk1p1"; FAIL=1; }
  grep -q '^MALLOC_ARENA_MAX=' "$MNT/etc/environment" || { echo "❌ MALLOC_ARENA_MAX 没写进 /etc/environment"; FAIL=1; }
  # 语言（4.3.18 新增）：只留中英。locale.gen 缺了说明 3c 段没跑到；
  # /etc/environment 里没有 LANG 的话，SSH 登录后仍是 C 环境（中文名乱码）。
  [ -f "$MNT/etc/locale.gen" ] || { echo "❌ 缺 /etc/locale.gen（3c 段没生效）"; FAIL=1; }
  if [ -f "$MNT/etc/locale.gen" ]; then
    grep -q '^en_US.UTF-8 UTF-8' "$MNT/etc/locale.gen" || { echo "❌ locale.gen 里没有 en_US.UTF-8"; FAIL=1; }
    grep -q '^zh_CN.UTF-8 UTF-8' "$MNT/etc/locale.gen" || { echo "❌ locale.gen 里没有 zh_CN.UTF-8"; FAIL=1; }
  fi
  # 默认语言必须是中文（4.3.18 起）。/etc/environment 管 SSH/登录会话，
  # /etc/default/locale 管 systemd/PAM，两处都得对，否则桌面和终端会一个中一个英。
  grep -q '^LANG=zh_CN.UTF-8' "$MNT/etc/environment" \
    || { echo "❌ /etc/environment 里 LANG 不是 zh_CN.UTF-8（默认语言应为中文）"; FAIL=1; }
  grep -q '^LANG=zh_CN.UTF-8' "$MNT/etc/default/locale" \
    || { echo "❌ /etc/default/locale 里 LANG 不是 zh_CN.UTF-8"; FAIL=1; }
  grep -qx 'Asia/Shanghai' "$MNT/etc/timezone" 2>/dev/null \
    || { echo "❌ /etc/timezone 不是 Asia/Shanghai"; FAIL=1; }
  # 生成出来的 locale 必须在（只有 locale.gen 没有编译产物等于没做）
  if [ -x "$MNT/usr/sbin/locale-gen" ] || [ -x "$MNT/usr/bin/locale-gen" ]; then
    for _l in en_US zh_CN; do
      if [ ! -s "$MNT/usr/lib/locale/${_l}.utf8/LC_CTYPE" ]; then
        echo "❌ ${_l}.utf8 没生成（localedef 没跑通；看上面 gen_locales 的输出）"; FAIL=1
      fi
    done
    # 归档文件是另一个坑：只生成 locale-archive 不生成目录，locale -a 里看不到
    [ -f "$MNT/usr/lib/locale/locale-archive" ] \
      && echo "  ⚠️ 镜像里还留着 locale-archive（和目录版重复，白占 6MB）"
  fi
  # Docker：内核已编 netfilter（build.yml 断言），但"命令本体"也得在，
  # 否则 dockerd 建 NAT 规则时找不到 iptables，照样 exit 1。
  if [ ! -x "$MNT/usr/sbin/iptables" ] && [ ! -x "$MNT/sbin/iptables" ] && [ ! -x "$MNT/usr/bin/iptables" ]; then
    echo "❌ 镜像里没有 iptables（内核有 netfilter 也没用，docker 会 exit 1）"; FAIL=1
  fi

  # ---------------------------------------------------------------------------
  # 网络方案（4.3.19 新增）：按 NET_STACK 分别卡死"该有的有、该没的没有"
  #
  # 为什么两条路都要反向查："该有的没有"只会让功能缺失；"该没的还在"更阴 ——
  # 比如 NM 模式下留着 dns-sync.timer，它每 30 秒把 NM 刚写好的 resolv.conf
  # 换成公共 DNS，表现为"刚开始能上网，半分钟后内网域名全解析不了"。
  # ---------------------------------------------------------------------------
  if [ "${NET_STACK:-networkd}" = "networkmanager" ]; then
    if [ ! -x "$MNT/usr/sbin/NetworkManager" ] && [ ! -x "$MNT/usr/bin/NetworkManager" ]; then
      echo "❌ 选了 NetworkManager，镜像里却没有 NetworkManager 本体"; FAIL=1
    fi
    [ -x "$MNT/usr/bin/nmcli" ] || { echo "❌ 缺 nmcli（WiFi 页面和 wifi-connect.sh 都靠它）"; FAIL=1; }

    NMC="$MNT/etc/NetworkManager/NetworkManager.conf"
    if [ -f "$NMC" ]; then
      grep -q '^\[main\]' "$NMC" || { echo "❌ NetworkManager.conf 缺 [main] 段"; FAIL=1; }
      grep -q '^dns=default' "$NMC" \
        || { echo "❌ NetworkManager.conf 的 dns 不是 default（写成 systemd-resolved 就没人写 resolv.conf）"; FAIL=1; }
      grep -q '^plugins=keyfile' "$NMC" \
        || { echo "❌ NetworkManager.conf 的 plugins 不是 keyfile"; FAIL=1; }
    else
      echo "❌ 缺 /etc/NetworkManager/NetworkManager.conf"; FAIL=1
    fi

    # keyfile 权限必须是 600：NM 拒绝加载 group/other 可读的连接，日志里只有一句
    # "insufficient file permissions"，现场表现是"有线明明配了却不生效"。
    # 注意这里必须走 $SUDO：system-connections 是 700 目录（NM 自己的口径），
    # 而审计是以普通用户身份跑的（只有挂载/写镜像才 sudo）。直接 [ -f ] 会因为
    # 目录不可穿越而判"文件不存在"，报出"缺 eth0-dhcp.nmconnection"这种假故障 ——
    # 4.3.19 第一次 CI 就是这么红的：文件明明在，只是审计看不见。
    # 同类的 /root 检查早就是这么写的（$SUDO find）。
    KF="$MNT/etc/NetworkManager/system-connections/eth0-dhcp.nmconnection"
    if $SUDO test -f "$KF"; then
      $SUDO grep -q '^interface-name=eth0' "$KF" || { echo "❌ eth0 keyfile 没绑 eth0"; FAIL=1; }
      $SUDO grep -q '^method=auto'          "$KF" || { echo "❌ eth0 keyfile 不是 DHCP（method=auto）"; FAIL=1; }
      $SUDO grep -q '^autoconnect=true'     "$KF" || { echo "❌ eth0 keyfile 没开 autoconnect（开机不会自己连）"; FAIL=1; }
      KF_MODE=$($SUDO stat -c '%a' "$KF" 2>/dev/null || echo '?')
      [ "$KF_MODE" = "600" ] || { echo "❌ eth0 keyfile 权限是 $KF_MODE，必须 600（NM 会跳过它）"; FAIL=1; }
    else
      echo "❌ 缺 /etc/NetworkManager/system-connections/eth0-dhcp.nmconnection"; FAIL=1
    fi

    # Ubuntu 自带的这两条 drop-in 必须消失：一条让 NM 不管有线，一条把 DNS 指给 resolved
    if [ -e "$MNT/usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf" ]; then
      echo "❌ 还留着 10-globally-managed-devices.conf（会让 eth0 永远 unmanaged）"; FAIL=1
    fi
    if [ -e "$MNT/usr/lib/NetworkManager/conf.d/10-dns-resolved.conf" ]; then
      echo "❌ 还留着 10-dns-resolved.conf（dns 会被改回 systemd-resolved）"; FAIL=1
    fi

    # NM 只执行 root 所有、group/other 不可写的 dispatcher 脚本，否则静默跳过
    DB="$MNT/etc/NetworkManager/dispatcher.d/90-rk3188-dns-fallback"
    [ -x "$DB" ] || { echo "❌ 缺可执行的 dns-fallback dispatcher（DHCP 不给 DNS 时域名无法解析）"; FAIL=1; }
    if [ -e "$DB" ]; then
      DB_MODE=$(stat -c '%a' "$DB" 2>/dev/null || echo '?')
      if [ "$DB_MODE" != "755" ] && [ "$DB_MODE" != "700" ]; then
        echo "  ⚠️ dns-fallback 权限是 $DB_MODE：NM 只认 group/other 不可写的脚本（755 或 700）"
      fi
    fi

    # NM 的 service 是 Type=dbus，起来必须能在系统总线上注册 org.freedesktop.NetworkManager。
    # 系统总线靠 dbus（PKGS_CORE 里已有）→ 缺了 dbus，NM 直接 failed，整机没网且没键盘救。
    [ -x "$MNT/usr/bin/dbus-daemon" ] \
      || { echo "❌ 缺 dbus-daemon：NetworkManager 是 Type=dbus，缺总线它起不来"; FAIL=1; }
    # dbus.socket 允许在两个位置：/etc/systemd/system/...（deb-systemd-helper enable 写的）
    # 或 /usr/lib/systemd/system/...（发行版 vendor preset 放的）。构建端这两处都会兜底，
    # 所以这里升级成硬失败 —— 少了它 NM 连不上总线，整机没网且只能串口救。
    if [ ! -L "$MNT/etc/systemd/system/sockets.target.wants/dbus.socket" ] && \
       [ ! -L "$MNT/usr/lib/systemd/system/sockets.target.wants/dbus.socket" ]; then
      echo "❌ dbus.socket 没 enable（NM 是 Type=dbus，连不上系统总线就整个起不来）"; FAIL=1
    fi

    SC="$MNT/etc/NetworkManager/system-connections"
    if [ -d "$SC" ]; then
      SC_MODE=$($SUDO stat -c '%a' "$SC" 2>/dev/null || echo '?')
      [ "$SC_MODE" = "700" ] \
        || echo "  ⚠️ system-connections 目录权限是 $SC_MODE（NM 口径是 700，不致命）"
    fi

    # NM 必须 enable；NetworkManager.service 的 [Install] 里有 Also=wait-online，
    # 所以 enable 会顺手把 wait-online 拉起来 —— 必须 mask 掉，否则开机等它超时。
    [ -L "$MNT/etc/systemd/system/multi-user.target.wants/NetworkManager.service" ] \
      || { echo "❌ NetworkManager 没被 enable（开机不会起）"; FAIL=1; }
    [ -L "$MNT/etc/systemd/system/NetworkManager-wait-online.service" ] \
      || { echo "⚠️ NetworkManager-wait-online 没 mask（USB 无线没插卡时会拖慢开机）"; }

    # 反向：networkd 的配置 / dns-sync 一律不许留
    [ -e "$MNT/etc/systemd/network/20-wired.network" ] \
      && { echo "❌ NM 模式下还留着 20-wired.network（networkd 一旦被拉起就抢 eth0）"; FAIL=1; }
    [ -e "$MNT/etc/systemd/network/25-wlan.network" ] \
      && { echo "❌ NM 模式下还留着 25-wlan.network"; FAIL=1; }
    [ -e "$MNT/etc/systemd/system/rk3188-dns-sync.timer" ] \
      && { echo "❌ NM 模式下还装着 dns-sync.timer（每 30 秒把 NM 写好的 DNS 覆盖掉）"; FAIL=1; }
    # 25-wlan.network 在 2b 段按栈生成，这里再挡一次"NM 模式却生成了它"的退化
  else
    for f in usr/local/sbin/dns-sync.sh \
             etc/systemd/system/rk3188-dns-sync.service \
             etc/systemd/system/rk3188-dns-sync.timer \
             etc/systemd/network/20-wired.network; do
      [ -e "$MNT/$f" ] || { echo "❌ 缺 /$f（networkd 方案必需）"; FAIL=1; }
    done
    [ -L "$MNT/etc/systemd/system/timers.target.wants/rk3188-dns-sync.timer" ] \
      || { echo "❌ rk3188-dns-sync.timer 没被 enable（DHCP 下发的 DNS 落不了地）"; FAIL=1; }
    if [ -x "$MNT/usr/sbin/NetworkManager" ] || [ -x "$MNT/usr/bin/NetworkManager" ]; then
      echo "  ⚠️ networkd 方案里却有 NetworkManager：两个网管会抢同一张网卡"
    fi
  fi
  # 源索引：默认随镜像走，刷完机可直接 apt install。开关关掉时不查。
  if [ "${KEEP_APT_LISTS:-1}" = "1" ]; then
    # apt 有时只留压缩形态（*_Packages.lz4），所以按前缀匹配，别只认 _Packages
    if ! ls "$MNT"/var/lib/apt/lists/*_Packages* >/dev/null 2>&1; then
      echo "❌ 要保留源索引，但 /var/lib/apt/lists 里没有 *_Packages（apt-get update 没跑到）"; FAIL=1
    fi
  fi
  # TRIM：4.2.0 起靠每周 timer 保持 eMMC 写速，缺了不致命，但要报出来
  if [ -f "$MNT/etc/systemd/system/rk3188-fstrim.timer" ]; then
    [ -L "$MNT/etc/systemd/system/timers.target.wants/rk3188-fstrim.timer" ] \
      || { echo "❌ rk3188-fstrim.timer 没被 enable（timers.target.wants 里没有链接）"; FAIL=1; }
  else
    echo "❌ 缺 rk3188-fstrim.timer"; FAIL=1
  fi
  # 无线（只有勾了才查）：wpa_supplicant 缺了无线就是废的，直接判失败；
  # 固件靠联网下载，失败只警告不拦构建（离线环境照样要能出包）。
  if [ "${WITH_WIFI:-no}" = "yes" ]; then
    [ -x "$MNT/usr/sbin/wpa_supplicant" ] || [ -x "$MNT/sbin/wpa_supplicant" ] \
      || { echo "❌ 勾了 USB 无线，但镜像里没有 wpa_supplicant"; FAIL=1; }
    [ -f "$MNT/usr/local/sbin/wifi-connect.sh" ] \
      || { echo "❌ 缺 /usr/local/sbin/wifi-connect.sh"; FAIL=1; }
    if [ -d "$MNT/lib/firmware/rtw88" ] || [ -d "$MNT/lib/firmware/rtlwifi" ] \
       || [ -f "$MNT/lib/firmware/mt7601u.bin" ]; then
      echo "  无线固件：已在 /lib/firmware"
    else
      echo "  ⚠️ /lib/firmware 里没有无线固件（linux-firmware 没下到），插卡不会出 wlan0"
    fi
  fi
  # RTC：开机读、关机写两个单元必须都 enable，脚本必须按名字找 hym8563（不能写死 rtc1）
  for u in rtc-load.service rtc-save.service; do
    [ -L "$MNT/etc/systemd/system/multi-user.target.wants/$u" ] \
      || { echo "❌ $u 没被 enable"; FAIL=1; }
  done
  grep -q 'hym8563' "$MNT/usr/local/sbin/rtc-hym8563.sh" 2>/dev/null \
    || { echo "❌ rtc 脚本里没有按 hym8563 名字匹配"; FAIL=1; }
  # 版本文件：内容必须与 workflow 传进来的 SYSTEM_VERSION 一致
  if [ -f "$MNT/etc/rk3188-release" ]; then
    grep -qx "VERSION_FULL=\"${SYSTEM_VERSION:-kygs-RK3188_V 4.3.19}\"" "$MNT/etc/rk3188-release" \
      || { echo "❌ /etc/rk3188-release 里的版本号与构建传入的不一致"; FAIL=1; }
  else
    echo "❌ 缺 /etc/rk3188-release"; FAIL=1
  fi
  [ "$FAIL" = 0 ] || die "审计未通过"
  log "审计通过（$(du -sh "$MNT" | cut -f1)）"
}

# -----------------------------------------------------------------------------
# 语言数据编译（外层做，不靠 chroot 里的 localedef）
#
# 为什么放外层：locale 数据（LC_CTYPE 那些）是纯数据文件，与 CPU 架构无关，
# 只与 glibc 版本有关。目标镜像和构建机的 glibc 大版本一致时（jammy 都是 2.35），
# 完全可以在 x86 构建机上跑 localedef --prefix 直接写进镜像目录，
# 既绕开 qemu 模拟（armhf 的 localedef 在 qemu 下会静默失败），
# 又比 chroot 里跑快得多（两次共约 3 秒）。
#
# 两个坑写在这里，别再踩：
#   1) 必须 --no-archive。不带它，localedef 会把数据写进单个
#      /usr/lib/locale/locale-archive 文件，而审计查的是 <名>.utf8 目录 → 判失败。
#   2) locale-gen 内部的 localedef 是 `|| :` 吞错误的，失败了也打印 "done"，
#      所以不能只看它的退出码，必须查产物。
# -----------------------------------------------------------------------------
gen_locales() {
  [ "$DRY_RUN" = "1" ] && { echo "  [dry] 编译 locale：en_US.UTF-8 / zh_CN.UTF-8"; return 0; }
  [ -f "$MNT/etc/locale.gen" ] || { echo "  ⚠️ 镜像里没有 /etc/locale.gen，跳过 locale 编译"; return 0; }
  local L hver tver
  hver=$(ldd --version 2>/dev/null | head -1 | awk '{print $NF}' | cut -d. -f1,2)
  tver=$(awk '/^Package: libc6$/{f=1} f&&/^Version:/{print $2; exit}' \
           "$MNT/var/lib/dpkg/status" 2>/dev/null | cut -d- -f1 | cut -d. -f1,2)
  $SUDO mkdir -p "$MNT/usr/lib/locale"

  # 构建机要能提供 i18n 源与字符表；runner 上一般都有，没有就现装（很快）
  if [ ! -f /usr/share/i18n/locales/en_US ] || [ ! -f /usr/share/i18n/charmaps/UTF-8.gz ]; then
    $SUDO apt-get install -y -qq locales >/dev/null 2>&1 || true
  fi

  # 首选：构建机直接生成（glibc 版本必须一致，否则数据格式对不上）
  if [ -n "$hver" ] && [ "$hver" = "$tver" ] \
     && command -v localedef >/dev/null 2>&1 \
     && [ -f /usr/share/i18n/locales/en_US ] && [ -f /usr/share/i18n/charmaps/UTF-8.gz ]; then
    for L in en_US zh_CN; do
      if $SUDO localedef --prefix="$MNT" --no-archive -i "$L" -f UTF-8 "${L}.UTF-8" 2>/tmp/ld-$L.err; then
        echo "  → ${L}.UTF-8 已生成（$(du -sh "$MNT/usr/lib/locale/${L}.utf8" 2>/dev/null | cut -f1)）"
      else
        echo "  ⚠️ ${L}.UTF-8 生成失败：$(head -3 /tmp/ld-$L.err | tr '\n' ' ')"
      fi
    done
  else
    echo "  ⚠️ 构建机条件不足（glibc ${hver:-?} / 镜像 ${tver:-?}，i18n 源$( [ -f /usr/share/i18n/locales/en_US ] && echo 有 || echo 无)），改走 chroot"
  fi

  # 兜底：上面没生成的，进 chroot 用镜像自带的 localedef 补（此步必须在删 qemu 之前）
  for L in en_US zh_CN; do
    if [ ! -s "$MNT/usr/lib/locale/${L}.utf8/LC_CTYPE" ]; then
      echo "  ↻ ${L} 未生成，改用 chroot 内 localedef 补"
      $SUDO chroot "$MNT" /usr/bin/localedef --no-archive -i "$L" -f UTF-8 "${L}.UTF-8" 2>/tmp/ld-c-$L.err \
        && echo "  → ${L}.UTF-8 已由 chroot 生成" \
        || echo "  ⚠️ chroot 内生成 ${L} 也失败：$(head -3 /tmp/ld-c-$L.err 2>/dev/null | tr '\n' ' ')"
    fi
  done

  # 归档文件与目录版重复，删掉省 6MB
  $SUDO rm -f "$MNT/usr/lib/locale/locale-archive"
}

# =============================================================================
# 二、chroot 内配置（--inner）
# 注意：函数体一律不缩进 —— 里面大量 <<'EOF' heredoc 要求终止符与内容都顶格，
# 缩进会把缩进写进配置文件里。
# =============================================================================
inner_main() {
# 分工：外层只负责下载、挂载、装盘，
# 系统内的"装什么包、写哪些配置文件"全部集中在这一个脚本里（--inner 在 chroot 里执行）。
#
# 本版口径（1GB DDR3 + 4GB eMMC + 四核 A9）：
#   · 能不常驻的就不常驻（networkd 取代 NetworkManager，mask snapd/自动更新）
#   · 该占内存的地方换成压缩内存（zram lz4 swap 768M）
#   · 少写 eMMC、少攒脏页（journald volatile、dirty_ratio 收紧、commit=60）
#   · 四个核别让中断全压在 CPU0（IRQ 亲和 + performance governor）
# 每一段都可单独注释掉，不影响其它段。
#
# 本地自检（不需要 root、不碰宿主机）：
#   TARGET_DIR=/tmp/rt DRY_RUN=1 bash build_rootfs.sh --inner
# 只把配置文件写进 /tmp/rt 并打印会被执行的系统命令。
# =============================================================================
set -euo pipefail

R="${TARGET_DIR:-}"                 # chroot 里为空，本地自检时指向一个临时目录
DRY="${DRY_RUN:-0}"
E="$R/etc"; U="$R/usr"; S="$R/etc/systemd/system"; SH="$R/usr/local/sbin"

MIRROR="${MIRROR:-http://repo.huaweicloud.com/ubuntu-ports}"
MIRROR_FALLBACK="${MIRROR_FALLBACK:-http://ports.ubuntu.com/ubuntu-ports}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://mirrors.aliyun.com/debian}"
DISTRO="${DISTRO:-ubuntu}"                       # ubuntu | debian
CODENAME="${CODENAME:-${UBUNTU_CODENAME:-jammy}}" # jammy/noble/bookworm/trixie
UBUNTU_CODENAME="$CODENAME"                      # 旧名，保留兼容
HOSTNAME_T="${HOSTNAME_T:-rk3188}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
ROOT_PASSWORD="${ROOT_PASSWORD:-root123}"
INSTALL_MESA="${INSTALL_MESA:-no}"
INSTALL_SSH="${INSTALL_SSH:-yes}"
CPU_MAX_MHZ="${CPU_MAX_MHZ:-}"      # 空 = full；非空则把 governor 的封顶对齐到该档
ZRAM_SIZE="${ZRAM_SIZE:-768M}"
GOVERNOR="${GOVERNOR:-performance}"
WITH_WIFI="${WITH_WIFI:-no}"      # yes = 编无线驱动 + 装固件与 wpa_supplicant
# 4.3.19：网络栈选择（networkd 默认 / networkmanager 按 Armbian 做法）
NET_STACK="${NET_STACK:-networkd}"
case "$NET_STACK" in
  networkd|networkmanager) ;;
  *) echo "❌ NET_STACK 只能是 networkd 或 networkmanager（收到 '${NET_STACK}'）" >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

run() { if [ "$DRY" = "1" ]; then echo "  [dry] $*"; return 0; fi; "$@"; }

mkdir -p "$E" "$SH" "$S" "$R/etc/systemd/system.conf.d" "$R/etc/systemd/journald.conf.d" \
         "$R/etc/sysctl.d" "$R/etc/udev/rules.d" "$R/etc/tmpfiles.d" "$R/etc/apt" "$R/tmp"

echo "===== 1. 身份与 fstab ====="
printf '%s\n' "$HOSTNAME_T" > "$E/hostname"
cat > "$E/hosts" <<'EOF'
127.0.0.1       localhost
127.0.1.1       rk3188
::1             localhost ip6-localhost ip6-loopback
EOF

# 根分区固定 mmcblk1p1（本机 eMMC 枚举名，写 mmcblk0p1 会 unknown-block(0,0)）
# commit=60：默认 5s 一次回写日志，1GB 机器上频繁刷 eMMC 会带来周期性顿感
# /dev/shm 限 64M：默认 50% RAM（约 480M），被 shm 吃满时 page cache 被挤干
# /tmp 不挂 tmpfs：装机脚本把安装包全丢 /tmp，64M 秒满报 No space left
cat > "$E/fstab" <<'EOF'
/dev/mmcblk1p1  /        ext4   noatime,commit=60,errors=remount-ro  0 1
proc            /proc    proc   defaults                            0 0
sysfs           /sys     sysfs  defaults                            0 0
devtmpfs        /dev     devtmpfs mode=0755,nosuid                  0 0
tmpfs           /dev/shm tmpfs  defaults,size=64M,nosuid,nodev      0 0
EOF
mkdir -p "$R/tmp"; chmod 1777 "$R/tmp" 2>/dev/null || true

echo "===== 2. apt 源与基础包（${DISTRO} ${CODENAME}）====="
# 先把基础包自带的源清干净：Debian LXC 镜像自带 deb.debian.org，不清会和自定义源
# 抢同一套索引，装包时还去连境外站；Ubuntu base 一般为空，删了也无副作用。
mkdir -p "$E/apt/sources.list.d"
rm -f "$E/apt/sources.list.d/"*.list "$E/apt/sources.list.d/"*.sources 2>/dev/null || true

# debian-security 是独立路径：镜像站的 .../debian 对应 .../debian-security
sec_url() {
  case "$1" in
    */debian) echo "${1%/debian}/debian-security" ;;
    *)        echo "https://deb.debian.org/debian-security" ;;
  esac
}

case "$DISTRO" in
  debian)
    SEC="$(sec_url "$DEBIAN_MIRROR")"
    cat > "$E/apt/sources.list" <<EOF
deb ${DEBIAN_MIRROR} ${CODENAME} main contrib non-free non-free-firmware
deb ${DEBIAN_MIRROR} ${CODENAME}-updates main contrib non-free non-free-firmware
deb ${SEC} ${CODENAME}-security main contrib non-free non-free-firmware
EOF
    echo "  Debian 源：$DEBIAN_MIRROR（安全源 $SEC）"
    ;;
  *)
    cat > "$E/apt/sources.list" <<EOF
deb ${MIRROR} ${CODENAME} main restricted universe multiverse
deb ${MIRROR} ${CODENAME}-updates main restricted universe multiverse
deb ${MIRROR} ${CODENAME}-security main restricted universe multiverse
EOF
    echo "  Ubuntu 源：$MIRROR"
    ;;
esac

# 主源更新失败就换备用源（只有 Ubuntu 有备用源；Debian 直接报错，不静默降级）
if ! run apt-get update -qq; then
  if [ "$DISTRO" = "ubuntu" ]; then
    echo "  ⚠️ 主源更新失败，改官方源重试"
    cat > "$E/apt/sources.list" <<EOF
deb ${MIRROR_FALLBACK} ${CODENAME} main restricted universe multiverse
deb ${MIRROR_FALLBACK} ${CODENAME}-updates main restricted universe multiverse
deb ${MIRROR_FALLBACK} ${CODENAME}-security main restricted universe multiverse
EOF
    run apt-get update -qq || echo "  ⚠️ 官方源更新也失败（离线构建）"
  else
    echo "  ⚠️ Debian 源更新失败：检查 debian_mirror 是否可访问（$DEBIAN_MIRROR）"
    run apt-get update -qq || echo "  ⚠️ 再试一次仍失败（离线构建）"
  fi
fi

# 包清单：只留"没有它就不完整"的
#   kmod       缺了就没有 /sbin/modprobe，kmod-static-nodes 报 EXEC 失败，depmod 也跑不了
#   ethtool/net-tools  面板类程序读速率/双工走它们，Ubuntu Base 不带
#   alsa-utils  aplay/amixer，音频验收要用
#   i2c-tools gpiod  i2cget/i2cset、gpioset 现场调试要用
# 刻意不装：NetworkManager / ifupdown（走 systemd-networkd，省 ~20MB RSS 与一堆常驻进程）
#           rsyslog（与 journald 重复，还双写一份到 eMMC）
#           bash-completion（无人值守设备用不上）
# 分两组。apt 的规矩是"命令里有一个包名解析不了，整条 install 就失败"，
# 所以"缺了就开不了机"的和"少了只是不方便"的不能混在一条命令里 ——
# 之前 systemd-resolved 跟 systemd 混在一起，Ubuntu 22.04 armhf 没这个包，
# 结果连 systemd 都没装进去，整轮构建白跑。
# 核心（这九个缺任何一个这个镜像就没意义）
PKGS_CORE="systemd systemd-sysv dbus udev kmod python3 procps util-linux \
           e2fsprogs ca-certificates"
# 工具（少一个告警跳过，不拖垮构建）
#   iptables  4.3.18 起装：内核已经把 netfilter 编进去了，但"命令本体"不在
#             （docker 建 NAT 规则、nft 后端都要它）。缺了则 dockerd 仍会 exit 1，
#             表现为"内核已经齐了但 Docker 还是起不来"，最难查。
PKGS_TOOLS="openssh-server sudo iproute2 iputils-ping ethtool net-tools \
            wget curl vim-tiny less locales tzdata usbutils alsa-utils \
            i2c-tools gpiod iptables"

# 核心包必须装上：缺 systemd 就是废镜像，所以失败要重试一次再报错退出，
# 不能一路"警告"下去最后出一个装不进包的空壳。
if ! run apt-get install -y -qq --no-install-recommends $PKGS_CORE; then
  echo "  ⚠️ 核心包装不全，刷新索引再试一次（${DISTRO} ${CODENAME}）"
  run apt-get update -qq || true
  run apt-get install -y -qq --no-install-recommends $PKGS_CORE || {
    echo "❌ 核心包装不上：${DISTRO} 的源连 systemd 都给不了（查 *_mirror 与网络）"
    exit 1
  }
fi

# 工具包先整批装（正常情况一次搞定），整批失败就逐个装 —— 典型原因是某个包
# 这个源/架构里没有（noble 的 gpiod、kmscube 在 universe，只镜像 main 的源就会缺）。
if ! run apt-get install -y -qq --no-install-recommends $PKGS_TOOLS; then
  echo "  ⚠️ 工具包整批装失败，改为逐个装（缺哪个跳过哪个）"
  for p in $PKGS_TOOLS; do
    run apt-get install -y -qq --no-install-recommends "$p" \
      || echo "  ⚠️ $p 没装上（这个源/架构没有，跳过）"
  done
fi

# 这里不装 systemd-resolved。jammy 里它不是独立包（在 systemd 主包里，被 base 裁掉），
# noble 才有；Debian 有包但按本项目口径也不用它。
# 口径沿用归档基线（-开关版）：DNS 由我们自己的 dns-sync 保证 —— 从 networkd 的
# 链路状态里读 DHCP 下发的 DNS 写进 /etc/resolv.conf，没拿到就落公共 DNS。
# 好处是行为在 jammy / noble / bookworm / trixie 上完全一致，不依赖某个包存在与否。
echo "  → DNS 走 dns-sync（不依赖 systemd-resolved）"

echo "===== 2b. USB 无线网卡（WITH_WIFI=${WITH_WIFI}）====="
if [ "$WITH_WIFI" = "yes" ]; then
  # 驱动在内核里（build.yml 的 usb_wifi 开关负责编），这里只管三件事：
  # 用户态工具、网卡固件、一个能一把连上的脚本。
  for p in wpasupplicant iw rfkill; do
      run apt-get install -y -qq --no-install-recommends "$p" \
          || echo "  ⚠️ $p 没装上（无线会不可用）"
  done

  # 固件：不装整个 linux-firmware（bookworm 解包后 1.1GB 以上，1G 的 rootfs 必炸），
  # 只从包里抽出本板用得上的几处：rtlwifi/rtw88（Realtek）、mt76（MediaTek）、
  # ath9k_htc 的两个 .fw、以及 regulatory.db（缺了它 cfg80211 没有法规域，
  # 很多信道会被判非法，看起来像"能连但没网"）。
  #
  # 关键点：**边解边筛**（dpkg-deb --fsys-tarfile | tar -x --wildcards），
  # 不再先整包解到 /tmp 再挑。4.3.6 及以前用的是 dpkg-deb -x 全量解包，
  # 1.1GB 的固件树解到 /tmp（就在 1G 的 rootfs 里）直接 ENOSPC，
  # 报错长得像这样：tar: ./lib/firmware/brcm: Cannot mkdir: No space left on device
  if [ "$DRY" = "1" ]; then
      echo "  [dry] apt-get download linux-firmware，再按成员名流式筛选 rtlwifi/rtw88/rtl_nic/mt76/regulatory.db"
  elif [ -d /lib/firmware/rtw88 ] || [ -d /lib/firmware/rtlwifi ] || [ -f /lib/firmware/regulatory.db ]; then
      # 外层 fetch_wifi_firmware 已经把固件拷进来了（deb 没落 rootfs），这里不必再下一遍
      echo "  → 固件已由外层预置：$(find /lib/firmware -maxdepth 1 -mindepth 1 2>/dev/null | wc -l) 项，跳过下载"
  else
      # ① 先腾地方：前面 apt 装包留下的 .deb 缓存就压在同一个分区里（几百 MB），
      #    不清掉直接算可用空间，很容易把"空间不足"误判成"包取不到"。
      run apt-get clean || true
      AVAIL_MB=$(df -Pk / | awk 'NR==2 {print int($4/1024)}')

      # ② 下载落地位置：deb 本体是几百 MB —— Ubuntu 22.04 的 linux-firmware 约 430MB，
      #    Debian 的 firmware-misc-nonfree 也有几百 MB。1G 的 rootfs 里放它，
      #    十有八九是下载途中 ENOSPC，而 apt 的报错只给一行，看起来像"源里没有"。
      #    所以优先用 /dev/shm（chroot 里通常能看到宿主机的内存盘，不占 rootfs）。
      FWSZ=$(apt-cache show linux-firmware 2>/dev/null | awk '/^Size:/{print int($2/1048576); exit}')
      [ -z "$FWSZ" ] && FWSZ=0
      NEED_MB=$((FWSZ + 60))
      [ "$NEED_MB" -lt 200 ] && NEED_MB=200
      echo "  [固件] rootfs 可用 ${AVAIL_MB}MB；deb 约 ${FWSZ}MB，按 ${NEED_MB}MB 预留"

      # (a) 首选：在 chroot 里自己挂一块 tmpfs（内存盘）放 deb。
      #     GitHub runner 有 7GB 内存，挂 1G 出来绰绰有余；deb 放内存盘，
      #     rootfs 一个字节都不动 —— 这是 1G 镜像能处理 430MB deb 的正解。
      #     /dev/shm 不能指望：本机实测只有 64MB（systemd 默认值），正好放不下。
      DL=""
      MOUNTED_FW=""
      if command -v mount >/dev/null 2>&1; then
          mkdir -p /mnt/fwdl 2>/dev/null
          TMPFS_MB=$((NEED_MB + 100))
          [ "$TMPFS_MB" -gt 1024 ] && TMPFS_MB=1024
          if mount -t tmpfs -o size=${TMPFS_MB}M tmpfs /mnt/fwdl 2>/dev/null; then
              DL="/mnt/fwdl"; MOUNTED_FW=yes
              echo "  [固件] 已挂 tmpfs 到 /mnt/fwdl（${TMPFS_MB}MB，内存盘，不占 rootfs）"
          else
              echo "  · 挂 tmpfs 失败（chroot 无 CAP_SYS_ADMIN？），改用现成目录"
          fi
      fi
      # (b) 退路：/dev/shm（常见只有 64MB，够就好）；再不行才落到 rootfs 的 /tmp。
      if [ -z "$DL" ]; then
          for cand in /dev/shm /tmp; do
              C_AVAIL=$(df -Pk "$cand" 2>/dev/null | awk 'NR==2 {print int($4/1024)}')
              [ -z "$C_AVAIL" ] && continue
              if [ "$C_AVAIL" -ge "$NEED_MB" ]; then
                  DL="$cand/rk3188-fw"; mkdir -p "$DL"
                  echo "  [固件] 下载目录 $DL（可用 ${C_AVAIL}MB）"
                  break
              fi
              echo "  · $cand 只有 ${C_AVAIL}MB，放不下 ${NEED_MB}MB"
          done
      fi

      FW_FAIL=""
      PKGS_OK=""
      if [ -z "$DL" ]; then
          FW_FAIL="没有放得下 deb 的目录（/dev/shm 与 rootfs 都不足 ${NEED_MB}MB）"
      else
          # ③ 取包：不同发行版对固件的拆法完全不一样 —— Ubuntu 是整包 linux-firmware；
          #    Debian 12 拆成 firmware-realtek / firmware-misc-nonfree 等，
          #    `apt-get download linux-firmware` 直接失败。
          rm -f "$DL"/*.deb /tmp/fwdl.log
          for pkg in linux-firmware wireless-regdb firmware-realtek firmware-misc-nonfree firmware-atheros; do
              if ( cd "$DL" && apt-get download "$pkg" ) >>/tmp/fwdl.log 2>&1; then
                  PKGS_OK="$PKGS_OK $pkg"
                  echo "  → 取到 ${pkg}（$(du -h "$DL"/*.deb 2>/dev/null | tail -1 | cut -f1)）"
              else
                  echo "  · ${pkg} 拿不到：$(tail -1 /tmp/fwdl.log 2>/dev/null | cut -c1-90)"
              fi
          done
          DEBS=$(ls -1 "$DL"/*.deb 2>/dev/null || true)
          if [ -z "$DEBS" ]; then
              FW_FAIL="一个固件 deb 都没拿到（源里没有这几个包名 / 索引没更新 / 网络不通）"
              echo "  [固件] 源里这几个名字的情况（none = 根本没有）："
              for pkg in linux-firmware wireless-regdb firmware-realtek firmware-misc-nonfree; do
                  echo "         $pkg: $(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2; exit}' || echo '?')"
              done
              echo "  [固件] 已启用组件：$(grep -h '^deb ' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null | awk '{print $3":"$4}' | sort -u | tr '\n' ' ')"
              echo "  [固件] apt 最后 3 行：" ; tail -3 /tmp/fwdl.log 2>/dev/null | sed 's/^/         /'
          else
              rm -rf /tmp/fwx && mkdir -p /tmp/fwx
              # ④ 边解边筛：* 能跨 '/'，'*/firmware/rtlwifi/*' 同时命中
              #    ./lib/firmware/... 与 ./usr/lib/firmware/... 两种打包布局。
              for d in $DEBS; do
                  dpkg-deb --fsys-tarfile "$d" \
                    | tar -x -C /tmp/fwx --wildcards --warning=no-unknown-keyword \
                        '*/firmware/rtlwifi/*' \
                        '*/firmware/rtw88/*' \
                        '*/firmware/rtl_nic/*' \
                        '*/firmware/mt76/*' \
                        '*/firmware/mt7601u.bin' \
                        '*/firmware/regulatory.db' \
                        '*/firmware/regulatory.db.p7s' \
                        '*/firmware/htc_7010.fw' \
                        '*/firmware/htc_9271.fw' \
                        2>/dev/null || true
              done
              # ⑤ 落地：不假设解出来是 lib/firmware 还是 usr/lib/firmware，按目录名找
              mkdir -p /lib/firmware
              N_FW=0
              for k in rtlwifi rtw88 rtl_nic mt76; do
                  SRC=$(find /tmp/fwx -type d -name "$k" 2>/dev/null | head -1)
                  if [ -n "$SRC" ]; then
                      cp -a "$SRC" /lib/firmware/ 2>/dev/null || true
                      N_FW=$((N_FW + $(find "/lib/firmware/$k" -type f 2>/dev/null | wc -l)))
                  fi
              done
              for f in regulatory.db regulatory.db.p7s mt7601u.bin htc_7010.fw htc_9271.fw; do
                  SRC=$(find /tmp/fwx -type f -name "$f" 2>/dev/null | head -1)
                  if [ -n "$SRC" ]; then
                      cp -a "$SRC" /lib/firmware/ 2>/dev/null || true
                      N_FW=$((N_FW + 1))
                  fi
              done
              rm -rf /tmp/fwx "$DL"
              if [ -n "$MOUNTED_FW" ]; then umount /mnt/fwdl 2>/dev/null || true; fi
              if [ "$N_FW" -gt 0 ]; then
                  echo "  → 固件已就位：${N_FW} 个文件，/lib/firmware 共 $(du -sh /lib/firmware 2>/dev/null | cut -f1)；rootfs 剩余 $(df -Pk / | awk 'NR==2 {print int($4/1024)}')MB"
                  echo "     目录：$(ls -d /lib/firmware/*/ 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"
              else
                  FW_FAIL="deb 下到了，但里面没有要找的成员（成员名不匹配）"
                  echo "  [固件] 这个 deb 里的固件成员长这样（前 8 条）："
                  dpkg-deb -c "$(printf '%s' "$DEBS" | head -1)" 2>/dev/null \
                      | grep -E 'firmware/' | head -8 | sed 's/^/         /'
              fi
          fi
      fi

      # 装不上就明确报错并留标记：build.yml 会在镜像里断言，缺固件直接构建失败，
      # 不让"wpa_supplicant 在、固件全无"的镜像再流出去。原因写进文件，
      # 最后那道闸会把原因原样打出来（不然日志尾部只剩一句"没有可用固件"）。
      if [ -n "$FW_FAIL" ]; then
          [ -n "$MOUNTED_FW" ] && { umount /mnt/fwdl 2>/dev/null || true; }
          echo "  ❌ 无线固件没装上：$FW_FAIL"
          echo "     可用空间 rootfs=${AVAIL_MB}MB deb≈${FWSZ}MB 下载目录=${DL:-无} 成功的包：${PKGS_OK:-无}"
          echo "     内存：$(free -m 2>/dev/null | awk '/Mem:/{print "总"$2"MB 可用"$7"MB"}')；/dev/shm：$(df -Pk /dev/shm 2>/dev/null | awk 'NR==2{print int($4/1024)"MB"}')"
          echo "     后果：驱动能加载，插卡却卡在 'Direct firmware load failed'，永远不出 wlan0。"
          printf '%s\n' "$FW_FAIL" > /tmp/.rk3188-fw-reason
          # 内层没有 $SUDO 这个变量（脚本是 set -u，引用即 unbound variable 退出），
          # 而 chroot 里本来就是 root。4.3.19 修。
          touch /tmp/.rk3188-wifi-firmware-missing
      fi
  fi

  # 网卡命名：systemd 默认按 MAC 生成 wlx44334c507ea1 这类名字。
  # 名字随卡片变，wpa_supplicant@<名字> 的实例名与 /etc/wpa_supplicant/<名字>.conf
  # 就跟着变，换卡/重插后不会自动重连。这里统一压成 wlan0。
  mkdir -p "$R/etc/udev/rules.d"
  cat > "$R/etc/udev/rules.d/99-wlan0.rules" <<'EOF'
# 所有无线网卡（USB 卡几乎都是 wl 开头）统一命名 wlan0，
# 不让 systemd 按 MAC 起 wlxXXXXXXXXXXXX 这种名字。
# 名字固定 = /etc/wpa_supplicant/wpa_supplicant-wlan0.conf 恒定有效 = 开机自动重连。
ACTION=="add", SUBSYSTEM=="net", KERNEL=="wl*", NAME="wlan0"
EOF

if [ "$NET_STACK" = "networkd" ]; then
  # DHCP：链路由 wpa_supplicant 拉起，地址由 networkd 要（与有线同一套机制）
  mkdir -p "$R/etc/systemd/network" "$R/etc/wpa_supplicant"
  cat > "$R/etc/systemd/network/25-wlan.network" <<'EOF'
[Match]
Name=wl*

[Network]
DHCP=yes

[Link]
# 4.3.16：无线网卡不参与"开机等网络就绪"的判定。
# 这块板的 WiFi 是 USB 卡，没插卡 / 没连热点时 wlan0 恒为 no-carrier，
# systemd-networkd-wait-online 会把它的 DHCP 当"还没就绪"，一路等到 120 秒超时，
# 实测开机被拖成 2 分 12 秒（blame: 2min 252ms）。
# 20-wired.network 早就设了同一项，唯独这里漏了 —— 补上后开机回到 10 秒级。
# 效应：network-online.target 不再等无线；有线 DHCP 照常后台完成，
#       需要上网的服务本来就只监听端口，不等这一下。
RequiredForOnline=no
EOF

  cat > "$SH/wifi-connect.sh" <<'EOF'
#!/bin/sh
# 由 build_rootfs.sh 生成：连一个 WPA2-PSK 无线网络，并把配置留下来给下次开机用
# 用法：wifi-connect.sh <SSID> <密码> [网卡名]
#   网卡名可以省略：优先 wlan0，否则取插着的第一张无线卡，并尽量把它改名成 wlan0
set -u

SSID="${1:-}"
PSK="${2:-}"
WANT="${3:-}"

if [ -z "$SSID" ] || [ -z "$PSK" ]; then
    echo "用法: wifi-connect.sh <SSID> <密码> [网卡名]"
    echo "  网卡名可省略，脚本自动挑（优先 wlan0）"
    echo "  例: wifi-connect.sh \"MyWiFi\" 'passw0rd'"
    exit 2
fi

# ---- 选网卡 ----
IFACE=""
if [ -n "$WANT" ]; then
    if [ -e "/sys/class/net/$WANT" ]; then IFACE="$WANT"; else
        echo "没有 $WANT，现有接口：$(ls /sys/class/net | tr '\n' ' ')"; exit 1
    fi
elif [ -e /sys/class/net/wlan0 ]; then
    IFACE=wlan0
else
    for d in /sys/class/net/wl*; do
        [ -e "$d" ] || continue
        IFACE="${d##*/}"
        break
    done
fi
if [ -z "$IFACE" ]; then
    echo "没找到无线网卡。"
    echo "  识别情况: lsusb | grep -i -E 'realtek|ralink|mediatek|atheros'"
    echo "  驱动/固件: dmesg | grep -i -E 'firmware|rtw|rtl8|mt76' | tail -15"
    echo "  现有接口: $(ls /sys/class/net | tr '\n' ' ')"
    exit 1
fi
echo "网卡: $IFACE"

# ---- 名字不是 wlan0 就改过来 ----
# 固件的 udev 规则（/etc/udev/rules.d/99-wlan0.rules）在枚举时就命名 wlan0；
# 这里是兜底，处理"规则没生效"或"镜像更老"的情况。
if [ "$IFACE" != "wlan0" ] && [ ! -e /sys/class/net/wlan0 ]; then
    systemctl stop "wpa_supplicant@$IFACE" 2>/dev/null || true
    ip link set dev "$IFACE" down 2>/dev/null || true
    if ip link set dev "$IFACE" name wlan0 2>/dev/null; then
        echo "已把 $IFACE 改名为 wlan0"
        IFACE=wlan0
    else
        echo "改名失败，继续用 $IFACE（配置会跟着这个名字走）"
    fi
fi

ip link set dev "$IFACE" up 2>/dev/null || true
rfkill unblock wifi 2>/dev/null || true

# 旧名字留下的实例先停掉，免得两个 wpa_supplicant 抢同一张卡
for u in /etc/systemd/system/multi-user.target.wants/wpa_supplicant@*.service; do
    [ -e "$u" ] || continue
    b="${u##*/}"
    [ "$b" = "wpa_supplicant@${IFACE}.service" ] && continue
    systemctl disable --now "$b" 2>/dev/null || true
done

# ---- 写配置 ----
# 正常情况下用 wpa_passphrase 生成 PBKDF2 出来的 psk（64 位十六进制），
# 并把它的 "#psk=明文" 注释行删掉 —— 那行等于把密码写在文件里。
CONF="/etc/wpa_supplicant/wpa_supplicant-$IFACE.conf"
ESC=$(printf '%s' "$SSID" | sed 's/[\\"]/\\&/g')
PESC=$(printf '%s' "$PSK"  | sed 's/[\\"]/\\&/g')
CAN_HASH=yes
case "$SSID" in *\"*|*\\*) CAN_HASH=no ;; esac     # SSID 带引号/反斜杠时 PBKDF2 会算错，改用明文 psk

umask 077
{
    echo "country=CN"
    echo "ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev"
    echo "update_config=1"
    echo
    if [ "$CAN_HASH" = yes ] && command -v wpa_passphrase >/dev/null 2>&1; then
        wpa_passphrase "$SSID" "$PSK" \
            | grep -v '^[[:space:]]*#psk=' \
            | sed 's|^}$|\tkey_mgmt=WPA-PSK\n\tscan_ssid=1\n}|'
    else
        printf 'network={\n\tssid="%s"\n\tpsk="%s"\n\tkey_mgmt=WPA-PSK\n\tscan_ssid=1\n}\n' "$ESC" "$PESC"
    fi
} > "$CONF"
chmod 600 "$CONF"

systemctl enable "wpa_supplicant@$IFACE" >/dev/null 2>&1 || true
systemctl restart "wpa_supplicant@$IFACE" || { echo "wpa_supplicant 起不来"; exit 1; }

i=0
while [ "$i" -lt 24 ]; do
    iw dev "$IFACE" link 2>/dev/null | grep -q "^Connected to" && break
    i=$((i+1)); sleep 0.5
done

if iw dev "$IFACE" link 2>/dev/null | grep -q "^Connected to"; then
    echo "已连接：$(iw dev "$IFACE" link | awk '/SSID:/{print $2}')"
    i=0
    while [ "$i" -lt 12 ]; do
        ip -4 addr show "$IFACE" | grep -q "inet " && break
        i=$((i+1)); sleep 1
    done
    ip -4 addr show "$IFACE" | sed 's/^/  /'
    echo
    echo "配置已写入 $CONF（仅 root 可读），并已 enable wpa_supplicant@$IFACE —— 重启会自动连。"
    echo "重刷固件会丢这份配置，先备份它；换别的无线网卡也能直接沿用（名字固定是 wlan0）。"
else
    echo "没连上。常见原因：密码错、热点是 WPA3-only、5G 信道超出法规域、信号太弱。"
    echo "  扫一下能看到什么: iw dev $IFACE scan | grep SSID"
    echo "  看握手失败原因: journalctl -u wpa_supplicant@$IFACE -n 30 --no-pager"
    exit 1
fi
EOF

  chmod 0755 "$SH/wifi-connect.sh"
  echo "  → wifi-connect.sh 已就位（连网：wifi-connect.sh <SSID> <密码>）"
else
  # ---- NetworkManager 分支（4.3.19）----
  # NM 接管无线时不需要 25-wlan.network（那是 networkd 的配置），也不需要
  # wpa_supplicant@ 实例：NM 自己会拉起一套 wpa_supplicant。这里如果还去 enable
  # wpa_supplicant@wlan0，就是两套进程抢同一张卡 —— 现场表现是"能扫到、连不上、
  # 或者连上几十秒又掉"，而且两边日志各说各话，很难查。
  #
  # 连网脚本换成 nmcli 版：连上的配置由 NM 落盘，和 CWNAS 的 WiFi 页面是同一份，
  # 命令行连完之后，那个页面里也能看到、也能改。
  cat > "$SH/wifi-connect.sh" <<'EOF'
#!/bin/sh
# 由 build_rootfs.sh 生成（4.3.19 NetworkManager 版）：连一个 WPA2-PSK 无线网络
# 用法：wifi-connect.sh <SSID> <密码> [网卡名]
# 与 CWNAS 的 WiFi 页面写的是同一份 NM 配置：这里连上，页面里能看到也能改。
set -u

SSID="${1:-}"
PSK="${2:-}"
WANT="${3:-}"

if [ -z "$SSID" ] || [ -z "$PSK" ]; then
    echo "用法: wifi-connect.sh <SSID> <密码> [网卡名]"
    echo "  例: wifi-connect.sh \"MyWiFi\" 'passw0rd'"
    exit 2
fi

command -v nmcli >/dev/null 2>&1 || { echo "没有 nmcli —— 这不是 NetworkManager 版的系统"; exit 1; }

# ---- 选网卡 ----
IFACE=""
if [ -n "$WANT" ]; then
    [ -e "/sys/class/net/$WANT" ] && IFACE="$WANT"
elif [ -e /sys/class/net/wlan0 ]; then
    IFACE=wlan0
else
    for d in /sys/class/net/wl*; do
        [ -e "$d" ] || continue
        IFACE="${d##*/}"; break
    done
fi
if [ -z "$IFACE" ]; then
    echo "没找到无线网卡。"
    echo "  nmcli device status        看 NM 认不认得这张卡"
    echo "  dmesg | grep -i -E 'firmware|rtw|rtl8|mt76' | tail -15"
    echo "  现有接口: $(ls /sys/class/net | tr '\n' ' ')"
    exit 1
fi
echo "网卡: $IFACE"

rfkill unblock wifi 2>/dev/null || true
nmcli radio wifi on >/dev/null 2>&1 || true
# 新插的卡有时被 NM 标成 unmanaged（比如刚被 udev 改过名），先强制接管
nmcli device set "$IFACE" managed yes >/dev/null 2>&1 || true

# 同名旧配置先删，否则 nmcli 报 "connection already exists"
if nmcli -t -f NAME connection show 2>/dev/null | grep -qx "$SSID"; then
    nmcli connection delete "$SSID" >/dev/null 2>&1 || true
fi

nmcli --wait 60 device wifi connect "$SSID" password "$PSK" ifname "$IFACE" || {
    echo "连接失败。常见原因：密码错、热点是 WPA3-only、超出法规域、信号太弱。"
    echo "  扫一下: nmcli device wifi list"
    echo "  看原因: journalctl -u NetworkManager -n 30 --no-pager"
    exit 1
}

i=0
while [ "$i" -lt 20 ]; do
    nmcli -t -f IP4.ADDRESS device show "$IFACE" 2>/dev/null | grep -q ':' && break
    i=$((i+1)); sleep 1
done

echo
nmcli -f GENERAL.STATE,IP4.ADDRESS,GENERAL.CONNECTION device show "$IFACE" 2>/dev/null | sed 's/^/  /'
echo
echo "配置已由 NetworkManager 保存（/etc/NetworkManager/system-connections/），重启自动连。"
echo "CWNAS 的 WiFi 页面改的就是同一份配置，两边不会打架。"
EOF
  chmod 0755 "$SH/wifi-connect.sh"
  echo "  → wifi-connect.sh 已就位（nmcli 版：wifi-connect.sh <SSID> <密码>）"
fi
else
  echo "  → 未勾选，跳过（只有有线网络）"
fi

echo "===== 3. Mali-400 用户态（INSTALL_MESA=${INSTALL_MESA}）====="
# 内核 lima 只给 /dev/dri/renderD128，真正画图要靠 Mesa 的 lima_dri.so，
# armhf 的 libgl1-mesa-dri 里已经带着（与 armada-drm_dri 同一硬链接）。
case "$INSTALL_MESA" in
  yes|YES|true|TRUE|1)
    # 逐个装：apt-get 一次传多个包名时，只要有一个包里没有（kmscube 在部分
    # 快照/发行版组合里就没有），整条命令会回滚成"一个都没装"，逐个装才不会连坐。
    for p in libgl1-mesa-dri libegl1 libegl-mesa0 libgles2 libgbm1 mesa-utils; do
      run apt-get install -y -qq --no-install-recommends "$p" || echo "  ⚠️ $p 没装上"
    done
    # kmscube 是"lima 真能出图"的唯一现场判据，必须烘进镜像（板上 apt 会卡）
    run apt-get install -y -qq --no-install-recommends kmscube || \
      echo "  ⚠️ kmscube 没装进去（源里没有这个包）"
    ;;
  *) echo "  → 跳过（mali400 开关关）" ;;
esac

echo "===== 3b. Debian 精简（对齐 Ubuntu Base 的精简程度）====="
# Ubuntu Base 是官方裁过的：没有 ifupdown（自带 netplan 也不装）、没有 cron、
# 没有 rsyslog、没有 man-db。Debian 的 LXC 基础包是"完整发行版"裁出来的，
# 这些常驻件全在，开机就要吃内存和 IO，还会跟 networkd 抢网卡配置。
# 这里按发行版把多出来的卸掉 —— 目标不是"更狠"，而是让 Debian 的起步状态
# 跟 v8 那版 Ubuntu 一样干净，后面 5~19 段的全套调优才对得上同样的基线。
if [ "$DISTRO" = "debian" ]; then
  # 完整版 vim + vim-runtime 是 LXC 基础包自带的，光 /usr/share/vim/vim90 就 40MB；
  # 本项目用的编辑器是 vim-tiny（PKGS_TOOLS 里已装，提供 /usr/bin/vi）。
  # 卸完整版之前必须先确认 tiny 在位，否则 /usr/bin/vi 会直接断掉。
  PURGE_EXTRA=""
  if [ "$DRY" = "1" ]; then
    PURGE_EXTRA="vim vim-runtime"
    echo "  [dry] vim-tiny 在位则 purge vim vim-runtime"
  elif dpkg-query -W -f='${Status}' vim-tiny 2>/dev/null | grep -q "install ok installed"; then
    PURGE_EXTRA="vim vim-runtime"
  else
    echo "  ⚠️ vim-tiny 不在，保留完整 vim（否则 /usr/bin/vi 会断）"
  fi

  for p in ifupdown cron rsyslog logrotate man-db manpages apt-listchanges $PURGE_EXTRA; do
    if [ "$DRY" = "1" ]; then
      echo "  [dry] 若已安装则 apt-get purge $p"
      continue
    fi
    # 只有真的装了才卸：dpkg-query 报 installed 才动手，避免 apt 报"没有这个包"
    if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed"; then
      run apt-get purge -y -qq "$p" || echo "  ⚠️ $p 卸不掉，保留"
    fi
  done
  # 卸包留下的孤儿依赖连配置一起清（--purge），省几十 MB
  run apt-get autoremove -y -qq --purge || true

  if [ "$DRY" = "1" ]; then
    echo "  [dry] vim 卸掉后把 /usr/bin/vi 指回 vim.tiny；删文档 html/examples"
  else
    # 路径前缀 $R：chroot 里为空（即 /usr/...），本地 TARGET_DIR 自检时指向临时根，
    # 不会误删宿主机的 /usr/share
    # vim 卸掉后 alternatives 可能一时没有 vi（vim 是 priority 更高的那项），补一手
    if [ -x "$R/usr/bin/vim.tiny" ] && [ ! -e "$R/usr/bin/vi" ]; then
      ln -sf vim.tiny "$R/usr/bin/vi"
      echo "  → /usr/bin/vi 指回 vim.tiny"
    fi

    # 语言数据（/usr/share/locale 与 /usr/share/i18n）不在这一段做：
    # 4.3.18 起改由 3c 段统一处理，Ubuntu 与 Debian 走同一套规则。

    # 文档里的 html 手册与示例代码，设备上永远打不开
    rm -rf "$R"/usr/share/doc/*/html "$R"/usr/share/doc/*/examples 2>/dev/null || true
  fi

  echo "  Debian 精简完成"
else
  echo "  → Ubuntu Base 本就不带这些，跳过"
fi

echo "===== 3c. 语言：只保留中文与英文 ====="
# 4.3.17 及以前：locales 包装了，但 locale-gen 一次都没跑过 —— 系统里只有 C/POSIX。
# 表现为 ls 看中文文件名是一串问号、图形/Tk 程序报 "locale not supported"、
# 中文输入法起不来。4.3.18 起生成 en_US.UTF-8 与 zh_CN.UTF-8 两个，其余全删。
#
# 顺序很关键：locale-gen 要读 /usr/share/i18n/locales 里的源文件，
# 所以必须先生成、后删源；反过来会把 locale 生成成半截。
if [ "$DRY" = "1" ]; then
  echo "  [dry] 写 /etc/locale.gen（en_US.UTF-8 / zh_CN.UTF-8 两行）→ 跑 locale-gen"
  echo "  [dry] /etc/default/locale 与 /etc/environment 写 LANG=zh_CN.UTF-8（默认中文）"
  echo "  [dry] 删 /usr/share/locale 里除 en*/zh_CN 之外的目录"
  echo "  [dry] 删 /usr/share/i18n/locales 里除 en_US/zh_CN/骨架表之外的源"
else
  mkdir -p "$E/default"
  cat > "$E/locale.gen" <<'EOF'
# 只保留中文与英文（由 build_rootfs.sh 生成，手改会被下次构建覆盖）
en_US.UTF-8 UTF-8
zh_CN.UTF-8 UTF-8
EOF
  if [ -x "$R/usr/sbin/locale-gen" ] || [ -x "$R/usr/bin/locale-gen" ]; then
    # 别信它的退出码：locale-gen 内部是 localedef ... || : ，失败了照样打印 done、返回 0。
    # 所以这里只看产物。
    run locale-gen >/dev/null 2>&1 || true
    if [ -s "$R/usr/lib/locale/en_US.utf8/LC_CTYPE" ] && [ -s "$R/usr/lib/locale/zh_CN.utf8/LC_CTYPE" ]; then
      echo "  → 已生成 en_US.UTF-8 / zh_CN.UTF-8"
    else
      echo "  ⚠️ locale-gen 没产出（qemu 下 localedef 常静默失败），交给外层用构建机生成"
    fi
  else
    echo "  ⚠️ 镜像里没有 locale-gen（locales 包没装上），交给外层用构建机生成"
  fi
  # 兜底：locale-gen 在 qemu 下可能半途失败，这里按名字再点一次。
  # 注意 --no-archive：不带这个参数，localedef 会把结果写进单个
  # /usr/lib/locale/locale-archive 文件，而不是 /usr/lib/locale/<名>.utf8 目录，
  # 审计按目录查就会判"没生成"（4.3.18 第一版就是这么挂的）。
  for L in en_US zh_CN; do
    if [ ! -d "$R/usr/lib/locale/${L}.utf8" ] && [ -x "$R/usr/bin/localedef" ]; then
      run localedef --no-archive -i "$L" -f UTF-8 "${L}.UTF-8" \
        || echo "  ⚠️ localedef ${L} 兜底也失败"
    fi
  done
  # 归档文件不要：占 6MB 且和目录版重复
  rm -f "$R/usr/lib/locale/locale-archive"
  # 默认语言是中文（4.3.18 起）。英文照常生成，只是不当默认 —— 需要英文时
  # 用户在会话里 export LANG=en_US.UTF-8 即可，两个 locale 都在。
  cat > "$E/default/locale" <<'EOF'
LANG=zh_CN.UTF-8
EOF
  # /etc/environment 里第 12 段已经写了 MALLOC_ARENA_MAX，这里只能追加，不能覆盖
  grep -q '^LANG=' "$E/environment" 2>/dev/null || echo 'LANG=zh_CN.UTF-8' >> "$E/environment"

  # 译文目录：只留英文与简体中文。en_GB 保留（少数程序把英文词条放在这里），
  # zh_TW / zh_HK / ja / ko / de / fr / ru ... 一律删。
  LOC_KEPT=0
  LOC_DEL=0
  for d in "$R"/usr/share/locale/*/; do
    [ -d "$d" ] || continue
    case "$(basename "$d")" in
      en|en_*|zh_CN|zh_Hans|C|POSIX) LOC_KEPT=$((LOC_KEPT + 1)); continue ;;
    esac
    rm -rf "$d"
    LOC_DEL=$((LOC_DEL + 1))
  done
  echo "  → /usr/share/locale：保留 ${LOC_KEPT} 个（en*/zh_CN），删除 ${LOC_DEL} 个"

  # locales 源定义只在板上跑 localedef 时才用。留 en_US / zh_CN 两套源
  # 加它们 include 的骨架表（i18n、iso14651_t1*、translit_*），其余删。
  if [ -d "$R/usr/share/i18n/locales" ]; then
    for f in "$R"/usr/share/i18n/locales/*; do
      [ -f "$f" ] || continue
      case "$(basename "$f")" in
        en_US|zh_CN|i18n|iso14651_t1|iso14651_t1_common|translit_*) ;;
        *) rm -f "$f" ;;
      esac
    done
  fi
  # charmaps 只有 localedef 编译时用，4MB 全删
  rm -rf "$R/usr/share/i18n/charmaps"
  echo "  → /usr/share/i18n：只留 en_US / zh_CN 源与骨架表"
fi

# 基础镜像自带的 /root/.ssh：Debian 的 LXC 包里就有一个（里面可能带构建方的公钥）。
# 无人值守设备不需要 root 的公钥入口 —— 留着是后门，删掉。审计段要求 /root 只有
# .bashrc/.profile/.bash_logout 三个骨架文件，这里不删后面必报「/root 非标准」。
if [ -e "$R/root/.ssh" ]; then
  echo "  → 删除基础镜像自带的 /root/.ssh（避免陌生公钥留在机器上）"
  run rm -rf "$R/root/.ssh"
fi

echo "===== 4. 串口与登录 ====="
# 注意：干跑时不能写成 `printf ... | run chpasswd`。dry 的 run 只回显、不读 stdin，
# printf 一写就 EPIPE（SIGPIPE 141），加上 set -o pipefail 会把整个干跑打断。
if [ "$DRY" = "1" ]; then
  echo "  [dry] chpasswd（root 密码 ${ROOT_PASSWORD}）"
else
  printf 'root:%s\n' "$ROOT_PASSWORD" | chpasswd
fi
# 物理 TTL 接 UART2（0x20064000），主线叫 ttyS2
run systemctl enable serial-getty@ttyS2.service
run systemctl enable getty@tty1.service
ln -sf /usr/share/zoneinfo/"$TIMEZONE" "$E/localtime" 2>/dev/null || true
# /etc/timezone 是 Debian/Ubuntu 系的"文本版时区"，timedatectl、dpkg-reconfigure
# 和一部分第三方脚本读的是它（只写 localtime 软链，`cat /etc/timezone` 会是空的）。
echo "$TIMEZONE" > "$E/timezone"

echo "===== 5. 网络（NET_STACK=${NET_STACK}）====="
mkdir -p "$R/etc/systemd/network"
# Debian 的 LXC 基础包里常带 ifupdown（networking.service）。两套网管同时上会各自
# 配一遍 eth0，DHCP 抢地址还会互相打断。有就关掉，没有就算了。两种栈共用这一段。
if [ -e "$R/lib/systemd/system/networking.service" ] || \
   [ -e "$R/usr/lib/systemd/system/networking.service" ]; then
  echo "  → 关掉 ifupdown 的 networking.service"
  run systemctl disable networking.service >/dev/null 2>&1 || true
  run systemctl mask    networking.service >/dev/null 2>&1 || true
fi
# 不用 systemd-resolved（理由见第 2 段）。它要是本来就装着并 enable 了，
# /etc/resolv.conf 可能被指到它的 stub，而它一旦不起 DNS 就全断 —— 直接 mask 掉。
for _u in systemd-resolved.service; do
  if [ -e "$R/lib/systemd/system/$_u" ] || [ -e "$R/usr/lib/systemd/system/$_u" ]; then
    run systemctl mask "$_u" >/dev/null 2>&1 || true
    echo "  → mask $_u（DNS 不交给 resolved）"
  fi
done
rm -rf "$R/etc/systemd/resolved.conf.d" 2>/dev/null || true

# =============================================================================
# 4.3.19 分叉：网络到底由谁管
#   networkd       —— 4.3.18 原样：一个进程同时管有线与无线（走 .network 文件）。
#                     内存最省，但只会调 NetworkManager 的上层应用（CWNAS 的 WiFi
#                     设置页）拿不到 NM 的 D-Bus 名字，一点按钮就 500。
#   networkmanager —— 按 Armbian 带界面镜像的做法：NM 同时管有线和无线。
#                     CWNAS 的 WiFi 页面立刻可用，代价是多一个常驻进程。
# 两条路只在这里分，后面的 eth0 自愈、RTC、看门狗等段落完全共用。
# =============================================================================
if [ "$NET_STACK" = "networkmanager" ]; then
# ---------------------------------------------------------------- NetworkManager
echo "  → 网络管理：NetworkManager（有线 + 无线都归它管）"
# 为什么换成它：上层应用（CWNAS）只认 D-Bus 上的 org.freedesktop.NetworkManager，
# NM 不在就报 "The name org.freedesktop.NetworkManager was not provided by any
# .service files"，http 500。想让它能用，就只能让 NM 来管这两张网卡。
# 装包：--no-install-recommends。理由有实测依据 ——
#   jammy 的 network-manager 把 wpasupplicant、dnsmasq-base、modemmanager、ppp
#   全放在 Recommends 里，带上就是一整包 "桌面发行版"；而 wpasupplicant 这个真正
#   需要的，由第 2b 段按 WITH_WIFI 单独装。
#   Depends 里跑不掉的是 polkitd / dbus / udev（jammy 还要 isc-dhcp-client）。
for p in network-manager; do
  run apt-get install -y -qq --no-install-recommends "$p" \
    || { echo "❌ network-manager 装不上：WiFi 设置页会继续 500"; exit 1; }
done
# NM 认不认得出无线设备，取决于 wpasupplicant 在不在（NM 靠它拿 scan/assoc 能力）。
# jammy / bookworm 都只把 wpasupplicant 放在 Recommends 里，--no-install-recommends
# 一定漏掉；而第 2b 段只在 WITH_WIFI=yes 时装它。因此 NM 档无条件补装一次 ——
# 少了它 CWNAS 的 WiFi 页面依旧点不动（NM 报 "Wi-Fi is disabled"），白换一套栈。
if [ "$WITH_WIFI" != "yes" ]; then
  run apt-get install -y -qq --no-install-recommends wpasupplicant \
    || echo "  ⚠️ wpasupplicant 没装上：NM 可能认不出无线设备（有线不受影响）"
fi

# 发行版自带的 drop-in 有三处会跟我们抢，全部删掉：
#   ① /usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf（Ubuntu 才有）
#        [keyfile] unmanaged-devices=*,except:type:wifi,except:type:gsm,except:type:cdma
#      意思是"NM 只许管无线，有线别碰" —— 这正是 Ubuntu 桌面/服务器把 eth0 交给
#      netplan + networkd 的前提。我们要 NM 管 eth0，这一行必须消失，否则
#      eth0 永远是 unmanaged，插网线也没反应。
#   ② /usr/lib/NetworkManager/conf.d/10-dns-resolved.conf（Ubuntu 才有）
#        [main] dns=systemd-resolved
#      本项目不装 systemd-resolved，照它配等于 DNS 没人写。
#   ③ /etc/NetworkManager/conf.d/default-wifi-powersave-on.conf（两版都有）
#        [connection] wifi.powersave = 3
#      省电模式。USB 小卡上典型症状是"连着几十秒掉一次"，而且掉线时 NM 日志
#      只有一行 disconnected，很容易误判成驱动问题。
# 为什么不"再写一个 conf.d 文件去覆盖"：conf.d 是按文件名排序读的，
# "default-..." 排在 "99-..." 之后，反而会把我们的设置盖回去。
rm -f "$R/usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf" \
      "$R/usr/lib/NetworkManager/conf.d/10-dns-resolved.conf" \
      "$R/etc/NetworkManager/conf.d/default-wifi-powersave-on.conf" 2>/dev/null || true

mkdir -p "$R/etc/NetworkManager/system-connections" "$R/etc/NetworkManager/dispatcher.d"
# 目录也按 NM 自己的口径收紧：发行版装上时是 drwx------（700），这里 mkdir 默认 755，
# NM 会在日志里念一句 "has incorrect permissions"，虽然还能用，但没必要留这条噪音。
chmod 700 "$R/etc/NetworkManager/system-connections"
cat > "$R/etc/NetworkManager/NetworkManager.conf" <<'EOF'
# 由 build_rootfs.sh 生成（4.3.19，NET_STACK=networkmanager）。手改会被下次构建覆盖。
[main]
# 只留 keyfile：发行版默认是 plugins=ifupdown,keyfile，而 ifupdown 已被我们卸掉，
# 留着它每次启动都打一条 "ifupdown: plugin not loaded"，纯噪音。
plugins=keyfile
# DNS 由 NM 自己写 /etc/resolv.conf。我们是普通文件，不是 systemd-resolved 的符号链接
# （构建审计也按这个口径查）。绝不能写 systemd-resolved —— 那个包刻意不装。
dns=default
rc-manager=file

[connectivity]
# 不连 connectivity-check.ubuntu.com 探测"能不能上网"：本机常年内网，
# 探测必然失败，每 300 秒白跑一次流量，GUI 还一直显示"受限连接"。
enabled=false

[device]
# 不随机化扫描 MAC：这张卡的 MAC 由设备树和 udev 规则决定，随机化只会让
# 路由器每次扫描都把它当新设备。
wifi.scan-rand-mac-address=no

[connection]
# 关无线省电（3=开 2=关）。见上面 第③条。
wifi.powersave = 2
EOF

# 有线写成固定 keyfile，不让 NM 首次启动去"猜" eth0 该怎么配：
# 猜错（比如只生成一条 link-local）在无人值守的盒子上等于没网，而盒子没键盘，
# 只能接串口救。DHCP + autoconnect 是这里唯一稳妥的选择。
# 权限必须是 600：NM 拒绝加载 group/other 可读的 keyfile（会打 "insufficient
# file permissions" 并跳过这个连接，症状就是"有线配了却不生效"）。
cat > "$R/etc/NetworkManager/system-connections/eth0-dhcp.nmconnection" <<'EOF'
[connection]
id=eth0-dhcp
uuid=e0d0c8a4-3188-4c0e-9d3f-1a2b3c4d5e6f
type=ethernet
interface-name=eth0
autoconnect=true
autoconnect-priority=100

[ipv4]
method=auto

[ipv6]
method=auto
EOF
chmod 600 "$R/etc/NetworkManager/system-connections/eth0-dhcp.nmconnection"

# DHCP 没下发 DNS 时（纯内网、路由器不给 DNS 都很常见），NM 写出来的 resolv.conf
# 里一个 nameserver 都没有 —— 网是通的，域名全解析不了。
# 用 NM 自己的 dispatcher 补一手：链路 up 之后发现没有 nameserver 就落公共 DNS。
# 注意：networkd 那套的 dns-sync.timer 在 NM 模式下必须不装 —— 它读的是
# /run/systemd/netif/links（NM 不写那里），留着只会每 30 秒把 NM 写好的 DNS 覆盖掉。
cat > "$R/etc/NetworkManager/dispatcher.d/90-rk3188-dns-fallback" <<'EOF'
#!/bin/sh
# 由 build_rootfs.sh 生成：DHCP 没给 DNS 时补公共 DNS
# $1 = 接口名，$2 = 动作（up / dhcp4-change / vpn-up ...）
case "${2:-}" in
  up|dhcp4-change|dhcp6-change|vpn-up|connectivity-change) ;;
  *) exit 0 ;;
esac
[ -f /etc/resolv.conf ] || exit 0
grep -q '^[[:space:]]*nameserver' /etc/resolv.conf 2>/dev/null && exit 0
logger -t rk3188-net "DHCP 没下发 DNS，补公共 DNS（接口 ${1:-?}）" 2>/dev/null || true
{
  echo "# rk3188: DHCP 没下发 DNS，用公共 DNS 兜底"
  echo "nameserver 223.5.5.5"
  echo "nameserver 119.29.29.29"
  echo "options timeout:2 attempts:2"
} >> /etc/resolv.conf
exit 0
EOF
# NM 只执行 root 所有、且 group/other 不可写的 dispatcher 脚本，
# 权限不对会静默跳过（日志里只有一句 "ignoring script"）。
chmod 0755 "$R/etc/NetworkManager/dispatcher.d/90-rk3188-dns-fallback"
chown root:root "$R/etc/NetworkManager/dispatcher.d/90-rk3188-dns-fallback" 2>/dev/null || true

# 开机顺序与"等网络就绪"：
# NetworkManager.service 的 [Install] 段带 Also=NetworkManager-wait-online.service，
# 所以 systemctl enable 会把 wait-online 一起 enable。那个单元是"启动时死等网络就绪"，
# 本板 WiFi 是 USB 卡，没插卡就恒不就绪 —— 与 4.3.14 那次"开机 2 分 12 秒"是同一个坑
# （当时是 networkd 的 wait-online 死等 wlan0）。Armbian 的 net-network-manager
# 扩展也是这么处理的：enable NM，同时把 wait-online 关掉。
run systemctl enable NetworkManager.service
run systemctl mask   NetworkManager-wait-online.service >/dev/null 2>&1 || true
rm -f "$R/etc/systemd/system/network-online.target.wants/NetworkManager-wait-online.service" 2>/dev/null || true

# networkd 彻底让位：不仅不 enable，还要 mask 掉三件套。
# 只"不 enable"是不够的 —— systemd-networkd.socket 会被 socket 激活重新拉起，
# 一插网线它就去配一遍，和 NM 抢同一张卡。
for _u in systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service; do
  run systemctl mask "$_u" >/dev/null 2>&1 || true
done

# enable 的兜底：chroot 里 systemctl 偶尔因为 dbus 没跑而 enable 失败，
# 手工补 symlink，保证开机一定起得来（与本脚本其它服务的做法一致）。
mkdir -p "$R/etc/systemd/system/multi-user.target.wants"
ln -sfn /lib/systemd/system/NetworkManager.service \
        "$R/etc/systemd/system/multi-user.target.wants/NetworkManager.service"
ln -sfn /lib/systemd/system/NetworkManager-dispatcher.service \
        "$R/etc/systemd/system/multi-user.target.wants/NetworkManager-dispatcher.service"

# dbus：NM 的 service 是 Type=dbus（BusName=org.freedesktop.NetworkManager），
# 起来第一件事就是连系统总线。基础镜像是 LXC/OCI 风格 tarball，dbus.socket 常常
# 没被 enable（CI 的审计就是这么报出来的），那就没人拉起总线 —— NM 直接 failed，
# 一台没键盘的盒子等于彻底没网。所以这里显式 enable，并手补两处软链兜底。
run systemctl enable dbus.socket >/dev/null 2>&1 || true
run systemctl enable dbus.service >/dev/null 2>&1 || true
mkdir -p "$R/etc/systemd/system/sockets.target.wants" "$R/etc/systemd/system/multi-user.target.wants"
ln -sfn /lib/systemd/system/dbus.socket \
        "$R/etc/systemd/system/sockets.target.wants/dbus.socket"
if [ -e "$R/lib/systemd/system/dbus.service" ]; then
  ln -sfn /lib/systemd/system/dbus.service \
          "$R/etc/systemd/system/multi-user.target.wants/dbus.service"
fi

echo "  → NetworkManager 已 enable，NetworkManager-wait-online / networkd 三件套已 mask"
echo "  → eth0 用 keyfile（DHCP + autoconnect，priority 100）；无线交给 NM"
echo "  → DNS 由 NM 写 resolv.conf，DHCP 不给 DNS 时由 dispatcher 兜底"
echo "  → dbus.socket / dbus.service 已 enable（NM 是 Type=dbus，没总线起不来）"

else
# ---------------------------------------------------------------- systemd-networkd（4.3.18 原样）
echo "  → 网络管理：systemd-networkd（4.3.18 原样，有线+无线同一个进程）"
mkdir -p "$R/etc/systemd/network"
cat > "$R/etc/systemd/network/20-wired.network" <<'EOF'
[Match]
Name=eth0

[Network]
DHCP=yes

[Link]
# 载波迟迟起不来时不要阻塞开机。
# 默认 systemd-networkd-wait-online 会一直等这个口"online"，
# 等不到就干耗 120 秒，开机过程整个被拖住；RTL8201F 上电后自协商
# 偶尔要几秒到十几秒，这段等待毫无意义。
RequiredForOnline=no

[DHCPv4]
# 明确要 DHCP 下发的 DNS：networkd 会把它记进 /run/systemd/netif/links/<idx> 的 DNS= 行
UseDNS=yes
EOF
run systemctl enable systemd-networkd.service

# ---- DNS 落地：把 DHCP 下发的 DNS 写进 /etc/resolv.conf ----
# 归档基线（-开关版）就是这么干的：自己跑 dhclient、成功就保留它写的 nameserver，
# 失败才落公共 DNS。这里换成 systemd-networkd 的等价物 —— 不去抢地址分配，
# 只读它已经拿到的结果（/run/systemd/netif/links/<idx> 的 DNS= 行，空格分隔）。
cat > "$SH/dns-sync.sh" <<'EOF'
#!/bin/sh
# 把 systemd-networkd 从 DHCP 学到的 DNS 同步进 /etc/resolv.conf。
# 为什么需要它：jammy 没有独立的 systemd-resolved 包，resolved 的文件又被
# ubuntu-base 裁掉了；而 networkd 自己不写 /etc/resolv.conf（它只会把 DNS
# 通过 D-Bus 交给 resolved）。没有这一步，DHCP 下发的 DNS 就落不了地，
# 内网域名（xxx.lan、路由器管理页）解析不了，只剩写死的公共 DNS 可用。
# 内容没变就不动文件 —— eMMC 写一次少一次。
PUB1=223.5.5.5
PUB2=119.29.29.29
OUT=/etc/resolv.conf
TMP=/etc/.resolv.conf.dns-sync

list=""
for f in /run/systemd/netif/links/*; do
  [ -f "$f" ] || continue
  for ip in $(sed -n 's/^DNS=//p' "$f" 2>/dev/null); do
    case " $list " in *" $ip "*) continue ;; esac
    list="$list $ip"
  done
done

{
  if [ -n "$list" ]; then
    echo "# dns-sync: DHCP 下发的 DNS（由 systemd-networkd 提供）"
    for ip in $list; do echo "nameserver $ip"; done
  else
    echo "# dns-sync: 没拿到 DHCP DNS，用公共 DNS"
    echo "nameserver $PUB1"
    echo "nameserver $PUB2"
  fi
  echo "options timeout:2 attempts:2"
} > "$TMP" 2>/dev/null || exit 0

if [ -f "$OUT" ] && cmp -s "$TMP" "$OUT"; then
  rm -f "$TMP"
  exit 0
fi
mv -f "$TMP" "$OUT" 2>/dev/null || rm -f "$TMP"
exit 0
EOF
chmod +x "$SH/dns-sync.sh"

cat > "$S/rk3188-dns-sync.service" <<'EOF'
[Unit]
Description=rk3188 DNS 同步（DHCP 下发的 DNS 写进 /etc/resolv.conf）
After=systemd-networkd.service
Wants=systemd-networkd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/dns-sync.sh
EOF

cat > "$S/rk3188-dns-sync.timer" <<'EOF'
[Unit]
Description=定期把 DHCP 下发的 DNS 同步到 /etc/resolv.conf

[Timer]
OnBootSec=5s
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF

run systemctl enable rk3188-dns-sync.timer
echo "  → dns-sync 已就位（开机 5 秒后跑，之后每 30 秒一次；内容不变不写盘）"
fi   # ← NET_STACK 分叉到此结束，下面两种栈共用

# ---- eth0 开机自愈：极少数次开机网口没载波，复位一次链路 ----
# 现象：偶发几次开机后 eth0 一直是 NO-CARRIER，DHCP 根本没机会跑，等多久都没地址。
# 处置：开机 60 秒检查一次，没载波就把接口 down/up 一次（PHY 重新起始），再等 20 秒。
# 只在"真的动手"时写一行日志进 journald（journald 只存内存，见第 14 段），
# 不再往 /root 里记"每次开机状态"这种只有排查时才看的东西。
cat > "$SH/eth0-recover.sh" <<'EOF'
#!/bin/sh
# eth0 开机自愈：不改变任何网络配置，只在"没载波"时把网口复位一次
# NET_STACK=networkmanager 时这张卡归 NM 管，down/up 会让 NM 重新跑一遍 DHCP，
# 效果正是我们要的（NM 自己也会在 carrier 变化后重试），所以两栈共用同一份脚本。
IF=eth0
log() { logger -t rk3188-net "$*" 2>/dev/null || true; }
c=$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo x)
[ "$c" = "1" ] && exit 0
log "开机 60s 无载波，复位 $IF 一次"
ip link set $IF down 2>/dev/null
sleep 2
ip link set $IF up 2>/dev/null
sleep 20
c2=$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo x)
log "复位完成：carrier=$c2 state=$(cat /sys/class/net/$IF/operstate 2>/dev/null)"
exit 0
EOF
chmod +x "$SH/eth0-recover.sh"

# After/Wants 指向谁，取决于谁在管网卡：NM 模式下写 systemd-networkd 会变成
# "依赖一个被 mask 的单元"，systemd 会在日志里报 Failed to add dependency，
# 定时器也可能因此不触发。
if [ "$NET_STACK" = "networkmanager" ]; then
  NET_AFTER="NetworkManager.service"
else
  NET_AFTER="systemd-networkd.service"
fi
cat > "$S/eth0-recover.service" <<EOF
[Unit]
Description=eth0 无载波时复位一次链路
After=$NET_AFTER
Wants=$NET_AFTER

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eth0-recover.sh
TimeoutStartSec=180
EOF

cat > "$S/eth0-recover.timer" <<'EOF'
[Unit]
Description=开机 60 秒后检查一次 eth0 载波

[Timer]
OnBootSec=1min
AccuracySec=10s
Unit=eth0-recover.service

[Install]
WantedBy=timers.target
EOF
run systemctl enable eth0-recover.timer
echo "  → eth0 自愈已就位（开机 60 秒查一次载波，没载波才复位；依赖 $NET_AFTER）"

# ---- 硬件 RTC（AT8563S / hym8563 @ i2c1 0x51）：开机读、关机写 ----
# 实机 dmesg 把这事说得很清楚：
#   rk808-rtc rk808-rtc.2.auto: registered as rtc0
#   rk808-rtc rk808-rtc.2.auto: setting system clock to 2013-01-18T09:04:04 UTC
#   rtc-hym8563 1-0051: registered as rtc1
# 板上实际有**两颗** RTC：
#   · RK808 PMIC 自带的那颗，靠 VCC_RTC 域供电 —— 本板**没接纽扣电池**，
#     掉电归零，每次开机给 2013-01-18 这种出厂值；偏偏它抢到了 rtc0；
#   · AT8563S（hym8563），紧挨纽扣电池，掉电走时 —— 这才是真正该用的，排在 rtc1。
# 而 CONFIG_RTC_HCTOSYS_DEVICE="rtc0"，于是开机永远从"没电池的那颗"取时间，
# 拿到 2013，再被 systemd 的 clock-epoch（镜象构建日，10 月 12 日）往上顶一次，
# 表现就是"每次重启都回到 10 月 12 日"。
#
# RTC_DRV_RK808 已在 defconfig 里关掉（只剩 hym8563 一颗，它自然成为 rtc0）；
# 但为了不依赖"谁是 rtc0"这种探测顺序，这里仍按**名字**去找 hym8563。
cat > "$SH/rtc-hym8563.sh" <<'EOF'
#!/bin/sh
# 按 /sys/class/rtc/rtcN/name 定位 hym8563，不依赖编号
find_rtc() {
  for d in /sys/class/rtc/rtc*; do
    [ -r "$d/name" ] || continue
    case "$(cat "$d/name" 2>/dev/null)" in
      *hym8563*) echo "/dev/$(basename "$d")"; return 0 ;;
    esac
  done
  return 1
}
case "$1" in
  load)
    R=$(find_rtc) || exit 0
    T=$(/sbin/hwclock -r -f "$R" --utc 2>/dev/null) || exit 0
    Y=$(date -u -d "$T" +%Y 2>/dev/null) || exit 0
    # 小于 2020 说明芯片里是垃圾值（从没写过 / 电池没电），别拿它污染系统时间
    [ "$Y" -ge 2020 ] || exit 0
    /sbin/hwclock --hctosys -f "$R" --utc 2>/dev/null
    ;;
  save)
    R=$(find_rtc) || exit 0
    /sbin/hwclock --systohc -f "$R" --utc 2>/dev/null
    ;;
esac
exit 0
EOF
chmod +x "$SH/rtc-hym8563.sh"

# 拆成两个单元，原因是"设备什么时候出现"：
#   · load 必须等 hym8563 真的注册出 /dev/rtcN 才读得到。若排在 sysinit 之前，
#     老内核（hym8563 是模块、由 modorder 在 local-fs 之后加载）那时设备还不存在，
#     读不到就只能放弃。所以 load 挂在 multi-user、排在 modorder 之后。
#   · save 必须在关机时、文件系统变只读之前跑，所以用 DefaultDependencies=no
#     + Before=shutdown.target，ExecStart 空转、ExecStop 真正写芯片。
cat > "$S/rtc-load.service" <<'EOF'
[Unit]
Description=开机从 AT8563S(hym8563) 读取时间
After=local-fs.target rk3188-modorder.service
Wants=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rtc-hym8563.sh load

[Install]
WantedBy=multi-user.target
EOF

cat > "$S/rtc-save.service" <<'EOF'
[Unit]
Description=关机把系统时间写回 AT8563S(hym8563)
DefaultDependencies=no
Before=shutdown.target reboot.target halt.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/usr/local/sbin/rtc-hym8563.sh save

[Install]
WantedBy=multi-user.target
EOF

run systemctl enable rtc-load.service rtc-save.service
echo "  → rtc-load / rtc-save 已就位（开机从 AT8563S 读，关机写回 AT8563S）"

echo "===== 6. 看门狗 ====="
# dw_wdt 在 DTS 打开；systemd 每半周期喂狗，30s 没喂就整机复位。
# udev 补一个 /dev/watchdog 链接：内核给的是 watchdog0，systemd 只认 watchdog。
cat > "$R/etc/udev/rules.d/99-watchdog.rules" <<'EOF'
KERNEL=="watchdog0", SYMLINK+="watchdog"
EOF
# 键名必须写 Sec，不能写 USec。systemd 的 Manager 段里没有 RuntimeWatchdogUSec /
# RebootWatchdogUSec 这两个键（那是旧文献里的误写），写了会被
# "Unknown key name ... ignoring" 静默丢掉 —— 表现就是看门狗从头到尾没启用，
# 而且日志里只有一条 warning，不细看根本发现不了。
cat > "$R/etc/systemd/system.conf.d/50-watchdog.conf" <<'EOF'
[Manager]
# 30s 内没人喂狗，整机复位。dw_wdt 的 TOPs 是 2 的幂档，
# 内核会取「不小于请求值的最小档」，实机上通常落到 44.7s，属正常。
RuntimeWatchdogSec=30s
# 重启卡住时 5min 兜底复位
RebootWatchdogSec=5min
EOF

echo "===== 7. 性能：CPU governor（${GOVERNOR}）====="
# 第五个编译开关：performance=性能版，powersave=省电版，ondemand=折中。
# 三种 governor 在 .config 里都是 =y，换策略只要改 /etc/cpu-governor.conf
# 再 systemctl restart cpu-governor，连 boot.img 都不用重刷。
cat > "$E/cpu-governor.conf" <<CONF
# 目标策略：performance / ondemand / powersave
# 改这一行再 systemctl restart cpu-governor 就切了，不用重刷内核
GOV=${GOVERNOR}
# 频率上限（空 = 不写 scaling_max_freq，交给 DTS 里删 OPP 决定）
CAP_MHZ=${CPU_MAX_MHZ}
CONF
cat > "$SH/cpu-governor.sh" <<'GOVSH'
#!/bin/sh
# 由 build_rootfs.sh --inner 生成；策略与封顶读 /etc/cpu-governor.conf
GOV=performance
CAP_MHZ=
[ -f /etc/cpu-governor.conf ] && . /etc/cpu-governor.conf
[ -n "${GOVERNOR:-}" ] && GOV="$GOVERNOR"      # 兼容写 GOVERNOR= 的写法
set +e

# cpufreq-dt 是内建驱动，正常 initcall 阶段就 probe 完；留 10s 退避窗口
i=0
while [ $i -lt 40 ]; do
    [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors ] && break
    i=$((i+1)); sleep 0.25
done

# 自动调频被关掉时（构建期删了 OPP 表），内核根本不注册 cpufreq，直接走人
[ -d /sys/devices/system/cpu/cpu0/cpufreq ] || exit 0

# governor 若配成 =m，列表里看不到它，先 modprobe 再看
modprobe "cpufreq_${GOV}" 2>/dev/null
AVAIL=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null)
[ -n "$AVAIL" ] || AVAIL=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_available_governors 2>/dev/null | head -1)

# 目标不可用时按 performance -> ondemand 退；三个都没有就别瞎写，报一声退出
OK=0
for g in $GOV performance ondemand; do
    case " $AVAIL " in
        *" $g "*)
            [ "$g" != "$GOV" ] && echo "cpu-governor: $GOV 不可用(可用: $AVAIL)，退回 $g" > /dev/kmsg
            GOV="$g"; OK=1; break ;;
    esac
done
if [ "$OK" = 0 ]; then
    echo "cpu-governor: 没有可用 governor(可用: ${AVAIL:-空})，保持内核默认" > /dev/kmsg
    exit 0
fi

for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -w "$f" ] || continue
    echo "$GOV" > "$f" 2>/dev/null
done

if [ -n "$CAP_MHZ" ]; then
    for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
        echo $((CAP_MHZ * 1000)) > "$f" 2>/dev/null
    done
fi

echo "cpu-governor: gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null) avail=${AVAIL:-?} cur=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)" > /dev/kmsg
exit 0
GOVSH
chmod 755 "$SH/cpu-governor.sh"
cat > "$S/cpu-governor.service" <<'EOF'
[Unit]
Description=Set cpufreq governor
After=local-fs.target
DefaultDependencies=yes

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cpu-governor.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable cpu-governor.service

echo "===== 8. 性能：IO 调度与预读 ====="
# eMMC 是唯一持久存储，多队列排序在单卡无并发时只有开销：调度改 none。
# 预读 512KB：小文件读不至于过度预取，顺序读也够。
cat > "$R/etc/udev/rules.d/99-io-sched.rules" <<'EOF'
# eMMC：none 调度器（单卡无并发，排序只有开销）+ 预读 1MB
#   （512K 时拷大文件读吞吐上不去；1MB 在 1GB 内存上可以忽略占用）
ACTION=="add|change", KERNEL=="mmcblk*", ATTR{queue/scheduler}="none", ATTR{queue/read_ahead_kb}="1024"
# U 盘/SD：同样给 1MB 预读。U 盘是顺序读写为主（拷文件），预读收益比 eMMC 更明显
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/read_ahead_kb}="1024"
EOF

# TRIM：eMMC 长期反复写之后，没被回收的块会让写入变慢。
# 不用 mount 的 discard（每个删除都同步发 TRIM，随机小删会明显拖慢），
# 改用 systemd 的每周一次 fstrim：一次性把空闲块全标掉，开销只在那一刻。
# 自己带一个 timer，不依赖发行版有没有预置 fstrim.timer（裁剪过的镜像里常被删掉）
cat > "$S/rk3188-fstrim.service" <<'EOF'
[Unit]
Description=每周 TRIM（eMMC 空闲块回收，保持写入速度）
Documentation=man:fstrim(8)

[Service]
Type=oneshot
# 用 sh 包一层找 fstrim：Debian 12 / Ubuntu 22.04 把它从 util-linux 拆到了
# util-linux-extra，路径可能是 /sbin 也可能是 /usr/sbin。开头的 "-" 表示
# "失败不算单元失败"——颗粒不支持 discard 时不该每周亮一次红灯。
ExecStart=-/bin/sh -c 'f=$(command -v fstrim); [ -n "$f" ] && exec "$f" -av'
Nice=19
IOSchedulingClass=idle
EOF
cat > "$S/rk3188-fstrim.timer" <<'EOF'
[Unit]
Description=每周执行一次 TRIM

[Timer]
OnCalendar=weekly
# 开机 10 分钟后先补一次（关机久了的机器不用等一周）
OnBootSec=10min
Persistent=true
AccuracySec=1h

[Install]
WantedBy=timers.target
EOF

# fstrim 二进制：不在就补装 util-linux-extra（4.2.0 就是漏了这一步，
# 导致"没有 fstrim 就跳过 enable"的分支把整个 timer 跳掉了）
if [ ! -x "$R/sbin/fstrim" ] && [ ! -x "$R/usr/sbin/fstrim" ]; then
    run apt-get install -y -qq --no-install-recommends util-linux-extra || true
fi
if [ -x "$R/sbin/fstrim" ] || [ -x "$R/usr/sbin/fstrim" ]; then
    echo "  → fstrim 就位"
else
    echo "  ⚠️ 仍找不到 fstrim 二进制：timer 照装，执行时靠 '-' 前缀吞掉失败，不会刷红灯"
fi

# 挂到 timers.target：不依赖 chroot 里 systemctl enable 是否落地，直接建软链。
# 链接目标写镜像内的绝对路径（/etc/...），在 chroot 与镜像里都成立。
mkdir -p "$R/etc/systemd/system/timers.target.wants"
ln -sfn /etc/systemd/system/rk3188-fstrim.timer \
        "$R/etc/systemd/system/timers.target.wants/rk3188-fstrim.timer"
run systemctl enable rk3188-fstrim.timer >/dev/null 2>&1 || true
echo "  → 已启用每周 TRIM（rk3188-fstrim.timer）"

echo "===== 9. 性能：中断亲和 ====="
# 四个核共用一条 GIC，内核默认把所有 SPI 都投 CPU0：网口/eMMC/USB 的中断
# 连同 softirq 全挤在一个核上。按 /proc/interrupts 里的设备名反查编号（每次
# 启动编号会变，不能写死），摊到 CPU1/2/3；任何一步失败直接放过。
cat > "$SH/irq-affinity.sh" <<'EOF'
#!/bin/sh
set +e
assign() {
    pat="$1"; mask="$2"
    for irq in $(awk -v p="$pat" '/^ *[0-9]+:/ { if ($0 ~ p) { gsub(":","",$1); print $1 } }' /proc/interrupts); do
        [ -r "/proc/irq/$irq/smp_affinity" ] || continue
        echo "$mask" > "/proc/irq/$irq/smp_affinity" 2>/dev/null
    done
}
assign "dw-mci" 4     # eMMC  -> CPU2（中断名是 dw-mci，不含 mmc）
assign "eth"    2     # 网口  -> CPU1
assign "dwc2"   8     # USB   -> CPU3
exit 0
EOF
chmod 755 "$SH/irq-affinity.sh"
cat > "$S/irq-affinity.service" <<'EOF'
[Unit]
Description=Spread mmc/eth/usb IRQs across cores
After=multi-user.target
ConditionPathExists=/proc/interrupts

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/irq-affinity.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable irq-affinity.service

echo "===== 10. 内存：内核参数 ====="
# dirty_ratio 默认 20%（1GB 上 200MB）：一口气攒 200MB 脏页再刷，eMMC 只有
# 几十 MB/s，攒越多刷的时候顿得越久。收紧到 10%/5%，写盘平滑。
# vfs_cache_pressure=50：dentry/inode 留久一点，反复扫目录少读元数据。
# swappiness：以前设 100，理由是"有 zram 就优先压进内存"。实机打脸了 ——
#   100 会把活跃页也往 swap 赶，zram 的压缩/解压全在 CPU 上做，换来的是
#   CPU 打满 + 满屏 page fault。实测 free 掉到 13MB、swap used 冲到 408MB；
#   改成 10 之后同样负载下回到 free 211MB、swap used 6MB。
#   有 zram 不等于要狂换，10 才是这台 1GB 机器该有的值。
# 顺带说明：min_free_kbytes 这一类没加。这台机器没有 OOM/碎片现场，
#   加了只是猜；等真出现分配失败再按实测值加，不在稳定版里塞猜测项。
cat > "$E/sysctl.d/99-lowmem.conf" <<'EOF'
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10
vm.vfs_cache_pressure = 50
vm.swappiness = 10
EOF

echo "===== 11. 内存：zram 交换 ====="
# 1GB DDR3 跑服务时，回收会把活跃页反复换进换出 eMMC，那就是"卡"的体感。
# zram 用压缩内存当 swap：768M 在 lz4 下通常能装 1.8~2G 数据。
# 代价是压缩占 CPU，四核 performance 有余量，拿一点换"不卡"划算。
# 不要就 `touch /etc/zram.disabled` 后重启。
cat > "$SH/zram-swap.sh" <<EOF
#!/bin/sh
SIZE="${ZRAM_SIZE}"
[ -f /etc/zram.conf ] && . /etc/zram.conf
case "\$1" in
  start)
    modprobe zram num_devices=1 2>/dev/null || exit 0
    [ -e /dev/zram0 ] || exit 0
    echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    echo "\$SIZE" > /sys/block/zram0/disksize 2>/dev/null || exit 0
    mkswap /dev/zram0 >/dev/null 2>&1 || exit 0
    swapon -p 100 /dev/zram0 2>/dev/null || exit 0
    ;;
  stop)
    swapoff /dev/zram0 2>/dev/null || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    ;;
esac
EOF
chmod 755 "$SH/zram-swap.sh"
cat > "$S/zram-swap.service" <<'EOF'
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
EOF
run systemctl enable zram-swap.service

echo "===== 12. 内存：用户态每线程池收敛 ====="
# glibc 默认按 CPU×8 开 arena，每个可涨到几十 MB；Samba/Python 这类多线程
# 服务在 1GB 上会因此多占上百 MB。钉成 2 个，代价只是锁竞争略增。
cat > "$R/etc/systemd/system.conf.d/10-malloc-arena.conf" <<'EOF'
[Manager]
DefaultEnvironment="MALLOC_ARENA_MAX=2"
EOF
grep -q '^MALLOC_ARENA_MAX=' "$E/environment" 2>/dev/null || echo 'MALLOC_ARENA_MAX=2' >> "$E/environment"

echo "===== 13. 内存：透明大页改 madvise ====="
# THP=always 在 1GB 机器上会在长跑服务里攒出 kcompactd 抖动；madvise 只让
# 明确申请的进程用，系统整体更稳。用 tmpfiles 在开机时写入，无需额外服务。
cat > "$R/etc/tmpfiles.d/10-thp.conf" <<'EOF'
w /sys/kernel/mm/transparent_hugepage/enabled - - - - madvise
EOF

echo "===== 14. 日志与磁盘占用 ====="
# eMMC 4G：日志默认 SystemMaxUse=10% 盘（约 300MB）+ 落盘 journal 很浪费，
# 而且断电一次就留一份坏 journal，下次启动要花时间收拾。改成只放内存。
mkdir -p "$R/var/lib"
cat > "$R/etc/systemd/journald.conf.d/10-volatile.conf" <<'EOF'
[Journal]
Storage=volatile
SystemMaxUse=16M
SystemMaxFileSize=4M
RuntimeMaxUse=8M
EOF
rm -rf "$R/var/log/journal"
# /tmp 落在 eMMC 上，3 天没动的残留清掉（装软件撞过空间）
cat > "$R/etc/tmpfiles.d/tmp-clean.conf" <<'EOF'
d /tmp 1777 root root 3d
EOF

echo "===== 15. 关掉开机抢 IO 的后台常驻 ====="
# snapd / 自动更新 / motd 拉取在 1GB 上纯属噪音，开机后抢 IO 与 CPU。
# 要恢复：systemctl unmask <名字>。
for u in snapd.service snapd.socket snapd.seeded.service \
         apt-daily.service apt-daily.timer apt-daily-upgrade.service apt-daily-upgrade.timer \
         unattended-upgrades.service motd-news.service motd-news.timer \
         e2scrub_all.timer e2scrub_reap.service; do
  run systemctl mask "$u" >/dev/null 2>&1 || true
done
# 时间校准必须留着，不能关。
# 板上 RTC 是 AT8563S（hym8563，i2c1@0x51），它只负责"断电走时"，
# 芯片里存的是上一次被人写进去的时间；如果从来没人写过正确时间，
# 每次开机就会把那个旧日期搬回系统。日期一错，HTTPS 的证书校验会判定
# "证书还没生效"（curl: certificate is not yet valid），apt / curl / 安装脚本全废。
# timesyncd 常驻只占 2~3MB，有网就自己把钟掰正，所以这里必须是 enable。
# Debian 的 timesyncd 是独立包，可能没被基包带上；缺了就装（离线时失败也不阻塞构建）
if [ ! -f "$R/lib/systemd/system/systemd-timesyncd.service" ] && \
   [ ! -f "$R/usr/lib/systemd/system/systemd-timesyncd.service" ]; then
  run apt-get install -y -qq systemd-timesyncd >/dev/null 2>&1 || true
fi
run systemctl enable systemd-timesyncd.service >/dev/null 2>&1 || true

echo "===== 16. 首次启动自动扩盘（只扩一次）====="
# 镜像 1G，刷进 4G eMMC 后分区已占满盘（parameter.txt 的 blkdevparts=-@24M），
# 只有文件系统还按 1G 的尺寸，所以第一次开机把 ext4 扩到分区尾。
#
# 为什么不用 fstab 的 x-systemd.growfs：那是在 mount 时同步执行，会把扩盘塞进挂载
# 路径，历史上造成过 9.8s 硬冻结。这里改成独立的 oneshot，挂在 local-fs 之后、
# multi-user 之前，扩完写状态文件，第二次开机 ConditionPathExists 直接跳过。
cat > "$SH/grow-rootfs.sh" <<'EOF'
#!/bin/sh
# 首次启动把根 ext4 扩到分区大小。
#   grow-rootfs          手动跑：不管状态文件，能扩就扩
#   grow-rootfs --once   开机服务跑：扩过 / 本来就占满就直接退
set -eu

STATE_DIR=/var/lib/rk3188
STATE=$STATE_DIR/rootfs-grown
MODE=${1:-}

log() {
  _m="grow-rootfs: $*"
  printf '%s\n' "$_m"
  if [ -w /dev/kmsg ]; then printf '%s\n' "$_m" > /dev/kmsg 2>/dev/null || true; fi
}

dev_size() { blockdev --getsize64 "$1" 2>/dev/null || stat -c %s "$1"; }

fs_size() {
  dumpe2fs -h "$1" 2>/dev/null | awk -F: '
    /^Block count:/ { gsub(/ /, "", $2); c = $2 }
    /^Block size:/  { gsub(/ /, "", $2); s = $2 }
    END { if (c != "" && s != "") print c * s; else exit 1 }'
}

# 状态文件写不进去不算失败：写失败只会导致下次开机再判一次（已占满就秒退），
# 但绝不能让 mkdir/printf 的失败把整个服务判红（那样 state 反而永远写不上）。
save_state() {
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" > "$STATE" 2>/dev/null \
    || log "⚠️ 状态文件写不进去（$STATE），下次开机会再判一次"
}

ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null || true)
if [ -z "${ROOT_SRC:-}" ] || [ ! -b "$ROOT_SRC" ]; then
  log "根不是块设备（${ROOT_SRC:-空}），跳过"
  exit 0
fi

if [ "$MODE" = "--once" ] && [ -e "$STATE" ]; then
  log "已经扩过（见 $STATE），本次不动"
  exit 0
fi

DEV=$(dev_size "$ROOT_SRC") || { log "读不到分区大小"; exit 1; }
FS=$(fs_size "$ROOT_SRC")   || { log "读不到 ext4 参数（非 ext4？）"; exit 0; }

# ext4 扩到分区末尾会吃掉几个块做元数据，留 1MiB 容差判定"已经占满"
if [ "$FS" -ge $((DEV - 1048576)) ]; then
  log "文件系统已占满分区（$FS / $DEV 字节），无需扩容"
  save_state "noop $FS $DEV"
  exit 0
fi

# 分区本身没到盘尾时才需要挪分区表（本方案 blkdevparts 已到盘尾，通常不触发）
if command -v growpart >/dev/null 2>&1; then
  # 只削末尾的「pN」或「N」，不能连着削两次：mmcblk1p1 削一次得 mmcblk1，
  # 再削末尾数字就成了 mmcblk，growpart 会拿到一个不存在的盘
  PARENT=$(printf '%s' "$ROOT_SRC" | sed -E 's/(p)?[0-9]+$//')
  NUM=$(printf '%s' "$ROOT_SRC" | sed 's/.*[^0-9]//')
  if [ -n "$PARENT" ] && [ -n "$NUM" ]; then
    growpart "$PARENT" "$NUM" >/dev/null 2>&1 || true
    blockdev --rereadpt "$PARENT" >/dev/null 2>&1 || true
    sleep 1
  fi
fi

if ! command -v resize2fs >/dev/null 2>&1; then
  log "没有 resize2fs（e2fsprogs 缺失），保持现状"
  exit 1
fi

log "开始扩容：$FS → $DEV 字节（$ROOT_SRC）"
if ! resize2fs -p "$ROOT_SRC"; then
  log "resize2fs 失败，下次启动会再试（不写状态文件）"
  exit 1
fi
NEW=$(fs_size "$ROOT_SRC" 2>/dev/null || echo "$FS")
save_state "grown $FS $NEW $DEV"
log "扩容完成：$FS → $NEW 字节，之后不再自动扩"
df -h / | tail -1
exit 0
EOF
chmod +x "$SH/grow-rootfs.sh"
ln -sf /usr/local/sbin/grow-rootfs.sh "$R/usr/bin/grow-rootfs" 2>/dev/null || \
  { mkdir -p "$R/usr/bin"; ln -sf /usr/local/sbin/grow-rootfs.sh "$R/usr/bin/grow-rootfs"; }
mkdir -p "$R/var/lib/rk3188"

cat > "$S/rk3188-growfs.service" <<'EOF'
[Unit]
Description=首次启动把根文件系统扩到分区大小（只做一次）
Documentation=file:/usr/local/sbin/grow-rootfs.sh
ConditionPathExists=!/var/lib/rk3188/rootfs-grown
After=local-fs.target systemd-remount-fs.service
Before=multi-user.target
DefaultDependencies=no

[Service]
Type=oneshot
# 前面加 - ：即便扩容失败也不许拦住启动；脚本自己不写状态文件，下次开机会再试
ExecStart=-/usr/local/sbin/grow-rootfs.sh --once
RemainAfterExit=yes
TimeoutStartSec=120
Nice=10
IOSchedulingClass=idle
StandardOutput=kmsg
StandardError=kmsg

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable rk3188-growfs.service
# enable 在 chroot 里偶尔会因为镜像里的 systemctl 版本差异只打日志不建链，
# 这里补一道：软链不在就手工建（指向 /etc/systemd/system 下的同名 unit）。
mkdir -p "$S/multi-user.target.wants"
[ -L "$S/multi-user.target.wants/rk3188-growfs.service" ] || \
  ln -sf ../rk3188-growfs.service "$S/multi-user.target.wants/rk3188-growfs.service"

echo "===== 17. 按原厂顺序补装模块 ====="
# 原厂 TTL 跑马（手册第 3 章）的 probe 时刻：
#   rk808 0.71s → 以太网 2.30s → hym8563 2.79s → es8316 2.88s → mali 4.89s → vpu 5.73s
# 内建（=y）那批的顺序由内核 initcall 层级和链接顺序决定，DT/用户态都改不了，
# 这里只负责"配成 =m 的模块按原厂先后加载"，所以顺序严格照上面的时刻排。
#
# 与原厂时刻表的三点差别，都是取证后的结论：
#   · 原厂 2.30s 那条以太网是本板的 arc emac（rockchip_emac 10204000.ethernet），
#     驱动 CONFIG_EMAC_ROCKCHIP 是内建（=y），initcall 阶段已经 probe 完，
#     不需要也不应该由用户态补装。曾经排过的 dwmac-rk 是 stmmac 的 glue
#     （给 rk3288 用），本板没有对应设备节点，加载了也不绑硬件，已删。
#   · rk808-rtc 不在队列里：PMIC 内那颗 RTC 没接纽扣电池，掉电归零，一加载
#     就抢 rtc0、把系统时间设成 2013 年，把真正带电池的 AT8563S 挤到 rtc1。
#     内核里也一并关掉了（CONFIG_RTC_DRV_RK808 not set）。
#   · eMMC（dw_mmc）与网口（arc emac）都是内建驱动，不经过这里。
cat > "$SH/rk3188-modorder.sh" <<'EOF'
#!/bin/sh
# 顺序 = 原厂 probe 先后（rk808 供电最早，rtc-hym8563 紧随其后）
# 不加载 rk808-rtc：那颗 PMIC 内的 RTC 没有纽扣电池，抢到 rtc0 后
# 每次开机给出 2013-01-18，反倒把真正带电池的 AT8563S 挤到 rtc1。
for m in rk808 rtc-hym8563 snd-soc-es8316 lima hantro-vpu; do
    modprobe "$m" 2>/dev/null && echo "rk3188-modorder: loaded $m" > /dev/kmsg
done
exit 0
EOF
chmod +x "$SH/rk3188-modorder.sh"
cat > "$S/rk3188-modorder.service" <<'EOF'
[Unit]
Description=按原厂顺序补装可选模块
After=local-fs.target
Before=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rk3188-modorder.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable rk3188-modorder.service

echo "===== 17b. 音频出厂音量（首次开机设定，之后按落盘值恢复）====="
# 不在构建时 alsactl store：chroot 里没有声卡，amixer 拿不到 card0，必然失败。
# 所以拆成两步——
#   首次开机：设一遍出厂音量，然后 alsactl store 落到 /var/lib/alsa/asound.state
#   以后每次：从那个文件 restore
# 用户自己 amixer 调过之后执行 alsactl store，则下次开机恢复的是用户值，
# 出厂值只在"第一次"生效一次，不会被反复覆盖。
# 控件名按本板实测的 es8316 simple controls 来（用户板上 amixer -c 0 scontrols 的原文）。
cat > "$SH/rk3188-audio.sh" <<'AUDIO'
#!/bin/sh
# 由 build_rootfs.sh --inner 生成
#   init    首次开机：设出厂音量 + alsactl store
#   restore 之后每次：从 /var/lib/alsa/asound.state 恢复
set -u
MODE="${1:-init}"
CARD="${AUDIO_CARD:-0}"
STATE="${AUDIO_STATE:-/var/lib/alsa/asound.state}"

log() { echo "rk3188-audio: $*" > /dev/kmsg 2>/dev/null || true; }

# 声卡由 snd-soc-es8316 模块注册，modorder 之后才出现。等它，别抢跑。
i=0
while [ "$i" -lt 60 ]; do
    [ -e "/proc/asound/card$CARD" ] && break
    i=$((i + 1))
    sleep 1
done
[ -e "/proc/asound/card$CARD" ] || { log "card$CARD 没出现，跳过"; exit 0; }

case "$MODE" in
init)
    # card 出现 ≠ mixer 控件注册完，再等 scontrols 能用（最多 20s）
    j=0
    while [ "$j" -lt 20 ]; do
        amixer -c "$CARD" scontrols >/dev/null 2>&1 && break
        j=$((j + 1)); sleep 1
    done
    # 只动播放这一路；Capture/ALC 保持芯片默认（录音本来就通，别去改它的增益）
    SET_OK=0
    if amixer -c "$CARD" sset 'Headphone' 90% >/dev/null 2>&1; then
        SET_OK=1
    fi
    amixer -c "$CARD" sset 'Headphone' unmute 2>/dev/null || true
    for c in 'Headphone Mixer' 'DAC'; do
        amixer -c "$CARD" sset "$c" 90% 2>/dev/null || true
    done
    # DAC 混进耳机这路必须开，否则 DAC 在跑、耳机没声（本板无板载喇叭，只有 3.5mm）
    for c in 'Left Headphone Mixer Left DAC' 'Right Headphone Mixer Right DAC'; do
        amixer -c "$CARD" sset "$c" on 2>/dev/null || true
    done
    # Line-in 混进耳机这路关掉，不然底噪跟着进来
    for c in 'Left Headphone Mixer LLIN' 'Right Headphone Mixer RLIN'; do
        amixer -c "$CARD" sset "$c" off 2>/dev/null || true
    done
    # 关键：只有真设上了才落盘。否则会把"控件还没就绪时的芯片默认值"固化成永久状态，
    # 之后每次开机都走 restore，永远补不回来 —— 一台机器只错一次就永久错。
    if [ "$SET_OK" != 1 ]; then
        log "Headphone 控件未就绪，本次不写状态，下次开机会再试"
        exit 0
    fi
    mkdir -p "$(dirname "$STATE")" 2>/dev/null || true
    if alsactl -f "$STATE" store 2>/dev/null; then
        log "出厂音量已写入 $STATE"
    else
        log "alsactl store 失败：本次开机的音量仍有效，下次开机会再试"
    fi
    ;;
restore)
    [ -f "$STATE" ] || { log "$STATE 不存在，跳过"; exit 0; }
    if alsactl -f "$STATE" restore 2>/dev/null; then
        log "已从 $STATE 恢复音量"
    else
        log "alsactl restore 失败，沿用芯片默认值"
    fi
    ;;
esac
exit 0
AUDIO
chmod +x "$SH/rk3188-audio.sh"

# 两个 unit 的条件互补：state 文件不存在时走 init，存在时走 restore，
# 同一次开机只会有一个真正执行。都挂在 multi-user 之前、modorder 之后。
cat > "$S/rk3188-audio-init.service" <<'EOF'
[Unit]
Description=首次开机设定音频出厂音量
After=sound.target rk3188-modorder.service
Before=multi-user.target
ConditionPathExists=!/var/lib/alsa/asound.state

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rk3188-audio.sh init
TimeoutStartSec=90
StandardOutput=kmsg

[Install]
WantedBy=multi-user.target
EOF
cat > "$S/rk3188-audio-restore.service" <<'EOF'
[Unit]
Description=从落盘状态恢复音频音量
After=sound.target rk3188-modorder.service
Before=multi-user.target
ConditionPathExists=/var/lib/alsa/asound.state

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rk3188-audio.sh restore
TimeoutStartSec=90
StandardOutput=kmsg

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$S/multi-user.target.wants"
for u in rk3188-audio-init.service rk3188-audio-restore.service; do
  run systemctl enable "$u"
  [ -L "$S/multi-user.target.wants/$u" ] || ln -sf "../$u" "$S/multi-user.target.wants/$u"
done
echo "  → 首次开机设 90% 并落盘，之后每次开机按落盘值恢复"

echo "===== 18. SSH（INSTALL_SSH=${INSTALL_SSH}）====="
case "$INSTALL_SSH" in
  yes|YES|true|TRUE|1)
    if run apt-get install -y -qq --no-install-recommends openssh-server; then
      sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' "$E/ssh/sshd_config" 2>/dev/null || true
      sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' "$E/ssh/sshd_config" 2>/dev/null || true
      run systemctl enable ssh.service
    else
      echo "  ⚠️ ssh 装不上（无网构建时可忽略，串口仍可用）"
    fi
    ;;
  *) echo "  → 跳过" ;;
esac

echo "===== 19. U 盘自动挂载 ====="
# 为什么不用 udev 的 RUN+= 直接 mount：
# systemd-udevd 给每个事件跑在独立的 mount namespace 里（MountFlags=slave），
# 在那里 mount 会"成功"但对主命名空间不可见 —— 现象是 dmesg 不报错、
# /media 下却什么都没有。所以 udev 只负责"叫人"，真正挂载交给 systemd 服务。
#
# 挂载点按卷标：/media/<卷标>；卷标缺失或含怪字符时退化成 /media/<设备名>。
# 拔盘由 BindsTo=dev-*.device 触发服务 stop，走 ExecStop 卸载，不留挂载点。
# 注意：udev 规则不支持反斜杠续行，整条必须写在一行里。
cat > "$R/etc/udev/rules.d/99-usb-automount.rules" <<'EOF'
# 两条规则覆盖两种"热插"情况（udev 规则不支持反斜杠续行，每条必须一行写完）：
#   1) 常规 U 盘/移动硬盘：sda1 sdb2 这种有分区表的
#   2) 无分区表的"整盘格式化"（dd 出来的、部分小厂 U 盘）：直接是 /dev/sda
#
# 分区那条故意不写 ENV{ID_FS_USAGE}=="filesystem"：
# 开机前就插好的盘（冷插）在 udev 冷启动扫描时，blkid 内置命令不一定已经
# 读出文件系统类型，这个条件会整条不命中 —— 现象就是"热插能挂、开机就插着
# 不挂"。有没有文件系统交给脚本自己判断，它本来就会等 blkid、也会安全跳过。
#
# 冷插还有第二道保险：rk3188-usb-scan.service 在 multi-user 阶段把当前
# 已经存在的 sd* 再扫一遍（不管 udev 有没有发出事件）。
# 不限定 ID_BUS=usb，是因为 SD 读卡器也走 sd*；重复挂载由脚本的
# dev_mounted 判断挡掉（已在 /proc/mounts 里的设备一律跳过）。
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z][0-9]*", TAG+="systemd", ENV{SYSTEMD_WANTS}+="rk3188-usb-mount@%k.service"
# 整盘那条保留 blkid 条件：带分区表的盘，sda 本身没有文件系统，不筛就白跑一次
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ENV{DEVTYPE}=="disk", IMPORT{builtin}="blkid", ENV{ID_FS_USAGE}=="filesystem", TAG+="systemd", ENV{SYSTEMD_WANTS}+="rk3188-usb-mount@%k.service"
#   mmcblk 不做：本板的 mmcblk 只有 eMMC（根分区），USB 读卡器在 Linux 下是 sd*，
#   真机教训 —— 加 mmcblk 规则后根分区会被再挂一次到 /media/rootfs。
EOF

cat > "$S/rk3188-usb-mount@.service" <<'EOF'
[Unit]
Description=自动挂载 U 盘 /dev/%I
BindsTo=dev-%i.device
After=dev-%i.device
Before=multi-user.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=40
SyslogIdentifier=rk3188-usb
ExecStart=/usr/local/sbin/rk3188-usb-mount.sh mount %I
ExecStop=/usr/local/sbin/rk3188-usb-mount.sh umount %I

[Install]
WantedBy=multi-user.target
EOF

cat > "$SH/rk3188-usb-mount.sh" <<'USB'
#!/bin/sh
# rk3188 U 盘自动挂载/卸载。由 udev 规则 99-usb-automount.rules 通过
# rk3188-usb-mount@.service 调用，参数：mount|umount  <设备名，不含 /dev/>
set -u
ACTION="${1:-}"
NAME="${2:-}"
[ -n "$NAME" ] || exit 0
DEV="/dev/$NAME"
STATEDIR=/run/rk3188-usb
STATE="$STATEDIR/$NAME"

# 三处都要留痕，缺一处就会"出事了查不到"：
#   /dev/kmsg  -> dmesg 能看到（但 journald 把它记成 kernel，-t 抓不到）
#   stderr     -> 进该次 unit 的 journal，配合 SyslogIdentifier=rk3188-usb，
#                 journalctl -t rk3188-usb 才真能抓到
log() {
    echo "rk3188-usb: $*" > /dev/kmsg 2>/dev/null || true
    echo "rk3188-usb: $*" >&2
}

# 卷标转目录名：只换真正危险的字符，中文/日文/emoji 原样保留。
# 用 tr -c 按 ASCII 白名单过滤会把中文压成一片下划线，多个盘必然撞名。
# 截到 48 字节：vfat 卷标最多 11 字符、exfat 11、ntfs 32，正常碰不到。
# "." 与 ".." 必须打回设备名，否则 /media/.. 会指到根。
safe_name() {
    _v=$(printf '%s' "$1" | tr -d '\000-\037' | sed 's#[/\\:*?"<>|]#_#g; s# #_#g' | cut -b1-48)
    case "$_v" in ''|.|..) _v="$2" ;; esac
    printf '%s' "$_v"
}

# 某个路径是不是当前挂载点（不依赖 mountpoint 命令，最小系统上可能没有）
at_path() { awk -v m="$1" '$2==m {f=1} END{exit(f?0:1)}' /proc/mounts 2>/dev/null; }
# 某个设备是不是已经挂在别处（根分区、swap 之类都会被这条挡住）
dev_mounted() { awk -v d="$1" '$1==d {f=1} END{exit(f?0:1)}' /proc/mounts 2>/dev/null; }

case "$ACTION" in
mount)
    if [ ! -b "$DEV" ]; then
        log "$DEV 不存在（设备节点还没建好？）"
        exit 0
    fi
    dev_mounted "$DEV" && { log "$DEV 已经挂载过，跳过"; exit 0; }

    # 根分区必须挡掉。不能只比设备名：/proc/mounts 里根设备常常显示成
    # /dev/root（fstab/内核命令行用 UUID= 时的别名），而这里是 /dev/mmcblk1p1，
    # 字符串永远不相等 —— 真机上就是这么把根分区又挂了一遍到 /media/rootfs。
    # 所以比对文件系统 UUID，这个是唯一的。
    ROOT_UUID=$(findmnt -n -o UUID / 2>/dev/null || true)
    if [ -n "$ROOT_UUID" ]; then
        _u=$(blkid -o value -s UUID "$DEV" 2>/dev/null || true)
        [ -n "$_u" ] && [ "$_u" = "$ROOT_UUID" ] && { log "$DEV 是根分区（UUID 相同），跳过"; exit 0; }
    fi

    # 分区表刚解析完时 blkid 可能还是空。开机阶段 USB 枚举慢、eMMC 又在
    # 抢 IO，5 秒不够用（冷插不挂载的原因之一），放到 10 秒。
    i=0
    FSTYPE=""
    while [ "$i" -lt 40 ]; do
        FSTYPE=$(blkid -o value -s TYPE "$DEV" 2>/dev/null || true)
        [ -n "$FSTYPE" ] && break
        i=$((i + 1)); sleep 0.25
    done
    [ -n "$FSTYPE" ] || { log "$DEV 没有可识别的文件系统，跳过"; exit 0; }

    case "$FSTYPE" in
        swap|LVM2_member|linux_raid_member|crypto_LUKS|zfs_member|bcache|BitLocker)
            log "$DEV 是 $FSTYPE，不是文件系统，跳过"; exit 0 ;;
    esac

    LABEL=$(blkid -o value -s LABEL "$DEV" 2>/dev/null || true)
    [ -n "$LABEL" ] || LABEL="$NAME"
    BASE="/media/$(safe_name "$LABEL" "$NAME")"
    MNT="$BASE"
    n=1
    while at_path "$MNT"; do
        n=$((n + 1))
        MNT="$BASE-$n"
        [ "$n" -gt 9 ] && break
    done
    mkdir -p "$MNT" 2>/dev/null || true

    OK=0
    try() { mount "$@" "$MNT" 2>/dev/null && { OK=1; return 0; }; return 1; }

    case "$FSTYPE" in
        ntfs3)
            try -t ntfs3 -o umask=000,uid=0,gid=0 "$DEV" || try -t ntfs3 "$DEV" ;;
        ntfs)
            # 顺序很重要：
            #   1) ntfs3 正常读写
            #   2) ntfs3 不带选项（有些版本不认 umask/uid）
            #   3) 只有显式建了开关文件才敢 force —— Windows 未安全弹出的脏卷，
            #      force 挂上去写是有损坏风险的，不能默认替用户做这个决定
            #   4) 老 ntfs 只读兜底
            try -t ntfs3 -o umask=000,uid=0,gid=0 "$DEV" || try -t ntfs3 "$DEV" \
              || { [ -f /etc/rk3188-usb-force-rw ] && try -t ntfs3 -o force,umask=000 "$DEV"; } \
              || try -t ntfs -o ro "$DEV" ;;
        vfat|msdos)
            try -t vfat -o umask=000,shortname=mixed "$DEV" || try -t vfat "$DEV" ;;
        exfat)
            try -t exfat -o umask=000 "$DEV" || try -t exfat "$DEV" ;;
        ext4|ext3|ext2|xfs|btrfs|f2fs)
            try "$DEV" ;;
        iso9660|udf)
            try -o ro "$DEV" ;;
        *)
            try "$DEV" ;;
    esac

    # 一律再做一次只读兜底：脏标志的 NTFS、只读介质、缺驱动，都不该"插了没反应"
    [ "$OK" = 0 ] && try -o ro "$DEV"

    if [ "$OK" = 0 ]; then
        log "挂载 $DEV 失败（$FSTYPE）—— 见 dmesg 里紧邻的 mount 报错"
        rmdir "$MNT" 2>/dev/null || true
        # 故意非 0：单元进 failed，systemctl --failed 能直接看到，
        # 否则"插了没反应"永远查无实据
        exit 1
    fi

    mkdir -p "$STATEDIR" 2>/dev/null || true
    printf '%s\n' "$MNT" > "$STATE" 2>/dev/null || true
    log "已挂载 $DEV -> $MNT（$FSTYPE）"
    # 只读落地的 NTFS 会把原因藏进 dmesg，用户看不到；这里主动说清楚
    if awk -v d="$DEV" -v m="$MNT" '$1==d && $2==m && $4 ~ /(^|,)ro(,|$)/ {f=1} END{exit(f?0:1)}' /proc/mounts 2>/dev/null; then
        case "$FSTYPE" in
            ntfs|ntfs3)
                log "注意：$DEV 是只读挂载。NTFS 卷带 dirty 标志（Windows 未安全弹出）时 ntfs3 拒绝读写。"
                log "      清标志：回 Windows 安全弹出，或在 Windows 跑 chkdsk；急着写就 touch /etc/rk3188-usb-force-rw 后重插（force 有风险）" ;;
        esac
    fi
    ;;
umount)
    MNT=""
    [ -f "$STATE" ] && MNT=$(cat "$STATE" 2>/dev/null || true)
    # /run 被清过（或服务重启过）时，按设备反查当前挂载点
    [ -n "$MNT" ] || MNT=$(awk -v d="$DEV" '$1==d {print $2; exit}' /proc/mounts 2>/dev/null || true)
    if [ -n "$MNT" ] && at_path "$MNT"; then
        sync
        umount "$MNT" 2>/dev/null || umount -l "$MNT" 2>/dev/null || true
        log "已卸载 $MNT"
    fi
    [ -n "$MNT" ] && rmdir "$MNT" 2>/dev/null || true
    rm -f "$STATE" 2>/dev/null || true
    ;;
esac
exit 0
USB
# 这一行漏过：脚本写出来了但没给执行位，systemd 执行时直接 203/EXEC，
# 表现为"单元 failed、U 盘不挂、日志一个字都没有"。别删。
chmod 0755 "$SH/rk3188-usb-mount.sh"

# 冷插兜底：开机前就插着的盘，不能指望 udev 一定发得出可用的 add 事件。
# 这里在 multi-user 阶段按 sysfs 现状补扫一遍，已经挂上的由脚本自己跳过。
cat > "$S/rk3188-usb-scan.service" <<'EOF'
[Unit]
Description=开机补发 U 盘 add 事件（冷插兜底）
After=local-fs.target

[Service]
Type=oneshot
# 等 USB 枚举完再补发；枚举本身不慢，但根分区在 eMMC 上会拖几秒
SyslogIdentifier=rk3188-usb
ExecStartPre=/bin/sleep 3
# 只是"补发一次 add 事件"，不自己挂载：
# 自己挂的话，拔盘时没有对应的 mount@ 实例去执行 ExecStop，挂载点会一直留着。
# 先 reset-failed：开机那一次如果失败，单元停在 failed，光补发事件不会重试。
ExecStartPre=-/bin/sh -c 'systemctl reset-failed "rk3188-usb-mount@*" 2>/dev/null || true'
ExecStart=/bin/sh -c 'udevadm trigger --action=add --subsystem-match=block --sysname-match="sd*"'
# 补发事件是"请 udev 再说一遍"；这里再显式 start 一次实例，不赌 systemd 对
# 重复 add 的重新应用逻辑。start 的仍是实例，所以拔盘照常走 ExecStop 卸载。
ExecStartPost=/bin/sh -c 'for d in /sys/class/block/sd*; do [ -e "$d/partition" ] || continue; systemctl start "rk3188-usb-mount@$(basename "$d").service" 2>/dev/null || true; done'
TimeoutStartSec=90

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable rk3188-usb-scan.service
echo "  → 热插走 udev（99-usb-automount.rules），冷插由 rk3188-usb-scan.service 兜底"

echo "===== 19b. 蓝灯：登录界面出现后转常亮 ====="
# 时序要求：
#   内核起来 ~1s   → 蓝灯 1Hz 闪（由 DTS 的 linux,default-trigger="timer" 负责，
#                    不依赖用户态，所以最早那段跑码也能看出来）
#   login 提示出现 → 蓝灯常亮（这个单元负责）
#
# 为什么不用 "multi-user.target" 做触发点：multi-user 在 getty 起来之前就完成了，
# 那些单元一跑，屏上还没有 login:，灯就先常亮了，比要求早 1~2 秒。
# 所以这里 After=getty.target + 具体两个 getty，并在脚本里再确认一遍
# agetty 进程真的在（防止 getty 卡住时灯永远不转）。
cat > "$SH/rk3188-led-status.sh" <<'LED'
#!/bin/sh
# rk3188 蓝灯状态：login 提示出现后由 1Hz 闪烁转常亮
set -u
led=""
find_led() {
    for d in /sys/class/leds/*blue*; do
        [ -d "$d" ] || continue
        led="$d"
        return 0
    done
    return 1
}
log() {
    echo "led-status: $*" > /dev/kmsg 2>/dev/null || true
    echo "led-status: $*" >&2
}
find_led || { log "找不到蓝灯（/sys/class/leds/*blue*）"; exit 0; }

case "${1:-login}" in
login)
    # 等 agetty 真的跑起来。getty 起不来（比如串口被占用）时最多等 20 秒，
    # 等不到也照样转常亮 —— 灯是给人看的，不能因为登录服务异常就一直闪。
    i=0
    while [ "$i" -lt 40 ]; do
        if pgrep -x agetty >/dev/null 2>&1 || pgrep -x getty >/dev/null 2>&1; then
            break
        fi
        i=$((i + 1)); sleep 0.5
    done
    # 先摘触发再定亮度：留着 timer 直接写 brightness，下一秒又被触发器改回去
    echo none > "$led/trigger" 2>/dev/null || true
    echo 1    > "$led/brightness" 2>/dev/null || true
    log "登录界面已出现，蓝灯转常亮（$led）"
    ;;
blink)
    # 手动用：rk3188-led-status.sh blink 让灯重新闪起来
    echo timer > "$led/trigger" 2>/dev/null || true
    log "蓝灯恢复 1Hz 闪烁"
    ;;
esac
exit 0
LED
chmod 0755 "$SH/rk3188-led-status.sh"

cat > "$S/rk3188-led-status.service" <<'EOF'
[Unit]
Description=登录界面出现后蓝灯转常亮
# 等 getty 起来（login 提示已经打出来的位置），而不是 multi-user
After=getty.target getty@tty1.service serial-getty@ttyS2.service
Wants=getty@tty1.service
ConditionPathExists=/sys/class/leds

[Service]
Type=oneshot
RemainAfterExit=yes
SyslogIdentifier=led-status
ExecStart=/usr/local/sbin/rk3188-led-status.sh login
TimeoutStartSec=40

[Install]
WantedBy=multi-user.target
EOF
run systemctl enable rk3188-led-status.service
echo "  → 开机 1Hz 闪（内核 timer）→ login 出现后常亮"

echo "===== 20. 收尾 ====="
# /etc/resolv.conf 定稿。前面为了 chroot 里能 apt，它是从构建机拷进来的，里面可能是
# 127.0.0.53 或者云厂商内网 DNS —— 原样打进镜像，板子一换网络就解析不了。
# 这里只写"第一口"的兜底值：保证没网、DHCP 没起来时也能解析。
# 真值由 rk3188-dns-sync.timer 在开机 5 秒后用 DHCP 下发的 DNS 覆盖（见第 5 段）。
# 4.3.19：写成哪种注释按栈区分，不然板上 cat 一眼看到"由 dns-sync 覆盖"，
# 而 NM 档根本没装 dns-sync，会误导现场排查。
rm -f "$R/etc/resolv.conf"
if [ "$NET_STACK" = "networkmanager" ]; then
  cat > "$R/etc/resolv.conf" <<'EOF'
# 构建期兜底值；开机后由 NetworkManager（dns=default）按 DHCP 下发的 DNS 重写
nameserver 223.5.5.5
nameserver 119.29.29.29
options timeout:2 attempts:2
EOF
  echo "  → resolv.conf 先写公共 DNS 兜底，开机后由 NetworkManager 按 DHCP 重写"
else
  cat > "$R/etc/resolv.conf" <<'EOF'
# 兜底值；开机后由 rk3188-dns-sync 用 DHCP 下发的 DNS 覆盖
nameserver 223.5.5.5
nameserver 119.29.29.29
options timeout:2 attempts:2
EOF
  echo "  → resolv.conf 先写公共 DNS 兜底，开机后由 dns-sync 换成 DHCP 下发的"
fi
run apt-get clean || true
# 源索引（/var/lib/apt/lists）：4.3.18 起默认**随镜像走**。
# 理由：这是台离线可用的 NAS 盒子，刷完机想装个东西（docker/htop/python3-xxx）
# 不该先联网 apt update —— 没有索引时 apt install 只会报 "Unable to locate package"，
# 小白根本分不清是包名错还是没索引。
# 代价：约 25~40MB（jammy 全组件索引）。想恢复 4.3.17 的瘦身口径：
#   构建前设 KEEP_APT_LISTS=0。
# 本节开头第 2 段已经跑过 apt-get update，索引本身就是现成的，这里只是"不删"。
KEEP_APT_LISTS="${KEEP_APT_LISTS:-1}"
rm -rf "$R/var/cache/apt/archives/"*.deb 2>/dev/null || true
if [ "$KEEP_APT_LISTS" = "1" ]; then
    echo "  → 保留源索引 /var/lib/apt/lists（$(du -sh "$R/var/lib/apt/lists" 2>/dev/null | cut -f1)），板上可直接 apt install"
else
    rm -rf "$R/var/lib/apt/lists"/* 2>/dev/null || true
    echo "  → 源索引不随镜像走（KEEP_APT_LISTS=0，板上要先 apt update）"
fi
rm -f "$R/tmp/build_rootfs.sh" 2>/dev/null || true
# 无线固件缺失时这里直接失败：镜像一旦出包，插卡就是 "Direct firmware load failed"，
# 现场排查成本远高于让 CI 红一次。
if [ -f /tmp/.rk3188-wifi-firmware-missing ]; then
    echo "❌ 构建终止：勾了「USB 无线网卡」，但 /lib/firmware 里没有可用固件。"
    [ -s /tmp/.rk3188-fw-reason ] && echo "   原因：$(cat /tmp/.rk3188-fw-reason)"
    echo "   → 往上翻「2b. USB 无线网卡」段，那里有空间、包名、apt 原话三组数。"
    echo "   → 若是空间不足：rootfs_size 调 2G 重编；若是包名/源问题：看那段的 apt-cache policy 输出。"
    exit 1
fi

echo "===== chroot 内配置完成 ====="
}

# =============================================================================
# 三、外层主流程
# =============================================================================
main() {
KERNEL_DIR="${KERNEL_DIR:-}"
ARCH="${ARCH:-arm}"
RUN_ID="${RUN_ID:-local}"
KERNEL_VER="${KERNEL_VER:-unknown}"
GOVERNOR="${GOVERNOR:-performance}"
HANTRO_MOD="${HANTRO_MOD:-no}"
ETH_MAC="${ETH_MAC:-}"

SELF="$PWD/$(basename "$0")"
log "脚本 $(head -1 VERSION 2>/dev/null || echo '?')  sha256=$(sha256sum "$SELF" 2>/dev/null | cut -c1-12)"
log "开始构建 rootfs.img"
log "distro=${DISTRO} ${DISTRO_VER:-$CODENAME} codename=$CODENAME arch=${UBUNTU_ARCH}"
log "hostname=${TARGET_HOSTNAME} rootfs=${ROOTFS_SIZE} mesa=${INSTALL_MESA} cpu_max=${CPU_MAX_MHZ:-full} governor=${GOVERNOR}"
log "网络栈=${NET_STACK}（networkd=省内存 / networkmanager=NM 管有线和无线）"

fetch_base
mk_fs_img
mount_fs_img
trap 'umount_fs_img' EXIT INT TERM

# 无线固件：在宿主机上取好塞进镜像（rootfs 只有 1G，装不下 430MB 的 deb）
[ "$WITH_WIFI" = "yes" ] && [ "$DRY_RUN" != "1" ] && fetch_wifi_firmware

# ---- 先确认 armhf 能真跑起来（binfmt/qemu 没生效就在这一步停住）----
$SUDO chroot "$MNT" /bin/true || die "armhf chroot 起不来（qemu-arm / binfmt 未生效）"
log "armhf chroot 可执行"

# ---- chroot 内配置：把本脚本自己拷进去，用 --inner 再跑一遍 ----
$SUDO cp "$SELF" "$MNT/tmp/build_rootfs.sh"
$SUDO chmod +x "$MNT/tmp/build_rootfs.sh"
# 每个变量都显式传：--inner 靠它决定配哪套源、写哪个密码
$SUDO chroot "$MNT" /usr/bin/env \
    DISTRO="$DISTRO" CODENAME="$CODENAME" UBUNTU_CODENAME="$UBUNTU_CODENAME" \
    DEBIAN_SUITE="$DEBIAN_SUITE" DEBIAN_MIRROR="$DEBIAN_MIRROR" \
    MIRROR="$MIRROR" MIRROR_FALLBACK="$MIRROR_FALLBACK" \
    HOSTNAME_T="$TARGET_HOSTNAME" TIMEZONE="$TIMEZONE" ROOT_PASSWORD="$ROOT_PASSWORD" \
    INSTALL_MESA="$INSTALL_MESA" INSTALL_SSH="$INSTALL_SSH" CPU_MAX_MHZ="$CPU_MAX_MHZ" \
    GOVERNOR="$GOVERNOR" WITH_WIFI="$WITH_WIFI" NET_STACK="$NET_STACK" \
    KEEP_APT_LISTS="$KEEP_APT_LISTS" \
    /bin/bash /tmp/build_rootfs.sh --inner

# ---- 内核模块（必须在 chroot 退出后、卸载之前）----
if [ -n "$KERNEL_DIR" ] && [ -d "$KERNEL_DIR" ]; then
  log "装内核模块到 $MNT/lib/modules"
  ( cd "$KERNEL_DIR" && $SUDO make INSTALL_MOD_PATH="$MNT" ARCH="$ARCH" modules_install )
  ls "$MNT"/lib/modules/*/ >/dev/null 2>&1 || die "模块没装进 rootfs"
  # 硬解是 =m：模块必须在盘里，否则板上看不到 /dev/video*
  if [ "$HANTRO_MOD" = "yes" ]; then
    $SUDO find "$MNT/lib/modules" -name 'hantro-vpu.ko*' | grep -q . \
      || die "hantro-vpu.ko 没进 rootfs（hantro 开关开了但模块缺失）"
    log "hantro-vpu.ko 已进盘"
  fi
else
  log "⚠️ 未给 KERNEL_DIR，跳过 modules_install"
fi

# ---- 版本信息：/etc/rk3188-release（机器可读）+ /etc/issue（登录横幅）----
# 三处版本必须一致：workflow 的 SYSTEM_VERSION、仓库 VERSION 首行、这里的文件内容。
# 构建第一步已经核对过前两处，这里把第三个写进去。
SYSTEM_VERSION="kygs-RK3188_V 4.3.19"
SYS_NAME="${SYSTEM_VERSION%_V *}"         # kygs-RK3188_V 4.3.7  →  kygs-RK3188
SYS_VER="${SYSTEM_VERSION##* }"           # kygs-RK3188_V 4.3.7  →  4.2.0
case "${INSTALL_MESA}" in yes|YES|true|1) GPU_ONOFF=on ;; *) GPU_ONOFF=off ;; esac
case "${CPU_AUTO_FREQ:-false}" in true|on|yes|1) FREQ_ONOFF=on ;; *) FREQ_ONOFF=off ;; esac
case "${WITH_WIFI:-no}" in yes) WIFI_ONOFF=on ;; *) WIFI_ONOFF=off ;; esac
$SUDO tee "$MNT/etc/rk3188-release" >/dev/null <<REL
# 系统版本（构建时生成，勿手改）。查看：cat /etc/rk3188-release
NAME="${SYS_NAME}"
VERSION="${SYS_VER}"
VERSION_FULL="${SYSTEM_VERSION}"
PRETTY_NAME="${SYSTEM_VERSION} (${DISTRO} ${DISTRO_VER:-$CODENAME} / Linux ${KERNEL_VER}-rk3188)"
ID=rk3188
DISTRO="${DISTRO} ${DISTRO_VER:-$CODENAME}"
CODENAME="${CODENAME}"
KERNEL="linux-${KERNEL_VER}"
BUILD_RUN="${RUN_ID}"
BUILD_TIME="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
ROOTFS_SIZE="${ROOTFS_SIZE}"
ETH_MAC="${ETH_MAC:-DTS}"
GPU="${GPU_ONOFF}"
CPU_AUTO_FREQ="${FREQ_ONOFF}"
CPU_MAX="${CPU_MAX_MHZ:-full}"
CPU_MODE="${GOVERNOR}"
USB_WIFI="${WIFI_ONOFF}"
NETWORK="${NET_STACK}"
REL
$SUDO chmod 644 "$MNT/etc/rk3188-release"
# 验收脚本的“期望版本”：由构建时写入，syscheck 读它比对。
# 以前 syscheck 里把版本号写死（4.3.2），之后一路升到 4.3.8 都没人想起来改，
# 于是每次验收都报一条 "expected <4.3.2>" 的假警报。
$SUDO tee "$MNT/etc/rk3188-syscheck-expect" >/dev/null <<EXP
# 本镜像构建时的系统版本（由 build_rootfs.sh 写入，勿手改）。
# syscheck.sh 用它核对 /etc/rk3188-release 的 VERSION_FULL。
EXPECT_VERSION="${SYSTEM_VERSION}"
EXP
$SUDO chmod 644 "$MNT/etc/rk3188-syscheck-expect"
$SUDO tee "$MNT/etc/issue" >/dev/null <<ISSUE
${SYSTEM_VERSION}  \\n \\l
ISSUE
$SUDO chmod 644 "$MNT/etc/issue"
cp "$MNT/etc/issue" "$MNT/etc/issue.net" 2>/dev/null || true

# ---- 容量检查：默认 1G，装完必须留出余量，否则刷进去开机就 no space left ----
USED=$($SUDO df -P "$MNT" | awk 'NR==2 {gsub("%","",$5); print $5}')
log "rootfs 占用 ${USED}%（镜像大小 ${ROOTFS_SIZE}）"
if [ "$USED" -ge 95 ]; then
  die "rootfs 占用 ${USED}%，快撑爆了：把 rootfs_size 调大（当前 ${ROOTFS_SIZE}）"
elif [ "$USED" -ge 85 ]; then
  log "⚠️ 占用 ${USED}%，建议把 rootfs_size 调到 2G 留余量"
fi

# ---- 语言数据：在外层用构建机的 localedef 直接写进镜像（绕开 qemu）----
# 必须在删 qemu-arm-static 之前：glibc 版本不一致时的兜底要 chroot 进去跑。
log "编译 locale 数据（en_US.UTF-8 / zh_CN.UTF-8）"
gen_locales

# 仿真器与脚本副本不能留在镜像里
$SUDO rm -f "$MNT/usr/bin/qemu-arm-static" "$MNT/tmp/build_rootfs.sh"

audit_rootfs
$SUDO sync
umount_fs_img
trap - EXIT INT TERM

log "e2fsck 只读校验"
$SUDO e2fsck -fn "$ROOTFS_IMG" | tail -3 || true
ls -l "$ROOTFS_IMG"
log "rootfs.img 完成"
}

# 只验下载链路：解析文件名 + 下载 + sha256，不建镜像不挂载（本地和 CI 都能先跑一遍）
fetch_only() {
  fetch_base
  log "BASE_TARBALL = ${BASE_TARBALL:-（空）}"
  case "$BASE_TARBALL" in
    *.tar.gz|*.tar.xz) log "包类型可识别：${BASE_TARBALL##*.}" ;;
    *) die "不认识的包类型：<$BASE_TARBALL>" ;;
  esac
  log "下载链路 OK（未建镜像、未挂载）"
}

case "${1:-}" in
  --inner)      inner_main ;;
  --fetch-only) fetch_only ;;
  "")           main ;;
  *)            echo "用法：$0 [--inner|--fetch-only]" >&2; exit 2 ;;
esac
