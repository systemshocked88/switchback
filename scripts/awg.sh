#!/bin/sh
# AmneziaWG (AWG 2.0) on the router: "sh awg.sh use USER NET... | drop USER | ok | ensure | fw | cur | up IP... | down | status".
# Why (28.11.2026): Zapret KVN ends plain WireGuard (its keys work until 28.12.2026), then only AWG 2.0/3.0, VLESS,
# Hysteria 2. KN-1710 stays on KeeneticOS 3.8.7, AWG 2.0 is built in only from 5.1. So: amneziawg-go (the official
# userspace AWG, built for mipsle softfloat, see tools/awgset/README.md) on /dev/net/tun, set up by tools/awgset
# through its UAPI socket (no C tool "awg" here).
#
# Kept apart from everything Keenetic manages: the interface awg0 (KeeneticOS does not know it), the routing table
# AWG_TABLE with one default route through awg0, and per network one rule "to NET lookup AWG_TABLE" at priority
# AWG_PREF. Only traffic to those networks goes through the tunnel; the main table, Keenetic's own rules and the
# WireguardN tunnels are not touched. "down" removes exactly what was added.
#
# Users (stage 3, 28.11.2026): the failover sends Telegram here when every WireGuard tunnel is dead ("use tg NET..."),
# the AI reserve its path "awg" ("use ai:claude IP..."). Each user's networks are in $AWG_USERS ("USER NET"); the
# tunnel is up only while somebody uses it ("drop" of the last user takes it down: AWG costs the one CPU core, 100%
# while downloading). The server: the best working one of the last batch check ($AWG_RESULT, the lowest delay first),
# else the next; one that failed waits AWG_BAD_MIN. Home devices go through it too: forwarding allowed, NAT, MSS
# clamped to the MTU (Keenetic's FORWARD drops by default); a netfilter hook puts those rules back when KeeneticOS
# rebuilds its firewall.
#
# "up IP..." / "down" without users: the trial and the batch check (scripts/awg-check.sh, on awgt0 with its own table).
# The configs: the wg-quick form Zapret KVN gives (Jc/Jmin/Jmax, S1-S4, H1-H4, I1-I5), mode 600. This script never
# prints a config or its keys; awgset reports only numbers, servers are named by file name.

OPT=${SB_OPT:-/opt}
PROC=${SB_PROC:-/proc}
AWG_IF=${SB_AWG_IF:-awg0}
AWG_TABLE=${SB_AWG_TABLE:-230}  # unused by KeeneticOS 3.8.7 (it uses 42, 59, 60, 109...: see "ip rule")
AWG_PREF=${SB_AWG_PREF:-140}    # before Keenetic's rules (150+), after "lookup local" (0)
AWG_DIR=$OPT/etc/switchback/awg
AWG_CONF=${SB_AWG_CONF:-$AWG_DIR/$AWG_IF.conf}
AWG_STATE=$AWG_DIR/$AWG_IF.ips          # the IPs routed through the tunnel by "up"
AWG_USERS=$AWG_DIR/$AWG_IF.users        # "USER NET": who sends what through the tunnel ("use", "drop")
AWG_CUR=$AWG_DIR/$AWG_IF.cur            # "NAME COUNTRY" of the server up now
AWG_BAD=$AWG_DIR/$AWG_IF.bad            # "NAME TIME": servers that failed lately
AWG_BAD_MIN=${SB_AWG_BAD_MIN:-15}
AWG_RESULT=$AWG_DIR/check.result        # scripts/awg-check.sh: "ok NAME MS KBPS" / "fail NAME"
AWG_CHECK=$AWG_DIR/check
AWG_MAX_HS=180                          # a handshake older than this: the tunnel is asked once more (probe)
AWG_HS_WAIT=${SB_T_AWG_HS:-10}
AWG_PROBE=speed.cloudflare.com          # its /cdn-cgi/trace: opens, and says the exit country (loc=)
AWG_HOOK=${SB_NDM_HOOKS:-$OPT/etc/ndm/netfilter.d}/104-switchback-$AWG_IF.sh
AWG_LOCK=$AWG_DIR/.$AWG_IF.lock
AWG_BIN=$OPT/sbin/amneziawg-go
AWG_SET=$OPT/sbin/awgset
AWG_SOCK=${AWG_SOCK_DIR:-/var/run/amneziawg}/$AWG_IF.sock
ME=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
export PATH=$OPT/sbin:$OPT/bin:$PATH

