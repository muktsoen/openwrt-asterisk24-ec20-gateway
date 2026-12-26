# openwrt-asterisk24-ec20-gateway

基于 **OpenWrt/QWRT + Asterisk 24.0.0 LTS + 双 Quectel EC20F** 的 VoLTE 语音 / 短信 / 自动录音网关参考实现，支持 **Tailscale + VPS 中继**（SIP TLS 5061 + RTP/SRTP）与 **Telegram 超级群话题分流**。

> 所有示例配置与脚本均已完成彻底脱敏，不含任何真实域名、IP、密钥、手机号或录音数据。部署时请将 `<...>` 占位符与 `example.com` 替换为你自己的环境参数。

## 项目特性

- **Asterisk 24.0.0 LTS 并存部署**：独立安装至 `/srv/asterisk24/`，与系统旧版（如 18.15.1）互不干扰，支持一键回滚。
- **私有安全运行时**：内置独立编译的 **OpenSSL 3.5.10 LTS** 与 **libsrtp2 2.8.3**（位于 `/srv/asterisk24/lib/`），避免受限于路由器固件自带的老旧库。
- **双 Quectel EC20F VoLTE 语音与短信**：基于适配 Asterisk 24 的 `chan_quectel`（含 `CLOCAL`、`AT+CPMS="ME"` 及 `at_response.c` `const` 修复），实现双卡独立路由（默认卡1，`1*` 指定卡1，`2*` 指定卡2）。
- **自动录音 + 原子上传**：通过 `MixMonitor` 自动录制双向通话，利用 `.meta` 侧车文件保存对方号码（避免手机号出现在 `.wav` 文件名与日志中），录音结束后写入 `.done` 原子标记，由定时脚本幂等上传至 Telegram。
- **Telegram 超级群话题分流**：VPS 中继服务 `tg-relay` 仅监听 Tailscale 内网端口，支持按 `card1` / `card2` / `alert` 路由至对应 Forum Topic（未配置时自动回退到私聊 DM）。
- **精简短信模板与双层防护**：短信推送采用 `📩[卡1] <sender>` 单行紧凑头部；拨号方案对外部输入使用 `FILTER`、`QUOTE` 与 `BASE64_ENCODE`/`BASE64_DECODE`，并禁用匿名 PJSIP 识别模块。
- **运维自愈**：配备显式指向 v24 CLI 的 `asterisk-probe.sh`（健康探测与告警）和 `watchdog-quectel.sh`（幽灵状态检测与 AT 初始化强制修复）。

## 系统架构

```text
+------------------+          TLS 5061 / RTP 10000-10100          +----------------------------------+
|  手机 Groundwire | <------------------------------------------> |  公网 VPS 中继                    |
|   (iOS / SIP)    |                                              |  - iptables DNAT + 限速/转发      |
+------------------+                                              |  - Certbot 证书自动同步           |
                                                                  |  - tg-relay (仅绑定 <VPS_TS_IP>)  |
                                                                  +----------------+-----------------+
                                                                                   |
                                                                       Tailscale WireGuard 隧道
                                                                     (<VPS_TS_IP> ⇄ <ROUTER_TS_IP>)
                                                                                   |
                                                                                   v
                                                                  +----------------------------------+
                                                                  |  OpenWrt / QWRT 路由器            |
                                                                  |  - Asterisk 24.0.0 LTS           |
                                                                  |  - /srv/asterisk24/lib (私有库)   |
                                                                  |  - 录音 /srv/recordings (.meta)  |
                                                                  |  - 双 Quectel EC20F (card1/card2)|
                                                                  +----------------------------------+
```

```mermaid
flowchart LR
  Phone["手机 Groundwire<br/>(SIP TLS + SRTP)"] <-->|"公网 TLS 5061<br/>RTP 10000-10100"| VPS["VPS 中继<br/>(iptables DNAT + Certbot)"]
  VPS <-->|"Tailscale 隧道<br/>100.64.0.0/10"| Router["OpenWrt 路由器<br/>(Asterisk 24.0.0 LTS)"]
  Router <-->|"USB AT + Audio"| Modems["双 Quectel EC20F<br/>(card1 / card2 VoLTE)"]
  Router -->|"HTTP + Bearer<br/>仅 Tailscale 内网"| Relay["VPS tg-relay.py<br/>(18792)"]
  Relay -->|"Forum Topics<br/>card1 / card2 / alert"| TG["Telegram 超级群"]
```

## 目录结构

