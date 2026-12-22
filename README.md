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
├── .env                 # 真实配置（含密码）
├── .env.example         # 配置模板（键值说明）
├── .gitignore           # 已排除 .env
├── deploy.py            # Windows 一键部署 + 验证
└── router/
    ├── setup_dual.sh    # 路由器端：双 WAN 配置（幂等，可重复执行）
    └── single_wan.sh    # 路由器端：回滚为有线单拨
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
- `ipv6 0`：避免自动生成 `wwan_6` 之类的动态伴生接口残留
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
| 接口页出现删不掉的 `_6` 接口 | netifd 动态接口残留，`/etc/init.d/network restart` 即消失（本方案 wwan 已禁 IPv6，不会再产生） |

## 提醒

- 路由器 SSH / Samba / PPPoE 密码是独立三套，改密码时注意同步
- 校园网账号最多2拨，受限速策略（有线无线均有末端硬上行限速）影响，故需要此配置提速
