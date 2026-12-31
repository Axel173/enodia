#!/bin/sh
# transport.sh — ОРКЕСТРАТОР транспортов VPN (тонкий слой НАД плагинами transport-*).
#
# ИДЕЯ (чистая плагинная модель, чтобы добавлять транспорты дёшево — xray, hysteria2, …):
#   * Плагин транспорта (transport-awg.sh / xray-transport.sh / …) несёт ОДИН контракт
#     up|down|health|failover|status и отвечает ТОЛЬКО за СВОЮ несущую:
#       up   — взять default в table 1000 (+ FORWARD/MASQUERADE/DNS своей схемы);
#       down — ЧИСТО отпустить несущую -> fail-open в прямой (НЕ решает, что поднять следом!).
#   * Что поднять следующим (cross awg<->xray<->…) решает ЭТОТ оркестратор, а НЕ плагин.
#   * Маркировка (mark-core: ipset->MARK + ip rule fwmark->table) — ОБЩАЯ, держим отдельно.
#
# РЕЕСТР транспортов — $REGISTRY (порядок = приоритет для cross-перебора). Добавить
# hysteria2 = одна строка в $REGISTRY + ветки в plugin_for()/transport_ready(). Всё
# остальное (меню, heal, watchdog) пойдёт через этот оркестратор без правок.
#
# БЕЗОПАСНОСТЬ: всё на ip rule fwmark -> table 1000. Любой down/смерть несущей = fail-open
# в main (прямой), не блэкхол. Оркестратор НЕ трогает awg0-интерфейс при switch (тёплый
# резерв сохраняется — down плагина снимает лишь маршрутизацию, не интерфейс).
#
# Команды:
#   transport.sh active            — текущий активный транспорт (.transport)
#   transport.sh configured        — НАСТРОЕН ли транспорт вообще: 0 да · 1 НЕТ ни одного
#                                    (установка «только панель») · 2 старая копия скрипта
#   transport.sh names             — ВСЕ известные имена транспортов (SELECTABLE), без проверки
#                                    готовности: единственный ответ на «а такой транспорт бывает?»
#   transport.sh ready [<name>]    — может ли <name> (деф. active) ПОДНЯТЬСЯ на этом роутере:
#                                    0 да · 1 НЕТ (нет бинаря/конфига/ядро не умеет) · 2 старая копия
#   transport.sh list              — ГОТОВЫЕ к включению транспорты (бинарь + конфиг + ядро)
#   transport.sh installed [<name>]— у кого на месте БИНАРИ (без конфига и без «умеет ли ядро»):
#                                    разница с list и есть причина «стоит, а включить нельзя».
#                                    С именем — про ОДИН транспорт и КОДОМ: 0 да · 1 нет · 2 старая копия
#   transport.sh next <name>       — следующий ГОТОВЫЙ транспорт != <name> (для cross)
#   transport.sh up [<name>]       — поднять несущую <name> (деф. active) поверх mark-core
#   transport.sh down [<name>]     — отпустить несущую <name> (деф. active) -> fail-open в прямой
#   transport.sh switch <name> [--home]  — отпустить текущую несущую, поднять <name>, записать
#                                    .transport; с --home ещё и .transport-home («выбрал человек»)
#   transport.sh health [<name>]   — здоровье несущей (деф. active): 0 здоров / 1 нет
#   transport.sh live              — живо ли что-то из снимаемого «Отключить VPN»: 0 да / 1 нет (доводчик выключения)
#   transport.sh failover [<name>] — перебор резервов ВНУТРИ транспорта (деф. active)
#   transport.sh slots-up          — поднять несущие ВСЕХ включённых слотов (boot/heal)
#   transport.sh slots-down        — опустить их же (vpn-toggle off: «выключено» = как после ребута с флагом)
#   transport.sh slot-up <id>      — поднять несущую слота; slot-down <id> — отпустить (→ fallback)
#   transport.sh slot-health <id>  — жив ли доп-выход (0 жив / 1 просел / 2 плагин не умеет)
#   transport.sh slot-probe <id>   — снятый выход: проба без перепроводки (0 вернули · 1 нет · 3 ключ занят · 4 несущая не встала · 5 уже есть · 6 выход сменили · 2 не умеет)
#   transport.sh slot-iface <id>   — имя несущей доп-выхода (учёт трафика); пусто = считать нечем
#   transport.sh slot-age <id>     — сколько секунд живёт демон несущей выхода (сторож: совсем молодую не судят); пусто = неизвестно
#   transport.sh slot-list         — транспорты, готовые нести доп-выход (см. slot_ready)

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
TRANSPORT_FLAG="$ENODIA_STATE/.transport"
MARK_CORE="$ENODIA_DIR/mark-core.sh"
# Лок «идёт ручная смена несущей» — ТОТ ЖЕ файл, что берёт switch-vpn.sh при смене страны, и на
# который смотрят heal.sh (выходит) и watchdog.sh (выходит). До сих пор его брал только
# switch-vpn, а cmd_switch (панель «включить ByeDPI/Zapret/xray», proto-install, cross сторожа) —
# нет. Окно между `down` старого и `up` нового при этом ничем не защищено: `.transport` ещё
# указывает на СНИМАЕМЫЙ транспорт, и тик сторожа успевает позвать его health/failover, а те
# честно переподнимают несущую (byedpi reup_carrier, xray/hy2 ФАЗА 0) вместе с `default dev xtun`
# в table 1000 — ПОВЕРХ уже поднятой новой. Итог: осиротевшие демоны на socks 10808 и таблица,
# смотрящая в чужую несущую (класс Б4-5). Берём лок на всё переключение.
SWITCH_LOCK=/tmp/enodia-switching.lock
# Где лежит бинарь (store-lib.sh). Оркестратору это нужно для ОБЕИХ проверок готовности:
# «бинаря нет» и «бинарь на выдернутой флешке» обязаны читаться ОДИНАКОВО — как «транспорт не
# готов», после чего работает штатный fail-open. Без накопителя — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
command -v ct_flush_slot >/dev/null 2>&1 || ct_flush_slot() { :; }
command -v slot_rules_show >/dev/null 2>&1 || slot_rules_show() { ip rule show 2>/dev/null; }
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/selection-journal.sh" ]; then . "$ENODIA_DIR/selection-journal.sh"; fi
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v sel_pending >/dev/null 2>&1 || sel_pending() { return 1; }
command -v sel_pair_pending >/dev/null 2>&1 || sel_pair_pending() { return 1; }
command -v switch_holder_mark >/dev/null 2>&1 || switch_holder_mark() { ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }
command -v bin_check_exec >/dev/null 2>&1 || bin_check_exec() { [ -x "$2" ]; }

# Реестр: порядок приоритета и cross-перебора. Порядок = приоритет cross («awg» как
# надёжная база первой). xray и hy2 на флеше взаимоисключающи (см. transport_ready). byedpi
# (локальный DPI-десинк без VPS) — ПОСЛЕДНИЙ в cross: дешёвый fallback, но покрытие частичное
# (ISP-зависимое), потому VPS-транспорты пробуем раньше, byedpi — перед уходом в прямой режим.
REGISTRY="awg xray hy2 byedpi trusttunnel masque"

# СЕЛЕКТОР (что показывать/переключать вручную) = реестр + zapret. zapret (nfqws-десинк
# направо БЕЗ VPS) — ПСЕВДО-транспорт: он не socks и НЕ участвует в авто-cross/failover (его
# нет в REGISTRY → watchdog никогда не прыгнет в безтуннельный режим сам), но пользователь
# может ВРУЧНУЮ выбрать его как несущую (весь трафик напрямую, заблок-категории пробивает
# nfqws на форварде). В отличие от xray/hy2/byedpi (делят socks 10808 ⇒ АКТИВЕН один за раз,
# хотя лежать на флеше могут рядом) zapret ставится ОРТОГОНАЛЬНО (~0.13 МБ) и работает поверх
# любого набора. Готовность = бинарь nfqws.
SELECTABLE="$REGISTRY zapret"

# ВЕЗЁТ ЛИ ТРАНСПОРТ ТРАФИК ПО МАРКЕ (0 да · 1 нет) — единственный ответ на роутер.
# Спрашивают те, кто рассуждает «снял марку = выключил»: тумблер панели (`vpn-toggle off`) и
# rule-heal сторожа. У zapret марок НЕТ ВООБЩЕ — трафик идёт напрямую, mark-core его сеты
# пропускает, а пробивает их nfqws на форварде ⇒ снятие `ip rule` для него полный no-op:
# тумблер писал «VPN выключён», десинк работал дальше и через 10 с поллинга возвращался в ON
# (тестер, 18.08.2026). Список ЯВНЫЙ, а не "$REGISTRY": сегодня они совпадают, но REGISTRY —
# про ПОРЯДОК cross-перебора, а этот — про способ доставки трафика; совпадение двух смыслов
# не делает их одним. Держать копию у каждого рассуждающего нельзя: шестой транспорт допишут
# в одном месте и забудут в двух.
MARKING="$REGISTRY"
cmd_marking() {
    [ -n "$1" ] || return 1
    for _mk in $MARKING; do [ "$_mk" = "$1" ] && return 0; done
    return 1
}

# Имя транспорта -> путь плагина (явная карта: имена файлов исторически разные —
# transport-awg.sh, но xray-transport.sh; сводим тут, без переименований).
#
# ЧУЖОЙ СКРИПТ ЗОВЁМ ТОЛЬКО `sh <путь>`, А ГАРД — ПО НАЛИЧИЮ ФАЙЛА (`-f`), НЕ ПО БИТУ `-x`.
# Бит исполнения нам не принадлежит: chmod на накопителе с exFAT/NTFS молча не делает ничего
# (это уже учтено в gh-update при закачке бинарей), точечный `--push` кладёт файл 644 (поймано
# на железе у clock-lib.sh), а откат из .gh-backup возвращает права такими, какими их сняли.
# Цена ошибки НЕСИММЕТРИЧНА: `[ -x "$p" ] && "$p" up` на слетевшем бите — это ТИХИЙ отказ с
# кодом 0 (несущая не поднята, маркировки нет, а звавший рапортует успех), тогда как через `sh`
# бит не нужен вовсе и работает ЛЮБАЯ копия файла. +x остаётся нужен ровно там, где запускаем НЕ
# мы и гарда быть не может: cron-строки и CGI панели (их исполняет uhttpd). Следит проверка C27.
plugin_for() {
    case "$1" in
        awg)    echo "$ENODIA_DIR/transport-awg.sh" ;;
        xray)   echo "$ENODIA_DIR/xray-transport.sh" ;;
        hy2)    echo "$ENODIA_DIR/transport-hy2.sh" ;;
        masque) echo "$ENODIA_DIR/transport-masque.sh" ;;
        trusttunnel)    echo "$ENODIA_DIR/transport-trusttunnel.sh" ;;
        byedpi) echo "$ENODIA_DIR/transport-byedpi.sh" ;;
        # zapret — псевдо-транспорт: сам zapret.sh несёт контракт up|down|health|failover
        # (адаптеры над on/off/apply + прямой DNS). См. zapret.sh «транспорт-адаптер».
        zapret) echo "$ENODIA_DIR/zapret.sh" ;;
        *)      echo "" ;;
    esac
}

# The target manifest determines which installed plugins the swap retires.
cmd_rollback_guard() (
    selected=$(active)
    carriers=
    if [ -s "$ENODIA_STATE/.slots" ]; then
        if [ -f "$SLOTS_SH" ]; then
            carriers=$(sh "$SLOTS_SH" carriers) || return 1
        else
            carriers=$(awk -F '\t' '$1 ~ /^([2-9]|1[0-3])$/ && $6=="on" {print $3}' "$ENODIA_STATE/.slots") || return 1
        fi
    fi
    for kind in $selected $carriers; do
        [ "$kind" != none ] || continue
        plugin=$(plugin_for "$kind")
        if [ -z "$plugin" ] || ! awk -v file="${plugin##*/}" '
            {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if ($0==file) found=1}
            END {exit !found}' "$1"; then
            if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
            if command -v nf_lang >/dev/null 2>&1 && [ "$(nf_lang)" = en ]; then
                echo "[rollback] STOP: The snapshot lacks $kind. Select a supported main transport and remove the exits using $kind before rollback."
            else
                echo "[rollback] СТОП: снимок не поддерживает $kind. Выберите поддерживаемый основной транспорт и удалите выходы с $kind перед откатом."
            fi
            return 1
        fi
    done
    return 0
)

# Готов ли транспорт к подъёму: плагин установлен + есть его секрет-конфиг.
transport_ready() {
    p=$(plugin_for "$1"); [ -n "$p" ] && [ -f "$p" ] || return 1
    transport_installed "$1" || return 1
    transport_raisable "$1"
}
# Второй вопрос готовности: программы УЖЕ на месте (transport_installed) — есть ли конфиг и умеет ли ядро. Отдельно, потому что
# сводка `summary` спрашивает «установлен» один раз на оба своих ответа; предикат у неё и у `list` один — этот.
transport_raisable() {
    case "$1" in
        # awg — БАЗА, но awg.conf мог появиться позже (залили конфиг страны через «Серверы»).
        awg)  [ -s "$ENODIA_STATE/awg.conf" ] ;;
        # Для альтов требуем И секрет-конфиг: осиротевший конфиг на флеше не должен выдавать
        # транспорт за готовый, а бинарь без конфига — тем более.
        xray) [ -s "$ENODIA_STATE/xray.json" ] ;;
        hy2)  [ -s "$ENODIA_STATE/hysteria.yaml" ] ;;
        trusttunnel|masque) cmd_require_config "$1" >/dev/null ;;
        # byedpi — БЕЗ секрет-конфига (нет VPS): десинк локальный, бинарей достаточно.
        # Десинк-аргументы опциональны (.byedpi-args или дефолт).
        byedpi) bin_check_exec byedpi "$(bin_path byedpi)" ;;
        # zapret — БЕЗ конфига, но требует сборку iptables, УМЕЮЩУЮ NFQUEUE: на AX3600 (ядро 4.4,
        # iptables 1.6.2 без libxt_NFQUEUE) бинарь есть, а правило перехвата не поставить —
        # «готов» там означало бы «предложи человеку транспорт, который не встанет». Ответ у
        # плагина (verb nfq-ok), он же его кэширует; плагина нет/верб не знает (старая копия) —
        # не сужу, оставляю как раньше.
        zapret) _zp=$(plugin_for zapret)
                if [ -f "$_zp" ]; then sh "$_zp" nfq-ok >/dev/null 2>&1 || [ "$?" = 2 ]; else :; fi ;;
        *)    return 1 ;;
    esac
}

