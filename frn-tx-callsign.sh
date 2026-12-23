#!/bin/sh
# Передача позывного в эфир (v5.8.0):
# - правило: если идёт передача в эфир (rx=true или tx=true) — не передаём (exit 3, проверка ?raw=1)
# - после остановки FRN-клиента GPIO21 исчезает из sysfs -> экспортируем заново, direction=out
# - громкость позывного: на время передачи Speaker карты 1 ставится в значение volume из callsign.json
#   (сервер при изменении ползунка во время передачи сразу применяет amixer -c 1 sset Speaker N%),
#   после передачи исходный уровень Speaker восстанавливается
WAV=/home/pi/frn-web/tmp/callsign.wav
GPIO=/sys/class/gpio/gpio21
LOG=/tmp/frn-tx-callsign.log
CFG=/home/pi/frn-web/data/callsign.json
[ -f "$WAV" ] || { echo "NO_WAV"; exit 1; }

RT=$(/usr/bin/curl -s -m 3 'http://localhost/api/rt?raw=1' 2>/dev/null)
case "$RT" in
  *'"rx":true'*|*'"tx":true'*)
    echo "BUSY $RT $(date '+%H:%M:%S')" >> "$LOG"
    echo "CALLSIGN_TX_BUSY"
    exit 3
    ;;
esac

BASE=$(amixer -c 1 sget Speaker 2>/dev/null | grep -o '[0-9]*%' | head -1 | tr -d '%')
[ -n "$BASE" ] || BASE=57
VOL=$(grep -o '"volume"[[:space:]]*:[[:space:]]*[0-9]*' "$CFG" 2>/dev/null | head -1 | sed 's/.*:[[:space:]]*//')
[ -n "$VOL" ] || VOL=100
echo "SPEAKER base=${BASE} callsign_vol=${VOL} $(date '+%H:%M:%S')" >> "$LOG"

systemctl stop frnlink.service
sleep 1

if [ ! -d "$GPIO" ]; then
    echo 21 > /sys/class/gpio/export
    sleep 0.5
fi
echo out > "$GPIO/direction" 2>/dev/null || true
echo 0 > "$GPIO/value"
echo 1 > "$GPIO/value" || { echo "PTT_ON_FAIL $(date '+%H:%M:%S')" >> "$LOG"; amixer -c 1 sset Speaker ${BASE}% >/dev/null 2>&1; systemctl start frnlink.service; exit 1; }
amixer -c 1 sset Speaker ${VOL}% >/dev/null 2>&1
echo "PTT_ON value=$(cat "$GPIO/value") speaker=${VOL}% $(date '+%H:%M:%S')" >> "$LOG"
sleep 3
/usr/bin/aplay -q -D plughw:1,0 "$WAV" 2>> "$LOG"
AP=$?
echo "APLAY rc=$AP $(date '+%H:%M:%S')" >> "$LOG"
sleep 3
echo 0 > "$GPIO/value"
amixer -c 1 sset Speaker ${BASE}% >/dev/null 2>&1
echo "PTT_OFF value=$(cat "$GPIO/value") speaker_restored=${BASE}% $(date '+%H:%M:%S')" >> "$LOG"

systemctl start frnlink.service
echo CALLSIGN_TX_DONE
