#!/bin/sh
# ============================================================
# setup_lan3v6.sh — 在 OpenWrt 路由器上执行（可选进阶模式）
# 功能：把一个空闲物理网口拆出 br-lan，专供无线 PPPoE 线路的 IPv6 PD；
#       主 LAN（含其它网口与两个 AP）仍走有线 PD，实现两路 IPv6 带宽叠加。
#       同时放行该口的 IPv6 入站转发，供 P2P 服务使用。
#
# 前提：已执行过 setup_dual.sh 与 setup_ipv6_failover.sh（基础双拨 + IPv6 故障切换）。
# 互斥：本脚本会把 /etc/hotplug.d/iface/99-ipv6-failover 换成进阶版
#       （99-ipv6-failover-lan3v6），并让 wwan_6.reqprefix 常开 auto。
#       与基础版热插拔脚本二选一，不可混用。
# 用法：与 99-ipv6-failover-lan3v6 同目录，执行 sh setup_lan3v6.sh
# 幂等：可重复执行；执行期间 network reload 会触发约 10 秒重拨。
# 回退：见 README「双线 IPv6 叠加」章节。
# ============================================================

set -e
DIR="$(cd "$(dirname "$0")" && pwd)"

LAN3_DEV=${LAN3_DEV:-lan3}
LAN3_IFACE=${LAN3_IFACE:-lan3v6}
LAN3_IPV4=${LAN3_IPV4:-192.168.11.1}
LAN3_NETMASK=${LAN3_NETMASK:-255.255.255.0}
LAN3_DHCP_START=${LAN3_DHCP_START:-100}
LAN3_DHCP_LIMIT=${LAN3_DHCP_LIMIT:-150}
LAN3_IP6ASSIGN=${LAN3_IP6ASSIGN:-64}
LAN3_IP6HINT=${LAN3_IP6HINT:-0}

echo "========== [0/9] 前置检查与备份 =========="
if ! uci -q get network.wwan_6 >/dev/null 2>&1; then
    echo "错误：未找到 network.wwan_6，请先执行 setup_ipv6_failover.sh"
    exit 1
fi
if [ ! -d "/sys/class/net/$LAN3_DEV" ]; then
    echo "错误：网口 $LAN3_DEV 不存在，请先用 LAN3_DEV 指定实际空闲口"
    exit 1
fi
TS=$(date +%Y%m%d-%H%M%S)
BK="/root/lan3v6-backup-$TS"
mkdir -p "$BK"
cp /etc/config/network /etc/config/dhcp /etc/config/firewall "$BK/"
[ -f /etc/hotplug.d/iface/99-ipv6-failover ] && \
    cp /etc/hotplug.d/iface/99-ipv6-failover "$BK/99-ipv6-failover"
echo "  备份：$BK"

# 找 br-lan 的 device 段（匿名 section 名因机型/固件而异，不能写死）
BRSEC=""
for s in $(uci show network | sed -n 's/^network\.\([^.=]*\)=device$/\1/p'); do
    if [ "$(uci -q get network.$s.name)" = "br-lan" ]; then
        BRSEC="$s"
        break
    fi
done
if [ -z "$BRSEC" ]; then
    echo "错误：找不到 br-lan 的 device 段"
    exit 1
fi
echo "  br-lan device 段：network.$BRSEC"

echo "========== [1/9] 从 br-lan 拆出 $LAN3_DEV =========="
uci -q del_list network.$BRSEC.ports="$LAN3_DEV"
echo "  当前 ports：$(uci -q get network.$BRSEC.ports | tr '\n' ' ')"

echo "========== [2/9] 新增 network.$LAN3_IFACE =========="
uci -q delete network.$LAN3_IFACE
uci set network.$LAN3_IFACE='interface'
uci set network.$LAN3_IFACE.device="$LAN3_DEV"
uci set network.$LAN3_IFACE.proto='static'
uci set network.$LAN3_IFACE.ipaddr="$LAN3_IPV4"
uci set network.$LAN3_IFACE.netmask="$LAN3_NETMASK"
uci set network.$LAN3_IFACE.ip6assign="$LAN3_IP6ASSIGN"
uci set network.$LAN3_IFACE.ip6hint="$LAN3_IP6HINT"
# 只接受无线 PD 的 class，防止有线前缀也下发到这个口
uci add_list network.$LAN3_IFACE.ip6class='wwan_6'
# 关键：DSA 口拆出桥后内核可能置 disable_ipv6=1，会导致前缀分配
# 的 local-address 为空、odhcpd 不发 RA。显式启用让 netifd 维持 0。
uci set network.$LAN3_IFACE.ipv6='1'

echo "========== [3/9] 主 LAN 锁定有线 PD class =========="
uci -q delete network.lan.ip6class
uci add_list network.lan.ip6class='wan_6'

echo "========== [4/9] wwan_6 的 PD 常开 =========="
uci set network.wwan_6.reqprefix='auto'
uci commit network

