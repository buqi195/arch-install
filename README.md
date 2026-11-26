# Arch-install

Arch Linux LiveCD 自动安装脚本：**UEFI + GPT + Btrfs**，交互式收集磁盘与账号信息，一步装好可日常使用的 Arch 系统（zen 内核、Btrfs 子卷、swap 文件、国内源、archlinuxcn 仓库与 paru）。

> ⚠️ **警告：脚本会清空目标磁盘的全部数据。运行前务必确认选对了磁盘。**

> 本仓库同时保留 2017 年的旧半自动安装脚本（`config.sh` / `fdisk.sh` / `mount.sh` / `i3/`），旧说明见 [README-legacy.md](README-legacy.md)。本页文档对应新版 `arch-install.sh`。

---

## 目录

- [功能特性](#功能特性)
- [前置要求](#前置要求)
- [下载与运行](#下载与运行)
- [一键测试安装](#一键测试安装)
- [交互输入流程](#交互输入流程)
- [安装流程说明](#安装流程说明)
- [安装后的系统](#安装后的系统)
- [可调参数](#可调参数)
- [常见问题](#常见问题)
- [免责声明](#免责声明)

---

## 功能特性

### 磁盘布局

| 分区 | 大小 | 文件系统 | 标签 | 挂载点 |
|---|---|---|---|---|
| 分区 1 | 5 GiB | FAT32 (ESP) | `ARCHBOOT` | `/boot` |
| 分区 2 | 剩余全部 | Btrfs | `arch-root` | `/` 及各子卷 |

- GPT 分区表，第 1 分区带 `esp` 启动标志，UEFI 固件直接读取引导文件
- `/boot` 是独立的 FAT32 分区，内核镜像、initramfs、GRUB 配置都放在这里，固件无需 Btrfs 驱动

### Btrfs 子卷

创建 7 个扁平子卷并分别挂载：

| 子卷 | 挂载点 | 说明 |
|---|---|---|
| `@` | `/` | 根子卷 |
| `@opt` | `/opt` | |
| `@var` | `/var` | |
| `@tmp` | `/tmp` | |
| `@user` | `/user` | 独立数据目录 |
| `@home` | `/home` | 用户家目录 |
| `@swap` | `/swap` | 专用 swap 子卷，避免污染可快照的根子卷 |

普通子卷挂载参数：`rw,noatime,compress=zstd,ssd,space_cache=v2,discard=async`
swap 子卷刻意去掉压缩和 discard：`rw,noatime,ssd,space_cache=v2`

### swap 文件

- 在 `@swap` 子卷创建 8G swap 文件 `/swap/swapfile`
- 通过 `chattr +C` 关闭 COW（Btrfs 上 swap 文件必需），`chmod 600` 限制权限
- 放在独立子卷的好处：**根子卷可以随时做快照**，不会因为活动 swap 文件而失败

### 系统与软件

- 内核：`linux`（官方）+ `linux-zen` / `linux-zen-headers`，引导自动加载 `intel-ucode`
- 引导：GRUB（x86_64-efi）+ `efibootmgr`，显式写入 `rootflags=subvol=@` 并重建 initramfs
- 用户：交互输入用户名，主组 `users`、附加组 `wheel`（启用 sudo）、shell 为 `zsh`
- 源：清华 / 中科大 / 阿里云 / 华为云，LiveCD 和新系统都替换
- 仓库：追加 `[archlinuxcn]`（中科大镜像），完整处理 GPG 信任链后安装 `paru`
- 网络：NetworkManager 开机自启；无网络时用 `nmcli` 引导连接 WiFi

---

## 前置要求

1. **以 UEFI 模式启动 LiveCD**（脚本会检查 `/sys/firmware/efi`，Legacy BIOS 会直接报错退出）
2. **root 权限**：在 LiveCD 的 root 终端下运行
3. **目标磁盘**：容量足够，且其中数据可以全部删除
4. **网络**：能访问国内镜像站；断网时脚本会引导你连 WiFi
5. **Intel CPU**（`intel-ucode` 针对 Intel；AMD 机器请自行调整包列表）

---

## 下载与运行

推荐从 Gitee 下载（国内直连，无需代理）：

```bash
curl -fLO https://gitee.com/chsky/Arch-install/raw/master/arch-install.sh
chmod +x arch-install.sh
bash arch-install.sh
```

GitHub 仓库同步地址：`https://github.com/buqi195/arch-install`（raw 直链 `https://raw.githubusercontent.com/buqi195/arch-install/master/arch-install.sh`，国内可能不稳定）。

也可以先下载查看、按需要修改变量区，再运行。

> 脚本所有运行时提示均为**英文**：LiveCD 的 TTY 控制台没有中文字形，中文会乱码。文件中的中文全部是注释，不影响执行。

---

## 一键测试安装

正式安装前可以先用测试模式完整演练一遍，验证分区、子卷、swap、pacstrap、chroot 配置和 GRUB 安装等流程都能跑通：

```bash
bash arch-install.sh --test                              # 默认镜像 /root/arch-test.img，大小 30G
bash arch-install.sh --test --test-size 40G              # 自定义镜像大小
bash arch-install.sh --test --test-image /mnt/disk/test.img --test-size 40G   # 自定义镜像路径
```

**工作原理**

- 用 `truncate` 创建指定大小的稀疏镜像文件，再通过 `losetup` 绑定成 `/dev/loopN` 设备作为安装目标
- 在 loop 设备上执行与真实安装完全相同的全部步骤（分区、格式化、子卷、swap、pacstrap、GRUB 等）
- 测试模式**不会碰任何真实磁盘**，也**不会写固件 NVRAM**（`grub-install` 加 `--no-nvram`），因此不会污染现有系统启动项
- 主机名、用户名、密码使用固定测试值（`testhost` / `testuser` / `testpass`），所有步骤确认自动跳过，一条命令跑完全程

**前置要求与限制**

- 需要 `losetup`（Arch LiveCD 自带）
- 镜像所在分区要有足够可用空间（建议 40G+；若放在 LiveCD 的内存盘 `/root`，注意内存占用）
- 测试完成后 loop 设备里的系统**不能被固件引导**，这是正常的——测试的目的是验证安装流程，不是得到可启动系统

**测试结束后清理**

脚本完成或异常退出时都会给出清理命令，手动执行即可：

```bash
umount -R /mnt                                      # 若仍有挂载
losetup -d /dev/loop0                               # 解绑 loop 设备（用脚本打印的实际设备名）
rm -f /root/arch-test.img                           # 删除镜像文件
```

> 注意：`--test` 是完整安装演练，会真实下载软件包并写入镜像，耗时与真实安装相当。它只是把操作对象从真实磁盘换成了镜像文件。

---

## 交互输入流程

运行后按提示输入，顺序如下：

### 1. 选择目标磁盘

脚本用 `lsblk` 列出所有磁盘供选择：

```
>>> Available disks:
  [1] /dev/sda         (120G)
  [2] /dev/nvme0n1     (512G)
Select target disk [1-2]:
```

输入序号即可。非数字、越界、空输入都会被拒绝。

### 2. 输入主机名

```
Enter hostname [archlinux]:
```

回车使用默认值 `archlinux`。只允许字母、数字和连字符，且以字母或数字开头。

### 3. 输入用户名

```
Enter username [buqi]:
```

回车使用默认值 `buqi`。要求小写字母或下划线开头，只允许小写字母、数字、`_`、`-`。

### 4. 输入两次密码

```
Enter root password:
Confirm root password:
Enter password for 'buqi':
Confirm password for 'buqi':
```

- 输入不回显，支持空格
- 密码不能为空，两次必须一致，否则会要求重输
- 密码不会打印到屏幕上

### 5. 汇总确认

```
>>> Summary: disk=/dev/nvme0n1  host=archlinux  user=buqi
```

确认无误后再继续。

---

## 安装流程说明

脚本共 14 个阶段，每个关键步骤执行前都会暂停确认：

- **普通步骤**：显示 `Continue? [Y/n]:`，回车继续，输入 `n` / `no` 中止
- **破坏性步骤**（分区格式化）：必须完整输入大写 `YES` 才继续，直接回车或小写 `yes` 都会拒绝

完整阶段：

| 阶段 | 内容 |
|---|---|
| 二 | 前置检查 + 选择磁盘 + 收集主机名/用户名/密码 |
| 三 | 确认机制初始化 |
| 四 | 网络检测，必要时引导连接 WiFi |
| 五 | 替换 LiveCD 镜像源 |
| 六 | GPT 分区 + 自动识别 NVMe/SATA 分区名 |
| 七 | 格式化、创建 7 个 Btrfs 子卷 |
| 八 | 按子卷分别挂载，挂载 boot 分区到 `/boot` |
| 九 | 创建并启用 swap 文件 |
| 十 | `pacstrap` 安装系统 + 生成 fstab |
| 十一 | chroot 配置时区、locale、主机名、用户、sudo |
| 十二 | 内核参数 + 重建 initramfs + 安装 GRUB |
| 十三 | 国内源 + archlinuxcn 仓库 + paru |
| 十四 | 卸载挂载、完成提示 |

脚本异常退出时会提示手动清理挂载：

```
umount -R /mnt
```

---

## 安装后的系统

- 重启后拔出 LiveCD：`reboot`
- 用你在第 3、4 步设置的用户名和密码登录
- 该用户属于 `wheel` 组，可使用 `sudo`
- 默认 shell 是 `zsh`
- `paru` 已安装并配置好（`~/.config/paru/paru.conf`，开启 `BottomUp`），可直接使用：

```bash
paru -Syu
paru -S 包名
```

> 关于 AUR 镜像：**不要**配置清华 AUR 镜像 `aur.tuna.tsinghua.edu.cn`，该服务已停止，会报 403。脚本默认使用官方 AUR 源。如确有加速需求，可在 `paru.conf` 的 `[options]` 段自行添加其他可用镜像（例如 `AurUrl = https://aur.bfsu.edu.cn`，先确认可用性）。

---

## 可调参数

脚本开头的「变量定义区」可按需修改：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `BOOT_START` / `BOOT_END` | `1MiB` / `5GiB` | boot 分区起止位置 |
| `TIMEZONE` | `Asia/Shanghai` | 时区 |
| `LOCALE` | `en_US.UTF-8` | 系统语言 |
| `KEYMAP` | `us` | 控制台键盘布局 |
| `SWAP_SIZE` | `8G` | swap 文件大小 |
| `HOSTNAME` | `archlinux` | 默认主机名（运行时可覆盖） |
| `USERNAME` | `buqi` | 默认用户名（运行时可覆盖） |
| `USER_GROUPS` | `users,wheel` | 用户附加组 |
| `PACSTRAP_PKGS` | 见脚本 | 安装的软件包数组，按用途分组，增删包改这里 |
| `CONFIRM_STEPS` | `yes` | 改为 `no` 可跳过全部确认，无人值守全自动安装 |
| `TEST_IMAGE` | `/root/arch-test.img` | 测试模式镜像路径 |
| `TEST_IMAGE_SIZE` | `30G` | 测试模式镜像大小 |
| `TEST_USER` / `TEST_PASSWORD` | `testuser` / `testpass` | 测试模式固定凭据 |

---

## 常见问题

**Q：运行时提示为什么是英文？**
A：LiveCD 的 TTY 控制台没有中文字形，中文 `echo` 会乱码。文件内的中文注释仅供编辑器阅读，不参与执行。

**Q：脚本在 `grub-install` 阶段失败？**
A：确认是以 UEFI 模式启动的 LiveCD；Legacy BIOS 会在前置检查阶段就被拒绝。

**Q：`paru` 报 403 或签名错误？**
A：403 通常是配置了已停服的清华 AUR 镜像，删掉 `AurUrl` 行即可。签名错误多为密钥环未信任，可依次执行：
```bash
sudo pacman-key --populate archlinux
sudo pacman-key --lsign-key "farseerfc@archlinux.org"
sudo pacman -Sy
sudo pacman -S archlinuxcn-keyring
sudo pacman-key --populate archlinuxcn
sudo pacman -S paru
```

**Q：脚本中途失败，`/mnt` 还挂着怎么办？**
A：按脚本退出时的提示执行 `umount -R /mnt`，检查原因后重跑。

**Q：我从 Windows 传脚本上去，执行时报 `\r: command not found`？**
A：脚本被转成了 CRLF 换行。仓库中的 `.gitattributes` 已强制 `*.sh` 使用 LF；如果你是手工复制内容，请确保以 LF 换行保存。

---

## 免责声明

本脚本会**不可逆地清空目标磁盘**。使用者应自行确认磁盘选择、备份重要数据，并理解每一步的含义。作者不对数据丢失或硬件损坏承担责任。首次使用建议在测试环境或可随时重装的设备上验证。