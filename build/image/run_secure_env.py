#!/usr/bin/env python3

import argparse
import os
import socket
import subprocess
import sys


def open_fifo(path):
    return open(path, "r+b", buffering=0)


def keep_open_pair():
    child, parent = socket.socketpair()
    return child, parent


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--secure-env", required=True)
    parser.add_argument("--work-dir", required=True)
    args = parser.parse_args()

    keepalive = []
    keymint_in = open_fifo(os.path.join(args.work_dir, "keymint.in"))
    subsystem_fds = []
    for _ in range(6):
        child, parent = keep_open_pair()
        keepalive.append(parent)
        subsystem_fds.append(child)

    keymaster, gatekeeper, oemlock, control, confui, kernel_events = subsystem_fds
    pass_fds = [
        keymint_in.fileno(),
        *(sock.fileno() for sock in subsystem_fds),
    ]
    env = os.environ.copy()
    library_dir = os.path.join(os.path.dirname(args.secure_env), "..", "lib64")
    library_dir = os.path.abspath(library_dir)
    if env.get("LD_LIBRARY_PATH"):
        library_dir += ":" + env["LD_LIBRARY_PATH"]
    env["LD_LIBRARY_PATH"] = library_dir

    # 该 build 的 secure_env 为旧版本，仅支持以下 flag（run 48040979811 实证：
    # 传 --snapshot_control_fd 报 "unknown command line flag"）。
    # run 48047732685 实证：PL011 串口（ttyAMA1）方案死路——SELinux 只放行
    # keymint_device 标签的 /dev/hvc11，符号链接指向 serial_device 被拒且无法
    # chmod；keymint-rust HAL 打开失败即 panic（oneshot 不重启）→ keystore2
    # 连不上 KeyMint 崩溃 → 系统卡死在开机。定案改用官方 virtio-console：
    # QEMU -device virtconsole 把 keymint.in FIFO 接成 guest /dev/hvc11，镜像
    # ueventd.rc 预置 0666 + file_contexts 预置 keymint_device 标签 +
    # hal_keymint_rust.te 放行，sepolicy 现成。
    # QEMU `pipe` chardev 单路径即双向通道（启动时 O_RDWR 打开 FIFO），因此
    # keymint 的 in/out 必须指向同一条 FIFO（keymint.in）；guest→host 写、
    # host→guest 读，同一 fd 读写。
    # keymaster（C++ KeyMint TA，hvc3）本轮不接 guest（镜像无 keymaster HAL
    # 启动记录），用独立 socketpair 保持打开即可；gatekeeper/oemlock 同理。
    # kernel_events_fd：run 48051164872 实证 secure_env 因未传该 flag 在
    # DupFdFlag() 处 CHECK(fd != -1) 崩溃（keymint 线程已启动后立刻死掉），
    # 导致 guest keymint-rust HAL 无人应答而 panic、keystore2 卡死。传一个
    # 无人写入的 socketpair 即可：StartKernelEventMonitor 会一直阻塞在
    # ReadEvent 上，不会触发 snapshot 重启逻辑。
    command = [
        args.secure_env,
        f"--keymaster_fd_in={keymaster.fileno()}",
        f"--keymaster_fd_out={keymaster.fileno()}",
        f"--keymint_fd_in={keymint_in.fileno()}",
        f"--keymint_fd_out={keymint_in.fileno()}",
        f"--gatekeeper_fd_in={gatekeeper.fileno()}",
        f"--gatekeeper_fd_out={gatekeeper.fileno()}",
        f"--oemlock_fd_in={oemlock.fileno()}",
        f"--oemlock_fd_out={oemlock.fileno()}",
        f"--confui_server_fd={confui.fileno()}",
        f"--kernel_events_fd={kernel_events.fileno()}",
        "--tpm_impl=in_memory",
        "--keymint_impl=software",
        "--gatekeeper_impl=software",
        "--oemlock_impl=software",
    ]
    return subprocess.run(command, env=env, pass_fds=pass_fds, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
