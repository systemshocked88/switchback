#!/bin/sh
# A batch check of AmneziaWG configs: "sh awg-check.sh [DIR]" (DIR: a folder of *.conf, default $AWGC_DIR).
# Why (28.11.2026): Zapret KVN gives AWG configs in archives, many servers; trying them one by one on a phone is
# slow. The router tries each in turn: scripts/awg.sh brings it up on its own interface awgt0 (table 231, priority
# 141: never the trial awg0), waits up to AWGC_HS s for a handshake, then through the tunnel to AWGC_HOST (its IP
# found once by the router's DNS, routed only through awgt0, curl --resolve): HTTPS must open (the delay: the TCP
# connect), then the speed (a download of at most AWGC_SPEED_BYTES in AWGC_SPEED_TIME s). After each server
# everything is removed ("awg.sh down"), also when the check is stopped. One server takes about 15-20 s.
# Not https://1.1.1.1 (28.11.2026): from the router it is refused even without a tunnel.
#
# The report: per file "OK|FAIL  NAME  delay ms  speed KB/s" (or why it failed), then how many work. Only the file
# name is shown: never a key, an endpoint or a line of a config. The archive is taken by the bot (the next stage);
# here only a folder on the router.

OPT=${SB_OPT:-/opt}
HERE=$(cd "$(dirname "$0")" && pwd)
AWG_SH=$HERE/awg.sh
AWGC_DIR=$OPT/etc/switchback/awg/check
AWGC_HS=${SB_T_AWGC_HS:-10}                 # s to wait for a handshake
AWGC_HOST=speed.cloudflare.com
AWGC_SPEED_BYTES=3000000
AWGC_SPEED_TIME=6
AWGC_MAX=200                                # configs per run at most
LOCK=${SB_TMP:-/tmp}/awg-check.lock
export SB_AWG_IF=awgt0 SB_AWG_TABLE=231 SB_AWG_PREF=141
export PATH=$OPT/sbin:$OPT/bin:$PATH

dir=${1:-$AWGC_DIR}
[ -d "$dir" ] || { echo "awg-check: нет папки $dir"; exit 2; }
[ -x "$OPT/sbin/amneziawg-go" ] && [ -x "$OPT/sbin/awgset" ] ||
  { echo "awg-check: AmneziaWG на роутере не установлен (нет $OPT/sbin/amneziawg-go или awgset)"; exit 2; }
RES=$dir.result     # for the AI reserve (the next stage): "ok NAME MS KBPS" / "fail NAME", the last run's
: > "$RES.new"
mkdir "$LOCK" 2>/dev/null || { echo "awg-check: проверка уже идёт"; exit 1; }
down() { SB_AWG_CONF=/dev/null sh "$AWG_SH" down >/dev/null 2>&1; }
trap 'down; rmdir "$LOCK" 2>/dev/null' EXIT
trap 'exit 130' INT TERM HUP

# the check server's IP, found once before any tunnel (the router's own DNS), routed through each tunnel in turn
sip=$(nslookup "$AWGC_HOST" 2>/dev/null | awk '/^Name:/ {n = 1; next} n' \
  | grep -oE '([0-9]{1,3}[.]){3}[0-9]{1,3}' | head -n 1)
[ -n "$sip" ] || { echo "awg-check: не нашёлся адрес $AWGC_HOST (нет DNS?)"; exit 1; }
get() { curl -s -o /dev/null --resolve "$AWGC_HOST:443:$sip" "$@" 2>/dev/null; }

hs_age() {   # the first peer's handshake age in s, -1: none yet
  awgset show "$SB_AWG_IF" 2>/dev/null | awk '/^peer / {print $4; exit}'
}

fail() { printf 'FAIL  %s  %s\n' "$name" "$1"; echo "fail $name" >> "$RES.new"; }

total=0; ok=0
for f in "$dir"/*.conf; do
  [ -f "$f" ] || continue
  total=$((total + 1)); [ $total -le $AWGC_MAX ] || { total=$AWGC_MAX; echo "… дальше не проверялось (не больше $AWGC_MAX)"; break; }
  name=$(basename "$f" .conf | tr -d '\000-\037\177' | tr ' ' _)   # one word: the result file is split by spaces
  down
  if ! SB_AWG_CONF=$f sh "$AWG_SH" up $sip >/dev/null 2>&1; then fail "конфиг не подошёл"; continue; fi
  n=0; age=$(hs_age)
  while [ "${age:--1}" -lt 0 ] && [ $n -lt "$AWGC_HS" ]; do sleep 1; n=$((n + 1)); age=$(hs_age); done
  if [ "${age:--1}" -lt 0 ]; then fail "нет рукопожатия"; down; continue; fi
  set -- $(get --max-time 6 -w '%{http_code} %{time_connect}' "https://$AWGC_HOST/cdn-cgi/trace")
  if [ "${1:-000}" = 000 ]; then fail "рукопожатие есть, сайт не открылся"; down; continue; fi
  ms=$(awk -v t="$2" 'BEGIN {printf "%d", t * 1000 + 0.5}')
  s=$(get --max-time $AWGC_SPEED_TIME -w '%{speed_download}' "https://$AWGC_HOST/__down?bytes=$AWGC_SPEED_BYTES")
  speed=$(awk -v s="$s" 'BEGIN {v = int(s / 1024); if (v > 0) print v; else print "?"}')
  ok=$((ok + 1))
  printf 'OK    %s  %s мс  %s КБ/с\n' "$name" "$ms" "$speed"
  echo "ok $name $ms $speed" >> "$RES.new"
  down
done
[ $total -gt 0 ] || { rm -f "$RES.new"; echo "awg-check: в $dir нет файлов .conf"; exit 2; }
mv "$RES.new" "$RES"; chmod 600 "$RES"
echo "Работают $ok из $total"