# ЧТО ЛЕЖИТ НА РОУТЕРЕ — только БИНАРИ, без конфига и без «а умеет ли это ядро». Вопрос ОТДЕЛЬНЫЙ
# от `transport_ready`, и разница видна человеку глазами: «Компоненты» показывают ПОСТАВЛЕН, а
# включить нельзя. Причин ровно три — не поставлен · поставлен, но нет сервера · поставлен, но на
# этом роутере невозможен — и панель обязана назвать ту, что есть, вместо общего «не установлен»
# (жалоба 15.08.2026 на AX3600: AmneziaWG и Zapret стоят, а пикер звал их в «Компоненты», где
# первому нечего ставить, а второму установка не поможет никогда).
# Знание «какой бинарь несёт транспорт» живёт ЗДЕСЬ, в одном месте: `transport_ready` выше зовёт
# нас первым шагом, второй копии списка в проекте нет.
# Cache `bin_path hev` once per invocation so `summary` does not fork for xray, hy2 and byedpi separately.
_ti_hev_ok() {
    if [ -z "${_ti_hev_c:-}" ]; then
        [ -x "$(bin_path hev)" ] && _ti_hev_c=1 || _ti_hev_c=0
    fi
    [ "$_ti_hev_c" = 1 ]
}
transport_installed() {
    [ -f "$(plugin_for "$1")" ] || return 1
    case "$1" in
        # ОБА бинаря: amneziawg-go (ДЕМОН несущей awg0) И awg (CLI amneziawg-tools — им
        # awg_setup.sh делает `awg setconf awg0`, без него awg0 НЕ встаёт). Раньше проверяли лишь
        # amneziawg-go: при половинной установке (демон докачался, а awg-CLI пропал — реальный
        # кейс из proto-install) list/switch/next считали awg «готовым», и switch awg РОНЯЛ
        # рабочую несущую. awg-база РЕЗИДЕНТНА всегда ($ENODIA_DIR, без bin_path): поднимается на
        # буте раньше любого монтирования, несёт «доступ домой» (awgs0 — тот же демон) и служит
        # последним рубежом failover, поэтому на съёмный носитель её не выносят вовсе.
        awg)    [ -f "$ENODIA_DIR/awg_setup.sh" ] &&
                 [ -x "${BIN_RESIDENT:-$ENODIA_BIN}/amneziawg-go" ] && [ -x "${BIN_RESIDENT:-$ENODIA_BIN}/awg" ] ;;
        # Бинарь ищем через bin_path — «его нет» и «он на выдернутой флешке» тут ОДИН И ТОТ ЖЕ
        # ответ, и это правильно: и там, и там подниматься нечем.
        # hev is part of the carrier, not an extra: both refuse to start without it (also Xray with TCP REDIRECT — UDP rides hev).
        xray)   [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && [ -f "$ENODIA_DIR/hev.yaml" ] &&
                 [ -x "$(bin_path xray)" ] && _ti_hev_ok ;;
        hy2)    [ -f "$ENODIA_DIR/hev.yaml" ] && [ -x "$(bin_path hysteria)" ] && _ti_hev_ok ;;
        masque) [ -f "$ENODIA_DIR/masque.sh" ] && [ -x "$(bin_path usque)" ] ;;
        trusttunnel) [ -f "$ENODIA_DIR/trusttunnel-profile.sh" ] && [ -x "$(bin_path trusttunnel-client)" ] ;;
        # byedpi несёт трафик через общий hev (tun2socks-слой) — без него он не транспорт.
        byedpi) [ -f "$ENODIA_DIR/hev.yaml" ] && [ -x "$(bin_path byedpi)" ] && _ti_hev_ok ;;
        # zapret работает на форварде через NFQUEUE, а не через socks ⇒ hev ему не нужен.
        # …and its kernel side, answered by the owner of the kernel package (nfq-platform.sh `ready`: a native kernel needs nothing;
        # else the cache, or the person's intent and the bundle to rebuild it — zapret.sh nfq_installed asks the same). Asked
        # straight, not through the plugin: the status poll asks this every 10 s, and starting zapret.sh for it cost 3× per poll.
        zapret) [ -x "$(bin_path nfqws)" ] || return 1
                [ -f "$ENODIA_DIR/nfq-platform.sh" ] && sh "$ENODIA_DIR/nfq-platform.sh" ready >/dev/null 2>&1 ;;
        *)      return 1 ;;
    esac
}

command -v dl_read_state_word >/dev/null 2>&1 || dl_read_state_word() { DL_STATE_WORD=$(tr -d ' \t\r\n' 2>/dev/null < "$1") || :; }
flat_word_v() { dl_read_state_word "$1"; _fw_v=$DL_STATE_WORD; }
flat_word() { flat_word_v "$1"; printf '%s' "$_fw_v"; }
active() { flat_word "$TRANSPORT_FLAG"; }
# The transport that carries: `.transport`, or — without the file — AmneziaWG when its config is there (the layout from before
# multi-transport; why only with the config — at cmd_up). Asked by the bring-up and by the restart.
implied() { _imt=$(active); [ -n "$_imt" ] || { [ -s "$ENODIA_STATE/awg.conf" ] && _imt=awg; }; echo "$_imt"; }

# A selected AWG may be in FAILOPEN and still needs its handshake monitor.
# On another carrier, keep a reserve only if we can choose it for the return home.
cmd_awg_needed() {
    [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 1
    case "${1:-$(implied)}" in
        awg) return 0 ;;
        ''|none) return 1 ;;
    esac
    [ "$(flat_word "$ENODIA_STATE/.transport-home")" = awg ] &&
        [ "$(flat_word "$ENODIA_STATE/.failover-mode")" = home ] || return 1
    # An explicit component restart with no named server leaves the working copy to the plugin.
    [ "${2:-}" = restart ] && [ ! -s "$ENODIA_STATE/.active" ] && return 0
    cmd_ready awg choose >/dev/null 2>&1
}

cmd_prune_awg() {
    cmd_awg_needed || cmd_cold awg
}

# Reconcile only for the holder that called us. The switch lock stays live
# while that holder's descendants do its work (daemon-lib.sh).
cmd_reserve_awg() {
    case "${ENODIA_SWITCH_HOLDER:-}" in ''|*[!0-9]*|0) return 1 ;; esac
    [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$ENODIA_SWITCH_HOLDER" ] || return 1
    _ra_t=$(active)
    [ -n "$_ra_t" ] && [ "$_ra_t" != awg ] && [ "$_ra_t" = "$1" ] || return 0
    if ip link show awg0 >/dev/null 2>&1; then
        cmd_prune_awg
    elif cmd_awg_needed "$_ra_t"; then
        rewarm_awg
    fi
}

watchdog_direct() {
    [ "$(cat /tmp/enodia-watchdog.state 2>/dev/null)" = FAILOPEN ] ||
        [ "$(cat /tmp/enodia-watchdog.xstate 2>/dev/null)" = FAILED ]
}

cmd_rewarm() {
    [ "$1" = awg ] || return 1
    _rw_t=$(implied)
    # Code 3 is a policy decline. A warm process can linger until the next tick
    # after leaving home mode, so its presence alone cannot authorize a restart.
    [ "$_rw_t" != awg ] && cmd_awg_needed "$_rw_t" restart || return 3
    rewarm_awg
}

rewarm_awg() {
    _rw_replay=repair
    if watchdog_direct; then
        _rw_replay=rules
    fi
    _rw_p=$(plugin_for awg)
    [ -f "$_rw_p" ] && sh "$_rw_p" rewarm "$_rw_replay"
}

# One more pass after a refused write (a busy xtables lock). A second failure never holds the carrier back: refusing `up` took the VPN away
# for the sake of an exit's rule, and a softer verdict needed a second judge of the marks (3 review rounds, s.37). The watchdog heals the rest.
apply_marking() { [ -f "$MARK_CORE" ] && { sh "$MARK_CORE" || sh "$MARK_CORE"; } >/dev/null 2>&1; }

cmd_require_config() {
    _rct=${1:-$(implied)}
    # Only explicit On needs installation advice. An unavailable program drive still follows
    # the usual recovery path, but it cannot explain a missing plugin or the resident AWG pair.
    if [ "${2:-}" = on ] && [ -n "$_rct" ] && [ "$_rct" != none ] && ! transport_installed "$_rct"; then
        _rc_store=none
        if [ "$_rct" != awg ] && [ -f "$(plugin_for "$_rct")" ] && command -v store_state >/dev/null 2>&1; then
            _rc_store=$(store_state)
        fi
        if [ "$_rc_store" != lost ] && [ "$_rc_store" != ro ]; then
            _rcn=$(cmd_label "$_rct")
            if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
            if command -v nf_lang >/dev/null 2>&1 && [ "$(nf_lang)" = en ]; then
                echo "$_rcn is not installed. Install it in Components or choose another protocol."
            else
                echo "$_rcn не установлен. Поставьте его в «Компонентах» или выберите другой протокол."
            fi
            return 4
        fi
    fi
    # An empty selection after deleting it on a pre-.transport installation still means AWG.
    [ -n "$_rct" ] || { [ ! -f "$ENODIA_STATE/.active" ] || _rct=awg; }
    case "$_rct" in
        awg) _rca=.active; _rcd=configs; _rce=conf; _rcl=awg.conf; _rcn=AmneziaWG ;;
        xray) _rca=.xray-active; _rcd=xray-configs; _rce=json; _rcl=xray.json; _rcn=Xray ;;
        hy2) _rca=.hy2-active; _rcd=hy2-configs; _rce=yaml; _rcl=hysteria.yaml; _rcn=Hysteria2 ;;
        masque)
            _rcm=$ENODIA_STATE/.masque-profile
            [ -s "$_rcm" ] && [ ! -L "$_rcm" ] && [ "$(stat -c %a "$_rcm")" = 600 ] && return 0
            echo "Сначала получите WARP · MASQUE."; return 1 ;;
        trusttunnel)
            _ttn=$(head -n1 "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null)
            case "$_ttn" in ""|*[!A-Za-z0-9_.-]*) return 1 ;; esac
            [ -s "$ENODIA_STATE/trusttunnel-configs/$_ttn.toml" ]; return $? ;;
        *) return 0 ;;
    esac
    if [ "$_rct:${2:-}" = xray:choose ] && (
        [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && . "$ENODIA_DIR/xray-profile-lib.sh" &&
            command -v xp_file_unsupported_transport >/dev/null 2>&1 &&
            xp_file_unsupported_transport "$ENODIA_STATE/xray.json" && xp_h2_reason
    ); then return 1; fi
    if [ "${2:-}" = choose ]; then
        _r_name=$(head -n 1 "$ENODIA_STATE/$_rca" 2>/dev/null | tr -d ' \r\n')
        if [ -n "$_r_name" ]; then
            [ -s "$ENODIA_STATE/$_rcd/$_r_name.$_rce" ] && [ -s "$ENODIA_STATE/$_rcl" ] && return 0
        elif [ -s "$ENODIA_STATE/$_rcl" ] && [ ! -s "$ENODIA_STATE/$_rca" ]; then
            # A legacy installation with only a working copy; an EMPTY marker says the same (a rollback to such a copy writes one).
            return 0
        fi
    elif [ -s "$ENODIA_STATE/$_rcl" ]; then
        # Raising the already-active working copy does not require the pool file to keep its old name.
        return 0
    fi
    echo "Сначала выберите сервер $_rcn в «Соединение → Серверы и конфиги»."
    return 1
}

# «ТРАНСПОРТА НЕТ ВООБЩЕ» — состояние установки «только панель»: роутер обычный, наших правил в
# ядре НЕТ, весь трафик идёт как у стока, а человек добирает протоколы в панели. Отличать его
# нужно ВСЕМ, кто иначе примется «чинить» несущую, которой никто не заводил: сторож (лестница
# failover → письмо «VPN упал» на роутере, где VPN и не настраивали), heal (подъём awg-несущей),
# vpn-toggle repair, mipctld-гард (переиграл бы mark-core и вернул маркировку в пустую table 1000).
#
# ПРИЗНАК ДВОЙНОЙ, и второе условие тут не педантизм, а совместимость: `.transport` появился
# позже самого проекта, и на роутере, установленном до него, файла НЕТ, а несущая — awg. Судить
# по одному пустому флагу значило бы объявить «транспорта нет» на живом рабочем роутере и
# ВЫКЛЮЧИТЬ там сторожа. Поэтому: пусто И нет awg.conf.
#
# Ответ живёт ЗДЕСЬ, потому что весь рантайм ходит к транспортам только через оркестратор.
# Потребители отличают старую копию скрипта по коду 2 (верб не знаком) и в этом случае ведут
# себя как раньше — то есть обновление в любом порядке безопасно.
cmd_configured() {
    flat_word_v "$TRANSPORT_FLAG"
    [ -n "$_fw_v" ] || [ -s "$ENODIA_STATE/awg.conf" ]
}

# «А ПОДНИМЕТСЯ ЛИ ОН ЗДЕСЬ» — вопрос, ОТДЕЛЬНЫЙ от `configured` выше, и путать их дорого:
# `configured` судит по НАМЕРЕНИЮ (флаг/конфиг ЕСТЬ), а намерение приезжает и ИЗ БЭКАПА ЧУЖОГО
# роутера. Замерено на AX3600 16.08.2026: импорт архива с BE7000 вернул `.transport=awg` и
# `awg.conf`, бинарей AmneziaWG на этом роутере не было ни разу — и рантайм принялся «чинить»
# несущую, которой неоткуда взяться: сторож каждые 2 минуты снимал heal-лок, heal каждую минуту
# гонял ПОЛНЫЙ бутовый сценарий, а его вердикт слал письмо «после загрузки VPN НЕ поднялся».
# Ответ тот же, что у `list` (плагин + бинари + секрет-конфиг + «умеет ли ядро»), но одним
# транспортом и КОДОМ ВОЗВРАТА: читателю не нужно решать, чем пустой вывод `list` отличается от
# старой копии скрипта, — он отличает её по коду 2, как у `configured`.
cmd_ready() {
    _rt="${1:-$(active)}"
    [ -n "$_rt" ] || return 1          # транспорт не выбран вовсе — подниматься нечему
    transport_ready "$_rt" || return 1
    # `ready` asks «can it be raised from what lies here» (boot/heal keeps a working copy whose pool file was renamed).
    # `ready <t> choose` adds the chosen-server check for proposing a NEW transport (`next`, return home, fallback).
    if [ "${2:-}" = choose ]; then
        cmd_require_config "$_rt" choose >/dev/null
        return $?
    fi
    if [ "$_rt" = xray ] && (
        [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && . "$ENODIA_DIR/xray-profile-lib.sh" &&
            command -v xp_file_unsupported_transport >/dev/null 2>&1 &&
            xp_file_unsupported_transport "$ENODIA_STATE/xray.json"
    ); then return 1; fi
    return 0
}

# Список для СЕЛЕКТОРА (панель/меню) — реестр + zapret. Авто-cross берёт только REGISTRY.
# `return 0` ОБЯЗАТЕЛЕН, ровно по той же причине, что и у cmd_slot_list ниже: без него код
# возврата = вердикт ПОСЛЕДНЕЙ итерации, а последний в SELECTABLE — zapret, и на ядре без NFQUEUE
# (AX3600/BE3600) `list` печатал ВЕРНЫЙ список с кодом 1. Потребитель судит по коду: в диаг-архиве
# под правильным списком стояло «(list не отработал)» (dump.sh), а фолбэк слотов (slots.sh)
# строится на кодах этой пары. Пустой список ≠ ошибка; старую копию скрипта читатель отличает по 2.
# The SELECTOR list = what is installed (intent); an HTTP/2 xray.json is refused when the switch CHOOSES it (cmd_switch → cmd_require_config
# choose) and skipped by automatic choice (cmd_ready/cmd_next) — dropping xray here made a backup restore say «компонента нет» (review V2-2).
cmd_list() { for t in $SELECTABLE; do transport_ready "$t" && echo "$t"; done; return 0; }
# ИМЯ ПРОТОКОЛА ДЛЯ ЧЕЛОВЕКА — у оркестратора, единственной истины о транспортах: тост «при включении поднимется awg» показывал
# идентификатор там, где вопрос перед ним звал протокол «AmneziaWG» (ревью, круг 1). Неизвестное — как есть.
cmd_label() {
    case "$1" in
        awg) echo AmneziaWG ;; xray) echo Xray ;; hy2) echo Hysteria2 ;; masque) echo "WARP · MASQUE" ;; trusttunnel) echo TrustTunnel ;; byedpi) echo ByeDPI ;; zapret) echo Zapret ;;
        *) echo "$1" ;;
    esac
}

