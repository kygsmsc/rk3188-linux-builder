# 第 92 轮：USB host 控制器 hibernation 修复 + 门禁停机点提前

日期：2026-12-04　对象：RK3188 aDesk-STD-200H-s（WI3310A_V20）

---

## 一、本轮结论（一句话）

前 5 个 USB 口全灭，**不是 FE2.1 芯片坏、也不是 12MHz 晶振坏**，而是
**dwc2（101c0000）在开机约 5.5 秒时进入了 hibernation（深度掉电）**，
从此整块寄存器读回 0、写入被丢弃、PHY 下拉关闭，端口永远回不来。

---

## 二、实机证据链（用户 2026-12-04 实测）

1. `busybox` 不存在，改用 python mmap 读物理地址：

   | 地址 | 含义 | 读数 |
   |---|---|---|
   | `0x10180440`（usb_otg@10180000，第 6 口，好的） | HPRT0 | `0x1000` → bit12 PrtPwr=1 |
   | `0x101c0440`（usb_host@101c0000，hub 挂这路） | HPRT0 | `0x0` |
   | `0x101c0000/0x4/0x14/0x400/0x404` | GOTGCTL/GINTSTS/HCFG 等 | **全 0** |

2. 手工把 bit12 写 1：`0x0 -> 0x0`，**写入被硬件丢弃**（不是被驱动改回）。

3. `runtime_status=unsupported` → 该设备根本没开运行时电源管理，
   所以不是 RPM 挂起。

4. 时钟全部在跑，排除时钟门控：

   ```
   hclk_usbotg1   1 1 0  101c0000.usb  otg      ← enable_cnt=1
   hclk_usbotg0   1 1 0  10180000.usb  otg
   sclk_otgphy1   1 1 0  usb-phy@11c   phyclk
   sclk_otgphy0   1 1 0  usb-phy@10c   phyclk
   ```

5. dmesg 时间线（关键三行）：

   ```
   [2.012676] dwc2 101c0000.usb: irq 37, io mem 0x101c0000     ← 初始化成功
   [5.519232] usb usb2-port1: connect-debounce failed         ← 一次失败的连接
   [5.531464] dwc2 101c0000.usb: Suspend wasn't generated      ← 进入 hibernation
   ```

   `Suspend wasn't generated` 这句在主线内核里**只有一个出处**：
   `drivers/usb/dwc2/hcd.c` 的 `dwc2_host_enter_hibernation()`
   （等待 `HPRT0.PrtSusp` 置位超时后打印）。所以它一出现，
   就意味着控制器已经进入 hibernation。

---

## 三、完整故障链条

```
FE2.1 上游 D+ 出现一次不稳定的连接
   ↓（debounce 失败，但 hsotg->flags.b.port_connect_status 仍为 1）
根 hub 自动挂起（usbcore autosuspend，默认 2s 延迟）
   ↓
_dwc2_hcd_suspend()
   ↓  power_down 参数 != NONE 且 port_connect_status != 0（新版内核的"有连接就不省电"改成只看这个）
dwc2_host_enter_hibernation()
   ↓  HPRT0.PrtSusp 置不起来 → "Suspend wasn't generated"
core 掉电：寄存器读回 0、写入丢弃、PHY 15k 下拉关闭
   ↓
FE2.1 的 1.5k 上拉没有分压对象 → 用户实测 DPU = 3.2V（正常应 ~0.3V）
   ↓
5 个口永久全灭；rebind dwc2 会卡在 "Waiting for Host Mode"（core 在 hibernation 里无法软复位）
```

对照：`10180000`（第 6 口）的 `port_connect_status` 一直是 0，
所以 `_dwc2_hcd_suspend` 走了 `skip_power_saving`，控制器活着 → 该口一直正常。
这正好解释了"只有一个控制器坏"这个看起来最奇怪的现象。

### 由此顺带修正的两个旧结论

* **晶振 22/23 = 3.3V 不是故障**：芯片处于"等主机"的待机态，振荡器被
  parked，引脚停在电源轨。hibernation 解除后再看应是 1V 上下。
* **REXT 27 = 0V 也要重新看**：静态电阻 2.7kΩ 合格，之前的 0V 是在同一
  待机态下量的，不代表基准坏了。

