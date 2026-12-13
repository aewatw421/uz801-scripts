# uz801-scripts

MSM8916 4G 上网棒（UZ801 / UFI_16__V4 / OpenStick 系列）的脚本库。

一条命令跑任意脚本，不用 clone，不用装东西。

```sh
wget -qO- https://raw.githubusercontent.com/aewatw421/uz801-scripts/main/run | sh
```

不带脚本名会列出所有脚本。指定脚本名和参数：

```sh
wget -qO- https://raw.githubusercontent.com/aewatw421/uz801-scripts/main/run \
  | sh -s healthcheck --write-test
```

有 curl 就用 curl：

```sh
curl -fsSL https://raw.githubusercontent.com/aewatw421/uz801-scripts/main/run | sh -s healthcheck
```

## 脚本列表

| 名字 | 作用 |
|---|---|
| `healthcheck` | eMMC 寿命、超频是否真生效、温度、I/O 错误、读写速度 |

每个脚本都支持 `-h` 看自己的参数：

```sh
wget -qO- .../run | sh -s healthcheck -h
```

---

# healthcheck

## 为什么有这个东西

这类设备大多是 2015 年前后的库存棒子，eMMC 已经工作了十年，还常被超频到接近 2 GHz。
买回来或刷完机之后，最想知道的是三件事：

1. 这块闪存还能不能信
2. 超频档位是不是真的生效了
3. 温度扛不扛得住

厂商的 SMART 接口在这类老颗粒上往往读不到，所以这个工具**不依赖耗损计数**，
用实际读盘、写入回读、dmesg 错误统计来判断。

## 输出示例

```
== System
  kernel                     7.3.0-uz801-EchoPing07+ (aarch64)
  hostname                   UZ801
  distro                     Alpine Linux v3.25
  board                      uz801 v3.0 4G Modem Stick

== CPU
  cores                      4
  cpu part                   0xd03 (Cortex-A53)
  max freq                   1939.2 MHz (overclocked)
  top opp used               7609 ticks at 1939200 kHz

== Thermal
  cpu0-1-thermal             36C
  cpu2-3-thermal             36C
  hottest                    38C on modem-thermal

== Storage
  chip                       H4G1d
  manufactured               01/2015
  capacity                   3.64 GiB
  [WARN] age                11 years (data retention degrades with age)
  [WARN] wear counter       not supported (eMMC 1.6); use --write-test
  io errors                  none in dmesg

== Read throughput
  sequential read            106.0MB/s

==> all checks passed
```

## 检查什么

| 项 | 方法 | 判据 |
|---|---|---|
| 系统 | `/etc/os-release`、设备树 | 记录型号和内核版本 |
| CPU | `/proc/cpuinfo`、cpufreq | 识别 A53 (0xd03)、最高频率是否超频 |
| 超频是否真跑 | `time_in_state` 里最高档的 tick 数 | 有 tick = 真的上过这个频率 |
| 内存 | `/proc/meminfo`、`/proc/swaps` | 检查 swap 是否在 zram（省闪存）|
| 温度 | 全部 `thermal_zone` | ≥85°C 失败，≥70°C 警告 |
| eMMC 型号 | sysfs `name`/`manfid`/`date` | 识别颗粒与出厂年份 |
| 耗损计数 | `mmc extcsd` 的 `LIFE_TIME` | 老于 eMMC 5.0 就没有这个字段，会明说 |
| 读速 | 从盘中间 `dd iflag=direct` 读 64 MiB | 低于 40 MB/s 警告 |
| 写速+校验 | 写临时文件 → 丢缓存 → sha256 比对 | 校验不一致 = 闪存不可信 |
| I/O 错误 | dmesg 里的 mmc/EXT4 错误 | 有就失败 |
| 文件系统 | `dumpe2fs` 状态 | 非 clean 失败 |
| 网络 | `ip`、`iw` | WiFi 信号低于 -75 dBm 警告 |
| 服务 | `rc-status`、watchdog | 有崩溃服务失败 |

## 参数

```sh
sh -s healthcheck              # 完整检查，只读
sh -s healthcheck --write-test # 加做写入校验（默认 256 MiB，约 30 秒）
sh -s healthcheck --write-mb=64
sh -s healthcheck --json       # JSON 输出，便于脚本消费
sh -s healthcheck --quiet      # 只显示失败项和总结
```

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 全部通过 |
| 1 | 有一项或多项失败 |
| 2 | 参数错误 |

可以直接接监控：

```sh
wget -qO- .../run | sh -s healthcheck --json > /var/log/hc.json
[ $? -eq 0 ] || echo "health check failed" | mail -s alert root
```

## 关于耗损计数

很多人第一次跑会看到：

```
wear counter  not supported (eMMC 1.6); use --write-test
```

这不是故障。`LIFE_TIME` 和 `PRE_EOL_INFO` 两个字段是 **eMMC 5.0** 才加进去的，
2015 年的 MMC 4.5 颗粒根本没有这两个字节。此时内核读出来是 `0x00`，
但那个 0 的含义是「字段不存在」，不是「耗损 0%」——把它当 0% 会得出完全错误的结论。

所以本工具在这类颗粒上会说「不支持」，并建议用 `--write-test` 实测。
实测才是可靠的：读全盘看有没有坏块或重试，写一段再回读比对看数据是否真的存住。

## 兼容性

- **Shell**：POSIX sh / BusyBox ash（Alpine 默认）
- **不依赖**：bash、jq、python、curl（有 wget 就行）
- **可选依赖**：`mmc-utils`（读 EXT_CSD 细节）、`dumpe2fs`（文件系统状态）、`iw`（WiFi 信号）
  缺了会降级并说明，不会中断

已验证设备：

| 设备 | 系统 | 内核 |
|---|---|---|
| UZ801 v3.0 (H4G1d eMMC) | Alpine Linux 3.25 | 7.3.0-uz801 |

其他 MSM8916 棒子（UFI_001B/001C、UF896、UF629 等）用的是同一套 sysfs 接口，应该通用。

---

# 加新脚本

放到 `scripts/` 下，文件名就是调用名。会变成：

```sh
wget -qO- .../run | sh -s 你的脚本名
```

要求：

1. **POSIX sh**，不要 bash 语法（这些设备只有 BusyBox ash）
2. 文件第一行是 `#!/bin/sh`
3. 大小超过 200 字节（分发器用它判断下载是否完整）
4. 支持 `-h` 说明自己做什么

写好后在 `run` 的 `catalogue()` 里加一行，让别人不带参数也能看到。

## 本地使用

```sh
git clone https://github.com/aewatw421/uz801-scripts
cd uz801-scripts
sh scripts/healthcheck.sh
```

## 许可

MIT