echo "========== [5/9] 新增 dhcp.$LAN3_IFACE =========="
uci -q delete dhcp.$LAN3_IFACE
uci set dhcp.$LAN3_IFACE='dhcp'
uci set dhcp.$LAN3_IFACE.interface="$LAN3_IFACE"
uci set dhcp.$LAN3_IFACE.start="$LAN3_DHCP_START"
uci set dhcp.$LAN3_IFACE.limit="$LAN3_DHCP_LIMIT"
uci set dhcp.$LAN3_IFACE.leasetime='12h'
uci set dhcp.$LAN3_IFACE.dhcpv4='server'
uci set dhcp.$LAN3_IFACE.ra='server'
uci set dhcp.$LAN3_IFACE.dhcpv6='server'
uci set dhcp.$LAN3_IFACE.ra_slaac='1'
uci add_list dhcp.$LAN3_IFACE.ra_flags='managed-config'
uci add_list dhcp.$LAN3_IFACE.ra_flags='other-config'
uci set dhcp.$LAN3_IFACE.ndp='hybrid'
uci set dhcp.$LAN3_IFACE.ra_default='2'
uci set dhcp.$LAN3_IFACE.ra_management='1'
uci commit dhcp

echo "========== [6/9] 防火墙：lan zone 与入站放行 =========="
LANZONE=""
i=0
while true; do
    n=$(uci -q get firewall.@zone[$i].name) || break
    if [ "$n" = "lan" ]; then LANZONE="@zone[$i]"; break; fi
    i=$((i+1))
done
[ -n "$LANZONE" ] || { echo "错误：找不到 lan zone"; exit 1; }
uci -q del_list firewall.$LANZONE.network="$LAN3_IFACE"
uci add_list firewall.$LANZONE.network="$LAN3_IFACE"

# 按出接口放行 WAN 侧入站转发：不写死前缀（重拨 PD 会变），
# 且不依赖客户端 IID（SLAAC 稳定地址 / 临时地址 / DHCPv6 地址全覆盖）。
# 该口物理上只接一台设备，放行整个 /64 等价放行这一台。
RULESEC=$(uci show firewall | sed -n "s/^firewall\.\([^.=]*\)\.name='Allow-IPv6-Inbound-$LAN3_DEV'$/\1/p" | head -1)
if [ -z "$RULESEC" ]; then
    RULESEC=$(uci add firewall rule)
fi
uci set firewall.$RULESEC.name="Allow-IPv6-Inbound-$LAN3_DEV"
uci set firewall.$RULESEC.src='wan'
uci set firewall.$RULESEC.dest='lan'
uci set firewall.$RULESEC.family='ipv6'
uci set firewall.$RULESEC.target='ACCEPT'
# fw3 的 rule 没有 device 选项，用 extra 追加 -o <接口>。
# 若协议不指定，fw3 会生成 tcp + udp 两条；ICMPv6 已有既有放行。
uci set firewall.$RULESEC.extra="-o $LAN3_DEV"
uci commit firewall

echo "========== [7/9] 安装进阶版热插拔脚本 =========="
if [ -f "$DIR/99-ipv6-failover-lan3v6" ]; then
    cp "$DIR/99-ipv6-failover-lan3v6" /etc/hotplug.d/iface/99-ipv6-failover
    chmod 755 /etc/hotplug.d/iface/99-ipv6-failover
    echo "  已安装进阶版（切换 network.lan.ip6class）"
else
    echo "  警告：同目录缺少 99-ipv6-failover-lan3v6，请单独上传安装"
fi

echo "========== [8/9] 重建服务（会触发约 10 秒重拨） =========="
# 不重启 dnsmasq 的话，新 DHCP 段不会生成到 /var/etc/dnsmasq.conf.cfg*，
# 下游只能拿到 169.254.x.x（DHCPv4 无地址）。
/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.$LAN3_DEV.disable_ipv6=0 >/dev/null
/etc/init.d/network reload
sleep 3
ifup "$LAN3_IFACE" || true
sleep 5
sysctl -w net.ipv6.conf.$LAN3_DEV.disable_ipv6=0 >/dev/null
/etc/init.d/odhcpd restart
/etc/init.d/firewall reload >/dev/null 2>&1 || true

echo "========== [9/9] 验证 =========="
echo "--- $LAN3_DEV 地址 ---"
ip -6 addr show "$LAN3_DEV" | grep inet6 || true
ip addr show "$LAN3_DEV" | grep "inet " || true
echo "--- 前缀分配 ---"
ifstatus "$LAN3_IFACE" | grep -A10 ipv6-prefix-assignment || true
echo "--- DHCP 段 ---"
grep -h "^dhcp-range=" /var/etc/dnsmasq.conf.cfg* | head -5 || true
echo "--- disable_ipv6（应为 0）---"
cat /proc/sys/net/ipv6/conf/$LAN3_DEV/disable_ipv6
echo "--- 入站放行规则 ---"
ip6tables -S zone_wan_forward | grep "Allow-IPv6-Inbound-$LAN3_DEV" || true
echo "--- 源限定默认路由 ---"
ip -6 route | grep default || true
echo "--- 主 LAN 应只有一个 preferred /60 ---"
ip -6 addr show br-lan | grep inet6 || true

echo ""
echo "CONFIG_DONE  把待分流设备插入 $LAN3_DEV 后，应拿到 192.168.11.x 与无线 PD 前缀地址。"
echo "提示：若下游有双网卡，P2P 客户端需显式绑定新口的 IPv6 地址，"
echo "      否则操作系统源地址选择可能挑中主 LAN 的地址而走有线出口。"
