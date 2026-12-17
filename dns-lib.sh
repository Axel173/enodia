#!/bin/sh
# dns-lib.sh — общий резолв имени в IPv4 для транспортов (единственный источник истины).
#
# ЗАЧЕМ ОТДЕЛЬНЫМ ФАЙЛОМ: одна и та же функция нужна ТРЁМ несущим, и все три ловят одну и ту
# же граблю «имя сервера резолвится через ещё-не-поднятый туннель»:
#   - xray/hysteria — демон резолвит server-host при старте и падает FATAL без ретрая
#     (лечится seed_server_dns: address=/host/IP в локальный dnsmasq);
#   - AmneziaWG — `awg setconf` резолвит Endpoint-домен и при осечке отвергает ВЕСЬ конфиг
#     (awg0 встаёт ПУСТЫМ: private-key-set=0 peers=0 — проверено на железе 2026-07-15),
#     лечится подстановкой IP в Endpoint (см. awg_setup.sh).
# Раньше функция была продублирована в xray-transport.sh и transport-hy2.sh («зеркало»);
# третья копия под awg сделала бы расхождение неизбежным. Идиома source — как lists-lib.sh.
#
# ГРАБЛЯ (железо): busybox `nslookup HOST SERVER` ИГНОРИРУЕТ аргумент SERVER и всегда бьёт в
# системный resolver (=dnsmasq). Прежний цикл «nslookup @WAN/ISP/public» ДУМАЛ, что обходит
# dnsmasq, а шёл через тот же (возможно дохлый) dnsmasq и НЕ работал. Рабочий обход на этом
# busybox — только DoH ПО IP-ЛИТЕРАЛУ (curl 8.4.0 TLS; у 1.1.1.1/8.8.8.8 валидный IP-SAN-
# сертификат, DNS в цепочке нет). Идиома — iplist-update.sh fetch_url.
#
# ГРАБЛЯ №2 (лог живого роутера 01.08.2026): САМ DoH-фолбэк был заперт в ту же мёртвую несущую,
# ради обхода которой написан — и потому не срабатывал НИ РАЗУ, когда был нужен. Оба его
# резолвера роутер заворачивает в туннель собственными руками: 1.1.1.1/8.8.8.8 получают
# `mangle OUTPUT -j MARK 0x1` от set_xray_dns/set_hy2_dns (снимается лишь на релинквише, т.е.
# ПОСЛЕ перебора резервов), в awg-режиме DNS из конфига получает ещё и `ip route <dns>/32 dev
# awg0`, а 8.8.8.8 вдобавок лежит в iplist_set. Итог: подъём резервного сервера ПО ИМЕНИ
# невозможен ровно тогда, когда failover и нужен (кэш dnsmasq спасал лишь уже резолвленные
# имена) → «пул исчерпан» → cross/fail-open, и по кругу. Лечится bind'ом пробы к WAN-интерфейсу:
# SO_BINDTODEVICE (`--interface`) ходит МИМО fwmark-роутинга и мимо маршрута-по-адресу. Тот же
# приём уже несут subs-lib.sh::sub_fetch, web/cgi-bin/ping и status.sh.
# С 04.08.2026 лечение общее: сам цикл DoH вынесен в `doh_ips` (ниже), и через него ходят ВСЕ
# фолбэк-резолверы роутера — notify.sh (SMTP-хост), lists-lib.sh и iplist-update.sh (закачка
# списков по --resolve). Раньше bind получила только эта функция, а три копии остались с багом.

# dom_ok <строка> — ЕДИНСТВЕННЫЙ ответ «годится ли это как ДОМЕН в строке dnsmasq»
# (`ipset=/дом/сет`, `address=/дом/IP`). Код 0 = годится.
#
# ЗАЧЕМ ОБЩИМ И ПОЧЕМУ ИМЕННО 63. Строку в conf-dir пишут ПЯТЬ подсистем (domain.sh, groups.sh,
# geo.sh, пулы списков, dns-hosts.sh), и у каждой был свой регекс «на глаз» — чаще всего
# `^[A-Za-z0-9._-]+\.[A-Za-z]{2,}$`, то есть форма БЕЗ ЕДИНОГО ПОТОЛКА. ЗАМЕРЕНО (dnsmasq 2.80,
# AX3600, `--test` в песочнице /tmp, 15.08.2026): демон отвергает ВЕСЬ конфиг, если хоть одна
# МЕТКА длиннее 63 символов (63 — ещё ok, 64 — уже `error at line N`). Всё прочее он глотает
# молча: `.`, `..`, `-`, `a..b`, `.com`, домен без TLD, общая длина 300. То есть единственное,
# что реально роняет DNS ВСЕЙ сети, ровно никто и не проверял.
# ЦЕНА ПРОМАХА НЕСИММЕТРИЧНА, и это главное: строка ложится в ЖИВОЙ conf-dir и в персист, а
# стреляет ПОЗЖЕ — гард `dns-merge.sh` откажется перезапускать демона (значит человек увидит
# «правило сохранено»), но на ближайшем ребуте heal вернёт персист, и dnsmasq не поднимется
# ВООБЩЕ (воспроизведено на AX3600: `error at line 4 of /etc/dnsmasq.d/enodia-custom.conf`).
# Потолок ИМЕНИ 253 — из стандарта DNS, а не из замера (dnsmasq берёт и 300): длиннее имя не
# резолвится никогда, значит правило заведомо мёртвое, а поле панели без потолка пишет в конфиг
# строку любого размера.
# TLD здесь НЕ требуем: пачке доменов он нужен, группам нужен и голый хост — это ПОЛИТИКА
# вызывающего, а не синтаксис строки dnsmasq. Потребители дописывают свой `\.[A-Za-z]{2,}$` сами.
#
# БЕЗ ФОРКОВ — сознательно, и это ЗАМЕР, а не вкус (AX3600, 500 вызовов): вариант через
# `printf | grep -qE` стоил 7 с (14 мс на вызов — два форка и пайп), проход по меткам средствами
# самого шелла — 1 с. Нас зовут ПО ЧЛЕНУ на пачке: мастер импорта и `add-many` легко дают тысячу
# доменов за прогон, то есть 14 с ожидания против 2 на ровном месте. Вердикты обоих вариантов
# сверены на железе — совпали на всех 16 случаях, включая `com.`, `a..b`, `xn--p1ai` и `-x.com`.
# Поэтому же шимы у потребителей оставлены КОРОТКИМ grep-однострочником: это путь «либа не
# доехала» (редкий), там дороже лишние восемь строк в каждом файле, чем два форка на вызов.
dom_ok() {
    # Быстрый отсев одним `case`: пусто · ведущая/хвостовая точка · пустая метка · чужой знак.
    case "$1" in ''|.*|*.|*..*|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ "${#1}" -le 253 ] || return 1
    _do_rest="$1"
    while : ; do
        case "$_do_rest" in
            *.*) _do_lab=${_do_rest%%.*}; _do_rest=${_do_rest#*.} ;;
            *)   _do_lab=$_do_rest;       _do_rest='' ;;
        esac
        [ "${#_do_lab}" -le 63 ] || return 1     # длина ≥1 гарантирована отсевом пустых меток выше
        [ -n "$_do_rest" ] || return 0
    done
}

