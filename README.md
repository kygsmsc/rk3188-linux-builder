kygs-RK3188_V 4.3.19

给 **aDesk-STD-200H-s**（RK3188 瘦终端，板号 WI3310A_V20）移植的**主线 Linux** 系统。
在 GitHub Actions 上在线编译，产出可直接刷进机器的 `boot.img` / `rootfs.img`。

- 内核：Linux 6.12.117 主线 + 板级补丁
- 系统：Ubuntu 22.04.5 或 Debian 12，armhf
- 硬件：4×Cortex-A9 / 1GB DDR3 / 4GB eMMC / RTL8201F 网口 / MS7210 HDMI /
  ES8316 音频 / Mali-400 / Hantro 硬解 / AT8563S RTC / 无 WiFi

怎么把它从零做出来、每个参数为什么是这个值、踩过哪些坑 —— 全在
**[移植技术手册.md](移植技术手册.md)**。本页只讲"怎么用"。

**4.3.19 这版改了一件事 + 修了四处错 + 收尾加固四处 + 审计自身两处**（细节见 `VERSION`）：

- **新增选项「网卡管理方式」**（页面第 19 项）：
  - `networkd`（默认）= 与 4.3.18 完全一样，一个进程管有线和无线，最省内存；
  - `networkmanager` = 按 Armbian 带界面镜像的做法，NM 同时管有线和无线。
    选它之后 **CWNAS 的 WiFi 设置页才真的能改**（默认那档它只显示、改不了）。
- 修掉四处既有缺陷：`warn()` 未定义、内层用了不存在的 `$SUDO`、
  外层 `$WITH_WIFI` 没默认值、审计把 dns-sync 当成所有方案必需品。
- 修掉审计自身两处（首次 CI 跑红）：审计以普通用户运行、读不到 700 目录里的
  keyfile 而误报"缺 keyfile"（已改走 `$SUDO`）；`dbus.socket` 在基础镜像里没 enable，
  NM 会连不上系统总线（构建已显式 enable，审计改为硬失败）。
- 收尾加固四处：NM 档无条件装 `wpasupplicant`（否则 NM 认不出无线）、
  审计加查 `dbus`（NM 是 `Type=dbus`，没总线直接起不来）、
  `system-connections` 目录收到 700、`resolv.conf` 的注释与日志按栈分开写。
- 内核、设备树、分区、cmdline、开机流程**一个字节没动**；4.3.18 的四件事
  （Docker 内核网络 / 只留中英文 / 裁 208 个模块 / 源索引随镜像）全部保留。

---

## 1. 出包（约 20~40 分钟）

1. 把这个目录推到自己的 GitHub 仓库（`.github/workflows/build.yml` 必须一起推）。
2. 仓库页面 → **Actions** → 左侧 **kygs-RK3188** → 右侧 **Run workflow**。
3. 只改需要改的，其余保持默认（默认值就是本机验证过的配置）：

   | 选项 | 默认 | 说明 |
   |---|---|---|
   | 要出哪个系统 | both | Ubuntu 和 Debian 各出一个包 |
   | Ubuntu 版本 | 22.04.5 | 也可以 24.04.5 |
   | Debian 大版本 | 12 | 12=bookworm，13=trixie |
   | Debian 镜像日期 | 空 | 空=取最新；填 `20261217_05:34` 可固定 |
   | 内核版本 | 6.12.117 | kernel.org 正式版号 |
   | root 密码 | root123 | 4~32 位，不能含冒号/空格 |
   | 网口 MAC | 02:ad:3e:31:88:01 | 写进设备树；不是本地管理地址会给警告 |
   | USB 无线网卡 | 不勾 | 勾上才编无线驱动、装固件与 wpa_supplicant；见手册 8.7 |
   | 网卡管理方式 | networkd | `networkd`=4.3.18 原样，省内存；`networkmanager`=NM 管有线和无线，CWNAS 的 WiFi 页可改；见手册 8.9 |
   | 系统盘大小 | 1G | 装太满构建会报错并提示调大 |
   | Ubuntu 软件源 | 华为云 ports | armhf 必须用 ports 类源 |
   | Ubuntu 备用源 | ports.ubuntu.com | 主源连不上自动换 |
   | Debian 软件源 | 阿里云 | debian-security 自动派生 |
   | GPU 图形加速 | 勾 | 关掉 = lima 驱动与设备树节点一起关 |
   | 视频硬解 | 勾 | 关掉 = 没有 `/dev/video*` |
   | CPU 自动调频 | **不勾** | 不勾 = 固定频率最稳；勾上才谈"最高频率/运行策略" |
   | CPU 最高频率 | full | 只在勾了自动调频时生效 |
   | CPU 运行策略 | performance | 只在勾了自动调频时生效 |
   | HDMI 兼容补丁 | 勾 | 老显示器/长线更稳，非排查问题不要关 |