# Only fixed main pidfiles are inspected. An exit or a stale PID from another instance must not lower the warning.
mem_main_pid() (
    read -r _mp_pid < "$GO_PIDDIR/enodia-$1.pid" || exit 1
    case "$_mp_pid" in ''|0*|*[!0-9]*) exit 1 ;; esac
    _mp_exe=$(readlink "$GO_PROC/$_mp_pid/exe") || exit 1
    _mp_exe=${_mp_exe% (deleted)}
    [ "${_mp_exe##*/}" = "$1" ] || exit 1
    tr '\000' '\n' < "$GO_PROC/$_mp_pid/cmdline" | grep -Eq "$2" || exit 1
    printf '%s\n' "$_mp_pid"
) 2>/dev/null

mem_carrier_pid() {
    case "$1" in
        xray) mem_main_pid xray '/(xray\.json|enodia-xray-redir-1\.json|enodia-xray-redir\.d/1\.json)$' ;;
        hy2) mem_main_pid hysteria '/hysteria\.yaml$' ;;
        byedpi) mem_main_pid byedpi '^10808$' ;;
    esac
}

mem_release_kib() (
    set -f
    # AWG stays resident through the new carrier's start. Pruning it happens after a successful switch.
    case "$1" in
        xray|hy2|byedpi) set -- "$(mem_carrier_pid "$1")" "$(mem_main_pid hev '/hev(-main)?\.yaml$')" ;;
        trusttunnel|masque|zapret)
            _mr_pl=$(plugin_for "$1")
            [ -f "$_mr_pl" ] || return 0
            set -- $(sh "$_mr_pl" main-release-pids 2>/dev/null) ;;
        *) return 0 ;;
    esac
    for _mr_pid do
        case "$_mr_pid" in ''|0*|*[!0-9]*) continue ;; esac
        _mr_exe=$(readlink "$GO_PROC/$_mr_pid/exe" 2>/dev/null) || continue
        daemon_ram_credit "$GO_PROC/$_mr_pid" "$_mr_exe"
    done
)

mem_warning() (
    _mw_cur=$(implied)
    case "$1" in
        on) carrier_barred || return 1; _mw_target=$_mw_cur ;;
        switch) _mw_target=$2; [ "$_mw_cur" != "$_mw_target" ] || carrier_barred || return 1 ;;
        zapret-off) [ "$_mw_cur" = zapret ] && ! carrier_barred || return 1
                    _mw_target=$(cmd_next "") || return 1 ;;
        *) return 1 ;;
    esac
    _mw_peak_row=$(daemon_main_peak "$_mw_target") || return 1
    [ "$1" = zapret-off ] || transport_ready "$_mw_target" || return 1
    [ "$_mw_target" != awg ] || ! ip link show awg0 >/dev/null 2>&1 || return 1
    read -r _mw_peak _mw_estimate <<EOF
$_mw_peak_row
EOF
    _mw_free=$(awk '/^MemAvailable:/ && $2 ~ /^[0-9]+$/ {print $2+0; exit}' "${MEMINFO:-/proc/meminfo}" 2>/dev/null)
    [ -n "$_mw_free" ] || return 1
    if [ "$_mw_cur" = "$_mw_target" ]; then
        [ -z "$(mem_carrier_pid "$_mw_target")" ] || return 1
    else
        _mw_free=$((_mw_free + $(mem_release_kib "$_mw_cur" | awk '{sum+=$1} END {print sum+0}')))
    fi
    [ "$((_mw_free - _mw_peak))" -lt 16384 ] || return 1

    [ -f "$ENODIA_DIR/json-lib.sh" ] || return 1
    . "$ENODIA_DIR/json-lib.sh"
    _mw_panic=$(awk '$1 ~ /^-?[0-9]+$/ {print $1+0; exit}' "$GO_PROC/sys/vm/panic_on_oom" 2>/dev/null)
    _mw_svc=false
    if [ -f "$ENODIA_DIR/stock-svc.sh" ] && [ -f "$ENODIA_DIR/stock-svc-lib.sh" ]; then _mw_svc=true; fi
    printf '{"verdict":"warn","carrier":"%s","peak_mb":%s,"available_mb":%s,"estimated":%s,"panic_on_oom":%s,"stock_services":%s}\n' \
        "$(cmd_label "$_mw_target" | jesc 32)" "$(((_mw_peak+512)/1024))" "$(((_mw_free+512)/1024))" \
        "$_mw_estimate" "${_mw_panic:-null}" "$_mw_svc"
)

# Установленные (бинари на месте) — НЕ то же, что готовые: разницу показывает панель, называя
# причину «почему стоит, а включить нельзя». См. transport_installed.
# С ИМЕНЕМ — тот же вопрос про ОДИН транспорт, но КОДОМ ВОЗВРАТА: это разные вопросы, и цена
# путаницы разная. «Не готов» бывает от трёх причин (нет бинаря · нет конфига · ядро не умеет), а
# совет «поставьте компонент» верен ровно для первой — сторож обязан спрашивать именно про бинари,
# иначе он посоветует установку там, где она не поможет никогда (zapret на ядре 4.4).
cmd_installed() {
    if [ -n "$1" ]; then transport_installed "$1"; return $?; fi
    for t in $SELECTABLE; do transport_installed "$t" && echo "$t"; done
    return 0            # ПЕРЕЧИСЛЕНИЕ — код 0 всегда (та же грабля, что у cmd_list выше)
}
# Single-pass read-only summary for the 5-second status poll (ready, installed, configured in one call).
cmd_summary() {
    _sm_r=''; _sm_i=''
    for _sm_t in $SELECTABLE; do
        if transport_installed "$_sm_t"; then
            _sm_i="$_sm_i${_sm_i:+ }$_sm_t"
            transport_raisable "$_sm_t" && _sm_r="$_sm_r${_sm_r:+ }$_sm_t"
        fi
    done
    _sm_c=0; cmd_configured && _sm_c=1
    printf 'ready=%s\ninstalled=%s\nconfigured=%s\n' "$_sm_r" "$_sm_i" "$_sm_c"
    return 0
}

# ВСЕ известные имена — БЕЗ проверки готовности. Нужен тем, кто валидирует ввод, а не подъём:
# реестр выходов (slots.sh valid_transport) заводит слот и до установки бинаря (deferred-config),
# и вшитая копия списка там означала бы «шестой транспорт = неизвестный транспорт».
cmd_names() { for t in $SELECTABLE; do echo "$t"; done; }

