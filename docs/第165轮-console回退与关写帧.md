# 第 165 轮：console 回退 + 写帧关闭

## 一、你给的对照表是本轮唯一依据

| 固件 | CMDLINE 的 console | 写帧内存 | 卡不卡 |
|---|---|---|---|
| 160 v2 | `console=ttyS2,115200 console=tty0` | **没写**（memremap 返回 NULL，一个像素没进去） | 不卡 |
| 160 v3 | 同上 | **真写了** 3.6MB + 清 L1/L2 | 首次不卡，之后一直卡 |
| 161 | 顺序调反（tty0 在前）→ `/dev/console` 变成串口 | 真写（bringup 后约 11.9s） | 每次必卡 |
| 162 | 删掉 tty0 | 真写 | 每次必卡 |
| 163（你现在这版） | 只有 ttyS2 | 真写（约 63s） | 每次必卡 |

两个可能的变量，都在 161 之前后被动过：

1. **`/dev/console` 指向**（160 系是电视，161 起是串口）；
2. **往扫描内存写帧 + 清缓存**（160 v2 没做成，v3 起做成了）。

## 二、本轮的处置：先把 console 退回 160 系那一版（只改一行）

`flash/parameter.txt` 的 CMDLINE 现在是：

```
earlyprintk console=ttyS2,115200 console=tty0 root=/dev/mmcblk1p1 rootfstype=ext4 rw rootwait init=/sbin/init ...
```

和 160 v2/v3 逐字一致，**并且没有 164 我加的 `systemd.log_level=debug`**。这样 `/dev/console` 指回电视，systemd 的日志写 fbcon，串口只剩内核消息 —— 就是那两版"能进 login"的形态。

## 三、165 的内核同时还关掉了"写帧"

`ms7210_fb_paint_all()` 现在**默认根本不会被调用**：

- bringup 里那段刷帧第 162 轮就撤了；
- 心跳里 `if (n == 12 && diag)` 才刷，而 `diag` 默认 0（要看就 CMDLINE 加 `ms7210.diag=1`）；
- 裸 UART 直写 `0x20064000` 那条野路子也只在 `diag=1` 时才碰（它绕过 8250 的 port 锁，本身就有把串口搅死的风险，而信息量 `/boot-trace.txt` 已经能给）；
- 心跳仍每 5s 往 `/boot-trace.txt` 追加 `B<n> j=... pid1=<等待点>`，纯文件 I/O，卡住时也能事后读。

所以 165 = **不写帧内存 + console 回电视 + 只留落盘心跳**，最接近 160 v2 那个"不卡"的状态。

## 四、刷的顺序（两步，别跳）

**第一步（只刷 `#2 Parameter`，内核不动，一行变量）**
用这次的 `parameter.txt`，看能不能到 `rk3188 login:`。
- 能到 → 元凶就是 `/dev/console` 指向串口这条，问题定位完成，而且电视上系统日志也回来了；
- 还是卡 → 进第二步。

**第二步（刷 `#2 Parameter` + `#3 boot`）**
换成 165 的 boot.img，它把写帧彻底关掉。这一步过了，说明是写帧/清缓存那条线。

无论哪步进了 login，先跑一下：

```
# cat /boot-trace.txt
# dmesg | grep -i "cold-boot-gate\|emac\|phy" | tail -20
# systemctl --failed --no-pager
```

`/boot-trace.txt` 里如果出现 `B1 j=8000 …` 到 `B10` 这样的连续行、而串口早停了，那就说明内核一直活着、卡的是 printk/console 那条链，方向就更明确了。
