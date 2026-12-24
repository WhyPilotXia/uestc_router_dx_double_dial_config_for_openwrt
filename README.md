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
├── deploy.py                   # Windows 一键部署 + 验证（--lan3v6 启用进阶模式）
└── router/
    ├── setup_dual.sh           # 路由器端：双 WAN 配置（幂等，可重复执行）
    ├── setup_ipv6_failover.sh  # 路由器端：IPv6 故障切换（幂等，7 步，含移除重复 wan6）
    ├── 99-ipv6-failover        # 热插拔脚本（基础版）：切换 wwan_6.reqprefix
    ├── setup_lan3v6.sh         # 路由器端：独立网口分流，双线 IPv6 叠加（可选进阶，9 步）
    ├── rollback_lan3v6.sh      # 路由器端：撤销进阶模式，回到基础故障切换
    ├── 99-ipv6-failover-lan3v6 # 热插拔脚本（进阶版）：切换 lan.ip6class
    ├── 99-wifi-follow-sta      # 热插拔脚本：AP 信道自动跟随 STA
    └── single_wan.sh           # 路由器端：回滚为有线单拨
```

## 快速复现

前置：路由器有线 wan 已能正常 PPPoE 拨号上网；电脑与路由器同内网。

```bash
pip install paramiko
# 编辑 .env，填入路由器 SSH 密码、宽带账号密码、上游 SSID
python deploy.py               # 基础：双拨 + 负载均衡 + IPv6 故障切换
python deploy.py --lan3v6      # 可选：额外启用独立网口分流，双线 IPv6 叠加
```

deploy.py 会自动完成：上传脚本 → 写入全部 UCI 配置 → 重载无线 →
等待自动拨号 → 输出两路状态与各自出口公网 IP。
上传优先走 SFTP，部分定制固件的 dropbear 无 SFTP 服务时自动回退到 stdin 写入。
`--lan3v6` 需要路由器有一个空闲物理网口（默认 `lan3`），详见下方进阶章节。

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

## 双线 IPv6 叠加：独立网口分流（可选进阶）

基础方案里 IPv6 是「主备切换」，同一时刻只用一个前缀。若想让两路 IPv6 限速叠加，
最稳的做法是**按设备/物理口分流**，而不是按连接分流：

```
                       ┌── pppoe-wan  ── PD 4f30::/60 ──┐
   wan_6（有线 DHCPv6）──┤                               ├──▶ br-lan（lan1/lan2 + 两个 AP）
                       │   ip6class=wan_6                │    主 LAN：有线前缀
                       └──────────────────────────────────┘
                       ┌── pppoe-wwan ── PD 4570::/60 ──┐
   wwan_6（无线 DHCPv6）─┤                               ├──▶ lan3 → lan3v6（独立口）
                       │   ip6class=wwan_6               │    只接服务器：无线前缀
                       └──────────────────────────────────┘