# resolve_ipv4 <host> — печатает IPv4, код 1 если не вышло.
#
# ПОРЯДОК (системный резолвер → DoH через WAN → DoH как есть) ВЫБРАН СОЗНАТЕЛЬНО, не по инерции:
# резолв стоит на ГОРЯЧЕМ пути подъёма несущей (watchdog/failover/boot), каждый мимо-проход стоит
# секунд, а вызывающий (seed_host_dns) ретраит ШЕСТЬ раз. Локальный dnsmasq отвечает мгновенно и
# в 99% случаев верно — он и первый. WAN-bound DoH идёт ВТОРЫМ, а не последним: если мы вообще
# дошли до DoH, значит upstream dnsmasq не ответил, а это почти всегда «несущая мертва / ещё не
# поднята» — тот самый случай, где путь через туннель заведомо пуст (ГРАБЛЯ №2 выше). Небайндовый
# проход остаётся ТРЕТЬИМ ради зеркального случая: dnsmasq лёг, а туннель жив (или провайдер
# режет прямой путь к 1.1.1.1 — тогда до резолвера дотянется как раз туннель).
# `--connect-timeout 3` держит цену промаха: на заблэкхоленном маршруте отказ приходит за 3 с, а
# не за --max-time 8 ⇒ худший реальный случай функции ~4×3 с против прежних 2×8 с — при вдвое
# большем числе путей общее время НЕ выросло.
# Риск «ISP подменил ответ на домен VPS» осознан и принят: подмена даёт ОТКАЗ, а не утечку —
# ключи/сертификаты не сойдутся (WG-пир аутентифицируется ключом, Reality/TLS — сертификатом),
# несущая честно не встанет и watchdog уйдёт на резерв. Провайдеры травят блок-домены, а не
# произвольные VPS. Если понадобится доверенный резолв — добавлять DoH-first ОТДЕЛЬНОЙ
# функцией для конкретного вызова, а не менять порядок здесь (сломает время failover).
# Whole-profile seeds share a monotonic deadline. Scalar callers keep their
# existing resolver timeouts when there is no deadline.
if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=$(awk '{print int($1)}' /proc/uptime 2>/dev/null); case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
_dns_time_left() {
    _dt_max=$1
    if [ -n "${DNS_SEED_DEADLINE:-}" ]; then
        _dt_now=$(uptime_s)
        [ "$_dt_now" -ne 999999999 ] || return 1
        _dt_left=$((DNS_SEED_DEADLINE - _dt_now))
        [ "$_dt_left" -gt 0 ] || return 1
        [ "$_dt_left" -ge "$_dt_max" ] || _dt_max=$_dt_left
    fi
    printf '%s\n' "$_dt_max"
}
_dns_seed_curl() {
    _dsc_max=$1; shift
    if [ -n "${DNS_SEED_DEADLINE:-}" ]; then
        _dsc_max=$(_dns_time_left "$_dsc_max") || return 28
        set -- "$@" --max-time "$_dsc_max"
    fi
    curl "$@"
}
resolve_ipv4() {
    _h="$1"
    # 1) системный резолвер (dnsmasq) — работает, когда его upstream жив.
    # ТАЙМАУТ ОБЯЗАТЕЛЕН (замерено на железе 14.08.2026): «локальный резолвер» отвечает мгновенно,
    # только пока жив его upstream. При «Шифрованном DNS» upstream РОВНО ОДИН — 127.0.0.1#5053, и
    # прокси ходит к резолверу :443 форс-маркой в table 1000, то есть в ту самую несущую, которую мы
    # и поднимаем. Тогда dnsmasq не отвечает НИКАК, а nslookup ждёт свой полный бюджет: замер на
    # мёртвом DNS дал 5 с на КАЖДЫЙ вызов (платит и обратный резолв самого 127.0.0.1). Нас зовут из
    # цикла seed_host_dns до шести раз ⇒ безграничное ожидание здесь и есть та самая «минута».
    # 2 с достаточно: живой dnsmasq отвечает за миллисекунды, а обрезанный промах доберёт DoH-проход
    # через WAN (0 с на замере) — тем же ответом, только быстрее.
    _rip_wait=$(_dns_time_left "${RESOLVE_NS_TIMEOUT:-2}") || return 1
    _ip=$(timeout -t "$_rip_wait" nslookup "$_h" 2>/dev/null | awk '/^Name:/{f=1;next} f&&/Address/{x=$NF; if(x ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/){print x; exit}}')
    [ -n "$_ip" ] && { echo "$_ip"; return 0; }
    # 2+3) DoH: сперва через WAN, потом как есть — порядок и обоснование внутри doh_ips.
    _ip=$(doh_ips "$_h" "" | head -1)
    [ -n "$_ip" ] && { echo "$_ip"; return 0; }
    return 1
}

# ns_ips <домен> [секунд] — ВСЕ A-записи имени ОТ НАШЕГО dnsmasq, по одной в строке (пусто = имя
# адресов не дало). Пара к doh_ips (те же A-записи, но через DoH) и ЕДИНСТВЕННЫЙ владелец РАЗБОРА
# вывода busybox nslookup: копий было две (domain.sh::dom_ips — прогрев правила, slots.sh::cmd_route —
# «едет ли домен через десинк»), и третья просилась в проверялку «что победит». Разбор нетривиален:
#   • секция ОТВЕТА начинается со строки `Name:` — всё, что выше, это адрес САМОГО СЕРВЕРА;
#   • busybox печатает и «Address 1: IP», и «Address: IP имя» ⇒ `$NF` в одном из форматов отдал бы
#     ИМЯ, поэтому IPv4-токен ищем перебором полей (в busybox-awk нет split()/index()).
# ВОПРОС ЗДЕСЬ ДРУГОЙ, ЧЕМ У resolve_ipv4 (тот добывает адрес сервера несущей ЛЮБЫМ путём и потому
# доберёт DoH): нам нужно ровно то, «что отвечает НАШ резолвер», — и именно этот вызов ЗАОДНО
# наполняет наборы по `ipset=/дом/сет` (`nslookup HOST SERVER` аргумент SERVER игнорирует, см. шапку
# файла, так что ходим всегда в свой dnsmasq). У прогрева это цель, а не побочка; DoH-фолбэк сюда
# добавлять НЕЛЬЗЯ — он вернёт адреса, которых в наборах нет, и мёртвое правило считалось бы живым.
# Второй аргумент — потолок ожидания: пусто = ждём столько, сколько ждёт nslookup (прогреву обрыв
# вреден — оборванный резолв оставляет мёртвое правило), число = `timeout -t` для тех, кто отвечает
# человеку в панели и не может висеть на запертом резолвере.
ns_ips() {
    if [ -n "${2:-}" ]; then timeout -t "$2" nslookup "$1" 2>/dev/null
    else nslookup "$1" 2>/dev/null; fi | awk '/^Name:/{f=1}
        f{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i}'
}

# doh_ips <host> [доп-аргументы curl] — ВСЕ A-записи хоста через DoH, по одной в строке; код 1 =
# ни один резолвер не ответил. ПУБЛИЧНЫЙ примитив: кроме resolve_ipv4 (ему нужен один адрес) им
# ходят потребители, которым нужны ВСЕ адреса для `curl --resolve` — lists-lib.sh::_fetch_try и
# iplist-update.sh::fetch_url.
#
# ЗАЧЕМ ОБЩИМ: ГРАБЛЯ №2 (шапка файла) — про ЛЮБОЙ DoH-фолбэк на этом роутере, а не только про
# резолв endpoint'а. Копий цикла было ЧЕТЫРЕ (здесь, notify.sh, lists-lib.sh, iplist-update.sh);
# bind к WAN 01.08.2026 получила ровно одна, а остальные три остались заперты в мёртвую несущую —
# то есть «фолбэк, который не выполняется» размножился ровно так, как и предсказывал разбор.
# Порядок «WAN → как есть» тот же, что у resolve_ipv4: bind нужен, когда несущая мертва (обычный
# случай для фолбэка), небайндовый проход остаётся ради зеркального (dnsmasq лёг, туннель жив, или
# провайдер режет прямой путь к 1.1.1.1).
# $2 НАМЕРЕННО без кавычек — это набор слов («-k», «--max-time 15») либо пустота.
#
# ВТОРОЙ ПРОХОД — ТОЛЬКО КОГДА ПЕРВЫЙ МОЛЧАЛ (замерено на BE7000 14.08.2026). Проход «как есть»
# ходит к тем же 1.1.1.1/8.8.8.8, которые роутер сам заворачивает в туннель (оба лежат в
# iplist_set — проверено `ipset test`), поэтому при мёртвой несущей он не добывает НИЧЕГО, зато
# стоит 3–5 с на каждом промахе: разложение по ступеням дало nslookup 0 с · DoH через WAN 0 с ·
# DoH «как есть» 5 с. Шесть попыток seed_host_dns превращали это в 32 с при ЗДОРОВОМ WAN. Если
# WAN-проход ОТВЕТИЛ (код 2 = «нет такого имени»), ответ уже получен — идти в блэкхол незачем.
# Код 1 (никто не ответил) оставляет прежний путь байт-в-байт: зеркальный случай «dnsmasq лёг,
# туннель жив / провайдер режет прямой путь к 1.1.1.1» по-прежнему лечится вторым проходом.
doh_ips() {
    # A caller retrying a failed path needs DNS on its chosen carrier too.
    if [ "${3:-}" = bound ]; then _dnslib_doh_all "$1" "$2" bound; return $?; fi
    _dq_h="$1"; _dq_a="$2"
    _dq_w=$(_dnslib_wan)
    if [ -n "$_dq_w" ]; then
        _dq_r=$(_dnslib_doh_all "$_dq_h" "$_dq_a --interface $_dq_w"); _dq_c=$?
        if [ -n "$_dq_r" ]; then echo "$_dq_r"; return 0; fi
        if [ "$_dq_c" = 2 ]; then return 1; fi
    fi
    _dq_r=$(_dnslib_doh_all "$_dq_h" "$_dq_a")
    if [ -n "$_dq_r" ]; then echo "$_dq_r"; return 0; fi
    return 1
}

