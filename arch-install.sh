#!/bin/bash
# =============================================================================
# Arch Linux LiveCD 自动安装脚本 (UEFI + GPT + Btrfs)
# -----------------------------------------------------------------------------
# 功能概述:
#   1. 分区方案: 5G 独立 boot 分区 (FAT32, 挂载到 /boot, 作为 ESP) + 剩余全部给 Btrfs
#   2. Btrfs 子卷: @ / @opt / @var / @tmp / @user / @home / @swap
#      - boot 分区直接挂载到 /boot, 存放内核镜像、initramfs 与 GRUB 引导文件
#   3. 使用 Btrfs swap 文件作为交换空间 (放在独立的 @swap 子卷, 不占用可快照的根子卷)
#   4. 挂载时配置标签命名 + 参数优化 (noatime/compress=zstd/ssd/space_cache=v2)
#   5. 安装 zen 内核 + intel-ucode + efibootmgr (确保 UEFI 引导可用)
#   6. 运行前自动检测网络, 无网络时引导连接 WiFi (nmcli)
#   7. 更换清华/中科大/阿里/华为国内源, 启用 archlinuxcn 仓库, 安装 paru 管理 AUR
#   8. 每个关键步骤执行前暂停确认: 普通步骤 y/n (回车默认继续), 破坏性步骤需输入大写 YES
#      - 如需无人值守全自动安装, 把变量 CONFIRM_STEPS 改为 no 即可跳过全部确认
#   9. 运行时交互输入: 目标磁盘从列表选择, 主机名/用户名可回车用默认值, 密码两次输入确认
#   10. 一键测试模式: bash arch-install.sh --test, 在 loop 虚拟盘上走完整安装流程,
#       不碰真实磁盘、不写固件 NVRAM (需指定有足够空间的可写镜像路径)
#
# 注意事项:
#   - 本脚本会【清空目标磁盘全部数据】, 请在运行前确认目标盘无误
#   - 必须以 UEFI 模式启动 LiveCD 后运行本脚本
#   - 目标磁盘、主机名、用户名、密码均在运行时交互输入 (挂载点挂载在 /mnt)
#   - 请在 LiveCD 环境 (root 用户) 下运行:  bash arch-install.sh
#   - 若未连接网络, 脚本会提示输入 WiFi 名称与密码 (密码输入不回显)
#   - 【重要】所有运行时提示均为英文: LiveCD 的 TTY 控制台无中文字形, 中文会乱码;
#     下方中文内容全部是注释 (不执行), 仅供你在编辑器中阅读
# =============================================================================

# 开启严格模式: 任何命令失败即退出, 未定义变量报错, 管道失败也报错
set -euo pipefail

# -----------------------------------------------------------------------------
# 一、变量定义区 (可按需修改)
# -----------------------------------------------------------------------------
BOOT_START="1MiB"               # boot 分区起始位置 (留出 1MiB 对齐空间)
BOOT_END="5GiB"                 # boot 分区结束位置 (即 boot 分区大小约 5G)
BOOT_MOUNT_OPTS="defaults,noatime,fmask=0022,dmask=0022"   # boot/ESP(FAT32) 分区挂载参数
ROOT_MNT="/mnt"                 # 安装系统的临时挂载根目录
HOSTNAME="archlinux"            # 默认主机名 (运行时交互输入, 回车保留此值)
TIMEZONE="Asia/Shanghai"        # 时区 (按需修改, 可改为 Asia/Hong_Kong 等)
LOCALE="en_US.UTF-8"            # 默认语言环境
KEYMAP="us"                     # 键盘布局 (可改为 cn 等, 视实际需求)
USERNAME="buqi"                # 默认用户名 (运行时交互输入, 回车保留此值)
USER_GROUPS="users,wheel"       # 普通用户所属附加组
SWAP_SIZE="8G"                  # swap 文件大小 (按需修改)

# 一键测试模式配置 (命令行加 --test 启用; 在 loop 虚拟盘上安装, 不碰真实磁盘)
TEST_MODE="no"                  # 测试模式开关 (--test 置 yes; 跳过真实磁盘操作与固件写入)
TEST_IMAGE="/root/arch-test.img"   # 测试镜像路径 (需放在有足够空间的可写分区, 建议 40G+)
TEST_IMAGE_SIZE="30G"           # 测试镜像大小 (需 > boot 5G + 系统占用)
TEST_USER="testuser"            # 测试模式的固定用户名 (跳过交互)
TEST_PASSWORD="testpass"        # 测试模式的固定密码 (跳过交互)

# 说明: DISK(目标磁盘)、USER_PASSWORD、ROOT_PASSWORD 不再硬编码, 改为运行时交互收集:
#       磁盘从列表选择, 密码两次输入确认 (见第二章); 测试模式用上面的固定值跳过交互

# 国内镜像源地址 (用于替换官方源, 加速 pacstrap 下载)
CN_MIRRORS="# 中国境内镜像源 (由安装脚本写入)
Server = https://mirrors.tuna.tsinghua.edu.cn/archlinux/\$repo/os/\$arch
Server = https://mirrors.ustc.edu.cn/archlinux/\$repo/os/\$arch
Server = https://mirrors.aliyun.com/archlinux/\$repo/os/\$arch
Server = https://repo.huaweicloud.com/archlinux/\$repo/os/\$arch"   # 清华/中科大/阿里/华为 四选源

# 网络检测目标 (用 ping 判断是否能连通外网)
PING_TARGET="mirrors.tuna.tsinghua.edu.cn"   # 检测目标: 清华镜像站 (国内可达性好)
WIFI_INTERFACE="wlan0"                        # 默认无线网卡名 (脚本会尝试自动探测)

