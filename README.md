# isp-proxy

VPS 节点链式代理 ISP 出口一键脚本。链路:设备 → VPS 节点(sing-box/Xray) → 本机 ISP 通道 `127.0.0.1:40006` → ISP 代理 → 网站。网站看到 ISP IP,VPS 机房 IP 只暴露给 ISP 代理商。

## 一键命令(root 运行)

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/isp-ip-muse261231/main/isp-proxy.sh)
```

首次运行后安装快捷命令 `isp`,以后 SSH 里输 `isp` 回车即可打开菜单。

## 菜单

1. 输入/更换 ISP 代理并测试(协议 SOCKS5/HTTP、IP、端口、账号、密码;只保存并启动通道,不接入节点)
2. 只改节点配置接入(sing-box / Xray,全部流量走 ISP)
3. 快捷接入(测通后 sing-box + Xray 全部流量切 ISP,自动重启)
4. 测试 ISP 出口(出口 IP + YouTube 安卓端,可选测速)
5. 卸载(自动先解除接入,再停通道并删账号密码)
6. 查看当前状态
7. 解除节点 ISP 接入,恢复 VPS 原出口(保留 ISP 通道)
8. Muse/Meta WARP 分流开关(Muse 走 WARP 双栈,其余走 ISP;独立于 `wm`;运行前自动检查菜单 1 已保存代理、通道运行中、菜单 3 已把节点切到 ISP 通道)
0. 退出

## 说明

- ISP 账号密码只存在 VPS 本地 `/etc/isp-proxy/`(权限 600),不上传。
- 通道内经 ISP 出口做 DoH 解析(IPv4),DNS 与出口一致;通道断了节点就断,不回落 VPS 原始 IP。
- 改节点配置前自动备份、改后自动校验,校验失败自动还原。
- 与 WARP 脚本(`wm`/`ww`)互不修改。接入 ISP 前脚本会提醒暂停 WARP 自动刷 IP,否则刷 IP 后会把节点抢回 WARP 出口。全部切回 WARP 跑 `wm`/`ww` 菜单 3 即可。
- 菜单 8 的 Muse/Meta 分流独立于 `wm`:本脚本自己确保官方 `cloudflare-warp` 以 MASQUE 本地代理模式运行(`127.0.0.1:40000`),已在运行时直接复用不重连;Muse/Meta 域名经 WARP 出口解析并走 WARP 双栈,其余流量走 ISP。卸载本脚本不卸载 WARP 客户端。
- SOCKS5 优先;HTTP 代理只能走 TCP。商家若是 IP 白名单认证,先在商家后台把 VPS 公网 IP 加进去。
- 适用 Debian/Ubuntu、root、x86_64 或 arm64。
