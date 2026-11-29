#!/usr/bin/env bash
# Rootful Podman + firewalld >= 2.3. No UFW/iptables mixing.
set -Eeuo pipefail
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
BASE=/etc/podman-port-guard
SELF=/usr/local/sbin/podman-firewall
CONF=/etc/firewalld/firewalld.conf
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
confirm() { [[ ${YES:-0} == 1 ]] && return 0; local a; read -r -p "$* [y/N]：" a; [[ $a == y || $a == Y ]]; }
port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1>0 && 10#$1<65536)); }
zone() { [[ $1 =~ ^[A-Za-z0-9_-]+$ ]] && firewall-cmd --get-zones | tr ' ' '\n' | grep -Fxq -- "$1"; }
init() {
    [[ $EUID == 0 ]] || die '请使用 sudo bash podman-firewall.sh。'
    command -v python3 >/dev/null || die '需要 python3。'
    command -v flock >/dev/null || die '需要 util-linux/flock。'
    umask 077
    [[ ! -L $BASE ]] || die '拒绝使用符号链接状态目录。'
    mkdir -p "$BASE"; chmod 700 "$BASE"
    for f in grants.tsv applied.tsv lock; do [[ ! -L $BASE/$f ]] || die '状态文件不能是符号链接。'; done
    exec 9>"$BASE/lock"; flock -w 10 9 || die '另一个脚本正在运行。'
    touch "$BASE/grants.tsv" "$BASE/applied.tsv"
}
check() {
    command -v podman >/dev/null || die '请先使用菜单安装 Podman。'
    systemctl is-active --quiet firewalld || die '要求 firewalld 已运行；不会自动切换防火墙。'
    if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then die 'UFW 同时启用，请先解决冲突。'; fi
    [[ -f $CONF && ! -L $CONF ]] || die 'firewalld.conf 不存在或为符号链接。'
    grep -Eq '^FirewallBackend=nftables[[:space:]]*$' "$CONF" || die '只支持明确配置的 nftables 后端。'
    python3 -c 'import sys; v=tuple(map(int,sys.argv[1].split(".")[:2]));sys.exit(v<(2,3))' "$(firewall-cmd --version)" || die '需要 firewalld >= 2.3，不能静默降级防护。'
    [[ $(podman info --format '{{.Host.NetworkBackend}}') == netavark ]] || die '只支持 Netavark 网络后端。'
    # Native firewalld driver can bypass StrictForwardPorts. Fail closed.
    local driver
    driver=$(podman info --format json | python3 -c 'import json,sys;print(json.load(sys.stdin).get("host",{}).get("networkBackendInfo",{}).get("firewallDriver",""))')
    [[ $driver != firewalld && $driver != none ]] || die '不支持 firewalld/none 防火墙驱动，请使用 nftables 或 iptables。'
    if grep -RsE '^[[:space:]]*firewall_driver[[:space:]]*=[[:space:]]*"(firewalld|none)"' /etc/containers/containers.conf /etc/containers/containers.conf.d /root/.config/containers/containers.conf /root/.config/containers/containers.conf.d 2>/dev/null; then
        die '发现不兼容 firewall_driver 设置；不会覆盖用户容器配置。'
    fi
}
strict() { grep -Eq '^StrictForwardPorts=yes[[:space:]]*$' "$CONF"; }
effective() { nft list chain inet firewalld filter_FORWARD_dnat >/dev/null 2>&1; }
wait_effective() {
    local n
    for n in {1..15}; do
        if firewall-cmd --state >/dev/null 2>&1 && effective; then return 0; fi
        sleep 1
    done
    return 1
}
backup() {
    local d; d=$(mktemp -d "$BASE/backup.XXXXXXXX")
    cp -a /etc/firewalld "$d/firewalld"; cp -p "$BASE/grants.tsv" "$BASE/applied.tsv" "$d/"
    firewall-cmd --list-all-zones >"$d/runtime-zones.txt"
    firewall-cmd --permanent --list-all-zones >"$d/permanent-zones.txt"
    nft list ruleset >"$d/nftables.txt"
    printf '%s\n' "$d"
}
install_service() {
    [[ $(readlink -f "$0") == "$SELF" ]] || install -m 700 "$0" "$SELF"
    cat > /etc/systemd/system/podman-port-guard.service <<'EOF'
[Unit]
Description=Reconcile explicitly allowed Podman ports
After=firewalld.service network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/podman-firewall --sync
EOF
    cat > /etc/systemd/system/podman-port-guard.timer <<'EOF'
[Unit]
Description=Refresh Podman port grants and remove stale destinations
[Timer]
OnBootSec=15s
OnUnitActiveSec=15s
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload; systemctl enable --now podman-port-guard.timer >/dev/null
}
enable() {
    check
    if strict && effective; then install_service; sync_rules; echo '严格模式已生效，未重启 firewalld。'; return; fi
    printf '%s\n' '这会限制全机 rootful 容器的外部 DNAT，包括 Docker；已有手工 firewalld 放行不会被删除。' 
    printf '%s\n' '重启 firewalld 会恢复永久配置；请先持久化需要保留的临时规则，并准备控制台恢复。'
    confirm '启用容器默认阻断，并安装自动清理定时器？' || return 0
    local saved; saved=$(backup); echo "配置备份：$saved"
    sed -i '/^[[:space:]]*StrictForwardPorts=/d' "$CONF"
    printf '\nStrictForwardPorts=yes\n' >> "$CONF"
    if ! firewall-cmd --check-config || ! systemctl restart firewalld || ! wait_effective; then
        cp -p "$saved/firewalld/firewalld.conf" "$CONF"
        systemctl restart firewalld || echo '严重：回滚重启失败，请通过控制台恢复。' >&2
        die "启用失败，已尝试恢复配置：$saved"
    fi
    install_service
    echo '默认阻断已启用。容器请使用 bridge 网络，不要使用 -p/-P、host/macvlan/ipvlan 模式。'
    echo 'rootless 和宿主机服务不属于本脚本防护范围，外部验证必不可少。'
}
# Return the one IPv4 address of a running rootful bridge container. No eval.
container_address() {
    podman inspect "$1" | python3 -c '
import json,sys,ipaddress
c=json.load(sys.stdin)[0]
if not c.get("State",{}).get("Running"): sys.exit(2)
mode=c.get("HostConfig",{}).get("NetworkMode","")
if mode in ("host","none","pasta","slirp4netns") or mode.startswith("container:"): sys.exit(3)
nets=c.get("NetworkSettings",{}).get("Networks",{})
if len(nets)!=1: sys.exit(4)
name,n=next(iter(nets.items()));ip=ipaddress.IPv4Address(n.get("IPAddress",""))
if ip.is_loopback or ip.is_unspecified or ip.is_multicast: sys.exit(5)
print(name,ip)
'
}
validate_state() {
    python3 - "$BASE/grants.tsv" <<'PY'
import sys,re
seen=set()
for line in open(sys.argv[1]):
    parts=line.rstrip("\n").split("\t")
    if len(parts)!=5: sys.exit("Invalid grant fields")
    cid,z,h,p,c=parts
    if not re.fullmatch(r"[0-9a-f]{64}",cid) or not re.fullmatch(r"[A-Za-z0-9_-]+",z): sys.exit("Invalid ID/zone")
    if p not in ("tcp","udp") or not h.isdecimal() or not c.isdecimal() or not (0<int(h)<65536 and 0<int(c)<65536): sys.exit("Invalid port")
    key=(h,p)
    if key in seen: sys.exit("Duplicate host port")
    seen.add(key)
PY
}
spec() { printf 'port=%s:proto=%s:toport=%s:toaddr=%s' "$1" "$2" "$3" "$4"; }
remove_applied() {
    local z s failed=0
    while IFS=$'\t' read -r z s; do
        [[ -n $z && -n $s ]] || continue
        # Only exact rules recorded as created by this script are removed.
        if firewall-cmd --zone="$z" --query-forward-port="$s" >/dev/null 2>&1; then
            firewall-cmd --zone="$z" --remove-forward-port="$s" >/dev/null || failed=1
        fi
    done < "$BASE/applied.tsv"
    ((failed==0)) || return 1
    : > "$BASE/applied.tsv"
}
sync_rules() {
    check; strict && effective || die 'StrictForwardPorts 未生效，拒绝放行。'
    validate_state || die '状态文件验证失败。'
    local wanted cid z hp proto cp net ip s old
    wanted=$(mktemp "$BASE/wanted.XXXXXXXX")
    while IFS=$'\t' read -r cid z hp proto cp; do
        [[ -n $cid ]] || continue
        if ! read -r net ip < <(container_address "$cid" 2>/dev/null); then continue; fi
        [[ $(podman network inspect "$net" --format '{{.Driver}}') == bridge ]] || continue
        s=$(spec "$hp" "$proto" "$cp" "$ip")
        printf '%s\t%s\n' "$z" "$s" >> "$wanted"
    done < "$BASE/grants.tsv"
    # Remove stale rules first, including after stop/recreate/change of address.
    while IFS=$'\t' read -r z s; do
        [[ -n $z && -n $s ]] || continue
        if ! grep -Fxq -- "$z"$'\t'"$s" "$wanted"; then
            if firewall-cmd --zone="$z" --query-forward-port="$s" >/dev/null 2>&1; then
                firewall-cmd --zone="$z" --remove-forward-port="$s" >/dev/null || { rm -f "$wanted"; return 1; }
            fi
        fi
    done < "$BASE/applied.tsv"
    local result failed=0
    old=$(mktemp "$BASE/applied.XXXXXXXX"); cp "$BASE/applied.tsv" "$old"
    result=$(mktemp "$BASE/result.XXXXXXXX")
    while IFS=$'\t' read -r z s; do
        [[ -n $z && -n $s ]] || continue
        if firewall-cmd --zone="$z" --query-forward-port="$s" >/dev/null 2>&1; then
            grep -Fxq -- "$z"$'\t'"$s" "$old" || { echo "跳过外部同名规则：$z $s" >&2; failed=1; continue; }
        else
            # Do not replace someone else's different destination for the same host port.
            hp=${s#port=}; hp=${hp%%:*}; proto=${s#*:proto=}; proto=${proto%%:*}
            if firewall-cmd --zone="$z" --list-forward-ports | tr ' ' '\n' | grep -Eq "^port=$hp:proto=$proto:"; then echo "冲突，跳过：$s" >&2; failed=1; continue; fi
            firewall-cmd --zone="$z" --add-forward-port="$s" >/dev/null || { rm -f "$wanted" "$old" "$result"; return 1; }
            # Checkpoint ownership immediately, so later failures cannot orphan a new rule.
            printf '%s\t%s\n' "$z" "$s" >> "$BASE/applied.tsv"
        fi
        printf '%s\t%s\n' "$z" "$s" >> "$result"
    done < "$wanted"
    mv "$result" "$BASE/applied.tsv"
    rm -f "$wanted" "$old"
    return "$failed"
}
allow() {
    check; strict && effective || die '请先启用默认阻断。'
    local name z hp cp proto cid net ip target
    podman ps --format 'table {{.ID}}\t{{.Names}}\t{{.Status}}'
    read -r -p '容器名称或 ID：' name
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die '容器名称无效。'
    cid=$(podman inspect --format '{{.Id}}' "$name")
    read -r net ip < <(container_address "$cid") || die '要求运行中的单网桥 IPv4 容器。'
    [[ $(podman network inspect "$net" --format '{{.Driver}}') == bridge ]] || die '只支持 bridge 网络。'
    firewall-cmd --get-active-zones
    read -r -p '外部入口区域 [public]：' z; z=${z:-public}; zone "$z" || die '区域无效。'
    target=$(firewall-cmd --permanent --zone="$z" --get-target) || die '无法读取入口区域目标，拒绝继续。'
    [[ $target != ACCEPT ]] || die '不能使用 trusted/ACCEPT 入口区域。'
    read -r -p '宿主机端口：' hp; port "$hp" || die '端口无效。'; hp=$((10#$hp))
    read -r -p '容器服务端口：' cp; port "$cp" || die '端口无效。'; cp=$((10#$cp))
    read -r -p '协议 tcp/udp [tcp]：' proto; proto=${proto:-tcp}; [[ $proto == tcp || $proto == udp ]] || die '协议无效。'
    validate_state || die '已有状态损坏。'
    if cut -f3,4 "$BASE/grants.tsv" | grep -Fxq -- "$hp"$'\t'"$proto"; then die '宿主机端口已有授权，请先撤销。'; fi
    confirm "允许 $z 的 $proto/$hp -> $name ($ip):$cp？" || return 0
    echo "备份：$(backup)"
    printf '%s\t%s\t%s\t%s\t%s\n' "$cid" "$z" "$hp" "$proto" "$cp" >> "$BASE/grants.tsv"
    sync_rules
    echo '已记录授权并尝试应用。请通过状态菜单和外部连接验证；未改变宿主机 INPUT 放行。'
}
revoke() {
    check; cat -n "$BASE/grants.tsv"
    local hp proto tmp
    read -r -p '撤销的宿主机端口：' hp; port "$hp" || die '端口无效。'; hp=$((10#$hp))
    read -r -p '协议 tcp/udp [tcp]：' proto; proto=${proto:-tcp}; [[ $proto == tcp || $proto == udp ]] || die '协议无效。'
    confirm "撤销 $proto/$hp？已有连接可能保持到断开。" || return 0
    echo "备份：$(backup)"; tmp=$(mktemp "$BASE/grants.XXXXXXXX")
    awk -F '\t' -v h="$hp" -v p="$proto" '!($3==h && $4==p)' "$BASE/grants.tsv" > "$tmp"
    mv "$tmp" "$BASE/grants.tsv"; sync_rules
}
status() {
    check
    echo "Podman $(podman --version); firewalld $(firewall-cmd --version)"
    grep '^StrictForwardPorts=' "$CONF" || true
    if effective; then echo '内核严格转发链：存在'; else echo '内核严格转发链：未发现'; fi
    echo '授权（完整容器ID / 区域 / 宿主端口 / 协议 / 容器端口）：'; cat "$BASE/grants.tsv"
    echo '本脚本实际管理的运行时规则：'; cat "$BASE/applied.tsv"
    podman ps --format 'table {{.ID}}\t{{.Names}}\t{{.Ports}}'
    firewall-cmd --get-active-zones
    echo 'rootless、host/macvlan/ipvlan、容器直接路由、现有外部规则不在保证范围；必须从另一台机器测试。'
}
install_podman() {
    command -v dnf >/dev/null || die '自动安装仅支持 dnf；其他系统请自行安装 Podman。'
    confirm '使用当前系统软件源安装 Podman？' || return 0
    dnf install -y podman
}
run_action() {
    local result
    set +e
    (set -e; flock -w 10 9; "$@")
    result=$?
    flock -u 9
    set -e
    if ((result!=0)); then echo "操作未完成（退出码 $result），请查看上方错误。"; fi
}
main() {
    init
    case ${1:-} in
        --sync) sync_rules; return;;
        --enable) enable; return;;
        --status) status; return;;
        '') ;;
        *) die '用法：podman-firewall.sh [--enable|--sync|--status]';;
    esac
    local choice
    # Do not hold the lock while the menu waits for keyboard input.
    flock -u 9
    while true; do
        printf '\nPodman 端口防护\n1. 安装 Podman\n2. 启用容器默认阻断\n3. 放行容器服务端口\n4. 撤销端口授权\n5. 状态与诊断\n6. 立即同步授权\n0. 退出\n'
        read -r -p '请选择：' choice || break
        case $choice in
            1) run_action install_podman;;
            2) run_action enable;;
            3) run_action allow;;
            4) run_action revoke;;
            5) run_action status;;
            6) run_action sync_rules;;
            0) break;;
            *) echo '无效选项。';;
        esac
    done
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
