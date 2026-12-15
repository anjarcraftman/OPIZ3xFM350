#!/bin/sh
# =============================================================================
# FM350-GL Exclusive Self-Healing Watchdog v3 (OpenWrt OPIZ3xFM350)
# - Detects 0e8d:7101 / 0e8d:2000 crash/preloader recovery mode & backs off
# - Detects kernel rndis_host NETDEV WATCHDOG TX queue timeout immediately
# - Verifies true WAN link via ping -I eth1 (unaffected by proxy/VPN routes)
# - 3-level graduated recovery:
#     L1 (2 fails / TX hang) : Restart interface atc (ifdown/ifup)
#     L2 (4 fails)           : Soft-reboot modem via AT+CFUN=1,1 (locked)
#     L3 (AT dead / L2 fail) : USB port soft power-cycle (authorized 0 -> 1)
# - Anti-bootloop protection + 30-min periodic retry during tower outages
#
# Cron: * * * * * /usr/bin/fm350_watchdog.sh
# =============================================================================

IFACE=$(uci -q get fm350manager.settings.interface)
[ -z "$IFACE" ] && IFACE="atc"
WAN_DEV="eth1"
MODEM_DEV=$(uci -q get fm350manager.settings.device)
[ -z "$MODEM_DEV" ] && MODEM_DEV="/dev/ttyUSB4"
PING_TARGETS=$(uci -q get fm350manager.settings.watchdog_targets)
[ -z "$PING_TARGETS" ] && PING_TARGETS="1.1.1.1 8.8.8.8 9.9.9.9"

FAIL_FILE="/tmp/fm350_fail_count"
REBOOT_FILE="/tmp/fm350_reboot_count"
COOLDOWN_FILE="/tmp/fm350_last_action"
TXHANG_FILE="/tmp/fm350_last_txhang"
CAP_TIME_FILE="/tmp/fm350_cap_time"
LOCK_FILE="/tmp/fm350_watchdog.lock"
TAG="fm350-watchdog"

COOLDOWN_SEC=$(uci -q get fm350manager.settings.watchdog_cooldown)
[ -z "$COOLDOWN_SEC" ] && COOLDOWN_SEC=150
MIN_UPTIME_SEC=$(uci -q get fm350manager.settings.watchdog_min_uptime)
[ -z "$MIN_UPTIME_SEC" ] && MIN_UPTIME_SEC=60
MAX_MODEM_REBOOTS=$(uci -q get fm350manager.settings.watchdog_max_reboots)
[ -z "$MAX_MODEM_REBOOTS" ] && MAX_MODEM_REBOOTS=2
RETRY_CAP_SEC=1800      # After hitting reboot cap, allow 1 retry every 30 min

# Respect Watchdog disable toggle in FM350 Manager Configuration
if [ "$(uci -q get fm350manager.settings.watchdog_enabled)" = "0" ]; then
    exit 0
fi

# Prevent overlapping runs
exec 8>"$LOCK_FILE"
flock -n 8 || exit 0

# Respect manual disable
if [ "$(uci -q get network.$IFACE.disabled)" = "1" ]; then
    exit 0
fi

NOW=$(date +%s)

# Helper: find FM350-GL USB sysfs path and PID
find_fm350_usb() {
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        if [ "$(cat "$d/idVendor" 2>/dev/null)" = "0e8d" ]; then
            FM_SYS="$d"
            FM_PID="$(cat "$d/idProduct" 2>/dev/null)"
            return 0
        fi
    done
    FM_SYS=""
    FM_PID=""
    return 1
}

# Check 0: If FM350-GL is currently in crash/preloader mode, do NOT disturb it
if find_fm350_usb; then
    case "$FM_PID" in
        7101|2000)
            logger -t "$TAG" "FM350-GL sedang dalam mode recovery (0e8d:$FM_PID). Menunggu selesai..."
            exit 0
            ;;
    esac
fi

# Check cooldown timer
if [ -f "$COOLDOWN_FILE" ]; then
    LAST_ACTION=$(cat "$COOLDOWN_FILE" 2>/dev/null)
    if [ -n "$LAST_ACTION" ] && [ $((NOW - LAST_ACTION)) -lt "$COOLDOWN_SEC" ]; then
        exit 0
    fi
fi