# Готовность транспорта нести ДОП-ВЫХОД (слот) — НЕ то же, что transport_ready. Разница
# принципиальная: transport_ready отвечает «может стать ОСНОВНОЙ несущей» и потому требует
# АКТИВНЫЙ конфиг (xray.json / hysteria.yaml — тот, что скопирован при активации). Выходу же
# активный конфиг не нужен: у него СВОЙ сервер из каталога xray-configs/ (hy2-configs/), и
# типовой сценарий Ф3 — «основной awg, а нейронки через xray-сервер», где xray основным НЕ
# активировался НИ РАЗУ и xray.json отсутствует. По transport_ready такой xray в пикер выходов
# не попал бы вовсе — фича выглядела бы «не работает».
# Условие: плагин умеет слоты (список ниже = зеркало реализованных slot-up/slot-down) +
# бинарь + для конфиг-зависимых хотя бы один конфиг в каталоге.
SLOT_CAPABLE="zapret awg byedpi xray hy2 trusttunnel masque"
slot_ready() {
    case " $SLOT_CAPABLE " in *" $1 "*) ;; *) return 1 ;; esac
    p=$(plugin_for "$1"); [ -n "$p" ] && [ -f "$p" ] || return 1
    case "$1" in
        # AmneziaWG asks $ENODIA_BIN, not transport_installed (the resident copy): that is the directory an exit's daemon runs from.
        awg)    [ -x "$ENODIA_BIN/amneziawg-go" ] && [ -x "$ENODIA_BIN/awg" ] && ls "$ENODIA_STATE"/configs/*.conf     >/dev/null 2>&1 ;;
        xray)   transport_installed xray        && ls "$ENODIA_STATE"/xray-configs/*.json >/dev/null 2>&1 ;;
        hy2)    transport_installed hy2         && ls "$ENODIA_STATE"/hy2-configs/*.yaml  >/dev/null 2>&1 ;;
        masque) transport_ready masque ;;
        trusttunnel) transport_installed trusttunnel && ls "$ENODIA_STATE"/trusttunnel-configs/*.toml >/dev/null 2>&1 ;;
        byedpi) transport_installed byedpi && bin_check_exec byedpi "$(bin_path byedpi)" ;;
        # zapret — десинк без несущей, но одного бинаря МАЛО: нужен ЯДЕРНЫЙ NFQUEUE. Вопрос тот
        # же, что у transport_ready, а ответ был свой — по бинарю, — и на ядре 4.4 (AX3600/BE3600,
        # libxt_NFQUEUE вырезан) расходился с ним ровно наоборот: `list` zapret не показывал, а
        # `slot-list` предлагал (замерено на AX3600 16.08.2026). Пикер «добавить выход» обещал
        # человеку выход, который на этом роутере не встанет ВООБЩЕ. Спрашиваем владельца ответа —
        # плагин (он же кэширует); код 2 = старая копия без верба ⇒ не сужу, веду себя как раньше.
        # Имя `_szp` СВОЁ: `local` в busybox нет, а `$p` тут общий на всю функцию и `_zp` уже занят
        # в transport_ready — на одинаковых именах этот проект уже обжигался (см. `srv_rules`).
        zapret) transport_installed zapret || return 1
                _szp=$(plugin_for zapret)
                sh "$_szp" nfq-ok >/dev/null 2>&1 || [ "$?" = 2 ] ;;
        *)      return 1 ;;
    esac
}
cmd_slot_list() { for t in $SLOT_CAPABLE; do slot_ready "$t" && echo "$t"; done; return 0; }   # rc всегда 0: пустой список ≠ ошибка (вызывающий отличает старый скрипт по rc=2 usage)

# Следующий готовый транспорт, отличный от $1 (первый по РЕЕСТРУ — авто-cross). Код 1 — нет
# другого. zapret в cross НЕ участвует: как ИСТОЧНИК (его нет в REGISTRY) и как ЦЕЛЬ — из
# безтуннельного режима осознанно НЕ убегаем на VPS сами (нет VPS = выбор пользователя;
# не оживёт nfqws → watchdog уводит в прямой режим, а не тайком в туннель). [[zapret-as-5th-transport]]
# Only an explicit addition to the reserve order admits this registration.
masque_reserve() { [ -f "$ENODIA_STATE/.failover-masque" ] && grep -qx 1 "$ENODIA_STATE/.failover-masque"; }
cmd_next() {
    [ "$1" = zapret ] && return 1
    for t in $REGISTRY; do
        [ "$t" = "$1" ] && continue
        [ "$t" != masque ] || masque_reserve || continue
        cmd_ready "$t" choose && { echo "$t"; return 0; }
    done
    return 1
}

# Поднять несущую транспорта поверх общего ядра (mark-core). Деф. — активный.
geo_first_up() {
    [ "${ENODIA_GEO_REPLAY:-}" != 1 ] || return 0   # heal schedules its own update after offline replay
    [ ! -s "$ENODIA_STATE/geo/.snap-out" ] && [ -f "$ENODIA_DIR/geo.sh" ] || return 0
    sh "$ENODIA_DIR/geo.sh" start-default || :
}
# `up` uses the implied carrier: an old AmneziaWG installation can predate .transport.
carrier_replay_pending() {
    [ -f "$ENODIA_STATE/.carrier-replay" ] || [ -z "$(implied)" ]
}
carrier_replay_arm() {
    [ -f "$ENODIA_STATE/.carrier-replay" ] || (set -C; : > "$ENODIA_STATE/.carrier-replay")
}
restore_full_tunnel() {
    [ ! -f "$ENODIA_STATE/.full-tunnel" ] ||
        sh "$ENODIA_DIR/apply-bypass.sh" force-restore >/dev/null
}
cmd_up() {
    # Пустой флаг = либо роутер, установленный ДО появления `.transport` (несущая там awg —
    # исторический фолбэк ниже), либо установка «только панель», где транспорта нет вовсе. Во
    # втором случае фолбэк на awg означал бы «подними то, чего не ставили»: плагин честно не
    # найдёт бинарей, но каждый вызыватель (heal на буте, repair, тик сторожа) платил бы за это
    # попыткой и строкой ошибки в логе, а человек читал бы про AmneziaWG на роутере, где он
    # ничего, кроме панели, не ставил.
    t="${1:-$(implied)}"
    cmd_require_config "$t" || return 1
    [ -n "$t" ] || { echo "[transport] транспорт не настроен — поднимать нечего"; return 1; }
    p=$(plugin_for "$t"); [ -f "$p" ] || { echo "[transport] нет плагина для '$t'"; return 1; }
    _cu_replay=0
    if [ "${ENODIA_GEO_REPLAY:-}:${ENODIA_SELECTION_CONTEXT:-}" = : ] && carrier_replay_pending &&
        { [ "$2" != --defer-replay ] || [ -z "$(implied)" ]; }; then
        take_switch_lock cmd_up || return 4
        if command -v heal_alive >/dev/null 2>&1 && heal_alive; then return 4; fi
        if carrier_replay_pending; then carrier_replay_arm || return 1; _cu_replay=1; fi
    fi
    apply_marking
    [ "$_cu_replay" = 0 ] || restore_full_tunnel || :
    main_road_before_up "$t"
    sh "$p" up || return $?
    if [ "$_cu_replay" = 1 ]; then
        vpn_off_won "$t" && return 1
        redeact_replay 1
        vpn_off_won "$t" && return 1
        return 0
    fi
    [ "${ENODIA_GEO_REPLAY:-}" = 1 ] || carrier_dns_refresh
    geo_first_up
}

# Keep awg0 through the switch transaction. Once active and home are settled,
# either the watchdog needs the reserve or we can release it.
#
# ПРО .transport, чтобы не искать: файл пишем и МЫ, и КАЖДЫЙ плагин в своём `up`. Это не
# небрежность, а семантика «кто СЕЙЧАС несёт»: плагин поднимают и напрямую (switch-vpn после
# смены страны, `vpn-toggle repair`, ручной вызов), и промолчи он — флаг остался бы на прежнем
# транспорте, а heal/watchdog на буте поднимали бы ЧУЖУЮ несущую. Единственная точка ПЕРЕХОДА
# (down старого → up нового) — этот верб, и обязанность вызывающего именно в том, чтобы менять
# транспорт через него, а не поднимать плагин в обход (см. switch-vpn.sh switch_to, где перед
# сменой awg-сервера явно опускается чужая несущая).
SWITCH_LOCK_MINE=0
take_switch_lock() {
    _sw_seen=$(cat "$SWITCH_LOCK" 2>/dev/null)
    case "$_sw_seen" in
        ''|*[!0-9]*|0) ;;
        *) [ "$_sw_seen" != "${ENODIA_SWITCH_HOLDER:-}" ] || return 0
           if [ ! -d "/proc/$_sw_seen" ] && command -v switch_lock_reap >/dev/null 2>&1 &&
              ! switch_work_alive "$_sw_seen"; then switch_lock_reap "$_sw_seen" || return 1; fi ;;
    esac
    case "$1" in
        cmd_reserve_awg|sel_edit_untracked) return 1 ;; # Caller must already hold the switch lock.
        selection_admit|selection_worker)
            _sw_wait=0; [ "$1" != selection_worker ] || _sw_wait=5
            switch_hold "$SWITCH_LOCK" "$_sw_wait" 0 || return 1 ;;
        *) (set -C; printf '%s\n' "$$" > "$SWITCH_LOCK") 2>/dev/null || return 1
           switch_holder_mark ;;
    esac
    SWITCH_LOCK_MINE=1
    trap 'drop_switch_lock' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    return 0
}
drop_switch_lock() {
    _slrc=$?
    [ "$SWITCH_LOCK_MINE" = 1 ] && rm -f "$SWITCH_LOCK" 2>/dev/null
    return $_slrc
}

# vpn_off_won <транспорт> — «Отключить VPN» пришло, ПОКА поднималась несущая: `off` снял то, что застал, а подъём вернул
# несущую (и маркировку — apply_marking) уже после него. Доводим выключение ЕГО ЖЕ владельцем: `vpn-toggle off` идемпотентен
# и снимает ровно то, что снимает кнопка (правила выходов, несущую активного, слоты, тёплые резервы, conntrack), — своей
# второй копии «как выключить» здесь нет. Его лок занят нами — `off` его и не ждёт. Нет файла (установка старше) — хотя бы
# свою несущую. Код 0 = выключение победило (вызыватель выходит отказом), 1 = флага нет.
vpn_off_won() {
    [ -f "$ENODIA_STATE/.vpn-off" ] || return 1
    echo "[transport] VPN выключен, пока поднимался '$1' — довожу выключение"
    if [ -f "$ENODIA_DIR/vpn-toggle.sh" ]; then
        # OFF_SETTLE=1 — доводка ТОГО ЖЕ нажатия: момент выключения не переписываем и второго доводчика не заводим (занятость, которую
        # он увидел бы, — наш же switching-лок; ждать доводчику нечего, и в лог он писал бы «ничего не вернулось»; ревью ветки, круг 3).
        OFF_SETTLE=1 sh "$ENODIA_DIR/vpn-toggle.sh" off >/dev/null 2>&1
    else
        _vwp=$(plugin_for "$1"); [ -f "$_vwp" ] && sh "$_vwp" down >/dev/null 2>&1
    fi
    return 0
}

resume_masque_exit() (
    _rme=$(slot_rows admitted '' masque | cut -f1)
    [ -z "$_rme" ] || cmd_slot_up "$_rme" >/dev/null 2>&1
)
switch_masque() (
    # Bind the single saved server by digest. No device credentials in the journal.
    SEL_BINDINGS=".slots .masque-profile .masque-options"
    set -- .transport masque
    if [ "$_home_pick" = 1 ]; then
        set -- "$@" .transport-home masque
        ENODIA_MASQUE_MANUAL=1; export ENODIA_MASQUE_MANUAL
        [ -z "$SEL_MASQUE_OFF_ID" ] || set -- "$@" .vpn-off -
    fi
    sel_prepare_edit masque live "$@" || { sel_prepare_failed; return 1; }
    sel_worker -
)

cmd_switch() {
    new="$1"; _csh_choice=choose
    # The switch lock is already held. Boot heal checks it after claiming its own lock.
    if command -v heal_alive >/dev/null 2>&1; then
        _csh_wait=0
        while heal_alive; do
            if [ "$_csh_wait" -ge 5 ]; then
                echo 'Роутер сейчас сам ведёт туннель (проверка сторожа, восстановление или другая смена) — ничего не перезапускал, повторите через пару минут'
                return 4
            fi
            sleep 1; _csh_wait=$((_csh_wait+1))
        done
    fi
    if [ "$SWITCH_RESTART" = 1 ]; then
        new=$(implied)
        _csh_choice=
        case "$new" in ""|none) echo "[transport] активного транспорта нет — перезапускать нечего"; return 1 ;; esac
    fi
    cmd_require_config "$new" "$_csh_choice" || return 1
    # ВТОРОЙ АРГУМЕНТ `--home` = «этот транспорт выбрал ЧЕЛОВЕК». Признак нужен потому, что через
    # switch ходят ДВОЕ: панель (ручной выбор) и сторож (cross-эскалация при аварии). Записывать
    # «домашний транспорт» на КАЖДОМ switch нельзя — авария сделала бы домашним тот, куда нас
    # увёл failover, и возврат не случился бы НИКОГДА. Поэтому умолчание — «автомат»: новый
    # автоматический вызыватель молча не переписывает намерение человека.
    _home_pick=0; [ "$2" = "--home" ] && _home_pick=1
    _csh_return=0; [ "$2" = --failback ] && _csh_return=1
    # Отказ обязан НАЗВАТЬ ПРИЧИНУ: «нет плагина/конфига» — верно для альтов, но на роутере без
    # NFQUEUE (AX3600) причина другая и лечится не конфигом, а другим роутером. Спрашиваем плагин
    # (verb nfq-ok, ответ кэширован); rc=2 = старая копия не знает верба ⇒ прежний общий текст.
    transport_ready "$new" || {
        _why="нет плагина/конфига"
        if [ "$new" = zapret ] && [ -x "$(bin_path nfqws)" ]; then
            _zp2=$(plugin_for zapret)
            if [ -f "$_zp2" ]; then
                if ! { sh "$_zp2" nfq-ok >/dev/null 2>&1 || [ "$?" = 2 ]; }; then
                    _why="сборка iptables на этом роутере не умеет NFQUEUE — десинк здесь невозможен"
                # The kernel can, but its support package is not in place (AX3600): the cure is the component, not a config.
                elif ! { sh "$_zp2" installed >/dev/null 2>&1 || [ "$?" = 2 ]; }; then
                    _why="не установлен пакет поддержки ядра — Роутер → Компоненты → Zapret"
                fi
            fi
        fi
        echo "[transport] '$new' не готов ($_why)"; return 1
    }
    # «ВЫКЛЮЧИТЬ VPN» — ВОЛЯ ЧЕЛОВЕКА, И АВТОМАТ ЕЁ НЕ ОТМЕНЯЕТ. Сторож проверяет `.vpn-off` в начале тика, но тик, уже
    # прошедший проверку, может вести фолбэк или cross ровно тогда, когда человек жмёт «Отключить VPN», — а `vpn-toggle off`
    # лок не ждёт (его намерение уже на диске). Прежде флаг ниже снимал ЛЮБОЙ switch, и выключение, нажатое посреди фолбэка,
    # отменялось: несущая вставала обратно, флага не было, сторож сторожил дальше (хвост (7) ревью dev233). Теперь флаг
    # снимает ТОЛЬКО человек (`--home`: выбор транспорта из панели и есть включение); автомат при флаге отказывает сразу, а
    # флаг, появившийся по ходу, проверяем ещё раз — после снятия прежней несущей и после подъёма новой (`vpn_off_won`).
    if [ "$_home_pick" != 1 ] && [ -f "$ENODIA_STATE/.vpn-off" ]; then
        echo "[transport] VPN выключен вручную — автоматическая смена на '$new' не выполняется"; return 1
    fi
    _csh_off_id=; SEL_MASQUE_OFF_ID=
    if [ "$_home_pick" = 1 ] && [ -f "$ENODIA_STATE/.vpn-off" ]; then
        _csh_off_id=$(stat -c '%Y:%s:%i' "$ENODIA_STATE/.vpn-off") || return 1
        [ "$new" != masque ] || SEL_MASQUE_OFF_ID=$_csh_off_id
    fi
    set --
    if [ "$new" = masque ]; then
        [ "$_home_pick" = 1 ] || [ "$SWITCH_RESTART" = 1 ] || masque_reserve || return 1
        set -- verify
    elif [ "$new" = trusttunnel ] && [ "$_home_pick" = 1 ]; then
        set -- verify
    fi
    cur=$(implied)
    if [ "$new:$cur" = trusttunnel:masque ]; then
        _mq_road=$(go_config_road trusttunnel "$(go_carrier_cfg trusttunnel)")
        if [ -n "$_mq_road" ] && [ -n "$(slot_rows enabled "$_mq_road" masque)" ]; then
            echo 'Серверу TrustTunnel нужен выход WARP · MASQUE. Сначала выберите другой основной канал.'
            return 1
        fi
    fi
    _csh_prepare=0; _csh_tried=0; _fr_started=''
    if [ "$_csh_return" = 1 ]; then
        [ "$cur" = awg ] && [ "$(go_carrier_cfg "$new")" ] &&
            [ "$(cat "$ENODIA_STATE/.failover-mode" 2>/dev/null)" = home ] &&
            [ "$(cat "$ENODIA_STATE/.transport-home" 2>/dev/null)" = "$new" ] || return 1
        _csh_old_road=$(go_main_road)
    fi
    # SWITCH_RESTART (verb `restart`): the same transport goes down too, and COLD — its daemon is then started afresh from the
    # installed file. `down` alone is not enough: AmneziaWG keeps its daemon as a warm reserve there (only `cold` kills it; the
    # alts kill theirs in `down`, their `cold` is a no-op), and `up` over a live carrier is a no-op (ensure_carrier keeps a
    # daemon whose key matches) — a component update would keep running the replaced build until reboot. No `.transport` (the
    # implied AmneziaWG, see implied) is still that same transport: without this `cur` would be empty and nothing went down.
    [ "$SWITCH_RESTART" = 1 ] && [ -z "$cur" ] && cur=$new
    # A manual selection also enables VPN. Keep OFF and the old carrier until the schedule is restored.
    _redeact=0; [ -s "$ENODIA_STATE/.cron-saved" ] && _redeact=1
    if [ "$_home_pick" = 1 ]; then
        if [ -f "$ENODIA_DIR/uninstall.sh" ]; then
            sh "$ENODIA_DIR/uninstall.sh" cron-restore >/dev/null 2>&1
        else
            [ "$_redeact" = 0 ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ]
        fi || { echo "Не удалось восстановить расписание. Повторите включение VPN."; return 1; }
    fi
    if command -v udp_generation >/dev/null 2>&1; then udp_generation >/dev/null || :; fi
    if [ -n "$cur" ] && { [ "$cur" != "$new" ] || [ "$SWITCH_RESTART" = 1 ]; }; then
        cp=$(plugin_for "$cur")
        if [ -f "$cp" ] && ! sh "$cp" down; then
            echo "[transport] прежний транспорт '$cur' не снят — смена отменена"
            return 1
        fi
        [ "$SWITCH_RESTART" = 1 ] && [ -f "$cp" ] && sh "$cp" cold
    fi
    # Record the replay debt before either path can clear Off. The selection
    # file survives Off, and MASQUE clears the flag inside its journal.
    _first_up=0
    # Automatic switches with a saved carrier leave an unfinished pass to the watchdog's capped retry.
    if [ -n "$_csh_off_id" ] || [ "$_redeact" = 1 ] || [ -z "$(active)" ] ||
        { { [ "$_home_pick" = 1 ] || [ "$SWITCH_RESTART" = 1 ]; } && [ -f "$ENODIA_STATE/.carrier-replay" ]; }; then
        carrier_replay_arm || return 1
        _first_up=1
    fi
    # ВЫБОР ТРАНСПОРТА ЧЕЛОВЕКОМ — ЭТО И ЕСТЬ ВКЛЮЧЕНИЕ, поэтому флаг «человек выключил VPN» снимаем ЗДЕСЬ.
    # Иначе получилось бы худшее из двух состояний: несущая поднята и маркировка разложена, а
    # heal и сторож считают VPN выключенным — до ребута работает, после нет, и всё это время
    # сторож не сторожит. У автомата флаг, появившийся после проверки выше, — выключение, пришедшее
    # по ходу смены: прежняя несущая уже снята, новую не поднимаем (выключение доведёт `off`).
    if [ -n "$_csh_off_id" ] && [ "$new" != masque ]; then
        # Снимает ВЛАДЕЛЕЦ флага, под локом доводчика выключения (vpn-toggle.sh::cmd_flag_clear, C117): голый `rm` здесь оставлял
        # «включено» без несущей, если доводчик как раз повторял снятие (ревью ветки, круг 3). Старый vpn-toggle без верба — как раньше.
        _fc=2
        if [ -f "$ENODIA_DIR/vpn-toggle.sh" ]; then
            sh "$ENODIA_DIR/vpn-toggle.sh" flag-clear "$_csh_off_id"; _fc=$?
        fi
        case "$_fc" in
            0) : ;;
            2) [ "$(stat -c '%Y:%s:%i' "$ENODIA_STATE/.vpn-off" 2>/dev/null)" = "$_csh_off_id" ] || return 1
               rm -f "$ENODIA_STATE/.vpn-off" "$ENODIA_STATE/.vpn-off-by" 2>/dev/null || return 1 ;;   # flag-fallback: old owner.
            *) echo "[transport] выключение ещё завершается — '$new' не поднимаю"; return 1 ;;
        esac
    elif [ -z "$SEL_MASQUE_OFF_ID" ] && [ -f "$ENODIA_STATE/.vpn-off" ]; then
        echo "[transport] VPN выключили вручную во время смены — '$new' не поднимаю"; return 1
    fi
    if [ "$_home_pick" != 1 ] && [ -f "$ENODIA_DIR/uninstall.sh" ]; then
        sh "$ENODIA_DIR/uninstall.sh" cron-restore >/dev/null 2>&1 || true
    fi
    [ "$new" = masque ] || apply_marking   # MASQUE marks after publishing its trial selection.
    [ "$new" = masque ] || [ "$_first_up" = 0 ] || restore_full_tunnel || :
    [ "$1" = verify ] || echo "$new" > "$TRANSPORT_FLAG"
    np=$(plugin_for "$new"); [ -f "$np" ] || { echo "[transport] нет плагина для '$new'"; return 1; }
    if [ "$_csh_return" = 1 ]; then
        # AWG's ordinary down leaves its daemon resident. A bounded return
        # gives the candidate that place and restores AWG on failure below.
        if cmd_cold awg && ! ip link show awg0 >/dev/null 2>&1; then
            failback_prepare "$new" "$(go_carrier_cfg "$new")" "$_csh_old_road" || _csh_prepare=$?
        else
            _csh_prepare=7
        fi
    else
        main_road_before_up "$new"
    fi
    _restore_pick=0; [ "$1" != verify ] || _restore_pick=1
    _down_ok=1
    if [ "$_csh_prepare" = 0 ] && { _csh_tried=1; if [ "$new" = masque ]; then switch_masque; else sh "$np" up "$@"; fi; } &&
        { [ "$_csh_return" != 1 ] || client_health "$new"; }; then
        vpn_off_won "$new" && return 1
        # «ДОМАШНИЙ ТРАНСПОРТ» ЗАПИСЫВАЕМ ТОЛЬКО ПОСЛЕ УСПЕШНОГО ПОДЪЁМА. Иначе неудачный ручной
        # выбор (сервер не резолвится, демон не встал) назначил бы домом транспорт, который здесь
        # не поднимается, — и режим «резерв + возврат» вечно возвращал бы роутер в неработающее.
        # До 03.09.2026 этот файл не писал НИКТО: ветка возврата в стороже была, включать её было
        # нечем, и на уровне транспортов режим `home` не отличался от `sticky` (жалоба тестера
        # 01.09.2026 — «резерв+возврат не работает», и он был прав).
        if [ "$_home_pick" != 1 ] || [ "$new" = masque ] || {
            . "$ENODIA_DIR/label-lib.sh" && lbl_commit "$ENODIA_STATE/.transport-home" "$new" &&
                [ "$(cat "$ENODIA_STATE/.transport-home")" = "$new" ]
        }; then
            if [ "$cur" = masque ] && [ "$new" != masque ]; then resume_masque_exit; fi
            cmd_prune_awg
            [ "$_redeact" = 1 ] || { [ "$_first_up" = 1 ] && [ -f "$ENODIA_DIR/heal.sh" ]; } || geo_first_up
            _csh_replay_rc=0
            redeact_replay "$_first_up" || _csh_replay_rc=$?
            if [ "$_first_up" = 1 ]; then vpn_off_won "$new" && return 1; fi
            # Post-switch settled hook: clear stale forged verdict on tunnel/DoH, or kick one check on direct plain DNS.
            [ -f "$ENODIA_DIR/dns-intercept.sh" ] && sh "$ENODIA_DIR/dns-intercept.sh" on-dns-change >/dev/null 2>&1 || :
            [ "$SWITCH_RESTART" != 1 ] || return 0
            return "$_csh_replay_rc"
        fi
        _restore_pick=1
        echo "[transport] не удалось сохранить домашний транспорт '$new'"
        if [ "$cur" != "$new" ]; then sh "$np" down || _down_ok=0; fi
    fi
    if [ "$_csh_return" = 1 ]; then
        [ "$_csh_tried" = 0 ] || sh "$np" down || _down_ok=0
        failback_drop_trial_road
    fi
    # up НЕ удался (сервер по имени не резолвится / кривой конфиг / демон не встал). Без
    # отката .transport ЗАЛИП бы на дохлом транспорте: heal/watchdog на КАЖДОМ буте поднимали
    # бы именно его, а рабочая старая несущая осталась бы снятой (down выше). Откатываемся:
    # возвращаем флаг на прежний транспорт и поднимаем его обратно (best-effort). Возврат 1 —
    # вызывающий (watchdog/proto-install) видит провал и эскалирует штатно.
    echo "[transport] '$new' up НЕ удался → откат на '${cur:-—}'"
    if [ "$new" = masque ] && sel_pending; then vpn_off_won "$new" >/dev/null; return 1; fi
    if [ "$new" != masque ] && [ "$_restore_pick" = 1 ] && [ "$cur" != "$new" ] && [ "$(implied)" != "$cur" ]; then
        . "$ENODIA_DIR/label-lib.sh" && lbl_commit "$TRANSPORT_FLAG" "$cur" || return 1
    fi
    _replay_rollback=0
    if [ -n "$cur" ] && [ "$cur" != "$new" ] && [ "$_down_ok" = 1 ]; then
        _cur_ok=1; transport_ready "$cur" || _cur_ok=0
        # An automatic change must not leave its failed target as the choice: the previous one may be away only for now (its
        # program left with a USB drive), and nothing would ever go back to it. Only a person's own pick stays in that case.
        [ "$_restore_pick" = 1 ] || [ "$_home_pick:$_cur_ok" = 1:0 ] || [ "$(implied)" = "$cur" ] || echo "$cur" > "$TRANSPORT_FLAG"
        # Выключили, пока шёл подъём, — прежнюю не поднимаем вовсе: флаг вернули (намерение для `on`), несущая остаётся снятой.
        if [ "$_cur_ok" = 1 ] && [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
            main_road_before_up "$cur"
            cp2=$(plugin_for "$cur")
            [ -f "$cp2" ] && { [ "$new" != masque ] || apply_marking; } &&
                sh "$cp2" up >/dev/null 2>&1 && _replay_rollback=$_first_up
        fi
    fi
    # Выключение, пришедшее по ходу НЕУДАЧНОГО подъёма или отката, доводит его владелец — как и после удачного: `off` мог отработать
    # целиком ещё ДО `apply_marking` выше, и метки с `ip rule` выходов жили бы при выключенном VPN до ребута (прежний не поднимали,
    # звать было некому). Несущая, которую вернул откат, — тот же случай. Флага нет — no-op.
    if [ "$new" = masque ] && [ "$cur" != masque ]; then resume_masque_exit; fi
    vpn_off_won "$(active)" >/dev/null && _replay_rollback=0
    cmd_prune_awg
    # Подъём не удался, а память о деактивации `cron-restore` выше уже съел: подсистемы переигрываем и здесь — иначе любой следующий
    # выбор протокола шёл бы уже без переигрыша, и наборы с сниппетами ждали бы ребута (ревью шага 6d, круг 3).
    if [ "$_replay_rollback" = 1 ]; then
        redeact_replay 1 || :
    elif [ "$_redeact" = 1 ] && ! carrier_barred; then
        # Restore the subsystem rules after cron-restore even if neither carrier came back.
        redeact_replay 1 keep-debt || :
    fi
    [ "$_csh_prepare" != 7 ] || return 7
    return 1
}

# ПОСЛЕ ДЕАКТИВАЦИИ выбор протокола — «включить обратно», а деактивация снимала и НАБОРЫ, и сниппеты dnsmasq, и выходы, и «доступ
# домой»: без переигрыша они вернулись бы только ребутом (heal сидит на бутовом локе) при зелёной шапке — ровно тот класс «из 13
# наборов осталось 2», что `vpn-toggle on` лечит `heal.sh replay` (ревью шага 6d, круг 2). Лок смены транспорта держим до конца
# переигрыша (как свой `SWITCH_LOCK_MINE=1`, так и переданный вызывателем CGI `hold_switch`/proto-install/packages) и зовём
# `replay held`: ранний сброс лока перед 10–30 с replay пускал бы сторож вклиниться; свой лок снимет `drop_switch_lock` на EXIT.
redeact_replay() {
    [ "${1:-0}" = 1 ] || {
        carrier_dns_refresh
        return 0
    }
    # The debt records whether the pass finished. Refused rules still count as a finished pass.
    if [ -f "$ENODIA_DIR/heal.sh" ]; then
        if sh "$ENODIA_DIR/heal.sh" replay held carrier-ready >/dev/null 2>&1; then
            _rr_rc=0
        else _rr_rc=$?; fi
        if { [ "$_rr_rc" = 0 ] || [ "$_rr_rc" = 10 ]; } &&
            { [ "$2" = keep-debt ] || { ! carrier_barred && rm -f "$ENODIA_STATE/.carrier-replay"; }; }; then
            if [ "$_rr_rc" = 10 ]; then
                _rr_msg='Часть правил не применилась. «Починить правила» повторит их установку.'
                echo "$_rr_msg"
                [ ! -f "$ENODIA_DIR/events.sh" ] || sh "$ENODIA_DIR/events.sh" add replay-warn 1800 "$_rr_msg" >/dev/null 2>&1
            fi
            return "$_rr_rc"
        fi
    fi
    [ ! -f "$ENODIA_STATE/.vpn-off" ] || return 4
    echo 'Выбор транспорта сохранён, но часть правил пока не восстановлена. Роутер повторит попытку сам.'
    return 10
}
cmd_replay_pending() {
    [ -f "$ENODIA_STATE/.carrier-replay" ] && [ "$(implied)" = "$1" ] && ! carrier_barred || return 4
    if command -v heal_alive >/dev/null 2>&1 && heal_alive; then return 4; fi
    redeact_replay 1
}

# Отпустить несущую транспорта (плагин down — ЧИСТЫЙ релинквиш -> fail-open в прямой).
# НЕ решает, что поднять следом, и НЕ переписывает .transport (это забота switch/вызывающего:
# напр. watchdog зовёт down при уходе в прямой режим, оставляя .transport прежним для boot/heal).
masque_cleanup_needed() {
    [ ! -s "$ENODIA_STATE/.masque-profile" ] || return 0
    # A carrier can outlive its registration or binary during component removal.
    for _mq_id in ${1:-0 2 3 4 5 6 7 8 9 10 11 12 13}; do
        slot_map "$_mq_id" && [ ! -e "/sys/class/net/$SM_MQ" ] || return 0
    done
    return 1
}
cmd_down() {
    t="${1:-$(active)}"
    [ "$t" != masque ] || masque_cleanup_needed 0 || return 0
    p=$(plugin_for "$t"); [ -f "$p" ] && sh "$p" down
}

# ХОЛОДНОЕ СНЯТИЕ НЕСУЩИХ — «выключили VPN целиком» (`vpn-toggle.sh off`), а не смена транспорта.
# Спрашиваем ВСЕ транспорты реестра, а не только активный, и это НЕ перестраховка: awg0 остаётся
# ТЁПЛЫМ РЕЗЕРВОМ после кросс-switch'а, поэтому при активном xray живой демон awg0 — штатное
# состояние, и «погасить активного» его бы не тронуло. У кого тёплого резерва нет, верб —
# no-op: их `down` гасит демонов сам, и второй раз лезть в чужую несущую мы не имеем права
# (там за `down` стоят flush таблицы, DNS и ct_flush — на НЕактивном транспорте это вред).
# Идемпотентен: гасить нечего ⇒ ничего не делаем. Маршруты/DNS не трогаем — их отпустил `down`.
cmd_cold() {
    if [ -n "${1:-}" ]; then
        [ "$1" != masque ] || masque_cleanup_needed 0 || return 0
        p=$(plugin_for "$1")
        if [ -f "$p" ]; then sh "$p" cold; return $?; fi
        return 0
    fi
    _tc_rc=0
    for t in $REGISTRY; do
        [ "$t" != masque ] || masque_cleanup_needed 0 || continue
        p=$(plugin_for "$t")
        if [ -f "$p" ]; then sh "$p" cold || _tc_rc=1; fi
    done
    return "$_tc_rc"
}
# ЖИВО ЛИ ХОТЬ ЧТО-ТО ИЗ ТОГО, ЧТО СНИМАЕТ «Отключить VPN» (0 да · 1 нет · 2 старая копия). Спрашивает доводчик выключения
# (`vpn-toggle.sh off-settle`): повторять снятие ему нужно, ТОЛЬКО если что-то вернулось, — повтор стоит второго сброса conntrack
# (оборванные загрузки и звонки всего дома) и рестарта dnsmasq (ревью ветки, круг 2). Судим по ФАКТАМ ядра, у которых у каждого
# один владелец: `ip rule` выходов и основного (mark-core), маршруты в таблицах несущих (плагины, у zapret маршрута нет — его
# флаг «несёт весь дом»), тёплый резерв awg0 (его гасит `cold`). Своей копии «как выключить» тут нет — только «осталось ли».
cmd_live() {
    # For keepers the settler checks lookups and roads with their owners (slot-off-clean, off-clean).
    if command -v xrd_state_ids >/dev/null 2>&1; then
        _lxids=$(xrd_state_ids) || return 0
        for _lxi in $_lxids; do
            slot_kept "$_lxi" xray || return 0
        done
    fi
    if [ ! -f "$SLOTS_SH" ] || [ -z "$(sh "$SLOTS_SH" list-admitted off 2>/dev/null)" ]; then
        slot_rules_show | grep -qE "fwmark (0x[1234567]$PBR_READ|0x[89a-d]$PBR_SUFFIX) lookup (1000|(100[2-9]|101[0-3]|1103))" && return 0
        ip rule show 2>/dev/null | grep -qE '^[78][2-7]:' && return 0
    fi
    for _lid in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
        slot_map "$_lid" || return 0; _lt=$SM_TABLE
        _lr=$(ip route show table "$_lt" 2>/dev/null)   # not-wan: owned carrier tables
        [ -n "$_lr" ] || continue
        slot_kept "$_lid" &&
            [ -f "$SLOTS_SH" ] && slot_owned_default "$_lid" "$(sh "$SLOTS_SH" show "$_lid" | cut -f3)" && continue
        return 0
    done
    ip link show awg0 >/dev/null 2>&1 && return 0
    if [ -f "$ENODIA_DIR/transport-masque.sh" ] && masque_cleanup_needed; then
        sh "$ENODIA_DIR/transport-masque.sh" owned && return 0
        for _lid in $(sh "$ENODIA_DIR/transport-masque.sh" owned-slots); do
            slot_kept "$_lid" masque || return 0
        done
    fi
    for _lid in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
        slot_kept "$_lid" trusttunnel && continue
        [ -f "$ENODIA_DIR/transport-trusttunnel.sh" ] &&
            sh "$(plugin_for trusttunnel)" owned "${_lid#0}" && return 0
    done
    [ -f "$ENODIA_STATE/.zapret-on" ] && return 0
    return 1
}
cmd_health()   { t="${1:-$(active)}"; p=$(plugin_for "$t"); [ -f "$p" ] && sh "$p" health; }
# The same with the client path checked; $2 = how AWG waits for its first handshake.
client_health() ( export ENODIA_CLIENT_CHECK=1 AWG_HEALTH_WAIT_FIRST="${2:-$AWG_HEALTH_WAIT_FIRST}"; cmd_health "$1" )
cmd_failover() {
    t="${1:-$(active)}"; p=$(plugin_for "$t"); [ -f "$p" ] || return 1
    # OUT OF DIRECT MODE safety-off has taken the rule «mark -> table 1000» away, and a reserve is accepted only by its clients' path: without
    # the rule a live server was refused, so after one failed walk Xray and Hysteria2 never came back (AX3600 24.12.2026, also in 1.7.0).
    # The table is empty until a server answers: the marked traffic still goes past the tunnel. AmneziaWG lays its rules itself (apply_routing).
    # A standing rule with its marks is left alone: a replay takes the marks of a live exit off for a moment too. The marks are asked as well,
    # a firewall reload keeps the rule and wipes them, and the probe's own mark would accept a server the clients do not reach.
    [ "$t" = awg ] || carrier_barred ||
        { carrier_rule_present && iptables -t mangle -S PREROUTING 2>/dev/null | grep -q -- '--match-set iplist_set dst -j MARK'; } || apply_marking
    sh "$p" failover || return $?
    # AWG already replays inside switch-vpn. Other reserves can take over
    # without cmd_up, after the watchdog has routed site DNS over WAN.
    [ "$t" = awg ] || carrier_dns_refresh
}

# Selection uses the same up/down, routing and upstream owners as a normal raise.
sel_barred() { carrier_barred; }
sel_leave_prior() (
    _slp_kind=$(cat "$SEL_J/A/.transport" 2>/dev/null)
    case "$_slp_kind" in ''|awg) return 0 ;; esac
    cmd_down "$_slp_kind"
)
sel_tt_slot_current() (
    _stsc_name=${SEL_FILES##*/}; _stsc_name=${_stsc_name%.toml}
    [ -f "$SLOTS_SH" ] && [ "$(sh "$SLOTS_SH" show "$1" | cut -f3,4,6)" = "$(printf 'trusttunnel\t%s\ton' "$_stsc_name")" ]
)
sel_apply() (
    ENODIA_SELECTION_CONTEXT=1
    export ENODIA_SELECTION_CONTEXT
    _sap_kind=$1
    ENODIA_SELECTION_TOKEN=$SEL_TOKEN
    case "$2" in trial) ENODIA_SELECTION_INPUT="$SEL_J/B" ;; restore) ENODIA_SELECTION_INPUT="$SEL_J/A" ;; esac
    export ENODIA_SELECTION_TOKEN ENODIA_SELECTION_INPUT
    if [ "$1" = masque ]; then
        apply_marking || return 1
        [ ! -f "$ENODIA_STATE/.carrier-replay" ] || restore_full_tunnel || :
        sh "$(plugin_for masque)" up
        return
    fi
    if [ -n "${SEL_TT_MAIN:-}" ]; then
        if [ "$SEL_TT_MAIN" = 1 ]; then
            cmd_down trusttunnel && cmd_up trusttunnel && client_health trusttunnel || return 1
        fi
        for _sap_id in $SEL_TT_LIST; do
            sel_tt_slot_current "$_sap_id" || continue
            cmd_slot_up "$_sap_id" carrier && ( export ENODIA_CLIENT_CHECK=1; cmd_slot_health "$_sap_id" ) || return 1
        done
        return 0
    fi
    if [ "$1" = awg ]; then
        _sap_prior=$(cat "$SEL_J/A/.transport" 2>/dev/null)
        case "$_sap_prior" in
            ''|awg) ;;
            *) plugin_for "$_sap_prior" >/dev/null || return 1
               if [ "$2" = restore ]; then
                   _sap_kind=$_sap_prior
                   unset ENODIA_SELECTION_INPUT ENODIA_SELECTION_TOKEN
               fi ;;
        esac
    fi
    cmd_down "$1" || return 1
    if [ "$1" = awg ]; then
        cmd_cold awg && ! ip link show awg0 >/dev/null 2>&1 || return 1
    fi
    _fr_started=''
    if [ "${SEL_HOME_PROBE:-}" = 1 ] && [ "$2" = trial ]; then
        _sap_home=$(go_carrier_cfg awg)
        _sap_from=$(head -n1 "$SEL_J/A/.active" 2>/dev/null)
        _sap_probe=0
        if failback_prepare awg "$_sap_home" "$(go_config_road awg "$_sap_from")"; then
            failback_awg_probe "$_sap_home" "$_fr_new" || _sap_probe=$?
            [ "$_sap_probe" != 1 ] || _sap_probe=8   # the admitted probe ran and the home gave no egress
        else
            _sap_probe=$?
        fi
        if [ "$_sap_probe" != 0 ]; then
            failback_drop_trial_road
            return "$_sap_probe"
        fi
    fi
    if cmd_up "$_sap_kind"; then
        if [ "$_sap_kind" = awg ]; then
            client_health awg cold && return 0
        elif client_health "$_sap_kind"; then
            # The watchdog's «it carried in this boot» (watchdog.sh carrier_seen, kept beside clock-lib.sh's carrier stamp): a server
            # picked by hand that dies before the first tick has FALLEN — the reserves are next, not three more raises of it (walk 23).
            if [ -z "${CARRIER_UP_STAMP:-}" ] && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
            [ -z "${CARRIER_UP_STAMP:-}" ] || : > "${CARRIER_UP_STAMP%/*}/enodia-carrier-$_sap_kind.seen"
            return 0
        fi
    fi
    failback_drop_trial_road
    return 1
)
sel_direct() (
    for _sd_id in $SEL_TT_LIST; do
        sel_tt_slot_current "$_sd_id" || continue
        cmd_slot_down "$_sd_id" && direct_verified "$_sd_id" || return 1
    done
    [ "${SEL_TT_MAIN:-}" != 0 ] || return 0
    _sd_kind=${1:-$(implied)}
    cmd_down "$_sd_kind" || reserve_walking || return 1
    if [ "$_sd_kind" = awg ]; then
        _sd_prior=$(cat "$SEL_J/A/.transport" 2>/dev/null)
        case "$_sd_prior" in ''|awg) ;; *) cmd_down "$_sd_prior" || reserve_walking || return 1 ;; esac
    fi
    if reserve_walking; then reserve_path_clear; else direct_verified 0; fi
)
sel_trial_release() (
    if [ "$SEL_KIND" = masque ]; then
        _str_plugin=$(plugin_for masque)
        _str_rc=0
        sh "$_str_plugin" selection-release 0 "$SEL_TOKEN" >&2 || _str_rc=$?
        case "$_str_rc" in 0) return 0 ;; 2) ;; *) return 1 ;; esac
    fi
    for _str_slot in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
        _str_path="$SEL_J/trial-$_str_slot"
        sel_absent "$_str_path" && continue
        sel_file "$_str_path" &&
            read -r _str_token _str_boot _str_kind _str_pid _str_start _str_iface _str_index _str_extra < "$_str_path" &&
            [ "$_str_token" = "$SEL_TOKEN" ] && [ -z "$_str_extra" ] || return 1
        case "$_str_kind:$_str_slot:$_str_iface" in
            masque:0:mq0|awg:0:awg0|xray:0:xtun|hy2:0:xtun|trusttunnel:[02-9]:"tt$_str_slot"|trusttunnel:1[0-3]:"tt$_str_slot") ;;
            *) return 1 ;;
        esac
        _str_plugin=$(plugin_for "$_str_kind")
        [ -f "$_str_plugin" ] || return 1
        _str_retry=0
        if [ -f "$SEL_J/release-$_str_slot" ]; then _str_retry=1
        else sel_write "$SEL_J/release-$_str_slot" printf '%s\n' "$SEL_TOKEN" && sel_flush || return 1; fi
        _str_rc=0
        sh "$_str_plugin" selection-release "$_str_slot" "$_str_boot $_str_pid $_str_start $_str_iface $_str_index" >&2 || _str_rc=$?
        case "$_str_rc:$_str_retry" in
            2:*) continue ;; # unrelated, replaced or a different boot
            3:0) continue ;; # already absent before release
            0:*|3:1) ;;
            *) return 1 ;;
        esac
        if [ "$_str_slot" != 0 ]; then apply_slot_marking >&2 || return 1; fi
        direct_verified "$_str_slot" >&2 || return 1
    done
)
selection_gate() (
    [ "${ENODIA_SELECTION_CONTEXT:-0}" != 1 ] || return 0
    if ! sel_pending; then
        if sel_pair_pending; then sel_recover_pairs; fi
        return
    fi
    if sel_load && [ "$SEL_PHASE" = prepared ] && command -v pj_vpn_current >/dev/null 2>&1 &&
        pj_vpn_current && [ "$PJ_ID" = "$SEL_ID" ]; then return 4; fi
    case "${1:-}" in
        files|boot) ;;
        *) if heal_boot_alive && [ "$(cat "$SEL_BOOT_DEFER" 2>/dev/null)" != done ]; then return 4; fi ;;
    esac
    sel_recover "$1"
)
selection_locked() {
    take_switch_lock "$1" || return 4
    if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
    case "$1" in
        selection_worker) ;;
        sel_rollback)
            sel_load && [ "$SEL_ID:$SEL_PHASE:$SEL_TOKEN" = "-:intent:${ENODIA_SELECTION_TOKEN:-}" ] || return 1 ;;
        selection_gate) selection_gate "$2"; return ;;
        *) selection_gate || return 4 ;;
    esac
    "$@"
}
# Use the switch lock so that the home server comes from the same active selection.
cmd_failover_settings() {
    case "$1" in ''|off|sticky|home) ;; *) return 1 ;; esac
    case "$2" in ''|cross|direct) ;; *) return 1 ;; esac
    case "$3" in ''|0|1) ;; *) return 1 ;; esac
    [ -n "$1$2$3" ] || return 1
    if [ "$1" = home ] && [ ! -s "$ENODIA_STATE/.failover-home" ] && [ -s "$ENODIA_STATE/.active" ]; then
        sel_edit .failover-home "$ENODIA_STATE/.active" .failover-mode home || return 1
    elif [ -n "$1" ]; then
        lbl_commit "$ENODIA_STATE/.failover-mode" "$1" || return 1
    fi
    [ -z "$2" ] || lbl_commit "$ENODIA_STATE/.failover-escalate" "$2" || return 1
    [ -z "$3" ] || lbl_commit "$ENODIA_STATE/.failover-masque" "$3"
}
selection_admit() (
    sel_paths "$2" && sel_name "$3" || return 1
    _sa_pid=$5
    cfg_row_edit_lock "$_sa_pid" >/dev/null 2>&1 || return 1
    trap 'cfg_row_unlock "$_sa_pid" >/dev/null 2>&1' EXIT
    if [ "$2" = awg ] && [ -f "$ENODIA_DIR/slots.sh" ] &&
        sh "$ENODIA_DIR/slots.sh" key-holder "$3" main >/dev/null 2>&1; then return 1; fi
    [ -z "$4" ] || lbl_cfg_matches "$ENODIA_STATE/$SEL_POOL/$3.$SEL_EXT" "$4" || return 1
    if [ "$2" = xray ]; then
        [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] || return 1
        . "$ENODIA_DIR/xray-profile-lib.sh"
    fi
    SEL_OFF_AT_ADMIT=$(sel_off_token) || return 1
    SEL_BINDINGS=.transport
    [ "$2" != awg ] || SEL_BINDINGS=".transport .slots"
    _sa_mode=stage
    if [ "$(implied)" = "$2" ] && ! sel_barred; then _sa_mode=live; fi
    sel_prepare "$1" "$2" "$_sa_mode" "$3"
)
selection_awg() (
    SEL_OFF_AT_ADMIT=$(sel_off_token) || return 1
    SEL_HOME_PROBE=0
    if [ "${4:-}" = live-only-probe ]; then
        [ "$(implied)" = awg ] && ! sel_barred &&
            [ "$(cat "$ENODIA_STATE/.failover-mode" 2>/dev/null)" = home ] || return 4
        _sel_home=$(cat "$ENODIA_STATE/.failover-home" 2>/dev/null)
        [ "${_sel_home:-default}" = "$2" ] || return 4
        # A cold trial releases the reserve before it can ask home. Reserve
        # the shared test interface first, while deferral still costs nothing.
        [ ! -d "$TRY_LOCK" ] || ! lbl_lock_live "$TRY_LOCK" "$TRY_LOCK_HOLDERS" || return 7
        lbl_lock_take "$TRY_LOCK" "$TRY_LOCK_HOLDERS" || return 7
        trap 'lbl_lock_drop_owned "$TRY_LOCK"' EXIT
        TRY_RESERVED=$$; export TRY_RESERVED
        SEL_HOME_PROBE=1
    fi
    if [ "$1" = stage ] || sel_barred; then
        [ "${4:-}" != live-only ] || return 4
        sel_replace awg "$2" "$3"; return
    fi
    sel_prepare - awg live "$2" "$3" "$1" ||
        { printf 'AmneziaWG: не удалось разложить конфиг %s.\n' "$2" >&2; return 1; }
    sel_worker -
)
selection_config() (
    # Selected raw edits claim the working copy and saved profile together.
    # A subscription refresh can pass an already published saved profile.
    SEL_OFF_AT_ADMIT=$(sel_off_token) || return 1
    sel_paths "$1" && sel_name "$2" || return 1
    _sec_kind=$1 _sec_name=$2 _sec_src=$3 _sec_op=$4
    _sec_pool="$SEL_POOL/$_sec_name.$SEL_EXT"
    case "$_sec_kind" in xray) _sec_live=xray.json ;; hy2) _sec_live=hysteria.yaml ;; *) return 1 ;; esac
    _sec_marker=${SEL_FILES#* }
    set --
    [ "$_sec_op" = refresh ] || set -- "$_sec_pool" "$_sec_src"
    if [ "$_sec_name" = "$(cat "$ENODIA_STATE/$_sec_marker" 2>/dev/null)" ] && [ "$_sec_op" != save-only ]; then
        set -- "$@" "$_sec_live" "$_sec_src"
        if [ "$(implied)" = "$_sec_kind" ] && ! sel_barred; then
            SEL_BINDINGS=".transport $_sec_marker"
            sel_prepare_edit "$_sec_kind" live "$@" && sel_worker -
            return
        fi
    fi
    [ "$#" -gt 0 ] && sel_edit "$@"
)
selection_warp_main() (
    sel_name "$1" && [ "$#" = 4 ] && [ "$3" = .warp-reg ] &&
        [ "$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')" = "$1" ] || return 1
    SEL_BINDINGS=".transport .active .slots"
    _swm_mode=stage
    if [ "$(implied)" = awg ] && ! sel_barred; then _swm_mode=live; fi
    _swm_cache=-
    if [ "$_swm_mode" = live ] && sel_file "$ENODIA_STATE/awg0.conf"; then _swm_cache="$ENODIA_STATE/awg0.conf"; fi
    sel_prepare_edit awg "$_swm_mode" "configs/$1.conf" "$2" "$3" "$4" \
        awg.conf "$2" amnezia_for_awg.conf "$2" awg0.conf "$_swm_cache" || { sel_prepare_failed; return 1; }
    sel_worker -
    case $? in
        0) ;;
        5) return 5 ;;
        *) if sel_pending; then return 3; fi; return 1 ;;
    esac
    # A non-AWG transport may be carrying while the selected AWG is kept warm.
    if [ "$_swm_mode" = stage ] && [ -e /sys/class/net/awg0 ] && ! sel_barred; then cmd_rewarm awg || :; fi
    return 0
)
selection_tt_edit() (
    sel_name "$1" || return 1
    SEL_OFF_AT_ADMIT=$(sel_off_token) || return 1
    _ste_main=0
    if [ "$(implied)" = trusttunnel ] && ! sel_barred &&
       [ "$(cat "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null)" = "$1" ]; then _ste_main=1; fi
    if [ "$_ste_main:$3" = 0: ]; then
        sel_edit "trusttunnel-configs/$1.toml" "$2" || return 4
        return 0
    fi
    SEL_BINDINGS=".transport .trusttunnel-active .slots"
    sel_tt_scope "$_ste_main-$3" || return 4
    sel_prepare_edit trusttunnel live "trusttunnel-configs/$1.toml" "$2" || return 4
    sel_worker -; _ste_rc=$?
    if [ "$_ste_rc" != 0 ] && sel_pending; then return 2; fi
    return "$_ste_rc"
)
selection_ranked() (
    # Confirm the measured pair again under the same lock as publication.
    # Never stage a selection for a future VPN-on, or follow a new protocol.
    [ -f "$ENODIA_DIR/server-checks-lib.sh" ] || return 4
    . "$ENODIA_DIR/server-checks-lib.sh"
    . "$ENODIA_DIR/ks-lib.sh"
    sel_paths "$1" && sel_name "$2" && sel_name "$5" && [ "$2" != "$5" ] || return 4
    _sr_active=${SEL_FILES##* }
    _sr_old="$ENODIA_STATE/$SEL_POOL/$2.$SEL_EXT"
    _sr_new="$ENODIA_STATE/$SEL_POOL/$5.$SEL_EXT"
    _sr_op=
    case "$9" in *' active 1') [ "$1" != awg ] || _sr_op=switch ;; *' active 0') ;; *) return 4 ;; esac
    if [ "$1" = xray ]; then
        [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && . "$ENODIA_DIR/xray-profile-lib.sh" || return 4
    fi
    if [ "$1" = awg ]; then
        if [ -f "$SLOTS_SH" ]; then
            sh "$SLOTS_SH" key-holder "$5" main >/dev/null 2>&1 && return 4
        elif [ -f "$ENODIA_STATE/.slots" ] &&
            awk -F '\t' '$1 ~ /^([2-9]|1[0-3])$/ && $3=="awg" && $6=="on" {found=1} END {exit !found}' "$ENODIA_STATE/.slots"; then
            return 4
        fi
    fi
    SEL_BINDINGS=.transport
    [ "$1" != awg ] || SEL_BINDINGS='.transport .slots'
    [ "$(active)" = "$1" ] && ! sel_barred && ! watchdog_direct && [ ! -e "$KS_DIRECT" ] &&
        [ "$(cat "$ENODIA_STATE/$_sr_active")" = "$2" ] &&
        lbl_cfg_matches "$_sr_old" "$3" && lbl_cfg_matches "$_sr_new" "$6" &&
        [ "$8" = "$(sc_day)" ] && [ -n "$8" ] &&
        [ "$(cat "$ENODIA_STATE/.ranking-night" 2>/dev/null)" != "$8" ] || return 4
    sel_prepare - "$1" live "$5" "" "$_sr_op" || return 1
    # The journal has frozen the exact candidate. Reserve this night BEFORE
    # touching the network, so even a power cut cannot cause a second switch.
    if ! { lbl_cfg_matches "$SEL_J/source" "$6" && lbl_cfg_matches "$_sr_old" "$3" &&
        [ "$(cat "$ENODIA_STATE/$_sr_active")" = "$2" ] && [ "$(active)" = "$1" ] &&
        { [ "$1" != xray ] || { [ "$(sc_road "$2")" = "$4" ] && [ "$(sc_road "$5")" = "$7" ]; }; } &&
        [ "$(sh "$ENODIA_DIR/update-sched.sh" get ranking)" = "$9" ] &&
        ! sel_barred && ! watchdog_direct && [ ! -e "$KS_DIRECT" ] && lbl_commit_out "$ENODIA_STATE/.ranking-night" echo "$8"; }; then
        sel_recover; return 4
    fi
    # Once claimed, even a successful rollback (worker rc 4) is a failed trial.
    sel_worker - || return 1
)
selection_try() (
    SEL_BINDINGS=.transport
    [ "$(implied)" = "$1" ] && ! sel_barred || return 1
    sel_prepare - "$1" live "$2" "$3" && sel_worker - && return 0
    sel_pending && return 4
    return 1
)
selection_worker() {
    if ! sel_load || [ "$SEL_ID:$SEL_PHASE" != "$1:prepared" ]; then selection_gate; return 1; fi
    sel_worker "$1"
}

