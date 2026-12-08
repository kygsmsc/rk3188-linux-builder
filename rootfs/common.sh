#!/bin/bash
# ============================================================
# lib/common.sh — RK3188 纯净 rootfs 构建核心（三发行版）
#
# 修复记录：
#   [F1] BASE_TARBALL 文件名从 SHA256SUMS 探测
#   [F2] 支持 UBUNTU_ARCH
#   [F3] CODENAME 兼容三发行版
#   [F4] BASE_URL 用 CODENAME 拼完整路径
#   [F5] fetch 前校验缓存 tar 完整性
#   [F6] 三路分发
#   [F7] Armbian 提取时排除 /lib/modules
#   [F8] Debian 改用 LXC 预构建 rootfs.tar.xz
#   [F9] Armbian 通配符精确匹配 + release 自动降级
#   [F10] Debian: resolv.conf 符号链接导致 cp 失败 → 先删再拷
#   [F11] Armbian: rock-5b/archive 无 bookworm，自动降级到 trixie/resolute
# ============================================================
set -euo pipefail

MODE="${MODE:?请通过 build_rootfs.sh 调用}"
DISTRO="${DISTRO:-ubuntu}"
UBUNTU_VERSION="${UBUNTU_VERSION:-22.04.5}"
UBUNTU_ARCH="${UBUNTU_ARCH:-armhf}"
_UBUNTU_SERIES=$(echo "$UBUNTU_VERSION" | cut -d. -f1,2)

DEBIAN_SUITE="${DEBIAN_SUITE:-bookworm}"
DEBIAN_ARCH="${DEBIAN_ARCH:-armhf}"

ARMBIAN_BOARD="${ARMBIAN_BOARD:-rock-5b}"
ARMBIAN_RELEASE="${ARMBIAN_RELEASE:-trixie}"   # [F11] rock-5b 实际只有 trixie/resolute
ARMBIAN_BRANCH="${ARMBIAN_BRANCH:-current}"

MIRROR="${MIRROR:-http://repo.huaweicloud.com/ubuntu-ports}"

TARGET_HOSTNAME="${TARGET_HOSTNAME:-rk3188}"
CUSTOM_MAC="${CUSTOM_MAC:-}"
# ETH_MAC：固定 MAC 的最终值（build.yml 已算好默认值）。
# rootfs_inner.sh 用它写 /etc/emac-net.conf 的 MAC_ADDR，做 DTS 之外的运行时兜底。
ETH_MAC="${ETH_MAC:-}"
MINIMAL_MODE="${MINIMAL_MODE:-no}"
ROOT_PASSWORD="${ROOT_PASSWORD:-root123}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
LOCALES="${LOCALES:-en_US.UTF-8 zh_CN.UTF-8}"

if [ -z "${UBUNTU_CODENAME:-}" ]; then
  case "$DISTRO" in
    debian)  UBUNTU_CODENAME="${DEBIAN_SUITE}" ;;
    armbian) UBUNTU_CODENAME="${ARMBIAN_RELEASE}" ;;
    *)
      case "$_UBUNTU_SERIES" in
        20.04) UBUNTU_CODENAME="focal" ;;
        22.04) UBUNTU_CODENAME="jammy" ;;
        24.04) UBUNTU_CODENAME="noble" ;;
        *)     UBUNTU_CODENAME="jammy" ;;
      esac
      ;;
  esac
fi
export UBUNTU_CODENAME

BASE_URL="${BASE_URL:-}"
if [ "$DISTRO" = "ubuntu" ]; then
  if [ -z "$BASE_URL" ] || ! echo "$BASE_URL" | grep -qE "/${UBUNTU_CODENAME}/release/?$"; then
    BASE_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/${UBUNTU_CODENAME}/release"
  fi
fi

echo "==> [common.sh] DISTRO=$DISTRO  CODENAME=$UBUNTU_CODENAME  ARCH=$UBUNTU_ARCH"
echo "==> [common.sh] TARGET_HOSTNAME=$TARGET_HOSTNAME"
echo "==> [common.sh] CUSTOM_MAC=${CUSTOM_MAC:-(未设置)}  ETH_MAC=${ETH_MAC:-(未设置)}"
echo "==> [common.sh] MINIMAL_MODE=$MINIMAL_MODE"
[ "$DISTRO" = "ubuntu" ] && echo "==> [common.sh] BASE_URL=$BASE_URL  MIRROR=$MIRROR"
[ "$DISTRO" = "armbian" ] && echo "==> [common.sh] ARMBIAN_BOARD=$ARMBIAN_BOARD RELEASE=$ARMBIAN_RELEASE BRANCH=$ARMBIAN_BRANCH"