# Btrfs 子卷挂载时使用的优化参数 (标签命名见下方 /etc/fstab 生成逻辑)
BTRFS_MOUNT_OPTS="rw,noatime,compress=zstd,ssd,space_cache=v2,discard=async"

# swap 专用子卷的挂载参数: 刻意去掉压缩与 discard (ArchWiki 的 Btrfs swap 要求)
BTRFS_SWAP_MOUNT_OPTS="rw,noatime,ssd,space_cache=v2"

# pacstrap 要安装的软件包列表 (按用途分组, 便于增删; sudo 与 git 为 paru 依赖)
PACSTRAP_PKGS=(                                            # 定义软件包数组
    base base-devel                                        # 基础系统 + 开发工具链
    linux linux-zen linux-zen-headers                      # 内核: 官方 linux + zen 内核及头文件
    linux-firmware intel-ucode                             # 固件 + Intel CPU 微码
    vim networkmanager                                     # 编辑器 + 网络管理器
    grub efibootmgr btrfs-progs                            # 引导程序 + UEFI 启动项工具 + Btrfs 工具
    zsh sudo git                                           # zsh + sudo + git (后两者为 paru 所需)
)                                                          # 结束数组定义

# -----------------------------------------------------------------------------
# 一·补充、命令行参数解析 (支持 --test 一键测试安装模式)
# -----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do                                    # 循环解析全部命令行参数
    case "$1" in                                            # 按参数名分支处理
        --test)                                             # 启用一键测试安装模式
            TEST_MODE="yes"                                 # 打开测试模式开关
            shift                                           # 消费该参数
            ;;
        --test-image)                                       # 指定测试镜像文件路径
            TEST_IMAGE="$2"                                 # 采用用户给定的镜像路径
            shift 2                                         # 消费参数及其取值
            ;;
        --test-size)                                        # 指定测试镜像大小
            TEST_IMAGE_SIZE="$2"                            # 采用用户给定的镜像大小
            shift 2                                         # 消费参数及其取值
            ;;
        --help|-h)                                          # 打印用法后退出
            echo "Usage: bash arch-install.sh [--test] [--test-image PATH] [--test-size SIZE]"   # 打印用法
            exit 0                                          # 正常退出
            ;;
        *)                                                  # 未知参数
            echo "ERROR: unknown option: $1" >&2            # 报错提示未知参数
            exit 1                                          # 退出脚本
            ;;
    esac                                                    # 结束 case 分支
done                                                        # 结束 while 循环

# -----------------------------------------------------------------------------
# 退出陷阱: 脚本异常退出时提示用户检查挂载并手动清理
# -----------------------------------------------------------------------------
on_exit() {                                                # 定义退出处理函数
    local _rc=$?                                           # 第一时间捕获退出码 ($? 会被后续命令改变)
    if [[ $_rc -ne 0 ]]; then                              # 仅当异常退出时执行提示
        echo "--------------------------------------------------" >&2   # 打印分隔线到标准错误
        echo "ERROR: Script stopped (exit code $_rc)." >&2    # 提示脚本已异常停止及退出码
        echo "If $ROOT_MNT is mounted, clean up with: umount -R $ROOT_MNT" >&2   # 提示手动卸载命令
        if [[ "$TEST_MODE" == "yes" && -n "${TEST_LOOP:-}" ]]; then   # 测试模式且已建立 loop 设备时
            echo "TEST mode: detaching loop device $TEST_LOOP ..." >&2   # 提示正在解绑
            losetup -d "$TEST_LOOP" 2>/dev/null || true     # 解绑 loop 设备 (失败则忽略)
            echo "TEST mode: image kept at $TEST_IMAGE (remove manually if not needed)." >&2   # 提示镜像文件保留位置
        fi                                                  # 结束 if 判断
    fi                                                      # 结束 if 判断
}                                                           # 结束函数定义
trap on_exit EXIT                                           # 注册 EXIT 陷阱, 覆盖后续所有异常退出

# -----------------------------------------------------------------------------
# 二、前置检查与信息收集: root/UEFI 检查 + 选择磁盘 + 输入主机名/用户名/密码
# -----------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then                                  # 判断当前用户是否为 root
    echo "ERROR: Please run this script as root." >&2        # 若不是 root 则输出错误
    exit 1                                                  # 退出脚本, 返回错误码 1
fi                                                          # 结束 if 判断

if [[ "$TEST_MODE" != "yes" && ! -d /sys/firmware/efi ]]; then   # 检查 UEFI 启动模式 (测试模式跳过: 用 --no-nvram 不写固件)
    echo "ERROR: Boot the LiveCD in UEFI mode (Legacy BIOS detected)." >&2   # 非 UEFI 则报错
    exit 1                                                  # 退出脚本, 避免 grub-install 失败
fi                                                          # 结束 if 判断

# --- 2.1 确定目标磁盘: 测试模式用 loop 镜像, 正常模式列表选择 ---
if [[ "$TEST_MODE" == "yes" ]]; then                        # 判断是否为测试模式
    echo ">>> TEST MODE: creating a loop device from image file..."   # 提示正在创建测试环境
    if ! command -v losetup >/dev/null 2>&1; then           # 检查 losetup 命令是否存在
        echo "ERROR: losetup not found, cannot run test mode." >&2   # 缺少工具则报错
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断
    mkdir -p "$(dirname "$TEST_IMAGE")"                     # 确保镜像所在目录存在
    if [[ ! -f "$TEST_IMAGE" ]]; then                       # 若镜像文件尚不存在
        truncate -s "$TEST_IMAGE_SIZE" "$TEST_IMAGE"        # 创建指定大小的稀疏镜像文件
    fi                                                      # 结束 if 判断
    TEST_LOOP="$(losetup -f --show "$TEST_IMAGE")"          # 绑定镜像到空闲 loop 设备并取得设备名
    DISK="$TEST_LOOP"                                       # 将目标磁盘设为该 loop 设备
    echo ">>> TEST image: $TEST_IMAGE ($TEST_IMAGE_SIZE)"    # 打印镜像路径与大小
    echo ">>> TEST loop device: $DISK"                      # 打印 loop 设备名
