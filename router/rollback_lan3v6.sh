#!/bin/sh
# ============================================================
# rollback_lan3v6.sh — 撤销 setup_lan3v6.sh，回到「基础 IPv6 故障切换」模式
# 用法：与 99-ipv6-failover（基础版）同目录，执行 sh rollback_lan3v6.sh
# 注意：重新启用进阶版时再跑一次 setup_lan3v6.sh 即可。
# ============================================================

set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
LAN3_DEV=${LAN3_DEV:-lan3}
LAN3_IFACE=${LAN3_IFACE:-lan3v6}

echo "========== 回滚独立网口分流 =========="
ifdown "$LAN3_IFACE" 2>/dev/null || true

BRSEC=""
for s in $(uci show network | sed -n 's/^network\.\([^.=]*\)=device$/\1/p'); do
    if [ "$(uci -q get network.$s.name)" = "br-lan" ]; then BRSEC="$s"; break; fi
done
[ -n "$BRSEC" ] || { echo "错误：找不到 br-lan 的 device 段"; exit 1; }

# 网口加回桥
uci -q del_list network.$BRSEC.ports="$LAN3_DEV"
uci add_list network.$BRSEC.ports="$LAN3_DEV"
# 主 LAN 不再锁 class；无线 PD 恢复按需开关
uci -q delete network.lan.ip6class
if ubus call network.interface.wan status 2>/dev/null | grep -q '"up": true'; then
    uci set network.wwan_6.reqprefix='no'
else
    uci set network.wwan_6.reqprefix='auto'
fi
uci -q delete network.$LAN3_IFACE
uci commit network

uci -q delete dhcp.$LAN3_IFACE
uci commit dhcp

i=0
while true; do
    n=$(uci -q get firewall.@zone[$i].name) || break
    if [ "$n" = "lan" ]; then
        uci -q del_list firewall.@zone[$i].network="$LAN3_IFACE"
        break
    fi
    i=$((i+1))
done
RULESEC=$(uci show firewall | sed -n "s/^firewall\.\([^.=]*\)\.name='Allow-IPv6-Inbound-$LAN3_DEV'$/\1/p" | head -1)
[ -n "$RULESEC" ] && uci -q delete firewall.$RULESEC
uci commit firewall

if [ -f "$DIR/99-ipv6-failover" ]; then
    cp "$DIR/99-ipv6-failover" /etc/hotplug.d/iface/99-ipv6-failover
    chmod 755 /etc/hotplug.d/iface/99-ipv6-failover
    echo "  已恢复基础版热插拔脚本（切换 wwan_6.reqprefix）"
else
    echo "  警告：同目录缺少基础版 99-ipv6-failover，请手动恢复热插拔脚本"
fi

/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
/etc/init.d/network reload
/etc/init.d/odhcpd restart
/etc/init.d/firewall reload >/dev/null 2>&1 || true

echo "ROLLBACK_DONE"
echo "  uci -q get network.$LAN3_IFACE   # 应无输出"
echo "  cat /etc/hotplug.d/iface/99-ipv6-failover | grep reqprefix   # 应为 reqprefix 版本"