# WAN-интерфейс = dev дефолта MAIN-таблицы (туннельный дефолт живёт в table 1000 → сюда не
# попадёт). Именно `ip route show default`, а НЕ `ip route get 8.8.8.8`: ответ последнего сам
# искажён тем, что мы чиним (awg-режим ставит `ip route <dns>/32 dev awg0`, 8.8.8.8 ∈ iplist_set).
# Пусто (или дефолт вдруг смотрит в туннель) → вызывающий идёт без bind, как раньше.
# Владелец ответа с 05.09.2026 — ip-lib.sh::wan_iface (тот же дефолт main + тот же гард на свои
# несущие); эта библиотека ip-lib не сорсит, потому шим той же строки — на случай, если у
# вызывающего владельца нет (сорсит ли он ip-lib ПОСЛЕ нас — не важно: его определение победит).
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
_dnslib_wan() { wan_iface; }

# --- ЧЕМ ЭТОМУ curl ДОВЕРЯТЬ — ЕДИНСТВЕННЫЙ ответ на роутер --------------------------------
# ЗАМЕРЕНО на AX3600 15.08.2026: ЛЮБОЙ `curl https://` даёт rc=60 «unable to get local issuer
# certificate», хотя нужный корень (ISRG Root X1 — им подписан и raw.githubusercontent) лежит в
# `/etc/ssl/certs/ca-certificates.crt`, и с `--cacert` на ЭТОТ ЖЕ файл всё проходит. Значит дело
# НЕ в протухшем бандле, а в ПУТИ: curl собран с CApath `/etc/ssl/certs`, а хешированных симлинков
# (`c_rehash`) там нет вовсе — в каталоге ровно один файл-бандл, издателя не найти НИКОГДА.
# Отдаём опцию, которой это лечится БЕЗ отключения проверки. Пусто = системного доверия хватает:
# обычный роутер сюда не заходит и ни одного лишнего запроса не делает.
# Ответ КЭШИРУЕМ на бут — он про РОУТЕР, а не про хост, и меняется только с прошивкой.
# НО КЭШИРУЕМ ТОЛЬКО ОТВЕТ, А НЕ МОЛЧАНИЕ: «ни один бандл не помог» и «никуда не дозвонились» —
# РАЗНЫЕ вещи, а по http_code они одинаковы (000). Зовут нас как раз тогда, когда сеть плохая
# (мёртвый DNS, подъём несущей, бут), и запиши мы «не помогло» после обычной недоступности —
# на роутере, которому фолбэк НУЖЕН, он до самого ребута больше не включится: gh-update снова
# «GitHub недоступен», а DoH-цикл ниже молча проваливается со ступени 2 (проверка сохранена) на
# ступень 3 (`-k`), то есть резолвер перестаёт проверять сертификат — ровно то, от чего лечили.
# Признак НАСТОЯЩЕГО «не помогло» — curl rc=60: до TLS дошли, издателя не нашли. Прочие коды
# (6/7/28 — не резолвится/не коннектится/таймаут) = мы ничего не узнали ⇒ не пишем ничего и
# спросим в следующий раз. Потребители — DoH-цикл ниже и `gh-update.sh`; ВТОРОЙ КОПИИ НЕ
# ЗАВОДИТЬ (следит C26).
CURL_CA_CAP_DEFAULT="/tmp/.enodia-ca/cafile"
CURL_CA_CAP="${CURL_CA_CAP:-$CURL_CA_CAP_DEFAULT}"
CURL_CA_CANDIDATES="${CURL_CA_CANDIDATES:-/etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem /usr/share/ca-certificates/ca-certificates.crt}"
curl_ca_is_candidate() {   # exact member of CURL_CA_CANDIDATES that exists and is non-empty
    local _cci
    [ -n "${1:-}" ] && [ -s "$1" ] || return 1
    for _cci in $CURL_CA_CANDIDATES; do
        [ "$_cci" = "$1" ] && return 0
    done
    return 1
}
curl_ca_candidates() {   # existing readable system CA candidates, one per line
    local _cci
    for _cci in $CURL_CA_CANDIDATES; do
        [ -s "$_cci" ] && printf '%s\n' "$_cci"
    done
}
_dns_ca_cap_dir_ok() {   # verify cache parent directory is a non-symlink directory owned by current uid and not group/world-writable
    local _ccd _ccst _ccu
    [ -n "$CURL_CA_CAP" ] && [ "$CURL_CA_CAP" != /dev/null ] || return 1
    _ccd=$(dirname "$CURL_CA_CAP")
    if [ "$CURL_CA_CAP" = "$CURL_CA_CAP_DEFAULT" ]; then
        [ -e "$_ccd" ] || [ -L "$_ccd" ] || ( umask 077; mkdir "$_ccd" 2>/dev/null || : )
        [ ! -L "$_ccd" ] && [ -d "$_ccd" ] && [ "$(stat -c '%u:%a' "$_ccd" 2>/dev/null)" = "$(id -u):700" ]
        return $?
    fi
    [ ! -L "$_ccd" ] && [ -d "$_ccd" ] || return 1
    _ccu=$(id -u 2>/dev/null)
    _ccst=$(stat -c '%u:%a' "$_ccd" 2>/dev/null)
    case "$_ccst" in "$_ccu:700"|"$_ccu:750"|"$_ccu:755") return 0 ;; esac
    return 1
}
_dns_ca_cap_put() {   # exclusive temp + atomic rename without following symlinks or touching char/dir/special paths
    local _ccd _cct
    [ -n "$CURL_CA_CAP" ] && [ "$CURL_CA_CAP" != /dev/null ] || return 0
    _dns_ca_cap_dir_ok || return 0
    if [ -e "$CURL_CA_CAP" ] || [ -L "$CURL_CA_CAP" ]; then
        [ -f "$CURL_CA_CAP" ] && [ ! -L "$CURL_CA_CAP" ] || return 0
    fi
    _ccd=$(dirname "$CURL_CA_CAP")
    _cct=$(umask 077; mktemp "$_ccd/.enodia-ca.XXXXXX" 2>/dev/null) || return 0
    if printf '%s' "$1" > "$_cct" 2>/dev/null && [ ! -d "$CURL_CA_CAP" ] && [ ! -L "$CURL_CA_CAP" ] && mv -f "$_cct" "$CURL_CA_CAP" 2>/dev/null; then
        :
    else
        rm -f "$_cct" 2>/dev/null
    fi
}
_dns_ca_curl() {   # max time, URL, curl arguments
    local limit=$1 url=$2
    shift 2
    _dns_seed_curl "$limit" --max-time "$limit" "$@" "$url"
}
curl_ca_opt() { curl_ca_opt_via _dns_ca_curl "$@"; }   # URL, curl arguments; no URL = cached answer only
curl_ca_opt_via() {   # same selection and cache with a caller-supplied curl runner
    local _cc_curl=$1 _ccp
    shift
    if _dns_ca_cap_dir_ok && [ -f "$CURL_CA_CAP" ] && [ ! -L "$CURL_CA_CAP" ]; then
        if [ ! -s "$CURL_CA_CAP" ]; then return 0; fi
        _ccp=$(head -c 512 "$CURL_CA_CAP" 2>/dev/null)
        if curl_ca_is_candidate "$_ccp"; then
            printf -- '--cacert %s' "$_ccp"
            return 0
        fi
    fi
    [ -n "$1" ] || return 0
    _ccu="$1"; shift
    _cc60=0
    # БЮДЖЕТ ЗАМЕРЕН, А НЕ НАЗНАЧЕН (15.08.2026, оба роутера): коннект везде ~0.06 с, а вот ОТВЕТ
    # 1.1.1.1 на AX3600 приходит за 4.5–4.7 с стабильно (известный сталл TLS к части узлов
    # Cloudflare через VPS), 8.8.8.8 и raw.github — за 0.2–0.35 с. С прежними 2/4 проба падала по
    # таймауту (rc=28) ровно на первом резолвере — то есть фолбэк включался ЛОТЕРЕЕЙ, смотря чей
    # URL попался вызывающему. Отсюда 5/10: вдвое выше замеренного худшего.
    # Судим по ЛЮБОМУ валидному HTTP-коду: 400/404 значит, что TLS уже прошёл.
    for _cca in $CURL_CA_CANDIDATES; do
        [ -s "$_cca" ] || continue
        _ccc=$("$_cc_curl" 10 "$_ccu" -s -o /dev/null -w '%{http_code}' --cacert "$_cca" --connect-timeout 5 "$@" 2>/dev/null)
        _ccr=$?
        case "$_ccc" in
            # rc=60 = «этот бандл не подошёл» ⇒ есть смысл в следующем. ЛЮБАЯ ДРУГАЯ осечка
            # (6/7/28 — не резолвится/не коннектится/таймаут) — про ПУТЬ, а не про бандл: другой
            # файл её не вылечит, а платить за него ещё одним таймаутом на горячем пути незачем.
            ''|000) case "$_ccr" in 60|77) _cc60=1 ;; *) return 0 ;; esac ;;
            *) _dns_ca_cap_put "$_cca"
               printf -- '--cacert %s' "$_cca"; return 0 ;;
        esac
    done
    [ "$_cc60" = 1 ] && _dns_ca_cap_put ""   # это ОТВЕТ «бандлы не помогают» — помним до ребута
    return 0
}

