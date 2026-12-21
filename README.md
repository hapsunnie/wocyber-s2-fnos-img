# wocyber-s2-fnos-img

智小惠 S2（RK3568）的 **fnOS 镜像制作体系**：把一个官方底图，嵌成"刷完机就带 DTB 温控、风扇 SoC+HDD 双路温控、RTC、SATA 热插拔"的成品镜像。

不做声光美化，不预置应用 —— **只实现刚需**。

- 作者：hapsunnie
- 适用机型：WOCYBER / 智小惠 S2（RK3568）
- 当前镜像脚本：**1.2.5**　配套基础包：**1.0.10**　配套自愈：**2.0.2（`--model 1|2|3` 选档，默认 2）**
- 管家可选件：**S2 硬件管家 2.0.5**（装了就在内嵌温控之上做自定义，不装也能正常用）

---

## 1. 三层结构

| 层 | 装在哪 | 谁在管 | 没有它会怎样 |
|---|---|---|---|
| **基础包** `s2-base-pkg-1.0.10` | eMMC `/` 与 `/boot`，**写进镜像** | 自愈（可选） | 没 DTB 温控、没 HDD 温控、RTC 归零、SATA 不热插拔 |
| **自愈** `S2自愈-2.0.2` | eMMC，独立 `.run` | systemd timer | 基础包文件被 OTA 覆盖后不会自动修回 |
| **硬件管家** `s2hwctl` | `/vol1/@appcenter/` | 应用中心 | 没有 Web UI、没有 LED/beep、没有曲线自定义 |

镜像里只有第一层。**自愈和管家都是"刷完机、建好存储空间之后再装"** —— 镜像里预置管家行不通，因为首启还没有存储空间，应用中心装不了任何应用。

## 2. 基础包 1.0.10 装了什么（14 项，一个不多）

| 落点 | 文件 | 作用 |
|---|---|---|
| `/boot/dtb/rockchip/` | `rk3568-wocyber-s2-r3.dtb` | 温控 62/70/75/80 四阶 + 85 降频/临界 95、hw-tshut 105、风扇 30~100%（6 档）、HDMI 自检输出保持 |
| `/boot/` | `board.json` | 板型标识 |
| `/boot/fnEnv.txt`（setkey） | `fdtfile=rockchip/rk3568-wocyber-s2-r3.dtb` | 绑定 DTB |
| `/etc/modules-load.d/` | `s2-rtc-first.conf` | RTC 先加载，开机时间不跳 |
| `/etc/systemd/system/` | `scsi-rescan.service` | SATA 热插拔重扫 |
| `/usr/local/sbin/` | `s2-fan-hdd.sh` | **温控引擎**（SoC+HDD 双路，5 s 一拍；含 85 ℃ 分级热降频） |
| `/etc/systemd/system/` | `s2-fan-hdd.service` | 引擎 oneshot |
| `/etc/systemd/system/` | `s2-fan-hdd.timer` | 5 s 周期 |
| `/usr/local/sbin/` | `s2-thermal-cap-guard.sh` | **热降频兜底**（引擎心跳陈旧即把 `max_freq` 还回去） |
| `/etc/systemd/system/` | `s2-thermal-cap-guard.service` | 兜底 oneshot |
| `/etc/systemd/system/` | `s2-thermal-cap-guard.timer` | 30 s 巡检 |
| enable | `scsi-rescan` → multi-user | |
| enable | `s2-fan-hdd.timer` → timers | |
| enable | `s2-thermal-cap-guard.timer` → timers | |

**故意不装**：`/etc/s2-fan-hdd.conf` 不进包。这个文件引擎只 `source`、**不会自动生成**，要改曲线得自己建；镜像脚本会反向断言"镜像里出现它就算失败"（谁把 conf 打进包，自愈重放就会把用户手调的曲线打回默认）。同样不装：任何 LED/beep 服务、任何美化脚本。

## 3. 温控引擎 1.2.4 行为

**两路曲线**，取较大档位：

- SoC（`cpu-thermal`）：62 / 70 / 75 / 80 ℃ → `cur_state` 1 / 2 / 4 / 5（30% / 50% / 88% / 100%），回差 `SOC_HYST=2000`；临界 95、硬件 105 保护
- 热降频（`scaling_max_freq`）：85 / 88 / 90 / 92 ℃ → 1416 / 1104 / 816 / 408 MHz，降到 82 ℃ 及以下才回满频（3 ℃ 回差）
- HDD（内置 SATA 盘 `drivetemp` hwmon）：45 / 50 / 55 ℃ → `cur_state` 2 / 3 / 5，回差 `HDD_HYST=2000`
- 扇档 → `cooling_deviceN/cur_state`，6 档（0 / 30% / 50% / 70% / 88% / 100%）由 DTB 的 `cooling-levels` 定义

