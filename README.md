kygs-RK3188_V 4.3.18

给 **aDesk-STD-200H-s**（RK3188 瘦终端，板号 WI3310A_V20）移植的**主线 Linux** 系统。
在 GitHub Actions 上在线编译，产出可直接刷进机器的 `boot.img` / `rootfs.img`。

- 内核：Linux 6.12.117 主线 + 板级补丁
- 系统：Ubuntu 22.04.5 或 Debian 12，armhf
- 硬件：4×Cortex-A9 / 1GB DDR3 / 4GB eMMC / RTL8201F 网口 / MS7210 HDMI /
  ES8316 音频 / Mali-400 / Hantro 硬解 / AT8563S RTC / 无 WiFi

怎么把它从零做出来、每个参数为什么是这个值、踩过哪些坑 —— 全在
**[移植技术手册.md](移植技术手册.md)**。本页只讲"怎么用"。

**4.3.18 这版改了四件事**（细节见 `VERSION`）：
- 内核补上 `NETFILTER` / `BRIDGE` / `nf_tables` 与 `CGROUP_FREEZER` —— 之前整块没编，
  Docker 一启动就 exit 1（界面只显示"启动超时"）；本版只补内核底座，不预装 docker；
- 语言只留中英、**默认中文**、时区上海，并且第一次真正跑了 `locale-gen`
  （之前系统只有 C/POSIX，中文文件名是问号）；
- 砍掉 208 个板上不存在硬件的驱动模块（音频 codec 166 个、老式无线、交换机、红外等），
  `/lib/modules` 从 445 个模块降到 237 个；
- 源索引随镜像走（`KEEP_APT_LISTS` 默认 1），**刷完机可直接 `apt install`**，
  不用先联网 `apt update`；`iptables` 也一并装好。代价约 +25~40MB，
  想要 4.3.17 的瘦身口径就设 `KEEP_APT_LISTS=0`。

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

4. 跑完在 **Releases** 页拿包：`kygs-RK3188_V4.3.18-<系统>-<档位>-<策略>-<cpufreq|fixed891>.zip`。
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

判读方法见手册第 10 章。**全新的 4.2.1 系统应当 0 FAIL。**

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
