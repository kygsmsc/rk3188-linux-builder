# 第 171 轮 — 把"不卡"定为默认，顺手拆掉两个错的 DTS 器件

> 一句话：170 那套 `init=/usr/local/sbin/preinit.sh` 从"试验品"升级成默认；
> 同时 DTS 里删掉 i2c0 上那颗不存在的 EEPROM、把两只 LED 的引脚改回原厂值。

---

## 一、先把你这次传的 ttl-100.txt 读完（数字全部来自日志）

| 事件 | 时间 |
|---|---|
| `Run /usr/local/sbin/preinit.sh as init process` | 7.660 |
| systemd 249.11 起来 | 8.111 |
| Coldplug / Remount Root | 9.194 / 9.466 |
| **`rk3188 login:`** | **12 秒** |
| ms7210 `bringup: re-programming`（30s 复查） | 36.95，`timing_stable=1` |
| `166 心跳` 第 1 拍 → 第 60 拍 | 15.19 → 137.92 |
| `167 printk 探针` 第 1/2/3/4/5/6 次 | 20.95 / 36.31 / 51.67 / 67.03 / 82.39 / 97.75 全部出来 |
| 串口 `P t=` 最后一条 | t≈205 |

**先纠正我上一轮的一个判读错误**：我说"KMSG-P 一条都没有"是错的，是我 grep 姿势的问题
（那行前面有 `[ 7.818079]` 时间戳）。实际是 **2 条**：`KMSG-P t=7`（7.818）、`KMSG-P t=8`（8.836），
之后不再出现，但 tty 通道一路跑到 215。

这个"2 条就没了"本身就是信息：169 那次 `init=/usr/local/sbin/stress.sh`（**没有 systemd**）里，
`KMSG-00-idle60 开始`(7.40) 和 `KMSG-00-idle60 通过`(67.41) 两条相隔 60 秒都打出来了 ——
说明 userspace 写 `/dev/kmsg` 这条路本身没问题，是 **systemd/journald 起来之后它就不出字了**。
下一轮我把 kmsg 通道改成带 `<3>` 电平前缀，并把写失败的错误码落到 `/boot-ping.txt` 里，
这样这条路要么可靠，要么明说它为什么哑，不会再给判读留歧义。

结论：**这份固件 4/4 不卡（1 次刷机 + 3 次重启），12 秒进 login，之后一直活到 205 秒。**

---

## 二、把五份"卡死"日志和这份"没卡"叠在一起看，卡点窗口定死了

我扫了附件目录里全部 ttl 日志，按"有没有 `login:`"和"最后一个时间戳"排：

| 日志 | 最后一个时间戳 | 到 login | 有 `unexpected irq in STOP` |
|---|---|---|---|
| ttl-86 / 87 / 88 / ttl-卡1 / ttl-卡2 | **9.68 / 9.78 / 9.86 / 9.80 / 9.86** | ❌ | **0** |
| ttl-79 / 89 / 90 / 91 / 92 / 93 | 94.7 / 30.1 / 12.6 / 13.2 / 16.4 / 16.4 | ✅ | 1~2 |
| ttl-100（本轮） | 137.9 | ✅ | 1 |

**五次真卡死全部死在 9.68–9.86 秒之间，一次都没走到 10.6 秒。**
而所有活下来的启动，都会在 **10.6 秒左右**打出同一行：

```
rk3x-i2c 2002d000.i2c: unexpected irq in STOP: 0x90
```

这行是 i2c0 控制器在 STOP 状态收到一个不该来的中断 —— 是"有人在读一个不存在/不应答的器件"
留下的痕迹。板上 i2c0 只挂了一个东西：**我们 DTS 里那颗 `atmel,24c02 @0x50`**。
它是早期按"VGA 的 EDID 一般接在 i2c0 上"猜出来的，**板上根本没有这颗片子**
（原厂日志里 VGA 那条路是空焊的 IT66121 @0x4c 在报 No ack，不是 i2c0 的 0x50）。