**改曲线**：写 `/etc/s2-fan-hdd.conf`（纯 shell 变量，例如 `HDD_CURVE='48000:1 52000:3 56000:5'`、`HDD_HYST=3000`），下一拍即生效。**1.2.2 起改 conf 立即生效**——state 里沿用的 (档, 阈值) 若不在当前曲线里，会被判定为"曲线已变"并丢弃，不再拿老阈值参与回差判定（1.2.1 及以前会因此把风扇锁在旧档，必须人工删 `/run/s2-fan-hdd.state`）。

**"防破坏休眠"**：读盘温只在盘已唤醒时读，且不触发唤醒；盘在休眠就跳过该盘（快照里记"休眠未读"），绝不为测温把盘叫醒。

**排除项**：SSD 不测温（`drivetemp` 是机械盘专有）、只认内置 SATA 口上的盘，扩展柜/USB 盘不参与。

**单写者**：引擎启动即把自己绑定的那个 thermal zone 置 `governor=disabled`（`GOV_HOLD=1`），把 `cur_state` 收归独占，避免和内核 step_wise 每拍互抢造成转速抖动。

**85 ℃ 热降频为什么在用户态**：本机内核 `CONFIG_CPU_THERMAL=y` 但 `CONFIG_CPU_FREQ_THERMAL` 未开启，`cpufreq` 冷却设备从未注册（`/sys/class/thermal` 只有 `pwm-fan`），DTB 里 85 ℃ 那条 `passive` map 没有设备可绑 —— 实测满载直奔 90 ℃ 也不降频，只剩 95 ℃ 临界硬保护。引擎的 `cap_apply()` 于是直接用 `scaling_max_freq` 分级限频，只在变化时写一次并记日志；配套 `s2-thermal-cap-guard.timer` 每 30 s 看一眼引擎心跳（`/run/s2-fan-hdd.alive`），心跳陈旧 >90 s 且仍被限频就把上限还回去，计时器停摆也不会把限频永久留在机器上。cap 可用 `CAP_ENABLE=0` 关掉，或改 `CAP_T*/CAP_F*` 调档位（conf 不随包走，内建值即上表）。

## 4. 与硬件管家的关系（2.0.5 起）

| 管家里选"温控来源" | 实际在跑 | 说明 |
|---|---|---|
| **系统默认** | **内嵌引擎**（SoC+HDD 两路） | 管家不再把 `mode` 写回 `enabled`，直接交回引擎；`fan-status` 显示 `source=engine`、`native_ok=2` |
| 曲线方案 | 管家 | 引擎让位，`source=curve`，`owner=hwctl` |
| 停用/卸载 | 内嵌引擎 | 管家释放时不打开 governor，仍由引擎独占 |

2.0.4 及以前，"系统默认"会把 `mode` 写回 `enabled` → 内核 step_wise 与引擎每 4-5 s 互踩，`cur_state` 出现 1→0→2→0 抖动。2.0.5 修的就是这一处。

**硬盘温度显示与"温控来源"无关**：管家的 HDD 温度由守护自己读 `drivetemp` 的 `temp1_input`，选"系统默认"照样显示（休眠盘标"休眠未读"）。

## 5. 做镜像

**底图从哪来**：到 <https://fnnas.com/download-arm> 自行下载最新的**「友善 NanoPi R5S」**镜像（本仓库不提供、不转存官方镜像）。S2 与 R5S 同为 RK3568，官方 arm 镜像里 R5S 这一档最贴合 S2 的板型（DTB 侧也一直有 `rk3568-nanopi-r5s.dtb` 这条路）。

