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

    command = [
        args.secure_env,
        f"--keymaster_fd_in={keymaster.fileno()}",
        f"--keymaster_fd_out={keymaster.fileno()}",
        f"--keymint_fd_in={keymaster_out.fileno()}",
        f"--keymint_fd_out={keymaster_in.fileno()}",
        f"--gatekeeper_fd_in={gatekeeper.fileno()}",
        f"--gatekeeper_fd_out={gatekeeper.fileno()}",
        f"--oemlock_fd_in={oemlock.fileno()}",
        f"--oemlock_fd_out={oemlock.fileno()}",
        f"--snapshot_control_fd={control.fileno()}",
        f"--kernel_events_fd={control.fileno()}",
        f"--confui_server_fd={confui.fileno()}",
        "--tpm_impl=in_memory",
        "--keymint_impl=tpm",
        "--gatekeeper_impl=tpm",
        "--oemlock_impl=tpm",
    ]
    return subprocess.run(command, env=env, pass_fds=pass_fds, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