# Переиграть DNS АКТИВНОГО транспорта (не трогая маршрутизацию/несущую). Панель зовёт при
# live-переключении DoH (on/off) и смене резолвера: каждый DNS-сеттер плагина проходит через
# doh_apply_dns — DoH-вкл ставит dnsmasq→локальный прокси + марку резолвера, DoH-выкл
# возвращает прежний путь транспорта БАЙТ-В-БАЙТ. Единая «reapply DNS» для всех транспортов.
# Нет активного транспорта (fail-open) → применяем DoH direct напрямую (при выключенном DoH —
# no-op: прямой публичный DNS уже стоит с момента релинквиша несущей).
cmd_dns() {
    t="${1:-$(active)}"
    if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
    if [ -n "$t" ]; then
        # FAIL-OPEN AmneziaWG: выбран awg, а маршрута в несущую НЕТ — safety_off снял default из table 1000, а `.transport` и
        # тёплый awg0 оставил. DNS плагина — туннельный (адрес резолвера VPS через awg0) ⇒ весь дом без имён до повторного
        # safety_off. Туда вели три пути: «Попробовать сейчас», включение шифрования и сверка указателя сторожа (ревью ветки
        # fix/dot-proxy-tails, круг 2). Судим по ФАКТУ сети (ip-lib.sh::carrier_iface), а не по строке FAILOPEN; развилка та же,
        # что у safety_off. ТОЛЬКО awg (круг 3): у xray/hy2 несущая пропадает и при живом транспорте (умер hev), сторож чинит её
        # ФАЗОЙ 0 БЕЗ повторной настройки DNS — прямой режим, поставленный здесь, так и остался бы мимо туннеля при зелёной
        # панели; а их DNS без несущей и так безвреден (марка резолвера при пустой table 1000 проваливается в main). Возврат awg —
        # всегда через `up`, а тот зовёт restore_vpn_dns. Выключенный вручную VPN (`.vpn-off`) плагин ведёт сам (carrier_barred).
        case "$t" in awg)
            if [ ! -f "$ENODIA_STATE/.vpn-off" ] && command -v carrier_iface >/dev/null 2>&1 && [ -z "$(carrier_iface)" ]; then
                if command -v doh_apply_dns >/dev/null 2>&1; then
                    doh_apply_dns direct
                    case "$?" in 0) return 0 ;; 1) ;; *) return 1 ;; esac
                fi
                command -v doh_restore_plain_dns >/dev/null 2>&1 || return 1
                doh_restore_plain_dns
                return $?
            fi ;;
        esac
        p=$(plugin_for "$t"); [ -f "$p" ] && { sh "$p" dns; return $?; }
    fi
    if command -v doh_apply_dns >/dev/null 2>&1; then
        doh_apply_dns direct
        case "$?" in 0) return 0 ;; 2) return 1 ;; esac
    fi
    # DoH не взял DNS на себя (тумблер снят либо откат), а транспорта НЕТ ⇒ у 00-upstream.conf
    # не осталось владельца ВООБЩЕ, и «оставить как было» означает оставить указатель на уже
    # погашенный локальный прокси. Ровно так установка «только панель» после «включил-выключил»
    # оставалась без DNS всей сетью (живой AX3600, 31.08.2026). Снять наш мёртвый указатель —
    # единственное честное действие; чужую строку doh_release_upstream не трогает.
    if command -v doh_release_upstream >/dev/null 2>&1; then
        doh_release_upstream
        [ "$?" != 2 ]
        return $?
    fi
    return 0
}