```bash
# 先准备底图：到 https://fnnas.com/download-arm 自行下载最新「友善 NanoPi R5S」镜像
sudo bash S2镜像制作-1.2.5.sh <底图.img> <s2-base-pkg-1.0.10.run> \
     --model <1|2|3> -o <输出.img>

# 例（自愈档位只改一个数字）
sudo bash S2镜像制作-1.2.5.sh \
     fnos_arm_r5s_xxxx.img \
     pkg/s2-base-pkg-1.0.10.run \
     --model 2 \
     -o fnos_S2_base1010_heal2_202.img

# 参数
--model <1|2|3>   自愈档位，与 S2自愈-*.run 菜单同一套编号，默认 2：
                  1 = A 模式  开机一次
                  2 = B 模式  A + 关机前
                  3 = C 模式  A + B + 运行期实时 + 每日巡检
--heal <file>     自愈包路径（不给就在 base 包同目录 / 其下 pkg / ./pkg 里找 S2自愈-*.run，取版本最高者）
-o, --out <file>  输出镜像路径（不给则默认 <底图名>.heal<档位>.img）
--fan <file>      用更新的风扇包覆盖 base 内建六件（调该包的 --stage；一般不需要）
--plan            只验包 + 打印落点计划，不复制、不挂载、不产出
--keep            保留临时解包目录，便于排查
--allow-ver       跳过包版本闸（默认死认 base 1.0.10 / 自愈 2.0.2）
```

沙盒自测（不碰真镜像，只验清单与落点）：

```bash
S2MK_ROOT=/tmp/box/root S2MK_BOOT=/tmp/box/boot \
  bash S2镜像制作-1.2.5.sh <占位.img> pkg/s2-base-pkg-1.0.10.run --model 3 --plan
# 需先手放一份 /tmp/box/boot/fnEnv.txt 当样本
```

脚本会做：

1. 包体逐字节校验（base 1.0.10、自愈 2.0.2 的 sha256 与大小）
2. 挂载镜像的 `/` 与 `/boot`，按包内 manifest 落 14 项
3. 写 base 运行态、enable 两个 unit
4. **无条件复核**温控六件（引擎 + guard 脚本 + 两个 service + 两个 timer + 两条 `timers.target.wants` 软链 + `bash -n` 语法）
5. **反向断言**：镜像里若出现 `/etc/s2-fan-hdd.conf` → 判失败
6. 打身份戳，输出成品 img

失败即删产物，不留半成品。

## 6. 刷完机之后

```bash
# 看基础包状态（只读，0 = 全对）
sudo ./s2-base-pkg-1.0.10.run --status

# 修复 / 重装（非交互）
sudo ./s2-base-pkg-1.0.10.run --apply

# 装自愈（之后 OTA 覆盖会被自动挂回）
sudo ./S2自愈-2.0.2.run          # 无参安装
sudo /usr/local/sbin/s2-heal.sh --status    # 10 项一致性
sudo /usr/local/sbin/s2-heal.sh             # 无参 = 调 base --apply

# 看风扇在不在跑
cat /run/s2-fan-hdd.owner
grep -E '^(mode|source|native_ok|duty_pct|cpu_temp|hdd_max_temp)=' /var/lib/s2hwctl/fan-status 2>/dev/null
tail -5 /var/log/s2-fan-hdd.log
```

自愈只允许动 **eMMC 的 `/` 与 `/boot`**。`/vol1`（用户数据盘）与 eMMC 之外的任何盘，一律不碰。

## 7. 版本矩阵

| 组件 | 当前 | 上一版 | 关键差异 |
|---|---|---|---|
| 镜像脚本 | 1.2.5 | 1.2.4 | 仅版本闸跟到 base 1.0.10（本脚本逻辑零变化） |
| 基础包 | 1.0.10 | 1.0.9 | 补 85 ℃ 用户态热降频（内核缺 `CONFIG_CPU_FREQ_THERMAL`）+ fail-safe 三件；manifest 10 → 14 项 |
| 风扇引擎 | 1.2.4（脚本 42,119 B / 引擎 16,416 B） | 1.2.3 | 新增 `cap_apply()` 分级热降频 + 心跳；产出 guard 三件 |
| 自愈 | 2.0.2 | 2.0.1 | 三档 a/b/c 由镜像脚本 `--model 1\|2\|3` 选择 |
| 硬件管家 | 2.0.5 | 2.0.4 | native 交回内嵌引擎，卡片 1.2.4 |
| S2 NPU 修复 | 1.1.0（可选 fpk） | 1.0.0 | 三动作对齐应用中心（启用/停用/卸载）+ 检测屏；OTA 换内核后点「启用」即重装激活。绕官方 rk356x NPU bug，**不进镜像** |

## 8. 指纹

完整清单见 [`SHA256SUMS.txt`](SHA256SUMS.txt)。三件核心：

