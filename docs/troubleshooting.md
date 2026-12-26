# 实战排障与踩坑记录

本文档记录在 **OpenWrt/QWRT + Asterisk 24.0.0 LTS + 双 Quectel EC20F + Tailscale/VPS 中继** 架构落地过程中真实遇到并彻底解决的 8 个核心问题。

## 1. `chan_quectel` 在 EC20 上的 `CLOCAL` 串口陷阱

- **现象**：拨打电话或接听后，音频串口打开异常、无声或立即挂断。
- **原因**：`chan_quectel` 初始化串口 `data_fd` / `audio_fd` 时未无条件设置 `CLOCAL`，导致部分 EC20 固件或 USB 转串口驱动将调制解调器控制信号线误判为载波丢失。
- **解决**：在源码 `chan_quectel.c` 的 termios 设置中强制加入 `CLOCAL`：
  ```c
  term_attr.c_cflag = B115200 | CS8 | CREAD | CRTSCTS | CLOCAL;
  ```
  重新编译替换 `chan_quectel.so` 后彻底稳定。

## 2. 短信存储区被重置导致漏收：`AT+CPMS="ME"`

- **现象**：模块热插拔或驱动重连后，即使 Asterisk 主进程 PID 未变，新短信也不再触发 URC 上报，或卡在 SIM 卡存储区。
- **原因**：EC20 重连后 `CPMS` 可能恢复为 `"SM"`（SIM 卡），而容量有限且行为与 `chan_quectel` 预期不一致。
- **解决**：在 `watchdog-quectel.sh` 中对新进程或重连后的空闲卡槽强制下发 `AT+CPMS="ME","ME","ME"`，并在 `asterisk-probe.sh` 中持续巡检 `AT+CPMS?`。

## 3. Asterisk 24 编译 `chan_quectel` 的 `const` 兼容性报错

- **现象**：在 Asterisk 24 头环境下编译老旧 `chan_quectel` 源码时，`at_response.c` 因指针/参数 `const` 限定符不匹配触发编译错误。
- **解决**：按 Asterisk 24 / 新版 GCC 签名要求修复 `at_response.c` 中的 `const` 声明；同时在 `quectel.conf` 中移除旧版 `uac=` 参数（见 `;REMOVED_FOR_AST24 uac=0`）。

## 4. Groundwire `Force Private IP` 引发 `198.18.0.1` 黑洞与 STUN 陷阱

- **现象**：iOS 端同时开启代理工具（如 Surge Fake-IP）时，通话接通但完全单通/无声，抓包可见 SDP `c=` 字段被写入 `198.18.0.1` 等虚拟地址；开启 STUN 后在移动网络切换时又会覆盖 VPS 的固定公网地址。
- **解决**：
  - `Force Private IP` 设为 **OFF**
  - `Send Media Back` 设为 **ON**
  - `MEDIA` 设为 **Auto**（留空 STUN）
  - `pjsip.conf` 端配合 `local_net=100.64.0.0/10`、`rtp_symmetric=yes`、`force_rport=yes` 与 VPS 中继端点 `gw-public` 的 `media_address=<VPS_PUBLIC_IP>`。

## 5. 双层抖动缓冲（Double JB）叠加导致录音 20/40 ms 零静音断帧与回声放大

- **现象**：导出通话录音后发现波形中存在周期性 20/40 ms 的绝对零静音切口，且双方通话时偶发明显回声放大。
- **原因**：`quectel.conf` 开启了自适应 JB，同时拨号方案 `[from-internal]` 去电路径又手动叠加了 `Set(JITTERBUFFER(fixed)=80,1000)`，双层缓冲叠加引起丢帧插零与额外延时放大。
- **解决**：
  - 在 `quectel.conf` 中将参数调优为 `jbforce=no`、`jbmaxsize=120`、`jbimpl=adaptive`、`jbresyncthreshold=1000`。
  - 在 `extensions.conf` 的 `[from-internal]` 出局规则中注释掉第二层 `JITTERBUFFER(fixed)`。
  - 在 `rtp.conf` 中将 `probation` 调低至 `4`，缩短开场媒体收敛延迟。

## 6. `EC20F` 返回 `Mode: No Service` 的良性显示特性

- **现象**：通过 `quectel show devices` 查看时，部分 EC20F 固件在 IMS/VoLTE 正常注册、可正常通话收发短信的情况下，仍偶发显示 `Mode: No Service`。
- **原因**：这是部分 EC20F 固件对旧式 CS/2G/3G 状态查询字段的良性显示差异，并不代表 VoLTE 掉线。
- **解决**：健康探测不能只看 `Mode` 字符串，而应综合检查 `quectel show devices` 的状态（`Free`）、`AT+QCFG="ims"`（应为 `1,1`）及 `AT+CSQ` 信号值。

## 7. Tailscale 复用同一 `auth-key` 导致 disco 冲突

- **现象**：多台客户端或 Surge 模块共用同一个旧节点状态或重复身份时，出现间歇性丢包、延迟飙升甚至相互踢下线，日志中可见 disco key 冲突。
- **解决**：为每个节点签发独立 `auth-key` 并单独注册（推荐配合 ACL Tag 管理），避免克隆状态文件或复用节点密钥。

## 8. `iptables` 中 `nat PREROUTING` 与 `filter FORWARD` 的抓包计数陷阱

- **现象**：排查公网 SIP TLS 5061 / RTP 10000-10100 不通时，仅查看 `nat PREROUTING` 的包计数发现一直在增长，误以为流量已经成功到达路由器。
- **原因**：`nat PREROUTING` 只记录**进入 PREROUTING 链并被 DNAT 改写前**的包（包括后续被 `FORWARD DROP` 或未开启 `ip_forward` 丢弃的包）。
- **解决**：排障时必须同时检查：
  1. `sysctl net.ipv4.ip_forward` 是否为 `1`
  2. `iptables -t filter -L FORWARD -v -n` 中的 `sip-tls-*`、`sip-rtp-*` 与 `sip-ret-*` 回程计数
  3. `iptables -t nat -L POSTROUTING -v -n` 中的 `MASQUERADE` 计数