# Check if interface is currently setting up (with anti-stuck-pending guard > 90s)
PENDING_FILE="/tmp/fm350_pending_since"
IF_STATUS=$(ifstatus "$IFACE" 2>/dev/null)
if echo "$IF_STATUS" | grep -q '"pending": true'; then
    PEND_START=$(cat "$PENDING_FILE" 2>/dev/null)
    if [ -z "$PEND_START" ]; then
        echo "$NOW" > "$PENDING_FILE"
        exit 0
    fi
    if [ $((NOW - PEND_START)) -lt 90 ]; then
        exit 0
    fi
    logger -t "$TAG" "Interface $IFACE macet di status pending > 90 detik! Memaksa restart interface..."
    rm -f "$PENDING_FILE" /tmp/fm350_atc_dialing
    date +%s > "$COOLDOWN_FILE"
    ifdown "$IFACE" >/dev/null 2>&1
    sleep 3
    ifup "$IFACE" >/dev/null 2>&1
    exit 0
else
    rm -f "$PENDING_FILE"
fi
if echo "$IF_STATUS" | grep -q '"up": true'; then
    IF_UPTIME=$(echo "$IF_STATUS" | sed -n 's/.*"uptime": \([0-9]*\).*/\1/p' | head -n 1)
    if [ -n "$IF_UPTIME" ] && [ "$IF_UPTIME" -lt "$MIN_UPTIME_SEC" ]; then
        exit 0
    fi
fi

# Connectivity probe bound directly to eth1 (fallback to default route if eth1 lacks IP)
is_online() {
    local has_eth1_ip=0
    ip -4 addr show dev "$WAN_DEV" 2>/dev/null | grep -q 'inet ' && has_eth1_ip=1
    for target in $PING_TARGETS; do
        if [ "$has_eth1_ip" -eq 1 ]; then
            if ping -I "$WAN_DEV" -c 2 -W 3 "$target" >/dev/null 2>&1; then
                return 0
            fi
        else
            if ping -c 2 -W 3 "$target" >/dev/null 2>&1; then
                return 0
            fi
        fi
    done
    return 1
}

if is_online; then
    OLD_FAIL=$(cat "$FAIL_FILE" 2>/dev/null)
    if [ -n "$OLD_FAIL" ] && [ "$OLD_FAIL" != "0" ]; then
        logger -t "$TAG" "Koneksi FM350-GL kembali normal."
    fi
    echo 0 > "$FAIL_FILE"
    echo 0 > "$REBOOT_FILE"
    rm -f "$CAP_TIME_FILE"
    exit 0
fi

# Ensure option1 driver is bound if USB 0e8d:7127 is present but ttyUSB4 missing
if [ -n "$FM_SYS" ] && [ "$FM_PID" = "7127" ] && [ ! -c "$MODEM_DEV" ]; then
    if [ -e /sys/bus/usb-serial/drivers/option1/new_id ]; then
        echo "0e8d 7127" > /sys/bus/usb-serial/drivers/option1/new_id 2>/dev/null
        sleep 2
    fi
fi

# Check 1: Fast-path detection for rndis_host NETDEV WATCHDOG TX queue hang
TX_HANG_LINE=$(dmesg | grep -E 'NETDEV WATCHDOG.*eth1.*transmit queue.*timed out' | tail -n 1)
TX_HANG_NEW=0
if [ -n "$TX_HANG_LINE" ]; then
    LAST_TXHANG=$(cat "$TXHANG_FILE" 2>/dev/null)
    if [ "$TX_HANG_LINE" != "$LAST_TXHANG" ]; then
        echo "$TX_HANG_LINE" > "$TXHANG_FILE"
        TX_HANG_NEW=1
        logger -t "$TAG" "Terdeteksi rndis_host TX queue timeout baru di kernel! Mempercepat pemulihan..."
    fi
fi

# Increment consecutive failure counter
FAIL_COUNT=$(cat "$FAIL_FILE" 2>/dev/null)
[ -z "$FAIL_COUNT" ] && FAIL_COUNT=0
FAIL_COUNT=$((FAIL_COUNT + 1))
[ "$TX_HANG_NEW" -eq 1 ] && [ "$FAIL_COUNT" -lt 2 ] && FAIL_COUNT=2
echo "$FAIL_COUNT" > "$FAIL_FILE"

logger -t "$TAG" "Ping WAN ($WAN_DEV) gagal (percobaan ke-$FAIL_COUNT)."

