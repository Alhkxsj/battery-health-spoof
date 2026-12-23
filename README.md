# Battery Health Display Spoof（`batt_spoof`）

> 作者：Alhkxsj（酷安、GitHub 同名）  
> GitHub：[@Alhkxsj](https://github.com/Alhkxsj)  
> 酷安：Alhkxsj

一个面向 **PLC110（mt6991 / Android 16 / ColorOS V16.0.0）** 的 KernelSU 模块：只修改电池健康度相关的 **sysfs 显示层**，把健康度显示为设定值（默认 **78%**），不写真实电量计、不改分区/DTBO/充电策略，可随时撤销。

> ⚠️ 仅针对 PLC110 的 sysfs 路径与节点格式编写，其他机型请勿直接套用。修改显示值可能影响系统对电池状态的判断（例如 UI 电量估算、充电提示等），请自行评估风险。

## 特性

- **核心节点**：`battery_fcc`、`battery_soh`、`battery_ui_soh`（默认目标健康度 78%，`design_capacity` 保持真实）
- **扩展节点**：`battery_log_content`（41 字段）、`bcc_parms`（19 字段）、`charge_full`（µAh）
- **动态 `uevent`**：守护进程每 3 秒从真实 `power_supply` 节点重建 `uevent`，仅替换 `CHARGE_FULL`，避免 SOC/温度/电压/电流被冻结；内容无变化时不写盘
- **可选循环次数伪装**：`FAKE_CYCLE` 留空默认保留真实循环次数（656）；设置后可同步覆盖 `cycle_count`、`battery_cc`、`battery_ui_cc`、`aging_ffc_data`、`deep_dischg_counts`
- **静态假文件自恢复**：`battery_ui_soh`、`bcc_parms` 等 `system` 可写节点若被系统服务改写，守护进程会自动从暂存文件恢复
- **挂载隐藏**：通过 KernelSU 内置 `kernel_umount` 机制，普通应用（未授权 su、zygote 派生的 app uid）的 mount namespace 中看不到覆盖挂载；root/su、init 命名空间与 system uid 1000（ColorOS 电池服务）仍正常读取
- **可逆**：重启自动恢复；`cleanup.sh` 可立即卸载全部挂载、停止守护进程并清理隐藏条目；`uninstall.sh` 在模块卸载时自动清理
- **开机兜底**：`post-fs-data.sh` 等待节点就绪并挂载；`service.sh` 立即检查，缺失时才重试，已挂载则直接启动守护进程

## 环境要求

- KernelSU（需启用 `kernel_umount` 特性；开发环境为 BakaSU LKM，`kernel_umount` / `selinux_hide` / `su_compat` 已启用）
- 目标设备 PLC110（ColorOS V16，Android 16，mt6991）
- 依赖系统自带 `nsenter`、`setsid`、`awk`、`readlink` 等 toybox/applet 工具

## 安装

### 方式一：打包为 KernelSU 模块 zip

仓库根目录就是模块目录（`module.prop`、`post-fs-data.sh`、`service.sh` 等在最外层）：

```sh
git clone https://github.com/Alhkxsj/battery-health-spoof.git
cd battery-health-spoof
zip -r ../batt_spoof.zip . -x '.git/*' -x '*.zip'
```

在 KernelSU 管理器中“安装模块”选择 `batt_spoof.zip`（或手动把文件放到 `/data/adb/modules/batt_spoof/`，属主 root、脚本可执行），然后重启。

> 安装到 `/data/adb/modules/batt_spoof/` 后，模块运行期会在该目录生成 `fake/`、`stage/`、`mount.log`、`daemon.pid`，这些属于运行时文件，不需要提交到仓库。

### 方式二：手动部署

```sh
su -c 'mkdir -p /data/adb/modules/batt_spoof'
# 将仓库内所有模块文件复制到 /data/adb/modules/batt_spoof/ 并 chmod 755 *.sh
su -c 'reboot'
```

## 配置

编辑模块目录下的 `config.sh`（安装前编辑仓库里的 `config.sh`，或安装后编辑 `/data/adb/modules/batt_spoof/config.sh`，重启生效）：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `TARGET_HEALTH_PCT` | `78` | 目标健康度百分比（整数，建议 75~80） |
| `FAKE_CYCLE` | 空 | 留空保留真实循环次数；设为整数如 `80` 则同步覆盖循环相关节点 |
| `FAKE_DEEP_DISCHG` | `0` | `FAKE_CYCLE` 开启时 `deep_dischg_counts` 的假值 |
| `ENABLE_LOG_CONTENT` | `1` | 是否覆盖 `battery_log_content` |
| `ENABLE_BCC_PARMS` | `1` | 是否覆盖 `bcc_parms` |
| `ENABLE_STD_CHARGE_FULL` | `1` | 是否覆盖 `charge_full` |
| `ENABLE_STD_UEVENT` | `1` | 是否启用动态 `uevent` 刷新守护 |
| `ENABLE_MOUNT_HIDE` | `1` | 是否通过 KernelSU `kernel_umount` 隐藏普通 app 命名空间中的挂载 |

修改 `config.sh` 后重启设备生效；若只想临时应用，也可以重启后手动执行 `su -c 'sh /data/adb/modules/batt_spoof/post-fs-data.sh'`（在 `service.sh` 之前执行即可写入隐藏列表）。

## 验证

```sh
su -c 'cat /sys/class/oplus_chg/battery/battery_fcc \
  /sys/class/oplus_chg/battery/battery_soh \
  /sys/class/oplus_chg/battery/battery_ui_soh \
  /sys/class/power_supply/battery/charge_full \
  /sys/class/power_supply/battery/cycle_count'
# 默认应显示：5226 / 78 / 78 / 5226000 / 656（循环次数取决于真实值或 FAKE_CYCLE）
```

查看日志：`/data/adb/modules/batt_spoof/mount.log`。

## 临时撤销 / 卸载

```sh
# 立即撤销全部挂载、停止守护进程并清理 kernel umount 条目（不删除模块文件）
su -c 'sh /data/adb/modules/batt_spoof/cleanup.sh'
```

- 在 KernelSU 管理器中卸载模块，或删除 `/data/adb/modules/batt_spoof/` 后重启；模块的 `uninstall.sh` 会调用 `cleanup.sh`。
- 如果卸载前挂载仍在，先执行一次 `cleanup.sh` 再删除目录。

## 实现说明与边界

- `su`/ksu 进程与 init 的挂载命名空间不同，因此 tmpfs 挂载、文件复制、bind mount、umount 都通过 `nsenter -t 1 -m --` 在 init 命名空间执行。
- 假文件放在以 `context=u:object_r:sysfs_battery_supply:s0` 挂载的 tmpfs 上，自动继承可被系统读取的 SELinux 标签。
- 挂载检测按 `readlink -f` 解析后的真实路径比对 `/proc/1/mountinfo`（`/sys/class/oplus_chg/battery` 是符号链接）。
- 挂载隐藏使用 KernelSU 内置 `kernel_umount`：内核只在未被授权 su 的普通 app 进程（zygote 子进程 setresuid 到 app uid）的 mount namespace 中卸载列表路径。**root/su、Termux（已授权 su）、system uid 1000、内核日志/售后工具仍可见挂载或真实内核数据**，这属于 KernelSU 机制边界。
- `battery_log_content` / `bcc_parms` 是开机时的静态快照，不会随电池状态实时重建；`uevent` 由守护进程动态刷新。

## 更新记录

- **v0.3.0**：优化 `service.sh` 启动逻辑（不再固定等待 20s）；`uevent` 仅在内容变化时写盘并减少 fork；静态假文件被系统改写后自动恢复；脚本内模块路径统一规范化为绝对路径；`cleanup.sh` 等待守护进程退出；完善作者信息。
- **v0.2.1**：接入 KernelSU `kernel_umount` 挂载隐藏；新增 `uninstall.sh`；`cleanup.sh` 清理隐藏条目。
- **v0.2.0**：完成核心/扩展节点、可选循环次数伪装、动态 `uevent` 守护及临时目录全量验证。

## License

[MIT](LICENSE) © 2026 Alhkxsj
