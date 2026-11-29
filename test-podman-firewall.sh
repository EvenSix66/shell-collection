#!/usr/bin/env bash
# Offline mocks. Does not change the host firewall or containers.
set -Eeuo pipefail
source "$(dirname "$0")/podman-firewall.sh"
BASE=$(mktemp -d)
trap 'rm -rf -- "$BASE"' EXIT
touch "$BASE/grants.tsv" "$BASE/applied.tsv" "$BASE/mock-rules"
check() { :; }; strict() { :; }; effective() { :; }
container_address() { [[ ! -f $BASE/stopped ]] || return 2; echo "podman 10.89.88.${LAST:-10}"; }
podman() { echo bridge; }
firewall-cmd() {
    local z=${1#--zone=} a=$2 s row
    s=${a#*=}; row=$z$'\t'$s
    case $a in
        --query-forward-port=*) grep -Fxq -- "$row" "$BASE/mock-rules";;
        --add-forward-port=*) [[ ! -f $BASE/fail ]] || return 1; printf '%s\n' "$row" >> "$BASE/mock-rules";;
        --remove-forward-port=*) grep -Fxv -- "$row" "$BASE/mock-rules" > "$BASE/new" || true; mv "$BASE/new" "$BASE/mock-rules";;
        --list-forward-ports) cut -f2 "$BASE/mock-rules" | tr '\n' ' ';;
        *) return 1;;
    esac
}
cid=$(printf 'a%.0s' {1..64})
printf '%s\tpublic\t8888\ttcp\t8888\n' "$cid" > "$BASE/grants.tsv"
validate_state
sync_rules; [[ $(wc -l < "$BASE/mock-rules") == 1 ]]
sync_rules; [[ $(wc -l < "$BASE/mock-rules") == 1 ]]
LAST=11; sync_rules; grep -q 'toaddr=10.89.88.11' "$BASE/mock-rules"; [[ $(wc -l < "$BASE/mock-rules") == 1 ]]
touch "$BASE/stopped"; sync_rules; [[ ! -s $BASE/mock-rules ]]
rm "$BASE/stopped"; sync_rules; [[ -s $BASE/mock-rules ]]
: > "$BASE/grants.tsv"; sync_rules; [[ ! -s $BASE/mock-rules ]]
printf '%s\tpublic\t8888\ttcp\t8888\n' "$cid" > "$BASE/grants.tsv"
printf 'public\tport=8888:proto=tcp:toport=80:toaddr=10.1.1.1\n' > "$BASE/mock-rules"
if sync_rules; then echo 'ERROR: conflict was accepted'; exit 1; fi
grep -q '10.1.1.1' "$BASE/mock-rules"; [[ ! -s $BASE/applied.tsv ]]
printf 'broken\n' > "$BASE/grants.tsv"
if validate_state 2>/dev/null; then echo 'ERROR: invalid state accepted'; exit 1; fi
port 8888; if port '8888;echo bad'; then exit 1; fi
echo 'PASS: state validation, duplicate prevention, address changes, stop cleanup, revoke cleanup, external conflict preservation'