> ⚠️ **点「Re-run jobs」不会读你刚改的勾选**——它原样重跑最初那一次的输入。
> 改了任何选项（尤其 CPU 自动调频），必须回 Actions 页面重新点 **Run workflow**。
> 4.3.7 起，输入没传进来（空值）或认不出就**直接构建失败**并在日志里点明这一点；
> 构建日志里还有一行醒目横幅 `===== CPU 调频：开 / 关 =====`，刷机前先核这一行。

4. 跑完在 **Releases** 页拿包：`kygs-RK3188_V4.3.19-<系统>-<档位>-<策略>-<cpufreq|fixed891>.zip`。
   最后那段是**调频状态**：`cpufreq` = 勾了自动调频、频率会变；`fixed891` = 没勾、固定 891MHz。***扔包前先看这一段***。
   包里是 `boot.img`、`boot-720p.img`、`rootfs.img`、`dtb-*.dtb`、
   `parameter.txt`、`构建说明.txt`、`README.md`、`移植技术手册.md`。

---

## 2. 刷机

三种方式任选，细节见手册第 9 章。**刷 rootfs 会覆盖 `/root`，先备份。**

```
方式 A  RKDevTool（Windows，最省事）
        分区表 parameter.txt → boot 分区写 boot.img → rootfs 分区写 rootfs.img

方式 B  rkdeveloptool（Linux / macOS，命令行）
        rkdeveloptool db <loader>
        rkdeveloptool wl 0x2000 boot.img      # 扇区 0x2000 = 4MiB
        rkdeveloptool wl 0xC000 rootfs.img    # 扇区 0xC000 = 24MiB（不是 0x18000！）
        rkdeveloptool rd

方式 C  已在跑本系统的机器上热更新
        dd if=rootfs.img of=/dev/mmcblk1p1 bs=4M
```

`boot.img` 是 1080p60，`boot-720p.img` 是 720p60（原厂原生档）。两档共用同一份
`rootfs.img`，只换 boot 文件即可。

> **偏移别写错**：`rkdeveloptool wl` 的第三个参数是**扇区号**，不是字节。
> rootfs 必须落在 **0xC000 扇区（24MiB）**——这是内核 cmdline 里
> `blkdevparts=mmcblk1:-@24M(rootfs)` 写死的起点。写到 0x18000（48MiB）会
> 出现"刷写成功、开机卡在 unknown-block(0,0)"，因为 root= 指向的地方没有文件系统。
> 早期文档误写成 0x18000，已在这一版改正。

### 2.1 刷完机怎么用 WiFi（两块内容，先看自己是哪一档）

板上没有 WiFi 芯片，要用无线得插 USB 网卡，并且**构建时勾了「USB 无线网卡」**
（不勾就没编驱动，插卡也不会出 `wlan0`）。插好卡开机后先确认：

```sh
ls /sys/class/net                 # 应出现 wlan0
rfkill list                       # Soft blocked: yes 就 rfkill unblock wifi
```

然后按构建时选的「网卡管理方式」走：

| | networkd（默认） | networkmanager |
|---|---|---|
| 连网 | `wifi-connect.sh "SSID" "密码"` | `wifi-connect.sh "SSID" "密码"`（内部走 nmcli） |
| 看是否连上 | `iw dev wlan0 link` | `nmcli device wifi list` / `nmcli -f GENERAL.STATE device show wlan0` |
| 看拿到地址 | `ip -br addr show wlan0` | 同上（或 `nmcli -f IP4.ADDRESS device show wlan0`） |
| 配置存在哪 | `/etc/wpa_supplicant/wpa_supplicant-wlan0.conf` | `/etc/NetworkManager/system-connections/` |
| 改 SSID/密码 | 再跑一次 `wifi-connect.sh` | 再跑一次，或 `nmtui`，或 **CWNAS 的 WiFi 页面** |
| CWNAS 的 WiFi 页 | ❌ 只能看，改会报 500 | ✅ 能改 |

补一句：选了 `networkmanager` 时，构建会**无条件装上 `wpasupplicant`**（哪怕没勾
「USB 无线网卡」）—— NM 靠它才有扫描/连网能力，缺了 NM 只会说"Wi-Fi is disabled"。
但**要真的出现 `wlan0`，仍然必须勾「USB 无线网卡」**，那是编内核驱动，两件事。

**为什么默认那档改不了**：CWNAS 改设置时走 D-Bus 找 NetworkManager
（`org.freedesktop.NetworkManager`），系统里没有 NM 就直接 500；读状态走 `/sys`，
所以"能看见无线"和"改不了设置"同时成立。想让它能用，就得选 `networkmanager` 重构建。

两档共用的排障顺序（90% 的"没有 wlan0"都在第一条）：

```sh
dmesg | grep -i firmware         # Direct firmware load failed = 固件没落地
lsusb                            # 卡认到了没（RTL8188/8192/8821、MT7601、AR9271…）
ls /lib/firmware/rtw88 /lib/firmware/rtlwifi   # 固件目录在不在
```

---

## 3. 验收

刷完开机，把 `tools/syscheck.sh` 拷到板上跑：

