#!/bin/sh
# =============================================================================
# OpenWrt OPIZ3xFM350 Dynamic Hardware-Aware IRQ Pinning & USB Power Hardening
#
# Allwinner H618 4-Core Allocation (No Docker):
#   CPU 0 (mask 1) : OS, MicroSD (sunxi-mmc #1), eth0 (LAN), USB Wi-Fi 2.4G
#   CPU 1 (mask 2) : Dedicated Wi-Fi 5GHz (Unisoc UWE5622 SDIO sunxi-mmc #2)
#   CPU 2 (mask 4) : Dedicated Fibocom FM350-GL USB EHCI controller (dynamic!)
#   CPU 3 (mask 8) : Userland Heavy Services (OpenClash, AdGuard, Tailscale, WebDroidX)
# =============================================================================

TAG="opiz3-tuning"

pin_irq_by_name() {
    local pattern="$1"
    local mask="$2"
    local label="$3"
    local irq
    irq=$(awk -v pat="$pattern" '$0 ~ pat {gsub(":","",$1); print $1; exit}' /proc/interrupts)
    if [ -n "$irq" ] && [ -w "/proc/irq/$irq/smp_affinity" ]; then
        echo "$mask" > "/proc/irq/$irq/smp_affinity" 2>/dev/null
        logger -t "$TAG" "Pinned $label ($pattern, IRQ $irq) -> mask $mask"
    fi
}

# 1. Disable USB autosuspend on ALL EHCI root hubs & attached USB devices
for d in /sys/bus/usb/devices/usb* /sys/bus/usb/devices/[0-9]-[0-9]*; do
    [ -d "$d" ] || continue
    case "$d" in
        *:*) continue ;;
    esac
    [ -w "$d/power/control" ] && echo "on" > "$d/power/control" 2>/dev/null
    [ -w "$d/power/autosuspend" ] && echo "-1" > "$d/power/autosuspend" 2>/dev/null
    [ -w "$d/power/autosuspend_delay_ms" ] && echo "-1" > "$d/power/autosuspend_delay_ms" 2>/dev/null
done

# 2. Wi-Fi 5GHz (Allwinner H618 MMC1 SDIO = GICv2 hwirq 68) -> CPU 1 (mask 2)
#    MicroSD (MMC0 = GICv2 hwirq 67) -> CPU 0 (mask 1)
IRQ_WIFI5=$(awk '/GICv2[[:space:]]+68[[:space:]]+.*sunxi-mmc/ {gsub(":","",$1); print $1; exit}' /proc/interrupts)
[ -z "$IRQ_WIFI5" ] && IRQ_WIFI5=$(awk '/sunxi-mmc/ {irq=$1} END {gsub(":","",irq); print irq}' /proc/interrupts)
if [ -n "$IRQ_WIFI5" ] && [ -w "/proc/irq/$IRQ_WIFI5/smp_affinity" ]; then
    echo 2 > "/proc/irq/$IRQ_WIFI5/smp_affinity" 2>/dev/null
    logger -t "$TAG" "Pinned Wi-Fi 5GHz (sunxi-mmc GICv2-68, IRQ $IRQ_WIFI5) -> CPU1 (mask 2)"
fi
IRQ_SD=$(awk '/GICv2[[:space:]]+67[[:space:]]+.*sunxi-mmc/ {gsub(":","",$1); print $1; exit}' /proc/interrupts)
if [ -n "$IRQ_SD" ] && [ -w "/proc/irq/$IRQ_SD/smp_affinity" ]; then
    echo 1 > "/proc/irq/$IRQ_SD/smp_affinity" 2>/dev/null
    logger -t "$TAG" "Pinned MicroSD (sunxi-mmc GICv2-67, IRQ $IRQ_SD) -> CPU0 (mask 1)"
fi

# 3. Dynamically detect FM350-GL (VID 0e8d) USB bus -> pin EHCI IRQ to CPU 2 (mask 4)
FM_BUS=""
for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] || continue
    if [ "$(cat "$d/idVendor" 2>/dev/null)" = "0e8d" ]; then
        devbase=$(basename "$d")
        busnum=$(echo "$devbase" | cut -d'-' -f1)
        [ -n "$busnum" ] && FM_BUS="usb${busnum}"
        break
    fi
done

if [ -n "$FM_BUS" ]; then
    pin_irq_by_name "ehci_hcd:${FM_BUS}" "4" "FM350-GL ($FM_BUS)"
fi

# 4. Dynamically detect USB Wi-Fi 2.4G (AIC8800 VID a69c or any non-FM350 USB hub) -> CPU 0 (mask 1)
for bus in usb1 usb2 usb3; do
    [ "$bus" = "$FM_BUS" ] && continue
    pin_irq_by_name "ehci_hcd:${bus}" "1" "USB Host ($bus)"
done

# 5. Ethernet LAN (eth0) -> CPU 0 (mask 1)
pin_irq_by_name "eth0" "1" "LAN eth0"

# 6. Tune RNDIS eth1 queue length & RPS (keep CPU1 free for Wi-Fi 5GHz)
if [ -d /sys/class/net/eth1 ]; then
    ip link set dev eth1 txqueuelen 1000 2>/dev/null
    for rxq in /sys/class/net/eth1/queues/rx-*/rps_cpus; do
        [ -w "$rxq" ] && echo "c" > "$rxq" 2>/dev/null
    done
fi
if [ -d /sys/class/net/eth0 ]; then
    for rxq in /sys/class/net/eth0/queues/rx-*/rps_cpus; do
        [ -w "$rxq" ] && echo "9" > "$rxq" 2>/dev/null
    done
fi

exit 0