# --- ДОП-ВЫХОДЫ (слоты мульти-транспорта, Ф0; дизайн: заметки разработки «мультитранспорт-дизайн») ---
# Оркестратор — единственная точка, через которую рантайм (heal/watchdog/панель) трогает
# НЕСУЩИЕ слотов (как с основным транспортом: имя файла плагина нигде больше не хардкодится).
# Контракт плагина расширен ОПЦИОНАЛЬНЫМИ вербами `slot-up|slot-down <id> <config>`: плагин
# без поддержки слотов (Ф0 — все) падает в своё `*) usage; exit 2` — глотаем шум и честно
# сообщаем, слот остаётся жить по fallback-политике. Куда смотрит ip rule слота, решает
# mark-core (FALLBACK-AWARE, см. его слот-блок): после любого slot-up/down достаточно
# переиграть маркировку — правило само встанет (живая table 100N / table 1000 = main / direct).
SLOTS_SH="$ENODIA_DIR/slots.sh"
TAB='	'

# Heal prepares AWG before main up, while a switch can enter here directly.
# Only a cold slot needs a raise. Leave liveness and retries to its watchdog.
dns_exit_before_up() (
    [ -s "$ENODIA_STATE/.doh-exit" ] && [ -f "$ENODIA_DIR/dns-lib.sh" ] || exit 0
    . "$ENODIA_DIR/dns-lib.sh"
    command -v dns_exit_get >/dev/null 2>&1 && dns_exit_get || exit 0
    slot_owned_default "$DNS_EXIT_ID" awg && exit 0
    [ -n "$(dns_exit_row admitted "$DNS_EXIT_ID")" ] || exit 0
    cmd_slot_up "$DNS_EXIT_ID" >/dev/null 2>&1
)
main_road_before_up() {
    [ ! -s "$ENODIA_STATE/.doh-exit" ] || dns_exit_before_up || :
    [ -s "$ENODIA_STATE/.cfg-via" ] || return 0
    case "$1" in
        awg) _mr_marker=.active ;;
        xray|hy2|trusttunnel) _mr_marker=.$1-active ;;
        *) return 0 ;;
    esac
    ( ENODIA_GO_MAIN_TRANSPORT=$1; export ENODIA_GO_MAIN_TRANSPORT
      road_before_alt "$1" "$(head -n1 "$ENODIA_STATE/$_mr_marker" 2>/dev/null)" )
}
failback_road_up() {
    [ -n "$1" ] && ip route show table "$(slot_table "$1")" 2>/dev/null | grep -q '^default '   # not-wan: road table
}
failback_prepare() {   # prospective kind, config, outgoing road
    _fr_new=$(go_config_road "$1" "$2")
    if [ "$1" != trusttunnel ] && ! go_judge "$1" return; then
        # Lend the old road's place only when the new route actually needs it.
        [ -n "$_fr_new" ] && [ "$3" != "$_fr_new" ] && failback_road_up "$3" || return 7
        cmd_slot_down "$3" carrier || return 7
        go_judge "$1" return || return 7
    fi
    [ -n "$_fr_new" ] || return 0
    if ! failback_road_up "$_fr_new"; then
        _fr_started=$_fr_new
        road_before_alt "$1" "$2"
        failback_road_up "$_fr_new" || return 7
        [ "$1" = trusttunnel ] || go_judge "$1" return || return 7
    fi
}
failback_drop_trial_road() {
    [ -z "${_fr_started:-}" ] || cmd_slot_down "$_fr_started" carrier
}
failback_awg_probe() {
    _fap_out=$(ENODIA_GO_RETURN_PROBE=1 TRY_REQUIRE_ROAD="$2" TRY_ROAD="$1" \
        sh "$(plugin_for awg)" try "$ENODIA_STATE/configs/$1.conf" https://1.1.1.1/cdn-cgi/trace 10 </dev/null) || return $?
    printf '%s\n' "$_fap_out" | grep -q '^ip='
}
road_before_alt() (   # only an enabled AWG road, and only when its table is empty
    [ -s "$ENODIA_STATE/.cfg-via" ] && [ -f "$ENODIA_DIR/road.sh" ] || exit 0
    _rba_id=$(sh "$ENODIA_DIR/road.sh" eligible "$1" "$2" "${3:-}" 2>/dev/null); _rba_peer=$?
    case "$_rba_id" in [2-9]|1[0-3]) ;; *) exit 0 ;; esac
    [ "$_rba_peer" = 0 ] && ip route show table "$(slot_table "$_rba_id")" 2>/dev/null | grep -q '^default ' && exit 0   # not-wan: road table
    _slot_dispatch slot-up "$_rba_id" >/dev/null 2>&1
    case "$?:${3:-}" in 7:[2-9]|7:1[0-3]) exit 7 ;; esac
)