# _dnslib_doh_all <host> <аргументы curl> — A-записи из DoH-json (по одной в строке), код 1 если
# не вышло. Аргументы вызывающего идут ПОСЛЕ наших таймаутов, чтобы их можно было перебить
# (`--max-time` у закачки списков честно длиннее, чем на горячем пути подъёма несущей).
# JSON DoH (application/dns-json): Answer[].data = адрес для type=A; шаблон `"data":"[0-9.]*"`
# отсекает CNAME и AAAA сам (в них data не числовой). Пайплайн ОБЯЗАН кончаться командой,
# возвращающей 0 (`cut`): под `set -e` присваивание из $() с ненулевым кодом убило бы вызывающего.
# КОД 2 = «резолвер ОТВЕТИЛ, но A-записи нет» — отдельно от кода 1 «никто не ответил». Разница не
# теоретическая: doh_ips на коде 1 обязан пробовать второй проход (без bind'а), а на коде 2 — НЕТ,
# и это ровно та секунда, которую платил каждый промах. Признак ответа — ключ "Status" в теле
# (NOERROR/NXDOMAIN — оба ответы), тело поэтому кладём в переменную, а не гоним сразу в grep.
_dnslib_doh_all() {
    _dda_ans=0
    _dda_urls=${DNS_DOH_URLS:-https://1.1.1.1/dns-query https://8.8.8.8/resolve}
    for _dq in $_dda_urls; do
        # `|| _dda_rc=$?` — не украшение: curl тут ШТАТНО возвращает ненулевой код (28 таймаут, 7 отказ в
        # соединении), а это присваивание из $() и есть та самая последняя команда, о которой речь
        # выше. Без него под `set -e` подоболочка умирала бы на ПЕРВОМ промахе: второй резолвер
        # (8.8.8.8) не пробовался бы вовсе, а наружу уходил бы код curl вместо наших 1/2.
        _dda_rc=0
        _dda_b=$(_dns_seed_curl 8 -s --connect-timeout 3 --max-time 8 $2 "$_dq?name=$1&type=A" -H 'accept: application/dns-json' 2>/dev/null) || _dda_rc=$?
        # СТРОГИЙ ПРОХОД НЕ ОТВЕТИЛ — идём ступенями, теряя проверку КАК МОЖНО ПОЗЖЕ.
        # Замерено на AX3600 (ядро 4.4): оба резолвера дают rc=60 «unable to get local issuer
        # certificate», `doh_ips ya.ru` возвращает ПУСТО. Отказывал резолвер ровно там, ради чего
        # заведён (системный DNS мёртв: бут, подъём несущей по имени, закачка списков, notify), и
        # молча — вызывающий видел «имя не резолвится».
        # СТУПЕНЬ 2 — системный бандл явно (`curl_ca_opt`): на таких сборках это чинит ВСЁ, а
        # проверка сертификата СОХРАНЯЕТСЯ. Для резолвера это не косметика: его ответами сидится
        # адрес сервера несущей, и заверять их некому, кроме TLS.
        # СТУПЕНЬ 3 — `-k`, последняя надежда: бывает и по-настоящему негодный бандл, а мёртвый
        # DNS хуже незаверенного (то же fail-open, что и везде в проекте). Раньше эта ступень
        # была ВТОРОЙ, то есть платили проверкой там, где платить не требовалось.
        # On a dead/stalled path (rc 6/7/28), --cacert and -k cannot help — move on to the next resolver
        # instead of burning two more timeouts on the same dead IP.
        case "$_dda_b" in
            *'"Status"'*) ;;
            *) case "$_dda_rc" in
                   6|7|28) ;;
                   *) _dda_args=''; [ "${3:-}" != bound ] || _dda_args=$2
                      _dda_ca=$(curl_ca_opt "$_dq?name=$1&type=A" $_dda_args)
                      if [ -n "$_dda_ca" ]; then
                          _dda_b=$(_dns_seed_curl 8 -s $_dda_ca --connect-timeout 3 --max-time 8 $2 "$_dq?name=$1&type=A" -H 'accept: application/dns-json' 2>/dev/null || true)
                      fi
                      case "$_dda_b" in
                          *'"Status"'*) ;;
                          *) _dda_b=$(_dns_seed_curl 8 -sk --connect-timeout 3 --max-time 8 $2 "$_dq?name=$1&type=A" -H 'accept: application/dns-json' 2>/dev/null || true) ;;
                      esac ;;
               esac ;;
        esac
        case "$_dda_b" in *'"Status"'*) _dda_ans=1 ;; esac
        _di=$(printf '%s' "$_dda_b" | grep -o '"data":"[0-9.]*"' | cut -d'"' -f4)
        case "$_di" in *.*.*.*) echo "$_di"; return 0 ;; esac
    done
    if [ "$_dda_ans" = 1 ]; then return 2; fi
    return 1
}

# is_ipv4 <строка> — «это уже голый IPv4?» (тогда резолвить нечего).
is_ipv4() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }

# Read only IPv4 rows published for the daemon's actual server host.
seed_pin_names() {   # own legacy seed and the current IPv4 rows of its publication
    _spn_ips=" $(printf '%s' "$2" | tr '\n' ' ') "
    awk -F/ -v ips="$_spn_ips" '$1=="address=" && index(ips," " $3 " ") {print $2}' "$1" 2>/dev/null
    awk -v ips="$_spn_ips" -v tag="${1##*/}" '$3=="#" && $4=="awg-seed" && $5==tag && index(ips," " $1 " ") {print $2}' "$SEED_HOSTS" 2>/dev/null
}
seed_ipv4_rows() {   # host [seed file] [shared]
    if is_ipv4 "$1"; then [ "${3:-}" = pins ] || printf '%s\n' "$1"; return 0; fi
    if [ -n "${2:-}" ]; then
        awk -F/ -v h="$1" '$1=="address=" && ($2 "")==(h "") && $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $3}' "$2" 2>/dev/null
    fi
    # Alternate carriers publish to a common hosts file. A peer's pin for the
    # same name is also a possible dial target, even after our own reseed.
    if [ -n "${3:-}" ]; then
        awk -v h="$1" '
            BEGIN { h=tolower(h); sub(/\.$/, "", h) }
            $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3=="#" && $4=="awg-seed" &&
            $5 ~ /^02-altserver(-s[2-7])?\.conf$/ {
                name=tolower($2); sub(/\.$/, "", name); if (name==h) print $1
            }' "$SEED_HOSTS" 2>/dev/null
    fi
}

hy2_conf_host() {
    _hch=$(grep -E '^[[:space:]]*server:' "$1" 2>/dev/null | head -1 | sed 's/^[[:space:]]*server:[[:space:]]*//; s/[[:space:]]*$//; s/^["'\'']//; s/["'\'']$//')
    printf '%s\n' "${_hch%:*}"
}

# conf_dns <WireGuard/AmneziaWG config> — THE RESOLVER THE CONFIG NAMES: the first value of its `DNS =` line that is an IPv4
# address; nothing — the line is absent or names no address. THE ONLY READER of that line (the carrier, the switch; awg_setup.sh
# reads it no more since s.152): it used to be «the first comma part» copied into six places, and wg-quick takes SEARCH DOMAINS in the same line
# (`DNS = corp.local, 1.1.1.1`) — such a word went to dnsmasq as `server=corp.local`, dnsmasq refuses the line, and the house
# has no DNS at all (the tunnel resolver is the single upstream). One reader also keeps the route honest: whoever adds
# `<resolver>/32 dev awg0` and whoever removes it must name the same address, else the route of a public resolver stays behind
# in direct mode. IPv6 values are skipped — the consumers route the resolver as an IPv4 host.
# «AN ADDRESS» IS FOUR OCTETS OF 0..255, not four groups of digits: `999.1.1.1` passed for one, went to dnsmasq as `server=`
# and was refused there — the very outcome this reader exists to prevent (review s.133). EVERY `DNS` line is read, in any letter
# case (wg-quick takes several lines and does not look at the case): a config whose first line held only a search domain, or
# spelled the key `dns`, named a resolver and was told it names none.
conf_dns() {
    grep -iE '^[[:space:]]*DNS[[:space:]]*=' "$1" 2>/dev/null | sed 's/^[^=]*=//' | tr -d ' \t\r' | tr ',' '\n' \
        | grep -E '^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$' | head -n 1
}