say() { echo "awg: $*"; }
die() { echo "awg: $*" >&2; exit 1; }
nap() { [ -n "$SB_T_NAP" ] || sleep "$1"; }
is_ip4() {
  case $1 in *[!0-9.]*|.*|*.|*..*) return 1 ;; esac
  _ifs=$IFS; IFS=.; set -- $1; IFS=$_ifs
  [ $# = 4 ] || return 1
  for o; do [ "$o" -le 255 ] 2>/dev/null || return 1; done
}
# net NET: as "ip rule" wants it (ADDRESS/BITS; NET/MASK and a bare IP too), empty when it is not a network
net() {
  _a=${1%%/*}; is_ip4 "$_a" || return 0
  case $1 in
    */*.*) _m=${1#*/}; is_ip4 "$_m" || return 0
           echo "$_a/$(echo "$_m" | awk -F. '{ b = 0; for (i = 1; i <= 4; i++) { v = $i + 0; while (v > 0) { b += v % 2; v = int(v / 2) } } print b }')" ;;
    */*)   _b=${1#*/}; case $_b in ''|*[!0-9]*) return 0 ;; esac; [ "$_b" -le 32 ] && echo "$_a/$_b" ;;
    *)     echo "$_a/32" ;;
  esac
}
awg_pid() {   # the amneziawg-go process of this interface, by /proc/PID/cmdline (not ps)
  for d in "$PROC"/[0-9]*; do
    c=$(tr '\0' ' ' 2>/dev/null < "$d/cmdline") || continue   # 2> first: a process gone meanwhile says nothing
    case $c in *amneziawg-go*" $AWG_IF "*|*amneziawg-go*" $AWG_IF") echo "${d##*/}"; return 0 ;; esac
  done
  return 1
}
is_up() { ip link show "$AWG_IF" >/dev/null 2>&1; }

# fw on|off: replies to the router itself; home devices' traffic forwarded out (Keenetic's FORWARD policy is DROP),
# NATed to the tunnel's address, TCP MSS clamped (the MTU is small: AWG_MTU_MAX). Puts back only what is missing
fw_rules() {
  echo "filter INPUT -i $AWG_IF -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
  echo "filter FORWARD -o $AWG_IF -j ACCEPT"
  echo "filter FORWARD -i $AWG_IF -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
  echo "nat POSTROUTING -o $AWG_IF -j MASQUERADE"
  echo "mangle FORWARD -o $AWG_IF -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
}
fw() {
  command -v iptables >/dev/null 2>&1 || return 0
  fw_rules | while read -r t c r; do
    if [ "$1" = on ]; then iptables -w -t "$t" -C "$c" $r 2>/dev/null || iptables -w -t "$t" -I "$c" $r 2>/dev/null
    else n=0; while [ $n -lt 5 ] && iptables -w -t "$t" -D "$c" $r 2>/dev/null; do n=$((n + 1)); done; fi
  done
  return 0
}
hook_on() {
  [ -d "${AWG_HOOK%/*}" ] || return 0
  printf '#!/bin/sh\n# switchback: AmneziaWG %s, its firewall rules back after KeeneticOS rebuilds the firewall\n[ "$type" = ip6tables ] && exit 0\n[ -f "%s" ] && [ -s "%s" ] && sh "%s" fw >/dev/null 2>&1\nexit 0\n' \
    "$AWG_IF" "$ME" "$AWG_USERS" "$ME" > "$AWG_HOOK.new" && chmod 755 "$AWG_HOOK.new" && mv "$AWG_HOOK.new" "$AWG_HOOK"
}

