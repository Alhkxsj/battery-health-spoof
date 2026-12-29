# Battery Health Display Spoof（`batt_spoof`）

> 作者：Alhkxsj（酷安、GitHub 同名）  
> GitHub：[@Alhkxsj](https://github.com/Alhkxsj)  
> 酷安：Alhkxsj

面向 **PLC110（mt6991 / Android 16 / ColorOS V16.0.0）** 的 KernelSU 模块：把电池健康度相关的 sysfs 显示值改成设定值，并在需要时改写电池历史日志和电池健康历史记录。不写真实电量计，不改分区/DTBO/充电策略。

> ⚠️ 仅针对 PLC110 的 sysfs 路径、CSV 字段和 JSON 结构编写，其他机型不要直接套用。修改显示值可能影响系统对电池状态的判断（例如 UI 电量估算、充电提示等），请自行评估风险。
>
> 历史数据改写会直接修改 `/data/vendor/battery/` 下的电池日志和 `com.oplus.battery` 的健康历史文件，改动是持久的，关闭模块不会自动还原（首次改写前会自动备份原件，见下文）。

## 默认行为

**模块刷入后默认是关闭的，什么都不做。** 不会挂载、不会启动守护进程，也不会改写任何节点或历史文件。需要在 KernelSU 管理器的模块 WebUI 里手动打开并保存后才会生效。

## 生效时机

- **首次安装 / 更新模块**：需要完整重启一次，KernelSU 才会加载模块和 WebUI 界面。
- **在 WebUI 里保存设置**：点「保存并应用」后立即生效，不用重启；显示挂载会马上更新，历史数据会在几秒内由守护进程处理完。
- **重启之后**：会自动按上次保存在 `settings.conf` 里的设置加载，不需要再点一次。
- **直接改 `config.sh`**：不会立即生效，重启后才按新值加载。建议统一用 WebUI 配置。

## 特性

- **WebUI**：KernelSU 管理器内打开，查看当前状态，开关和数值都在页面里改，点「保存并应用」生效
- **默认关闭**：总开关 `ENABLED=0`，不手动开启时模块不执行任何操作
- **核心节点**：`battery_fcc`、`battery_soh`、`battery_ui_soh`（目标健康度可设，默认建议值 78%，`design_capacity` 保持真实）
- **扩展节点**：`battery_log_content`（41 字段）、`bcc_parms`（19 字段）、`charge_full`（µAh）与 `energy_full`（与 `bcc_parms` 中 `qmax_2` 一致）；守护进程在私有 `sysfs` 命名空间中持续读取底层真实值并动态同步，不再停留在开启瞬间的静态快照
- **动态剩余容量**（`ENABLE_DYNAMIC_RM=1`）：按真实 `chip_soc`（缺省回退 `capacity`）与目标满充容量实时计算并覆盖 `battery_rm`、`charge_counter`（`dumpsys battery` / `IHealth` 同源）以及 `uevent` 中的 `CHARGE_COUNTER`，随充放电实时变化
- **动态 `uevent`**：守护进程启动时自动迁出应用 cgroup（避免关闭管理器后被系统查杀/冻结），每 3 秒从底层真实 `power_supply` 节点重建 `uevent`，实时更新电量/电压/电流/温度/状态/剩余容量与循环次数；内容不变时不写盘
- **可选循环次数与深放次数伪装（动态递增）**：`FAKE_CYCLE` 留空时保留真实循环次数；设为整数后同步覆盖 `cycle_count`、`battery_cc`、`battery_ui_cc`、`aging_ffc_data`、`deep_dischg_counts`，并记录设定时的真实基准值，后续继续充电或深放时按真实增量自动递增（重启后保持连续）
- **历史数据改写**（`ENABLE_HISTORY_SPOOF=1`，总开关开启后生效）：
  - `/data/vendor/battery/battery-log-*.csv`：改写所有已有行的 `batt_qmax / batt_soh / batt_rm / batt_fcc`，并持续修正之后每 5 秒新追加的行；日志轮转出的新文件也会处理
  - `/data/user_de/0/com.oplus.battery/files/oshin_battery_health.json`：改写 `points` 里每天的 `s`（健康度）、`f`（容量）、`c`（循环次数，开启循环伪装时按真实循环比例换算）；系统重写这个文件后会自动再次修正
  - 首次改写前把原件备份到模块目录的 `history_backup/`（CSV 为 `.gz`，JSON 为原文件，权限 600）
- **静态假文件自恢复**：`battery_ui_soh`、`bcc_parms` 等 `system` 可写节点被系统服务改写后，守护进程会自动从暂存文件恢复
- **挂载隐藏**：通过 KernelSU 内置 `kernel_umount` 机制，普通应用（未授权 su、zygote 派生的 app uid）的 mount namespace 中看不到覆盖挂载；root/su、init 命名空间与 system uid 1000（ColorOS 电池服务）仍正常读取
- **WebUI 状态显示**：直接显示当前伪装值与本机原始深放次数（`deep_dischg_counts`）、原始循环次数及实时剩余容量
- **升级保留**：`customize.sh` 在模块更新时自动把旧目录的 `settings.conf`、`cycle_base`、`history_backup/`、`history_state`、`history_cfg`、`history_json_state` 和 `mount.log` 复制到新版本目录
- **可逆的显示层**：重启或执行 `cleanup.sh` 立即恢复显示层；历史文件需按下方说明手动还原

## 环境要求

- KernelSU（需启用 `kernel_umount` 特性，管理器需支持 WebUI；开发环境为 BakaSU LKM，`kernel_umount` / `selinux_hide` / `su_compat` 已启用）
- 目标设备 PLC110（ColorOS V16，Android 16，mt6991）
- 依赖系统自带 `nsenter`、`setsid`、`awk`、`readlink`、`toybox` 等工具

## 安装

**推荐直接从 [Releases](https://github.com/Alhkxsj/battery-health-spoof/releases) 下载现成的模块安装包（`batt_spoof-v*.zip`）。**

> ⚠️ **不要直接点击 GitHub 页面的 `Code → Download ZIP`**。源码压缩包外层多套了一层仓库目录，刷入时管理器找不到根目录下的 `module.prop`，会报 `specified file not found in archive`（未找到指定文件）。

如需自行从源码打包，仓库根目录就是模块目录（`module.prop`、`META-INF/`、`post-fs-data.sh`、`service.sh`、`webroot/` 等在最外层）：

```sh
git clone https://github.com/Alhkxsj/battery-health-spoof.git
cd battery-health-spoof
zip -r ../batt_spoof.zip . -x '.git/*' -x '.gitignore' -x '*.zip'
```

在 KernelSU / APatch / Magisk 管理器中「安装模块」选择 `batt_spoof-v*.zip`，安装完成后**重启一次**。重启后在模块页面点开 WebUI，打开「启用显示伪装」并设置目标健康度，点「保存并应用」即可立即生效。

> 模块运行期会在 `/data/adb/modules/batt_spoof/` 生成 `fake/`、`stage/`、`mount.log`、`daemon.pid`、`settings.conf`、`history_state`、`history_cfg`、`history_json_state`、`history_backup/`，这些属于运行时文件，不提交到仓库。

手动部署同样需要把全部文件复制到 `/data/adb/modules/batt_spoof/`，脚本给执行权限，然后重启。

## WebUI 配置

页面里的选项：

| 选项 | 说明 |
| --- | --- |
| 启用显示伪装 | 总开关。关闭时什么都不做；保存设置会立即卸载显示挂载并停止守护进程 |
| 目标健康度 | 1~100 的整数，默认建议 78。满充容量会按 `design_capacity × 目标 / 100` 计算 |
| 同时伪装循环次数 | 打开后可填循环次数与深放次数；同时覆盖 `cycle_count`、`battery_cc`、`battery_ui_cc`、`aging_ffc_data` 和 `deep_dischg_counts` |
| 改写历史数据 | 改写电池日志 CSV 和电池健康历史 JSON，并持续处理新写入的数据 |
| 隐藏显示挂载 | 用 `kernel_umount` 对普通应用隐藏覆盖挂载 |
| 高级选项 | 单独开关 `battery_log_content`、`bcc_parms`、`charge_full / energy_full`、动态剩余容量、动态 `uevent` |

按钮：

- **保存并应用**：把页面设置写入 `settings.conf`，立即按新设置重新挂载/卸载并启动或停止守护进程，不用重启。
- **停止并恢复**：关闭总开关并立即卸载显示挂载、停止守护进程。只恢复显示层，已经改写过的历史文件不会还原。

WebUI 写入的配置保存在 `/data/adb/modules/batt_spoof/settings.conf`，优先级高于 `config.sh` 里的默认值；删掉这个文件并重启就回到默认关闭状态。

### 手动编辑配置（可选）

不通过 WebUI 也可以直接写 `settings.conf`，格式与 `config.sh` 开头的变量一致：

```sh
ENABLED=1
TARGET_HEALTH_PCT=78
FAKE_CYCLE=""
FAKE_DEEP_DISCHG=0
ENABLE_LOG_CONTENT=1
ENABLE_BCC_PARMS=1
ENABLE_STD_CHARGE_FULL=1
ENABLE_DYNAMIC_RM=1
ENABLE_STD_UEVENT=1
ENABLE_MOUNT_HIDE=1
ENABLE_HISTORY_SPOOF=1
```

改完重启生效，或者手动执行：

```sh
su -c 'sh /data/adb/modules/batt_spoof/cleanup.sh'
su -c 'sh /data/adb/modules/batt_spoof/post-fs-data.sh'
su -c 'sh /data/adb/modules/batt_spoof/service.sh'
```

## 历史数据说明

- 电池日志 CSV 由系统 `vendor.oplus.hardware.charger-V10-service` 大约每 5 秒追加一行。守护进程每轮检查各文件大小，只处理上次位置之后完整的行（原地覆盖，优先使用 `oflag=seek_bytes`，不改 inode）；遇到新文件（轮转）或目标值变化时整文件重写。列数超过表头或首列不是时间戳的粘连异常行会保持原样，不会误改其他列。文件末尾尚未写完的半行会留到下一轮再处理。
- 健康历史 JSON 的 `points` 中，`s` 和 `f` 直接改成目标值和对应容量；`c` 在有 `FAKE_CYCLE` 时按 `c × 假循环 / 真实循环` 换算。每个日期的原始 `c` 记在 `history_json_state` 里，不会每轮重复缩放；关闭循环次数伪装时会尽量还原原始 `c`。守护进程会缓存文件大小与修改时间，未变化时跳过重复解析（每 10 轮仍兜底复查一次）。
- 备份只在第一次改写某个文件之前生成一次，之后改目标值不会覆盖备份。备份文件在 `/data/adb/modules/batt_spoof/history_backup/`，目录权限 700、文件权限 600。
- 需要还原历史文件时，先在 WebUI 点「停止并恢复」（或执行 `cleanup.sh`，或直接关闭总开关并重启），再手动写回：

```sh
# 还原电池日志（.gz 备份）
su -c 'cd /data/adb/modules/batt_spoof/history_backup && for f in battery-log-*.csv.gz; do toybox gzip -dc "$f" > "/data/vendor/battery/${f%.gz}"; done'

# 还原健康历史 JSON
su -c 'cat /data/adb/modules/batt_spoof/history_backup/oshin_battery_health.json > /data/user_de/0/com.oplus.battery/files/oshin_battery_health.json'
```

还原后如果模块还开着，守护进程会再次改写，所以还原前要先停掉模块。

## 验证

```sh
su -c 'cat /sys/class/oplus_chg/battery/battery_fcc \
  /sys/class/oplus_chg/battery/battery_soh \
  /sys/class/oplus_chg/battery/battery_ui_soh \
  /sys/class/power_supply/battery/charge_full \
  /sys/class/power_supply/battery/cycle_count'
```

默认关闭时应为系统原始值。开启并把目标设为 78% 后应显示 `5226 / 78 / 78 / 5226000 / 循环次数`（循环次数取决于真实值或 `FAKE_CYCLE`）。

查看日志：`/data/adb/modules/batt_spoof/mount.log`。

## 临时撤销 / 卸载

```sh
# 立即撤销全部显示挂载、停止守护进程并清理 kernel umount 条目（不删除模块文件，不还原历史文件）
su -c 'sh /data/adb/modules/batt_spoof/cleanup.sh'
```

- 在 KernelSU 管理器中卸载模块，或删除 `/data/adb/modules/batt_spoof/` 后重启；模块的 `uninstall.sh` 会调用 `cleanup.sh`。
- 卸载模块不会删除已经改写过的历史日志；删除模块目录前如需还原，先按「历史数据说明」里的命令处理。

## 实现说明与边界

- `su`/ksu 进程与 init 的挂载命名空间不同，因此 tmpfs 挂载、文件复制、bind mount、umount 都通过 `nsenter -t 1 -m --` 在 init 命名空间执行。
- 假文件放在以 `context=u:object_r:sysfs_battery_supply:s0` 挂载的 tmpfs 上，自动继承可被系统读取的 SELinux 标签。
- 挂载检测按 `readlink -f` 解析后的真实路径比对 `/proc/1/mountinfo`（`/sys/class/oplus_chg/battery` 是符号链接）。
- 挂载隐藏使用 KernelSU 内置 `kernel_umount`：内核只在未被授权 su 的普通 app 进程（zygote 子进程 setresuid 到 app uid）的 mount namespace 中卸载列表路径。**root/su、Termux（已授权 su）、system uid 1000、内核日志/售后工具仍可见挂载或真实内核数据**，这属于 KernelSU 机制边界。
- 历史文件是直接改写原文件，保留 inode、属主、权限和 SELinux 标签；改写期间如果系统刚好在追加行，极少数情况下可能丢掉一条正在写入的日志。
- `battery_log_content` / `bcc_parms` 是开机或开启时的静态快照，不会随电池状态实时重建；`uevent` 由守护进程动态刷新。

## 更新记录

- **v0.6.0**：修复开启伪装后充电时各项数值停滞不增的问题——守护进程启动时自动迁出应用 cgroup（防止从 WebUI 启动后被系统冻结/查杀），并在独立私有 mount namespace 挂载底层真实 `sysfs`；`battery_rm`、`charge_counter`、`uevent`、`battery_log_content`、`bcc_parms` 随充电实时刷新；`FAKE_CYCLE` 与 `FAKE_DEEP_DISCHG` 按设定时的真实基准值随后续充电/深放自动递增（跨重启连续）；WebUI 状态页新增显示本机原始深放次数、实时剩余容量及原始循环对照。
- **v0.5.1**：补齐标准模块刷机包结构（`META-INF/com/google/android/update-binary` 与 `updater-script`），兼容 Magisk / KernelSU / APatch 刷入；调整 `customize.sh` 权限循环跳过自身；补充 GitHub Release 成品包与安装说明，避免误刷源码压缩包导致 `module.prop` 未找到。
- **v0.5.0**：新增动态剩余容量覆盖（`ENABLE_DYNAMIC_RM=1`，同步 `battery_rm`、`charge_counter` 与 `uevent`，消除剩余容量大于满充容量的矛盾）；`ENABLE_STD_CHARGE_FULL` 同步覆盖 `energy_full`；`config.sh` 增加参数合法性校验与 `mount.log` 体积上限（256 KB）；新增 `customize.sh` 在更新时保留配置与历史备份；`history.sh` 跳过粘连异常 CSV 行、尾写改用 `oflag=seek_bytes`、JSON 增加签名缓存并兼容带空格格式；WebUI 显示挂载数 `N/M`、隐藏注册数、历史备份大小、目标不一致提醒、深放次数输入、动态剩余容量开关及折叠运行日志，修正满充容量预测取整偏差 1 mAh 的问题。
- **v0.4.0**：默认关闭（总开关 `ENABLED=0`）；新增 WebUI（状态显示、设置、手动启用/停止，保存后立即生效）；新增历史数据改写（电池日志 CSV 动态尾部处理 + 健康历史 JSON，首次改写前备份原件）；恢复时等待守护进程完成当前改写再退出。
- **v0.3.0**：优化 `service.sh` 启动逻辑（不再固定等待 20s）；`uevent` 仅在内容变化时写盘并减少 fork；静态假文件被系统改写后自动恢复；脚本内模块路径统一规范化为绝对路径；`cleanup.sh` 等待守护进程退出；完善作者信息。
- **v0.2.1**：接入 KernelSU `kernel_umount` 挂载隐藏；新增 `uninstall.sh`；`cleanup.sh` 清理隐藏条目。
- **v0.2.0**：完成核心/扩展节点、可选循环次数伪装、动态 `uevent` 守护及临时目录全量验证。

## License

[MIT](LICENSE) © 2026 Alhkxsj