# ============================================================
# КЭШ «ПОСЛЕДНИЙ РАБОЧИЙ АДРЕС server-host» ------------------------------------------------
# ЗАЧЕМ (жалоба тестера 13.08.2026 «минуту подключается к vless по имени», разобрана на железе
# 14.08). Подъём несущей по ИМЕНИ упирался в сеть: нет резолва — шесть ожиданий подряд и честный
# отказ. При этом прошлый УСПЕШНЫЙ адрес лежал рядом — строкой `address=/host/IP` в seed-файле, —
# но взять его было неоткуда: seed живёт в /etc/dnsmasq.d (ramfs) и в /tmp, ОБЕ копии гибнут на
# ребуте, а на /data персиста не было ни одного файла. То есть в самом горячем сценарии (бут,
# failover) фолбэк отсутствовал именно тогда, когда он и нужен.
#
# ПОЧЕМУ «СТАРЫЙ АДРЕС» ЛУЧШЕ «НИКАКОГО». Худший случай кэша — сервер сменил IP (DDNS/переезд):
# несущая встанет на мёртвый адрес, health не пройдёт, и сторож уведёт на резерв — ровно то же,
# что происходит при отказе подъёма, только на два тика позже. Лучший случай — DNS лёг, а сервер
# на месте: несущая поднимается СРАЗУ вместо «минуты» и работает. Кэш — производное, не настройка:
# в бэкап не входит (см. `# EXCLUDE:` в web/cgi-bin/backup), первый же удачный резолв его чинит.
#
# Пишем ТОЛЬКО когда адрес РЕАЛЬНО сменился: /data — UBIFS на 20 МБ, а зовут нас на каждый подъём.
# Отметка времени в третьей колонке — для человека с дампом; ВОЗРАСТ по ней НЕ считаем (файл
# переживает ребут ⇒ age_since тут неприменим, см. границу в clock-lib.sh).
# СОСТОЯНИЕ — в $ENODIA_STATE, не в каталоге кода: тот заменяется обновлением ЦЕЛИКОМ (C46). Вложенная
# форма `${ENODIA_DIR:-…}/файл` при переезде 30.08.2026 ускользнула от проверки — файл жил в коде до
# 05.09.2026; старую копию подбираем один раз (кэш последнего рабочего адреса дорог ровно на буте).
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
SEED_CACHE="${SEED_CACHE:-$ENODIA_STATE/.dns-seed-cache}"
if [ ! -f "$SEED_CACHE" ] && [ -f "${ENODIA_DIR:-/data/usr/app/enodia}/.dns-seed-cache" ] && [ -d "$ENODIA_STATE" ]; then   # migrate: см. mv ниже
    mv "${ENODIA_DIR:-/data/usr/app/enodia}/.dns-seed-cache" "$SEED_CACHE" 2>/dev/null || true   # migrate: код → состояние, один раз
fi
SEED_TRIES=${SEED_TRIES:-6}                  # ожиданий сети, когда прошлого адреса НЕТ (прежнее поведение)
SEED_TRIES_CACHED=${SEED_TRIES_CACHED:-2}    # ...и когда ЕСТЬ: дальше поднимаемся на нём

# seed_cache_get <host> — прошлый рабочий IPv4 или пусто. Поле ищем по ПЕРВОЙ колонке (busybox awk
# без index()/split(), но сравнение полей есть).
seed_cache_get() {
    [ -f "$SEED_CACHE" ] || return 1
    awk -v h="$1" '$1==h{print $2; exit}' "$SEED_CACHE" 2>/dev/null
}

# seed_cache_put <host> <ip> — переписать строку хоста (целиком либо никак — label-lib.sh::lbl_commit_out).
_seed_cache_text() {   # the cache's new text: the other hosts' lines, then this host's
    if [ -f "$SEED_CACHE" ]; then awk -v h="$1" '$1!=h' "$SEED_CACHE" || return 1; fi
    printf '%s\t%s\t%s\n' "$1" "$2" "$(date +%s)"   # clock-raw: отметка для дампа, возраст по ней не считаем
}
seed_cache_put() {
    _scp_h="$1"; _scp_i="$2"
    [ -n "$_scp_h" ] && [ -n "$_scp_i" ] || return 0
    lbl_commit_out "$SEED_CACHE" _seed_cache_text "$_scp_h" "$_scp_i" 2>/dev/null
    return 0
}

# seed_host_dns <host> <seed-файл> — «посеять» ответ для server-host в ЛОКАЛЬНЫЙ dnsmasq
# (address=/host/IP), чтобы демон несущей (xray/hysteria) резолвил имя САМ, мгновенно и
# локально, НЕ уходя в ещё-не-поднятый туннель. Конфиг пользователя НЕ трогаем: имя в нём
# остаётся источником истины (из него же демон берёт SNI). Резолвим на КАЖДЫЙ старт → смена
# IP сервера подхватывается. Seed-файл ИЗОЛИРОВАННЫЙ (создаём/удаляем только его; директива
# address= с валидным IP не способна уронить dnsmasq) ⇒ положить интернет вызов не может.
# Возврат 1 = host не зарезолвлен: вызывающий ЧЕСТНО не поднимает несущую (демон по имени
# упал бы FATAL, а панель/установщик рапортовали бы «всё ок» при мёртвом туннеле).
#
# ЗАЧЕМ В ЭТОМ ФАЙЛЕ: сев нужен ОБОИМ socks-транспортам (xray, hy2) и каждому их ДОП-ВЫХОДУ
# (Ф3: свой сервер → свой seed-файл 02-altserver-s<id>.conf). Копия на плагин = гарантированное
# расхождение (ровно поэтому сюда переехал resolve_ipv4). Файл сева задаёт ВЫЗЫВАЮЩИЙ.
#
# ДВЕ КОПИИ ФАЙЛА (грабля adblock/zapret, поймана на железе 2026-07-25). Стоковый init.d dnsmasq
# на КАЖДОМ рестарте копирует /etc/dnsmasq.d → /tmp/dnsmasq.d АДДИТИВНО, без чистки, а читает
# dnsmasq ОБА каталога. Значит запись в /etc доезжает, а УДАЛЕНИЕ из /etc — НЕТ: копия в /tmp
# переживает снятие несущей, и `address=/host/IP` продолжает жить до ребута. Для сида это хуже,
# чем для доменных списков: при смене IP сервера (DDNS, другой VPS с тем же именем) в dnsmasq
# оказываются ДВА address= для одного имени, он отдаёт ОБА адреса — и демон несущей может уйти
# дозваниваться на мёртвый. Поэтому пишем и сносим ОБЕ копии (снятие — seed_host_clear ниже).
_seed_live() { case "$1" in /etc/dnsmasq.d/*) echo "/tmp/dnsmasq.d/${1##*/}" ;; esac; }

# ---- ТРЕТЬЯ КОПИЯ ОТВЕТА: /etc/hosts ------------------------------------------------------
# ЗАЧЕМ (разобрано и ЗАМЕРЕНО на живом отказе BE7000 14.08.2026 — жалоба тестера «влесски по имени
# подключаются минуту, а xhttp+udp сразу»). Сида в dnsmasq НЕДОСТАТОЧНО, и вот почему:
#   - `address=/host/IP` авторитетен только для запроса A и только для тех, кто спрашивает dnsmasq;
#   - демоны несущих — Go (xray, hysteria), а Go спрашивает A и AAAA, и AAAA для того же имени
#     dnsmasq ФОРВАРДИТ upstream (проверено: `ping6 <host>` = 5 с при живом сиде);
#   - при «Шифрованном DNS» upstream ровно один — локальный прокси, а его :443 форс-маркой уходит
#     в table 1000, то есть в ЕЩЁ НЕ ПОДНЯТУЮ несущую. Круг замкнулся: чтобы поднять несущую, нужен
#     DNS, а DNS заперт в этой несущей. Голый IP-литерал круг не замыкает — потому и «сразу».
# ЗАМЕР НА ОТКАЗЕ: DNS мёртв → reality/trojan-grpc/xhttp НЕ встают вовсе; с одной строкой здесь и
# тем же мёртвым DNS — 295/412/347 мс. Работает потому, что Go читает hosts ДО резолвера
# (files→dns) ⇒ в сеть не уходит НИ ОДНОГО запроса, ни A, ни AAAA.
# Владелец строки — seed-файл (у каждого доп-выхода свой) ⇒ метка несёт его имя: снятие одного
# сида не трогает чужие. /etc — ramfs, строка гибнет на ребуте и переигрывается heal'ом, как сид.
SEED_HOSTS="${SEED_HOSTS:-/etc/hosts}"
_seed_tag() { echo "# awg-seed ${1##*/}"; }

