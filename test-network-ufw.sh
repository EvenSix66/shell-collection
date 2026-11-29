#!/usr/bin/env bash
# Offline regression tests. All firewall/sysctl calls are mocked.
set -euo pipefail
source ./linux-network-manager.sh
BASE=$(mktemp -d)
trap 'rm -rf "$BASE"' EXIT
UFW_DIR=$BASE/ufw
mkdir -p "$UFW_DIR" "$BASE/bin"
STATE=$BASE/rules.tsv
cat > "$UFW_DIR/before.rules" <<'EOF'
# Existing administrator NAT
*nat
-A POSTROUTING -s 10.8.0.0/24 -j MASQUERADE
COMMIT
*filter
:ufw-before-input - [0:0]
:ufw-before-forward - [0:0]
-A ufw-before-input -p tcp --dport 22 -j ACCEPT
-A ufw-before-forward -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
-A ufw-before-forward -s 192.0.2.0/24 -j DROP
COMMIT
EOF
cp "$UFW_DIR/before.rules" "$BASE/original.rules"
printf '#!/bin/sh\n# administrator hook\nexit 0\n' > "$UFW_DIR/before.init"
printf '# administrator sysctl\nnet/ipv4/ip_forward=0\n' > "$UFW_DIR/sysctl.conf"
printf 'one\ttcp\t8080\t192.0.2.2\t80\t-\tyes\ntwo\tudp\t8080\t192.0.2.2\t80\t-\tno\n' > "$STATE"
ufw_render "$STATE" "$UFW_DIR/before.rules" "$BASE/render1"
ufw_render "$STATE" "$BASE/render1" "$BASE/render2"
cmp "$BASE/render1" "$BASE/render2"
[[ $(grep -c '^# BEGIN LNM NAT$' "$BASE/render1") == 1 ]]
[[ $(grep -c -- '-j DNAT' "$BASE/render1") == 2 ]]
[[ $(grep -c -- '-A lnm-post .*MASQUERADE' "$BASE/render1") == 1 ]]
grep -q -- '--ctstate DNAT --ctorigdstport 8080' "$BASE/render1"
grep -q -- '-m addrtype --dst-type LOCAL' "$BASE/render1"
awk '/LNM FILTER/ {a=NR} /-s 192.0.2.0\/24 -j DROP/ {b=NR} END {exit !(a<b)}' "$BASE/render1"
: > "$BASE/empty"
ufw_render "$BASE/empty" "$BASE/render1" "$BASE/removed"
cmp "$BASE/original.rules" "$BASE/removed"
printf '# BEGIN LNM NAT\n' >> "$BASE/removed"
if ufw_render "$STATE" "$BASE/removed" "$BASE/bad"; then echo 'Unclosed marker accepted'; exit 1; fi
printf 'bad\ttcp\t8080\t1.2.3.4;bad\t80\t-\tyes\n' > "$BASE/bad-state"
if ufw_render "$BASE/bad-state" "$UFW_DIR/before.rules" "$BASE/bad"; then echo 'Corrupt state accepted'; exit 1; fi
ufw_hook_render "$UFW_DIR/before.init" "$STATE" "$BASE/hook1"
ufw_hook_render "$BASE/hook1" "$STATE" "$BASE/hook2"
cmp "$BASE/hook1" "$BASE/hook2"
bash -n "$BASE/hook1"
grep -q '^# administrator hook$' "$BASE/hook1"
# Simulate the iptables chain/jump lifecycle used by UFW hooks.
cat > "$BASE/bin/iptables" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 != -w ]] || shift
[[ $1 != -t ]] || shift 2
action=$1; chain=$2; shift 2
case $action in
    -S) [[ -f $MOCK_IPT/chain-$chain ]];;
    -N) touch "$MOCK_IPT/chain-$chain";;
    -F) :;;
    -X) rm -f "$MOCK_IPT/chain-$chain";;
    -C|-D|-I)
        [[ ${1:-} != 1 ]] || shift
        [[ $1 == -j ]]; target=$2
        file=$MOCK_IPT/jump-$chain-$target
        case $action in -C) [[ -f $file ]];; -D) rm -f "$file";; -I) touch "$file";; esac;;
    *) exit 2;;