else                                                        # 正常安装模式: 列出真实磁盘供选择
    echo ">>> Available disks:"                             # 提示即将列出磁盘
    mapfile -t DISK_LIST < <(lsblk -d -n -p -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}')   # 读取所有磁盘设备名到数组
    if [[ ${#DISK_LIST[@]} -eq 0 ]]; then                   # 若未检测到任何磁盘
        echo "ERROR: no disks detected." >&2                # 报错提示
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断
    for _i in "${!DISK_LIST[@]}"; do                        # 遍历磁盘数组
        _size="$(lsblk -d -n -o SIZE "${DISK_LIST[$_i]}" 2>/dev/null)"   # 查询当前磁盘大小
        printf "  [%d] %-14s (%s)\n" "$((_i+1))" "${DISK_LIST[$_i]}" "$_size"   # 打印序号、设备名与大小
    done                                                    # 结束 for 循环
    read -rp "Select target disk [1-${#DISK_LIST[@]}]: " _disk_choice || _disk_choice=""   # 读取用户选择的序号
    if [[ ! "$_disk_choice" =~ ^[0-9]+$ ]] || (( _disk_choice < 1 || _disk_choice > ${#DISK_LIST[@]} )); then   # 校验序号合法性
        echo "ERROR: invalid selection." >&2                # 非法序号报错
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断
    DISK="${DISK_LIST[$((_disk_choice-1))]}"                # 设置目标磁盘为所选设备
fi                                                          # 结束测试/正常模式判断
echo ">>> Target disk: $DISK"                               # 打印选定的目标磁盘
echo ">>> WARNING: All data on this disk will be ERASED!"    # 打印风险提示

# --- 2.2 收集主机名 (测试模式用固定值; 正常模式回车保留默认, 仅字母数字与连字符) ---
while true; do                                              # 循环直到输入合法
    if [[ "$TEST_MODE" == "yes" ]]; then                    # 测试模式跳过交互
        _hostname="testhost"                                # 使用固定测试主机名
    else                                                    # 正常模式读取键盘输入
        read -rp "Enter hostname [$HOSTNAME]: " _hostname || _hostname=""   # 读取主机名, EOF 视为空
    fi                                                      # 结束 if 判断
    _hostname="${_hostname:-$HOSTNAME}"                     # 空输入则保留默认主机名
    if [[ "$_hostname" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]; then   # 校验: 字母数字开头, 仅含字母数字与连字符
        HOSTNAME="$_hostname"                               # 合法则采用
        break                                               # 跳出循环
    fi                                                      # 结束 if 判断
    echo "ERROR: invalid hostname (letters, digits and '-' only)." >&2   # 非法主机名提示
done                                                        # 结束 while 循环

# --- 2.3 收集用户名 (测试模式用固定值; 正常模式回车保留默认, 小写字母开头) ---
while true; do                                              # 循环直到输入合法
    if [[ "$TEST_MODE" == "yes" ]]; then                    # 测试模式跳过交互
        _username="$TEST_USER"                              # 使用固定测试用户名
    else                                                    # 正常模式读取键盘输入
        read -rp "Enter username [$USERNAME]: " _username || _username=""   # 读取用户名, EOF 视为空
    fi                                                      # 结束 if 判断
    _username="${_username:-$USERNAME}"                     # 空输入则保留默认用户名
    if [[ "$_username" =~ ^[a-z_][a-z0-9_-]*$ ]]; then      # 校验: 小写字母/下划线开头, 仅含小写字母数字下划线连字符
        USERNAME="$_username"                               # 合法则采用
        break                                               # 跳出循环
    fi                                                      # 结束 if 判断
    echo "ERROR: invalid username (lowercase letters, digits, '_' or '-' only)." >&2   # 非法用户名提示
done                                                        # 结束 while 循环

# --- 2.4 收集密码 (两次输入一致且非空, 输入不回显) ---
# 密码读取函数: 参数1=用途标签; 通过 stdout 输出最终密码供命令替换捕获
read_password() {                                           # 定义密码读取函数
    local _label="$1"                                       # 接收密码用途标签
    local _pw1 _pw2                                         # 声明两个本地变量
    while true; do                                          # 循环直到输入有效
        IFS= read -rsp "Enter $_label: " _pw1 || { echo >&2; echo "ERROR: no input (EOF)." >&2; exit 1; }   # 读第一遍(不回显, 保留空格)
        echo >&2                                            # 补换行到 stderr, 避免污染 stdout
        IFS= read -rsp "Confirm $_label: " _pw2 || { echo >&2; echo "ERROR: no input (EOF)." >&2; exit 1; }  # 读第二遍(不回显)
        echo >&2                                            # 补换行到 stderr
        if [[ -z "$_pw1" ]]; then                           # 若密码为空
            echo "ERROR: password cannot be empty." >&2     # 提示不能为空
            continue                                        # 重新输入
        fi                                                  # 结束 if 判断
        if [[ "$_pw1" != "$_pw2" ]]; then                   # 若两次输入不一致
            echo "ERROR: passwords do not match, try again." >&2   # 提示不一致
            continue                                        # 重新输入
        fi                                                  # 结束 if 判断
        printf '%s' "$_pw1"                                 # 输出最终密码到 stdout 供命令替换捕获
        return 0                                            # 成功返回
    done                                                    # 结束 while 循环
}                                                           # 结束函数定义

if [[ "$TEST_MODE" == "yes" ]]; then                        # 判断是否为测试模式
    ROOT_PASSWORD="$TEST_PASSWORD"                          # 使用固定测试 root 密码, 跳过交互
    USER_PASSWORD="$TEST_PASSWORD"                          # 使用固定测试用户密码, 跳过交互
else                                                        # 正常模式交互读取密码
    ROOT_PASSWORD="$(read_password 'root password')"        # 交互读取 root 密码 (两次一致)
    USER_PASSWORD="$(read_password "password for '$USERNAME'")" # 交互读取普通用户密码 (两次一致)
fi                                                          # 结束 if 判断

# 汇总本次将使用的关键配置 (不含密码, 避免明文泄露)
echo ">>> Summary: disk=$DISK  host=$HOSTNAME  user=$USERNAME"   # 打印磁盘/主机名/用户名汇总
if [[ "$TEST_MODE" == "yes" ]]; then                        # 测试模式额外提示
    echo ">>> TEST MODE: confirmations are auto-skipped, no firmware/NVRAM writes."   # 提示确认已跳过且不会写固件
fi                                                          # 结束 if 判断

# -----------------------------------------------------------------------------
# 三、步骤确认机制 (每个关键步骤执行前暂停, 等待用户确认)
# -----------------------------------------------------------------------------
CONFIRM_STEPS="yes"                                         # 全局开关: no=跳过全部确认(全自动), 默认 yes 逐步确认
if [[ "$TEST_MODE" == "yes" ]]; then                        # 测试模式一键运行
    CONFIRM_STEPS="no"                                      # 自动跳过所有确认, 无需人工干预
fi                                                          # 结束 if 判断

# 普通步骤确认函数: 参数1=步骤描述; 回车默认继续, 输入 n/no 则中止脚本
confirm_step() {                                            # 定义普通步骤确认函数
    local _desc="$1"                                        # 接收传入的步骤描述文本
    local _answer="y"                                       # 默认答案为 y (直接回车即继续)
    [[ "$CONFIRM_STEPS" == "yes" ]] || return 0             # 若全局关闭确认则直接返回成功
    echo                                                    # 打印空行, 视觉分隔
    echo "--------------------------------------------------"   # 打印分隔线
    echo "STEP: $_desc"                                     # 打印即将执行的步骤描述
    read -rp "Continue? [Y/n]: " _answer || true            # 读取用户选择, EOF 时保持默认 y
    case "$_answer" in                                      # 根据用户输入分支判断
        n|N|no|No|NO)                                       # 用户明确拒绝
            echo "ERROR: Aborted by user at: $_desc" >&2    # 打印中止原因
            exit 1                                          # 退出脚本, 返回错误码 1
            ;;                                              # 结束该分支
    esac                                                    # 结束 case 判断
    echo ">>> Confirmed, proceeding..."                     # 提示用户已确认并继续
}                                                           # 结束函数定义

# 危险操作确认函数: 参数1=操作描述; 必须完整输入大写 YES 才继续 (用于清空磁盘等不可逆操作)
confirm_danger() {                                          # 定义危险操作确认函数
    local _desc="$1"                                        # 接收传入的操作描述文本
    local _answer=""                                        # 默认空答案 (不安全, 必须显式输入)
    [[ "$CONFIRM_STEPS" == "yes" ]] || return 0             # 若全局关闭确认则直接返回成功
    echo                                                    # 打印空行
    echo "!!! WARNING: DESTRUCTIVE OPERATION !!!"           # 醒目提示这是不可逆的破坏性操作
    echo "$_desc"                                           # 打印具体操作内容
    read -rp "Type YES (uppercase) to continue: " _answer || true   # 要求输入大写 YES, EOF 时保持空值
    if [[ "$_answer" != "YES" ]]; then                      # 若输入不是精确的大写 YES
        echo "ERROR: Aborted by user (destructive step cancelled)." >&2   # 提示操作已取消
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断
}                                                           # 结束函数定义

# -----------------------------------------------------------------------------
# 四、网络检测 (无网络时引导用户连接 WiFi)
# -----------------------------------------------------------------------------
confirm_step "Check network and connect WiFi if needed"      # 网络检测前请求用户确认
# 退出码判断网络: 能收到 1 个 ping 回包即认为网络可用
check_network() {                                           # 定义网络检测函数
    if ping -c 1 -W 3 "$PING_TARGET" >/dev/null 2>&1; then  # 先按域名 ping (DNS 正常时)
        return 0                                            # 域名可达, 判定有网络
    fi                                                      # 结束 if 判断
    ping -c 1 -W 3 223.5.5.5 >/dev/null 2>&1               # 域名失败则 ping 阿里公共 DNS (绕过 DNS 判断是否真正断网)
}                                                           # 结束函数定义

if ! check_network; then                                    # 若当前无网络
    echo ">>> No network detected, trying to connect WiFi..."   # 提示用户即将配置 WiFi

    # 自动探测无线网卡: 优先使用 iw dev 列出的第一块无线设备
    if command -v iw >/dev/null 2>&1; then                   # 检查 iw 命令是否存在
        DETECTED_WIFI="$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')"   # 取第一个无线接口名
        if [[ -n "$DETECTED_WIFI" ]]; then                   # 若探测到无线网卡
            WIFI_INTERFACE="$DETECTED_WIFI"                  # 使用探测到的网卡名覆盖默认值
        fi                                                  # 结束 if 判断
    fi                                                      # 结束 if 判断

    # 用 nmcli (NetworkManager 命令行) 扫描并列出可用 WiFi 网络
    echo ">>> Scanning nearby WiFi networks:"                # 提示扫描结果
    nmcli device wifi list ifname "$WIFI_INTERFACE" --rescan yes || true   # 扫描并列出 WiFi (失败则继续)

    read -rp "Enter WiFi SSID: " WIFI_SSID || { echo "ERROR: no SSID entered (EOF)." >&2; exit 1; }   # 读取 WiFi 名称, EOF 则报错退出
    if [[ -z "$WIFI_SSID" ]]; then                          # 若 SSID 为空 (直接回车)
        echo "ERROR: empty SSID, cannot continue." >&2      # 提示 SSID 不能为空
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断
    read -rsp "Enter WiFi password: " WIFI_PASSWORD || { echo; echo "ERROR: no password entered (EOF)." >&2; exit 1; }   # 读取密码(不回显), EOF 则报错退出
    echo                                                    # 密码输入后补一个换行

    # 连接 WiFi: nmcli 会自动写入配置并获取 DHCP 地址
    if ! nmcli device wifi connect "$WIFI_SSID" password "$WIFI_PASSWORD" \
        ifname "$WIFI_INTERFACE"; then                      # 用给定 SSID 与密码连接 WiFi
        echo "ERROR: WiFi connection failed, please check SSID and password." >&2   # 连接失败给出明确提示
        exit 1                                              # 退出脚本
    fi                                                      # 结束 if 判断

    # 等待网络就绪: 最多重试 15 次, 每次间隔 2 秒
    for _ in {1..15}; do                                    # 循环等待网络
        if check_network; then                              # 若网络已通
            break                                           # 跳出等待循环
        fi                                                  # 结束 if 判断
        sleep 2                                             # 等待 2 秒后重试
    done                                                    # 结束 for 循环
fi                                                          # 结束 if 判断

# 最终确认网络: 若仍无网络则退出, 避免后续 pacstrap 失败
if ! check_network; then                                    # 再次检测网络
    echo "ERROR: Still no network, please check the WiFi connection." >&2   # 报错提示
    exit 1                                                  # 退出脚本
fi                                                          # 结束 if 判断
echo ">>> Network check passed."                            # 提示网络正常

# -----------------------------------------------------------------------------
# 五、替换国内镜像源 (在 LiveCD 中替换, 使 pacstrap 走国内源)
# -----------------------------------------------------------------------------
confirm_step "Replace LiveCD mirrorlist with China mirrors"  # 替换 LiveCD 镜像源前请求确认
cp /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.bak    # 备份 LiveCD 原始镜像源列表
printf '%s\n' "$CN_MIRRORS" > /etc/pacman.d/mirrorlist      # 写入国内镜像源到 LiveCD

# -----------------------------------------------------------------------------
# 六、磁盘分区: GPT + 5G boot(ESP) 分区 + 剩余 Btrfs 分区
# -----------------------------------------------------------------------------
# 破坏性操作: 分区+格式化会清空磁盘, 必须完整输入大写 YES 才继续 (覆盖第三、四节)
confirm_danger "This will ERASE ALL DATA on $DISK, then create 5G boot + Btrfs partitions and format them"
wipefs -a "$DISK"                                           # 清除磁盘上已有的所有文件系统签名
parted -s "$DISK" mklabel gpt                               # 创建 GPT 分区表
parted -s "$DISK" mkpart ESP fat32 "$BOOT_START" "$BOOT_END"   # 创建 boot/ESP 分区 (FAT32, 约 5G; 分区名必须是无空格单词, 带空格会被 parted 拆成多个 token 报错)
parted -s "$DISK" set 1 esp on                              # 为第 1 分区设置 esp 启动标志 (UEFI 必需)
parted -s "$DISK" mkpart primary btrfs "$BOOT_END" 100%     # 创建 Btrfs 分区, 占用剩余全部空间
partprobe "$DISK"                                           # 通知内核重新读取分区表

# 依据磁盘命名规则自动拼接分区设备名 (nvme/loop 需加 p 前缀, sata/scsi 直接加数字)
if [[ "$DISK" =~ nvme|loop ]]; then                         # 判断是否为 NVMe 或 loop 设备 (两者分区均带 p 前缀)
    ESP_PART="${DISK}p1"                                    # ESP 分区命名为 p1
    BTRFS_PART="${DISK}p2"                                  # Btrfs 分区命名为 p2
else                                                        # 否则为普通 SATA/SCSI 设备
    ESP_PART="${DISK}1"                                     # 普通设备的 boot/ESP 分区为 1
    BTRFS_PART="${DISK}2"                                   # 普通设备的 Btrfs 分区为 2
fi                                                          # 结束 if 判断

# -----------------------------------------------------------------------------
# 七、格式化分区: boot 分区为 FAT32, 剩余分区为 Btrfs
# -----------------------------------------------------------------------------
mkfs.fat -F32 -n "ARCHBOOT" "$ESP_PART"                     # 格式化 boot 分区为 FAT32 并打标签 ARCHBOOT
mkfs.btrfs -f -L "arch-root" "$BTRFS_PART"                  # 格式化 Btrfs 分区并打标签 arch-root
mount -o "$BTRFS_MOUNT_OPTS" "$BTRFS_PART" "$ROOT_MNT"      # 以优化参数挂载 Btrfs 到 /mnt

# 在挂载点下创建扁平结构的顶层子卷 (每个对应一个独立挂载点)
btrfs subvolume create "$ROOT_MNT/@"                        # 创建 root 子卷 @
btrfs subvolume create "$ROOT_MNT/@opt"                     # 创建 opt 子卷 @opt
btrfs subvolume create "$ROOT_MNT/@var"                     # 创建 var 子卷 @var
btrfs subvolume create "$ROOT_MNT/@tmp"                     # 创建 tmp 子卷 @tmp
btrfs subvolume create "$ROOT_MNT/@user"                    # 创建 user 子卷 @user
btrfs subvolume create "$ROOT_MNT/@home"                    # 创建 home 子卷 @home
btrfs subvolume create "$ROOT_MNT/@swap"                    # 创建 swap 专用子卷 @swap (含活动 swap 的子卷不可快照)

# 卸载顶层挂载, 准备按子卷分别挂载
umount "$ROOT_MNT"                                          # 卸载 /mnt

# -----------------------------------------------------------------------------
# 八、按子卷分别挂载 (标签命名 + 参数优化)
# -----------------------------------------------------------------------------
confirm_step "Mount all Btrfs subvolumes and boot partition"  # 挂载子卷与 boot 分区前请求确认
mount -o "$BTRFS_MOUNT_OPTS,subvol=@" "$BTRFS_PART" "$ROOT_MNT"   # 挂载 @ 到 /mnt (根)

# 预创建各挂载点目录 (用于挂载 Btrfs 子卷与 boot 分区)
mkdir -p "$ROOT_MNT"/boot                                   # 创建 /mnt/boot 目录 (挂载 boot/ESP 分区)
mkdir -p "$ROOT_MNT"/opt                                    # 创建 /mnt/opt 目录
mkdir -p "$ROOT_MNT"/var                                    # 创建 /mnt/var 目录
mkdir -p "$ROOT_MNT"/tmp                                    # 创建 /mnt/tmp 目录
mkdir -p "$ROOT_MNT"/user                                   # 创建 /mnt/user 目录
mkdir -p "$ROOT_MNT"/home                                   # 创建 /mnt/home 目录
mkdir -p "$ROOT_MNT"/swap                                   # 创建 /mnt/swap 目录 (挂载 @swap 子卷)

# 依次挂载各 Btrfs 子卷到对应目录 (均带优化参数 + 指定 subvol)
mount -o "$BTRFS_MOUNT_OPTS,subvol=@opt" "$BTRFS_PART" "$ROOT_MNT/opt"     # 挂载 @opt 子卷
mount -o "$BTRFS_MOUNT_OPTS,subvol=@var" "$BTRFS_PART" "$ROOT_MNT/var"     # 挂载 @var 子卷
mount -o "$BTRFS_MOUNT_OPTS,subvol=@tmp" "$BTRFS_PART" "$ROOT_MNT/tmp"     # 挂载 @tmp 子卷
mount -o "$BTRFS_MOUNT_OPTS,subvol=@user" "$BTRFS_PART" "$ROOT_MNT/user"   # 挂载 @user 子卷
mount -o "$BTRFS_MOUNT_OPTS,subvol=@home" "$BTRFS_PART" "$ROOT_MNT/home"   # 挂载 @home 子卷
mount -o "$BTRFS_SWAP_MOUNT_OPTS,subvol=@swap" "$BTRFS_PART" "$ROOT_MNT/swap"   # 挂载 @swap 子卷 (无压缩无 discard)

# 挂载 boot 分区 (FAT32 ESP) 到 /boot, 供 UEFI 固件读取引导文件
mount -o "$BOOT_MOUNT_OPTS" "$ESP_PART" "$ROOT_MNT/boot"    # 挂载 boot 分区到 /boot

# -----------------------------------------------------------------------------
# 九、创建 Btrfs swap 文件
# -----------------------------------------------------------------------------
confirm_step "Create and enable Btrfs swap file ($SWAP_SIZE)"  # 创建 swap 文件前请求确认
chattr +C "$ROOT_MNT/swap"                                  # 关闭 @swap 子卷挂载目录的 COW (新建文件继承 NOCOW)
truncate -s 0 "$ROOT_MNT/swap/swapfile"                     # 创建空 swap 文件 (必须在空文件时先设 NOCOW)
chattr +C "$ROOT_MNT/swap/swapfile"                         # 单独对 swap 文件关闭 COW
fallocate -l "$SWAP_SIZE" "$ROOT_MNT/swap/swapfile"         # 预分配指定大小的 swap 文件
chmod 600 "$ROOT_MNT/swap/swapfile"                         # 设置 swap 文件权限为仅 root 可读写
mkswap "$ROOT_MNT/swap/swapfile"                            # 将文件格式化为 swap
swapon "$ROOT_MNT/swap/swapfile"                            # 立即启用 swap 文件

# -----------------------------------------------------------------------------
# 十、安装基础系统 (zen 内核 + intel-ucode + efibootmgr)
# -----------------------------------------------------------------------------
confirm_step "Install base system via pacstrap (zen kernel, intel-ucode, tools)"   # 安装基础系统前请求确认
# 检测 pacstrap 是否支持 -K (新版 arch-install-scripts 才有; 用于在新系统初始化 keyring)
PACSTRAP_K=""                                               # 默认不使用 -K (兼容旧版 ISO)
PACSTRAP_HELP="$(pacstrap --help 2>&1 || true)"            # 先捕获帮助文本到变量, 避免 grep -q 提前退出触发 SIGPIPE
if grep -q -- '-K' <<< "$PACSTRAP_HELP"; then              # 若帮助文本里出现 -K 选项
    PACSTRAP_K="-K"                                         # 启用 -K, 新系统 keyring 从零初始化更干净
fi                                                          # 结束 if 判断
# shellcheck disable=SC2086                                 # PACSTRAP_K 需要按空格拆分, 此处是有意不加引号
pacstrap ${PACSTRAP_K} "$ROOT_MNT" "${PACSTRAP_PKGS[@]}"    # 安装基础包与内核 (包列表见变量区 PACSTRAP_PKGS)

# 生成 fstab (根据当前挂载关系, 含子卷、boot 分区与优化参数)
genfstab -U "$ROOT_MNT" >> "$ROOT_MNT/etc/fstab"            # 以 UUID 方式生成并追加 fstab

# -----------------------------------------------------------------------------
# 十一、chroot 进入新系统并配置
# -----------------------------------------------------------------------------
confirm_step "Configure system in chroot (locale, timezone, hostname, users)"   # chroot 配置前请求确认
# 设置时区
arch-chroot "$ROOT_MNT" ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime   # 建立时区软链接
arch-chroot "$ROOT_MNT" hwclock --systohc 2>/dev/null || true   # 同步硬件时钟 (失败则忽略, 不影响安装)

# 配置 locale 与键盘布局
echo "$LOCALE UTF-8" > "$ROOT_MNT/etc/locale.gen"           # 写入需要生成的 locale
arch-chroot "$ROOT_MNT" locale-gen                          # 生成 locale
echo "LANG=$LOCALE" > "$ROOT_MNT/etc/locale.conf"           # 写入默认语言环境
echo "KEYMAP=$KEYMAP" > "$ROOT_MNT/etc/vconsole.conf"       # 写入控制台键盘布局

# 配置主机名
echo "$HOSTNAME" > "$ROOT_MNT/etc/hostname"                 # 写入主机名
# 写入 /etc/hosts 本机映射: 否则 sudo 会报 "unable to resolve host" 警告
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$HOSTNAME" "$HOSTNAME" > "$ROOT_MNT/etc/hosts"

# 设置 root 密码
echo "root:$ROOT_PASSWORD" | arch-chroot "$ROOT_MNT" chpasswd   # 设置 root 密码

# 创建普通用户 (主组 users, 附加组 wheel, shell 使用 zsh)
arch-chroot "$ROOT_MNT" getent group users >/dev/null || arch-chroot "$ROOT_MNT" groupadd users   # 确保 users 组存在
arch-chroot "$ROOT_MNT" useradd -m -g users -G "$USER_GROUPS" -s /bin/zsh "$USERNAME"   # 创建用户并设置主组/附加组/shell
echo "$USERNAME:$USER_PASSWORD" | arch-chroot "$ROOT_MNT" chpasswd     # 设置普通用户密码

# 启用 wheel 组的 sudo 权限 (Arch 默认注释掉该规则, 用 drop-in 文件免 visudo 交互)
echo "%wheel ALL=(ALL:ALL) ALL" > "$ROOT_MNT/etc/sudoers.d/10-wheel"   # 写入 wheel 组 sudo 规则
chmod 440 "$ROOT_MNT/etc/sudoers.d/10-wheel"                           # 设置 sudoers 规则文件为 440 权限

# -----------------------------------------------------------------------------
# 十二、配置内核参数、重建 initramfs、安装 GRUB 引导
# -----------------------------------------------------------------------------
confirm_step "Install GRUB bootloader and rebuild initramfs"   # 安装引导程序前请求确认
# 显式写入 rootflags, 确保内核从 @ 子卷挂载根目录 (/boot 已不在 Btrfs 上, 此参数必不可少)
sed -i '/^GRUB_CMDLINE_LINUX=/d' "$ROOT_MNT/etc/default/grub"   # 删除已有的 GRUB_CMDLINE_LINUX 行
echo 'GRUB_CMDLINE_LINUX="rootflags=subvol=@"' >> "$ROOT_MNT/etc/default/grub"   # 追加 rootflags 参数

# 重建 initramfs, 使其包含正确的根子卷挂载信息
arch-chroot "$ROOT_MNT" mkinitcpio -P                        # 为所有已安装内核重建 initramfs

# 安装 GRUB 到 boot 分区 (FAT32 ESP, 直接挂载于 /boot)
# 测试模式加 --no-nvram: 不写固件启动项 (loop 镜像无法被固件引导, 且避免污染真实机器 NVRAM)
GRUB_NVRAM_OPT=""                                           # 默认允许写 NVRAM (真实安装)
if [[ "$TEST_MODE" == "yes" ]]; then                        # 判断是否为测试模式
    GRUB_NVRAM_OPT="--no-nvram"                             # 测试模式禁止写固件 NVRAM
fi                                                          # 结束 if 判断
# shellcheck disable=SC2086                                 # GRUB_NVRAM_OPT 需按空格拆分, 有意不加引号
arch-chroot "$ROOT_MNT" grub-install --target=x86_64-efi --efi-directory=/boot \
    --bootloader-id=Arch $GRUB_NVRAM_OPT                    # 安装 GRUB 到 FAT32 ESP
arch-chroot "$ROOT_MNT" grub-mkconfig -o /boot/grub/grub.cfg               # 生成 GRUB 配置(自动包含 intel-ucode)

# -----------------------------------------------------------------------------
# 十三、新系统配置国内源 + archlinuxcn 仓库 + paru (AUR 助手)
# -----------------------------------------------------------------------------
confirm_step "Configure China mirrors, archlinuxcn repo and paru"   # 配置仓库与 paru 前请求确认
# 1) 新系统内写入国内镜像源 (LiveCD 的 mirrorlist 不会带入新系统, 需单独写入)
cp "$ROOT_MNT/etc/pacman.d/mirrorlist" "$ROOT_MNT/etc/pacman.d/mirrorlist.bak"   # 备份新系统原始源列表
printf '%s\n' "$CN_MIRRORS" > "$ROOT_MNT/etc/pacman.d/mirrorlist"   # 写入国内镜像源到新系统

# 2) 在 pacman.conf 末尾追加 archlinuxcn 仓库 (中科大镜像, 国内速度快)
# 下面 heredoc 内容将写入 pacman.conf, 注释独占一行以免破坏配置解析
cat >> "$ROOT_MNT/etc/pacman.conf" <<'EOF'
# archlinuxcn repository (added by installer)
[archlinuxcn]
# USTC archlinuxcn mirror
Server = https://mirrors.ustc.edu.cn/archlinuxcn/$arch
EOF
# 结束 heredoc 写入 (EOF 必须独占一行, 后接注释会导致 bash 无法识别结束标记)

# 3) 确保 chroot 内 GPG 密钥环已初始化 (base 通常已初始化, 此处为保险判断)
if [[ ! -d "$ROOT_MNT/etc/pacman.d/gnupg" ]]; then                 # 若 gnupg 目录不存在说明未初始化
    arch-chroot "$ROOT_MNT" pacman-key --init                       # 初始化 GPG 密钥环
fi                                                                  # 结束 if 判断
arch-chroot "$ROOT_MNT" pacman-key --populate archlinux             # 导入并本地信任 archlinux 官方密钥 (可重复执行, 幂等)

# 4) 本地信任 farseerfc 的 key (必须在装 keyring 之前, 否则报 marginal trust 签名错误)
arch-chroot "$ROOT_MNT" pacman-key --lsign-key "farseerfc@archlinux.org"   # 本地签名信任 farseerfc 密钥

# 5) 只刷新软件包数据库, 不做整体升级 (避免升级 archlinux-keyring 破坏刚做好的信任状态)
arch-chroot "$ROOT_MNT" pacman -Sy --noconfirm                       # 刷新数据库, 让 pacman 识别新加的 archlinuxcn 仓库

# 6) 单独安装 archlinuxcn-keyring: 其安装脚本会自动填充 archlinuxcn 密钥
arch-chroot "$ROOT_MNT" pacman -S --noconfirm archlinuxcn-keyring    # 仅安装 archlinuxcn 密钥环, 不与其它包混装

# 7) 再次显式填充 archlinuxcn 密钥 (保险: 确保所有维护者密钥已信任, paru 签名可验证)
arch-chroot "$ROOT_MNT" pacman-key --populate archlinuxcn            # 导入 archlinuxcn 维护者密钥到密钥环

# 8) 密钥环就绪后再单独安装 paru: 此时无需任何 key 导入确认, --noconfirm 不会出错
arch-chroot "$ROOT_MNT" pacman -S --noconfirm paru                   # 安装 AUR 助手 paru (来自 archlinuxcn 仓库)

# 9) 配置 paru: 不指定 AurUrl, 让 paru 使用官方 AUR 源 (aur.archlinux.org)
#    原因: 清华 AUR 镜像 aur.tuna.tsinghua.edu.cn 已停止服务, 使用会报 403 错误
#    如需自行加速, 装好系统后在 ~/.config/paru/paru.conf 的 [options] 段手动加:
#       AurUrl = https://aur.bfsu.edu.cn     (北外镜像, 请先确认可用)
install -d -m 755 "$ROOT_MNT/home/$USERNAME/.config/paru"   # 创建 paru 配置目录
# 下面 heredoc 内容将写入 paru.conf, 注释独占一行以免破坏配置解析
# 注意: paru 仅有 [options] 与 [bin] 段 (无 [misc]); 布尔项 BottomUp 无值
cat > "$ROOT_MNT/home/$USERNAME/.config/paru/paru.conf" <<'EOF'
# paru options
[options]
# Show dependencies at the bottom (boolean flag, no = true)
BottomUp
EOF
# 结束 paru 配置写入 (EOF 必须独占一行)
arch-chroot "$ROOT_MNT" chown -R "$USERNAME:users" "/home/$USERNAME/.config"   # 修正 paru 配置目录属主为普通用户

# 启用网络服务 (开机自启)
arch-chroot "$ROOT_MNT" systemctl enable NetworkManager      # 启用 NetworkManager

# -----------------------------------------------------------------------------
# 十四、收尾
# -----------------------------------------------------------------------------
confirm_step "Finalize: enable NetworkManager, unmount and finish"   # 收尾前请求确认
swapoff "$ROOT_MNT/swap/swapfile" 2>/dev/null || true        # 先关闭 swap (在卸载之前执行, 失败则忽略)
umount -R "$ROOT_MNT"                                       # 递归卸载所有挂载

echo "======================================================"  # 输出完成提示分隔线
if [[ "$TEST_MODE" == "yes" ]]; then                        # 判断是否为测试模式
    echo ">>> TEST INSTALLATION COMPLETE (no real disk was touched)."   # 提示测试安装完成
    echo ">>> Clean up with: losetup -d $TEST_LOOP && rm -f $TEST_IMAGE"   # 给出清理 loop 与镜像的命令
    echo ">>> Test credentials: user=$TEST_USER  password=$TEST_PASSWORD (test only)"   # 打印测试凭据
else                                                        # 正常安装模式
    echo ">>> Installation complete!"                       # 提示安装完成
    echo ">>> Now run 'reboot' and remove the LiveCD media." # 提示重启操作
    echo ">>> Login user: $USERNAME  (password: the one you just set)"   # 提示登录用户名 (不打印密码明文)
fi                                                          # 结束 if 判断
echo "======================================================"  # 输出完成提示分隔线