case "$MODE" in
  ttl) DEFAULT_ROOTFS_DIR="$(pwd)/pure_rootfs" ;;
  usb) DEFAULT_ROOTFS_DIR="$(pwd)/usb_pure_rootfs" ;;
  *)   exit 1 ;;
esac
ROOTFS_DIR="${ROOTFS_DIR:-$DEFAULT_ROOTFS_DIR}"
BASE_TARBALL=""
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; $SUDO -v 2>/dev/null || exit 1; fi
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

log() { echo "==> $*"; }

cleanup_mounts() {
  for m in tmp var/cache/apt/archives dev/pts dev sys proc; do
    $SUDO umount -lf "$ROOTFS_DIR/$m" 2>/dev/null || true
  done
  $SUDO umount -lf "$(pwd)/mnt_armbian_tmp" 2>/dev/null || true
}
trap cleanup_mounts EXIT INT TERM

# ============================================================
# Ubuntu
# ============================================================
resolve_base_tarball() {
  local sums="cache/SHA256SUMS"
  local probe=""
  if [ -f "$sums" ]; then
    probe=$(grep -oE "ubuntu-base-[0-9.]+-base-${UBUNTU_ARCH}\.tar\.gz" "$sums" 2>/dev/null | head -1 || true)
  fi
  if [ -n "$probe" ]; then BASE_TARBALL="$probe"; else
    BASE_TARBALL="ubuntu-base-${UBUNTU_VERSION}-base-${UBUNTU_ARCH}.tar.gz"
  fi
}

fetch_ubuntu_base() {
  if ! echo "$BASE_URL" | grep -qE "/${UBUNTU_CODENAME}/release/?$"; then
    BASE_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/${UBUNTU_CODENAME}/release"
  fi
  log "下载 Ubuntu Base $UBUNTU_VERSION ($UBUNTU_ARCH)..."
  mkdir -p cache
  wget -q --tries=3 --timeout=30 -O cache/SHA256SUMS "$BASE_URL/SHA256SUMS" 2>/dev/null || true
  resolve_base_tarball
  log "目标文件: $BASE_TARBALL"
  log "来源: $BASE_URL/$BASE_TARBALL"
  (cd cache
   [ -f "$BASE_TARBALL" ] && ! tar -tzf "$BASE_TARBALL" >/dev/null 2>&1 && rm -f "$BASE_TARBALL"
   wget -q -c --tries=5 --timeout=60 "$BASE_URL/$BASE_TARBALL" || exit 1
   if [ -f SHA256SUMS ] && grep -qF "$BASE_TARBALL" SHA256SUMS; then
     grep -F "$BASE_TARBALL" SHA256SUMS | sha256sum -c - || exit 1
   fi)
}

prepare_ubuntu_rootfs() {
  log "准备目录: $ROOTFS_DIR"
  $SUDO rm -rf "$ROOTFS_DIR"; mkdir -p "$ROOTFS_DIR"
  $SUDO tar --numeric-owner -xpf "cache/$BASE_TARBALL" -C "$ROOTFS_DIR"
  $SUDO chown root:root "$ROOTFS_DIR"
}