```text
.
├── README.md
├── LICENSE
├── .gitignore
├── asterisk/etc/
│   ├── pjsip.conf.example       # PJSIP TLS/UDP 传输层、1001 分机与 gw-public VPS 中继端点
│   ├── rtp.conf.example         # RTP 端口段 (10000-10100)、strict RTP 与 probation=4
│   ├── quectel.conf.example     # 双 EC20F 配置与 Jitter Buffer 调优参数
│   ├── extensions.conf.example  # 来/去电录音、.meta/.done 钩子、短信路由与安全过滤
│   └── modules.conf.example     # 模块加载与匿名 PJSIP 禁用
├── router/
│   ├── bin/
│   │   ├── athena-notify.sh     # tg-relay 公共通知库（无命令行密钥泄漏）
│   │   ├── call-tg-push.sh      # 来电推送脚本
│   │   ├── sms-tg-push.sh       # 短信精简格式推送脚本
│   │   ├── gw-upload-rec.sh     # 录音幂等上传脚本（.done/.meta/45MB 保护/空文件退休）
│   │   ├── gw-maint             # 录音 (90天) 与日志 (14天) 定期清理
│   │   ├── asterisk-probe.sh    # Asterisk 24 健康探测与 AT 状态巡检
│   │   └── watchdog-quectel.sh  # 卡槽异常与幽灵振铃自愈脚本
│   └── init/
│       ├── asterisk.init        # OpenWrt procd 启动脚本（指向 /srv/asterisk24）
│       ├── crontab.example      # 路由器定时任务示例
│       ├── sysupgrade.conf.example # 固件升级保留路径
│       └── tg_env.example       # 路由器端 tg-relay 环境变量模板
├── vps/
│   ├── tg-relay/
│   │   ├── tg-relay.py          # 仅绑定 Tailscale IP 的 Telegram 中继服务
│   │   ├── tg-relay.service.example # systemd 服务单元（含 INPUT 防火墙规则）
│   │   └── tg-relay.env.example # Bot Token / 群组 / Topic ID 模板
│   ├── certbot/
│   │   └── sync-sip-athena.sh.example # 事务性证书自动同步与失败回滚脚本
│   └── firewall/
│       └── iptables-rules.example # VPS 公网 → 路由器 Tailscale 端口转发与限速规则
└── docs/
    └── troubleshooting.md       # 实战踩坑记录与排障手册
```

## 快速部署步骤

### 1. 路由器端（OpenWrt / QWRT）

1. 将自行编译的 **Asterisk 24.0.0 LTS**、私有库（OpenSSL 3.5.10 LTS + libsrtp2 2.8.3）及适配后的 `chan_quectel.so` 部署至 `/srv/asterisk24/`。
2. 拷贝 `asterisk/etc/*.example` 到 `/srv/asterisk24/etc/asterisk/` 并去掉 `.example` 后缀，替换 `<VPS_PUBLIC_IP>`、`<VPS_TS_IP>`、`sip.example.com` 和 `<STRONG_SIP_PASSWORD>`。
3. 拷贝 `router/bin/*` 到 `/usr/local/bin/` 并执行 `chmod 700`（或 `755`）；根据 `router/init/tg_env.example` 创建 `/etc/asterisk/.tg_env` 并设权限 `600`。
4. 安装 `router/init/asterisk.init` 到 `/etc/init.d/asterisk`，参考 `sysupgrade.conf.example` 配置升级保留路径。
5. 确保 `/srv/asterisk24/etc/asterisk/keys` 软链接指向 `/etc/asterisk/keys`，且目录权限为 `700`/`640`。
6. 配置定时任务（参考 `router/init/crontab.example`）：
   - 每分钟运行 `watchdog-quectel.sh`
   - 每 2 分钟错峰运行 `asterisk-probe.sh` 与 `gw-upload-rec.sh`
   - 每日 `03:15` 日志轮转、`03:30` 执行 `gw-maint clean`

> **一键回滚提示**：在切换 `/etc/init.d/asterisk` 到 v24 前，建议将旧版配置文件与二进制打包备份至 `/srv/ast18-snapshot-*/`，并保留回滚脚本以便数秒内切回 Asterisk 18.15.1。

### 2. VPS 中继端

1. 安装 `vps/tg-relay/tg-relay.py` 到 `/usr/local/bin/tg-relay.py`（`chmod 755`）。
2. 根据 `vps/tg-relay/tg-relay.env.example` 创建 `/etc/tg-relay.env`（`chmod 600`），填入真实 Bot Token、私聊 `TG_CHAT_ID`、超级群 `TG_GROUP_CHAT_ID`、各话题 `message_thread_id` 与强随机 `TG_RELAY_SECRET`。
3. 拷贝 `vps/tg-relay/tg-relay.service.example` 到 `/etc/systemd/system/tg-relay.service`，替换 `<ROUTER_TS_IP>` 和 `<VPS_TS_IP>` 后执行：
   ```bash
   systemctl daemon-reload
   systemctl enable --now tg-relay.service
   ```
