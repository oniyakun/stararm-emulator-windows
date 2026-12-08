#!/usr/bin/env bash
# StarARM 镜像启动冒烟测试（CI 用 TCG，无需 KVM）：
#   按 core/qemu_manager.py build_args 契约启动 → 轮询 adb sys.boot_completed=1 → 判定成功
# 内核 ikconfig 实证无 virtio 驱动（# CONFIG_VIRTIO_BLK/_NET/_MMIO is not set）：
#   根盘/数据盘 = NVMe（CONFIG_BLK_DEV_NVME=y），根盘为只读基盘的 CoW qcow2
#   （ext4 挂载需写超级块，readonly 盘会被 QEMU 拒写 EPERM），
#   网卡 = qemu-xhci + usb-net（实测 QEMU usb-net 只讲 RNDIS，guest 无 rndis_host，
#   cdc_ether 绑不上 → 无 IP → slirp hostfwd 到不了 guest，adb TCP 实际不可达；
#   完成判定改为扫串口 STARARM_BOOT_COMPLETED=1（init.stararm.rc 于 sys.boot_completed=1 时写入），
#   adb 保留为加速通道但不作为必要条件），无 virtio-gpu/rng 设备（后端无驱动，忽略）。
# 产物: $WORK/serial.log（内核/init 日志）、$WORK/qemu.log、$WORK/boot-test-*.txt
set -euo pipefail

DIST="${DIST:-dist}"
WORK="${WORK:-.work}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-3600}"   # TCG 首启含 dexopt，实测 2400s 不够（run 38392785443 跑满未完成）
MEM_MB="${MEM_MB:-3072}"
SMP="${SMP:-4}"
ADB_PORT="${ADB_PORT:-5555}"
QEMU="${QEMU:-qemu-system-aarch64}"
ADB="${ADB:-adb}"
HOST_PKG="${HOST_PKG:-}"

