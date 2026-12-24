# -*- coding: utf-8 -*-
"""
deploy.py — Windows 端一键部署「有线 + 无线 PPPoE 双 WAN」

用法：
    pip install paramiko
    1. 编辑同目录 .env，填入路由器密码和宽带账号密码
    2. python deploy.py

流程：读取 .env -> SSH 上传配置脚本 -> 路由器执行 -> 重载无线
      -> 等待 STA 关联与 PPPoE 自动拨号 -> 验证双路状态与出口 IP
幂等：可重复执行。执行期间 WiFi 会重载（短暂断连），属正常。
"""
import os
import sys
import time

try:
    import paramiko
except ImportError:
    sys.exit("缺少依赖，请先执行: pip install paramiko")

BASE = os.path.dirname(os.path.abspath(__file__))
ENV_PATH = os.path.join(BASE, ".env")

REQUIRED_KEYS = [
    "ROUTER_HOST", "ROUTER_USER", "ROUTER_PASSWORD",
    "PPPOE_USERNAME", "PPPOE_PASSWORD",
    "UPSTREAM_SSID", "UPSTREAM_ENCRYPTION",
    "RADIO_5G", "STA_IFACE",
    "WAN_METRIC", "WWAN_METRIC", "WAN_WEIGHT", "WWAN_WEIGHT",
    "PPPOE_KEEPALIVE",
]

OPTIONAL_KEYS = [
    "UPSTREAM_KEY", "ROUTER_PORT", "WAN_DEVICE",
    "IPV6_FAILOVER", "LAN_RA_DEFAULT", "DISABLE_TURBOACC_DNS",
]


def load_env(path):
    env = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def check_env(env):
    missing = [k for k in REQUIRED_KEYS if not env.get(k)]
    if missing:
        sys.exit(".env 缺少必填项: " + ", ".join(missing))
    for k, v in env.items():
        if "__填" in v:
            sys.exit(f".env 中 {k} 还是占位符，请先填入真实值")


def to_shell_env(env):
    # 值统一双引号包裹，保证含空格的值（如 PPPOE_KEEPALIVE="10 6"）可安全 source
    lines = []
    for k in REQUIRED_KEYS + OPTIONAL_KEYS:
        if k in env:
            v = env[k].replace('"', '\\"')
            lines.append(f'{k}="{v}"')
    return "\n".join(lines) + "\n"


def connect(env):
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect(
        env["ROUTER_HOST"],
        port=int(env.get("ROUTER_PORT", 22)),
        username=env["ROUTER_USER"],
        password=env["ROUTER_PASSWORD"],
        timeout=15,
    )
    return c


def run(c, cmd, timeout=60):
    print(f"\n>>> {cmd}")
    stdin, stdout, stderr = c.exec_command(cmd, timeout=timeout)
    out = stdout.read().decode("utf-8", "replace")
    err = stderr.read().decode("utf-8", "replace")
    if out.strip():
        print(out)
    if err.strip():
        print("STDERR:", err[:500])
    return out


def main():
    env = load_env(ENV_PATH)
    check_env(env)

    c = connect(env)
    sftp = c.open_sftp()
    with sftp.file("/tmp/dial.env", "w") as f:
        f.write(to_shell_env(env))
    for name in ("setup_dual.sh", "setup_ipv6_failover.sh", "99-ipv6-failover", "99-wifi-follow-sta"):
        with open(os.path.join(BASE, "router", name), encoding="utf-8") as f:
            content = f.read().replace("\r\n", "\n")  # 强制 LF，避免 Windows 换行符问题
        with sftp.file("/tmp/" + name, "w") as f:
            f.write(content)
    sftp.close()

    run(c, "cd /tmp && sh setup_dual.sh", timeout=90)
    run(c, "cd /tmp && sh setup_ipv6_failover.sh", timeout=120)

    print("\n>>> wifi reload（WiFi 将短暂断开，等待 45 秒让 STA 关联并自动拨号）")
    run(c, "wifi reload", timeout=15)
    c.close()
    time.sleep(45)

    print("\n==================== 验证 ====================")
    c = connect(env)
    run(c, f"iwinfo {env['STA_IFACE']} info | head -8")
    run(c, "ubus call network.interface.wwan status | grep -E '\"up\"|\"l3_device\"|\"address\"'")
    run(c, "ip -o addr show | grep pppoe")
    run(c, "mwan3 status | head -12")
    run(c, "curl --interface pppoe-wan -s -m 15 https://myip.ipip.net; echo")
    run(c, "curl --interface pppoe-wwan -s -m 15 https://myip.ipip.net; echo")
    run(c, "ip -6 addr show pppoe-wwan | grep 'inet6 2'")
    # 重复 DHCPv6 客户端 wan6 应已被 setup_ipv6_failover.sh 第 1 步移除
    run(c, "uci -q get network.wan6 || echo 'wan6 removed (OK)'")
    run(c, "ip -6 addr show br-lan | grep inet6")
    run(c, "ubus call network.interface.wwan_6 status | grep -A6 ipv6-prefix")
    run(c, "nslookup -type=AAAA www.taobao.com 127.0.0.1 2>&1 | grep -c 240e")
    run(c, "rm -f /tmp/setup_dual.sh /tmp/setup_ipv6_failover.sh /tmp/99-ipv6-failover /tmp/99-wifi-follow-sta /tmp/dial.env")
    c.close()

    print("\n部署完成。若两路均 online 且出口 IP 不同，说明双拨 + 负载均衡已生效。")
    print("IPv6 检查：wan6 已移除、br-lan 仅一个 preferred /60、pppoe-wwan 有 240e 地址、AAAA 解析数 > 0。")


if __name__ == "__main__":
    main()
