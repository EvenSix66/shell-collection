# Linux 网络与端口转发管理

运行：`sudo bash linux-network-manager.sh`。脚本必须在目标 Linux 服务器运行，不能在 Windows 上执行网络操作。

## 功能

- 整机 IPv6 启用、禁用、状态查询，独立于端口转发；使用 sysctl 即时生效并写入 `/etc/sysctl.d/90-lnm-ipv6.conf`。
- IPv4 TCP、UDP、双协议端口转发，完整 ID 删除，重复检测。
- 自动复用正在运行的 firewalld 或 UFW；其他合适环境使用 nftables。两者同时启用时报告冲突。
- 支持 apt-get、dnf、yum、apk、pacman、zypper 安装缺失的软件包；安装前会询问。
- nftables 原子校验和应用，自有表 `ip lnm_forward`；不清空整个规则集。
- systemd/OpenRC 开机恢复；firewalld 同时写入运行时和永久配置。
- UFW 使用受标记的 `before.rules` NAT/转发规则和 `before.init` 钩子；独立 NAT 链支持重载、删除与停止清理，不改变默认转发策略。
- UFW 应用前通过 `iptables-restore --test --noflush` 校验；加载失败恢复 `before.rules`、`before.init`、`sysctl.conf` 并尝试重新加载原配置。
- 操作前备份、诊断；状态位于 `/etc/linux-network-manager`。

## 支持边界

需要 Bash 4+、root、CAP_NET_ADMIN 和支持相应 NAT 功能的 Linux 内核。发行版包管理器支持不代表在所有版本上完成了实机验证。Alpine 默认 shell 不是 Bash，需要先安装 Bash。

未由 UFW/firewalld 管理的已有 iptables 规则不会被自动接管，不替换防火墙体系。Docker、VPN 等存在时应先检查诊断结果。多个 nftables 基础链共存时，其他链的 DROP 仍会阻止流量，本脚本不会绕过它们。不要让其他管理工具清空 `lnm_forward` 表；若手动重载 nftables 后该表消失，可运行 `sudo /usr/local/sbin/linux-network-manager --restore`。

firewalld 模式需要明确选择入口区域，并沿用既有出口 NAT/回程路由；不会为整个区域自动开启 masquerade。nftables 和 UFW 模式可选择每条规则的源 NAT。源 NAT 会隐藏原始客户端 IP。

UFW 的转发放行按 DNAT 连接及原始入口端口精确匹配；不把整个 FORWARD 默认策略改成 ACCEPT，也不额外开放目标端口的普通路由流量。规则属于框架扩展，查看菜单或 `ufw show raw`；`ufw status` 不显示自定义规则。已有 `before.init` 必须使用 `/bin/sh`、`/bin/bash` 或 `/usr/bin/env bash`，脚本会保留原内容。不要占用专用链名 `lnm-pre` 和 `lnm-post`，也不要删除 `# BEGIN/END LNM` 管理标记。最后一条规则删除后保留无害的清理钩子和 IPv4 转发设置。

UFW 按官方框架的 [before.rules 与 before.init 扩展机制](https://manpages.ubuntu.com/manpages/focal/man8/ufw-framework.8.html) 集成，无需关闭或替换 UFW。

入口匹配所有本机目的地址；当前不支持来源限制、端口段、IPv6 转发、本机 OUTPUT 转发或回环 NAT。已有其他 NAT 规则的相同入口可能冲突，应先检查。端口转发不会自动修改云安全组或目标服务器配置。

禁用 IPv6 会影响 IPv6 SSH 和接口地址。重新启用只恢复内核开关，不保证恢复静态地址、DHCPv6、SLAAC 和默认路由；可能需要由网络管理器重新配置。内核启动参数 `ipv6.disable=1` 无法由该菜单解除。脚本不修改 GRUB 或自动重启。若存在 UFW 的 `sysctl.conf`，同步写入独立管理块，避免 UFW 重载覆盖开关；不修改 UFW 自身的 `IPV6` 防火墙选项。启用时会提示 `IPV6=no` 的情况。

规则应用失败时 nftables 保持原事务前规则；firewalld 会尝试回滚；UFW 恢复本次涉及的配置并重新加载。备份用于人工排查，脚本不自动恢复整个系统防火墙。进程被强制终止或文件系统写入失败时，运行时与状态文件仍可能不一致，需要对照诊断与备份恢复。删除最后一条规则不会关闭系统 IPv4 转发，避免影响其他软件。

## 文件与卸载

先用菜单删除所有本脚本规则，再移除对应 systemd/OpenRC 服务、`/usr/local/sbin/linux-network-manager` 和 `/etc/linux-network-manager`。UFW 环境可在确认 NAT 链已清理后，删除 `before.init` 和 `sysctl.conf` 内相应的 LNM 管理块。按实际网络需求处理两个 `90-lnm-*.conf` sysctl 文件。不要直接恢复整个防火墙备份覆盖后续其他配置。

## 验证情况

在 Windows 的 Git Bash 中完成 Bash 语法检查、输入校验测试，以及 UFW 配置生成幂等性、原配置保留、末条删除、钩子启动/停止、预检失败和重载失败回滚的离线模拟测试。测试文件为 `test-network-validation.sh` 和 `test-network-ufw.sh`。防火墙/sysctl 调用使用模拟实现，未在真实 Linux 内核、UFW/firewalld/nftables 环境进行端到端测试。正式使用前应在可通过控制台恢复的测试服务器验证，并从另一台机器测试 TCP/UDP 以及重启后的规则恢复。