# Level 1: 2 consecutive fails (~2 min) or instant TX hang -> Restart interface atc
if [ "$FAIL_COUNT" -eq 2 ]; then
    logger -t "$TAG" "Level 1: Me-restart interface $IFACE..."
    date +%s > "$COOLDOWN_FILE"
    ifdown "$IFACE" >/dev/null 2>&1
    sleep 3
    ifup "$IFACE" >/dev/null 2>&1
    exit 0
fi

# Level 2 / Level 3: >= 4 consecutive fails (~4 min) -> Soft-reboot modem or USB soft power-cycle
if [ "$FAIL_COUNT" -ge 4 ]; then
    REBOOT_COUNT=$(cat "$REBOOT_FILE" 2>/dev/null)
    [ -z "$REBOOT_COUNT" ] && REBOOT_COUNT=0

    # Anti-bootloop cap with 30-min periodic retry
    if [ "$REBOOT_COUNT" -ge "$MAX_MODEM_REBOOTS" ]; then
        CAP_TIME=$(cat "$CAP_TIME_FILE" 2>/dev/null)
        if [ -z "$CAP_TIME" ]; then
            echo "$NOW" > "$CAP_TIME_FILE"
            logger -t "$TAG" "Batas maksimal reboot modem ($MAX_MODEM_REBOOTS x) tercapai. Hentikan loop (cek SIM/APN/sinyal); akan coba ulang otomatis tiap 30 menit."
            exit 0
        fi
        if [ $((NOW - CAP_TIME)) -lt "$RETRY_CAP_SEC" ]; then
            exit 0
        fi
        logger -t "$TAG" "30 menit berlalu saat offline — mencoba 1x pemulihan berkala..."
        echo "$NOW" > "$CAP_TIME_FILE"
    else
        REBOOT_COUNT=$((REBOOT_COUNT + 1))
        echo "$REBOOT_COUNT" > "$REBOOT_FILE"
    fi

    date +%s > "$COOLDOWN_FILE"
    AT_OK=0

    # Level 2: Try soft-reboot via locked AT+CFUN=1,1
    if [ -c "$MODEM_DEV" ] && [ -x /usr/bin/sms_tool ]; then
        logger -t "$TAG" "Level 2 ($REBOOT_COUNT/$MAX_MODEM_REBOOTS): Soft-reboot FM350-GL via AT+CFUN=1,1..."
        if /usr/bin/sms_tool -d "$MODEM_DEV" at "AT+CFUN=1,1" >/dev/null 2>&1; then
            AT_OK=1
            sleep 35
        fi
    fi

    # Level 3 fallback: If AT port dead/unresponsive, perform USB authorized 0 -> 1 soft power-cycle
    if [ "$AT_OK" -eq 0 ] || [ ! -c "$MODEM_DEV" ]; then
        if find_fm350_usb && [ -w "$FM_SYS/authorized" ]; then
            logger -t "$TAG" "Level 3: Port AT tidak merespons — menjalankan USB soft power-cycle pada $FM_SYS..."
            echo 0 > "$FM_SYS/authorized" 2>/dev/null
            sleep 3
            echo 1 > "$FM_SYS/authorized" 2>/dev/null
            sleep 35
        else
            logger -t "$TAG" "Peringatan: Perangkat USB FM350-GL tidak ditemukan di sysfs."
        fi
    fi

    # Re-ensure option1 bound, IRQ pinned, and bring interface back up
    if [ -e /sys/bus/usb-serial/drivers/option1/new_id ]; then
        grep -q "0e8d 7127" /sys/bus/usb-serial/drivers/option1/new_id 2>/dev/null || \
            echo "0e8d 7127" > /sys/bus/usb-serial/drivers/option1/new_id 2>/dev/null
    fi
    [ -x /usr/bin/opiz3-irq-pin.sh ] && /usr/bin/opiz3-irq-pin.sh >/dev/null 2>&1

    ifdown "$IFACE" >/dev/null 2>&1
    sleep 3
    ifup "$IFACE" >/dev/null 2>&1
    echo 0 > "$FAIL_FILE"
    date +%s > "$COOLDOWN_FILE"
    logger -t "$TAG" "Pemulihan selesai. Masuk cooldown ${COOLDOWN_SEC}s."
    exit 0
fi