# Диспетч верба в плагин транспорта слота БЕЗ переигрыша маркировки (внутренний кирпич:
# slots-up гоняет его в цикле и переигрывает mark-core ОДИН раз на всех). Код 2 = «плагин
# слоты не умеет» (Ф0-норма, usage-шум глотаем), 1 = слот не найден/выключен/нет плагина.
# On slot-down «no plugin» is 2 as well: a transport this code does not know raised nothing, so there is nothing to take down.
_slot_dispatch() {
    if [ -n "$ENODIA_SLOTS_OWNER" ] || [ ! -f "$SLOTS_SH" ] || [ ! -s "$ENODIA_STATE/.slots" ]; then
        _slot_dispatch_locked "$@"
    else
        sh "$SLOTS_SH" dispatch-carrier "$@"
    fi
}
_slot_dispatch_locked() {
    sverb="$1"; sid="$2"
    if [ "$sverb" = sweep-end ]; then
        [ -f "$ENODIA_DIR/transport-byedpi.sh" ] || return 2
        sh "$ENODIA_DIR/transport-byedpi.sh" "$sverb" "$sid"
        return $?
    fi
    sline=$([ -f "$SLOTS_SH" ] && sh "$SLOTS_SH" show "$sid" 2>/dev/null)
    [ -n "$sline" ] || { echo "[transport] нет слота №$sid"; return 1; }
    # id, name, transport, config, fallback, on|off — by the shell: every exit asks here on every tick
    _sdr=${sline#*"$TAB"}; _sdr=${_sdr#*"$TAB"}; st=${_sdr%%"$TAB"*}
    _sdr=${_sdr#*"$TAB"}; scfg=${_sdr%%"$TAB"*}; _sdr=${_sdr#*"$TAB"}; _sdr=${_sdr#*"$TAB"}
    [ "${_sdr%%"$TAB"*}" = on ] || { echo "[transport] слот №$sid выключен"; return 1; }
    if [ "$sverb:$3" = slot-down:preserve-kept ] && slot_kept "$sid"; then return 0; fi
    # `slot-down <id> judged <transport> <config>`: the watchdog's verdict is about THAT server. Bound to another one since (the panel, a
    # rule, a repick) ⇒ 9, nothing touched: the teardown would take the fresh working carrier away. Asked here, under the registry lock.
    if [ "$sverb:$3" = slot-down:judged ] && [ "$st$TAB$scfg" != "$4$TAB${scfg:+$5}" ]; then   # an old row may hold no config
        echo "[transport] выход №$sid уже перевели на $st $scfg — не гашу"; return 9
    fi
    # …and, 6th argument, the digest of the config the verdict was measured on: a subscription refresh or a new key keeps the name
    # and changes the server. No digest (an older caller, an unreadable file) — the name alone, as before.
    if [ "$sverb:$3" = slot-down:judged ] && [ -n "$6" ] && [ -f "$ENODIA_DIR/label-lib.sh" ]; then
        _sjd=$(. "$ENODIA_DIR/label-lib.sh"; _sjp=$(lbl_cfg_path "$st" "$scfg") && lbl_cfg_digest "$ENODIA_STATE/$_sjp")
        if [ -n "$_sjd" ] && [ "$_sjd" != "$6" ]; then
            echo "[transport] конфиг $scfg выхода №$sid изменился за время проверки — не гашу"; return 9
        fi
    fi
    case "$sverb" in
        slot-reload|sweep-*) [ "$st" = byedpi ] || return 1 ;;
    esac
    case "$sverb" in
        slot-down) ;;
        *)
            slot_admitted "$sid" "$st" || return 4 ;;
    esac
    case "$sverb:$st" in
        slot-down:masque)
            if ! masque_cleanup_needed "$sid"; then
                ct_flush_slot "$sid" origin
                return 0
            fi ;;
        slot-up:trusttunnel) road_before_alt "$st" "$scfg" "$sid" ;;
        slot-up:awg|slot-probe:awg)
            # Lift legacy WARP configs (Jc < WARP_JC_MIN) BEFORE the AWG plugin raises or probes the exit — single point shared by
            # main_road_before_up / road_before_alt (boot 5.6, switch, failback, trusttunnel), slots-up (heal 5.13b, repair,
            # vpn-toggle on), cmd_slot_up, cmd_slot_rebind and cmd_slot_probe. FILE ONLY: a down exit gets its single cold raise
            # with Jc >= WARP_JC_MIN below; a LIVE exit keeps its daemon (warm path) and takes Jc at its next natural raise. Tearing
            # a live exit down to apply Jc lost a working exit on AX3600: the cold re-raise was refused by the Go memory admission.
            if [ "${ENODIA_WARP_LIFT:-}" != 1 ] && [ -f "$ENODIA_DIR/warp.sh" ] && [ -n "$scfg" ] && [ "$scfg" != '-' ]; then
                ENODIA_WARP_LIFT=1 sh "$ENODIA_DIR/warp.sh" lift-jc "$scfg" norestart 3>&-
                [ "$?" != 1 ] || return 1
            fi ;;
    esac
    sp=$(plugin_for "$st")
    if [ ! -f "$sp" ]; then
        echo "[transport] нет плагина для '$st'"
        if [ "$sverb" = slot-down ]; then ct_flush_slot "$sid" origin; return 2; fi
        return 1
    fi
    case "$sverb" in
        sweep-apply) sout=$(sh "$sp" "$sverb" "$3" "$sid" 2>&1) ;;
        *) sout=$(sh "$sp" "$sverb" "$sid" "$scfg" 2>&1) ;;
    esac
    src=$?
    if [ "$src" = 2 ]; then
        [ "$sverb" != slot-down ] || ct_flush_slot "$sid" origin
        echo "[transport] '$st' пока не умеет слоты — выход №$sid живёт по fallback-политике"
    else
        [ -n "$sout" ] && printf '%s\n' "$sout"
    fi
    return $src
}

# Plugins retire their carrier's flows. Static lookups do not move on a carrier flap.
apply_slot_marking() { sh "$MARK_CORE" "slot-${1:-repair}" >/dev/null 2>&1; }
cmd_slot_up()   { _slot_dispatch slot-up "$1";   src=$?; [ "$src" = 7 ] || [ "$2" = carrier ] || apply_slot_marking; return $src; }
# $2 = carrier (the caller replays the marking) | judged <transport> <config> [digest] (9 = rebound since: whoever did it has marked
# the exit).
cmd_slot_down() { _slot_dispatch slot-down "$@"; src=$?; [ "$2" = carrier ] || [ "$src" = 9 ] || apply_slot_marking; return $src; }
cmd_slot_rebind() {
    # A tunnel can stay down while its fallback rules apply successfully.
    _tsr_state=''
    if [ "$2" = on ]; then
        if ! slot_admitted "$1"; then _tsr_state=off
        elif _slot_dispatch slot-up "$1" >/dev/null 2>&1; then _tsr_state=up
        elif [ -f "$SLOTS_SH" ] && [ "$(sh "$SLOTS_SH" show "$1" | cut -f3)" = zapret ]; then return 1
        else _tsr_state=down
        fi
    fi
    sh "$MARK_CORE" slot-replay >/dev/null || return 1
    [ -z "$_tsr_state" ] || printf '%s\n' "$_tsr_state"
}
# Здоровье ДОП-ВЫХОДА (Ф3) — БЕЗ переигрыша маркировки, её зовёт watchdog каждый тик. Плагин отвечает 0 = жив / 1 = просел;
# 2 = «не умеет slot-health» (тогда сторож решает по своим признакам, как для awg/byedpi); 5 = сервер жив, путь через hev мёртв и
# перезапуск не помог; 4 = путь через hev мёртв, но идёт смена транспорта — не судили. Маршрутов проба не меняет, но
# ЗАЛИПШИЙ hev выхода плагин перезапускает на месте (slot-tun-lib.sh::slot_hev_path_check: TUN выхода пересоздаётся вместе с его
# default в table 100N, ip rule не трогается) — поэтому вывод НЕ глушим: строку «hev перезапущен» должен увидеть лог сторожа.
cmd_slot_health() { _slot_dispatch slot-health "$1"; }
# ВОЗВРАТ СНЯТОГО ВЫХОДА (зовёт сторож, когда несущей выхода нет): плагин пробует сервер, не трогая маршрутов, и достраивает выход
# лишь при ответе (разбор — transport-awg.sh cmd_slot_probe). Маркировку переигрываем ТОЛЬКО при возврате: неудачная попытка
# ничего не меняла, а переигрыш на каждой — лишняя работа каждые пару минут. Коды плагина: 0 вернулся · 1 нет ответа · 3 ключ
# занят · 4 несущая не встала (сервер не судили) · 5 несущая уже есть · 6 выход сменили по ходу · 2 не умеет (альты, старый плагин).
cmd_slot_probe() { _slot_dispatch slot-probe "$1"; src=$?; [ "$src" != 0 ] || apply_slot_marking; return $src; }