# ============================================================
# Debian — [F8] LXC 预构建 rootfs.tar.xz
# ============================================================
build_debian_rootfs() {
  log "下载 Debian $DEBIAN_SUITE ($DEBIAN_ARCH) rootfs from linuxcontainers.org..."

  local lxc_arch="${DEBIAN_ARCH}"
  local base="https://images.linuxcontainers.org/images/debian/${DEBIAN_SUITE}/${lxc_arch}/default"

  mkdir -p cache
  local tar_xz="cache/debian-${DEBIAN_SUITE}-${lxc_arch}-rootfs.tar.xz"

  if [ ! -f "$tar_xz" ]; then
    log "获取最新构建日期: $base/"
    local latest_date
    latest_date=$(wget -q -O - "$base/" 2>/dev/null \
      | grep -oE '[0-9]{8}_[0-9]{2}(%3A|:)[0-9]{2}/' \
      | sort -V | tail -1 | sed 's|/$||' || true)

    if [ -z "$latest_date" ]; then
      echo "❌ 无法获取 LXC Debian 构建日期"
      echo "   请访问: $base/"
      exit 1
    fi

    local date_encoded="${latest_date//:/%3A}"
    local url="${base}/${date_encoded}/rootfs.tar.xz"
    log "下载: $url"

    wget -q -c --tries=5 --timeout=600 "$url" -O "$tar_xz" || {
      echo "❌ LXC Debian rootfs 下载失败: $url"; exit 1
    }
  fi

  log "解压 LXC Debian rootfs..."
  $SUDO rm -rf "$ROOTFS_DIR"
  mkdir -p "$ROOTFS_DIR"
  $SUDO tar --numeric-owner -xJpf "$tar_xz" -C "$ROOTFS_DIR"
  $SUDO chown root:root "$ROOTFS_DIR"

  # LXC 镜像可能缺 systemd-sysv
  if [ ! -e "$ROOTFS_DIR/sbin/init" ] && [ -d "$ROOTFS_DIR/lib/systemd" ]; then
    log "修复 /sbin/init → systemd"
    $SUDO ln -sf /lib/systemd/systemd "$ROOTFS_DIR/sbin/init"
  fi

  log "Debian rootfs 提取完成（来源: LXC）"
}

