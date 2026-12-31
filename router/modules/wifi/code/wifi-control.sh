#!/bin/sh
# Inspect known access points and their connected clients without changing radio state.
exec 2>/dev/null
[ "$1" = inspect ] || { printf '{"ok":false,"err":"invalid"}\n'; exit 1; }
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
for wifi_lib in json-lib wifi-lib lease-lib; do
    [ -s "$ENODIA_DIR/$wifi_lib.sh" ] || { printf '{"ok":false,"err":"unavailable"}\n'; exit 1; }
    . "$ENODIA_DIR/$wifi_lib.sh"
done

wifi_cache || { printf '{"ok":false,"err":"unavailable"}\n'; exit 1; }
LEASES=/tmp/dhcp.leases
if [ "$2" = 2 ]; then
    command -v wlanconfig >/dev/null 2>&1 || { printf '{"ok":false,"err":"no-wlanconfig"}\n'; exit 0; }
    printf '{"ok":true,%s}\n' "$(ws_snapshot)"
    exit
fi

printf '{"ok":true,"peer":"%s","aps":' "$(wifi_peer_mac)"
for wifi_ifc in $(wifi_iface_list); do
    wifi_config_get "$wifi_ifc"
    wifi_ssid=$(wifi_ssid_of "$wifi_ifc")
    wifi_ssid=$(printf '%s' "$wifi_ssid" | tr '\n\037' '  ')
    wifi_on=0 wifi_br= wifi_band= wifi_hidden=0
    if [ -d "/sys/class/net/$wifi_ifc" ]; then
        wifi_on=1
        wifi_br=$(wifi_bridge_of "$wifi_ifc"); wifi_band=$(wifi_band_of "$wifi_ifc")
        wifi_hidden_of "$wifi_ifc" && wifi_hidden=1
    fi
    printf '%s' "$wifi_ifc"
    printf "$WIFI_FS%s" "$_wcf_sec" "$wifi_ssid" "$_wcf_mode" "$_wcf_net" "$_wcf_auth" "$_wcf_band" "$_wcf_off" "$_wcf_hidden" "$wifi_br" "$wifi_band" "$wifi_hidden" "$wifi_on"
    printf '\n'
done | wifi_ap_json 1
# Monitoring already supplies these same stations when its module is installed.
if [ "$2" = 1 ] && command -v wlanconfig >/dev/null 2>&1; then
    printf ',%s' "$(ws_snapshot)"
fi
printf '}\n'
