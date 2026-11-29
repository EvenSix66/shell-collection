#!/usr/bin/env bash
# Linux network manager. Requires Bash 4+, root, and host network privileges.
set -Eeuo pipefail
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
BASE=/etc/linux-network-manager
STATE=$BASE/rules.tsv
SELF=/usr/local/sbin/linux-network-manager
TABLE=lnm_forward
BACKEND=''
UFW_DIR=/etc/ufw
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }
ask() { read -r -p "$1" "$2" || return 1; }
confirm() { local answer; ask "$1 [y/N]：" answer; [[ $answer == y || $answer == Y ]]; }
has() { command -v "$1" >/dev/null 2>&1; }
active() {
    if has systemctl && [[ -d /run/systemd/system ]]; then systemctl is-active --quiet "$1";
    elif has rc-service; then rc-service "$1" status >/dev/null 2>&1;
    else return 1; fi
}
root_check() { [[ $EUID == 0 ]] || die '请使用 sudo bash linux-network-manager.sh 或 root 运行。'; }
init() {
    root_check
    [[ ${BASH_VERSINFO[0]} -ge 4 ]] || die '需要 Bash 4 或更新版本。'
    [[ -r /etc/os-release ]] || die '找不到 /etc/os-release。'
    . /etc/os-release
    umask 077
    mkdir -p "$BASE"
    has flock || install_packages util-linux
    exec 9>"$BASE/lock"
    flock -n 9 || die '另一个脚本实例正在运行。'
    touch "$STATE"
}
install_packages() {
    info "需要安装软件包：$*（使用系统已配置的软件源）"
    confirm '是否安装？' || die '已取消安装。'
    if has apt-get; then apt-get update && apt-get install -y "$@";
    elif has dnf; then dnf install -y "$@";
    elif has yum; then yum install -y "$@";
    elif has apk; then apk add "$@";
    elif has pacman; then pacman -S --needed "$@";
    elif has zypper; then zypper --non-interactive install "$@";
    else die '未识别包管理器，请手动安装依赖。'; fi
}
detect() {
    local firewalld_active=no ufw_active=no
    if has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then firewalld_active=yes; fi
    if has ufw && ufw status 2>/dev/null | grep -q '^Status: active$'; then ufw_active=yes; fi
    [[ $firewalld_active != yes || $ufw_active != yes ]] || die 'firewalld 和 UFW 同时启用，请先解决管理冲突。'
    if [[ $firewalld_active == yes ]]; then BACKEND=firewalld;
    elif [[ $ufw_active == yes ]]; then BACKEND=ufw;
    else
        # Existing iptables forwarding policies can defeat an independent nft chain.
        if has iptables-save && iptables-save 2>/dev/null | grep -Eq '^(-A |:FORWARD DROP)'; then
            die '检测到现有 iptables 规则（可能由 Docker/VPN 管理）。请先明确规则管理方式；脚本不会混用或替换它们。'
        fi
        BACKEND=nftables
    fi
    if [[ -f $BASE/backend ]]; then
        [[ $(cat "$BASE/backend") == "$BACKEND" ]] || die '防火墙后端与之前不同，请先恢复原后端并删除旧规则。'
    fi
}
ensure_backend() {
    detect
    if [[ $BACKEND == nftables ]]; then
        has nft || install_packages nftables
        nft list tables >/dev/null || die '没有 nftables 内核支持或 CAP_NET_ADMIN 权限。'
        [[ -d /run/systemd/system ]] || has rc-service || die '持久化仅支持 systemd 或 OpenRC。'
    elif [[ $BACKEND == ufw ]]; then
        has iptables-restore || install_packages iptables
        [[ -f $UFW_DIR/before.rules && ! -L $UFW_DIR/before.rules ]] || die '缺少常规 UFW before.rules 文件。'
        iptables-restore --help 2>&1 | grep -q -- '--test' || die 'iptables-restore 不支持 --test，请升级发行版软件包。'
        if ! grep -q '^# BEGIN LNM NAT$' "$UFW_DIR/before.rules"; then
            local chain
            for chain in lnm-pre lnm-post; do
                if iptables -w -t nat -S "$chain" >/dev/null 2>&1; then
                    die "保留链名 $chain 已被其他配置占用，未修改规则。"
                fi
            done
        fi
    fi
    printf '%s\n' "$BACKEND" > "$BASE/backend"
}
ipv4_check() {
    local addr=$1 octets part
    [[ $addr =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a octets <<< "$addr"
    for part in "${octets[@]}"; do [[ ${#part} -le 3 ]] && ((10#$part <= 255)) || return 1; done
}
validate_state() {
    local source=$1 id proto lp target rp zone nat extra seen='|'
    awk -F '\t' 'NF && NF!=7 {bad=1} END {exit bad}' "$source" || return 1
    while IFS=$'\t' read -r id proto lp target rp zone nat extra; do
        [[ -n $id ]] || continue
        [[ $id =~ ^[a-zA-Z0-9_-]+$ && ( $proto == tcp || $proto == udp ) && -z $extra ]] || return 1
        port_check "$lp" && port_check "$rp" && ipv4_check "$target" || return 1
        [[ $zone =~ ^[a-zA-Z0-9_-]+$ && ( $nat == yes || $nat == no || $nat == existing ) ]] || return 1
        [[ $seen != *"|$proto/$lp|"* ]] || return 1
        seen+="$proto/$lp|"
    done < "$source"
}
port_check() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
zone_check() { [[ $1 =~ ^[a-zA-Z0-9_-]+$ ]] && firewall-cmd --get-zones | tr ' ' '\n' | grep -Fxq "$1"; }
backup() {
    local dest
    dest=$(mktemp -d "$BASE/backup.XXXXXXXX")
    cp -a "$STATE" "$dest/rules.tsv"
    [[ ! -f /etc/sysctl.d/90-lnm-ipv6.conf ]] || cp -a /etc/sysctl.d/90-lnm-ipv6.conf "$dest/"
    if [[ $BACKEND == ufw ]]; then
        cp -a "$UFW_DIR" "$dest/ufw"
        ufw status verbose > "$dest/ufw-status.txt"
    elif [[ $BACKEND == firewalld ]]; then firewall-cmd --list-all-zones > "$dest/firewalld.txt";
    elif has nft; then nft list ruleset > "$dest/nftables.txt"; fi
    info "备份：$dest"
}
forward_enable() {
    # Keep this setting while rules are absent: other software may also need forwarding.
    printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/90-lnm-forward.conf
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
}
fw_spec() { printf 'port=%s:proto=%s:toaddr=%s:toport=%s' "$1" "$2" "$3" "$4"; }
fw_change() {
    local action=$1 zone=$2 spec=$3 inverse
    inverse=remove; [[ $action != remove ]] || inverse=add
    firewall-cmd --permanent --zone="$zone" "--$action-forward-port=$spec" >/dev/null || return 1
    if ! firewall-cmd --zone="$zone" "--$action-forward-port=$spec" >/dev/null; then
        firewall-cmd --permanent --zone="$zone" "--$inverse-forward-port=$spec" >/dev/null || true
        return 1
    fi
}
# UFW documents before.rules as its supported extension point for NAT/filter.
# Keep every unmanaged byte/line; insert filtering into the existing filter table.
ufw_render() {
    local source=$1 original=$2 output=$3 clean natfile filterfile id proto lp target rp zone nat
    validate_state "$source" || return 1
    clean=$(mktemp "$BASE/ufw-clean.XXXXXXXX")
    natfile=$(mktemp "$BASE/ufw-nat.XXXXXXXX")
    filterfile=$(mktemp "$BASE/ufw-filter.XXXXXXXX")
    if ! awk '
        /^# BEGIN LNM (NAT|FILTER)$/ { if (block) exit 2; block=$4; next }
        /^# END LNM (NAT|FILTER)$/ { if (!block || block!=$4) exit 2; block=""; next }
        !block {print}
        END {if (block) exit 2}
    ' "$original" > "$clean"; then
        rm -f "$clean" "$natfile" "$filterfile"; return 1
    fi
    if ! awk '/^\*filter[[:space:]]*$/ {n++} /^:ufw-before-forward / {c++} END {exit !(n==1 && c==1)}' "$clean"; then
        info 'UFW 文件结构异常：要求一个 filter 表和 ufw-before-forward 链。' >&2
        rm -f "$clean" "$natfile" "$filterfile"; return 1
    fi
    if [[ -s $source ]]; then
        printf '# BEGIN LNM NAT\n*nat\n:lnm-pre - [0:0]\n:lnm-post - [0:0]\n-F lnm-pre\n-F lnm-post\n' > "$natfile"
        printf '# BEGIN LNM FILTER\n' > "$filterfile"
        while IFS=$'\t' read -r id proto lp target rp zone nat; do
            [[ -n $id ]] || continue
            printf -- '-A lnm-pre -m addrtype --dst-type LOCAL -p %s --dport %s -m comment --comment lnm-%s -j DNAT --to-destination %s:%s\n' "$proto" "$lp" "$id" "$target" "$rp" >> "$natfile"
            if [[ $nat == yes ]]; then
                printf -- '-A lnm-post -p %s -d %s --dport %s -m conntrack --ctstate DNAT --ctorigdstport %s -m comment --comment lnm-%s -j MASQUERADE\n' "$proto" "$target" "$rp" "$lp" "$id" >> "$natfile"
            fi
            printf -- '-A ufw-before-forward -p %s -d %s --dport %s -m conntrack --ctstate DNAT --ctorigdstport %s -m comment --comment lnm-%s -j ACCEPT\n' "$proto" "$target" "$rp" "$lp" "$id" >> "$filterfile"
        done < "$source"
        printf 'COMMIT\n# END LNM NAT\n' >> "$natfile"
        printf '# END LNM FILTER\n' >> "$filterfile"
    fi
    cat "$natfile" > "$output"
    # Place managed rules before existing forward denies, after chain declarations.
    awk -v additions="$filterfile" '
        /^\*filter[[:space:]]*$/ {inside=1}
        inside && !inserted && (/^-A / || /^COMMIT[[:space:]]*$/) {
            while ((getline line < additions)>0) print line
            close(additions); inserted=1
        }
        {print}
    ' "$clean" >> "$output"
    rm -f "$clean" "$natfile" "$filterfile"
}
ufw_strip_block() {
    local label=$1 input=$2
    awk -v begin="# BEGIN LNM $label" -v end="# END LNM $label" '
        $0==begin {if (block) exit 2; block=1; next}
        $0==end {if (!block) exit 2; block=0; next}
        !block {print}
        END {if (block) exit 2}
    ' "$input"
}
ufw_hook_render() {
    local original=$1 source=$2 output=$3
    local first='#!/bin/sh'
    if [[ -f $original ]]; then
        IFS= read -r first < "$original" || true
        [[ $first == '#!/bin/sh' || $first == '#!/bin/bash' || $first == '#!/usr/bin/env bash' ]] || {
            info '现有 before.init 需要使用 /bin/sh 或 Bash；保留文件并停止。' >&2; return 1;
        }
    fi
    printf '%s\n# BEGIN LNM HOOK\n' "$first" > "$output"
    if [[ -s $source ]]; then
        cat >> "$output" <<'EOF'
# Private NAT chains: idempotent across UFW start/reload, removed on stop.
(
    set -e
    case "${1:-}" in
        start)
            for chain in lnm-pre lnm-post; do
                iptables -w -t nat -S "$chain" >/dev/null 2>&1 || iptables -w -t nat -N "$chain"
            done
            iptables -w -t nat -C PREROUTING -j lnm-pre 2>/dev/null || iptables -w -t nat -I PREROUTING 1 -j lnm-pre
            iptables -w -t nat -C POSTROUTING -j lnm-post 2>/dev/null || iptables -w -t nat -I POSTROUTING 1 -j lnm-post
            ;;
        stop|flush-all)
            while iptables -w -t nat -C PREROUTING -j lnm-pre 2>/dev/null; do iptables -w -t nat -D PREROUTING -j lnm-pre; done
            while iptables -w -t nat -C POSTROUTING -j lnm-post 2>/dev/null; do iptables -w -t nat -D POSTROUTING -j lnm-post; done
            for chain in lnm-pre lnm-post; do
                if iptables -w -t nat -S "$chain" >/dev/null 2>&1; then
                    iptables -w -t nat -F "$chain"
                    iptables -w -t nat -X "$chain"
                fi
            done
            ;;
    esac
) || exit $?
EOF
    else
        # Keep cleanup on the last deletion and later reloads, but create no chains.
        cat >> "$output" <<'EOF'
(
    set -e
    for pair in 'PREROUTING lnm-pre' 'POSTROUTING lnm-post'; do
        set -- $pair
        while iptables -w -t nat -C "$1" -j "$2" 2>/dev/null; do iptables -w -t nat -D "$1" -j "$2"; done
        if iptables -w -t nat -S "$2" >/dev/null 2>&1; then
            iptables -w -t nat -F "$2"; iptables -w -t nat -X "$2"
        fi
    done
) || exit $?
EOF
    fi
    printf '# END LNM HOOK\n' >> "$output"
    if [[ -f $original ]]; then
        ufw_strip_block HOOK "$original" | sed '1{/^#!/d;}' >> "$output" || return 1
    fi
}
ufw_apply() {
    local source=$1 work file old_forward
    work=$(mktemp -d "$BASE/ufw-transaction.XXXXXXXX")
    old_forward=$(sysctl -n net.ipv4.ip_forward) || return 1
    for file in before.rules before.init sysctl.conf; do
        [[ ! -L $UFW_DIR/$file ]] || { info "拒绝覆盖符号链接：$UFW_DIR/$file" >&2; return 1; }
        if [[ -f $UFW_DIR/$file ]]; then cp -p "$UFW_DIR/$file" "$work/$file.saved" || return 1; fi
    done
    if ! ufw_render "$source" "$UFW_DIR/before.rules" "$work/before.rules" ||
       ! ufw_hook_render "$UFW_DIR/before.init" "$source" "$work/before.init" ||
       ! bash -n "$work/before.init" ||
       ! iptables-restore --test --noflush < "$work/before.rules"; then
        info "UFW 预检失败，未修改配置；事务目录：$work" >&2; return 1
    fi
    if [[ -f $UFW_DIR/sysctl.conf ]]; then
        ufw_strip_block FORWARD "$UFW_DIR/sysctl.conf" > "$work/sysctl.conf" || return 1
    else : > "$work/sysctl.conf"; fi
    printf '\n# BEGIN LNM FORWARD\nnet/ipv4/ip_forward=1\n# END LNM FORWARD\n' >> "$work/sysctl.conf"
    # Save files in the same filesystem, then rename. UFW reload activates them together.
    local failed=no
    for file in before.rules before.init sysctl.conf; do
        if [[ -f $work/$file.saved ]]; then
            chmod --reference="$work/$file.saved" "$work/$file" || failed=yes
            chown --reference="$work/$file.saved" "$work/$file" || failed=yes
        fi
        [[ $file != before.init ]] || chmod u+x "$work/$file" || failed=yes
        cp -p "$work/$file" "$UFW_DIR/.lnm-$file" && mv "$UFW_DIR/.lnm-$file" "$UFW_DIR/$file" || { failed=yes; break; }
    done
    if [[ $failed == no ]] && ufw reload && sysctl -w net.ipv4.ip_forward=1 >/dev/null; then
        info "UFW 已加载；事务备份：$work"; return 0
    fi
    # First remove any newly installed hooks, then restore original configuration.
    bash "$work/before.init" stop || true
    for file in before.rules before.init sysctl.conf; do
        if [[ -f $work/$file.saved ]]; then cp -p "$work/$file.saved" "$UFW_DIR/$file" || true;
        else rm -f "$UFW_DIR/$file"; fi
    done
    if ! ufw reload; then info "严重：UFW 回滚加载失败，备份：$work" >&2; fi
    sysctl -w "net.ipv4.ip_forward=$old_forward" >/dev/null || true
    return 1
}
nft_apply() {
    local source=$1 batch id proto lp target rp zone nat
    validate_state "$source" || return 1
    batch=$(mktemp "$BASE/nft.XXXXXXXX")
    {
        if nft list table ip "$TABLE" >/dev/null 2>&1; then printf 'delete table ip %s\n' "$TABLE"; fi
        printf 'table ip %s {\n' "$TABLE"
        printf 'chain prerouting { type nat hook prerouting priority dstnat; policy accept;\n'
        while IFS=$'\t' read -r id proto lp target rp zone nat; do
            [[ -n $id ]] || continue
            printf 'fib daddr type local %s dport %s counter dnat to %s:%s comment "lnm-%s"\n' "$proto" "$lp" "$target" "$rp" "$id"
        done < "$source"
        printf '}\nchain postrouting { type nat hook postrouting priority srcnat; policy accept;\n'
        while IFS=$'\t' read -r id proto lp target rp zone nat; do
            [[ -n $id && $nat == yes ]] || continue
            printf 'ct status dnat ct original proto-dst %s ip daddr %s %s dport %s counter masquerade comment "lnm-%s"\n' "$lp" "$target" "$proto" "$rp" "$id"
        done < "$source"
        printf '}\nchain forward { type filter hook forward priority filter; policy accept;\n'
        while IFS=$'\t' read -r id proto lp target rp zone nat; do
            [[ -n $id ]] || continue
            printf 'ct status dnat ct original proto-dst %s ip daddr %s %s dport %s counter accept comment "lnm-%s"\n' "$lp" "$target" "$proto" "$rp" "$id"
        done < "$source"
        printf 'ct state established,related counter accept\n}\n}\n'
    } > "$batch"
    if nft -c -f "$batch" && nft -f "$batch"; then rm -f "$batch"; else rm -f "$batch"; return 1; fi
}
persist() {
    [[ $BACKEND == nftables ]] || return 0
    [[ $(readlink -f "$0") == "$SELF" ]] || install -m 700 "$0" "$SELF"
    if [[ -d /run/systemd/system ]]; then
        cat > /etc/systemd/system/linux-network-manager.service <<'EOF'
[Unit]
Description=Restore Linux Network Manager port forwarding
After=network-pre.target nftables.service firewalld.service ufw.service
Before=network.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/linux-network-manager --restore
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable linux-network-manager.service >/dev/null
    else
        cat > /etc/init.d/linux-network-manager <<'EOF'
#!/sbin/openrc-run
description="Restore Linux Network Manager forwarding"
depend() { after nftables firewall; need localmount; }
start() { /usr/local/sbin/linux-network-manager --restore; }
EOF
        chmod 700 /etc/init.d/linux-network-manager
        rc-update add linux-network-manager default
    fi
}
list_rules() {
    printf '\nID\t协议\t入口端口\t目标IP\t目标端口\t区域\t源NAT\n'
    cat "$STATE"
    [[ -s $STATE ]] || info '暂无本脚本管理的规则。'
    info '这里只列出本脚本管理的 IPv4 规则，不代表系统全部规则。'
}
add_rule() {
    ensure_backend
    local proto lp target rp zone='-' nat id tmp spec p existing
    ask '协议 tcp / udp / both [tcp]：' proto; proto=${proto:-tcp}
    [[ $proto == tcp || $proto == udp || $proto == both ]] || die '协议无效。'
    ask '本机入口端口：' lp; port_check "$lp" || die '端口必须为 1–65535。'; lp=$((10#$lp))
    ask '目标 IPv4 地址：' target; ipv4_check "$target" || die 'IPv4 地址无效。'
    local a b c d
    IFS=. read -r a b c d <<< "$target"
    printf -v target '%d.%d.%d.%d' "$((10#$a))" "$((10#$b))" "$((10#$c))" "$((10#$d))"
    ask '目标端口：' rp; port_check "$rp" || die '目标端口无效。'; rp=$((10#$rp))
    nat=yes
    if [[ $BACKEND == firewalld ]]; then
        firewall-cmd --get-active-zones
        ask '入口网卡所在区域（必须明确填写）：' zone; zone_check "$zone" || die '区域无效。'
        info 'firewalld 模式使用现有区域的 NAT 策略；脚本不会全局开启 masquerade。'
        info '若目标没有经本机返回的路由，请先为相应出口区域配置 masquerade。'
        nat=existing
    else
        info '源 NAT 可保证常见跨服务器回程，但目标将看到转发服务器的 IP。'
        confirm '启用这条规则的源 NAT？' || nat=no
        info '规则作用于所有入口接口和本机目的地址；请确认云安全组和现有防火墙允许此端口。'
    fi
    local -a protocols
    protocols=("$proto"); [[ $proto != both ]] || protocols=(tcp udp)
    for p in "${protocols[@]}"; do
        if awk -F '\t' -v p="$p" -v l="$lp" '$2==p && $3==l {found=1} END {exit !found}' "$STATE"; then die "已存在 $p/$lp，请先删除旧规则。"; fi
        if [[ $BACKEND == firewalld ]]; then
            existing=$(firewall-cmd --zone="$zone" --list-forward-ports; firewall-cmd --permanent --zone="$zone" --list-forward-ports)
            if tr ' ' '\n' <<< "$existing" | grep -Eq "^port=$lp:proto=$p:"; then die '同区域已存在对应端口的外部规则。'; fi
        fi
    done
    confirm "添加 $proto/$lp -> $target:$rp（后端 $BACKEND）？" || return 0
    backup
    persist
    if [[ $BACKEND != ufw ]]; then forward_enable; fi
    tmp=$(mktemp "$BASE/state.XXXXXXXX"); cp "$STATE" "$tmp"
    local -a added=()
    for p in "${protocols[@]}"; do
        id="$(date +%s)-$p-$lp"
        if [[ $BACKEND == firewalld ]]; then
            spec=$(fw_spec "$lp" "$p" "$target" "$rp")
            if ! fw_change add "$zone" "$spec"; then
                for spec in "${added[@]}"; do fw_change remove "$zone" "$spec" || true; done
                rm -f "$tmp"; die '添加失败，已尝试回滚本次新增规则。'
            fi
            added+=("$spec")
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$p" "$lp" "$target" "$rp" "$zone" "$nat" >> "$tmp"
    done
    if [[ $BACKEND == nftables ]] && ! nft_apply "$tmp"; then rm -f "$tmp"; die 'nft 原子事务失败，原规则保持不变。'; fi
    if [[ $BACKEND == ufw ]] && ! ufw_apply "$tmp"; then rm -f "$tmp"; die 'UFW 应用失败，已尝试恢复原配置。'; fi
    mv "$tmp" "$STATE"
    info '规则已添加并持久化。尚未从外部验证端到端连通性。'
}
remove_rule() {
    ensure_backend; list_rules
    local chosen line id proto lp target rp zone nat tmp
    ask '要删除的完整 ID：' chosen
    line=$(awk -F '\t' -v id="$chosen" '$1==id' "$STATE")
    [[ -n $line ]] || die '未找到规则。'
    IFS=$'\t' read -r id proto lp target rp zone nat <<< "$line"
    confirm "删除 $id？" || return 0
    backup
    tmp=$(mktemp "$BASE/state.XXXXXXXX")
    awk -F '\t' -v id="$chosen" '$1!=id' "$STATE" > "$tmp"
    if [[ $BACKEND == firewalld ]]; then
        if ! fw_change remove "$zone" "$(fw_spec "$lp" "$proto" "$target" "$rp")"; then rm -f "$tmp"; die '删除失败，请检查运行时和永久规则。'; fi
    elif [[ $BACKEND == ufw ]]; then
        if ! ufw_apply "$tmp"; then rm -f "$tmp"; die 'UFW 删除失败，已尝试恢复原配置。'; fi
    elif ! nft_apply "$tmp"; then rm -f "$tmp"; die '删除事务失败。'; fi
    mv "$tmp" "$STATE"
    info '规则已删除。已有连接可能持续到连接跟踪超时；未关闭系统转发。'
}
ipv6_status() {
    info 'IPv6 内核开关（0=启用，1=禁用）：'
    if [[ -d /proc/sys/net/ipv6/conf ]]; then
        local file
        for file in /proc/sys/net/ipv6/conf/*/disable_ipv6; do printf '%s = %s\n' "${file#/proc/sys/}" "$(cat "$file")"; done
    else info '内核 IPv6 接口不可用，可能由启动参数或内核模块禁用。'; fi
    [[ ! -f /etc/sysctl.d/90-lnm-ipv6.conf ]] || cat /etc/sysctl.d/90-lnm-ipv6.conf
}
ipv6_set() {
    local value=$1 file key snapshot tmp ufw_tmp=''
    [[ -d /proc/sys/net/ipv6/conf ]] || die 'IPv6 内核接口不可用，不能通过 sysctl 启用；请检查 ipv6.disable 启动参数。'
    info '此项控制整机 IPv6，与 IPv4 端口转发独立。禁用会移除接口 IPv6 地址；重新启用不保证立即恢复原地址或默认路由。'
    info '如果当前 SSH 使用 IPv6，禁用后会断开连接。启用内核开关也不会自动申请公网 IPv6。'
    confirm "将所有接口的 disable_ipv6 设置为 $value，并持久化？" || return 0
    snapshot=$(mktemp -d "$BASE/ipv6-backup.XXXXXXXX")
    [[ ! -f /etc/sysctl.d/90-lnm-ipv6.conf ]] || cp /etc/sysctl.d/90-lnm-ipv6.conf "$snapshot/config"
    if [[ -f $UFW_DIR/sysctl.conf ]]; then
        [[ ! -L $UFW_DIR/sysctl.conf ]] || die '拒绝修改 UFW sysctl 符号链接。'
        cp -p "$UFW_DIR/sysctl.conf" "$snapshot/ufw-sysctl.conf"
        ufw_tmp=$(mktemp "$UFW_DIR/.lnm-ipv6.XXXXXXXX")
        ufw_strip_block IPV6 "$UFW_DIR/sysctl.conf" > "$ufw_tmp"
        printf '\n# BEGIN LNM IPV6\nnet/ipv6/conf/all/disable_ipv6=%s\nnet/ipv6/conf/default/disable_ipv6=%s\n# END LNM IPV6\n' "$value" "$value" >> "$ufw_tmp"
        chmod --reference="$UFW_DIR/sysctl.conf" "$ufw_tmp"
        chown --reference="$UFW_DIR/sysctl.conf" "$ufw_tmp"
    fi
    for file in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        key=${file#/proc/sys/}; printf '%s = %s\n' "$key" "$(cat "$file")"
    done > "$snapshot/runtime"
    tmp=$(mktemp "$BASE/ipv6.XXXXXXXX")
    printf 'net.ipv6.conf.all.disable_ipv6 = %s\nnet.ipv6.conf.default.disable_ipv6 = %s\n' "$value" "$value" > "$tmp"
    if ! sysctl -p "$tmp"; then
        sysctl -p "$snapshot/runtime" >/dev/null || true
        rm -f "$tmp"; [[ -z $ufw_tmp ]] || rm -f "$ufw_tmp"
        die "修改失败，已尝试恢复开关。备份：$snapshot"
    fi
    if ! install -m 600 "$tmp" /etc/sysctl.d/90-lnm-ipv6.conf ||
       { [[ -n $ufw_tmp ]] && ! mv "$ufw_tmp" "$UFW_DIR/sysctl.conf"; }; then
        if [[ -f $snapshot/config ]]; then cp "$snapshot/config" /etc/sysctl.d/90-lnm-ipv6.conf;
        else rm -f /etc/sysctl.d/90-lnm-ipv6.conf; fi
        if [[ -f $snapshot/ufw-sysctl.conf ]]; then cp -p "$snapshot/ufw-sysctl.conf" "$UFW_DIR/sysctl.conf"; fi
        sysctl -p "$snapshot/runtime" >/dev/null || true
        die "持久化失败，已尝试恢复开关和文件。备份：$snapshot"
    fi
    rm -f "$tmp"
    if [[ $value == 0 && -f /etc/default/ufw ]] && grep -Eq '^IPV6=("no"|no)' /etc/default/ufw; then
        info 'UFW 的 IPV6=no：内核 IPv6 已启用，但 UFW 未配置 IPv6 防护，请检查 /etc/default/ufw。'
    fi
    info "已设置；备份：$snapshot。网络管理器或更晚加载的 sysctl 配置仍可能覆盖设置。"
    ipv6_status
}
diagnose() {
    detect
    info "系统：${PRETTY_NAME:-$ID}；内核：$(uname -r)；后端：$BACKEND"
    sysctl net.ipv4.ip_forward
    has ip && { ip -brief address; ip route; } || true
    if [[ $BACKEND == ufw ]]; then ufw status verbose; ufw show raw;
    elif [[ $BACKEND == firewalld ]]; then firewall-cmd --get-active-zones; firewall-cmd --list-all-zones;
    elif has nft; then nft list ruleset; fi
    info '注意：其他过滤链的 DROP 仍可能阻止转发；本脚本的 ACCEPT 无法覆盖它们。'
    info '本机访问自己的入口端口不在当前支持范围内。外部测试还需核对云安全组、目标监听端口及回程路由。'
}
run_action() {
    local result
    set +e
    ( set -e; "$@" )
    result=$?
    set -e
    if ((result != 0)); then info '操作未完成，请检查上方错误。'; fi
    return 0
}
main() {
    init
    if [[ ${1:-} == --restore ]]; then
        [[ -f $BASE/backend ]] || exit 0
        detect
        [[ $BACKEND != nftables ]] || { forward_enable; nft_apply "$STATE"; }
        exit 0
    fi
    [[ $# == 0 ]] || die '用法：bash linux-network-manager.sh（交互菜单）'
    local choice
    while true; do
        printf '\nLinux 网络管理\n1. 查看 IPv4 转发规则\n2. 添加端口转发（自动检测与安装）\n3. 删除端口转发\n4. 环境与转发诊断\n5. 查看 IPv6 状态\n6. 启用整机 IPv6\n7. 禁用整机 IPv6\n0. 退出\n'
        ask '请选择：' choice || break
        case $choice in
            1) list_rules;;
            2) run_action add_rule;;
            3) run_action remove_rule;;
            4) run_action diagnose;;
            5) ipv6_status;;
            6) run_action ipv6_set 0;;
            7) run_action ipv6_set 1;;
            0) break;;
            *) info '无效选项。';;
        esac
    done
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
