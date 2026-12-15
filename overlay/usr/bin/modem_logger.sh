#!/bin/sh
# Ultra-lightweight FM350-GL Signal & Ping Logger untuk OpenWrt (OPIZ3)
# Beban CPU: ~0.0% (jalan 1x tiap 10 menit via cron, durasi eksekusi < 3 detik)
# RAM/Flash: Tulis ke /tmp (RAM) agar tidak merusak SD Card/Flash, auto-rotate max 5000 baris (~250 KB)

# --- KONFIGURASI ---
AT_PORT="${AT_PORT:-/dev/ttyUSB4}"       # Port AT FM350-GL (sesuai fm350manager)
WAN_IFACE="${WAN_IFACE:-eth1}"           # Interface modem FM350-GL (misal eth1 / usb0 / wwan0)
PING_HOST="1.1.1.1"
LOG_FILE="/tmp/modem_log.csv"
MAX_LINES=5000

# Buat header CSV jika file belum ada
if [ ! -f "$LOG_FILE" ]; then
    echo "hour,provider,band,ca_count,rsrp,rsrq,sinr,ping_ms,dl_mbps" > "$LOG_FILE"
fi

# 1. Jam saat ini (0-23)
HOUR=$(date +%H | sed 's/^0//')
[ -z "$HOUR" ] && HOUR=0

# 2. Kirim AT command ringan ke FM350-GL (pakai sms_tool jika ada, fallback ke stty+chat/echo)
send_at() {
    if command -v sms_tool >/dev/null 2>&1; then
        sms_tool -d "$AT_PORT" at "$1" 2>/dev/null
    elif command -v atinout >/dev/null 2>&1; then
        printf "%s\r\n" "$1" | atinout - "$AT_PORT" - 2>/dev/null
    else
        # Fallback minimal tanpa dependency tambahan
        stty -F "$AT_PORT" 115200 raw -echo 2>/dev/null
        printf "%s\r\n" "$1" > "$AT_PORT"
        timeout 2 cat "$AT_PORT" 2>/dev/null
    fi
}

# Ambil PLMN (Provider) dari AT+COPS?
COPS_OUT=$(send_at "AT+COPS?")
PLMN=$(echo "$COPS_OUT" | grep -oE '"[0-9]{5}"' | head -n 1 | tr -d '"')

case "$PLMN" in
    51089|51001) PROVIDER="TRI_HIFI" ;;
    51011)       PROVIDER="XL_GSM" ;;
    51010)       PROVIDER="TSEL" ;;
    51009)       PROVIDER="SMARTFREN" ;;
    *)           PROVIDER="${PLMN:-UNKNOWN}" ;;
esac

# Ambil Serving Cell Info FM350-GL (AT+GTCCINFO?)
# Format LTE FM350-GL: 1,4,mcc,mnc,tac,cid,earfcn,pci,band(100+n),bw,sinr,rxlev,rsrp_raw,rsrq_raw
CC_OUT=$(send_at "AT+GTCCINFO?" | tr -d '\r' | grep -E '^1,[0-9]+,' | head -n 1)

BAND_RAW=$(echo "$CC_OUT" | awk -F',' '{print $9}')
SINR=$(echo "$CC_OUT" | awk -F',' '{print $11}')
RSRP_RAW=$(echo "$CC_OUT" | awk -F',' '{print $13}')
RSRQ_RAW=$(echo "$CC_OUT" | awk -F',' '{print $14}')

# Konversi nilai raw FM350-GL ke dBm/dB & nomor Band (101->B1, 103->B3, 140->B40)
if [ -n "$BAND_RAW" ] && [ "$BAND_RAW" -ge 100 ] 2>/dev/null; then
    BAND="B$((BAND_RAW - 100))"
elif [ -n "$BAND_RAW" ]; then
    BAND="B${BAND_RAW}"
else
    BAND="B0"
fi
[ -n "$RSRP_RAW" ] && RSRP=$((RSRP_RAW - 140)) || RSRP="-100"
[ -n "$RSRQ_RAW" ] && RSRQ=$(awk -v v="$RSRQ_RAW" 'BEGIN { printf "%.1f", (v - 40) / 2 }') || RSRQ="-12"
[ -z "$SINR" ] && SINR="0"

# Hitung jumlah Carrier Aggregation (1=1CA, 2=2CA, 3=3CA, dst) dari AT+GTCAINFO?
CA_COUNT=$(send_at "AT+GTCAINFO?" | tr -d '\r' | grep -cE '^(PCC:|SCC [0-9]+:)')
[ -z "$CA_COUNT" ] || [ "$CA_COUNT" -eq 0 ] && CA_COUNT=1

# 3. Ukur Ping (3 paket saja, ringan & hemat kuota)
PING_MS=$(ping -c 3 -W 2 "$PING_HOST" 2>/dev/null | awk -F'/' '/round-trip|rtt/ {printf "%.1f", $5}')
[ -z "$PING_MS" ] && PING_MS="999.0"

# 4. Estimasi DL Mbps secara PASIF (0 kuota terpakai, baca counter kernel selama 2 detik)
RX_PATH="/sys/class/net/${WAN_IFACE}/statistics/rx_bytes"
if [ -r "$RX_PATH" ]; then
    RX1=$(cat "$RX_PATH")
    sleep 2
    RX2=$(cat "$RX_PATH")
    DL_MBPS=$(awk -v r1="$RX1" -v r2="$RX2" 'BEGIN { printf "%.2f", ((r2 - r1) * 8) / (2 * 1000000) }')
else
    DL_MBPS="0.00"
fi

# 5. Simpan 1 baris ke CSV
echo "${HOUR},${PROVIDER},${BAND},${CA_COUNT},${RSRP},${RSRQ},${SINR},${PING_MS},${DL_MBPS}" >> "$LOG_FILE"

# 6. Auto-rotate agar RAM tidak penuh
LINE_COUNT=$(wc -l < "$LOG_FILE")
if [ "$LINE_COUNT" -gt "$MAX_LINES" ]; then
    HEADER=$(head -n 1 "$LOG_FILE")
    tail -n $((MAX_LINES - 1)) "$LOG_FILE" > "${LOG_FILE}.tmp"
    { echo "$HEADER"; cat "${LOG_FILE}.tmp"; } > "$LOG_FILE"
    rm -f "${LOG_FILE}.tmp"
fi
