# Podman 容器端口防护

运行 `sudo bash podman-firewall.sh`，按菜单安装、启用默认阻断、放行、撤销或查看状态。目标是让管理员明确决定哪些 rootful Podman 服务可以从宿主机入口访问。

## 支持范围

- Linux + systemd，已运行 firewalld >= 2.3，nftables 后端，Podman Netavark。
- 自动安装仅支持 dnf；不自动更换防火墙、不混入 UFW、不清空全机规则。
- 只管理 rootful、单个 bridge 网络、IPv4、TCP/UDP 单端口转发。
- 不防护 rootless、host/macvlan/ipvlan、其他直接路由入口、其他管理员已配置的放行、其他防火墙管理器或恶意 root。不是容器出站访问控制工具。
- `StrictForwardPorts` 是全机设置，也影响 Docker 等其他工具的 DNAT。已有连接可能保持，必须从另一台机器建立新连接验证。

## 使用

1. 菜单 1 安装 Podman（已安装可跳过）。
2. 菜单 2 启用 `StrictForwardPorts=yes`，先备份 `/etc/firewalld` 和规则状态，校验后重启 firewalld。重启会加载永久配置，请先检查临时规则。
3. 创建普通 rootful bridge 容器，**不要带 `-p/-P`**。新版本 Netavark 在严格模式下会拒绝自动发布，而非让其悄悄绕过 firewalld。建议专用网桥和静态容器 IP，防止停止后 IP 被其他容器复用。
4. 菜单 3 输入容器名、外部入口区域、宿主端口、容器端口、协议，显式放行。
5. 菜单 4 按宿主端口和协议撤销授权。不会修改 SSH/HTTP 等宿主机 INPUT 规则。

例如放行本次测试容器：容器名 `podman-http-test`、区域 `public`、宿主端口 `8888`、容器端口 `8888`、协议 `tcp`。未执行菜单 3 时不会创建此转发，宿主机没有对应的发布入口；`EXPOSE 8888` 只是镜像元数据，不代表端口已公开。

`build-podman-http-test.py` 可从宿主机现有 Node.js 和共享库构建测试镜像，不依赖 Docker Hub。它只构建 `localhost/podman-http-test:1`，不启动容器、不开放端口；该最小镜像无包管理器，宿主机 Node 更新后需要重新构建，不应作为长期生产基础镜像。

授权绑定**完整容器 ID**。停止容器时自动移除运行时规则；同一 ID 重启可恢复；删除后同名新容器不会自动继承授权。定时器每 15 秒核对，存在最多约一个周期的清理窗口；在地址可能复用的网络中应先撤销再停止/删除，不要依赖定时器实现瞬时隔离。

端口规则只写 firewalld **运行时**，避免永久规则残留指向其他容器。授权列表由 systemd timer 在开机或 firewalld 重启后恢复。恢复窗口期间端口保持关闭。发现外部冲突不会接管/覆盖；同步失败写入 systemd journal，需查看诊断，不能仅凭授权列表认定已开放。

本机访问宿主机入口端口不作为外部连通性的判据，默认不添加 localhost DNAT。可直接访问容器网桥 IP 检查服务。公网使用另需处理主机安全组和路由器。

## 命令与文件

```sh
sudo /usr/local/sbin/podman-firewall --status
sudo /usr/local/sbin/podman-firewall --sync
sudo journalctl -u podman-port-guard.service
```

安装副本 `/usr/local/sbin/podman-firewall`；状态和备份 `/etc/podman-port-guard`，授权 TSV 字段：容器完整 ID、入口区域、宿主端口、协议、容器端口。配置仅 root 可写，拒绝损坏的授权格式；任何人不应直接编辑状态文件。

不提供“一键关闭严格模式”：那会让所有容器重新隐式开放。卸载应先撤销全部授权，停用 `podman-port-guard.timer`，确认管理规则已清空，再删除两个 systemd 文件及脚本。保留严格模式是安全默认；恢复旧 firewalld 配置须人工评估后续变更，不要整目录覆盖。

## 测试

`bash -n podman-firewall.sh` 与 `bash test-podman-firewall.sh` 不修改真实防火墙，验证状态输入、重复同步、IP 变化、停止清理、撤销与外部冲突。实机测试记录在提交说明/运维会话中；不将模拟结果宣传为跨发行版验证。

2026-11-29 在 Rocky Linux 10.3 / Podman 6.1.4 / firewalld 2.4.3 完成：安装、语法检查、离线测试、严格模式启用、规则链校验、容器内部 HTTP 成功、从另一台设备访问宿主 8888 超时、原有 SSH/HTTP 正常。用户确认后通过菜单放行 8888/TCP，外部请求返回 HTTP 200。修正了 firewalld get-target 必须搭配 --permanent 的版本兼容性检查。撤销和重启恢复仍需要后续端到端验证。

依据：[firewalld StrictForwardPorts](https://firewalld.org/2024/11/strict-forward-ports)、[Netavark 与 firewalld](https://github.com/containers/netavark/blob/main/docs/netavark-firewalld.7.md)。
