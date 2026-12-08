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
    keymaster_in = open_fifo(os.path.join(args.work_dir, "keymaster.in"))
    keymaster_out = open_fifo(os.path.join(args.work_dir, "keymaster.out"))
    subsystem_fds = []
    for _ in range(5):
        child, parent = keep_open_pair()
        keepalive.append(parent)
        subsystem_fds.append(child)

    keymaster, gatekeeper, oemlock, control, confui = subsystem_fds
    pass_fds = [
        keymaster_in.fileno(),
        keymaster_out.fileno(),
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
    # QEMU -chardev pipe 只有一条双向路径（keymaster.in FIFO）：
    #   guest KeyMint 请求: ttyAMA1 -> QEMU -> 写入 keymaster.in -> secure_env 读 (fd_in)
    #   secure_env 响应:   写入 keymaster.in (fd_out) -> QEMU 读 -> guest ttyAMA1
    # 因此 keymint 的 in/out 必须指向同一条 FIFO；keymaster.out 无对端，不使用。
    # gatekeeper/oemlock 用独立 socketpair（无 guest 对端，保持打开即可）。
    command = [
        args.secure_env,
        f"--keymaster_fd_in={keymaster.fileno()}",
        f"--keymaster_fd_out={keymaster.fileno()}",
        f"--keymint_fd_in={keymaster_in.fileno()}",
        f"--keymint_fd_out={keymaster_in.fileno()}",
        f"--gatekeeper_fd_in={gatekeeper.fileno()}",
        f"--gatekeeper_fd_out={gatekeeper.fileno()}",
        f"--oemlock_fd_in={oemlock.fileno()}",
        f"--oemlock_fd_out={oemlock.fileno()}",
        f"--confui_server_fd={confui.fileno()}",
        "--tpm_impl=in_memory",
        "--keymint_impl=software",
        "--gatekeeper_impl=software",
        "--oemlock_impl=software",
    ]
    return subprocess.run(command, env=env, pass_fds=pass_fds, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