# ИМЯ НЕСУЩЕЙ ДОП-ВЫХОДА (`awgN` у AWG, `ttN` у TrustTunnel, `xtunN` у SOCKS-транспортов, ПУСТО у zapret — своей несущей у десинка
# нет вовсе). Спрашивает УЧЁТ ТРАФИКА: «сколько прошло через выход №N» считается по счётчикам его
# интерфейса, и формула «id -> имя» обязана иметь одного владельца на транспорт (у awg — slot_iface,
# у SOCKS-транспортов — slot_tun в slot-tun-lib.sh). Третья копия в traffic-acct.sh разъехалась бы молча:
# счётчики читались бы у несуществующего имени, а карточка вечно показывала бы ноль.
# ТИХИЙ ВЕРБ: на кодах 1/2 (`нет слота`, `выключен`, `плагин не умеет слоты`) НЕ печатаем ничего —
# _slot_dispatch в этих случаях объясняется словами, а нам нужно ИМЯ или пустота. Читатель зовёт нас
# в цикле по всем слотам, и «[transport] слот №3 выключен» стал бы именем интерфейса.
cmd_slot_iface() {
    _sifo=$(_slot_dispatch slot-iface "$1" 2>/dev/null); _sifr=$?
    [ "$_sifr" = 0 ] || return "$_sifr"
    # Плагин ОТВЕЧАЕТ ОДНИМ СЛОВОМ. Не наше дело чинить чужой вывод, но и пропускать многострочный
    # шум в учёт нельзя: берём первую строку и режем пробелы (тот же приём, что у чтения .transport).
    printf '%s\n' "$_sifo" | head -n1 | tr -d ' \t\r'
}
# HOW OLD AN EXIT'S CARRIER IS — seconds since its daemon started (the plugin's fact, from /proc; nothing — no daemon, or the
# plugin does not know the verb). The watchdog asks it before it judges a carrier that has NEVER shaken hands: one that is seconds
# old has not been asked yet. A QUIET verb, like slot-iface: on codes 1/2 nothing is printed — a refusal's words («выход №5 …»)
# would be read as a number.
cmd_slot_age() {
    _sago=$(_slot_dispatch slot-age "$1" 2>/dev/null); _sagr=$?
    [ "$_sagr" = 0 ] || return "$_sagr"
    printf '%s\n' "$_sago" | head -n1 | tr -d ' \t\r'
}

# Поднять несущие ВСЕХ включённых слотов (boot/heal, зовёт heal.sh 5.13b). Ф0: плагины
# слоты не умеют — каждый слот сообщит и останется на fallback; mark-core переигрываем один
# раз в конце (он же донесёт марки слот-сетов, созданных groups/geo ПОСЛЕ up-пути несущей).
# Inside an update (heal.sh replay under the panel's run) the exits are the re-apply's slowest step — each one waits for its
# server's handshake — so the screen is told «N of M» and which exit rises now, by number and name (prog-lib.sh). The library is
# loaded only then: this verb runs on every boot and every «Включить VPN», where it would be parsed for nothing.
cmd_slots_up() {
    [ -f "$SLOTS_SH" ] || return 0
    sids=$(sh "$SLOTS_SH" list-admitted 2>/dev/null | cut -f1)
    [ -n "$sids" ] || return 0
    if [ "${ENODIA_UPD_PROG:-}" = 1 ] && [ -f "$ENODIA_DIR/prog-lib.sh" ]; then . "$ENODIA_DIR/prog-lib.sh"; fi
    command -v prog_sub >/dev/null 2>&1 || { prog_sub() { :; }; prog_now() { :; }; }
    # The count only inside an update: outside it nobody reads it, and this verb runs on every boot, rule repair and group save.
    _sum=0; _sun=0; _suk=0
    if [ "${ENODIA_UPD_PROG:-}" = 1 ]; then for sid in $sids; do _sum=$((_sum + 1)); done; fi
    prog_sub exits now 0 "$_sum"
    for sid in $sids; do
        case " $1 " in *" $sid "*) continue ;; esac
        # The exit's name is base64 in the registry (Cyrillic, spaces, emoji): decoded for the screen only — and only inside an
        # update, the argument is worked out before the writer could say «not now» — a broken one is just not named.
        if [ "${ENODIA_UPD_PROG:-}" = 1 ]; then prog_now exit "$sid" "$(sh "$SLOTS_SH" show "$sid" 2>/dev/null | cut -f2 | base64 -d 2>/dev/null)"; fi
        _slot_dispatch slot-up "$sid" && _suk=$((_suk + 1))
        _sun=$((_sun + 1)); prog_sub exits now "$_sun" "$_sum"
    done
    apply_slot_marking replay
    # Done means «each was asked», and the count says how many rose: an exit whose server is down is the watchdog's to bring back,
    # not a failed update — the screen shows «выходы 3 из 4».
    prog_sub exits ok "$_suk" "$_sum"
    return 0
}

# ОПУСТИТЬ несущие ВСЕХ включённых слотов — зеркало slots-up, и заводится оно не для симметрии.
# ЗАМЕР НА ЖЕЛЕЗЕ (BE7000, 02.09.2026): после «выключить VPN» zapret-слот продолжал работать —
# nfqws жив, правила NFQUEUE в mangle POSTROUTING на месте, ютуб по-прежнему шёл через десинк,
# а шапка панели писала «весь трафик идёт напрямую». `vpn-toggle off` снимал слотовые `ip rule`
# (0x2..0xd), но у zapret-выхода ip rule НЕТ ВООБЩЕ: он не маршрутизирует, а правит пакеты на
# форварде. То же и у туннельных слотов, только тише: демон и xtunN оставались жить.
# Критерий, который правка «выключение = состояние» поставила себе сама: после `off` роутер
# обязан быть ТЕМ ЖЕ, что после ребута с флагом, — а heal с флагом слоты не поднимает вовсе.
# Реестр НЕ трогаем (слот остаётся `on`): человек выключил VPN, а не выход — обратно их поднимет
# `on` через heal replay (5.13b), тем же путём, что и после перезагрузки.
cmd_slots_down() {
    [ -f "$SLOTS_SH" ] || return 0
    if [ "$1" = preserve-kept ] && ! command -v slot_kept >/dev/null 2>&1; then return 1; fi
    sids=$(sh "$SLOTS_SH" list-enabled 2>/dev/null | cut -f1)
    [ -n "$sids" ] || return 0
    _sd_fail=0
    for sid in $sids; do
        _slot_dispatch slot-down "$sid" "$1" || [ "$?" = 2 ] || _sd_fail=1
    done
    apply_marking
    return "$_sd_fail"
}

# Верб `slots` (статус включённых доп-выходов) СНЯТ — это был мёртвый дубль: на тот же вопрос
# отвечает `slots.sh state` (его читают панель и cgi-bin/status), а здешняя копия отвечала
# СВОИМ словарём (table100N/main/direct против up/dead/fallback/direct/down/idle/off) и уже
# начала расходиться — плюс её `grep -E "\S"` был GNU-расширением, на busybox не гарантированным.
# Потребителей в репо не было ни одного. Единственная истина по состоянию выхода — slots.sh.

if [ -f "$ENODIA_DIR/panel-job-lib.sh" ]; then . "$ENODIA_DIR/panel-job-lib.sh"; fi

case "$1" in
    byedpi-sweep)
        [ -f "$ENODIA_DIR/transport-byedpi.sh" ] || exit 2
        if [ -n "$3" ]; then _slot_dispatch "$2" "$3" "$4"
        else sh "$ENODIA_DIR/transport-byedpi.sh" "$2" "$4"; fi ;;
    slot-ready) slot_ready "$2" ;;
    slot-reload) _slot_dispatch "$1" "$2" ;;
    dispatch-held) [ -n "$ENODIA_SLOTS_OWNER" ] || exit 1; shift; _slot_dispatch_locked "$@" ;;
    active)   active; echo ;;
    rollback-guard) cmd_rollback_guard "$2" ;;
    configured) cmd_configured ;;
    require-config) cmd_require_config "$2" "$3" ;;
    ready)    cmd_ready "$2" "$3" ;;
    marking)  cmd_marking "$2" ;;   # машинно: везёт ли транспорт по марке (0 да · 1 нет · 2 старая копия)
    names)    cmd_names ;;
    list)     cmd_list ;;
    summary)  cmd_summary ;;
    label)    cmd_label "$2" ;;
    zapret-back) cmd_next "" ;;
    mem-check) mem_warning "$2" "$3" || printf '{"verdict":"ok"}\n' ;;
    installed) cmd_installed "$2" ;;
    next)     cmd_next "$2" ;;
    reserve-masque) masque_reserve ;;
    up)       cmd_up "$2" "$3" ;;
    down)     cmd_down "$2" ;;
    cold)     cmd_cold "$2" ;;      # «выключили VPN»: погасить и ТЁПЛЫЕ резервы (без аргумента — все)
    awg-needed) cmd_awg_needed ;;
    reserve-awg) cmd_reserve_awg "$2" "$3" ;;
    rewarm)   cmd_rewarm "$2" ;;
    switch)   if [ "$3" = --home ] && command -v pj_vpn_owner >/dev/null 2>&1; then
                  pj_vpn_owner selection_locked cmd_switch "$2" "$3"
              else selection_locked cmd_switch "$2" "$3"; fi ;;   # $3 = --home («выбрал человек»), см. cmd_switch
    # restart — the ACTIVE transport again, its daemon started afresh from the installed file (Components → «Перезапустить»).
    # Same path as a switch (lock, marking, VPN-off guards); the only difference is the forced `down`, see cmd_switch.
    restart)  SWITCH_RESTART=1; selection_locked cmd_switch ;;
    replay-pending) selection_locked cmd_replay_pending "$2" ;;
    health)   cmd_health "$2" ;;
    live)     cmd_live ;;           # машинно: живо ли что-то из снимаемого «Отключить VPN» (доводчик выключения)
    failover) selection_locked cmd_failover "$2" ;;
    failover-settings) selection_locked cmd_failover_settings "$2" "$3" "$4" ;;
    select-admit) shift; selection_locked selection_admit "$@" ;;
    select-awg) shift; selection_locked selection_awg "$@" ;;
    select-warp) shift; selection_locked sel_warp_edit "$@" ;;
    select-warp-main) shift; selection_locked selection_warp_main "$@" ;;
    select-edit) shift; selection_locked sel_edit "$@" ;;
    select-edit-road) shift; selection_locked sel_edit_untracked "$@" ;;
    select-rename-case) shift; SEL_RENAME=1; selection_locked sel_edit "$@" ;;
    select-config) shift; selection_locked selection_config "$@" ;;
    select-try) shift; selection_locked selection_try "$@" ;;
    select-ranked) shift; selection_locked selection_ranked "$@" ;;
    select-tt-edit) shift; selection_locked selection_tt_edit "$@" ;;
    select-import) selection_locked sel_import "$2" ;;
    select-worker) selection_locked selection_worker "$2" ;;
    select-pending) sel_pending && { [ -z "$2" ] || { sel_load && [ "$SEL_ID" = "$2" ]; }; } ;;
    select-status) . "$ENODIA_DIR/label-lib.sh"; sel_status "$2" ;;
    select-job) . "$ENODIA_DIR/label-lib.sh"; sel_job "$2" ;;
    select-snapshot) sel_snapshot ;;
    select-off-token) . "$ENODIA_DIR/label-lib.sh"; sel_off_token ;;
    select-member) sel_edit_path "$2" ;;
    select-import-members) sel_import "$2" members ;;
    select-stage) shift; selection_locked sel_replace "$@" ;;
    select-boot) case "$2" in start) : > "$SEL_BOOT_DEFER" ;; done) printf 'done\n' > "$SEL_BOOT_DEFER" ;; esac ;;
    select-trial) shift; selection_locked sel_prepare_trial "$@" ;;
    select-trial-accept)
        . "$ENODIA_DIR/label-lib.sh"
        sel_switch_owned && sel_load && [ "$SEL_TOKEN:$SEL_PHASE" = "${ENODIA_SELECTION_TOKEN}:intent" ] &&
            sel_accept && sel_recover accept ;;
    select-abort)
        if sel_pending; then selection_locked sel_rollback; ! sel_pending; fi ;;
    select-cache) . "$ENODIA_DIR/label-lib.sh"; sel_cache "$2" ;;
    select-track) shift; . "$ENODIA_DIR/label-lib.sh"; sel_track "$@" ;;
    select-recover)
        if sel_pending || sel_pair_pending; then
            if [ "$2" = tick ]; then
                if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
                command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
                if [ "$(uptime_s)" -lt "${3:-0}" ] && [ "$(cat "$SEL_BOOT_DEFER" 2>/dev/null)" != done ]; then exit 4; fi
            fi
            selection_locked selection_gate "$2"
        fi ;;
    select-awg-prepare) selection_locked sel_awg_prepare ;;
    select-awg-seed) selection_locked sel_awg_seed ;;
    dns)      cmd_dns "$2" ;;
    slots-up) cmd_slots_up "$2" ;;
    slots-down) cmd_slots_down "$2" ;;
    slot-up)   cmd_slot_up "$2" "$3" ;;
    dns-exit-before) dns_exit_before_up ;;
    slot-road-before) road_before_alt "$2" "$3" "$4" ;;
    slot-down) shift; cmd_slot_down "$@" ;;
    slot-rebind) cmd_slot_rebind "$2" "$3" ;;
    slot-firewall) _slot_dispatch slot-firewall "$2" ;;
    slot-health) cmd_slot_health "$2" ;;
    slot-probe) cmd_slot_probe "$2" ;;   # снятый выход: проба сервера без перепроводки, ответил — вернуть (сторож)
    slot-iface) cmd_slot_iface "$2" ;;   # имя несущей выхода №N (учёт трафика); пусто = считать нечем
    slot-age)  cmd_slot_age "$2" ;;       # how old the exit's carrier is, s (the watchdog); nothing = unknown
    slot-list) cmd_slot_list ;;      # транспорты, готовые нести ДОП-ВЫХОД (пикер в панели; ≠ list)
    *) echo "usage: $0 active|configured|ready [t]|marking <t>|names|list|summary|installed [t]|next <t>|zapret-back|up [t]|down [t]|cold [t]|rewarm <t>|switch <t> [--home]|mem-check <on|switch|zapret-off> [t]|restart|health [t]|live|failover [t]|dns [t]|slots-up|slots-down|slot-up <id>|slot-down <id>|slot-health <id>|slot-probe <id>|slot-iface <id>|slot-age <id>|slot-list"; exit 2 ;;
esac