# seed_hosts_put <host> <ip…> <seed-файл> — поставить/обновить наши строки (идемпотентно). Адресов бывает
# НЕСКОЛЬКО (через пробел) — строка на адрес: закреплению имени DoH-резолвера (doh-lib.sh::doh_pin_hosts) нужны
# оба якоря, иначе прокси потерял бы запасной адрес. Сид несущей даёт один — прежняя одна строка байт-в-байт.
seed_hosts_put() {
    _shp_h="$1"; _shp_i="$2"
    { [ -n "$_shp_h" ] && [ -n "$(printf '%s' "$_shp_i" | tr -d ' ')" ]; } || return 0
    _shp_t=$(_seed_tag "$3")
    _shp_w=$(for _shp_a in $_shp_i; do printf '%s\t%s\t%s\n' "$_shp_a" "$_shp_h" "$_shp_t"; done)
    [ -f "$SEED_HOSTS" ] || : > "$SEED_HOSTS" 2>/dev/null
    # Уже стоят РОВНО эти строки (и ничего сверх) — файл не трогаем: на AX3600 /etc — флеш, а зовут нас на каждый подъём.
    [ "$(grep -F "$_shp_t" "$SEED_HOSTS" 2>/dev/null)" = "$_shp_w" ] && return 0
    # Целиком либо никак (lbl_commit_out_as: имя времянки в /etc — с нашим словом, по нему её узнают снятие и чистка).
    lbl_commit_out_as "$SEED_HOSTS.enodiatmp" "$SEED_HOSTS" _seed_hosts_text "$_shp_t" "$_shp_w" 2>/dev/null
    return 0
}
_seed_hosts_text() {   # /etc/hosts без строк с меткой $1, затем свои строки $2 (lbl_grep: «ничего не осталось» — не отказ)
    lbl_grep -vF "$1" "$SEED_HOSTS" || return 1
    printf '%s\n' "$2"
}

# seed_hosts_clear <seed-файл> — снять свою строку. Код 0 = что-то удалили.
seed_hosts_clear() {
    _shc_t=$(_seed_tag "$1")
    grep -qF "$_shc_t" "$SEED_HOSTS" 2>/dev/null || return 1
    # Гарда «остаток не пуст» тут быть НЕ ДОЛЖНО (в отличие от seed_hosts_put, где своя строка в остатке всегда
    # есть): пустой остаток — законный случай «наша строка была в файле единственной», и гард
    # оставил бы файл С НЕЙ, вернув при этом «удалили» — вызывающий зря рестартнул бы dnsmasq, а
    # имя осталось прибитым к старому адресу. Читаемость исходника уже доказана grep -qF выше.
    lbl_commit_out_as "$SEED_HOSTS.enodiatmp" "$SEED_HOSTS" lbl_grep -vF "$_shc_t" "$SEED_HOSTS" 2>/dev/null
    return 0
}

# seed_host_clear <seed-файл> — снять сид ЦЕЛИКОМ (обе копии). Код 0 = что-то реально удалили
# ⇒ вызывающему нужен рестарт dnsmasq (SIGHUP конфиг не перечитывает); 1 = сида не было.
# Снятое ОТМЕЧАЕМ (DNS_RELOAD_MARK) — для тех, кто рестарт доверяет DNS-сеттеру следом (снятие несущей xray/hy2, сервер
# IP-литералом ниже): сеттер теперь идёт через doh-lib.sh::dns_upstream_put, а тот при том же upstream лишь шлёт HUP — и снятый
# `address=` жил бы в памяти демона до чужого рестарта, иногда сутками (ревью с.95). Отметка велит ему перезапустить.
DNS_RELOAD_MARK=${DNS_RELOAD_MARK:-/tmp/enodia-dns-reload}
seed_host_clear() {
    _sc_f="$1"; [ -n "$_sc_f" ] || return 1
    _sc_l=$(_seed_live "$_sc_f"); _sc_hit=1
    [ -f "$_sc_f" ] && _sc_hit=0
    [ -n "$_sc_l" ] && [ -f "$_sc_l" ] && _sc_hit=0
    rm -f "$_sc_f" 2>/dev/null
    [ -n "$_sc_l" ] && rm -f "$_sc_l" 2>/dev/null
    if seed_hosts_clear "$_sc_f"; then _sc_hit=0; fi    # третья копия (форма `if` — она безразлична к позиции под set -e)
    if [ "$_sc_hit" = 0 ]; then : > "$DNS_RELOAD_MARK" 2>/dev/null; fi
    return $_sc_hit
}

# The init script can return before procd has restarted dnsmasq. Require a new
# process that answers locally, independent of the availability of its upstream.
dns_effective_config() (
    for _dec_pid in $(pidof dnsmasq 2>/dev/null); do
        [ -r "/proc/$_dec_pid/cmdline" ] || continue
        _dec_cfg=$(tr '\0' '\n' < "/proc/$_dec_pid/cmdline" | awk '$0=="-C"{f=1;next} f{print;exit}')
        [ ! -f "$_dec_cfg" ] || { printf '%s\n' "$_dec_cfg"; return 0; }
    done
    printf '/etc/dnsmasq.conf\n'
)
dns_config_ok() (
    [ -x /usr/sbin/dnsmasq ] || return 0
    _dco=$(/usr/sbin/dnsmasq --test -C "$(dns_effective_config)" 2>&1) || return 1
    case "$_dco" in
        *"syntax check OK"*|"") return 0 ;;
    esac
    printf '%s\n' "$_dco" >&2
    return 1
)
dns_local_ok() {
    timeout -t 1 nslookup localhost 127.0.0.1 2>/dev/null | grep -q '^Name:[[:space:]]*localhost'
}
# Both resolver paths must be marked before publishing either resolver.
dns_marked_upstream() (
    if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
    if [ -z "${PBR_MASK:-}" ] && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
    _dmu_mark=$1; shift
    _dmu_added=; _dmu_ok=1
    for _dmu_ip in "$@"; do
        if [ -n "$PBR_SUFFIX" ] && command -v ipt_delete_all >/dev/null 2>&1; then
            ipt_delete_all mangle OUTPUT -d "$_dmu_ip" -j MARK --set-mark "$_dmu_mark" || { _dmu_ok=0; break; }
        fi
        if iptables -t mangle -C OUTPUT -d "$_dmu_ip" -j MARK --set-mark "$_dmu_mark$PBR_SUFFIX" 2>/dev/null; then
            continue
        else
            [ "$?" = 1 ] || { _dmu_ok=0; break; }
        fi
        iptables -t mangle -A OUTPUT -d "$_dmu_ip" -j MARK --set-mark "$_dmu_mark$PBR_SUFFIX" || { _dmu_ok=0; break; }
        _dmu_added="$_dmu_added $_dmu_ip"
    done
    # doh-skip: the transport chooses encrypted or plain DNS before calling the marked publisher.
    if [ "$_dmu_ok" = 1 ] && dns_upstream_put "$@"; then return 0; fi
    for _dmu_ip in $_dmu_added; do
        iptables -t mangle -D OUTPUT -d "$_dmu_ip" -j MARK --set-mark "$_dmu_mark$PBR_SUFFIX"
    done
    return 1
)
dns_restart_checked() (
    dns_config_ok || return 1
    _drc_before=$(pidof dnsmasq 2>/dev/null)
    "$@" >/dev/null 2>&1 || return 1
    for _drc_attempt in 1 2 3 4 5 6; do
        _drc_after=$(pidof dnsmasq 2>/dev/null)
        if [ -n "$_drc_after" ] && [ "$_drc_after" != "$_drc_before" ] && dns_local_ok; then
            return 0
        fi
        [ "$_drc_attempt" = 6 ] || sleep 1
    done
    return 1
)
seed_dns_reload() {   # optional command prefix, e.g. timeout -t 5
    dns_restart_checked "$@" /etc/init.d/dnsmasq restart || return 1
    rm -f "$DNS_RELOAD_MARK" 2>/dev/null
}
seed_dns_reload_pending() {
    [ ! -e "$DNS_RELOAD_MARK" ] || seed_dns_reload
}
seed_host_retire() {   # seed file; "defer" leaves dnsmasq reload to the next DNS owner
    if seed_host_clear "$1" && [ "${2:-}" != defer ]; then
        seed_dns_reload
    fi
    return 0
}