```

netifd 会自动生成 `default from <PD>/60 via ... dev pppoe-*` 源限定路由，
源地址属于哪个前缀就走哪条出口，**无需额外 `ip -6 rule`、无 NAT、无前缀改写**。
相比 mwan3 + NAT66/NPTv6 的按连接分流，这套方案不会给 P2P 带来双身份、
DHT/tracker 可见地址漂移、动态 PD 破坏入站等问题。

### 配置内容

| 项目 | 值 | 作用 |
|---|---|---|
| `br-lan` device 的 `ports` | 去掉 `lan3` | 把空闲口拆出桥，成为独立 L3 接口 |
| `network.lan3v6` | static `192.168.11.1/24`，`ip6assign 64`、`ip6hint 0` | 新接口的三层配置 |
| `network.lan3v6.ip6class` | `wwan_6` | 只接受无线 PD，不下发有线前缀 |
| `network.lan3v6.ipv6` | `1` | 关键：否则内核 `disable_ipv6=1`，前缀分配无 local-address、odhcpd 不发 RA |
| `network.lan.ip6class` | `wan_6` | 主 LAN 只接受有线 PD，防止双前缀复发 |
| `network.wwan_6.reqprefix` | 常开 `auto` | 无线 PD 供新口使用，不能再用 hotplug 关掉 |
| `dhcp.lan3v6` | 照抄 `dhcp.lan` 的 RA/DHCPv6 参数 | 新口的 DHCPv4、RA、DHCPv6 |
| `firewall` lan zone | 加入 `lan3v6` | 生成 `-i/-o lan3` 转发规则 |
| `firewall` rule `Allow-IPv6-Inbound-lan3` | `src=wan` `dest=lan` `family=ipv6` `extra='-o lan3'` | 放行 P2P 入站，见下文 |
| `/etc/hotplug.d/iface/99-ipv6-failover` | 换成进阶版 | 有线通断时切 `network.lan.ip6class`（`wan_6` ↔ `wwan_6`） |

### 部署

```bash
python deploy.py --lan3v6
# 或手工上传后在路由器 /tmp 目录执行：
sh setup_lan3v6.sh
```

脚本幂等，会备份到 `/root/lan3v6-backup-<时间戳>`，自动找 `br-lan` 的 device 段
和 lan zone（不写死匿名 section 名），并依次重启 dnsmasq、network、odhcpd、firewall。
执行期间 `network reload` 会触发约 10 秒重拨。默认空闲口为 `lan3`，可用
`LAN3_DEV=... sh setup_lan3v6.sh` 指定其它口。

**与基础模式互斥**：两套热插拔脚本二选一。基础版切 `wwan_6.reqprefix`（no/auto），
进阶版切 `network.lan.ip6class`。混用会导致无线 PD 被关掉、新口失去前缀。

### 验证

```sh
ip -6 addr show br-lan | grep inet6          # 应只有有线 PD 的一个 /60
ip -6 addr show lan3 | grep inet6            # 应有无线 PD 的 ::1/64
ifstatus lan3v6 | grep -A10 ipv6-prefix-assignment   # local-address 不为空
grep -h '^dhcp-range=' /var/etc/dnsmasq.conf.cfg*    # 应有两个段（10.x 与 11.x）
cat /proc/sys/net/ipv6/conf/lan3/disable_ipv6       # 必须为 0
ip -6 route | grep default                    # 两条 default from 分别指向 wan / wwan
ip -6 route get 2400:3200::1 from <新口客户端地址>  # 应走 pppoe-wwan
ip6tables -S zone_wan_forward | grep Allow-IPv6-Inbound-lan3
cat /tmp/dhcp.leases                          # 新口设备拿到 192.168.11.x
```

客户端应拿到 `192.168.11.x`、无线 PD 前缀下的 DHCPv6 稳定地址（后缀由 DUID 静态
映射派生，PD 变化后不变）、SLAAC 稳定地址与临时地址，DNS 为 `<无线PD>::1`。

### 为什么入站规则按接口而不是按前缀

IPv6 原生地址没有 NAT，WAN 侧主动入站默认被 `zone_wan_dest_REJECT` 挡掉，
`demon`/`linkease` 的高端口放行只作用于 `zone_wan_input`（路由器自身），
miniupnpd 也只监听 `br-lan`，帮不了新口。因此需要显式放行转发。

规则用 `extra='-o lan3'` 按**出接口**匹配，不写死 `dest_ip`：
重拨导致 PD 变化时规则无需改动，且覆盖 DHCPv6 / SLAAC / 临时地址三种地址形态
（负掩码 `::159/-64` 只能覆盖 DHCPv6 那一个地址，P2P 客户端若用临时地址就会漏）。
fw3 的 `rule` 没有 device 选项，`extra` 是唯一能追加 `-o` 的原生方式，
规则由防火墙自己重建，**重启不会丢失**；不要写进 `/etc/firewall.user`，
那份 include 在 fw3 建链之前执行，`ip6tables -I` 会因链不存在而失败。
未指定 `proto` 时 fw3 生成 tcp + udp 两条，ICMPv6 有既有放行。

### 已知副作用与注意

- 进阶版 hotplug 在 wan 通断时执行 `ifup lan`，会短暂影响主 LAN 的 IPv4；
  基础版只重启 `wwan_6`，不碰 LAN。
- 若下游设备有双网卡（同时接主 LAN 和新口），**P2P 客户端必须显式绑定新口的
  IPv6 地址**，否则操作系统源地址选择可能挑中主 LAN 地址而走有线出口，叠加失效。
- 所有配置均在 `/etc/config/*` 落盘，运行时状态（sysctl、`dhcp-range`、
  ip6tables 规则、源限定路由、odhcpd 租约）由服务启动/reload 时自动重建，
  `uci changes` 应为空；整机重启后 `disable_ipv6` 由 `network.lan3v6.ipv6=1` 维持为 0。
- 若日后该口接入其它设备，可给规则加 `option dest_ip '::159/-64'` 收紧到单地址，
  代价是漏掉 SLAAC / 临时地址。

### 回退

```sh
sh rollback_lan3v6.sh     # 恢复基础版热插拔、reqprefix 按需开关、lan3 加回桥
```

会删除 `network.lan3v6`、`dhcp.lan3v6`、入站放行规则，并重启相关服务。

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
| 独立口插线后 v4/v6 都无地址（只有 169.254 和 fe80::） | 两个原因：① 新增 `dhcp.lan3v6` 后没重启 dnsmasq，`/var/etc/dnsmasq.conf.cfg*` 里没有 `192.168.11.x` 段 → `/etc/init.d/dnsmasq restart`；② `cat /proc/sys/net/ipv6/conf/lan3/disable_ipv6` 为 1 → `sysctl -w net.ipv6.conf.lan3.disable_ipv6=0` 且确保 `network.lan3v6.ipv6=1`，再 `ifup lan3v6` + 重启 odhcpd |
| 进阶模式下无线 PD 被关掉 / 新口没前缀 | 热插拔脚本版本混用了：检查 `/etc/hotplug.d/iface/99-ipv6-failover` 是进阶版（切 `lan.ip6class`）还是基础版（切 `reqprefix`），并确认 `wwan_6.reqprefix=auto` |
| IPv6 出站正常但 P2P 外部连不进来 | 检查 `ip6tables -S zone_wan_forward \| grep Allow-IPv6-Inbound-lan3`；`firewall.user` 里的自定义规则重启后会丢，必须用 uci rule + `extra='-o lan3'` |
| 两路 IPv6 能不能按连接叠加 | 可以但代价高：需 mwan3 IPv6 成员 + NAT66/NPTv6 前缀改写或双前缀客户端选源。NAT66 属 NAPT，入站要 DNAT/UPnP/PCP；NPTv6 是无状态 1:1 前缀改写、入站直达但需防火墙放行。两者都会给 P2P 引入双身份与动态 PD 破坏 DHT/tracker 的问题，故本仓库选物理口分流 |

## 提醒

- 路由器 SSH / Samba / PPPoE 密码是独立三套，改密码时注意同步
- 校园网账号最多2拨，受限速策略（有线无线均有末端硬上行限速）影响，故需要此配置提速
