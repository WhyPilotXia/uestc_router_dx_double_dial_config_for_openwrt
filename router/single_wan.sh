#!/bin/sh
# ============================================================
# single_wan.sh — 回滚：拆除无线第二 WAN，恢复有线单拨
# 在路由器上执行：sh single_wan.sh
# 不影响：有线 wan 拨号、端口转发、静态地址分配、Samba 等
# ============================================================

set -e

echo "[1/4] 删除无线 STA 配置"
uci -q delete wireless.wwan_sta || true
uci commit wireless

echo "[2/4] 删除 wwan 网络接口"
uci -q delete network.wwan || true
uci commit network

echo "[3/4] 防火墙 wan 区域移除 wwan"
i=0
while true; do
    name=$(uci -q get firewall.@zone[$i].name) || break
    if [ "$name" = "wan" ]; then
        uci -q del_list firewall.@zone[$i].network='wwan' || true
    fi
    i=$((i+1))
done
uci commit firewall

echo "[4/4] MWAN3 移除 wwan，策略只留 wan"
uci -q delete mwan3.wwan || true
uci -q delete mwan3.wwan_m1_w3 || true
uci -q delete mwan3.balanced.use_member || true
uci add_list mwan3.balanced.use_member='wan_m1_w3'
uci commit mwan3

echo ""
echo "ROLLBACK_DONE"
echo "执行 /etc/init.d/network restart 后生效（会短暂断网约 1 分钟）。"
