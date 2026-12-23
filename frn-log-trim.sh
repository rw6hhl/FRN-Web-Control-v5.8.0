#!/bin/sh
# Круговая запись лога FRN Client: файл не должен превышать 5 000 000 байт.
# При превышении оставляет последние KEEP_LINES строк и перезаписывает файл.
# Демон AFRNClient держит лог с флагом O_APPEND, поэтому перезапись через ">" безопасна.

LOG="${FRN_LOG:-/home/pi/AFRNClient/frnclient.log}"
MAX_BYTES=5000000
KEEP_LINES=20000
TMP="${LOG}.trim.tmp"

[ -f "$LOG" ] || exit 0
size=$(stat -c %s "$LOG" 2>/dev/null) || exit 0

if [ "$size" -le "$MAX_BYTES" ]; then
    exit 0
fi

if tail -n "$KEEP_LINES" "$LOG" > "$TMP" 2>/dev/null && [ -s "$TMP" ]; then
    cat "$TMP" > "$LOG"
    rm -f "$TMP"
    new_size=$(stat -c %s "$LOG")
    logger -t frn-log-trim "frnclient.log trimmed: $size -> $new_size bytes (keep tail $KEEP_LINES lines)"
else
    rm -f "$TMP"
    exit 1
fi
