# AmneziaWG as a reserve path (stage 3, 28.11.2026): "install.sh awg status | tg on|off [auto]|keep".
# Why: Zapret KVN ends plain WireGuard on 28.12.2026, AWG 2.0 stays. The owner's choice: only light services go
# through AWG — Telegram (the failover, when every WireGuard tunnel is dead) and Claude/ChatGPT (the AI reserve's
# path "awg", lib/ai.sh). Instagram and own sites never: they keep the VLESS "sos" path (lib/vless.sh).
# The tunnel itself: scripts/awg.sh (users, the best server of the last batch check, NAT for home devices). While
# nobody uses it, it is down: amneziawg-go loads the one CPU core to 100% while downloading (measured: ~400 KB/s).
# No amneziawg-go or awgset in /opt/sbin: the path is skipped, silently. install/update put them (awg_bins, below).

awg_sh() { echo "${SB_T_AWGSH:-$SB_SRC/scripts/awg.sh}"; }
awg_dir() { echo "$OPT/etc/switchback/awg"; }
# awg_ready: the programs are there and there is a server to try (a working one in the last check, or a config)
awg_ready() {
  [ -x "$OPT/sbin/amneziawg-go" ] && [ -x "$OPT/sbin/awgset" ] && [ -f "$(awg_sh)" ] || return 1
  grep -q '^ok ' "$(awg_dir)/check.result" 2>/dev/null && return 0
  [ ! -f "$(awg_dir)/check.result" ] && [ -n "$(find "$(awg_dir)/check" -maxdepth 1 -name '*.conf' 2>/dev/null | head -n 1)" ]
}
# awg_run ARGS...: scripts/awg.sh (never in --dry-run, never a real ip/iptables in tests without the fakes)
awg_run() { [ "$DRY" = 1 ] && return 0; SB_OPT=$OPT sh "$(awg_sh)" "$@" </dev/null; }
# awg_cur: "NAME COUNTRY" of the server up now, empty when down
awg_cur() { [ "$DRY" = 1 ] || awg_run cur 2>/dev/null; }
awg_title() {   # the words for the tunnel in messages: AmneziaWG (server NAME, NL)
  set -- $(awg_cur)
  if [ -n "$1" ]; then echo "AmneziaWG (сервер $1$( [ "${2:--}" = - ] || echo ", $2"))"; else echo "AmneziaWG"; fi
}
# awg_users: who uses the tunnel now, in words
awg_users() {
  awk '{print $1}' "$(awg_dir)/awg0.users" 2>/dev/null | sort -u | while read -r u; do
    case $u in tg) echo Telegram ;; ai:*) ai_title "${u#ai:}" ;; *) echo "$u" ;; esac
  done | awk 'NR > 1 { printf ", " } { printf "%s", $0 } END { if (NR) print "" }'
}
awg_busy() {   # the router's CPU is busy (load over AWG_BUSY_LOAD): a slow answer through AWG is not its death
  awk -v m="${AWG_BUSY_LOAD:-2}" '{ exit !($1 + 0 > m + 0) }' "${SB_LOADAVG:-/proc/loadavg}" 2>/dev/null
}

