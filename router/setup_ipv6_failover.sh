#!/bin/sh
# ============================================================
# setup_ipv6_failover.sh — 在 OpenWrt 路由器上执行
# 功能：让无线第二路具备 IPv6，并在有线掉线时自动接管 IPv6 下发
# 用法：与 dial.env、99-ipv6-failover 同目录，执行 sh setup_ipv6_failover.sh
# 幂等：可重复执行
# ============================================================

set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="$DIR/dial.env"
if [ -f "$ENV_FILE" ]; then
    . "$ENV_FILE"
fi

IPV6_FAILOVER=${IPV6_FAILOVER:-1}
LAN_RA_DEFAULT=${LAN_RA_DEFAULT:-2}
DISABLE_TURBOACC_DNS=${DISABLE_TURBOACC_DNS:-1}

echo "========== [1/6] wwan 开启 IPv6CP =========="
uci set network.wwan.ipv6='1'
uci commit network

echo "========== [2/6] wwan_6：默认只取地址，不申请前缀 =========="
uci set network.wwan_6='interface'
uci set network.wwan_6.proto='dhcpv6'
uci set network.wwan_6.device='@wwan'
uci set network.wwan_6.reqaddress='try'
# 按当前有线状态决定初始值：有线在线 -> no，离线 -> auto
if ubus call network.interface.wan status 2>/dev/null | grep -q '"up": true'; then
    uci set network.wwan_6.reqprefix='no'
    echo "  有线在线：初始 reqprefix=no"
else
    uci set network.wwan_6.reqprefix='auto'
    echo "  有线离线：初始 reqprefix=auto"
fi
uci commit network

echo "========== [3/6] 安装热插拔脚本 =========="
if [ "$IPV6_FAILOVER" = "1" ]; then
    cp "$DIR/99-ipv6-failover" /etc/hotplug.d/iface/99-ipv6-failover
    chmod 755 /etc/hotplug.d/iface/99-ipv6-failover
    echo "  已安装 /etc/hotplug.d/iface/99-ipv6-failover"
else
    rm -f /etc/hotplug.d/iface/99-ipv6-failover
    echo "  已跳过（IPV6_FAILOVER=0）"
fi

echo "========== [4/6] odhcpd：强制下发 IPv6 默认路由 =========="
# 无 PD 前缀时 odhcpd 会把 RA 存活时间设为 0，下游拿不到默认网关
uci set dhcp.lan.ra='server'
uci set dhcp.lan.dhcpv6='server'
uci set dhcp.lan.ra_default="$LAN_RA_DEFAULT"
uci commit dhcp
/etc/init.d/odhcpd restart
echo "  ra_default=$LAN_RA_DEFAULT"

echo "========== [5/6] mwan3：规则限定 IPv4，不介入 IPv6 =========="
# mwan3 的 IPv6 策略若无可用成员，会把 IPv6 流量标记为 unreachable 直接丢弃
uci set mwan3.https.family='ipv4'
uci set mwan3.default_rule.family='ipv4'
uci commit mwan3
/etc/init.d/mwan3 restart

echo "========== [6/6] TurboACC DNS 缓存（会过滤 AAAA） =========="
if [ "$DISABLE_TURBOACC_DNS" = "1" ] && [ -f /etc/config/turboacc ]; then
    uci set turboacc.config.dns_caching='0'
    uci commit turboacc
    /etc/init.d/turboacc restart >/dev/null 2>&1 || true
    echo "  已关闭 DNS 缓存，AAAA 记录恢复正常"
else
    echo "  保持现状（DISABLE_TURBOACC_DNS=0）"
fi

echo ""
echo "CONFIG_DONE  如需让 PPPoE 重新协商 IPv6CP，执行：ifup wwan"
echo "验证："
echo "  ip -6 addr show pppoe-wwan"
echo "  ubus call network.interface.wwan_6 status | grep -A6 ipv6-prefix"
echo "  nslookup -type=AAAA www.taobao.com 127.0.0.1"