seed_host_dns() {   # $1 = host ; $2 = seed-файл ; $3 = pre-resolved IPv4 (optional)
    _sh_host="$1"; _sh_file="$2"
    [ -n "$_sh_host" ] && [ -n "$_sh_file" ] || return 1
    if is_ipv4 "$_sh_host"; then
        seed_host_clear "$_sh_file"; return 0          # server уже IP — сеять нечего, чистим прошлый сид (обе копии)
    fi
    # Прошлый рабочий адрес читаем ДО цикла: он решает, сколько ждать сеть. Есть кэш — ждём две
    # попытки и поднимаемся на нём (несущая живёт, резолв догоним на следующем подъёме); нет кэша —
    # прежние шесть ожиданий и честный отказ, потому что подставить нечего.
    _sh_ip=${3:-}
    [ -n "$_sh_ip" ] || seed_resolve_host "$_sh_host" || return 1
    # /etc/hosts — ДО быстрого выхода ниже: именно эта строка и разрывает круг «DNS через несущую,
    # несущая через DNS» (разбор в шапке блока). Идемпотентна ⇒ на горячем пути бесплатна.
    seed_hosts_put "$_sh_host" "$_sh_ip" "$_sh_file"
    # Сид УЖЕ стоит и dnsmasq его РЕАЛЬНО отдаёт → не переписываем и не рестартим dnsmasq.
    # ЗАЧЕМ: рестарт = секундный провал DNS для ВСЕХ клиентов, а зовут нас на каждый подъём
    # несущей; с тех пор как restart_xray/restart_hy2 резолвят кандидата ДО остановки демона
    # (анти-«чёрная дыра»), на один старт приходится ДВА сева подряд — второй обязан быть
    # бесплатным. Проверяем ФАКТ выдачи, а не только содержимое файла: /etc/dnsmasq.d — ramfs,
    # а живая копия лежит в /tmp/dnsmasq.d (init копирует /etc→/tmp только на старте) ⇒ «файл
    # на месте» само по себе не значит «dnsmasq отвечает».
    # Сверяем ОБЕ копии: совпадения одной мало — вторая (живая, в /tmp) могла остаться от прежнего
    # IP, и тогда nslookup вернёт ДВА адреса, среди которых наш новый найдётся, а демон несущей
    # с равным успехом возьмёт старый (мёртвый). Расхождение копий ⇒ переписываем обе.
    _sh_want="address=/$_sh_host/$_sh_ip"
    _sh_live=$(_seed_live "$_sh_file")
    if [ "$(cat "$_sh_file" 2>/dev/null)" = "$_sh_want" ] \
       && { [ -z "$_sh_live" ] || [ "$(cat "$_sh_live" 2>/dev/null)" = "$_sh_want" ]; } \
       && timeout -t "${RESOLVE_NS_TIMEOUT:-2}" nslookup "$_sh_host" 2>/dev/null | awk '/^Name:/{f=1;next} f&&/Address/{print $NF}' | grep -qx "$_sh_ip"; then
        _dnslib_log "локальный DNS: $_sh_host → $_sh_ip (сид уже стоит — dnsmasq не трогаю)"
        return 0
    fi
    mkdir -p /etc/dnsmasq.d
    printf '%s\n' "$_sh_want" > "$_sh_file"
    if [ -n "$_sh_live" ]; then mkdir -p /tmp/dnsmasq.d 2>/dev/null; printf '%s\n' "$_sh_want" > "$_sh_live"; fi
    seed_dns_reload
    _sh_k=0                                            # дождаться, что dnsmasq реально отдаёт сид (до старта демона)
    while [ "$_sh_k" -lt 6 ]; do
        timeout -t "${RESOLVE_NS_TIMEOUT:-2}" nslookup "$_sh_host" 127.0.0.1 2>/dev/null | awk '/^Name:/{f=1;next} f&&/Address/{print $NF}' | grep -qx "$_sh_ip" && break
        _sh_k=$((_sh_k+1)); sleep 1
    done
    _dnslib_log "локальный DNS: $_sh_host → $_sh_ip (демон резолвит имя сам; конфиг по имени не трогаем)"
    return 0
}
# ---- EVERY FILE THE RUNNING dnsmasq READS — one owner -----------------------------------------------------------------
# Asked by doh-lib.sh::doh_dhcp_script_set («is a dhcp-script set») and lan-dns.sh («what DNS does DHCP hand out»). From where
# the daemon reads, not one guessed file: the live process's argv (`-C`/`--conf-file`; read whole via `tr` — grep over
# /proc/*/cmdline sees only argv[0], C115, and busybox `ps w` cuts its line at 131 characters), the OpenWrt rendering
# (/var/etc/dnsmasq.conf*) and /etc/dnsmasq.conf even without a process, their `conf-file=`, then every `conf-dir=` of those —
# both of ours (/etc/dnsmasq.d, /tmp/dnsmasq.d) only when the files name none: added unconditionally, a file the daemon's own
# filter skips was read anyway and told as live (review s.175). A conf-dir's filters are honoured as dnsmasq does — `*.ext`
# includes, `.ext` excludes — and ~-backups skipped (measured BE7000 29.09.2026: argv `-C /var/etc/dnsmasq.conf.cfg01411c`,
# inside `conf-file=/etc/dnsmasq.conf` and `conf-dir=/tmp/dnsmasq.d`). One path a line, existing regular files, each once.
# OUR BULK SNIPPETS — adblock, the desync domain pool, the geo lists: hundreds of thousands of `address=`/`ipset=` lines and nothing
# else. A reader asking dnsmasq's config for anything else skips them (lists-lib.sh's upstream list, lan-dns.sh's DHCP options —
# both run on every show of a screen, and a busybox grep alone over such a file takes seconds). ONE list — two copies drift.
dns_bulk_snippet() { case "${1##*/}" in 06-adblock.conf|07-zapret-dom.conf|1[0-9]-geo*.conf) return 0 ;; esac; return 1; }