# ---------- Telegram through AWG while every WireGuard tunnel is dead (the failover: lib/failover.sh) ----------
AWG_TG=awg.tg
awg_tg_on() {
  awg_ready || { skip "AmneziaWG не готов (нет программ или рабочих серверов)"; return 1; }
  [ "$DRY" = 1 ] && { dry "пустить Telegram через AmneziaWG"; return 0; }
  _ac=$(awg_run use tg $(vless_cidr $TG_NETS) 2>&1 | tail -n 1)
  set -- $(awg_cur); [ -n "$1" ] || { warn "Telegram через AmneziaWG не пустить: ${_ac#awg: }"; log "awg tg: on failed: ${_ac#awg: }"; return 1; }
  ( umask 077; echo "$(date +%s) $1" > "$SB_DIR/$AWG_TG" )
  awg_sos_sync
  ok "все туннели WireGuard мертвы: Telegram временно идёт через $(awg_title)"
  vsub_tell "✗ Ни один туннель WireGuard не отвечает. Telegram временно идёт через $(awg_title). Как только любой туннель оживёт — верну его туда сам и напишу."
  log "awg tg: on ($1 ${2:--})"
  return 0
}
awg_tg_off() {
  [ -f "$SB_DIR/$AWG_TG" ] || { [ "$1" = auto ] || skip "Telegram и так не идёт через AmneziaWG"; return 0; }
  [ "$DRY" = 1 ] && { dry "вернуть Telegram с AmneziaWG"; return 0; }
  awg_run drop tg >/dev/null 2>&1
  rm -f "$SB_DIR/$AWG_TG"
  awg_sos_sync
  case $1 in
    auto) ok "туннель WireGuard снова работает: Telegram вернулся на него"
          vsub_tell "✓ Туннель WireGuard снова работает — Telegram вернулся на него, AmneziaWG для него выключен."
          log "awg tg: off (a tunnel works again)" ;;
    dead) warn "AmneziaWG перестал работать: Telegram больше не идёт через него"; log "awg tg: off (no AWG server works)" ;;
    *)    ok "Telegram больше не идёт через AmneziaWG"; log "awg tg: off" ;;
  esac
  return 0
}
# keep: each minute while Telegram is on AWG: the tunnel works, else the next server; none: off (Telegram to VLESS
# "sos" if that is on). A busy CPU (AWG itself downloading) is not a dead tunnel: not counted
awg_tg_keep() {
  [ -f "$SB_DIR/$AWG_TG" ] || return 0
  awg_run ok >/dev/null 2>&1 && return 0
  if awg_busy; then log "awg tg: no answer while the router is busy: not counted"; return 0; fi
  if awg_run use tg $(vless_cidr $TG_NETS) >/dev/null 2>&1; then
    set -- $(awg_cur); log "awg tg: the server did not answer, now $1"
    ( umask 077; echo "$(date +%s) $1" > "$SB_DIR/$AWG_TG" ); return 0
  fi
  awg_tg_off dead
  vsub_tell "✗ AmneziaWG перестал работать (ни один сервер не отвечает), туннели WireGuard тоже мертвы.$( [ -f "$SB_DIR/vless.sos" ] && echo " Telegram пустил через VLESS.") Что делать: пришлите боту новые конфиги AmneziaWG или WireGuard."
  return 1
}
# awg_sos_sync: the VLESS "sos" path carries Telegram only while AWG does not
awg_sos_sync() {
  [ -f "$SB_DIR/vless.sos" ] || return 0
  if [ -f "$SB_DIR/$AWG_TG" ]; then vless_ips_del sos:telegram || return 0
  else vless_ips_set sos:telegram $TG_NETS; fi
  vless_sync
}

awg_status() {
  if [ ! -x "$OPT/sbin/amneziawg-go" ] || [ ! -x "$OPT/sbin/awgset" ]; then
    if [ -z "$(awg_arch)" ]; then skip "AmneziaWG выключен: для процессора этого роутера ($(awg_uname)) программ нет"
    else skip "AmneziaWG выключен: программы amneziawg-go, awgset не установлены (ставятся с установщиком из программы для Windows)"; fi
    return 0
  fi
  _ar=$(awg_dir)/check.result
  if [ -f "$_ar" ]; then
    skip "серверов AmneziaWG: работали при последней проверке $(grep -c '^ok ' "$_ar") из $(grep -c . "$_ar") (/awg — проверить снова)"
  else skip "серверов AmneziaWG ещё не проверяли (пришлите конфиги боту)"; fi
  _au=$(awg_users); _ac=$(awg_cur)
  if [ -n "$_ac" ] && [ -n "$_au" ]; then ok "AmneziaWG поднят: $(awg_title); через него: $_au"
  elif [ -n "$_ac" ]; then warn "AmneziaWG поднят, но никто через него не идёт"
  else skip "AmneziaWG выключен (включается сам: для Telegram, когда мертвы все туннели WireGuard; для нейросетей — как резервный путь)"; fi
  [ -f "$SB_DIR/$AWG_TG" ] && warn "все туннели WireGuard мертвы: Telegram временно идёт через AmneziaWG (вернётся сам)"
  return 0
}