esac
EOF
chmod +x "$BASE/bin/iptables"
export MOCK_IPT=$BASE/iptables
mkdir -p "$MOCK_IPT"
export PATH="$BASE/bin:$PATH"
bash "$BASE/hook1" start
bash "$BASE/hook1" start
[[ $(find "$MOCK_IPT" -type f | wc -l) == 4 ]]
bash "$BASE/hook1" stop
[[ -z $(find "$MOCK_IPT" -type f) ]]
bash "$BASE/hook1" start
ufw_hook_render "$BASE/hook1" "$BASE/empty" "$BASE/hook-empty"
bash "$BASE/hook-empty" start
[[ -z $(find "$MOCK_IPT" -type f) ]]
# Mock preflight / reload and verify a failed reload restores all three files.
iptables-restore() { cat > /dev/null; [[ ! -f $BASE/fail-preflight ]]; }
ufw() {
    [[ $1 != status ]] || { echo 'Status: active'; return 0; }
    [[ $1 == reload ]] || return 2
    if [[ -f $BASE/fail-once ]]; then rm "$BASE/fail-once"; return 1; fi
    return 0
}
sysctl() { if [[ $1 == -n ]]; then echo 0; fi; return 0; }
# Windows Git Bash cannot implement Unix ownership; no-op only in this test.
chown() { :; }
cp "$UFW_DIR/before.init" "$BASE/hook.saved"
cp "$UFW_DIR/sysctl.conf" "$BASE/sysctl.saved"
touch "$BASE/fail-preflight"
if ufw_apply "$STATE"; then echo 'Preflight failure ignored'; exit 1; fi
cmp "$BASE/original.rules" "$UFW_DIR/before.rules"
rm "$BASE/fail-preflight"
touch "$BASE/fail-once"
if ufw_apply "$STATE"; then echo 'Reload failure ignored'; exit 1; fi
cmp "$BASE/original.rules" "$UFW_DIR/before.rules"
cmp "$BASE/hook.saved" "$UFW_DIR/before.init"
cmp "$BASE/sysctl.saved" "$UFW_DIR/sysctl.conf"
ufw_apply "$STATE"
grep -q '^# BEGIN LNM NAT$' "$UFW_DIR/before.rules"
grep -q '^net/ipv4/ip_forward=1$' "$UFW_DIR/sysctl.conf"
ufw_apply "$STATE"
[[ $(grep -c '^# BEGIN LNM HOOK$' "$UFW_DIR/before.init") == 1 ]]
ufw_apply "$BASE/empty"
cmp "$BASE/original.rules" "$UFW_DIR/before.rules"
# Exercise menu actions through the UFW backend, including dual-protocol commit.
ensure_backend() { BACKEND=ufw; }
printf 'both\n8081\n192.0.2.3\n81\ny\ny\n' | add_rule
[[ $(awk -F '\t' '$3==8081 {n++} END {print n+0}' "$STATE") == 2 ]]
grep -q -- '--to-destination 192.0.2.3:81' "$UFW_DIR/before.rules"
chosen=$(awk -F '\t' '$2=="tcp" && $3==8081 {print $1}' "$STATE")
printf '%s\ny\n' "$chosen" | remove_rule
[[ $(awk -F '\t' '$3==8081 {n++} END {print n+0}' "$STATE") == 1 ]]
chosen=$(awk -F '\t' '$2=="udp" && $3==8081 {print $1}' "$STATE")
cp "$STATE" "$BASE/state.saved"
cp "$UFW_DIR/before.rules" "$BASE/config.saved"
touch "$BASE/fail-once"
set +e
printf '%s\ny\n' "$chosen" | (set -e; remove_rule)
result=$?
set -e
[[ $result != 0 ]]
cmp "$BASE/state.saved" "$STATE"
cmp "$BASE/config.saved" "$UFW_DIR/before.rules"
printf 'UFW render, lifecycle, validation and rollback checks passed.\n'