# ============================================================
# Armbian — [F9][F11] 精确匹配 + release 自动降级
# 镜像站实际只有 trixie/resolute，没有 bookworm
# 文件名格式: Armbian_<ver>_<Board>_<release>_<branch>_<kernel>_minimal.img.xz
# ============================================================
build_armbian_rootfs() {
  log "构建 Armbian ${ARMBIAN_BOARD} ${ARMBIAN_RELEASE} (${ARMBIAN_BRANCH}) rootfs..."

  for t in losetup mount xz rsync wget; do
    command -v "$t" >/dev/null 2>&1 || {
      $SUDO apt-get update -qq
      $SUDO apt-get install -y -qq util-linux mount xz-utils rsync wget
    }
  done

  mkdir -p cache
  local tag="${ARMBIAN_BOARD}-${ARMBIAN_RELEASE}-${ARMBIAN_BRANCH}"
  local img_xz="cache/armbian-${tag}.img.xz"
  local img="cache/armbian-${tag}.img"

  if [ ! -f "$img_xz" ]; then
    local board_cap
    board_cap=$(echo "${ARMBIAN_BOARD}" | sed 's/./\U&/')
    local mirrors=(
      "https://mirrors.tuna.tsinghua.edu.cn/armbian-releases/${ARMBIAN_BOARD}/archive"
      "https://mirrors.bfsu.edu.cn/armbian-releases/${ARMBIAN_BOARD}/archive"
    )

    # [F11] release 候选列表：先用用户指定的，失败则按 trixie → resolute 降级
    local release_candidates=("${ARMBIAN_RELEASE}")
    for r in trixie resolute bookworm; do
      [ "$r" != "${ARMBIAN_RELEASE}" ] && release_candidates+=("$r")
    done

    local filename=""
    local url=""
    local matched_release=""

    for rel in "${release_candidates[@]}"; do
      log "尝试 release: $rel"
      for base in "${mirrors[@]}"; do
        log "  从镜像站查找: ${base}/"
        # 精确匹配 Armbian_<ver>_<Board>_<release>_<branch>_<kernel>_minimal.img.xz
        filename=$(wget -q -O - "$base/" 2>/dev/null \
          | grep -oE "Armbian_[0-9.]+_${board_cap}_${rel}_[a-z]+_[0-9.]+_minimal\.img\.xz" \
          | head -1 || true)
        if [ -n "$filename" ]; then
          url="${base}/${filename}"
          matched_release="$rel"
          log "  ✅ 找到: $filename"
          break 2
        fi
      done
    done

    # 最终兜底：任意包含 board + minimal 的文件
    if [ -z "$url" ]; then
      for base in "${mirrors[@]}"; do
        filename=$(wget -q -O - "$base/" 2>/dev/null \
          | grep -oE 'Armbian_[^"<>[:space:]]+\.img\.xz' \
          | grep "_${board_cap}_" \
          | grep '_minimal\.img\.xz$' \
          | sort -V | tail -1 || true)
        if [ -n "$filename" ]; then
          url="${base}/${filename}"
          log "（宽松匹配）找到: $filename"
          break
        fi
      done
    fi

    if [ -z "$url" ]; then
      echo "❌ 找不到 Armbian 镜像"
      echo "   板型: ${ARMBIAN_BOARD}"
      echo "   尝试过 release: ${release_candidates[*]}"
      echo "   请访问 https://mirrors.tuna.tsinghua.edu.cn/armbian-releases/${ARMBIAN_BOARD}/archive/ 确认"
      exit 1
    fi

    # 如果降级了，更新 tag 和文件名
    if [ -n "$matched_release" ] && [ "$matched_release" != "${ARMBIAN_RELEASE}" ]; then
      log "⚠️  release 降级: ${ARMBIAN_RELEASE} → ${matched_release}"
      ARMBIAN_RELEASE="$matched_release"
      UBUNTU_CODENAME="$matched_release"
      tag="${ARMBIAN_BOARD}-${ARMBIAN_RELEASE}-${ARMBIAN_BRANCH}"
      img_xz="cache/armbian-${tag}.img.xz"
      img="cache/armbian-${tag}.img"
    fi

    log "下载 Armbian 镜像: $url"
    wget -q -c --tries=5 --timeout=600 "$url" -O "$img_xz" || { echo "❌ 下载失败"; exit 1; }
  fi

  if [ ! -f "$img" ] || [ "$img_xz" -nt "$img" ]; then
    log "解压 Armbian 镜像..."
    xz -dkc "$img_xz" > "$img"
  fi

  log "挂载 Armbian 镜像提取 rootfs..."
  local loop_dev
  loop_dev=$($SUDO losetup -fP --show "$img") || { echo "❌ losetup 失败"; exit 1; }
  sleep 2

  local root_part
  root_part=$($SUDO lsblk -lnpo NAME,SIZE "$loop_dev" | sort -k2 -n | tail -1 | awk '{print $1}')
  if [ -z "$root_part" ]; then
    echo "❌ 找不到 rootfs 分区"; $SUDO losetup -d "$loop_dev"; exit 1
  fi

  $SUDO rm -rf "$ROOTFS_DIR"; mkdir -p "$ROOTFS_DIR"
  local mnt_tmp="mnt_armbian_tmp"
  rm -rf "$mnt_tmp"; mkdir -p "$mnt_tmp"

  $SUDO mount -o ro "$root_part" "$mnt_tmp" || {
    echo "❌ 挂载失败"; $SUDO losetup -d "$loop_dev"; exit 1
  }

  $SUDO rsync -aHAX \
    --exclude=/proc/* --exclude=/sys/* --exclude=/dev/* \
    --exclude=/run/* --exclude=/tmp/* \
    --exclude=/var/cache/apt/archives/* \
    --exclude=/lib/modules/* \
    --exclude=/etc/armbian \
    --exclude=/etc/firstboot.d \
    --exclude=/etc/armbian-firstlogin \
    --exclude=/var/log/* \
    "$mnt_tmp/" "$ROOTFS_DIR/"

  $SUDO umount "$mnt_tmp"; rmdir "$mnt_tmp"
  $SUDO losetup -d "$loop_dev"
  $SUDO chown root:root "$ROOTFS_DIR"
  log "Armbian rootfs 提取完成 (release=${ARMBIAN_RELEASE})"
}

# ============================================================
# Chroot 环境（[F10] 修复 resolv.conf 符号链接）
# ============================================================
setup_chroot_env() {
  log "准备 Chroot 环境..."
  if [ ! -f /usr/bin/qemu-arm-static ]; then
    echo "❌ 未找到 /usr/bin/qemu-arm-static"; exit 1
  fi
  $SUDO cp /usr/bin/qemu-arm-static "$ROOTFS_DIR/usr/bin/"
  command -v update-binfmts >/dev/null 2>&1 && $SUDO update-binfmts --enable qemu-arm 2>/dev/null || true

  # [F10] 先删掉目标 resolv.conf（LXC 镜像里是符号链接），再复制
  $SUDO rm -f "$ROOTFS_DIR/etc/resolv.conf"
  $SUDO cp /etc/resolv.conf "$ROOTFS_DIR/etc/resolv.conf"

  $SUDO mkdir -p "$ROOTFS_DIR"/{proc,sys,dev,dev/pts,tmp,var/cache/apt/archives}
  $SUDO mount -t proc proc "$ROOTFS_DIR/proc"
  $SUDO mount -t sysfs sysfs "$ROOTFS_DIR/sys"
  $SUDO mount -o bind /dev "$ROOTFS_DIR/dev"
  $SUDO mount -o bind /dev/pts "$ROOTFS_DIR/dev/pts"
}

write_inner_script() {
  log "生成 Chroot 内配置脚本..."
  chmod +x "$LIB_DIR/rootfs_inner.sh"
  $SUDO cp "$LIB_DIR/rootfs_inner.sh" "$ROOTFS_DIR/tmp/rootfs_inner.sh"
  # 第 102 轮：音量工具直接装进 rootfs。
  # 不能走 /tmp —— rootfs_inner.sh 开头会 mount tmpfs 覆盖 /tmp，
  # 放进去的文件在 chroot 里根本不存在。
  $SUDO mkdir -p "$ROOTFS_DIR/usr/local/bin"
  $SUDO install -m 755 "$LIB_DIR/../tools/audio-vol" \
      "$ROOTFS_DIR/usr/local/bin/audio-vol"
  # 第 104 轮：开机预热脚本同样直装，绕开 chroot 里被 tmpfs 覆盖的 /tmp
  $SUDO install -m 755 "$LIB_DIR/../tools/audio-warmup" \
      "$ROOTFS_DIR/usr/local/bin/audio-warmup"
}

run_inner() {
  log "在 Chroot 中执行安装配置..."
  $SUDO chroot "$ROOTFS_DIR" /usr/bin/env \
    MODE="$MODE" DISTRO="$DISTRO" MIRROR="$MIRROR" HOSTNAME="$TARGET_HOSTNAME" \
    ROOT_PASSWORD="$ROOT_PASSWORD" TIMEZONE="$TIMEZONE" LOCALES="$LOCALES" \
    UBUNTU_CODENAME="$UBUNTU_CODENAME" CUSTOM_MAC="$CUSTOM_MAC" \
    ETH_MAC="$ETH_MAC" \
    MINIMAL_MODE="$MINIMAL_MODE" \
    DEBIAN_SUITE="$DEBIAN_SUITE" \
    ARMBIAN_RELEASE="$ARMBIAN_RELEASE" \
    /bin/bash /tmp/rootfs_inner.sh
}

finish() {
  cleanup_mounts
  $SUDO rm -f "$ROOTFS_DIR/tmp/rootfs_inner.sh" "$ROOTFS_DIR/usr/bin/qemu-arm-static" 2>/dev/null || true
  log "rootfs 发版前审计"
  local FAIL=0
  local SUSPECT=(
    "root/mv100" "root/sdat2img" "root/simg2img" "root/sparse_info"
    "root/work" "root/original_usb" "root/www_raw" "root/mv100.zip"
    "www_raw.ext4" "backup-32.gz" "sdat2img.py" "simg2img.py"
    "p9-rootfs.img" "p8-backup.img" "qemu-arm-static"
  )
  for s in "${SUSPECT[@]}"; do
    [ -e "$ROOTFS_DIR/$s" ] && { echo "❌ 可疑: $s"; FAIL=1; }
  done
  local BAD_ROOT
  BAD_ROOT=$($SUDO find "$ROOTFS_DIR/root" -mindepth 1 -maxdepth 1 \
      ! -name '.bashrc' ! -name '.profile' ! -name '.bash_logout' \
      ! -name '.cache' ! -name '.local' 2>/dev/null)
  [ -n "$BAD_ROOT" ] && { echo "❌ /root 非标准:"; echo "$BAD_ROOT"; FAIL=1; }
  local TMP_COUNT
  TMP_COUNT=$($SUDO find "$ROOTFS_DIR/tmp" -mindepth 1 2>/dev/null | wc -l)
  [ "$TMP_COUNT" -ne 0 ] && { echo "❌ /tmp 非空"; FAIL=1; }
  if [ "$FAIL" -ne 0 ]; then exit 1; fi
  echo "✅ 审计通过"
  local SIZE
  SIZE="$($SUDO du -sh "$ROOTFS_DIR" | cut -f1)"
  echo "✅ ${MODE} 版 ${DISTRO} 构建完成: $ROOTFS_DIR ($SIZE)"
}

main() {
  log "开始构建 ${MODE} 版 ${DISTRO} 纯净根文件系统"
  case "${DISTRO}" in
    debian)  build_debian_rootfs ;;
    armbian) build_armbian_rootfs ;;
    ubuntu|*) fetch_ubuntu_base; prepare_ubuntu_rootfs ;;
  esac
  setup_chroot_env
  write_inner_script
  run_inner
  finish
}