# ---------- the programs: install/update put them into /opt/sbin, uninstall takes them away ----------
# They come next to install.sh as awg/ARCH/{amneziawg-go,awgset} (the Windows program uploads the router's archive;
# by hand: switchback-awg-ARCH.tar.gz unpacked there). Each is checked against lib/awg.sha256 first (built by
# tools/awgbuild/build.sh). No such folder: nothing changes (the copy on the router has none: the programs stay).
AWG_BINS="amneziawg-go awgset"
awg_uname() { echo "${SB_T_UNAME:-$(uname -m 2>/dev/null)}"; }
# awg_arch: mipsle | mips | arm | arm64, empty for others. uname says "mips" for both byte orders on Keenetic:
# the ELF header of the router's own shell tells (byte 5: 1 little-endian, 2 big-endian; busybox od has no -j/-N: dd).
awg_arch() {
  case $(awg_uname) in
    aarch64|arm64) echo arm64 ;;
    armv*|arm) echo arm ;;
    mips64*) ;;
    mipsel|mipsle) echo mipsle ;;
    mips*) case $(dd if="${SB_T_ELF:-/bin/sh}" bs=1 skip=5 count=1 2>/dev/null | tr '\001\002' lb) in
             l) echo mipsle ;; b) echo mips ;;
           esac ;;
  esac
}
awg_sum() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
awg_bins() {
  _a=$(awg_arch); _s=$SB_SRC/awg/$_a
  [ -n "$_a" ] && [ -f "$_s/amneziawg-go" ] && [ -f "$_s/awgset" ] || return 0
  command -v sha256sum >/dev/null 2>&1 || { warn "нет sha256sum: программы AmneziaWG не проверить, не ставлю"; return 0; }
  for p in $AWG_BINS; do
    _w=$(awk -v f="$_a/$p" '$2 == f {print $1}' "$SB_SRC/lib/awg.sha256" 2>/dev/null)
    [ -n "$_w" ] && [ "$_w" = "$(awg_sum "$_s/$p")" ] ||
      { warn "программа AmneziaWG $p ($_a) не совпала с контрольной суммой: не ставлю, AmneziaWG выключен"; log "awg bins: $_a/$p sum mismatch"; return 0; }
  done
  _n=0
  for p in $AWG_BINS; do
    [ "$(awg_sum "$OPT/sbin/$p")" = "$(awg_sum "$_s/$p")" ] && [ -x "$OPT/sbin/$p" ] && continue
    if [ "$DRY" = 1 ]; then dry "поставить $OPT/sbin/$p ($_a)"; continue; fi
    # a new name, then mv: a running amneziawg-go keeps its old file
    mkdir -p "$OPT/sbin" && cp "$_s/$p" "$OPT/sbin/$p.new" && chmod 755 "$OPT/sbin/$p.new" && mv "$OPT/sbin/$p.new" "$OPT/sbin/$p" ||
      { rm -f "$OPT/sbin/$p.new"; warn "не удалось поставить $OPT/sbin/$p"; return 0; }
    _n=$((_n+1))
  done
  remember "awgbin"
  case $SB_SRC in /tmp/*) [ "$DRY" = 1 ] || rm -rf "$SB_SRC/awg" ;; esac   # 6 MB of the router's RAM disk
  if [ "$_n" -gt 0 ]; then ok "программы AmneziaWG поставлены ($_a, суммы сверены)"; log "awg bins: installed $_a"
  else skip "программы AmneziaWG: уже эти"; fi
  return 0
}
# awg_down_all (uninstall): the tunnels down (awg0 and a batch check's awgt0) with their rules and hook, AWG's marks
# gone. The configs the owner sent ($SB_DIR/awg/*.conf, check/) stay, like the other settings files.
awg_down_all() {
  [ "$DRY" = 1 ] && return 0
  _sh=$(awg_sh); [ -f "$_sh" ] || _sh=$SB_DIR/app/scripts/awg.sh
  if [ -f "$_sh" ] && [ -x "$OPT/sbin/amneziawg-go" ]; then
    SB_OPT=$OPT sh "$_sh" down >/dev/null 2>&1 </dev/null
    SB_OPT=$OPT SB_AWG_IF=awgt0 SB_AWG_TABLE=231 SB_AWG_PREF=141 sh "$_sh" down >/dev/null 2>&1 </dev/null
  fi
  rm -f "$SB_DIR/$AWG_TG" "$(awg_dir)/awg0.bad"
}
# awg_undo: the journal's "awgbin" (the programs install put): the tunnels down, the programs gone
awg_undo() {
  if [ "$DRY" = 1 ]; then dry "убрать туннель AmneziaWG и программы amneziawg-go, awgset"; return 0; fi
  awg_down_all
  for p in $AWG_BINS; do rm -f "$OPT/sbin/$p"; done
  ok "туннель AmneziaWG убран, программы amneziawg-go и awgset удалены"
}

do_awg() {
  set -- $SITES_ARGS
  case ${1:-status} in
    status) awg_status ;;
    tg) case $2 in on) awg_tg_on ;; off) awg_tg_off "$3" ;; keep) awg_tg_keep ;; *) say "Нужно: awg tg on | off [auto] | keep"; return 2 ;; esac ;;
    *) say "Нужно: awg status | tg on|off|keep"; return 2 ;;
  esac
}
