# 第 167 轮：关掉 fbcon —— printk 只剩串口一条路

## 一、你这句话把范围缩到只剩一处

> 卡住的时候，网口灯还是 3 秒一次绿→橙地循环。

那个 3 秒节奏是 `emac-netd.sh` 里 `link_cycle()` 的 `sleep 2` + `sleep 1`。它还在跑，说明：

- 进程调度正常、`sleep`/`ip` 能执行、rootfs 能读 —— **用户态活着**；
- systemd 早就过了 10 秒那个坎（`emac-net` 排在 cron/dbus 之后）；
- **死的不是机器，是 printk / 控制台**。

于是"要不要再猜驱动、DDR、eMMC"全部作废。范围只剩控制台这一条：

`printk` 会把每一条消息**同时送给所有已注册的控制台**。只要其中一个控制台的写回调不返回，`console_lock` 就一直被占着，串口和电视会**一起**哑掉 —— 这正是 163/164/166 心跳跟着日志一起消失的原因（心跳走的是 `dev_err`，它自己就在那条被堵死的路上）。

现在注册的控制台只有两个：**8250（ttyS2）** 和 **fbcon（DRM fbdev 的帧缓冲控制台）**。其中 fbcon 的写会绕进 DRM 的 fbdev 脏页 → 原子提交这条链，而 155 轮实测 VOP 的 `INT_STATUS` 和 `line_flag` 是冻住的（扫帧照常、中断不报）。一个等待 vblank/flip-done 的提交等不到事件，就地卡住，console_lock 再也放不出来。

## 二、167 做了什么

1. **编译期关掉 fbcon**：`# CONFIG_FRAMEBUFFER_CONSOLE is not set`。printk 之后只走 8250 一个控制台，不再经过 DRM 的提交路径。
2. **CMDLINE 去掉 `console=tty0`**：只剩 `console=ttyS2,115200`。fbcon 都没了，留着 tty0 等于把 journald 的输出写进一个没有显示驱动的 dummy 控制台，只会再次把人带偏。
3. 保留**独立心跳线程**（`/boot-trace.txt` 每 2s 一行 + 裸 UART `[H<n>]`，仍不碰 printk），并把 printk 探针改成 **14s / 30s / 60s 三次**，这样不仅看 11s 那道坎，也看后面会不会再哑。
4. rootfs 里加了一条一次性探针服务 `tty-selftest.service`：15s / 30s / 60s 各往 `/dev/ttyS2` 写一行 `TTYTEST`。用户态写 tty 走的是 tty 层（`tty_lock` + `port->lock`），**不碰 console_lock**。

## 三、这一轮的电视先不出字

fbcon 关掉以后，电视上不会再有滚动日志（那是 fbcon 画的）。这是有意的取舍：**先拿到"每次都能进 login"**。显示通路本身一行没动，要看彩条随时在 CMDLINE 加 `ms7210.diag=1`，30 次心跳（约 60s）时会刷开机帧。等不卡这件事定案，下一轮再用"我们自己往 fb 里画字"的方式把电视上的字接回来，那条路完全不碰 console_lock。

## 四、刷法

**三件一起刷**（这轮 rootfs 有改动，不能只刷 parameter）：
`#2 Parameter` + `#3 boot` + `#6 rootfs`（按你手上工具的编号）。

然后：

1. 第一次上电能到 `rk3188 login:` 吗？
2. **再断电重启、长按电源键重启各来一次**，看是不是每次都能到 login；
3. 如果还是停在 10 秒左右，把串口整段贴回来，重点看三样：
   - `TTYTEST 15s/30s/60s` 有没有出现；
   - `167 printk 探针 1/2/3` 有没有出现；
   - 用 `parameter-shell.txt` 进去 `cat /boot-trace.txt`，看 `H` 行到第几次断。

判读：

| 现象 | 结论 |
|---|---|
| 每次都能进 login | fbcon 就是凶手，问题结案 |
| 又卡住，但 `TTYTEST` 出现、printk 探针不出 | console_lock 仍被别的东西抱住（不是 fbcon） |
| 又卡住，`TTYTEST` 也不出 | 8250 串口自己的 `port->lock` 被占死，问题在串口控制台 |
| 又卡住，`H` 行也断 | 这次是真死机，同一行的 `D:` 名单直接点名 |

## 五、v2 修的三个编译错误（就是你这次 CI 报的）

| 报错 | 原因 | 修法 |
|---|---|---|
| `implicit declaration of ms7210_trace_line` + `static declaration follows non-static` | 心跳线程那段插在 `ms7210_fb_paint_all()` **之前**，而函数体定义在它之后，C 看到的是隐式声明 | 在 paint 函数之前加一行前置声明 `static void ms7210_trace_line(const char *s);` |
| `unknown escape sequence: '\/'` | D 状态扫描那行的格式串写成了 `" D:%s\/%d"`（多了一个反斜杠） | 改成 `" D:%s/%d"` |
| `unused variable 'ms'` | 心跳线程只写文件 + 裸 UART，用不到设备指针 | 保留参数、声明区补 `(void)ms;`（放在所有声明之后，避开 `-Wdeclaration-after-statement`） |

另外你日志里那 233 个"被丢弃"的符号是 defconfig 里历史遗留的无效项（`SND_SOC_WM8994` 这类老名字、`FB_CFB_FILLRECT` 这类已随 fbcon 一起没了的选择项），历来只告警不拦构建；这轮 `CONFIG_FRAMEBUFFER_CONSOLE 已关闭` 那条新守卫是绿的，说明 defconfig 这边没问题。