4. 参考 `vps/firewall/iptables-rules.example` 配置公网网卡 `<WAN_IF>` 的 `PREROUTING` DNAT、`POSTROUTING` MASQUERADE 及 `FORWARD` 限速放行规则（注意开启 `net.ipv4.ip_forward=1`）。

### 3. Telegram 群组话题配置

1. 创建一个**私有超级群**并开启 **Topics（话题）** 功能，将你的 Bot 拉入并赋予管理员权限。
2. 建议建立三个话题：
   - `卡1`（填入 `TG_TOPIC_CARD1`，例如 `1001`）
   - `卡2`（填入 `TG_TOPIC_CARD2`，例如 `1002`）
   - `警报`（可直接重命名 General 话题，`TG_TOPIC_ALERT=general`）
3. 未配置 `TG_GROUP_CHAT_ID` 或对应话题 ID 时，`tg-relay` 会自动回退到私聊 `TG_CHAT_ID`。

### 4. Certbot 证书自动同步

1. 使用 Certbot 为 `sip.example.com` 签发证书。
2. 将 `vps/certbot/sync-sip-athena.sh.example` 安装到 `/etc/letsencrypt/renewal-hooks/deploy/sync-sip-athena.sh`（`chmod 755`），替换域名、`<ROUTER_TS_IP>` 与专用 SSH 密钥路径。
3. 脚本内置**本地公私钥匹配校验、路由器端事务锁、240 秒自动回滚看门狗与公网 5061 TLS 指纹验收**，避免续签失败导致 SIP 失联。

## Groundwire iOS 推荐设置

为配合 VPS 公网中继与 Tailscale 双路径并避免音频黑洞或回声放大，推荐在 Groundwire 客户端中使用以下设置：

| 选项 | 推荐值 | 说明 |
| :--- | :--- | :--- |
| Force Private IP | **OFF** | 开启会导致 VPN/Surge 场景下写入 `198.18.0.1` 黑洞地址 |
| Send Media Back | **ON** | 配合 `rtp_symmetric=yes` 确保双向 RTP 穿透 NAT |
| MEDIA | **Auto**（留空 STUN） | 避免 STUN 探测与 VPS 固定公网 SDP 冲突 |
| Send Keepalives | **ON** | 保持移动网络下的 TLS 注册与 NAT 映射存活 |
| Echo Suppression | **ON** | 降低移动扬声器回声 |
| Incoming Noise Suppression | **OFF** | 避免过度降噪吞字或引入失真 |

## 安全与隐私注意事项

- **输入净化**：`extensions.conf.example` 中对来电号码、SMS 发送方与正文使用 `FILTER()`、`QUOTE()` 和 `BASE64_ENCODE()`/`BASE64_DECODE()`，防止 dialplan 注入与特殊字符截断。
- **最小权限**：`/etc/asterisk/.tg_env`、`/etc/tg-relay.env` 权限保持 `600`；录音目录 `/srv/recordings` 与密钥目录权限保持 `700`/`640`；`athena-notify.sh` 通过 stdin 向 `curl` 传递 `Authorization: Bearer` 头，避免密钥出现在进程列表中。
- **隐私保护**：录音 `.wav` 文件名不包含手机号（仅包含时间戳、卡槽、方向与 `UNIQUEID`），号码仅保存在临时 `.meta` 侧车中并在上传完成后立即删除。
- **仓库卫生**：请勿将任何 `.env`、`.key`、`.crt`、`.wav`、`.meta`、`.uploaded.list` 或日志提交至 Git。

## 排障文档

详见 [docs/troubleshooting.md](docs/troubleshooting.md)，收录了从 EC20 `CLOCAL` 故障、抖动缓冲叠加丢帧到 `iptables` 计数陷阱等 8 个实战问题与解决方案。

## 开源协议

本项目采用 [**MIT + NO CLAUDE (`MITNC-1.0`)**](LICENSE) 协议（基于 [`the-shop/mitnc`](https://github.com/the-shop/mitnc/blob/v1.1/versions/MITNC-1.0/LICENSE)）。在保留 MIT 式使用、复制、修改、分发与商用权利的同时，排除 Anthropic, PBC 及其关联方、代理与自动化系统（详见 [LICENSE](LICENSE)）。