```
fbc6433ef4249c38f25b103be124656ba1a076fb672c4b1cf70bad0f8558bdd4  s2-fan-hdd.sh        (16416 B)
d2405065ce8ecff50a162e9c963b0b1fa31106a43665f3eab6a5b505fa20df58  pkg/s2-base-pkg-1.0.10.run (48587 B)
60b4d7b24bc8837bfd7b8af9d7c38a067c246fb106c992631002850fc6da768c  pkg/s2-ref-base-1.0.10.zip  (28837 B)
25254895034c856c1082b6e66b15cfa5ffda5d0ea22068d8d0030c1392c4ebd3  pkg/S2-npu-fix-1.1.0.fpk  (142363 B)
```

**Release 资产用 ASCII 名**（GitHub 上传端点会把中文名截成 `S2.-1.2.1.sh`，所以只能这样），对照：

| 资产 | 仓库文件 |
|---|---|
| `S2-mk-1.2.5.sh` | `scripts/S2镜像制作-1.2.5.sh` |
| `S2-fan-1.2.4.sh` | `scripts/S2风扇温控-1.2.4.sh` |
| `s2-base-pkg-1.0.10.run` | `pkg/s2-base-pkg-1.0.10.run` |
| `s2-ref-base-1.0.10.zip` | `pkg/s2-ref-base-1.0.10.zip` |
| `S2-heal-2.0.2.run` | `pkg/S2自愈-2.0.2.run` |
| `S2-hwctl-2.0.5.fpk` | `pkg/S2硬件管家-2.0.5.fpk` |

## 9. S2 NPU 修复（可选 fpk，不进镜像）

fnOS ARM 在 RK3568 上 NPU 不工作（监控面板 NPU 恒 0%、相册人脸识别回退 CPU/ONNX），是**官方 bug**，1011 镜像和 1202 OTA 都带。根因：RK3568 是 RKNPU lite，不支持 `--rknn_core_mask`，ai_manager 下发失败后走 `failedBootCmdCache` **永久降级 ONNX**，重启也清不掉。

这是增值功能（不是刚需），所以**不嵌镜像**，做成独立 fpk 让需要的人在应用中心装：

```
pkg/S2-npu-fix-1.1.0.fpk
```

- **改动范围**：只替换 `/usr/trim/lib/ai_manager` 下三个同名包装器（face_det 把 ONNX 启动命令改写成 RKNN；txt2vec / img2vec 剥 core_mask），原程序备份 `*.real`。不碰内核、DTB、`/boot`、不装驱动、不改任何 unit。
- **安装闸口**（任一条不满足就阻断安装）：机型 RK3568 / ai_manager 与三个子进程在位 / AI Runtime + `face_det.rk3568.rknn` `face_rec.rk3568.rknn` / **本机程序或运行库里确实存在 `core_mask`**（找不到就判定官方已修，拒绝安装）。
- **回滚**：应用中心卸载 = 从 `*.real` 还原三处程序 + 重启 ai_manager。
- **时效**：官方 OTA 修好后包装器会被覆盖、闸口也会自己拦住，届时卸载即可。
- **装不上应用中心的机器**（刚刷机、还没建存储空间）：这个包帮不了你，它不随镜像走。要 NPU 就跑一次 `npu-fix-src/app/scripts/fnos_s2_npu_fix.sh`。

源码与打包（payload 与 fpk 共用同一份脚本，单一真源）：

```
npu-fix-src/app/scripts/fnos_s2_npu_fix.sh   补丁本体（status / enable / stop / uninstall，对应启用/停用/卸载）
npu-fix-src/app/scripts/precheck.sh          安装闸口
npu-fix-src/{cmd,wizard,config}              fpk 外壳（薄壳，不含补丁逻辑）
scripts/S2-NPU修复-打包.py                    可复现打包：python 脚本 --ver 1.1.0
```

## 10. 目录

```
scripts/           当前版镜像脚本 + 风扇温控脚本
pkg/               基础包、自愈、管家、NPU 修复成品（可直接下载）
base-src/          基础包源码与素材（build_base_pkg.py + src/files）
npu-fix-src/       NPU 修复 fpk 源码（payload + 闸口 + 外壳）
docs/              校验/改动记录
Previous_Versions/ 历史版本归档
```

## 10. 许可

MIT，见 [LICENSE](LICENSE)。

刷机有风险：动 `/boot` 与 eMMC 根分区，操作前先把原镜像备份好。作者不对变砖负责。
