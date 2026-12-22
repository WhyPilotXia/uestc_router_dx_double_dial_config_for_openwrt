# -*- coding: utf-8 -*-
"""
ssh_proxy_command.py — 作为 ssh 的 ProxyCommand，经本机 HTTP 代理 CONNECT 转发 TCP。

用途：本机无法直连 GitHub SSH（22 端口）时，走系统代理（如 Clash）推送。

安装（Windows 注意两点）：
1. 本脚本必须放在纯 ASCII 路径下（ssh 经 cmd 调起，中文路径会乱码）
2. ProxyCommand 里 python 必须写全路径（ssh 子进程 PATH 找不到 python 命令）

~/.ssh/config 示例（按实际路径调整）：
    Host github.com
        HostName github.com
        User git
        IdentityFile ~/.ssh/github_ed25519
        IdentitiesOnly yes
        ProxyCommand A:/Users/27432/AppData/Local/Programs/Python/Python310/python.exe "A:/Users/27432/.ssh/ssh_proxy_command.py" %h %p

代理地址默认 127.0.0.1:7897，可用环境变量 SSH_PROXY 覆盖（如 127.0.0.1:7890）。
"""
import msvcrt
import os
import socket
import sys
import threading

PROXY = os.environ.get("SSH_PROXY", "127.0.0.1:7897")


def stdin_to_sock(sock):
    try:
        while True:
            data = os.read(0, 65536)
            if not data:
                break
            sock.sendall(data)
    except OSError:
        pass
    finally:
        try:
            sock.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def main():
    host, port = sys.argv[1], int(sys.argv[2])
    phost, pport = PROXY.rsplit(":", 1)

    # Windows 下直接操作 fd 0/1 原始管道，避免 sys.std*.buffer 兼容问题
    msvcrt.setmode(0, os.O_BINARY)
    msvcrt.setmode(1, os.O_BINARY)

    sock = socket.create_connection((phost, int(pport)), timeout=20)
    sock.sendall(f"CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n".encode())
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = sock.recv(4096)
        if not chunk:
            sys.exit("proxy closed connection")
        resp += chunk
    if b" 200" not in resp.split(b"\r\n", 1)[0]:
        sys.exit("proxy CONNECT failed: " + resp.decode("latin1", "replace"))

    sock.settimeout(None)
    t = threading.Thread(target=stdin_to_sock, args=(sock,), daemon=True)
    t.start()
    try:
        while True:
            data = sock.recv(65536)
            if not data:
                break
            os.write(1, data)
    except OSError:
        pass


if __name__ == "__main__":
    main()
