#!/bin/sh
# A display name follows the logical network, including while its bridge is down.
# No address, interface index or friendly name ever becomes a routing key.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
STORE="$ENODIA_STATE/.net-names"
for lib in daemon-lib label-lib json-lib wifi-lib; do
    [ -f "$ENODIA_DIR/$lib.sh" ] || exit 1
    . "$ENODIA_DIR/$lib.sh"
done
NN_RE='^[A-Za-z0-9_]+$'
nn_map() {
    # Old netifd creates br-<network> for type=bridge. An explicit device
    # wins. Two owners of one bridge cannot be told apart by a station.
    uci -q show network 2>/dev/null | awk -F"[.=]" '
    /^network\.[A-Za-z0-9_]+=interface$/ { ids[++n]=$2; next }
    /^network\.[A-Za-z0-9_]+\.(device|ifname|type)=/ {
        v=substr($0,index($0,"=")+1); gsub(/^\047|\047$/,"",v)
        a[$2,$3]=v
    }
    END {
        for(i=1;i<=n;i++){
            k=ids[i]; b=a[k,"device"]
            if(b=="") b=a[k,"type"]=="bridge" ? "br-" k : a[k,"ifname"]
            if(b~/^br-[A-Za-z0-9_.-]+$/){ bridge[k]=b; count[b]++ }
        }
        for(i=1;i<=n;i++){ k=ids[i]; b=bridge[k]; if(count[b]==1) print k,b }
    }'
}
nn_list() { lbl_list "$STORE" "$NN_RE"; }
nn_json() {
    _nn_names=$(nn_list)
    _nn_sep=''
    printf '['
    while read -r _nn_id _nn_br; do
        [ -n "$_nn_br" ] || continue
        _nn_name=$(printf '%s\n' "$_nn_names" | awk -F'\t' -v k="$_nn_id" '($1"")== (k""){print $2}')
        _nn_cidr=$(wifi_bridge_net "$_nn_br")
        printf '%s{"id":"%s","br":"%s","net":"%s","name":"%s"}' "$_nn_sep" "$_nn_id" "$_nn_br" \
            "$(printf %s "$_nn_cidr" | jtxt 32)" "$(printf %s "$_nn_name" | jtxt 96)"
        _nn_sep=,
    done <<EOF
$(nn_map)
EOF
    printf ']\n'
}
nn_set() {
    case "$1" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
    _nn_new=$(lbl_san "$2")
    [ -n "$_nn_new" ] || [ -z "$(printf %s "$2" | tr -d ' \t\r\n')" ] || return 1
    [ "$(printf %s "$_nn_new" | wc -c)" -le 96 ] && [ "$(printf %s "$_nn_new" | jtrim)" = "$_nn_new" ] || return 1
    lbl_lock_take "$LBL_NET_NAMES_LOCK" "$LBL_NET_NAMES_HOLDERS" || return 1
    trap 'lbl_lock_drop_owned "$LBL_NET_NAMES_LOCK"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    nn_map | grep -q "^$1 " || return 1
    lbl_write "$STORE" "$1" "$_nn_new" "$NN_RE" ''
}
case "$1" in
    list) nn_list ;;
    json) nn_json ;;
    validate)
        # Dormant keys are valid. Reject duplicates, invalid UTF-8 and any
        # input that would be silently changed by the canonical reader.
        [ -f "$2" ] && [ ! -L "$2" ] && [ "$(wc -c < "$2")" -le 65536 ] || exit 1
        _nn_rows=$(lbl_list "$2" "$NN_RE" | jtrim)
        printf '%s\n' "$_nn_rows" | LC_ALL=C awk -F'\t' 'NF!=2 || length($2)>96 {exit 1}' || exit 1
        [ "$_nn_rows" = "$(cat "$2")" ] && [ "$(printf '%s\n' "$_nn_rows" | wc -c)" -eq "$(wc -c < "$2")" ] ;;
    set|del)
        if [ "$1" = del ]; then set -- set "$2" ''; fi
        if [ "$#" = 3 ] && nn_set "$2" "$3"; then echo 'Имя подсети сохранено'
        else echo 'Не удалось сохранить имя подсети'; exit 1; fi ;;
    *) exit 1 ;;
esac