---

## 四、修改清单（本轮只动 2 个文件）

| 文件 | 改动 |
|---|---|
| `flash/parameter.txt` | CMDLINE 末尾追加 `usbcore.autosuspend=-1 dwc2.power_down=0`（长度 212 → 253 字符，远小于 RK loader 的 CMDLINE 上限）；文件头加本轮证据说明 |
| `rootfs/rootfs_inner.sh` | ① `powerkey-gate.service` 改为 `DefaultDependencies=no` + `After=local-fs.target` + `Before=sysinit.target` + `WantedBy=sysinit.target`，停机点从 ~10s 提前到 ~2s；② 新增 `usb-no-autosuspend.service` + `/usr/local/sbin/usb-no-autosuspend`，运行期钉住 `usbcore/parameters/autosuspend=-1` 和 `usb*/power/control=on` |

**没有改动**：DTS、内核补丁、FE2.1 任何硬件。

### 为什么这两条参数能治本

* `usbcore.autosuspend=-1`：全局禁止 USB 设备自动挂起，根 hub 不会再去
  suspend → `_dwc2_hcd_suspend()` 根本不会被调用 → 不会进 hibernation。
  这是主线 usbcore 的标准参数（默认 2 秒）。
* `dwc2.power_down=0`：双保险。`power_down` 可选 0=none / 1=partial /
  2=hibernate；设 0 后即使 suspend 路径被走到，也只会做"轻量停时钟"，
  不会把 core 断电。必须写在 **cmdline**，因为该值在 probe 时被复制进
  `hsotg->params`，事后改 sysfs 不生效。

---

## 五、刷机后怎么验收

### 1. 确认参数生效

```
cat /proc/cmdline
```

应能看到 `usbcore.autosuspend=-1` 和 `dwc2.power_down=0`。

### 2. 确认控制器不再掉电（最关键）

登录后立刻跑：

```
python3 -c "import mmap,os,struct;m=mmap.mmap(os.open('/dev/mem',os.O_RDWR|os.O_SYNC),4096,offset=0x101c0000);print([hex(struct.unpack('<I',m[o:o+4])[0]) for o in (0x0,0x14,0x400,0x440)])"
```

- **仍然全 0** → hibernation 没被拦住，下一轮上内核补丁（见第七节）
- **`0x440` 出现 `0x1000`** → 控制器活着、端口已供电，进下一步

### 3. 插 U 盘

U 盘插到前 5 口任意一个：

```
dmesg | tail -6
```

看到 `sda: sda1` + `Attached SCSI removable disk` 即 5 个口恢复。

如果端口寄存器正常但 U 盘仍不枚举，再跑：

```
dmesg | grep -iE "usb|dwc2|hub" | tail -20
```

把 `usb 2-1` 相关的 `new full-speed USB device` / `hub` 行发出来——那说明
主机侧已经通了，剩下的是 FE2.1 那边的细节（届时再判断要不要换晶振）。

### 4. 门禁新停机点

拔掉 DC 再插上，串口应停在**远比以前早的位置**（约 2 秒，systemd 刚启动时），
而不是 rootfs 挂载完之后。短按电源键继续跑到 login。

---

## 六、回退方法

* 门禁太早导致看不到启动过程 → `powerkey-mode off` 关掉门禁（插电直接进系统）
* 想恢复旧停机点 → 把 `powerkey-gate.service` 的 `WantedBy` 改回 `multi-user.target`、
  去掉 `DefaultDependencies=no`/`Before=sysinit.target`
* USB 参数想回退 → 从 `flash/parameter.txt` 的 CMDLINE 里删掉那两个参数重刷

---

## 七、如果 hibernation 还是被进去（下一轮预案）

在 `drivers/usb/dwc2/hcd.c` 的 `_dwc2_hcd_suspend()` 里加一个针对本板的短路：
只要 `port_connect_status` 为 1 且端口没真正枚举成功，就直接 `goto skip_power_saving`。
这是"驱动层面否决"，比参数更硬。到时出一版 `0005-dwc2-no-hibernation-on-failed-connect.patch`。