# qemu-img -b 的相对 backing 路径按新 qcow2 所在目录解析 → DIST 须为绝对路径
case "$DIST" in /*) : ;; *) DIST="$PWD/$DIST" ;; esac
case "$WORK" in /*) : ;; *) WORK="$PWD/$WORK" ;; esac

log() { echo "[boot-test] $*"; }
fail() {
  echo "[boot-test] FAIL: $*" >&2
  echo "--- serial.log 尾部 ---"
  tail -n 150 "$SERIAL" 2>/dev/null || true
  echo "--- reboot 原因 ---"
  grep -E 'Reboot start, reason|reboot: Restarting system' "$SERIAL" 2>/dev/null | tail -n 10 || true
  echo "--- 关键行扫描 ---"
  grep -E -m 30 'Kernel panic|BUG:|Unable to handle|Reboot start, reason|NULL VINTF|VINTF parse error|Abort message|Service .zygote. \(pid|STARARM_BOOT_COMPLETED|sys.boot_completed' "$SERIAL" 2>/dev/null | tail -n 60 || true
  echo "--- qemu.log 尾部 ---"
  tail -n 40 "$WORK/qemu.log" 2>/dev/null || true
  echo "--- secure_env.log 尾部 ---"
  tail -n 60 "$WORK/secure_env.log" 2>/dev/null || true
  exit 1
}

[ -f "$DIST/Image" ] && [ -f "$DIST/system.img" ] && [ -f "$DIST/image.json" ] \
  || { echo "[boot-test] 缺少 $DIST/{Image,system.img,image.json}" >&2; exit 2; }
[ -n "$HOST_PKG" ] && [ -f "$HOST_PKG" ] \
  || { echo "[boot-test] 缺少 cvd-host_package.tar.gz" >&2; exit 2; }
command -v "$QEMU" >/dev/null || { echo "[boot-test] 未安装 $QEMU" >&2; exit 2; }
command -v "$ADB" >/dev/null || { echo "[boot-test] 未安装 adb" >&2; exit 2; }

CMDLINE=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['cmdline'])" "$DIST/image.json")
log "cmdline: $CMDLINE"

mkdir -p "$WORK"
# root：只读基盘 + 实例 CoW qcow2（ext4 挂载需写超级块；实证 readonly 盘会被
# QEMU 拒写 EPERM → 挂根失败）。data：独立 qcow2 → fstab /dev/nvme1n1 formattable
qemu-img create -f qcow2 -b "$DIST/system.img" -F raw "$WORK/root.qcow2" >/dev/null
qemu-img create -f qcow2 "$WORK/data.qcow2" 8G >/dev/null
SERIAL="$WORK/serial.log"
: > "$SERIAL"

HOST_DIR="$WORK/cvd-host"
rm -rf "$HOST_DIR"
mkdir -p "$HOST_DIR"
tar -xzf "$HOST_PKG" -C "$HOST_DIR"
[ -x "$HOST_DIR/bin/secure_env" ] \
  || { echo "[boot-test] 主机包缺少 bin/secure_env" >&2; exit 2; }
# 诊断：打印 secure_env 的 ELF 架构（避免再踩 aarch64 二进制跑在 x86_64 上的坑）
log "secure_env 格式: $(file "$HOST_DIR/bin/secure_env" 2>/dev/null || echo 'file 命令不可用')"
log "secure_env 大小: $(stat -c %s "$HOST_DIR/bin/secure_env" 2>/dev/null || echo unknown)"

# secure_env 启动时经 DefaultSubprocessLogging -> CuttlefishConfig::Get() 强制读取
# cuttlefish 配置文件（CUTTLEFISH_CONFIG_FILE，缺省 $HOME/.cuttlefish_config.json），
# 不存在即 CHECK 失败退出；且日志目标文件以 O_CREAT 打开但不会自动创建父目录。
# 这里生成最小合法配置（run_as_daemon=false 走 stderr+文件双写）。
CVD_ROOT="$WORK/cf-root"
mkdir -p "$CVD_ROOT/instances/cvd-1/logs" "$CVD_ROOT/instances_uds"
CFG="$WORK/cuttlefish_config.json"
cat > "$CFG" <<EOF
{
  "root_dir": "$CVD_ROOT",
  "instances_uds_dir": "$CVD_ROOT/instances_uds",
  "instances": {
    "1": {
      "run_as_daemon": false
    }
  }
}
EOF
export CUTTLEFISH_CONFIG_FILE="$CFG"
log "cuttlefish 配置: $CFG"

rm -f "$WORK/keymaster.in" "$WORK/gatekeeper.in" "$WORK/oemlock.in" "$WORK/keymint.in" \
      "$WORK/keymaster.out" "$WORK/unused.in" "$WORK/unused.out"
mkfifo "$WORK/keymaster.in" "$WORK/gatekeeper.in" "$WORK/oemlock.in" "$WORK/keymint.in"
# KeyMint 走官方 Cuttlefish 的 virtio-console 接线（run 48047732685 实证 PL011
# 串口方案死路：SELinux 只放行 keymint_device 标签的 /dev/hvc11，符号链接指向
# serial_device 被拒且无法 chmod；guest keymint-rust HAL 打开失败即 panic，
# oneshot 不重启 → keystore2 连不上 KeyMint 崩溃 → 系统卡死在开机）。
# virtio-console 由 guest 内核 virtio_console.ko 自动创建 /dev/hvcN 节点，
# 镜像 ueventd.rc 预置 /dev/hvc11 0666 + file_contexts 预置 keymint_device
# 标签 + hal_keymint_rust.te 放行 → sepolicy 现成，无需镜像侧改动。
# hvcN 编号 = virtconsole 设备创建顺序（guest 按 PCI 顺序枚举）：
#   hvc0=kernel log（file，只读）, hvc1=serial console, hvc2=logcat（file）,
#   hvc3=keymaster, hvc4=gatekeeper, hvc5=bt(sink), hvc6/hvc7=gnss/location(sinks),
#   hvc8=confui(sink), hvc9=uwb(sink), hvc10=oemlock, hvc11=keymint,
#   hvc12=nfc(sink), hvc13=sensors(sink), hvc14+=sinks
# 官方契约（qemu_manager.cpp）：单条 `pipe` chardev 路径即双向通道；
# -chardev pipe 在 QEMU 启动时以 O_RDWR 打开 FIFO，不阻塞，无需预开写端。
python3 build/image/run_secure_env.py \
  --secure-env "$HOST_DIR/bin/secure_env" \
  --work-dir "$WORK" \
  > "$WORK/secure_env.log" 2>&1 &
SECURE_ENV_PID=$!

"$QEMU" \
  -M virt -cpu cortex-a76 -smp "$SMP" -m "${MEM_MB}M" \
  -accel tcg,thread=multi -name stararm-ci \
  -kernel "$DIST/Image" \
  -append "$CMDLINE androidboot.serialno=stararmci01" \
  -drive "if=none,file=$WORK/root.qcow2,format=qcow2,id=hd0" \
  -device nvme,drive=hd0,serial=stararm0 \
  -drive "if=none,file=$WORK/data.qcow2,format=qcow2,id=hd1" \
  -device nvme,drive=hd1,serial=stararm1 \
  -display none \
  -device qemu-xhci,id=xhci \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${ADB_PORT}-:5555" \
  -device usb-net,netdev=net0 \
  -chardev "file,id=serial0,path=$SERIAL" \
  -device "virtio-serial-pci-non-transitional,max_ports=31,id=virtio-serial" \
  -chardev "file,id=hvc0,path=$SERIAL,append=on" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc0" \
  -chardev "null,id=hvc1" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc1" \
  -chardev "file,id=hvc2,path=$SERIAL,append=on" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc2" \
  -chardev "pipe,id=hvc3,path=$WORK/keymaster.in" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc3" \
  -chardev "pipe,id=hvc4,path=$WORK/gatekeeper.in" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc4" \
  -chardev "null,id=hvc5" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc5" \
  -chardev "null,id=hvc6" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc6" \
  -chardev "null,id=hvc7" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc7" \
  -chardev "null,id=hvc8" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc8" \
  -chardev "null,id=hvc9" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc9" \
  -chardev "pipe,id=hvc10,path=$WORK/oemlock.in" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc10" \
  -chardev "pipe,id=hvc11,path=$WORK/keymint.in" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc11" \
  -chardev "null,id=hvc12" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc12" \
  -chardev "null,id=hvc13" \
  -device "virtconsole,bus=virtio-serial.0,chardev=hvc13" \
  -serial chardev:serial0 \
  -monitor none \
  > "$WORK/qemu.log" 2>&1 &
QPID=$!
trap 'kill $QPID $SECURE_ENV_PID 2>/dev/null || true; wait $QPID $SECURE_ENV_PID 2>/dev/null || true' EXIT
log "qemu pid=$QPID，超时 ${BOOT_TIMEOUT}s"

"$ADB" start-server >/dev/null 2>&1 || true
deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  kill -0 "$QPID" 2>/dev/null || fail "qemu 提前退出（检查 kernel/驱动/启动参数）"
  kill -0 "$SECURE_ENV_PID" 2>/dev/null || fail "secure_env 提前退出（检查 secure_env.log）"
  # 主判定：串口标记（init.stararm.rc 于 sys.boot_completed=1 写入；usb-net RNDIS 不可用，adb 通常不可达）
  if grep -q 'STARARM_BOOT_COMPLETED=1' "$SERIAL" 2>/dev/null; then
    log "启动成功: serial 出现 STARARM_BOOT_COMPLETED=1"
    "$ADB" connect "127.0.0.1:${ADB_PORT}" >/dev/null 2>&1 || true
    "$ADB" -s "127.0.0.1:${ADB_PORT}" shell getprop ro.build.fingerprint 2>/dev/null \
      | tr -d '\r' | tee "$WORK/boot-fingerprint.txt" || true
    kill "$QPID" "$SECURE_ENV_PID" 2>/dev/null || true
    wait "$QPID" "$SECURE_ENV_PID" 2>/dev/null || true
    trap - EXIT
    log "serial 日志: $SERIAL"
    exit 0
  fi
  "$ADB" connect "127.0.0.1:${ADB_PORT}" >/dev/null 2>&1 || true
  state=$("$ADB" -s "127.0.0.1:${ADB_PORT}" shell getprop sys.boot_completed 2>/dev/null \
    | tr -d '\r' || true)
  if [ "$state" = "1" ]; then
    log "启动成功: sys.boot_completed=1"
    "$ADB" -s "127.0.0.1:${ADB_PORT}" shell getprop ro.build.fingerprint 2>/dev/null \
      | tr -d '\r' | tee "$WORK/boot-fingerprint.txt" || true
    "$ADB" disconnect "127.0.0.1:${ADB_PORT}" >/dev/null 2>&1 || true
    kill "$QPID" "$SECURE_ENV_PID" 2>/dev/null || true
    wait "$QPID" "$SECURE_ENV_PID" 2>/dev/null || true
    trap - EXIT
    log "serial 日志: $SERIAL"
    exit 0
  fi
  if grep -q -E 'Kernel panic|VFS: Unable to mount root' "$SERIAL" 2>/dev/null; then
    fail "串口日志出现 panic/mount 失败"
  fi
  # 重启循环快速失败（如 bootstrap-apexd-failed 反复 reboot，别等满 BOOT_TIMEOUT）
  if [ "$(grep -c 'reboot: Restarting system' "$SERIAL" 2>/dev/null || true)" -ge 2 ]; then
    fail "guest 进入重启循环（serial 中 reboot 原因见上文）"
  fi
  sleep 15
done
fail "等待启动超时（${BOOT_TIMEOUT}s），adb state='$state'"