```sh
scp tools/syscheck.sh root@<板子IP>:/root/
ssh root@<板子IP> 'sh /root/syscheck.sh --save'
```

输出全是 ASCII（控制台字体没有中文字形，写中文会变方块），逐项标
`[PASS]` / `[FAIL]` / `[WARN]` / `[info]`，有 FAIL 时退出码 1。
结果会存到 `/root/syscheck-<时间>.txt`。

判读方法见手册第 10 章。**全新的 4.3.19 系统应当 0 FAIL。**

---

## 4. 目录

```
.
├── README.md                 本页：怎么用
├── VERSION                   版本号规则、包含内容、已知问题、变更记录
├── 移植技术手册.md            从零复现的完整技术手册
├── build_rootfs.sh           rootfs.img 一条龙（单文件，含 chroot 内配置）
├── .github/workflows/build.yml   在线编译（内核 + dtb + boot.img + rootfs.img）
├── flash/
│   └── parameter.txt         分区表与内核命令行（loader 用）
├── kernel/
│   ├── configs/3188_defconfig   内核配置（唯一真源）
│   ├── dts/rk3188-adesk-std-200h-s.dts   板级设备树
│   └── patches/000{1..4}-*.patch         板级驱动补丁
└── tools/
    └── syscheck.sh           实机硬件验收脚本
```

---

## 5. 常见问题

**Q：插了 USB 无线网卡，没有 wlan0？**
先确认构建时勾了「USB 无线网卡」（不勾则连驱动都没编）。勾了仍没有，看
`dmesg | grep -i firmware`：出现 `Direct firmware load failed` 就是固件没落地，
查 `/lib/firmware/rtw88` 或 `/lib/firmware/rtlwifi`。再看 `rfkill list` 是不是
`Soft blocked: yes`。详见手册 8.7。

**Q：想让它更快，要勾哪个？**
eMMC 位宽/时钟和内存频率都已经到物理上限（手册 8.6 讲了为什么）。唯一还剩
一条：**把「CPU 自动调频」勾上，运行策略选 `performance`、最高频率填 `1608`**，
CPU 从 891MHz 升到 1.608GHz（约 +80%）。`performance` 只在开机时切一次电压，
之后不再周期性写 PMIC；真正会让 I2C 频繁写的是 `ondemand`。默认没勾，是历史
上排查死机时关的——v20 之后没再复现，但也没有根因证据，要不要开自行权衡。

**Q：怎么量性能有没有提升？**
手册 10.4 有现成命令（eMMC 顺序读写的 `dd`、CPU 的 `md5sum /dev/zero`），
改前改后各跑三次取中间值。

**Q：屏幕上什么都没有，但串口有日志？**
`console=tty0` 在 cmdline 里，fbcon 也没有延迟接管。若屏黑但串口正常，
先看 `dmesg | grep -i ms7210`，再确认刷的是 1080p 还是 720p 的 boot。

**Q：开机时间停在 2013 年或某个 10 月？**
`cat /sys/class/rtc/rtc0/name` 必须是 `rtc-hym8563`。若显示 `rk808-rtc`，
说明跑的不是 4.2.1（内核里 `CONFIG_RTC_DRV_RK808` 没关掉）。见手册 7.3。

**Q：U 盘插上没反应 / 只读？**
`dmesg | grep rk3188-usb`。NTFS 卷带 dirty 标志（Windows 没安全弹出）时
默认只读，回 Windows 安全弹出或跑 `chkdsk`；确认要冒险写入才
`touch /etc/rk3188-usb-force-rw` 后重插。

**Q：CWNAS 里能看见 WiFi，但点不动 / 报"启用 Wi-Fi 失败"？**
说明这版是 `networkd` 档，系统里没有 NetworkManager。CWNAS 改设置只会走
D-Bus 找 NM，找不到就 500（日志里是
`failed to list NM devices: The name org.freedesktop.NetworkManager was not provided
by any .service files`）。两种处理：临时用 `wifi-connect.sh "SSID" "密码"` 连；
或者重构建时把「网卡管理方式」选成 `networkmanager`，那个页面就能改了。见 2.1 与手册 8.9。

**Q：网口灯亮但没 IP？**
等 20 秒。原厂要 19.7 秒才 link up，本系统实测 13.3 秒。60 秒后仍无载波，
`eth0-recover` 会自动复位一次链路，`journalctl -t rk3188-net` 可查。

**Q：能跑 Docker 吗？**
能装能跑，但 1GB 内存下不建议。另外：任何依赖 HTTPS 证书校验的服务，都要先
确认系统时间是准的（`date` 与 `hwclock -r -f /dev/rtc0` 对得上），否则会报
`certificate expired` 或 `not yet valid`，跟系统本身没关系。

---

## 6. 改代码前先读这一条

`build.yml` 里有四处"硬断言"，分别盯着 cmdline、设备树形态、内核配置、
设备树编译产物。它们不是摆设：**任何一处不满足直接判构建失败**，
不会产出"看起来成功、刷上去起不来"的包。想绕过请先读懂它在防什么。
