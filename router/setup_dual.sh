#!/bin/sh
# ============================================================
# setup_dual.sh — 在 OpenWrt 路由器上执行
# 功能：配置「有线 PPPoE + 无线 STA 上 PPPoE」双 WAN 负载均衡
# 用法：本脚本需与同目录的 dial.env（由 .env 内容生成）一起上传
#       sh setup_dual.sh
# 幂等：可重复执行，不会产生重复配置
# ============================================================

set -e
ENV_FILE="$(dirname "$0")/dial.env"
[ -f "$ENV_FILE" ] || { echo "ERROR: 缺少 $ENV_FILE"; exit 1; }
. "$ENV_FILE"

echo "========== [1/5] 有线 wan：确保 metric 与 mwan3 成员 =========="
uci set network.wan.metric="$WAN_METRIC"
uci commit network

uci set mwan3.wan='interface'
uci set mwan3.wan.enabled='1'
uci set mwan3.wan.count='2'
uci set mwan3.wan.timeout='2'
uci set mwan3.wan.interval='5'
uci set mwan3.wan.down='4'
uci set mwan3.wan.up='1'
uci -q delete mwan3.wan.track_ip || true
uci add_list mwan3.wan.track_ip='www.baidu.com'
uci add_list mwan3.wan.track_ip='114.114.114.114'
uci add_list mwan3.wan.track_ip='119.29.29.29'
uci set mwan3.wan.reliability='1'
uci set mwan3.wan.initial_state='online'
uci set mwan3.wan.family='ipv4'
uci set mwan3.wan.track_method='ping'
uci set mwan3.wan.size='56'
uci set mwan3.wan.failure_interval='5'
uci set mwan3.wan.recovery_interval='5'
uci set mwan3.wan.flush_conntrack='never'
uci set mwan3.wan_m1_w3='member'
uci set mwan3.wan_m1_w3.interface='wan'
uci set mwan3.wan_m1_w3.metric='1'
uci set mwan3.wan_m1_w3.weight="$WAN_WEIGHT"

echo "========== [2/5] 无线 STA：5G 射频连接上游热点 =========="
uci set wireless.wwan_sta='wifi-iface'
uci set wireless.wwan_sta.device="$RADIO_5G"
uci set wireless.wwan_sta.mode='sta'
uci set wireless.wwan_sta.network='wwan'
uci set wireless.wwan_sta.ssid="$UPSTREAM_SSID"
uci set wireless.wwan_sta.encryption="$UPSTREAM_ENCRYPTION"
if [ "$UPSTREAM_ENCRYPTION" != "none" ] && [ -n "$UPSTREAM_KEY" ]; then
    uci set wireless.wwan_sta.key="$UPSTREAM_KEY"
fi
uci commit wireless

# 安装"AP 信道跟随 STA"脚本：同一射频上存在 STA 时，AP 不能使用 channel=auto
# （ACS 无法扫描，AP 起不来，LuCI 显示"已禁用"），必须固定到 STA 所在信道
if [ -f "$DIR/99-wifi-follow-sta" ]; then
    cp "$DIR/99-wifi-follow-sta" /etc/hotplug.d/iface/99-wifi-follow-sta
    chmod 755 /etc/hotplug.d/iface/99-wifi-follow-sta
    echo "  已安装 /etc/hotplug.d/iface/99-wifi-follow-sta"
fi

echo "========== [3/5] wwan 接口：在 STA 接口上跑 PPPoE =========="
uci set network.wwan='interface'
uci set network.wwan.proto='pppoe'
uci set network.wwan.device="$STA_IFACE"
uci set network.wwan.username="$PPPOE_USERNAME"
uci set network.wwan.password="$PPPOE_PASSWORD"
# IPv6 默认关闭；如需无线 IPv6 故障切换，再执行 setup_ipv6_failover.sh（会把此项改为 1）
uci set network.wwan.ipv6='0'
uci set network.wwan.metric="$WWAN_METRIC"
uci set network.wwan.defaultroute='1'
uci set network.wwan.peerdns='0'
uci set network.wwan.keepalive="$PPPOE_KEEPALIVE"
uci commit network

echo "========== [4/5] 防火墙：wwan 加入 wan 区域 =========="
i=0
while true; do
    name=$(uci -q get firewall.@zone[$i].name) || break
    if [ "$name" = "wan" ]; then
        nets=$(uci -q get firewall.@zone[$i].network)
        case "$nets" in
            *wwan*) echo "  wwan 已在 wan 区域" ;;
            *) uci add_list firewall.@zone[$i].network='wwan'; echo "  已添加 wwan" ;;
        esac
    fi
    i=$((i+1))
done
uci commit firewall

echo "========== [5/5] MWAN3：wwan 跟踪接口 + 成员 + 负载均衡策略 =========="
uci set mwan3.wwan='interface'
uci set mwan3.wwan.enabled='1'
uci set mwan3.wwan.count='2'
uci set mwan3.wwan.timeout='2'
uci set mwan3.wwan.interval='5'
uci set mwan3.wwan.down='4'
uci set mwan3.wwan.up='1'
uci -q delete mwan3.wwan.track_ip || true
uci add_list mwan3.wwan.track_ip='www.baidu.com'
uci add_list mwan3.wwan.track_ip='114.114.114.114'
uci add_list mwan3.wwan.track_ip='119.29.29.29'
uci set mwan3.wwan.reliability='1'
uci set mwan3.wwan.initial_state='online'
uci set mwan3.wwan.family='ipv4'
uci set mwan3.wwan.track_method='ping'
uci set mwan3.wwan.size='56'
uci set mwan3.wwan.failure_interval='5'
uci set mwan3.wwan.recovery_interval='5'
uci set mwan3.wwan.flush_conntrack='never'

uci set mwan3.wwan_m1_w3='member'
uci set mwan3.wwan_m1_w3.interface='wwan'
uci set mwan3.wwan_m1_w3.metric='1'
uci set mwan3.wwan_m1_w3.weight="$WWAN_WEIGHT"

# balanced 策略：只保留有效的双路成员（清掉历史残留引用）
uci set mwan3.balanced='policy'
uci set mwan3.balanced.last_resort='unreachable'
uci -q delete mwan3.balanced.use_member || true
uci add_list mwan3.balanced.use_member='wan_m1_w3'
uci add_list mwan3.balanced.use_member='wwan_m1_w3'
uci commit mwan3
/etc/init.d/mwan3 enable 2>/dev/null || true

echo ""
echo "CONFIG_DONE  配置写入完成。"
echo "下一步：执行 wifi reload 启动无线 STA，netifd 会在 WiFi 连上后自动 PPPoE 拨号。"
echo "验证：iwinfo $STA_IFACE info ; ubus call network.interface.wwan status ; mwan3 status"
