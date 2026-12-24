# OpenWrt 电信有线 + 无线 PPPoE 双拨配置方案

一台 OpenWrt 路由器（实测机型：CMCC RAX3000M / MT7981 / 小鲸社长固件），同时通过
**有线 PPPoE** 和 **无线 STA 上的 PPPoE** 各拨一路同账号宽带，用 MWAN3 做负载均衡。

## 架构

```
                       ┌─────────────────────────────┐
  电信机房 ──光纤/网线──▶│ wan  (eth1)  PPPoE 拨号 #1  │──┐
                       │                             │  │   MWAN3 balanced 策略
                       │                             │  ├──▶ LAN / WiFi 下挂设备
  ChinaTelecom-EDU5.8G │                             │  │   （默认 50% / 50% 分流）
  （开放式热点） ～～～～▶│ wwan (phy1-sta0) PPPoE #2 │──┘
                       │   radio1 同时跑自家 5G AP    │
                       └─────────────────────────────┘
```

特点：上游热点无加密，**认证在 PPPoE 层完成**（电信校园网典型形态）。
同账号双路拨号，两路各获得独立公网 IP。

## 文件清单

```
├── .env                        # 真实配置（含密码）
├── .env.example                # 配置模板（键值说明）
├── .gitignore                  # 已排除 .env
├── deploy.py                   # Windows 一键部署 + 验证
└── router/
    ├── setup_dual.sh           # 路由器端：双 WAN 配置（幂等，可重复执行）
    ├── setup_ipv6_failover.sh  # 路由器端：IPv6 故障切换（幂等，7 步，含移除重复 wan6）
    ├── 99-ipv6-failover        # 热插拔脚本：有线掉线时无线接管 IPv6
    ├── 99-wifi-follow-sta      # 热插拔脚本：AP 信道自动跟随 STA
    └── single_wan.sh           # 路由器端：回滚为有线单拨
```

## 快速复现

前置：路由器有线 wan 已能正常 PPPoE 拨号上网；电脑与路由器同内网。

```bash
pip install paramiko
# 编辑 .env，填入路由器 SSH 密码、宽带账号密码、上游 SSID
python deploy.py
```

deploy.py 会自动完成：上传脚本 → 写入全部 UCI 配置 → 重载无线 →
等待自动拨号 → 输出两路状态与各自出口公网 IP。

## 配置原理（脚本做了什么）

### 1. 无线 STA（`wireless.wwan_sta`）

在 5G 射频 `radio1` 上添加 `mode sta` 接口，连上游开放热点
（`encryption none`，加密网络则设 `psk2` + `key`），归属 `wwan` 网络。

> 注意：radio1 同时跑自家 5G AP 和这个 STA。**AP 信道会被迫跟随上游热点**
> （实测锁定到信道 157 / 80MHz）。上游换信道时自家 5G WiFi 会短暂重连，属正常。

### 2. 无线上的 PPPoE（`network.wwan`）

PPPoE 不绑物理口，直接绑 STA 逻辑接口 `phy1-sta0`：

- `proto pppoe` + `device phy1-sta0` + 账号密码
- `metric 30`（有线 wan 为 10，**两路默认路由跃点数必须不同**，MWAN3 硬性要求）
- `ipv6`：由 `setup_dual.sh` 置 `0`（基础双拨不需要无线 IPv6）；
  执行 `setup_ipv6_failover.sh` 后会改为 `1` 并启用故障切换（见下文 IPv6 章节）
- `peerdns 0`：DNS 统一走有线 wan，避免双 DNS 源
- `keepalive "10 6"`：PPP LCP 每 10 秒探测，6 次失败判死 → 自动重拨

### 3. 断线自动恢复（两层机制）

| 故障 | 恢复机制 |
|---|---|
| WiFi 信号断开 | wpa_supplicant 自动重新关联上游热点 |
| WiFi 恢复后 | netifd 监听到 `phy1-sta0` device up，**自动拉起 PPPoE 拨号** |
| PPPoE 假死（连着但不通） | LCP keepalive 判死 → netifd 重拨；MWAN3 ping 跟踪同时兜底，失败线路踢出负载均衡、恢复后自动加回 |

实测：`ifdown wwan` 后 `ifup wwan`，25 秒内自动重拨成功并重新加入负载均衡。

### 4. 防火墙

`wwan` 加入 `wan` zone（NAT、转发规则与有线 wan 一致）。

### 5. MWAN3 负载均衡