_dcf_keep() {   # $1 file, $2 the conf-dir argument after the directory
	_dck_in=0; _dck_hit=0; _dck_r="$2,"
	while [ -n "$_dck_r" ]; do
		_dck_e=${_dck_r%%,*}; _dck_r=${_dck_r#*,}
		case "$_dck_e" in
			'') ;;
			\**) _dck_in=1; case "$1" in *"${_dck_e#\*}") _dck_hit=1 ;; esac ;;
			*) case "$1" in *"$_dck_e") return 1 ;; esac ;;
		esac
	done
	[ "$_dck_in" = 0 ] || [ "$_dck_hit" = 1 ]
}
dnsmasq_conf_files() {
	_dcf_m=''
	for _dcf_p in $(pidof dnsmasq 2>/dev/null); do
		_dcf_m="$_dcf_m $(tr '\0' '\n' 2>/dev/null < "/proc/$_dcf_p/cmdline" | awk 'c { print; c = 0; next } $0 == "-C" || $0 == "--conf-file" { c = 1; next } /^--conf-file=/ { sub(/^--conf-file=/, ""); print; next } /^-C./ { print substr($0, 3) }')"
	done
	for _dcf_f in /var/etc/dnsmasq.conf*; do _dcf_m="$_dcf_m $_dcf_f"; done
	_dcf_m="$_dcf_m /etc/dnsmasq.conf"
	# $_dcf_m unquoted on purpose: a list of paths (dnsmasq's paths carry no spaces).
	_dcf_m="$_dcf_m $(cat $_dcf_m 2>/dev/null | sed -n 's/^[[:space:]]*conf-file=//p')"
	_dcf_ds=$(cat $_dcf_m 2>/dev/null | sed -n 's/^[[:space:]]*conf-dir=//p')
	[ -n "$_dcf_ds" ] || _dcf_ds=$(printf '%s\n' /etc/dnsmasq.d /tmp/dnsmasq.d)
	{
		for _dcf_f in $_dcf_m; do echo "$_dcf_f"; done
		printf '%s\n' "$_dcf_ds" | while IFS= read -r _dcf_d; do
			_dcf_r=''
			case "$_dcf_d" in *,*) _dcf_r=${_dcf_d#*,}; _dcf_d=${_dcf_d%%,*} ;; esac
			for _dcf_f in "$_dcf_d"/*; do
				case "$_dcf_f" in *~) continue ;; esac
				_dcf_keep "$_dcf_f" "$_dcf_r" && echo "$_dcf_f"
			done
		done
	} | while IFS= read -r _dcf_f; do [ -f "$_dcf_f" ] && echo "$_dcf_f"; done | awk '!seen[$0]++'
}

# Лог библиотеки: если вызывающий определил свой log() (все плагины транспортов — да), пишем
# его префиксом; иначе просто на stdout. Не заводим здесь собственный формат — сообщения о
# севе исторически шли в лог плагина, и диагностика их там ищет.
_dnslib_log() { if command -v log >/dev/null 2>&1; then log "$@"; else echo "[dns-lib] $*"; fi; }

# Shared retry/cache policy for scalar and whole-profile server seeds.
seed_resolve_host() {
    _sh_host=$1
    _sh_ip=""; _sh_n=0; _sh_from_cache=0
    _sh_cached=$(seed_cache_get "$_sh_host")
    while [ "$_sh_n" -lt "$SEED_TRIES" ]; do
        _sh_ip=$(resolve_ipv4 "$_sh_host"); [ -n "$_sh_ip" ] && break
        _sh_n=$((_sh_n+1))
        if [ -n "$_sh_cached" ] && [ "$_sh_n" -ge "$SEED_TRIES_CACHED" ]; then
            _sh_ip="$_sh_cached"; _sh_from_cache=1
            _dnslib_log "резолв '$_sh_host' не удался ($_sh_n) → поднимаюсь на ПРОШЛОМ рабочем адресе $_sh_ip (кэш)"
            break
        fi
        _dnslib_log "резолв server-host '$_sh_host' попытка $_sh_n не удалась — повтор через 2с…"; sleep 2
    done
    [ -n "$_sh_ip" ] || { _dnslib_log "НЕ зарезолвил server-host '$_sh_host' за $SEED_TRIES попыток → несущая не встанет (честно)"; return 1; }
    is_ipv4 "$_sh_ip" || { _dnslib_log "резолв вернул не-IP '$_sh_ip' — не сею"; return 1; }
    # Свежий резолв запоминаем; адрес из кэша (и повтор того же значения) НЕ переписываем — /data
    # это флеш, а зовут нас на каждый подъём несущей.
    if [ "$_sh_from_cache" = 0 ] && [ "$_sh_ip" != "$_sh_cached" ]; then seed_cache_put "$_sh_host" "$_sh_ip"; fi
}

# Emit fresh "host[:port] IPv4" rows under one monotonic deadline. When
# a list exhausts its turn, resume with the clipped or first untried host.
# Callers with the same list share a cursor and publish their own results.
dns_resolve_rows() (
    end=$1; shift
    count=$#; [ "$count" -gt 0 ] || return 0
    turns=${DNS_TURN_DIR:-/tmp/enodia-dns-turns}
    cursor=; offset=0; retry=0
    if [ "$count" -gt 1 ]; then
        (umask 077; mkdir "$turns" 2>/dev/null) || :
        if [ -d "$turns" ] && [ ! -L "$turns" ] &&
            [ "$(stat -c '%u:%a' "$turns")" = "$(id -u):700" ] &&
            key=$(printf '%s\n' "$@" | md5sum); then
            cursor="$turns/${key%% *}"
            offset=$(cat "$cursor" 2>/dev/null)
            case "$offset" in ''|*[!0-9]*) offset=0 ;; *) retry=1 ;; esac
            [ "$offset" -lt "$count" ] || offset=0
        fi
    fi
    tried=0; clipped=
    printf '%s\n' "$@" | awk -v n="$offset" 'NR<=n {early[NR]=$0; next} {print} END {for(i=1;i<=n;i++) print early[i]}' |
    {
        while IFS= read -r entry; do
            now=$(uptime_s); left=$((end - now)); [ "$left" -gt 0 ] || break
            DNS_SEED_DEADLINE=$end
            if [ "$retry" = 0 ]; then
                # A fast alternate should still be reachable on the first pass.
                slice=$((left / (count - tried))); [ "$slice" -ge 3 ] || slice=3
                [ "$slice" -ge "$left" ] || DNS_SEED_DEADLINE=$((now + slice))
            fi
            tried=$((tried + 1))
            host=${entry%:*}; ip4=$(resolve_ipv4 "$host")
            if ! is_ipv4 "$ip4"; then
                # Retry a host clipped by earlier lookups with one full window.
                # If it already went first, advance even when it exhausted the deadline.
                finished=$(uptime_s)
                if [ "$finished" -ge "$DNS_SEED_DEADLINE" ] && [ "$DNS_SEED_DEADLINE" -lt "$end" ]; then
                    clipped=$(((offset + tried - 1) % count))
                fi
                if [ "$tried" -gt 1 ] && [ "$finished" -ge "$end" ]; then
                    tried=$((tried - 1)); break
                fi
                continue
            fi
            printf '%s %s\n' "$entry" "$ip4" || return 1
            [ "$ip4" = "$(seed_cache_get "$host")" ] || seed_cache_put "$host" "$ip4"
        done
        if [ "$tried" -gt 0 ] && [ -n "$cursor" ]; then
            if [ "$tried" -lt "$count" ]; then
                clipped=$(((offset + tried) % count))
            fi
            if [ -n "$clipped" ]; then lbl_commit_out "$cursor" printf '%s\n' "$clipped"
            else rm -f "$cursor"; fi || :
        fi
    }
)

# An empty seed path returns resolved rows without publishing; pass those rows
# back as the third argument to publish them after retiring the old daemon.
# seed_hosts_dns <newline-separated hosts> <seed file> [resolved rows]
# and one DNS reload. Repeated scalar setters would erase earlier pool members.
seed_hosts_dns() (
    _shs_hosts=$1; _shs_file=$2
    # A failover sweep shares this lookup/verification deadline across all
    # candidates. Standalone starts get their own budget. A complete cached
    # set can still be published (and reloaded) after the deadline.
    DNS_SEED_DEADLINE=${DNS_SEED_DEADLINE:-$(($(uptime_s) + 12))}
    _shs_rows=${3:-}
    if [ -z "$_shs_rows" ]; then _shs_rows=$(
        set --
        for _shs_host in $_shs_hosts; do
            if is_ipv4 "$_shs_host"; then printf '%s\n' literal; continue; fi
            case "$_shs_host" in *:*) printf '%s\n' literal; continue ;; esac
            dom_ok "$_shs_host" || continue
            _shs_ip=$(seed_cache_get "$_shs_host")
            if is_ipv4 "$_shs_ip"; then
                printf '%s %s\n' "$_shs_host" "$_shs_ip"
            fi
            set -- "$@" "$_shs_host"
        done
        dns_resolve_rows "$DNS_SEED_DEADLINE" "$@"
    ); fi
    [ -n "$_shs_rows" ] || return 1
    [ -n "$_shs_file" ] || { printf '%s\n' "$_shs_rows"; return 0; }
    _shs_tag=$(_seed_tag "$_shs_file")
    _shs_rows=$(printf '%s\n' "$_shs_rows" | awk 'NF==2 {ip[$1]=$2} END {for(h in ip) print h,ip[h]}' | sort)
    _shs_conf=$(printf '%s\n' "$_shs_rows" | awk 'NF==2 {printf "address=/%s/%s\n",$1,$2}')
    _shs_lines=$(printf '%s\n' "$_shs_rows" | awk -v tag="$_shs_tag" 'NF==2 {printf "%s\t%s\t%s\n",$2,$1,tag}')
    [ -n "$_shs_conf" ] || { seed_host_clear "$_shs_file"; return 0; }
    _shs_live=$(_seed_live "$_shs_file")
    mkdir -p "${_shs_file%/*}" || return 1
    if [ -n "$_shs_live" ]; then mkdir -p "${_shs_live%/*}" || return 1; fi
    [ -f "$SEED_HOSTS" ] || : > "$SEED_HOSTS" || return 1
    _shs_changed=0
    [ "$(grep -F "$_shs_tag" "$SEED_HOSTS" 2>/dev/null)" = "$_shs_lines" ] || {
        lbl_commit_out_as "$SEED_HOSTS.enodiatmp" "$SEED_HOSTS" _seed_hosts_text "$_shs_tag" "$_shs_lines" || return 1
        _shs_changed=1
    }
    if [ "$(cat "$_shs_file" 2>/dev/null)" != "$_shs_conf" ]; then
        lbl_commit_out "$_shs_file" printf '%s\n' "$_shs_conf" || return 1
        _shs_changed=1
    fi
    if [ -n "$_shs_live" ] && [ "$(cat "$_shs_live" 2>/dev/null)" != "$_shs_conf" ]; then
        lbl_commit_out "$_shs_live" printf '%s\n' "$_shs_conf" || return 1
        _shs_changed=1
    fi
    # As with the scalar API, identical files alone do not prove dnsmasq loaded
    # them. A stale resolver gets one reload of the complete set, not N reloads.
    if [ "$_shs_changed" = 0 ]; then
        for _shs_row in $_shs_conf; do
            _shs_wait=$(_dns_time_left "${RESOLVE_NS_TIMEOUT:-2}") || break
            _shs_check_host=${_shs_row#address=/}; _shs_check_host=${_shs_check_host%/*}
            _shs_check_ip=${_shs_row##*/}
            if ! ns_ips "$_shs_check_host" "$_shs_wait" | grep -qxF "$_shs_check_ip"; then _shs_changed=1; break; fi
        done
    fi
    if [ "$_shs_changed" = 1 ]; then
        seed_dns_reload timeout -t 5
    fi
    return 0
)