# dev_up CONF: the interface with this config, its table; 1 (all removed) when something fails. MTU at most
# AWG_MTU_MAX: measured 28.11.2026 on KN-1710 (WAN 1500, Zapret KVN servers): through awg0 only packets up to ~1250
# bytes pass, the configs say 1420 (AWG 2.0 adds its padding to every packet). Ping and plain HTTP worked, HTTPS hung
# on the TLS hello (big packets lost); with 1200 it opens.
dev_up() {
  addr=$("$AWG_SET" addr "$1") || { ERR="конфиг не подходит"; return 1; }
  a=${addr% *}; mtu=${addr#* }
  [ "$mtu" -gt "${SB_AWG_MTU_MAX:-1200}" ] && mtu=${SB_AWG_MTU_MAX:-1200}
  # it forks into the background by itself once the interface and the socket are made
  LOG_LEVEL=error "$AWG_BIN" "$AWG_IF" >/dev/null 2>&1 || { ERR="amneziawg-go не запустился"; return 1; }
  n=0; while [ ! -e "$AWG_SOCK" ] && [ $n -lt "${SB_T_AWG_WAIT:-10}" ]; do sleep 1; n=$((n + 1)); done
  [ -e "$AWG_SOCK" ] || { dev_down; ERR="нет сокета $AWG_SOCK"; return 1; }
  "$AWG_SET" set "$AWG_IF" "$1" || { dev_down; ERR="amneziawg-go не принял конфиг"; return 1; }
  ip addr add "$a" dev "$AWG_IF" && ip link set "$AWG_IF" mtu "$mtu" up \
    && ip route add default dev "$AWG_IF" table $AWG_TABLE || { dev_down; ERR="не настроился $AWG_IF"; return 1; }
  fw on
}
# dev_down: the rules of our table (Keenetic's are never touched), the table, the firewall, the interface, the process
dev_down() {
  n=0; while ip rule show 2>/dev/null | grep -qE "lookup $AWG_TABLE( |\$)" && [ $n -lt 300 ]; do
    ip rule del lookup $AWG_TABLE 2>/dev/null || break; n=$((n + 1))
  done
  ip route flush table $AWG_TABLE 2>/dev/null
  fw off
  ip link del "$AWG_IF" 2>/dev/null
  rm -f "$AWG_SOCK"                    # amneziawg-go exits when its socket is gone
  pid=$(awg_pid) && ${SB_KILL:-kill} "$pid" 2>/dev/null   # tests: SB_KILL logs instead (no real process)
  return 0
}

hs_age() { "$AWG_SET" show "$AWG_IF" 2>/dev/null | awk '/^peer / {print $4; exit}'; }   # -1: none yet
wait_hs() {
  n=0; age=$(hs_age)
  while [ "${age:--1}" -lt 0 ] && [ $n -lt "$AWG_HS_WAIT" ]; do sleep 1; n=$((n + 1)); age=$(hs_age); done
  [ "${age:--1}" -ge 0 ]
}
# the rules now: the networks that look up our table, as ADDRESS/BITS
rules_now() {
  ip rule show 2>/dev/null | awk -v t="$AWG_TABLE" '$NF == t && $(NF-1) == "lookup" {
    for (i = 1; i < NF; i++) if ($i == "to") { n = $(i+1); if (n !~ /\//) n = n "/32"; print n } }'
}
rule_add() { ip rule add to "$1" lookup $AWG_TABLE pref $AWG_PREF 2>/dev/null; }
rule_del() { ip rule del to "$1" lookup $AWG_TABLE pref $AWG_PREF 2>/dev/null; }
# sync: one rule per network some user has, none other
sync_rules() {
  _want=$(awk '{print $2}' "$AWG_USERS" 2>/dev/null | sort -u); _now=$(rules_now | sort -u)
  for x in $_want; do echo "$_now" | grep -qx "$x" || rule_add "$x"; done
  for x in $_now; do echo "$_want" | grep -qx "$x" || rule_del "$x"; done
  return 0
}

# probe: the check host through the tunnel (its IP found by the router's DNS before, routed here for a moment):
# 0 when HTTPS opens; LOC: the exit country. No DNS (no internet?): the handshake alone is taken, LOC unknown
probe_ip() { nslookup "$AWG_PROBE" 2>/dev/null | awk '/^Name:/ {n = 1; next} n' | grep -oE '([0-9]{1,3}[.]){3}[0-9]{1,3}' | head -n 1; }
probe() {
  LOC=""; [ -n "$SIP" ] || return 0
  _had=""; rules_now | grep -qx "$SIP/32" && _had=1
  [ -n "$_had" ] || rule_add "$SIP/32"
  _t=$(curl -s --max-time 8 --resolve "$AWG_PROBE:443:$SIP" "https://$AWG_PROBE/cdn-cgi/trace" 2>/dev/null); _rc=$?
  [ -n "$_had" ] || grep -qx "$SIP/32" "$AWG_USERS.nets" 2>/dev/null || rule_del "$SIP/32"
  [ $_rc = 0 ] && [ -n "$_t" ] || return 1
  LOC=$(echo "$_t" | awk -F= '$1 == "loc" && $2 ~ /^[A-Z][A-Z]/ && $2 !~ /^XX/ { print substr($2, 1, 2); exit }')
  return 0
}

# the servers to try, best first: "NAME FILE" lines. The batch check's working ones by delay; without a result, every
# config of its folder, then the trial's own config
name_of() { basename "$1" .conf | tr -d '\000-\037\177' | tr ' ' _; }
cands() {
  _now=$(date +%s)
  { if grep -q '^ok ' "$AWG_RESULT" 2>/dev/null; then
      # zero-padded, then a plain sort: the router's busybox "sort -k3,3n" put 304 before 31 (28.11.2026, a live test)
      awk '$1 == "ok" && $3 ~ /^[0-9]+$/ {printf "%09d %s\n", $3, $2}' "$AWG_RESULT" | sort | awk '{print $2}' | while read -r _n; do
        for f in "$AWG_CHECK"/*.conf; do [ -f "$f" ] && [ "$(name_of "$f")" = "$_n" ] && { echo "$_n $f"; break; }; done
      done
    else
      for f in "$AWG_CHECK"/*.conf; do [ -f "$f" ] && echo "$(name_of "$f") $f"; done
      [ -f "$AWG_DIR/awg0.conf" ] && echo "$AWG_IF $AWG_DIR/awg0.conf"
    fi; } | while read -r _n _f; do
    _bt=$(awk -v n="$_n" '$1 == n {print $2}' "$AWG_BAD" 2>/dev/null | tail -n 1)
    [ -n "$_bt" ] && [ $((_now - _bt)) -lt $((AWG_BAD_MIN * 60)) ] && continue
    echo "$_n $_f"
  done
}
bad_mark() { { awk -v n="$1" '$1 != n' "$AWG_BAD" 2>/dev/null; echo "$1 $(date +%s)"; } > "$AWG_BAD.new"; mv "$AWG_BAD.new" "$AWG_BAD"; }

# pick: the first server that comes up, shakes hands and opens the check host; its "NAME COUNTRY" in AWG_CUR
pick() {
  [ -x "$AWG_BIN" ] && [ -x "$AWG_SET" ] || { ERR="AmneziaWG не установлен"; return 1; }
  [ -c "${SB_TUN:-/dev/net/tun}" ] || { ERR="нет /dev/net/tun"; return 1; }
  dev_down; rm -f "$AWG_CUR"
  SIP=$(probe_ip)
  _l=$(cands); [ -n "$_l" ] || { ERR="нет рабочих серверов (пришлите конфиги боту, /awg — проверить)"; return 1; }
  _tried=""
  while read -r _n _f; do
    [ -n "$_n" ] || continue
    if { dev_up "$_f" && wait_hs && probe; } </dev/null; then
      ( umask 077; echo "$_n ${LOC:--}" > "$AWG_CUR" ); return 0
    fi
    bad_mark "$_n"; dev_down; _tried="$_tried $_n"
  done <<EOF
$_l
EOF
  ERR="ни один сервер не заработал:$_tried"; return 1
}

# works: up, and a fresh handshake or the check host opens (with no traffic there is no new handshake)
works() {
  is_up || return 1
  _a=$(hs_age); [ "${_a:--1}" -ge 0 ] && [ "$_a" -le $AWG_MAX_HS ] && return 0
  SIP=$(probe_ip); [ -n "$SIP" ] || return 1
  probe
}

lock() {
  mkdir -p "$AWG_DIR"; n=0
  until mkdir "$AWG_LOCK" 2>/dev/null; do
    _p=$(cat "$AWG_LOCK/pid" 2>/dev/null)
    if [ -n "$_p" ] && ! kill -0 "$_p" 2>/dev/null; then rm -rf "$AWG_LOCK"; continue; fi
    n=$((n + 1)); [ $n -gt "${SB_LOCK_WAIT:-240}" ] && die "занято: AmneziaWG сейчас настраивается"
    sleep 1
  done
  echo $$ > "$AWG_LOCK/pid"; trap 'rm -rf "$AWG_LOCK"' EXIT; trap 'exit 1' INT TERM HUP
}
nets_file() { awk '{print $2}' "$AWG_USERS" 2>/dev/null | sort -u > "$AWG_USERS.nets"; }
all_down() { dev_down; rm -f "$AWG_USERS" "$AWG_USERS.nets" "$AWG_CUR" "$AWG_STATE" "$AWG_HOOK"; }

# use USER NET...: USER's networks are these, through a working tunnel (brought up or replaced when it does not work)
awg_use() {
  u=$1; shift; [ -n "$u" ] && [ $# -gt 0 ] || die "нужно: use КТО СЕТЬ..."
  case $u in *[!a-z0-9:_-]*) die "плохое имя: $u" ;; esac
  l=""; for x; do y=$(net "$x"); [ -n "$y" ] || die "не сеть IPv4: $x"; l="$l $y"; done
  lock
  { awk -v u="$u" '$1 != u' "$AWG_USERS" 2>/dev/null; for y in $l; do echo "$u $y"; done; } | sort -u > "$AWG_USERS.new"
  mv "$AWG_USERS.new" "$AWG_USERS"; nets_file
  if ! works; then
    _old=$(awk '{print $1}' "$AWG_CUR" 2>/dev/null); [ -n "$_old" ] && bad_mark "$_old"
    if ! pick; then
      awk -v u="$u" '$1 != u' "$AWG_USERS" > "$AWG_USERS.new"; mv "$AWG_USERS.new" "$AWG_USERS"; nets_file
      [ -s "$AWG_USERS" ] || all_down
      say "$ERR"; return 1
    fi
  fi
  fw on; sync_rules; hook_on
  cat "$AWG_CUR"
}
# drop USER: its networks out; the last user takes the tunnel down
awg_drop() {
  [ -n "$1" ] || die "нужно: drop КТО"
  lock
  [ -f "$AWG_USERS" ] && { awk -v u="$1" '$1 != u' "$AWG_USERS" > "$AWG_USERS.new"; mv "$AWG_USERS.new" "$AWG_USERS"; }
  if [ -s "$AWG_USERS" ]; then nets_file; sync_rules; else all_down; fi
  return 0
}
# ensure: after a reboot (users kept, the tunnel gone) or a crash: up again with every user's networks
awg_ensure() {
  [ -s "$AWG_USERS" ] || return 0
  lock
  if ! is_up || [ -z "$(awg_pid)" ]; then
    pick || { say "$ERR"; return 1; }
  fi
  nets_file; fw on; sync_rules; hook_on
}

# the trial: "up IP..." (no users)
awg_up() {
  [ $# -gt 0 ] || die "нужен хотя бы один адрес для проверки: up IP..."
  for ip; do is_ip4 "$ip" || die "не адрес IPv4: $ip"; done
  [ -x "$AWG_BIN" ] || die "нет $AWG_BIN"
  [ -x "$AWG_SET" ] || die "нет $AWG_SET"
  [ -f "$AWG_CONF" ] || die "нет конфига $AWG_CONF (положите его сами, chmod 600)"
  [ -c "${SB_TUN:-/dev/net/tun}" ] || die "нет /dev/net/tun"
  is_up && die "$AWG_IF уже есть: сначала down"
  [ -z "$(ip route show table $AWG_TABLE 2>/dev/null)" ] || die "таблица $AWG_TABLE занята"
  ip rule show 2>/dev/null | grep -q "^$AWG_PREF:" && die "приоритет $AWG_PREF занят"
  dev_up "$AWG_CONF" || die "$ERR"
  : > "$AWG_STATE"
  for ip; do rule_add "$ip/32" && echo "$ip" >> "$AWG_STATE"; done
  say "поднят $AWG_IF (MTU $mtu), через него: $*"
}

awg_status() {
  if ! is_up; then say "$AWG_IF нет"; return 1; fi
  say "$AWG_IF есть; через него: $(tr '\n' ' ' 2>/dev/null < "$AWG_STATE")$(awk '{print $1}' "$AWG_USERS" 2>/dev/null | sort -u | tr '\n' ' ')"
  [ -f "$AWG_CUR" ] && echo "server $(cat "$AWG_CUR")"
  "$AWG_SET" show "$AWG_IF"
  if pid=$(awg_pid); then
    echo "pid $pid $(grep -E '^(VmRSS|VmHWM):' "$PROC/$pid/status" 2>/dev/null | tr -s ' \t' ' ' | tr '\n' ' ')"
  fi
  echo "loadavg $(cat "${SB_LOADAVG:-/proc/loadavg}" 2>/dev/null)"
}

cmd=$1; [ $# -gt 0 ] && shift
case $cmd in
  use)    awg_use "$@" ;;
  drop)   awg_drop "$1" ;;
  ok)     works ;;
  ensure) awg_ensure ;;
  fw)     is_up && fw on; exit 0 ;;
  cur)    [ -f "$AWG_CUR" ] && is_up && cat "$AWG_CUR" ;;
  up)     awg_up "$@" ;;
  down)   all_down; say "убран $AWG_IF" ;;
  status) awg_status ;;
  *) echo "usage: sh awg.sh use USER NET... | drop USER | ok | ensure | fw | cur | up IP... | down | status"; exit 2 ;;
esac