- 接口 `wan`、`wwan` 均启用 ping 跟踪（目标：百度/114/119.29.29.29）
- 成员 `wan_m1_w3`、`wwan_m1_w3`：metric 均为 1（主备同层），weight 各 10 → 50/50
- 策略 `balanced` 引用两个成员，默认规则 `default_rule` 指向该策略
- 注意清理策略里引用已不存在接口的历史成员，否则分流异常

## 5G AP 必须跟随 STA 信道（否则 AP 会是"已禁用"）

同一射频上同时存在 AP（Master）和 STA（Client）时，**射频不能配置 `channel=auto`**。
`auto` 会启用 ACS 自动选信道，而 ACS 需要静默扫描，STA 已连上游时扫描无法完成，
结果是 AP 起不来——LuCI 无线概况里显示为「已禁用」，`iw dev` 里能看到 `phy1-ap0` 但无信道。

本方案通过热插拔脚本 `99-wifi-follow-sta` 解决：

- wwan（STA）每次上线，读取 STA 实际信道
- 与射频当前配置不同则写入并 `wifi reload`，让 AP 跟着 STA 走
- 30 秒防抖，避免 reload 触发循环

手动处理（一次性）：

```sh
iwinfo phy1-sta0 info | grep Channel     # 看 STA 在哪个信道（如 157）
uci set wireless.radio1.channel='157'
uci set wireless.radio1.htmode='HE80'    # 与 STA 的 80MHz 对齐
uci commit wireless && wifi reload
```

验证：`iwinfo phy1-ap0 info` 应显示 `Mode: Master  Channel: 157`，且 STA 仍在同一信道。

## IPv6 故障切换（有线掉线时无线接管）

双 WAN 下 IPv6 不能简单叠加：两条线路各自获得不同前缀，源地址前缀与出口不一致会被运营商丢弃。
本方案采用**按需切换**：平时 IPv6 只走有线，有线掉线时无线自动接管前缀下发。

### 配置内容

| 项目 | 值 | 作用 |
|---|---|---|
| `network.wan6` | **删除** | 移除固件自带的重复 DHCPv6 客户端，见下方坑 4 |
| `network.wwan.ipv6` | `1` | 开启 IPv6CP，无线拨号具备 IPv6 能力 |
| `network.wwan_6` | dhcpv6 / `@wwan` | 独立 DHCPv6 客户端，`reqaddress try` |
| `wwan_6.reqprefix` | 动态 `no` / `auto` | 有线在线不下发前缀，掉线才申请 |
| `/etc/hotplug.d/iface/99-ipv6-failover` | 热插拔脚本 | 监听 wan 通断，自动切换 reqprefix |
| `dhcp.lan.ra_default` | `2` | 强制 RA 下发默认网关 |
| `mwan3.https/default_rule.family` | `ipv4` | mwan3 不再介入 IPv6 |
| `turboacc.dns_caching` | `0` | TurboACC DNS 缓存会过滤 AAAA，关闭后 IPv6 可用 |

### 四个易踩的坑（都已在本脚本中处理）

1. **mwan3 会丢弃 IPv6**：IPv6 策略若无可用成员，mwan3 把流量标记为
   `unreachable` 直接丢包。把规则 `family` 限定为 `ipv4` 即可让 IPv6 走常规路由。
2. **odhcpd 不下发默认路由**：只在存在 `default from <prefix>` 这类源限定路由时，
   odhcpd 认为"没有默认路由"，把 RA 存活时间设为 0，下游拿到地址却无法上网。
   设 `ra_default=2` 修复。
3. **TurboACC DNS 缓存过滤 AAAA**：`dnscache`（127.0.0.1:5333）会把 AAAA 记录清空，
   表现为"IPv6 能 ping 通但浏览器用不上"。关闭 DNS 缓存后恢复。
4. **重复 DHCPv6 客户端导致双 PD**：部分定制固件自带 `network.wan6`（eth1 上直接
   跑 dhcpv6），而 `wan` 的 `ipv6=auto` 又会派生 `wan_6`（pppoe-wan 上跑 dhcpv6）。
   两者各拿一个 /60 PD 并都下发给 LAN，但**只有 `wan_6` 的 PD 有
   `default from <prefix>` 源限定路由**，下游选到另一个前缀就是"有地址无路由"：
   `ipconfig` 里一堆「受到抨击」(deprecated) 地址、`ping -6` 回"无法访问目标网"、
   IPv6 时通时不通。旧前缀手工 `ip -6 addr del` 只是治标，重拨又会回来。
   脚本第 1 步删除 `wan6`（并清掉 wan 区域里的失效引用、reload 让 netifd 重建），
   只保留 `wan_6`；`mwan3`、双路 v4 负载均衡、AP 信道跟随均不受影响。