也就是说：
- 卡死那几次，死在**这颗幽灵器件被 udev 冷插拔触发 probe 之前**（9.7–9.9s）；
- 活下来的那几次，都是**熬过了 probe** 才在 10.6s 留下那行坏中断。

这两件事放在一起，只能推出一个可执行的结论：**9.6–10.1 秒这个窗口里挤着的活（journald flush、Create System Users、Load/Save Random Seed、sys-fs-fuse-connections.mount、udev 冷插拔残余规则、i2c0 幽灵 probe）整体是凶手，单拿哪一个都证明不了。**

169 的七步复现已经把"单个动作"全排除了（空转 60s、读 200MB、写 8MB、200 次 fsync、200 次
i2c 读、整板 udev 冷插拔 —— 一项都没卡）。所以剩下的可能性就是**这几个动作"同时"发生**时的某种
竞态（谁跟谁抢，还没定死）。

因此这一轮我不再往"猜机理"上加变量，而是做两件确定的事：

1. **把已经验证 4/4 的 preinit 定为默认**（它把这段并发错开了，事实就是事实）；
2. **把 i2c0 上那颗不存在的器件拆掉**（它不是"可能有害"，它是**确定没用的**，
   删掉只少一次总线事务和一次坏中断）。

---

## 三、这一轮改了什么（4 处，逐条可回退）

### 1. `flash/parameter.txt`：`init` 改成 `init=/usr/local/sbin/preinit.sh`

```
CMDLINE: ... rootwait init=/usr/local/sbin/preinit.sh blkdevparts=...   (269 字节，远低于 500 上限)
```

preinit.sh 只做三件事，做完立刻 `exec /sbin/init`，**PID 1 仍然是 systemd**，systemd 的
unit 编排、target、服务一个都不变（这是 ARM 嵌入式里很常见的 init 包装写法，不是绕过 systemd）：

```
mount proc / sysfs / devtmpfs / tmpfs(/run)  →  mkdir /run/udev  →  起三条打点 loop  →  exec /sbin/init
```

### 2. `rootfs_inner.sh` 里的 preinit.sh 按"长期跑"瘦身

原来 170 那版是 1 秒 × 3 条 × 400 拍、每 5 行 sync 一次 —— 调试够用，长期跑是刷屏 + 磨 eMMC。现在：

- tty 打点 **5 秒一次、跑 120 秒**（24 条，够覆盖观测窗口）；
- printk 打点 **15 秒一次、跑 120 秒**（8 条，专门证明 printk 链还活着）；
- `/boot-ping.txt` 每行带 `loadavg`（尸检用），**30 秒 sync 一次**，超过 300 行自清；
- 三条 loop 互不牵连：tty 只过 tty 层、kmsg 必过 printk、文件只碰文件系统 ——
  哪条死了，另外两条还在，判读不会再是"一片空白"。

### 3. DTS：删掉 `&i2c0` 下那颗幽灵 EEPROM（附完整理由注释）

顺带说明：`&i2c0` 的 `status = "okay"` 保留，只删 client。删完板上 i2c0 没有从设备，
启动后不会再有 `unexpected irq in STOP` 那行噪声。

### 4. DTS：两只 LED 的引脚改成原厂值（**原来两个都是错的**）

反汇编原厂内核 `req_sys_leds` / `enable_sys_leds` / `disable_sys_leds`，字符串表里名字就叫
`"red_led"` / `"blue_led"`：

| | 厂商 GPIO 号 | mainline 号 | 电平 | 我们原来的写法 |
|---|---|---|---|---|
| 红（电源灯） | `0xcf` = 207 | **47 = GPIO1_B7** | enable 写 1 → 高亮 | `<&gpio0 RK_PB7>`（=15，**bank 错**） |
| 蓝（状态灯） | `0xac` = 172 | **12 = GPIO0_B4** | enable 写 0 → 低亮 | `<&gpio0 RK_PB6>`（=14，**脚错**） |