### 工作流程

```
有线在线   wwan_6 reqprefix=no    -> 只取地址，LAN 仅保留有线前缀（无双前缀冲突）
有线掉线   reqprefix=auto         -> 无线申请前缀，下发给 LAN，IPv6 不断
有线恢复   reqprefix=no           -> 无线前缀回收，避免设备保留失效地址
```

只重启 `wwan_6`（DHCPv6 客户端），**不影响 PPPoE 会话，IPv4 不中断**。

### 验证

```sh
uci -q get network.wan6                             # 应无输出（重复客户端已移除）
ip -6 addr show pppoe-wwan                          # 应有 240e 开头的全局地址
ubus call network.interface.wwan_6 status | grep -A6 ipv6-prefix   # 有线掉线时应有前缀
ip -6 addr show br-lan | grep inet6                 # 应只有一个 preferred /60
ip -6 route | grep default                           # 应有 default from <该/60> 指向 pppoe-wan
nslookup -type=AAAA www.taobao.com 127.0.0.1        # 应能解析出 240e 地址
```

客户端侧：`ping -6 2400:3200::1` 应通；`curl -6 https://www.taobao.com` 应返回 200。

## 验证命令（路由器 SSH 上执行）

```sh
iwinfo phy1-sta0 info                       # 无线链路：SSID/信道/信号/速率
ip -o addr show | grep pppoe                # 应看到 pppoe-wan 与 pppoe-wwan 两个会话
ubus call network.interface.wwan status     # wwan up=true，有独立 IPv4
mwan3 status                                # 两路 online，balanced 各 50%
curl --interface pppoe-wan  -s https://myip.ipip.net   # 有线出口公网 IP
curl --interface pppoe-wwan -s https://myip.ipip.net   # 无线出口公网 IP（应与有线不同）
```

## 回滚为单拨

```sh
sh router/single_wan.sh        # 上传后在路由器上执行
/etc/init.d/network restart    # 生效，断网约 1 分钟
```

只拆无线第二路；有线拨号、端口转发、静态 DHCP、Samba 均不受影响。

## 常见问题

| 现象 | 排查 |
|---|---|
| STA 连不上 | `iw dev phy1-ap0 scan \| grep -B4 'SSID: xxx'` 确认信号；确认 SSID 拼写、加密方式 |
| WiFi 已连但 PPPoE 拨不上 | 看 `logread \| grep ppp`；多为账号密码错或运营商限制并发数 |
| mwan3 提示未设置跃点数 | 两路接口的 `metric` 必须显式配置且互不相同（本脚本已处理） |
| 单线程下载没加速 | 正常。负载均衡按连接分流，单连接只走一路；多线程/多设备才能叠加 |
| 有线突然拨不上（PADO 超时、RX 为 0） | **先重启路由器**。本机型 eth1 MAC 每次重启随机生成，曾出现只发不收的坏状态；排查顺序：重启路由器 → 重启光猫 → 换线。可在 `network.wan.macaddr` 固定 MAC 消除随机性 |
| 5G AP 显示"已禁用" | 同射频有 STA 时用了 `channel=auto`（ACS 无法扫描），固定为 STA 所在信道，见上文 |
| 接口页出现删不掉的 `_6` 接口 | netifd 动态接口残留，`/etc/init.d/network restart` 即消失 |
| IPv6 能 ping 通但浏览器不用 | TurboACC DNS 缓存过滤了 AAAA，设 `dns_caching=0` |
| IPv6 有地址但无法上网 | odhcpd 未下发默认路由，检查 `dhcp.lan.ra_default=2`；再查 mwan3 规则是否限定 ipv4 |
| LAN 出现多个 /60 前缀、客户端一堆「受到抨击」地址 | 检查是否有重复的 DHCPv6 客户端：`uci -q get network.wan6` 与 `ubus call network.interface.dump`。删 `wan6` 只留 `wan_6`，再 `ip -6 addr del <旧前缀>::1/60 dev br-lan` 清理并重启 odhcpd |
| 有线掉线后 IPv6 断 | 看 `logread \| grep ipv6-failover`，确认脚本已触发且 `reqprefix=auto` |

## 提醒

- 路由器 SSH / Samba / PPPoE 密码是独立三套，改密码时注意同步
- 校园网账号最多2拨，受限速策略（有线无线均有末端硬上行限速）影响，故需要此配置提速