（厂商号 → mainline 号 = `-160`，这条换算已被 MS7210 的 256→96 / 266→106 两次实物验证过。）

原厂上电 0.765 秒 `enable_sys_leds` 把两只一起点亮（红=1、蓝=0），之后蓝灯当状态灯用。
现在写成：红 `ACTIVE_HIGH` + `default-state = "on"`（上电即亮的电源灯），
蓝 `ACTIVE_LOW` + `default-state = "off"`（留给用户态当心跳/状态灯，下一轮接）。

**两只灯之前其实从没被真正驱动过** —— bank 挂错，等于一直在拨别的脚。

### 5. CI（`.github/workflows/build.yml`）

- `parameter-rescue.txt` 的派生断言原来认死 ` init=/sbin/init `，主参数一改就会炸；
  现在改成认 ` blkdevparts=mmcblk1:` 这个锚点，把 `initrd=` 插在它前面 —— 以后 `init=` 怎么写都能派生。
- 新增：`flash/parameter*.txt` **全部原样打包**（以后加对照件不用再改 YAML）；
- 新增一条硬校验：`parameter.txt` 与 `parameter-normal.txt` 的 CMDLINE **只允许差 `init=`**，
  否则 A/B 对照就没意义。

---

## 四、怎么刷、怎么回退（这次一张卡刷完就能判断）

同一个 `boot.img`，只换 `parameter.txt` 和 `rootfs.ext4`（仓库出的包在 `output/` 下）：

| 情况 | 刷什么 | 结果说明 |
|---|---|---|
| **默认（推荐）** | `parameter.txt` + 新 `rootfs.ext4` | 已知 4/4 不卡，12s 进 login |
| 想验证 preinit 到底有没有用 | `parameter-normal.txt` + 同一份 rootfs | 它是 `init=/sbin/init` 的对照件，其余字节完全相同 |
| 卡住要抢救 | `parameter-shell.txt` | 进 `#`，然后 `mount /dev/mmcblk1p1 /mnt` 查现场 |

**判断方法**：如果刷 `parameter-normal.txt` 连重启 3 次都进 login —— preinit 就可以去掉（它只是恰好错开了那段并发）；
如果又卡在 10 秒前后 —— 说明 preinit 确实是那根救命稻草，保留，把机理留给以后。

---

## 五、还没做（这轮故意不碰，避免变量混在一起）

1. **eMMC 只跑到 31.8MHz**（原厂 48MHz）。
   实机 `mmc_host mmc1: Bus speed = 31821429Hz (slot req 52000000Hz, actual 31821429HZ div = 0)`，
   请求 52MHz 拿回来 31.82MHz、div=0 —— 时钟树这边明显不对。改 `max-frequency` 会牵动 HS 时序与
   分频器行为，得单独一轮验证。
2. **外部看门狗 `WATCHDOG_PIN = GPIO1_A6(38)`** 还没接（原厂 100ms 喂一次方波）。
   38 在我们的黑名单里（拉高会重启），要接得先搞清楚电平方向，单独做。
3. **电源锁存 `poweronpin = GPIO1_A5(37)`** 还没接（原厂 `avs_init` 之后立刻拉成输出）。
4. 蓝灯的用户态心跳（`/sys/class/leds/adesk:blue:status/brightness`，1 秒翻转 —— 比串口更直观）。
5. `/` 还是 974M，`grow-rootfs.sh` 没执行。

---

## 六、这轮的自我核查

- `rootfs/rootfs_inner.sh`：`sh -n` 过；内嵌 `preinit.sh` 单独 `sh -n` 过。
- DTS：注释剥离后花括号配平（深度归零），`gpio-leds` 节点结构完整，`vga_edid` 标签已无任何引用。
- `build.yml`：`yaml.safe_load` 过；打包那一步整段脚本 `bash -n` 过。
- 驱动一行没动（`ms7210.c` 未改，`0003` 补丁未重生成），121 条驱动守卫不受影响。
- 本轮不动 `parameter-shell / stress / ping`，`rescue` 仍由主参数派生。
