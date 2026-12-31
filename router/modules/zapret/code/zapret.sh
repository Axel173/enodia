#!/bin/sh
# zapret.sh — DPI-десинк НАПРЯМУЮ (nfqws/NFQUEUE). С июня 2026 — 5-й ТРАНСПОРТ (псевдо-несущая
# БЕЗ VPS), переключаемый в селекторе панели наравне с awg/xray/hy2/byedpi.
#
# ИДЕЯ. nfqws на форварде десинхронизирует первые сегменты TLS-ClientHello / QUIC-Initial так,
# что DPI провайдера не успевает заблокировать. Это НЕ socks (десинк прямо на форварде), поэтому
# zapret НЕ участвует в авто-cross/failover (его нет в REGISTRY transport.sh, только в SELECTABLE).
# Когда zapret выбран транспортом: туннеля НЕТ, ВЕСЬ трафик идёт напрямую (провайдер видит твой
# IP), а выбранные категории (ipset zapret_set) пробивает nfqws. mark-core при этом безвреден —
# несущей в table 1000 нет, маркированное падает в main = напрямую (fail-open).
#
# РОЛЬ. Бесплатный обход без VPS, но покрытие ЧАСТИЧНОЕ и ISP-зависимое (YouTube/Google/Meta-TCP
# обычно да; x.com-Cloudflare и QUIC-over-IPv6 нет). Это АЛЬТЕРНАТИВА туннелю для тех, кому хватает,
# не замена для всех сайтов. Раньше zapret работал ПАРАЛЛЕЛЬНО с туннелем (слой над mark-core) —
# по просьбе пользователя переведён в отдельный взаимоисключающий транспорт; параллельный режим
# может вернуться позже отдельной фичей. Транспорт-контракт (up|down|health|failover) — внизу файла.
#
# РОЛЬ. zapret здесь = ДОПОЛНЕНИЕ к VPS-туннелю, не замена. Железо-спайки (2026-06-18→19)
# показали: на форварде nfqws берёт YouTube (TLS+QUIC), Google, Meta/Facebook-TCP, РФ-сайты —
# быстро и без нагрузки на VPS; но x.com-Cloudflare и QUIC-over-IPv6 (Instagram) на форварде
# НЕ пробиваются (NAT-инъекция / каркас IPv4-only). Покрытие ЧАСТИЧНОЕ → туннель остаётся
# основным, zapret опционален (OFF по умолчанию) и включается на категорию.
#
# РАБОЧАЯ ЦЕПОЧКА (обобщена на весь дом из спайка local/zt-spike/zt-test2.sh):
#   1. mangle PREROUTING -j ENODIA_ZAPRET → -m set --match-set zapret_set dst -j ACCEPT
#        — сайты категории МИМО туннеля (ACCEPT обрывает mangle ДО MARK mark-core → direct).
#          Своя цепочка, а не голое правило: её ПОЗИЦИЮ (ниже правил устройства, выше маркировки)
#          назначает единственный владелец порядка — apply-bypass.sh (см. zt_chain_ensure).
#   2. mangle POSTROUTING -p tcp/udp --dport 443 -m set zapret_set dst <connbytes 1:8>
#        -m mark ! --mark 0x40000000 -j NFQUEUE --queue-num 212 --queue-bypass
#        — первые 8 пакетов рукопожатия (TLS + QUIC) в очередь nfqws. --queue-bypass = FAIL-OPEN
#          (нет nfqws → пакеты ПРОХОДЯТ, не обрыв). connbytes 1:8 ловит ХЭНДШЕЙК ДО акселерации
#          (offload глушить НЕ нужно — массовый трафик идёт ускоренно, дом не тормозит).
#   3. mangle OUTPUT -m mark --mark 0x40000000 -j RETURN
#        — АНТИ-ПЕТЛЯ: nfqws штампует свои реинъекты меткой 0x40000000; их dst ∈ iplist_set →
#          mark-core OUTPUT иначе пометил бы их В ТУННЕЛЬ → EPERM (rawsend) → десинк ломается.
#          RETURN выводит реинъекты nfqws мимо маркировки. ОБЯЗАТЕЛЬНО (грабля спайка).
#   4. nfqws-демон (start-stop-daemon -b: busybox без nohup/setsid) с TLS+QUIC-профилями.
#   5. conntrack -F (NSS/ECM-инвариант: для УЖЕ установленных соединений старый маршрут залипает).
#
# DNS. Менять НЕ нужно: dnsmasq и так форвардит upstream В ТУННЕЛЬ → отдаёт РЕАЛЬНЫЕ IP (не
# RU-заглушку). zapret_set наполняет dnsmasq по `ipset=/<домен>/zapret_set` (сниппет 04-zapret.conf,
# регенерится в apply — /etc=ramfs). Те же резолвленные IP покрывают и TCP, и QUIC (одинаковый dst).
#
# СОСТОЯНИЕ (dotfiles в $ENODIA_DIR, переживают ребут): .zapret-on (флаг ВКЛ), .zapret-args (стратегия
# nfqws; нет → DEFAULT_ARGS), .zapret-cats (выбранные категории, пробел/запятая). Переигрывается на
# boot (heal.sh) и в vpn-toggle.sh repair (fw3-reload сносит mangle).
#
# Использование:
#   zapret.sh up|down         — поднять/снять как ТРАНСПОРТ (зовёт ОРКЕСТРАТОР; .zapret-on ⇔ .transport)
#   zapret.sh install|remove  — фоновая до/переустановка nfqws с GitHub / удаление (панель, как byedpi)
#   zapret.sh apply           — переиграть из состояния (идемпотентно; зовут heal/repair)
#   zapret.sh rewire          — дособрать правила под пулы менеджера источников (zapret-cidr/-dom)
#   zapret.sh status          — показать состояние
#   zapret.sh reload          — перезапустить nfqws с текущими .zapret-args (без снятия правил)
#   zapret.sh presets         — библиотека готовых стратегий (label|args)
#   zapret.sh defaults        — дефолтная стратегия (для показа в панели)
#   zapret.sh categories      — что выбрано «в десинк» в гео (key|label|адресов); выбор — в карточке «Гео»
#   zapret.sh sweep-begin|sweep-apply <args>|sweep-end — браузер-свип стратегий (см. ниже)

[ "${1:-}:${2:-}" != slot-health-list:--probe ] || exit 0
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
command -v ipt_have >/dev/null 2>&1 || { ipt_have() { _ih_t=$1; shift; iptables -t "$_ih_t" -C "$@" 2>/dev/null; }; ipt_snap() { :; }; }
if ! command -v ct_flush >/dev/null 2>&1; then
    ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
    ct_flush_src()  { [ -n "$1" ] && conntrack -D --src "$1" >/dev/null 2>&1; return 0; }
fi
# «Is this the router's OWN address» (ip-lib.sh::ip_is_self) — cmd_src_wire refuses one. Shim = the old behaviour.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v ip_is_self >/dev/null 2>&1 || ip_is_self() { return 1; }
# Где лежит бинарь (store-lib.sh): без накопителя — прежний путь байт-в-байт. Шим на случай
# установки без lib.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
# «VPN выключен вручную — несущую не берёт никто» (carrier_barred/carrier_run, разбор в daemon-lib.sh). Нет — прежний путь.
command -v carrier_barred >/dev/null 2>&1 || carrier_barred() { return 1; }
command -v carrier_run >/dev/null 2>&1 || carrier_run() { [ "$1" != -s ] || shift 2; shift; "$@"; }
# Возраст lock'а свипа — через age_since (clock-lib.sh): lock в /tmp рождается после загрузки, а часы
# без RTC прыгают вперёд ⇒ голая разность делает идущий свип «протухшим», и apply затирает временную
# стратегию посреди замера. Шим = прежнее поведение. [[watchdog-clock-step-false-death]]
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v age_since >/dev/null 2>&1 || age_since() {
    case "$1" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$1" -gt 0 ] && echo $(( $(date +%s) - $1 )) || echo 999999
}
# Шим отметки подъёма несущей: старая установка без свежей clock-lib не должна падать на
# неизвестной команде посреди cmd_t_up — просто останется без грейса, то есть с прежним поведением.
command -v carrier_up_mark >/dev/null 2>&1 || carrier_up_mark() { return 0; }
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }
# bin_dest ≠ bin_path: первый отвечает «КУДА класть новый файл» (политика), второй — «откуда
# запускать» (факт). Для ОТСУТСТВУЮЩЕГО бинаря bin_path отдаёт резидентный путь, поэтому
# качать по нему значило класть nfqws на 20-МБ флеш ровно тогда, когда план в «Компонентах»
# уже пообещал накопитель. bin_prune добивает копию с другой стороны («копия РОВНО одна»).
command -v bin_dest  >/dev/null 2>&1 || bin_dest()  { printf '%s' "$ENODIA_BIN/$1"; }
command -v bin_prune >/dev/null 2>&1 || bin_prune() { return 0; }
# Без store-lib переменная пуста, а cmd_remove сравнивает её с $ENODIA_DIR и делала бы rm по «/nfqws»
# в корне. Дефолт закрывает весь класс разом (тот же приём, что в packages.sh).
: "${BIN_DIR:=$ENODIA_DIR}"
NFQWS=$(bin_path nfqws)                # бинарь nfqws (bin/nfqws.user) — UPX-static aarch64
# The fakes' paths carry zapret's own prefix: doh-lib.sh, sourced below, names the DoQ/DoH3 PROGRAM's path QUIC_BIN, and while
# these were TLS_BIN/QUIC_BIN the library overwrote ours — the QUIC fake was written over the program's place (see ensure_fakes).
ZT_FAKE_TLS="$ENODIA_DIR/zapret-tls.bin"      # фейк TLS-ClientHello (встроен base64 ниже)
ZT_FAKE_QUIC="$ENODIA_DIR/zapret-quic.bin"    # фейк QUIC-Initial (встроен base64 ниже)
SET=zapret_set                         # ipset сайтов «десинк-direct» ПО ДОМЕНАМ (наполняет dnsmasq)
# ВТОРОЙ пул того же десинка — ПО IP (CIDR). Наполняет менеджер источников (lists-update.sh,
# категория zapret-cidr), здесь он только «ещё одно слово» в ZAPRET_SETS. ЗАЧЕМ отдельный сет,
# а не один общий: доменный пул ведёт dnsmasq (add по ответу резолвера), CIDR-пул заливается
# атомарным swap'ом — swap затирал бы всё, что туда положил dnsmasq. Ровно то же разделение
# обязанностей, что у пары enodia_list (домены) / iplist_set (CIDR) в основном тракте.
# ПРИЧИНА существования (железо, 2026-07-25): доменный пул наполняется ТОЛЬКО для клиентов,
# спрашивающих наш dnsmasq. ТВ/приставка со своим DNS (кэш, DoH, зашитый резолвер) не попадает
# в zapret_set никогда — десинка для неё нет вообще, хотя на ПК и телефоне всё работало.
SET_CIDR=zapret_cidr
# ТРЕТИЙ пул — СВОИ ДОМЕНЫ пользователя (файл/URL/текст через менеджер источников, категория
# zapret-dom). Наполняет его тот же dnsmasq, но по СВОЕМУ сниппету (07-zapret-dom.conf) и в СВОЙ
# набор — чтобы «выключил свой пул» не задевало курированную четвёрку категорий выше (и наоборот:
# teardown транспорта флашит только $SET). Категорий в коде четыре и добавить пятую можно лишь
# правкой скрипта — этот пул закрывает ровно это (договорено с юзером 2026-07-25).
SET_DOM=zapret_dom
# Единый whitelist пулов десинка — «новый пул = ОДНО слово здесь» (зеркало BYPASS_SETS в
# apply-bypass.sh): по нему идут И постановка правил, И их снятие, поэтому забыть половину нельзя.
# Четвёртый пул — гео-категории с действием «в десинк» (geo.sh собирает и чистит его САМ; мы только
# вешаем правила). Так вшитая четвёрка youtube/google/discord/meta уступила место поиску по каталогу
# v2fly: «что десинкать» задаёт тот же реестр, что «в VPN / мимо / блок».
SET_GEO=geo_zapret
ZAPRET_SETS="$SET $SET_CIDR $SET_DOM $SET_GEO"
QNUM=212                                            # номер NFQUEUE
MARK=0x40000000                                     # метка nfqws на своих реинъектах (DESYNC_MARK)
MARKM="$MARK/$MARK"
NFQ_PID=/tmp/enodia-zapret-nfqws.pid
NFQ_LOG=/tmp/enodia-zapret-nfqws.log
NFQ_PKTS_BASE="${NFQ_PID%.pid}.pkts0"
NFQ_DAEMON_LOCK=/tmp/enodia-zapret-daemon.lock
NFQ_QUEUE_PROC=${NFQ_QUEUE_PROC:-/proc/net/netfilter/nfnetlink_queue}
ON_FLAG="$ENODIA_STATE/.zapret-on"
ARGS_FILE="$ENODIA_STATE/.zapret-args"
CATS_FILE="$ENODIA_STATE/.zapret-cats"
TRANSPORT_FLAG="$ENODIA_STATE/.transport"
DNS1=1.1.1.1                                        # прямой резолвер (туннеля нет → upstream dnsmasq мимо VPN)
DNS2=8.8.8.8
GH="$ENODIA_DIR/gh-update.sh"                       # апдейтер: gh-update.sh fetch-bin nfqws (панель-установка)
INSTALL_STATE="$ENODIA_STATE/.zapret-install.state" # прогресс фоновой install/remove (формат как proto-install)
INSTALL_LOG="$ENODIA_STATE/.zapret-install.log"     # лог фоновой install/remove (фронт поллит последнюю строку)
DNSMASQ_SNIPPET=/etc/dnsmasq.d/04-zapret.conf
DNSMASQ_LIVE=/tmp/dnsmasq.d/04-zapret.conf          # ЖИВАЯ копия того же сниппета (см. write_dnsmasq/del_dnsmasq)
SWEEP_LOCK=/tmp/enodia-zapret-sweep.lock            # браузер-свип идёт (timestamp)
SWEEP_BAK="$ENODIA_STATE/.zapret-args.sweepbak"     # бэкап исходной стратегии на время свипа
SWEEP_TTL=150                                       # свежесть lock (сек)
# connbytes: первые 8 пакетов соединения в оригинальном направлении (= рукопожатие). Ловит ДО
# offload-акселерации потока → десинк работает при ВКЛЮЧЁННОМ ускорителе (грабля/находка спайка).
# Not on every ECM: BE7000's takes a WIRED client's flow before the ClientHello — nfq-platform.sh holds it (ecm-hold), its delay
# covering twice this window (C148).
CB="-m connbytes --connbytes 1:8 --connbytes-mode packets --connbytes-dir original"   # the order iptables prints: ipt_have reads rows

# ДЕФОЛТ-СТРАТЕГИЯ — самые НАДЁЖНЫЕ на этом ISP комбо из железо-спайков (БЕЗ опций, которых могло
# бы не быть в урезанном форке: только базовые fake/multidisorder/repeats/fooling/fake-tls/fake-quic):
#   TLS: fake,multidisorder split-pos=1,sniext repeats=3 fooling=badseq fake-tls — открыл ВСЕ 5 TCP
#        блок-сайтов вкл. Meta (репеаты = ключ). QUIC: fake repeats=11 fake-quic — пробил YouTube-QUIC.
# @tls/@quic — токены, resolve_args подставляет абсолютные пути фейков перед запуском nfqws.
DEFAULT_ARGS="--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,sniext --dpi-desync-repeats=3 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic"

# Фейки в base64 (tls_clienthello.bin 652Б / quic_initial.bin 1200Б из спайка). apply пишет их на
# /data, если нет → фича разносится ОДНИМ скриптом (gh-update apply-scripts = только текст; отдельную
# бинарную раздачу фейков не заводим).
TLS_B64='FgMBAocBAAKDAwNfFWPLBuoc3UB29YxEUG4B86ODrMLiM2mG7KlnITC9JyC5zjH8AuwI5SWbkBxgsB4fErU45KaIuySqlj+mx/e02wAiEwETAxMCwCvAL8ypzKjALMAwwArACcATwBQAnACdAC8ANQEAAhgAAAATABEAAA53d3cuZ29vZ2xlLmNvbQAXAAD/AQABAAAKAA4ADAAdABcAGAAZAQABAQALAAIBAAAQAA4ADAJoMghodHRwLzEuMQAFAAUBAAAAAAAiAAoACAQDBQMGAwIDADMAawBpAB0AIHrBRo14u1yZ5ePVgAgeBwzYiWvmOe07TqRdXjKDSYx+ABcAQQTwQ0GH5mw8JFjPlmBpB53EXp4bh/BxiUK9zAIGmqsQCQNrvJHFqI6+toGn6rSl7SbMtFQQh/hzoWKsij5sr52tACsABQQDBAMDAA0AGAAWBAMFAwYDCAQIBQgGBAEFAQYBAgMCAQAcAAJAAf4NARkAAAEAAX8AIIt3byfmna7qvEsPOHznFjexjTEIZ9ajYlrBxP1CGVpJAO8mMk/Vk5ryi7d6gSiaXTAImHavEWFj2lEo4eL6ThF+93BwsM/10cZakX3laocEZSKm0aSbcHkTjtcSHxuMYElbInJ3sBVsvGtPvZIkgKwy4gwy7gEHygmFuJvL3tDG6GnMnJR8vyWQYCvhogH42VSbkteuSVI2wfYKVVtIrFedseO3tZb6m7Q5wbaC4+SN1gP2BCd3uiQgZzU4decymc/8uM6tEtJhoX13khLgmEXG6ggaJv2Q7hvq/V68Uh5wXcpgRFLUww5/5xG05hDzn694K9nTSl2n8F9BJBxA8xqwAFlYG+N7zk1dnwa0oJ7NqA=='
QUIC_B64='wwAAAAEIeOeYRrvzeYQAAESesuIbTYvML8k+74FJlUpbpjZLkRkbfQ7pPzj/kZL9Fu+3ogPlQ8dyMeP89o8Auy/DSwZaokXfGeuOwoSnfRtQe3OzcZK8imo9mFgmDBxr+y10Kbw8odbQHHk3KTKRDD0/8g5SJAkQBIKWNLqrjZ3+1tCq9p6GcDAc3qo+UCwnJkD6S+3zJDKp/T605OBNXZ0CWT78aGf6p7S4qYfZIhlTwaLpC3DRfnoU6fjOealCm82TouI15OZz2SddeAM94DLpdzpR6RsiF50yvp6XhGGrtG4aqVV+SzXrwxUkgyMrL8hjMlEGvRjXS7KHVda1WHEENZabAalpnEbSY4+7q+Tr21kWGdnpaXbSUHc9b+m8+EjZ9uSeFiAaTZuqjCrg8Awq/bM9kmxDHbj0SrXxGSUovKcBmjQg7N8N641Stbd0FYC2MKELnYtR3ZaDLCwz0eZsJKze/qh+ta8RSm0E97GPcKXE17ZdbfVt/eF+77Aq+J85nWxlCheLfrBJqNN2DDbV56uKq/9VIWHR29TXY/vWQ0UHzPn5KpG9VO2M4wjMzZoNfgTY9YcA+ClVuFOM0BHuCg6x2LAtsR8+Ofr6F0hh/BJzTmL1+dWoznqhCeW+PC4x9NQde8tShTbnhFpwuCRL1S0c+Py2rvQJtGzbj9NQCz+jHaSTpZ35hbdQabjb6jWtKB2Ws/tc3WSZgzVVSXLD2dOgwXCwbhp7vbEsQzBPAG8zcg01mp3zV3bA9u0N66Ne0on5Y30UI79cXsBhwuqivmYW2xpHNT+o8LL7ZhmimySIExeyLDWSOSSfPu33tffnIl4Pjl48p0G3BRdr3SnqhmW1DQFKl1XODREQTAwL5dYu00NgZ9gE9NHj6UGv0Wim7q9FVzLTK3C0nUrs2EVPBZhOcKaOgOHz8L4T06vK02haE+J/n1NsKxQffG9eOsZvmY/G8iAPd4rnRQV8w1vEPgcwyIgpAfREMDEjDZo0RLpAdW4HQ0gBmuFjeKSQ3yRQhRawu4mkrZOf6vfZRS6Wt74wx0s4CUSUwVyyU+WgHMPnWTrljlkoz61LHXDtedEZbg/lD1vjA3pt2/rYmYxmz7+P8+0ozYu4WAlRxG+BwMWZP0qvnwNQNtYUEHb9i/ffKVcW/IHO7/nSSb4JII/z5+oH7otIVVHSEqhxdAWZsDzKjCFInpRjxGL3awJBHnq+ULxEB3+nQbL6sQCjexBGocISAJ9oSXItUcPc6tBxeA/L97oMOpOyFMjR/OTYNWRJjKcDEw7UugROORI+ODAsOpgLte4By2IsGyMp7Ehsi45ZNYgT+OleAgSdkK0EIbkWgQE30NAVIERobsj6FGuIKLzlpVEIb296FBO7PbnJX3wtMjn3zF1wTxlKWyJJc/QshKIFdu9iOKzmx09T+RJuNApwts1ITGtRDc/RiHX6Zuihxw2lZHiKUXKyuNz1EzOj8shdnD8CkEawlP+301xKA9Gha+qp7SeDdC+KqFHKDFxkknOqOB3ZDJUijL+9n7RbDu32TGnEaaJCkE+VQEr94woNA8SxigFvW7dKtpEGSqPticyVBQsiI0atDHBW'

# Слой шифрованного DNS (doh-lib.sh): при включённом DoH резолв идёт через локальный прокси
# (dnsmasq→127.0.0.1#5053), :443 резолвера держим МИМО маркировки (туннеля нет). ВЫКЛ (дефолт) →
# doh_apply_dns даёт 1, прежний прямой путь байт-в-байт. Шим на случай установки без lib.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
# Наш upstream dnsmasq пишет ОДИН владелец (dns-lib.sh, разбор там). Нет библиотеки — прежняя пара «записать + рестарт».
command -v dns_upstream_put >/dev/null 2>&1 || dns_upstream_put() { mkdir -p /etc/dnsmasq.d; { echo no-resolv; for _dus in "$@"; do echo "server=$_dus"; done; } > /etc/dnsmasq.d/00-upstream.conf; /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null; }

log() { echo "[zapret] $*"; }

# A stale pidfile can point to another daemon, including nfqws bound to a different queue.
proc_alive() {
    p=$(cat "$1" 2>/dev/null | tr -d ' \r\n')
    nfq_pid_alive "$p" "${2:-}"
}
nfq_pid_alive() {
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    tr '\000' '\n' 2>/dev/null < "/proc/$1/cmdline" | awk -v target="$QNUM" -v launch="${2:-}" '
        NR==1 {
            sub(/^.*\//, "")
            nfqws=($0=="nfqws")
            launcher=($0=="sh" && launch!="")
            next
        }
        launcher { if (NR==2) shell_c=($0=="-c"); if (NR==3) cmd=($0==launch); next }
        want_q { q=$0; want_q=0; next }
        /^--q(num|nu|n)?$/ { want_q=1; next }
        /^--q(num|nu|n)?=/ { q=substr($0,index($0,"=")+1) }
        END {
            if (launcher) exit !(shell_c && cmd && NR==3)
            exit !(nfqws && !want_q && q == target)
        }'
}

# nfqws-демон и анти-петля ОБЩИЕ для двух потребителей: zapret-ТРАНСПОРТ (весь дом) и
# zapret-СЛОТ(ы) (десинк рядом с VPN, Ф1). Гасить их можно, только когда НИ ОДИН не нужен.
SLOTS_SH="$ENODIA_DIR/slots.sh"
# ПОТРЕБИТЕЛИ ИЗ VPN (транспорт и выходы) при ВЫКЛЮЧЕННОМ вручную VPN nfqws НЕ держат: их сняло `off`, а в `.transport` и в реестре
# выходов осталось лишь НАМЕРЕНИЕ. Считай мы его — последний снимаемый потребитель видел бы «нужен ещё кому-то» и оставлял nfqws
# жить при выключенном VPN (zapret-транспорт вместе с zapret-выходом, два zapret-выхода), а reload и свип стратегии поднимали бы
# его обратно (ревью ветки, круг 2). Устройства «целиком в десинк» — не VPN: их считаем всегда (по ФАКТУ в mangle).
zt_transport_active() { ! carrier_barred && [ "$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')" = zapret ]; }
# Есть ли ВКЛЮЧЁННЫЙ zapret-слот (опц. исключая id $1). list-enabled: id⇥transport⇥cfg⇥fallback.
zt_any_slot_enabled() {
    [ -f "$SLOTS_SH" ] || return 1
    sh "$SLOTS_SH" list-admitted 2>/dev/null | while IFS="$(printf '\t')" read -r _sid _st _sc _sf; do
        [ "$_st" = zapret ] || continue
        [ "$_sid" = "$1" ] && continue
        echo x; break
    done | grep x >/dev/null   # not `-q`: the reader takes the whole input (C134)
}
# ТРЕТИЙ потребитель nfqws — УСТРОЙСТВА «целиком в десинк» (правила по ИСТОЧНИКУ, см. блок
# «десинк по источнику» ниже). Судим по ФАКТУ в mangle, а не по чужому хранилищу: владелец списка
# устройств — apply-bypass.sh, и читать его файл отсюда значило бы завести второго владельца.
zt_any_src_wired() {
    # Unknown ownership keeps an existing daemon, but cannot authorize starting one.
    # When _zt_post_use=1 (folded t-wired empty poll), reuse the POSTROUTING dump just taken by zt_transport_wired.
    if { [ "${_zt_post_use:-0}" = 1 ] && _zw_rules=${_zt_post_rules:-} ||
         _zw_rules=$(iptables -t mangle -S POSTROUTING 2>/dev/null); } &&
       _zw_owned=$(printf '%s\n' "$_zw_rules" | ipt_device_queue_specs); then
        [ -n "$_zw_owned" ]
    else
        [ "${1:-}" = keep ]
    fi
}
# «Десинк РЕАЛЬНО несёт трафик» = zapret активен транспортом ИЛИ живёт хотя бы одним доп-выходом
# ИЛИ хотя бы одним устройством. Гейт свипа/reload раньше смотрел ТОЛЬКО $ON_FLAG (флаг
# ТРАНСПОРТА) — из-за чего на zapret-выходе рядом с VPN подбор стратегии из панели молча отказывал
# («десинк выключен»), хотя nfqws работал.
# up/off/apply гейтить этим НЕЛЬЗЯ: там ON_FLAG означает именно «zapret несёт весь дом».
zt_desync_live() { zt_transport_active || zt_any_slot_enabled || zt_any_src_wired; }
# ЕДИНСТВЕННЫЙ МАШИННЫЙ ОТВЕТ «есть ли на роутере ЖИВОЙ десинк» (0 — да, 1 — нет; неизвестный верб
# у старой копии = 2, и вызыватель обязан это различать). Спрашивает тот, кто ОТЧИТЫВАЕТСЯ ЧЕЛОВЕКУ
# перед снятием: экран удаления обещал «Zapret (nfqws + NFQUEUE)» по одному лишь факту БИНАРЯ на
# диске — а nfqws кладёт бутстрап ПК на КАЖДОЙ установке, включая ядра без штатного NFQUEUE.
# Exact-firmware support packages are checked separately from the nfqws executable.
# Обещание снять то, чего никогда не было,
# читается как «система тут стояла — и её сносят».
# $ON_FLAG проверяем ОТДЕЛЬНО от zt_desync_live: флаг «zapret несёт весь дом» переживает упавший
# демон, и снимать его всё равно придётся.
cmd_wired() { zt_desync_live || [ -f "$ON_FLAG" ] || proc_alive "$NFQ_PID"; }
# ПРОВОДКА ГЛАВНОГО ТРАНСПОРТА НА МЕСТЕ (0 да · 1 нет) — это ДРУГОЙ вопрос, чем «жив ли десинк
# вообще» выше. nfqws и очередь ОБЩИЕ у трёх потребителей (транспорт · доп-выход · устройство
# целиком), поэтому «есть NFQUEUE где-то в POSTROUTING» доказывает лишь, что десинк идёт
# КОМУ-ТО: при .transport=zapret со снесёнными fw3 reload правилами живой zapret-ВЫХОД рисовал
# в шапке «Zapret активен» (тестер, 18.08.2026). Отличаем по СЕТУ — пулы транспорта перечислены
# в ZAPRET_SETS, у выхода наборы свои (grp_vpn_sN/geo_vpn_sN), у устройства правило по источнику.
zt_transport_wired() {
    _zt_post_rules=$(iptables -t mangle -S POSTROUTING 2>/dev/null) || { _zt_post_rules=""; return 1; }
    _tw=$(printf '%s\n' "$_zt_post_rules" | grep -E -- "-j NFQUEUE --queue-num $QNUM( |$)")
    for _tws in $ZAPRET_SETS; do
        case "$_tw" in *"--match-set $_tws dst"*) return 0 ;; esac
    done
    return 1
}
# Folded status-poll verb: `t-wired` checks main transport wiring (0/1); `t-wired empty` also
# prints `empty` when wired and all desync pools are empty, reusing the POSTROUTING dump above.
cmd_t_wired() {
    zt_transport_wired || return 1
    if [ "${1:-}" = empty ]; then
        _zt_post_use=1
        zt_pools_empty && echo empty
        _zt_post_use=0
    fi
    return 0
}
# Are ALL desync targets empty? (0 = empty, nfqws matches nothing; 1 = at least one target exists).
# Single owner of all four consumers so the panel never duplicates router-side pool knowledge:
# enabled zapret-cidr/zapret-dom list pools, geo desync rows (actions.tsv directly — no heavy
# geo.sh desync-list fork or /tmp temp file), admitted zapret slots (daemon-lib slot_admitted),
# and live device-desync mangle rules (zt_any_src_wired, never raw .desync-ips). Cheap facts first.
zt_pools_empty() {
    [ ! -f "$ENODIA_STATE/lists/zapret-cidr/.enabled" ] || return 1
    [ ! -f "$ENODIA_STATE/lists/zapret-dom/.enabled" ] || return 1
    if [ -f "$ENODIA_DIR/geo.sh" ] && [ -s "$ENODIA_STATE/geo/actions.tsv" ] &&
       awk -F'\t' '$1!="" && $1 !~ /^#/ && $2=="desync"{f=1; exit} END{exit !f}' "$ENODIA_STATE/geo/actions.tsv" 2>/dev/null; then
        return 1 # geo-desync-hit
    fi
    if command -v slot_admitted >/dev/null 2>&1; then
        slot_admitted "" zapret && return 1
    fi
    zt_any_src_wired && return 1
    if ! command -v slot_admitted >/dev/null 2>&1; then
        zt_any_slot_enabled && return 1
    fi
    return 0
}

# ---- «что десинкать» — гео-реестр, вшитых категорий БОЛЬШЕ НЕТ ----------------
# Было: четыре прибитых пула (youtube/google/discord/meta) со списком доменов прямо здесь. Стало:
# любая из ~1381 категории каталога v2fly, выбранная действием «в десинк» в гео (SET_GEO). Список
# доменов, dnsmasq-сниппет и обновление ведёт geo.sh — второй копии каталога не заводим.
GEO_SH="$ENODIA_DIR/geo.sh"
CATS_MIG="$ENODIA_STATE/.zapret-cats.migrated"   # след разового переноса (файл-маркер, он же архив выбора)
# Первый ключ, который знает каталог гео, побеждает: имена категорий v2fly со временем менялись
# (facebook → meta), а «неизвестный ключ» geo.sh отдаёт кодом 1 — на нём и разводим.
geo_set_desync() {
    for _gk in "$@"; do
        sh "$GEO_SH" set "$_gk" desync >/dev/null 2>&1 && { echo "$_gk"; return 0; }
    done
    return 1
}
# РАЗОВЫЙ перенос старого выбора в гео-реестр. Без него апдейт молча стёр бы настройку человека
# («десинк включён, а не десинкает ничего»). Идемпотентен: файл уходит в .migrated и ветка мертва.
migrate_cats() {
    [ -f "$CATS_FILE" ] || return 0
    [ -f "$GEO_SH" ] || return 0
    _mv=""
    for _c in $(tr ',\r\n' '   ' < "$CATS_FILE"); do
        _k=""
        case "$_c" in
            youtube) _k=$(geo_set_desync v2fly-youtube) ;;
            google)  _k=$(geo_set_desync v2fly-google) ;;
            discord) _k=$(geo_set_desync v2fly-discord) ;;
            # «meta» у нас значила Instagram+Facebook разом — в каталоге это разные категории.
            meta)    _k=$(geo_set_desync v2fly-meta v2fly-facebook)
                     _i=$(geo_set_desync v2fly-instagram) && _mv="$_mv $_i" ;;
        esac
        [ -n "$_k" ] && _mv="$_mv $_k"
    done
    mv "$CATS_FILE" "$CATS_MIG" 2>/dev/null
    if [ -n "$_mv" ]; then
        log "категории перенесены в гео (действие «в десинк»):$_mv"
        # Сборку пула гоним ФОНОМ (может уйти в сеть за списками): десинк не должен ждать её,
        # правила на пустой сет уже стоят и подхватят адреса, как только гео их положит.
        daemon_exec_nofile start-stop-daemon -S -b -m -p /tmp/enodia-zapret-migrate.pid -x /bin/sh -- "$GEO_SH" apply >/dev/null 2>&1 || true
    else
        log "перенос категорий: совпадений в каталоге гео не нашлось (выбор сохранён в $CATS_MIG)"
    fi
}

# ---- стратегия (аргументы nfqws) --------------------------------------------
# Санитайз под charset аргументов nfqws (буквы/цифры/пробел/-+,.:/=_@). @ — для токенов фейков.
# …AND BY OPTION (review s.153 r2): the strategy travels in the settings backup, and nfqws runs as ROOT — the charset stops a shell,
# not an option. Dropped whole: what WRITES a file or changes who nfqws is (--pidfile, --debug[=@file], --daemon, --user/--uid/
# --gid, --hostlist-auto*), the launcher's queue number, and ANY word that carries a path (`/` or `..`).
# A fake's file would go out as packet payload: nfqws takes `--opt value` as well as `--opt=value`, and getopt_long takes an abbreviated
# name (review s.153 r3). The project's strategies carry no path at all: fakes are @tokens (@tls, @quic), the import drops file
# lists. A name allow-list would be stricter — backlog.
strip_sani() {
    printf '%s' "$1" | tr '\r\n' '  ' \
        | sed 's#[^A-Za-z0-9 +,.:/=_@-]##g; s#[[:space:]]\{1,\}# #g; s#^ ##; s# $##' \
        | tr ' ' '\n' | awk '
            skip { skip=0; next }
            /^--q(num|nu|n)?$/ { skip=1; next }
            /^--q(num|nu|n)?=/ { next }
            !/^--(pidfile|debug|daemon|user|uid|gid|hostlist-auto[a-z-]*)(=|$)|\/|\.\./' \
        | tr '\n' ' ' | sed 's# $##'
}
# Аргументы из .zapret-args (непустой, без #-комментов) либо DEFAULT_ARGS.
desync_args() {
    if [ -s "$ARGS_FILE" ]; then
        a=$(grep -vE '^[[:space:]]*#' "$ARGS_FILE" 2>/dev/null | tr '\n' ' ')
        a=$(strip_sani "$a")
        [ -n "$a" ] && { echo "$a"; return; }
    fi
    echo "$DEFAULT_ARGS"
}
# Подставить пути фейков вместо токенов @tls/@quic (перед запуском nfqws).
resolve_args() { printf '%s' "$1" | sed "s#@tls#$ZT_FAKE_TLS#g; s#@quic#$ZT_FAKE_QUIC#g"; }

# ---- ресурсы (фейки + ipset) -------------------------------------------------
ensure_fakes() {
    [ -s "$ZT_FAKE_TLS" ]  || printf '%s' "$TLS_B64"  | base64 -d > "$ZT_FAKE_TLS"  2>/dev/null
    [ -s "$ZT_FAKE_QUIC" ] || printf '%s' "$QUIC_B64" | base64 -d > "$ZT_FAKE_QUIC" 2>/dev/null
    zt_fake_misplaced_drop
}
# The 1.3.0-dev.8 test build (20.10.2026) wrote the QUIC fake at the DoQ/DoH3 program's path (the name clash above): integrity read
# «расходится», and on a drive without permission bits (exFAT) the 1200 bytes passed for an installed program — DoQ would start
# them. A file there whose bytes ARE our fake is never the program ⇒ removed; the program's own bytes never match (size first).
zt_fake_misplaced_drop() {
    _zfm=$(bin_path quic-dns-proxy)
    [ -f "$_zfm" ] && [ -s "$ZT_FAKE_QUIC" ] || return 0
    [ "$(wc -c < "$_zfm")" = "$(wc -c < "$ZT_FAKE_QUIC")" ] || return 0
    [ "$(md5sum < "$_zfm" | cut -d' ' -f1)" = "$(md5sum < "$ZT_FAKE_QUIC" | cut -d' ' -f1)" ] || return 0
    rm -f "$_zfm" 2>/dev/null
    # Said only once it is gone, and NOT as a «[zapret] » line: apply-bypass.sh desync-add-ip takes the engine's last such line as
    # its refusal reason, and a later step failing without words of its own would have read «снят фейк QUIC…» (review s.151 L2).
    [ -e "$_zfm" ] || echo "zapret: снят фейк QUIC, записанный тестовой сборкой на место программы DoQ и DoH3: $_zfm" >&2
    return 0
}
# Создаём ОБА пула всегда, даже когда CIDR-пул пуст/выключен: правило `-m set --match-set` не
# вставляется, если сета нет, а порядок «кто первый — zapret или менеджер источников» не задан.
# Пустой ipset ничего не стоит и ничего не матчит. Параметры CIDR-пула СОВПАДАЮТ с apply_ipset
# (hashsize 4096) — тот заливается через `ipset swap`, а swap требует одинакового типа набора.
ensure_set() {
    ipset list -n 2>/dev/null | grep -qx "$SET" || \
        ipset create "$SET" hash:net family inet hashsize 1024 maxelem 1000000
    ipset list -n 2>/dev/null | grep -qx "$SET_CIDR" || \
        ipset create "$SET_CIDR" hash:net family inet hashsize 4096 maxelem 1000000
    # Свой доменный пул: параметры СОВПАДАЮТ с ensure_dom_set в lists-update.sh (кто первый создал —
    # тот и создал; наборы наполняет dnsmasq, swap'а тут нет, но тип обязан быть один и тот же).
    ipset list -n 2>/dev/null | grep -qx "$SET_DOM" || \
        ipset create "$SET_DOM" hash:net family inet hashsize 1024 maxelem 1000000
    # Гео-пул: параметры СОВПАДАЮТ с ensure_set/fill_set в geo.sh (hashsize 4096) — тот заливает
    # набор через `ipset swap`, а swap требует одинакового типа. Создаём и мы: правило `-m set` не
    # вставится, если сета нет, а кто первым дойдёт (zapret или гео) — не задано.
    ipset list -n 2>/dev/null | grep -qx "$SET_GEO" || \
        ipset create "$SET_GEO" hash:net family inet hashsize 4096 maxelem 1000000
}

# Сводка «сколько адресов в каком пуле» — для лога и status. Печатать список категорий, как раньше,
# больше нечего: состав задают гео-реестр и менеджер источников, каждый со своим экраном.
pool_summary() {
    _ps=""
    for _zs in $ZAPRET_SETS; do
        _pn=$(ipset list "$_zs" 2>/dev/null | grep -c '^[0-9]'); case "$_pn" in ''|*[!0-9]*) _pn=0 ;; esac
        _ps="$_ps $_zs=$_pn"
    done
    printf '%s' "${_ps# }"
}

# ---- dnsmasq-сниппет (домены → zapret_set) ----------------------------------
# ГРАБЛЯ (поймана 2026-07-25 на железе): стоковый init.d dnsmasq копирует /etc/dnsmasq.d → /tmp/dnsmasq.d
# АДДИТИВНО, без чистки, а читает dnsmasq ЖИВОЙ /tmp. Значит запись в /etc доезжает (рестарт копирует),
# а вот УДАЛЕНИЕ только из /etc — нет: копия в /tmp переживает выключение, и домены продолжают литься в
# zapret_set (после `off` сет так и стоял на 358 адресах). Ровно та же грабля, что у adblock-конфа.
# Лечение: пишем и сносим ОБЕ копии — /etc (переживает рестарт init'а) и /tmp (та, что реально читается).
# Своего сниппета у zapret БОЛЬШЕ НЕТ (домены «в десинк» пишет geo.sh в свой 11-geo.conf). Удаление
# осталось и зовётся на КАЖДОМ apply: у обновлённых установок в /etc и /tmp лежит старый 04-zapret.conf
# со вшитой четвёркой — не снеся его, dnsmasq продолжал бы лить те домены в zapret_set вечно.
del_dnsmasq() {
    [ -f "$DNSMASQ_SNIPPET" ] || [ -f "$DNSMASQ_LIVE" ] || return 0
    rm -f "$DNSMASQ_SNIPPET" "$DNSMASQ_LIVE"
    # Через агрегатор: снятый файл мог участвовать в склейке — её надо пересобрать, иначе в
    # агрегате остались бы наборы уже несуществующего правила (протухшая склейка перебивает
    # источники, то есть хуже её отсутствия). Нет агрегатора → прежний путь.
    sh "$ENODIA_DIR/dns-merge.sh" reload 2>/dev/null \
        || /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null
}

# ---- DNS (прямой, без туннеля) — ТОЛЬКО когда zapret = активный транспорт -----------
# Зеркало set_direct_dns из transport-byedpi.sh. Туннеля нет → dnsmasq должен резолвить через
# ПУБЛИЧНЫЙ upstream, а не «server=VPN_DNS dev awg0» (это и есть DNS-SPOF: при мёртвом туннеле
# не резолвится НИЧЕГО). Плюс RETURN для самих резолверов в OUTPUT/PREROUTING: их IP часто ∈
# iplist_set → иначе апстрим dnsmasq метился бы в table 1000 (хоть она и пуста без несущей —
# держим симметрию с byedpi и страхуемся от залипшего маршрута).
dns_direct_rules() { dns_direct_return_rules "$1" "$DNS1" "$DNS2"; }
# The direct upstream of `down` — through «Шифрованный DNS» when it is on, as every DNS setter (C146; the same bare put in ByeDPI's
# `down` resolved a fall into direct mode in the clear, AX3600 30.10.2026).
set_dnsmasq_direct() {
    if doh_apply_dns direct; then return 0; else [ "$?" = 1 ] || return 1; fi
    dns_upstream_put "$DNS1" "$DNS2"
}
set_direct_dns() {
    dns_direct_return "$DNS1" "$DNS2"
}

# ---- iptables-правила (идемпотентно) ----------------------------------------
# АНТИ-ПЕТЛЯ (общая для транспорта и слотов): реинъекты nfqws штампуются меткой 0x40000000,
# их dst часто ∈ iplist_set → mark-core OUTPUT иначе увёл бы их в туннель → EPERM (rawsend).
# RETURN выводит реинъекты мимо маркировки. Нужна ВСЕГДА, пока жив nfqws (любой потребитель).
nfq_antiloop() {   # add|del
    if [ "$1" = del ]; then
        while iptables -t mangle -D OUTPUT -m mark --mark "$MARKM" -j RETURN 2>/dev/null; do :; done
    else
        iptables -t mangle -C OUTPUT -m mark --mark "$MARKM" -j RETURN 2>/dev/null || \
            iptables -t mangle -I OUTPUT 1 -m mark --mark "$MARKM" -j RETURN
    fi
}
# --- цепочка ПУЛОВ десинка (ENODIA_ZAPRET) --------------------------------------
# ЗАЧЕМ ОТДЕЛЬНАЯ ЦЕПОЧКА (ревью 04.08.2026). ACCEPT'ы пулов жили прямо в mangle PREROUTING на
# позиции 1 — мимо ensure_prerouting_order из apply-bypass.sh, объявленного ЕДИНСТВЕННЫМ владельцем
# порядка. Итог: приоритет «пул десинка против правил устройства» решал тот, кто отработал
# ПОСЛЕДНИМ (мы или переигрыш цепочек), то есть был лотереей. Теперь правила лежат в своей цепочке,
# а её место назначает владелец — в самом низу, ПОД правилами конкретного устройства (порты/адреса/
# keep/мимо VPN/целиком в VPN), но ВЫШЕ базовой маркировки mark-core, ради чего ACCEPT и нужен.
# Владельцы разные и каждый у себя: что десинкать — мы, где это стоит — apply-bypass.
ZCHAIN=ENODIA_ZAPRET
APPLY_SH="$ENODIA_DIR/apply-bypass.sh"
zt_chain_ensure() {
    iptables -t mangle -L "$ZCHAIN" -n >/dev/null 2>&1 || iptables -t mangle -N "$ZCHAIN" || return 1
    sh "$APPLY_SH" order "$ZCHAIN" >/dev/null
}
# Пустая цепочка = снять jump и удалить: у того, кто десинком не пользуется, набор правил
# остаётся БАЙТ-В-БАЙТ прежним (тот же приём, что у rebuild_ports/rebuild_keep в apply-bypass).
zt_chain_gc() {
    iptables -t mangle -L "$ZCHAIN" -n >/dev/null 2>&1 || return 0
    _zc=$(iptables -t mangle -S "$ZCHAIN" 2>/dev/null | grep -c '^-A')
    case "$_zc" in ''|*[!0-9]*) _zc=0 ;; esac   # busybox: grep -c при нуле даёт код 1
    [ "$_zc" -gt 0 ] && return 0
    iptables -t mangle -D PREROUTING -j "$ZCHAIN" 2>/dev/null
    iptables -t mangle -X "$ZCHAIN" 2>/dev/null
    return 0
}
# УМЕЕТ ЛИ ЭТА СБОРКА iptables ВООБЩЕ NFQUEUE. Без ответа на этот вопрос zapret рапортует успех
# на роутере, где десинка физически быть не может: замерено на AX3600 (ядро 4.4.60, iptables
# 1.6.2) — `/usr/lib/iptables/` НЕ содержит `libxt_NFQUEUE.so`, каждая постановка правила даёт
# «unknown option "--queue-num"», а `transport.sh switch zapret` при этом снял AmneziaWG, написал
# «десинк ВКЛ», записал .transport=zapret и вернул rc=0. В панели — «Zapret активен», по факту:
# NFQUEUE-правил ноль, nfqws даже не запущен, VPN снят. Хуже мёртвого десинка только мёртвый
# десинк, который считает себя живым.
# Проба — В СВОЕЙ временной цепочке (не в боевых): так неудачная попытка ничего не задевает, а
# удачная не оставляет следа. Результат кэшируем на /tmp: за прогон нас зовут многократно, а
# ответ меняется только с прошивкой.
NFQ_CAP=/tmp/.enodia-zapret-nfq-cap
NFQ_PLATFORM="$ENODIA_DIR/nfq-platform.sh"
# One platform owner serves transport, slots and whole-device desync; native kernels need no package.
nfq_platform() { [ ! -f "$NFQ_PLATFORM" ] || sh "$NFQ_PLATFORM" "$@"; }
# «Installed» = the binary and the platform's `ready` (native kernel: nothing needed; else the kernel package's cache, or the
# person's intent and the bundle to rebuild it from — a move to a drive loses the cache, not the intent). One light call: the
# status poll asks this every 10 s.
nfq_installed() {
    [ -x "$NFQWS" ] || return 1
    [ ! -f "$NFQ_PLATFORM" ] || sh "$NFQ_PLATFORM" ready
}
# `prepare` rebuilds a lost cache itself when the intent is there (nfq-platform.sh km_prepare).
nfq_prepare() { nfq_supported && nfq_installed && nfq_platform prepare; }
# Every queue a brick wires is followed by this: where vendor ECM takes a wired client's flow before its ClientHello (BE7000), the
# platform holds the first packets of every flow on the slow path; it gives that back at `release`, by the fact of no queue of ours.
# AFTER the rule (the platform's race note). A refusal keeps the wiring — Wi-Fi clients get their desync — and stays SILENT here:
# callers show the engine's LAST line as the cause of a later refusal (apply-bypass), and this one would name the wrong cause. The
# watchdog's `ecm-sync` raises it on its next tick and logs that; `zapret.sh status` shows the knob.
nfq_ecm_hold() { nfq_platform ecm-hold >/dev/null 2>&1 || :; }
nfq_supported() {
    if [ -f "$NFQ_PLATFORM" ] && sh "$NFQ_PLATFORM" supported >/dev/null 2>&1; then return 0; fi
    [ -f "$NFQ_CAP" ] && { [ "$(cat "$NFQ_CAP" 2>/dev/null)" = 1 ]; return $?; }
    # `-w` ОБЯЗАТЕЛЕН и на пробе: спрашивают нас из CGI панели и из тика сторожа, а в это же время
    # apply-bypass/geo/mark-core держат xtables-лок.
    iptables -t mangle -N ENODIA_NFQ_PROBE 2>/dev/null
    iptables -t mangle -A ENODIA_NFQ_PROBE -j NFQUEUE --queue-num "$QNUM" --queue-bypass 2>/dev/null
    _nfqrc=$?
    iptables -t mangle -F ENODIA_NFQ_PROBE 2>/dev/null
    iptables -t mangle -X ENODIA_NFQ_PROBE 2>/dev/null
    # ЗАПОМИНАЕМ ТОЛЬКО ОДНОЗНАЧНЫЙ ОТВЕТ. Замерено 15.08.2026 на обоих роутерах (iptables 1.6.2):
    # 0 = правило встало (умеет), 2 = «unknown option "--queue-num"» (не умеет). ЛЮБОЙ другой код —
    # это не ответ про NFQUEUE, а сбой вызова: 4 = занят xtables-лок. Записав его, мы заперли бы
    # РАБОЧИЙ роутер в «десинк здесь невозможен» до ребута — транспорт исчезает из списка, кнопка
    # в панели гаснет, `up` отказывает, и всё это из-за секундной гонки за локом. Тот же принцип,
    # что у `ipt_check` в стороже: код ≠ 0/1 = «не смог проверить», а не «нельзя».
    case "$_nfqrc" in
        0) echo 1 > "$NFQ_CAP" 2>/dev/null; return 0 ;;
        2) echo 0 > "$NFQ_CAP" 2>/dev/null; return 1 ;;
        *) log "nfq-проба: iptables дал код $_nfqrc (лок занят/сбой вызова) — НЕ сужу, ответ не кэширую"
           return 0 ;;
    esac
}
# ACCEPT (мимо туннеля) + scoped NFQUEUE (десинк хэндшейка) для ОДНОГО сета. Общий кирпич:
# зовёт транспорт (SET=zapret_set) и zapret-СЛОТ (grp_vpn_sN/geo_vpn_sN — десинк рядом с VPN).
# ACCEPT в ENODIA_ZAPRET (выше базовой маркировки mark-core) → сайты сета идут ПРЯМО, даже
# если их IP ∈ iplist_set (иначе ушли бы в туннель, а не в десинк). Идемпотентно.
nfq_set_present() {
    printf '%s\n' "$1" | grep -qE -- "--match-set $2 dst .* -j NFQUEUE .*--queue-num $QNUM( |$)"
}

nfq_set_rules() (   # <set> <add|del|check>
    _ns_set=$1; _ns_op=$2
    if [ "$_ns_op" = del ]; then
        _ns_sets=$(ipset list -n) || exit 1
        printf '%s\n' "$_ns_sets" | grep -qxF "$_ns_set" || exit 0
        _ns_queues=$(iptables -t mangle -S POSTROUTING) || exit 1
    fi
    case "$_ns_op" in
        add|del)
            ipt_delete_all mangle PREROUTING -m set --match-set "$_ns_set" dst -j ACCEPT || exit 1
            nfq_platform wire-set "$_ns_set" "$_ns_op" || exit 1 ;;
        check)
            ipt_have mangle PREROUTING -j "$ZCHAIN" || exit 1 ;;   # the platform's side — nfq_sets_wired
    esac
    set -- "$ZCHAIN" -m set --match-set "$_ns_set" dst -j ACCEPT
    case "$_ns_op" in
        add)
            iptables -t mangle -C "$@" 2>/dev/null || iptables -t mangle -A "$@" || exit 1 ;;
        del) ipt_delete_all mangle "$@" || exit 1 ;;
        check) ipt_have mangle "$@" || exit 1 ;;
    esac
    _ns_rc=0
    for proto in tcp udp; do
        set -- POSTROUTING -p "$proto" --dport 443 -m set --match-set "$_ns_set" dst $CB -m mark ! --mark "$MARKM" -j NFQUEUE --queue-num "$QNUM" --queue-bypass
        case "$_ns_op" in
            add) iptables -t mangle -C "$@" 2>/dev/null || iptables -t mangle -I "$@" || _ns_rc=1 ;;
            del) ! nfq_set_present "$_ns_queues" "$_ns_set" || ipt_delete_all mangle "$@" || exit 1 ;;
            check) ipt_have mangle "$@" || exit 1 ;;
        esac
    done
    case "$_ns_op" in
        # Rewire may keep a partially installed pair. Its live queue still needs the ECM delay.
        add) nfq_ecm_hold; exit "$_ns_rc" ;;
        del) zt_chain_gc ;;
    esac
)
# <set…> — every one is wired, here and in the platform. The watchdog asks it for each Zapret exit on every tick: one question to
# the platform and one read of the table for all of them; a row spelled otherwise is asked of the kernel (ipt_have).
nfq_sets_wired() (
    nfq_platform set-wired "$@" || exit 1
    IPT_LOOK=1; ipt_snap mangle || :
    for _nw_set do nfq_set_rules "$_nw_set" check || exit 1; done
)
# ---- ДЕСИНК ПО ИСТОЧНИКУ («устройство целиком в десинк») ----------------------
# ЗАЧЕМ ОТДЕЛЬНЫЙ КИРПИЧ. Всё выше матчит по адресу НАЗНАЧЕНИЯ (ipset), а значит работает только
# для клиентов НАШЕГО dnsmasq: доменные пулы наполняются по ответам резолвера, и приставка/ТВ со
# своим DoH в них не попадает НИКОГДА (грабля «правило по доменам = правило для ЧАСТИ устройств»).
# Правило по ИСТОЧНИКУ от DNS не зависит вовсе — это единственный способ дать десинк такому
# устройству. Оно же закрывает «направить устройство целиком в zapret-выход»: марки у zapret нет,
# и до 08.2026 движок такое назначение честно отклонял (правило было бы вечно мёртвым).
#
# ЧТО СТАВИМ. Только POSTROUTING-NFQUEUE: «идти напрямую» устройству обеспечивает ACCEPT в
# VPN_EXCLUDE, который ставит apply-bypass (владелец порядка цепочек — он, своих `-I PREROUTING`
# мы не заводим). Без прямого пути десинк был бы вреден: nfqws резал бы пакеты УЖЕ ВНУТРИ
# туннеля (та же грабля, из-за которой пробу десинка меряют клиентским путём, а не с роутера).
#
# ГРАНИЦА ЧЕСТНО. Десинкуется рукопожатие 443 (TCP+QUIC), как и у всех прочих потребителей: connbytes
# 1:8 ловит ClientHello до offload-акселерации. «Целиком» здесь = «весь трафик устройства идёт
# напрямую, а его TLS/QUIC-рукопожатия проходят через nfqws», а не «каждый его пакет через nfqws».
# «Before acceleration» is not true of every ECM: BE7000's takes a WIRED client's flow before its ClientHello — nfq_ecm_hold.
nfq_src_rules() {   # <ip> <add|del|check>
    _si="$1"
    if [ "$2" = check ]; then
        nfq_platform source-wired "$_si" || return 1
        for proto in tcp udp; do
            iptables -t mangle -C POSTROUTING -s "$_si" -p "$proto" --dport 443 $CB -m mark ! --mark "$MARKM" -j NFQUEUE --queue-num "$QNUM" --queue-bypass 2>/dev/null || return 1
        done
        return 0
    fi
    nfq_platform wire-src "$_si" "$2" || return 1
    if [ "$2" = del ]; then
        command -v ipt_device_queue_specs >/dev/null 2>&1 || return 1
        _src_rules=$(iptables -t mangle -S POSTROUTING) || return 1
        while IFS= read -r _spec; do
            [ -n "$_spec" ] || continue
            (set -f; iptables -t mangle -D ${_spec#-A }) || return 1
        done <<EOF
$(printf '%s\n' "$_src_rules" | ipt_device_queue_specs | awk -v ip="${_si%/32}" '$4==ip || $4==ip "/32"')
EOF
    else
        for proto in tcp udp; do
            iptables -t mangle -C POSTROUTING -s "$_si" -p $proto --dport 443 $CB -m mark ! --mark "$MARKM" -j NFQUEUE --queue-num "$QNUM" --queue-bypass 2>/dev/null || \
                iptables -t mangle -I POSTROUTING 1 -s "$_si" -p $proto --dport 443 $CB -m mark ! --mark "$MARKM" -j NFQUEUE --queue-num "$QNUM" --queue-bypass || {
                    nfq_src_rules "$_si" del
                    return 1
                }
        done
        nfq_ecm_hold
    fi
}
# Правила ТРАНСПОРТА (весь дом через десинк) — на ВСЕ пулы сразу (категории + CIDR + свои домены,
# см. ZAPRET_SETS).
# Анти-петлю снимает НЕ здесь, а teardown под гардом (её может держать активный zapret-СЛОТ рядом
# с VPN — тогда nfqws/анти-петля живут).
zt_pool_rules() {
    { iptables -t mangle -S; iptables -t raw -S; } 2>/dev/null | awk -v pools="$ZAPRET_SETS" -v chain="$ZCHAIN" -v mark="$MARKM" '
        BEGIN { n=split(pools,p," "); for (i=1;i<=n;i++) pool[p[i]]=1 }
        $1!="-A" { next }
        $2=="PREROUTING" || $2==chain || ($2=="OUTPUT" && $NF=="RETURN" && index($0,"--mark " mark " ")) { print; next }
        { for (i=3;i<NF;i++) if ($i=="--match-set" && ($(i+1) in pool)) { print; break } }'
}
zt_pool_failed() {
    [ "$_zra_before" = "$(zt_pool_rules)" ] || ct_flush
    return 1
}
rules_add() {
    _zra_before=$(zt_pool_rules)
    zt_chain_ensure || { zt_pool_failed; return; }
    for _zs in $ZAPRET_SETS; do
        nfq_set_rules "$_zs" add || { zt_pool_failed; return; }
    done
    nfq_antiloop add || zt_pool_failed
}
rules_del() { for _zs in $ZAPRET_SETS; do nfq_set_rules "$_zs" del || return 1; done; }

# ---- демон nfqws ------------------------------------------------------------
zt_daemon_holder_live() {
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    if command -v pid_runs >/dev/null 2>&1; then
        pid_runs "$1" 'zapret\.sh'
    else
        tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE 'zapret\.sh'
    fi
}
zt_daemon_lock_live() {
    [ -d "$NFQ_DAEMON_LOCK" ] && zt_daemon_holder_live "$(cat "$NFQ_DAEMON_LOCK/pid" 2>/dev/null)"
}
zt_daemon_reclaim_drop() {
    rmdir "$_zdl_reclaim/$_zdl_holder" 2>/dev/null && rmdir "$_zdl_reclaim" 2>/dev/null
}
zt_daemon_reclaim_take() {
    # Publish the reclaim owner as a PID-named directory. A late cleaner can only
    # rmdir an empty mutex, and cannot remove another holder's PID marker.
    if ! mkdir "$_zdl_reclaim" 2>/dev/null; then
        [ ! -L "$_zdl_reclaim" ] || return 1
        for _zdr_owner in "$_zdl_reclaim"/[1-9]*; do
            if [ -d "$_zdr_owner" ] && ! zt_daemon_holder_live "${_zdr_owner##*/}"; then
                rmdir "$_zdr_owner" 2>/dev/null || :
            fi
        done
        [ "$_zdl_try" -ge 2 ] && rmdir "$_zdl_reclaim" 2>/dev/null &&
            mkdir "$_zdl_reclaim" 2>/dev/null || return 1
    fi
    mkdir "$_zdl_reclaim/$_zdl_holder" 2>/dev/null || return 1
    # The empty directory could have been reclaimed before this PID was published.
    set -- "$_zdl_reclaim"/*
    [ "$#" = 1 ] && [ "$1" = "$_zdl_reclaim/$_zdl_holder" ] && return 0
    zt_daemon_reclaim_drop
    return 1
}
zt_daemon_claim() {
    # Take and publish new primary locks under the same mutex as stale removal.
    [ ! -L "$NFQ_DAEMON_LOCK" ] || return 1
    if [ -d "$NFQ_DAEMON_LOCK" ]; then
        _zdc_pid=$(cat "$NFQ_DAEMON_LOCK/pid" 2>/dev/null)
        if [ -z "$_zdc_pid" ]; then
            sleep 1
            _zdc_pid=$(cat "$NFQ_DAEMON_LOCK/pid" 2>/dev/null)
        fi
        zt_daemon_holder_live "$_zdc_pid" && return 1
        rm -f "$NFQ_DAEMON_LOCK/pid" && { [ ! -d "$NFQ_DAEMON_LOCK" ] || rmdir "$NFQ_DAEMON_LOCK"; } || return 1
    fi
    mkdir "$NFQ_DAEMON_LOCK" 2>/dev/null || return 1
    printf '%s\n' "$_zdl_holder" > "$NFQ_DAEMON_LOCK/pid"
}
zt_daemon_lock_take() {
    _zdl_try=0
    while :; do
        if ! zt_daemon_lock_live && zt_daemon_reclaim_take; then
            zt_daemon_claim
            _zdl_claim_rc=$?
            zt_daemon_reclaim_drop
            [ "$_zdl_claim_rc" = 0 ] && return 0
        fi
        [ "$_zdl_try" -lt 8 ] || return 1
        _zdl_try=$((_zdl_try+1))
        sleep 1
    done
}
zt_daemon_lock_drop() {
    [ "$(cat "$NFQ_DAEMON_LOCK/pid" 2>/dev/null)" = "$_zdl_holder" ] || return 0
    rm -f "$NFQ_DAEMON_LOCK/pid" && rmdir "$NFQ_DAEMON_LOCK" 2>/dev/null
}

nfq_daemon_run() (
    read -r _zdl_holder _zdl_stat < /proc/self/stat || return 1
    _zdl_reclaim="$NFQ_DAEMON_LOCK.reclaim"
    trap 'zt_daemon_lock_drop; zt_daemon_reclaim_drop' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    zt_daemon_lock_take || return 1
    # Source operations may enter here with source.lock held.
    "$@"
)
ensure_nfqws() { nfq_daemon_run ensure_nfqws_locked; }
ensure_nfqws_locked() { nfq_antiloop add && start_nfqws_locked; }
stop_nfqws_if_unused() { nfq_daemon_run stop_nfqws_if_unused_locked "$@"; }
stop_nfqws_if_unused_locked() {
    [ -z "${1:-}" ] || clear_slot_pkts_base_locked "$1" || return 1
    # Transport down leaves the selected transport in .transport for heal.
    if zt_transport_active && { [ "${2:-}" != teardown ] || zt_transport_wired; }; then return 0; fi
    if zt_any_slot_enabled "${1:-}" || zt_any_src_wired keep; then return 0; fi
    nfq_antiloop del && stop_nfqws_locked || return 1
    [ "${2:-}" != teardown ] || nfq_platform release
}
restart_nfqws_locked() { stop_nfqws_locked && start_nfqws_locked; }
restart_nfqws_if_live() {   # caller holds daemon.lock
    if ! zt_desync_live; then [ "${1:-}" = allow-idle ]; return; fi
    restart_nfqws_locked || return 1
    ct_flush
    return 0
}

nfq_queue_bound() {
    [ ! -r "$NFQ_QUEUE_PROC" ] || awk -v q="$QNUM" '$1==q { found=1; exit } END { exit !found }' "$NFQ_QUEUE_PROC"
}
nfq_wait_ready() {
    if ! command -v usleep >/dev/null 2>&1; then
        sleep 1
        proc_alive "$NFQ_PID" && nfq_queue_bound
        return
    fi
    _zwr=0
    until proc_alive "$NFQ_PID" && nfq_queue_bound; do
        [ "$_zwr" -lt 20 ] || return 1
        _zwr=$((_zwr+1))
        usleep 50000
    done
}
capture_slot_pkts_base() {
    if _zbc=$(read_slot_pkts); then write_slot_pkts_base "$1" "$_zbc"
    else write_slot_pkts_base "pending:$1"; fi
}

# ЗАПУСК ЧЕРЕЗ `sh -c exec`, а не напрямую бинарём. Причина: `start-stop-daemon -b` заворачивает
# stdio демона в /dev/null, поэтому $NFQ_LOG был пуст ВСЕГДА — и ветка «не перезапустился, вот лог»
# показывала пустоту ровно тогда, когда причина (отвергнутый флаг стратегии) уходила в stderr.
# `exec` заменяет sh самим nfqws, так что пид в пидфайле остаётся пидом демона, а `ps | grep nfqws`
# по-прежнему его видит. Аргументы уже прошли strip_sani (ни кавычек, ни $) ⇒ подстановка безопасна.
start_nfqws_locked() {
    if proc_alive "$NFQ_PID"; then
        nfq_queue_bound || return 1
        IFS= read -r _zns_owner 2>/dev/null < "$NFQ_PKTS_BASE" || _zns_owner=
        [ "$_zns_owner" = "$p" ] || capture_slot_pkts_base "$p"
        return
    fi
    : > "$NFQ_LOG" 2>/dev/null || true
    args=$(resolve_args "$(desync_args)")
    write_slot_pkts_base starting && rm -f "$NFQ_PID" || return 1
    _zns_launch="exec '$NFQWS' --qnum=$QNUM $args >>'$NFQ_LOG' 2>&1"
    if start-stop-daemon -S -b -m -p "$NFQ_PID" -x /bin/sh -- -c "$_zns_launch" &&
        nfq_wait_ready; then
        # Include bypassed packets in the baseline only after the queue binds.
        capture_slot_pkts_base "$p"
        return
    fi
    stop_nfqws_locked "$_zns_launch"
    return 1
}
nfq_wait_gone() {
    nfq_pid_alive "$1" "$3" || return 0
    if command -v daemon_wait_gone >/dev/null 2>&1; then
        daemon_wait_gone "$1" "$2" || ! nfq_pid_alive "$1" "$3"
        return
    fi
    _znw=0
    while nfq_pid_alive "$1" "$3"; do
        [ "$_znw" -lt "$2" ] || return 1
        _znw=$((_znw+1))
        sleep 1
    done
}
stop_nfqws_locked() {
    if proc_alive "$NFQ_PID" "${1:-}"; then
        _snp=$p
        kill "$_snp" 2>/dev/null || :
        if ! nfq_wait_gone "$_snp" 3 "${1:-}"; then
            if nfq_pid_alive "$_snp" "${1:-}"; then kill -9 "$_snp" 2>/dev/null || :; fi
            nfq_wait_gone "$_snp" 1 "${1:-}" || return 1
        fi
    fi
    rm -f "$NFQ_PID" "$NFQ_PKTS_BASE" 2>/dev/null
}

# ============================================================
# СНЯТЬ ВСЁ (off / apply при выключенном — идемпотентно для repair/boot). ГАРД: nfqws и
# анти-петлю оставляем жить, если их держит активный zapret-СЛОТ рядом с VPN (Ф1) — иначе
# выключение zapret-транспорта при живом слоте убило бы десинк слота.
teardown() {
    rules_del || return 1
    del_dnsmasq
    # Флашим ТОЛЬКО пул КАТЕГОРИЙ — он наш (его наполнял снятый выше сниппет dnsmasq). Пулы
    # менеджера источников (zapret_cidr по IP и zapret_dom со своими доменами) — чужие: у них свой
    # мастер-тумблер и свой снимок, и обнулять их на каждом выключении десинка значило бы терять
    # скачанное и качать заново при включении.
    ipset flush "$SET" 2>/dev/null || true
    stop_nfqws_if_unused "" teardown || return 1
    ct_flush
    return 0
}

cmd_apply() {
    carrier_barred && return 0
    if [ ! -f "$ON_FLAG" ]; then
        teardown
        return $?
    fi
    [ -x "$NFQWS" ] || { log "НЕТ бинаря $NFQWS — поставьте Zapret в «Роутер → Компоненты»"; return 1; }
    nfq_prepare || return 1
    ensure_fakes
    ensure_set
    del_dnsmasq          # снять легаси-сниппет вшитых категорий (см. комментарий у функции)
    migrate_cats         # разовый перенос старого выбора в гео-реестр
    rules_add || return 1
    ensure_nfqws || { zt_pool_failed; return 1; }
    ct_flush
    log "десинк ВКЛ (пулы: $(pool_summary); стратегия: $(desync_args))"
}

# rewire — идемпотентная «досборка» правил под изменившийся пул менеджера источников. Зовёт
# lists-update.sh (zapret-cidr / zapret-dom) после каждой заливки: сет мог не существовать в момент
# cmd_apply (десинк включали раньше, чем пул), и тогда правила на него не встали. Ничего не
# запускает и не гасит: десинк выключен → выходим молча, чтобы наполнение пула не «включало» zapret.
cmd_rewire() {
    ensure_set
    [ -f "$ON_FLAG" ] || return 0
    # «VPN выключен» is a state (C67): the flag a refused teardown kept (the off settler gave up) is no order to wire whole-house
    # desync after a reboot — heal's list reapply and geo builds call us, and «перезагрузите роутер» promised the rest goes away.
    [ ! -f "$ENODIA_STATE/.vpn-off" ] || return 0
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    rules_add || return 1
    ct_flush
}

# ВНУТРЕННЯЯ функция (НЕ CLI-verb): teardown + сброс ON_FLAG. Зовут cmd_t_down (релинквиш) и
# cmd_remove. Своего verb'а `off` нет умышленно: zapret теперь ТРАНСПОРТ — снимать его надо через
# оркестратор (`transport.sh down zapret` / switch на другой), иначе ON_FLAG и .transport разойдутся.
cmd_off() { teardown || return 1; rm -f "$ON_FLAG"; log "десинк ВЫКЛ (правила сняты, nfqws остановлен, набор сброшен)"; }

# ============================================================
# ТРАНСПОРТ-АДАПТЕР (zapret как 5-й транспорт; зовёт ОРКЕСТРАТОР transport.sh через plugin_for).
# Контракт up|down|health|failover — над cmd_on/cmd_off/cmd_apply + прямой DNS (туннеля нет).
# ON_FLAG здесь = «zapret несёт трафик» ⇔ .transport=zapret (их двигает switch/up/down вместе).
#
# up   — поднять несущую: ON_FLAG + apply (nfqws/правила/ipset/dnsmasq-сниппет) + ПРЯМОЙ DNS +
#        .transport=zapret. .transport дублируем (как byedpi cmd_up) — heal зовёт `up` без switch.
# down — ЧИСТЫЙ релинквиш: teardown (cmd_off) + снять DNS-RETURN + dnsmasq на прямой резолвер
#        (fail-open до подъёма следующего транспорта). НЕ решает, что поднять следом (забота switch).
# health   — жив ли nfqws (бинарь + демон). Для watchdog: 0 здоров / 1 нет.
# failover — резервов-серверов нет (десинк локальный) → САМО-ИЗЛЕЧЕНИЕ: переподнять nfqws на месте
#            (как byedpi reup), 0 при успехе → watchdog остаётся на zapret; 1 → эскалация (но
#            cmd_next zapret пуст → оркестратор уводит в прямой режим, НЕ на VPS).
cmd_t_up() {
    [ -x "$NFQWS" ] || { log "up: НЕТ бинаря $NFQWS — поставьте Zapret в «Роутер → Компоненты»"; return 1; }
    # ГАРД ДО ЛЮБОГО ДЕЙСТВИЯ: отказ обязан быть ПУСТЫМ — ни ON_FLAG, ни DNS, ни .transport, иначе
    # оркестратор уже снял прежнюю несущую, а взамен встало «активно, но не работает» (разбор в
    # шапке nfq_supported). Порядок именно такой: сначала спросить, потом ломать.
    nfq_supported || {
        log "up: сборка iptables на этом роутере не умеет NFQUEUE (нет libxt_NFQUEUE) — десинк здесь невозможен"
        log "up: остаюсь без изменений; используйте VPN-транспорт (AmneziaWG/Xray/Hysteria2) или ByeDPI"
        return 1
    }
    touch "$ON_FLAG"
    # A refused raise leaves nothing behind: the orchestrator rolls `.transport` back WITHOUT our `down`, and a flag left here made
    # the next `rewire` (every geo build, every list refresh) wire whole-house desync rules over the VPN — with no nfqws to run them.
    cmd_apply || { teardown >/dev/null 2>&1; rm -f "$ON_FLAG"; log "up: не поднялся — правила сняты, флаг снят"; return 1; }
    set_direct_dns || { cmd_off; dns_direct_rules del; return 1; }
    echo zapret > "$TRANSPORT_FLAG"
    rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
    carrier_up_mark         # грейс сторожу: демоны стартовали, но egress поднимается ещё секунды (clock-lib.sh)
    ct_flush
    log "транспорт = ZAPRET (десинк направо, БЕЗ VPS; весь трафик напрямую, категории через nfqws)"
}
cmd_t_down() {
    cmd_off || return 1      # Keep intent and DNS if the platform owner refused removal.
    dns_direct_rules del    # снять наши DNS-RETURN (следующий транспорт поставит свой DNS)
    _ztd_dns=0
    set_dnsmasq_direct || _ztd_dns=1
    rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
    log "Zapret-несущая снята (релинквиш) → прямой режим. Следующий транспорт ставит оркестратор."
    return "$_ztd_dns"
}
cmd_t_health() { [ -x "$NFQWS" ] && proc_alive "$NFQ_PID"; }
cmd_t_failover() {
    t=awg; [ -f "$TRANSPORT_FLAG" ] && t=$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')
    [ "$t" = zapret ] || { log "failover: zapret не активен → эскалация на оркестраторе"; return 1; }
    if sweep_fresh; then log "failover: идёт браузер-свип — не вмешиваюсь"; return 0; fi
    log "failover: переподнимаю nfqws на месте (резервов-серверов нет — десинк локальный)…"
    touch "$ON_FLAG"; cmd_apply >/dev/null 2>&1
    proc_alive "$NFQ_PID" && { log "failover: nfqws снова жив — остаёмся на zapret"; return 0; }
    log "failover: nfqws переподнять не удалось → эскалация на оркестраторе (прямой режим)"; return 1
}

# ============================================================
# ZAPRET-СЛОТ (десинк рядом с VPN, Ф1). В отличие от zapret-ТРАНСПОРТА (весь дом напрямую) слот
# НЕ несущая: активный транспорт остаётся VPN, а сеты слота (grp_vpn_sN/geo_vpn_sN, наполняют
# groups.sh/geo.sh) выводятся из туннеля (ACCEPT) и десинкаются nfqws. nfqws/анти-петля/фейки —
# ОБЩИЕ с транспортом (queue 212, одна стратегия .zapret-args на всех потребителей). Зовёт
# ОРКЕСТРАТОР (transport.sh slot-up/slot-down → _slot_dispatch). Контракт: 0 = сделано, 1 = сбой
# (нет бинаря/битый id). Марок/таблиц у zapret-слота НЕТ — mark-core его сеты пропускает.
zt_slot_sets() { echo "grp_vpn_s$1 geo_vpn_s$1"; }

read_slot_pkts() {
    _zpk_rules=$(iptables -t mangle -xvnL POSTROUTING 2>/dev/null) || return 1
    _zpk_sets=$(for _zpk_id in 2 3 4 5 6 7 8 9 10 11 12 13; do zt_slot_sets "$_zpk_id"; done)
    # The verbose listing prints xtables match names and "NFQUEUE num N".
    # Presence of a matching rule distinguishes a wired zero from an unwired exit.
    printf '%s\n' "$_zpk_rules" | awk -v q="$QNUM" -v sets="$_zpk_sets" '
        BEGIN {
            n=split(sets, names, /[[:space:]]+/)
            for (i=1; i<=n; i++) slot[names[i]]=int((i-1)/2)+2
            queue="[[:space:]]NFQUEUE[[:space:]]+num[[:space:]]+" q "([[:space:]]+bypass)?[[:space:]]*$"
        }
        $3=="NFQUEUE" && $1 ~ /^[0-9]+$/ {
            gsub(/\/\*[^*]*\*\//, "")
            if ($0 !~ queue) next
            for (i=10; i+2<=NF; i++) {
                if ($i=="match-set" && $(i-1)!="!" && $(i+1) in slot && $(i+2)=="dst") {
                    printf "%d:%s:%s %s\n", slot[$(i+1)], $4, $(i+1), $1
                    break
                }
            }
        }'
}

sum_slot_pkts() {
    printf '%s\n' "$1" | awk -v snapshot="$2" '
        BEGIN {
            max=9007199254740991
            n=split(snapshot, fields, /[[:space:]]+/)
            for (i=1; i<n; i+=2) base[fields[i]]=fields[i+1]+0
        }
        NF==2 {
            id=substr($1,1,index($1,":")-1)+0
            cur=$2+0
            delta=($1 in base && cur>=base[$1]) ? cur-base[$1] : cur
            pkts[id]+=delta
            if (pkts[id]>max) pkts[id]=max
        }
        END {
            for (i=2; i<=13; i++) if (i in pkts) printf "%d\t%.0f\n", i, pkts[i]
        }'
}

write_slot_pkts_base() {
    printf '%s\n' "$@" 2>/dev/null > "$NFQ_PKTS_BASE.$$" &&
        mv -f "$NFQ_PKTS_BASE.$$" "$NFQ_PKTS_BASE" 2>/dev/null && return 0
    rm -f "$NFQ_PKTS_BASE.$$" 2>/dev/null
    return 1
}

clear_slot_pkts_base_locked() {
    [ -f "$NFQ_PKTS_BASE" ] || return 0
    _zpb=$(awk -v id="$1" -v prior="${2:-}" '
        BEGIN {
            n=split(prior, fields, /[[:space:]]+/)
            for (i=1; i<n; i+=2) kept[fields[i]]=1
        }
        NR==1 || $1 !~ ("^" id "(:|$)") || $1 in kept
    ' 2>/dev/null < "$NFQ_PKTS_BASE") || return 1
    [ -z "$_zpb" ] || write_slot_pkts_base "$_zpb"
}
prune_reset_slot_pkts_base() {
    printf '%s\n' "$2" | awk -v current="$1" '
        BEGIN {
            n=split(current, fields, /[[:space:]]+/)
            for (i=1; i<n; i+=2) live[fields[i]]=fields[i+1]+0
        }
        NF==2 && (!($1 in live) || live[$1] >= $2+0)'
}

cmd_slot_pkts() {
    # With queue bypass, the kernel counts matches even with no daemon listening.
    proc_alive "$NFQ_PID" || return 0
    slot_pkts_for_daemon "$p"
}

slot_pkts_for_daemon() {
    _zpk_base=
    _zpk_recover=0
    if [ -f "$NFQ_PKTS_BASE" ]; then
        {
            IFS= read -r _zpk_owner || return 0
            case "$_zpk_owner" in
                starting)
                    if [ "$#" = 1 ] && zt_daemon_lock_live; then return 0; fi
                    _zpk_recover=1 ;;
                pending|pending:*) _zpk_recover=1 ;;
                "$1")
                    _zpk_base=$(cat) || return 1
                    # An aggregate baseline from an older script cannot identify surviving rules.
                    case "$_zpk_base" in [2-9][[:space:]]*|1[0-3][[:space:]]*) _zpk_recover=1 ;; esac ;;
                *) return 0 ;;
            esac
        } 2>/dev/null < "$NFQ_PKTS_BASE" || return 0
    fi
    if [ "$_zpk_recover" = 1 ] && [ "$#" = 1 ]; then
        nfq_daemon_run slot_pkts_for_daemon "$1" recover
        return $?
    fi
    _zpk_current=$(read_slot_pkts) || return 1
    proc_alive "$NFQ_PID" && [ "$p" = "$1" ] && nfq_queue_bound || return 0
    if [ "$_zpk_recover" = 1 ]; then
        write_slot_pkts_base "$1" "$_zpk_current" || return 1
        _zpk_base=$_zpk_current
    elif [ -n "$_zpk_base" ]; then
        _zpk_kept=$_zpk_base
        # Preserve the reset we observed before locking, even if packets have
        # since caught up. A changed baseline belongs to a newer snapshot.
        if [ "$#" = 3 ] && [ "$_zpk_base" = "$2" ]; then _zpk_kept=$3; fi
        _zpk_trimmed=$(prune_reset_slot_pkts_base "$_zpk_current" "$_zpk_kept") || return 1
        if [ "$_zpk_trimmed" != "$_zpk_base" ]; then
            if [ "$#" = 1 ]; then
                nfq_daemon_run slot_pkts_for_daemon "$1" "$_zpk_base" "$_zpk_trimmed"
                return
            fi
            write_slot_pkts_base "$1" "$_zpk_trimmed" || return 1
            _zpk_base=$_zpk_trimmed
        fi
    fi
    sum_slot_pkts "$_zpk_current" "$_zpk_base"
}

cmd_slot_health() {
    case "$1" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
    proc_alive "$NFQ_PID" || return 1
    nfq_sets_wired $(zt_slot_sets "$1")
}

slot_health_report() {
    if ! proc_alive "$NFQ_PID"; then for _zhr_id do printf '%s 1\n' "$_zhr_id"; done; return; fi
    command -v ipt_report_input >/dev/null && ipt_report_input mangle || return 3
    _zhr_sets=; _zhr_raw=
    for _zhr_id do _zhr_sets="$_zhr_sets grp_vpn_s$_zhr_id geo_vpn_s$_zhr_id"; done
    if [ -f "$NFQ_PLATFORM" ]; then _zhr_raw=$(nfq_platform set-wired-list $_zhr_sets) || return 3; fi
    for _zhr_id do
        _zhr_rc=0
        for _zhr_set in "grp_vpn_s$_zhr_id" "geo_vpn_s$_zhr_id"; do
            if [ -f "$NFQ_PLATFORM" ]; then
                case "
$_zhr_raw
" in *"
$_zhr_set 0
"*) ;; *"
$_zhr_set 1
"*) _zhr_rc=1; break ;; *) _zhr_rc=3; break ;; esac
            fi
            nfq_set_rules "$_zhr_set" check || { _zhr_rc=1; break; }
        done
        printf '%s %s\n' "$_zhr_id" "$_zhr_rc"
    done
}

cmd_slot_off_clean() {
    _zoc_rules=$(iptables -t mangle -S POSTROUTING 2>/dev/null) || return 1
    for _zoc_id in 2 3 4 5 6 7 8 9 10 11 12 13; do
        slot_admitted "$_zoc_id" zapret && continue
        for _zoc_set in $(zt_slot_sets "$_zoc_id"); do
            nfq_set_present "$_zoc_rules" "$_zoc_set" && return 1
        done
    done
    return 0
}
# СЕТ СЛОТА СОЗДАЁМ САМИ, ЕСЛИ ЕГО ЕЩЁ НЕТ. У zapret-ТРАНСПОРТА эта развилка решена давно
# (`ensure_set` создаёт свои наборы пустыми — пустой ipset ничего не стоит, «кто первый создал»
# не задано), а у СЛОТА её не было, и цена оказалась высокой: `slots.sh::slot_activate` зовёт
# `slot-up` ДО `rebind_owners`, поэтому в момент включения выхода наборов ещё нет — их создают
# groups.sh и geo.sh позже, а гео вообще фоном. Пропуская несуществующий набор, мы не ставили
# правил вовсе, и переиграть было некому (сторож zapret-слоты пропускает НАМЕРЕННО: несущей у
# них нет; `slots-up` бежит только на буте и в `vpn-toggle repair`). Симптом с железа: «создал
# выход → привязал категорию → не работает до ребута» (разбор 07.09.2026).
# ПАРАМЕТРЫ ОБЯЗАНЫ СОВПАДАТЬ С ВЛАДЕЛЬЦАМИ набора: наполнение идёт через `ipset swap` с
# временным набором того же имени, а swap наборов разного типа ядро отвергает — и наполнение
# молча не доехало бы. groups.sh: hashsize 1024 maxelem 65536; geo.sh: 4096 / 1000000.
zt_ensure_slot_set() {
    ipset list -n 2>/dev/null | grep -qx "$1" && return 0
    case "$1" in
        geo_vpn_s*) ipset create "$1" hash:net hashsize 4096 maxelem 1000000 2>/dev/null ;;
        *)          ipset create "$1" hash:net hashsize 1024 maxelem 65536   2>/dev/null ;;
    esac
}
cmd_slot_up() {   # <id> <config-игнор> — поднять zapret-десинк для сетов слота
    _id="$1"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "slot-up: битый id '$_id'"; return 1 ;; esac
    [ -x "$NFQWS" ] || { log "slot-up: НЕТ бинаря $NFQWS — установите (панель «Zapret»)"; return 1; }
    # …и БИНАРЯ МАЛО — второй признак обязателен здесь ровно так же, как в cmd_t_up: nfqws едет
    # бутстрапом, поэтому на ядре без NFQUEUE (AX3600, 4.4) файл на месте, а очереди нет. Замерено
    # на импорте бэкапа 17.08: слот «zapret» приехал включённым, гард пропустил по `-x`, демон
    # поднялся и тут же умер (`nfq_unbind_pf(): Invalid argument`). Отказ ДО любого действия.
    nfq_supported || {
        log "slot-up: сборка iptables на этом роутере не умеет NFQUEUE (нет libxt_NFQUEUE) — выход-десинк здесь невозможен"
        log "slot-up: ничего не меняю; обход без VPS на этом железе даёт ByeDPI"
        return 1
    }
    nfq_prepare || return 1
    ensure_fakes
    # ПРАВИЛА СТАВИМ ВСЕГДА, а наборы при необходимости создаём пустыми (см. zt_ensure_slot_set).
    # Прежняя логика «есть набор — ставим, нет — пропускаем» выглядела бережной, а на деле давала
    # ЕДИНСТВЕННЫЙ исход «выход включён, правил нет»: в момент включения наборов ещё не бывает
    # никогда. Пустой набор ничего не заворачивает — правило на нём столь же безвредно, сколько
    # и бесполезно, ровно до первой привязки; зато привязка начинает работать САМА, без ребута.
    nfq_daemon_run slot_up_rules_locked "$_id"
    _zpu_rc=$?
    if [ "$_zpu_rc" != 0 ]; then
        [ "$_zpu_rc" != 2 ] || cmd_slot_down "$_id" >/dev/null 2>&1
        return 1
    fi
    if command -v ct_flush_slot >/dev/null 2>&1; then ct_flush_slot "$_id" origin; fi
    log "слот №$_id: zapret-десинк рядом с VPN (сеты grp_vpn_s$_id/geo_vpn_s$_id; стратегия: $(desync_args))"
    log "слот №$_id: правила стоят заранее — пока наборы пусты, десинк ничего не заворачивает и включится сам при первой привязке группы или гео-категории"
    return 0
}
slot_up_rules_locked() {
    zt_chain_ensure || return 1
    # Remember each surviving TCP/UDP rule before add can recreate its partner.
    _zpu_known=0
    if [ -s "$NFQ_PKTS_BASE" ] && _zpu_prior=$(read_slot_pkts); then _zpu_known=1; fi
    for _s in $(zt_slot_sets "$1"); do
        zt_ensure_slot_set "$_s"
        # СУДИМ ПО ФАКТУ, а не по коду create: набор мог не создаться (нет прав, занято чужим
        # типом). Правило на несуществующий сет iptables отвергает — и молча, потому что stderr
        # тут глушится: получилось бы ровно то, что чиним, только без следов в логе.
        if ! ipset list -n 2>/dev/null | grep -qx "$_s"; then
            log "слот №$1: набор $_s не создан — правило не ставлю (десинк этого набора не заработает)"
            return 2
        fi
        # A refused step undoes the sets already wired: their ACCEPT would take the group past the tunnel with nothing to desync it.
        nfq_set_rules "$_s" add || return 2
    done
    [ "$_zpu_known" = 0 ] || clear_slot_pkts_base_locked "$1" "$_zpu_prior" || return 2
    ensure_nfqws_locked || return 2
}
cmd_slot_down() {   # <id> — снять zapret-десинк слота
    _id="$1"
    case "$_id" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
    for _s in $(zt_slot_sets "$_id"); do nfq_set_rules "$_s" del || return 1; done
    stop_nfqws_if_unused "$_id" || return 1
    if command -v ct_flush_slot >/dev/null 2>&1; then ct_flush_slot "$_id" origin; fi
    log "слот №$_id: zapret-десинк снят"
    nfq_platform release
    return 0
}

# ============================================================
# УСТРОЙСТВО ЦЕЛИКОМ В ДЕСИНК (правила по ИСТОЧНИКУ). ТРЕТИЙ потребитель общего nfqws — наравне
# с транспортом и доп-выходами. Список устройств ведёт apply-bypass.sh (режим устройства, файл
# .desync-ips, он же ставит ACCEPT «идти напрямую»); здесь — ТОЛЬКО проводка NFQUEUE и жизненный
# цикл демона. Два владельца, каждый у себя: ровно как VPN_DEV (реестр у groups.sh, цепочка у
# apply-bypass) — иначе один и тот же список парсили бы двое.
# Контракт: 0 = сделано, 1 = нельзя (нет бинаря / битый IP) — вызывающий обязан честно отказать
# человеку, а не молча записать режим, которого на роутере нет.
# A raw-only selector is an orphan only outside a source transaction. Serialize complete
# wiring with reconciliation/removal; mangle then publishes ownership before src-wire returns.
zt_source_run() (
    # $$ identifies the wrapper in this subshell. Register the teardown writer before it can modify state.
    if [ "$1" = cmd_remove ] && [ "${MOD_TX_ZAPRET:-0}" = 1 ]; then
        sh "$ENODIA_BOOT/mod-recover.sh" track-zapret-remove "$ENODIA_DIR" "$$" || return 1
    fi
    read -r _zlpid _ < /proc/self/stat || return 1
    _zl=/tmp/enodia-zapret-source.lock
    if ! mkdir "$_zl" 2>/dev/null; then
        # Another uid's entry in the shared /tmp is not a lock (the rule of nfq-platform.sh km_mine): it would refuse every device op.
        # A lock gone since the failed mkdir (stat answers nothing) is a hand-off: remove nothing, the mkdir below decides.
        _zu=$(id -u 2>/dev/null); _zs=$(stat -c %u "$_zl" 2>/dev/null)
        if [ -z "$_zs" ]; then :
        elif [ -L "$_zl" ] || { [ -n "$_zu" ] && [ "$_zs" != "$_zu" ]; }; then rm -rf "$_zl" 2>/dev/null
        else
            _zp=$(cat "$_zl/pid" 2>/dev/null)
            case "$_zp" in ''|*[!0-9]*) : ;; *)
                if ! kill -0 "$_zp" 2>/dev/null; then rm -f "$_zl/pid"; rmdir "$_zl" 2>/dev/null; fi ;;
            esac
        fi
        mkdir "$_zl" 2>/dev/null || { log 'операция с устройствами Zapret уже выполняется'; return 1; }
    fi
    echo "$_zlpid" > "$_zl/pid"
    trap 'rm -f "$_zl/pid"; rmdir "$_zl" 2>/dev/null' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    "$@"
)
cmd_src_wire() {   # <ip>
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 1
    _sip=$(printf '%s' "$1" | tr -d ' \r\n')
    echo "$_sip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { log "src-wire: нужен IPv4"; return 1; }
    # The router's own address is no device: `-s <own>` in POSTROUTING would queue ALL the router's own TLS into nfqws (an address
    # imported from the backup of the router this one sits behind, AX3600 30.10.2026). Refused here, the one writer of the rule.
    ip_is_self "$_sip" && { log "src-wire: $_sip — адрес самого роутера, а не устройства в сети"; return 1; }
    [ -x "$NFQWS" ] || { log "src-wire: НЕТ бинаря $NFQWS — поставьте Zapret в «Роутер → Компоненты»"; return 1; }
    # Третий потребитель того же nfqws (устройство «целиком в десинк») — и ему бинаря так же мало.
    # ONE line with the cause: apply-bypass shows the engine's LAST line, and a second «ничего не меняю» line hid the reason.
    nfq_supported || {
        log "src-wire: сборка iptables на этом роутере не умеет NFQUEUE (нет libxt_NFQUEUE) — десинк по источнику невозможен; обход без VPS на этом железе даёт ByeDPI"
        return 1
    }
    # The platform's `ready` says nothing of its own: without this line the refusal fell back to «нет nfqws» with nfqws in place.
    nfq_installed || { log "src-wire: не установлен пакет поддержки ядра — Роутер → Компоненты → Zapret"; return 1; }
    _src_changed=0
    if ! nfq_src_rules "$_sip" check; then
        ensure_fakes
        nfq_prepare || return 1
        nfq_src_rules "$_sip" add || return 1
        _src_changed=1
    fi
    ensure_nfqws || return 1
    # Точечно по источнику: рвать сессии всей сети из-за одного устройства незачем (зеркало
    # ports_conntrack в apply-bypass). Без сброса NSS/ECM держал бы старый путь до таймаута.
    [ "$_src_changed" = 0 ] || ct_flush_src "$_sip"
    log "устройство $_sip: десинк по источнику ВКЛ (стратегия: $(desync_args))"
    # Direct console calls only touch iptables and vanish on reboot. Persisted per-device desync belongs to apply-bypass.sh (.desync-ips).
    if [ "${ENODIA_BYPASS_DESYNC:-0}" != 1 ]; then
        log "внимание: привязка не сохранена и пропадёт после перезагрузки — используйте десинк устройства в панели или apply-bypass.sh desync-add-ip $_sip"
    fi
    return 0
}
cmd_src_unwire() {   # <ip>
    _sip=$(printf '%s' "$1" | tr -d ' \r\n')
    echo "$_sip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    nfq_src_rules "$_sip" del || return 1
    stop_nfqws_if_unused || return 1
    ct_flush_src "$_sip"
    log "устройство $_sip: десинк по источнику снят"
    nfq_platform release
    return 0
}
# Actual mangle/raw source selectors, including an interrupted add before the persistent list was written.
# apply-bypass сверяет им своё хранилище и снимает осиротевшее. Источник истины про ПРАВИЛА —
# сам mangle, а не файл: после fw3-reload/ребута правил нет, а файл на месте (и наоборот).
cmd_src_list() {
    command -v ipt_device_queue_specs >/dev/null 2>&1 || return 1
    _src_rules=$(iptables -t mangle -S POSTROUTING) || return 1
    _src_raw=$(nfq_platform sources) || return 1
    {
        printf '%s\n' "$_src_rules" | ipt_device_queue_specs |
            sed -n 's/^-A POSTROUTING -s \([0-9.]*\)\(\/32\)\{0,1\} .*/\1/p'
        [ -z "$_src_raw" ] || printf '%s\n' "$_src_raw"
    } | sort -u
}
# Снять ВСЕ правила по источнику разом — не зная списка (его владелец может быть уже удалён:
# зовут uninstall.sh и cmd_remove). Демон здесь НЕ гасим: у cmd_remove следом идёт cmd_off, а
# uninstall.sh снимает несущую своим порядком (правила → демоны).
cmd_src_clear() {
    _src_ips=$(cmd_src_list) || return 1
    for _sip in $_src_ips; do nfq_src_rules "$_sip" del || return 1; done
    return 0
}

# ============================================================
# НЕЗАВИСИМАЯ установка/удаление nfqws (фоном из панели — mirror proto-install). zapret —
# ОРТОГОНАЛЬНЫЙ транспорт: в отличие от xray/hy2/byedpi он НЕ занимает единственную alt-ось, а
# ставится отдельным бинарём (~0.13 МБ) ПОВЕРХ любого набора протоколов или вовсе без VPS, поэтому
# доустанавливается независимо. Бинарь nfqws с ПК (be7000) кладётся всегда, НО панель умеет до/переустановить
# его сама: фоновая закачка через gh-update fetch-bin + прогресс в .zapret-install.{state,log}
# (RUNNING/OK/FAIL), фронт поллит. НЕ трогает активную несущую (awg/xray/hy2/byedpi).
# Файл ПРОГРЕССА, который опрашивает панель, пишем АТОМАРНО (рядом + `mv`): `>` сперва обрезает, и опрос в это окно читал пусто —
# «кончилось» до конца (разбор у packages.sh::set_state; следит C105).
iset_state() { echo "$1" > "$INSTALL_STATE.new" && mv -f "$INSTALL_STATE.new" "$INSTALL_STATE"; }
ilog() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$INSTALL_LOG"; }

zapret_fetch() {
    if [ "${MOD_TX_ZAPRET:-0}" = 1 ]; then
        sh "$ENODIA_BOOT/mod-recover.sh" run-zapret-fetch "$ENODIA_DIR" nfqws "$1"
    else
        sh "$GH" fetch-bin nfqws "$1"
    fi
}

cmd_install() {   # $1 = update — заменить стоящий nfqws свежей сборкой (решает движок компонентов по bin-status)
    : > "$INSTALL_LOG"; iset_state RUNNING
    if [ -f "$NFQ_PLATFORM" ] && sh "$NFQ_PLATFORM" supported >/dev/null 2>&1; then
        if ! sh "$NFQ_PLATFORM" install >> "$INSTALL_LOG" 2>&1; then
            iset_state FAIL; echo '[zapret] FAIL: не установлен пакет поддержки ядра'; return 1
        fi
    fi
    _zwas=0; [ -x "$NFQWS" ] && _zwas=1
    if [ "$_zwas" = 1 ] && [ "$1" != update ]; then
        # Бинарь уже на месте — НЕ переигрываем правила (не дёргаем conntrack/dnsmasq зря); лишь
        # подстрахуем наличие фейков. Если десинк включён — он и так уже живёт.
        ensure_fakes
        iset_state OK; ilog "nfqws уже установлен — качать ничего не нужно"; return 0
    fi
    # `-f`: апдейтер зовут через `sh "$GH"`, бит ему не нужен, а сообщение говорит про НАЛИЧИЕ.
    # С `-x` снятый бит давал «нет gh-update.sh» при живом файле — и установка nfqws из панели
    # отказывалась с диагнозом, который уводит чинить не то.
    [ -f "$GH" ] || { iset_state FAIL; ilog "нет gh-update.sh — обновите скрипты"; echo "[zapret] FAIL: нет gh-update.sh — обновите скрипты"; return 1; }
    ilog "Скачиваю nfqws с GitHub (~0.13 МБ)…"
    # fetch-bin тянет bin/<арка>/nfqws.user из публичного repo (atomic .dl→mv + ELF-проверка).
    # Порог обрыва НЕ передаём: gh-update сверяет размер и sha256 с манифестом бинарей (он в пакете кода),
    # иначе после каждой перепаковки UPX это число тут врало.
    # КУДА качать решает bin_dest, а не $NFQWS: тот вычислен при старте скрипта и для
    # отсутствующего файла указывает на /data, то есть мимо накопителя (и мимо того, что
    # обещал план). После закачки ПЕРЕСЧИТЫВАЕМ $NFQWS — им же ниже запускается демон.
    _dst=$(bin_dest nfqws)
    mkdir -p "${_dst%/*}" 2>/dev/null
    if zapret_fetch "$_dst" >> "$INSTALL_LOG" 2>&1; then
        chmod +x "$_dst" 2>/dev/null
        bin_prune nfqws
        NFQWS=$(bin_path nfqws)
        ensure_fakes
        # ОБНОВЛЕНИЕ правил не переигрывает: живой nfqws продолжает исполнять прежнюю сборку (замена файла его не трогает), а
        # переигрыш дёрнул бы conntrack и dnsmasq ради того, что заработает только после перезапуска демона.
        if [ "$_zwas" = 1 ]; then iset_state OK; ilog "nfqws обновлён. Включённый десинк работает на прежней сборке до перезапуска (проще всего — перезагрузить роутер)"; return 0; fi
        [ -f "$ON_FLAG" ] && [ ! -f "$ENODIA_STATE/.vpn-off" ] && cmd_apply >> "$INSTALL_LOG" 2>&1   # not under «VPN выключен» (C67)
        iset_state OK; ilog "nfqws установлен. Десинк: $([ -f "$ON_FLAG" ] && echo ВКЛ || echo выключен)"
        return 0
    fi
    # ПРИЧИНА — словами закачки (последняя строка FAIL у fetch-bin: код GitHub, обрыв, целостность), а не догадкой «сеть / нет в
    # repo»; и в stdout строкой «[zapret] FAIL:» — её берёт движок компонентов в «Последнюю операцию» (ревью шага 6c, круг 2).
    # Прежний совет «поставь с ПК» устарел: ПК больше не возит бинари, ставит их только панель.
    _zw=$(grep '^\[fetch-bin\] FAIL: ' "$INSTALL_LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
    [ -n "$_zw" ] || _zw="не скачался nfqws — нет связи с GitHub (или кончилось место)"
    iset_state FAIL; ilog "$_zw"; echo "[zapret] FAIL: $_zw"
    return 1
}

cmd_remove() {
    : > "$INSTALL_LOG"; iset_state RUNNING
    # The planner may have checked before a concurrent src-wire finished. Actual mangle
    # ownership closes the gap before apply-bypass publishes its persistent registration.
    if zt_any_src_wired; then
        iset_state FAIL; echo '[zapret] FAIL: десинк используется устройством'; return 1
    fi
    ilog "Удаляю zapret: снимаю правила/nfqws/dnsmasq, выключаю десинк…"
    # Правила по ИСТОЧНИКУ снимаем ПЕРВЫМИ и сами: teardown их не знает (их владелец —
    # apply-bypass), а оставленные висеть они пережили бы удаление бинаря. Внешне это fail-open
    # (`--queue-bypass` пропускает пакеты), но в mangle остался бы мусор, ссылающийся на
    # несуществующую очередь, и ref-count навсегда считал бы демон нужным.
    cmd_src_clear >> "$INSTALL_LOG" 2>&1 || { iset_state FAIL; echo '[zapret] FAIL: правила устройств не сняты'; return 1; }
    cmd_off >> "$INSTALL_LOG" 2>&1 || { iset_state FAIL; echo '[zapret] FAIL: правила транспорта не сняты'; return 1; }
    nfq_platform remove >> "$INSTALL_LOG" 2>&1 || { iset_state FAIL; echo '[zapret] FAIL: ресурсы ядра ещё используются'; return 1; }
    # Сносим ОБЕ возможные копии — резидентную и на накопителе (зеркало do_remove в packages.sh).
    # Одного `rm "$NFQWS"` мало: bin_path предпочитает накопитель, поэтому забытый на /data файл
    # пережил бы удаление и на следующем старте выдал бы себя за установленный nfqws.
    rm -f "$ENODIA_BIN/nfqws" 2>/dev/null
    [ "$BIN_DIR" != "$ENODIA_BIN" ] && rm -f "$BIN_DIR/nfqws" 2>/dev/null
    iset_state OK; ilog "nfqws удалён, десинк выключен (интернет/туннель не затронуты)."
    return 0
}

# reload — перечитать .zapret-args и перезапустить ТОЛЬКО nfqws (правила/набор не трогаем) → без
# обрыва. Зовёт панель после смены стратегии. Выключено → no-op (применится при следующем on).
cmd_reload() { nfq_daemon_run reload_nfqws_locked; }
reload_nfqws_locked() {
    zt_desync_live || { log "reload: десинк выключен — стратегия применится при включении"; return 0; }
    if restart_nfqws_locked; then
        ct_flush
        log "nfqws перезапущен (стратегия: $(desync_args))"
        return 0
    fi
    # Лог теперь РЕАЛЬНО пишется (см. start_nfqws): обычная причина — nfqws отверг флаг стратегии.
    log "reload: не удалось перезапустить nfqws. Стратегия: $(desync_args)"
    log "reload: вывод nfqws:"; tail -n 15 "$NFQ_LOG" 2>/dev/null | grep . || log "  (пусто — бинарь не запустился вовсе?)"
    return 1
}

# categories — ЧТО СЕЙЧАС ДЕСИНКАЕТСЯ по гео (`key|label|адресов`). Панель показывает этим списком
# выбор человека и ведёт его в карточку «Гео» за поиском; своей таблицы категорий у неё больше нет.
cmd_categories() { [ -f "$GEO_SH" ] && sh "$GEO_SH" desync-list 2>/dev/null; return 0; }

cmd_status() {
    on=ВЫКЛ; [ -f "$ON_FLAG" ] && on=ВКЛ
    echo "=== zapret (десинк-direct): $on ==="
    echo "--- в десинк по гео ---"; cmd_categories | sed 's/^/  /' | grep . || echo "  (не выбрано)"
    zt_pools_empty && echo "--- цели десинка: пусто (nfqws ничего не перехватывает) ---"
    echo "--- стратегия ---"; desync_args
    echo "--- бинарь ---"; [ -x "$NFQWS" ] && echo "$NFQWS есть" || echo "НЕТ $NFQWS"
    # Kernel capability and installation are separate: an exact firmware may have an available
    # support package which has not been installed yet. Keep both answers owned by their probes.
    echo "--- NFQUEUE в ядре ---"
    if nfq_supported; then echo "умеет"
    else echo "НЕ умеет (iptables без libxt_NFQUEUE) — десинк на этом роутере невозможен, обход без VPS даёт ByeDPI"; fi
    if [ -f "$NFQ_PLATFORM" ] && sh "$NFQ_PLATFORM" supported >/dev/null 2>&1; then
        echo "--- пакет поддержки ---"
        sh "$NFQ_PLATFORM" profile
        if sh "$NFQ_PLATFORM" installed; then echo "установлен"; else echo "не установлен — Роутер → Компоненты → Zapret"; fi
    fi
    echo "--- nfqws ---"; proc_alive "$NFQ_PID" && echo "pid $(cat $NFQ_PID) жив" || echo "не запущен"
    for _zs in $ZAPRET_SETS; do
        zn=$(ipset list "$_zs" 2>/dev/null | grep -c '^[0-9]'); echo "--- ipset $_zs (IP): ${zn:-0} ---"
    done
    echo "--- устройства целиком в десинк (по источнику) ---"
    if ! _zsw_live=$(cmd_src_list 2>/dev/null); then
        _zsw_live=$(iptables -t mangle -S POSTROUTING 2>/dev/null | sed -n 's/^-A POSTROUTING -s \([0-9.]*\)\(\/32\)\{0,1\} .*--queue-num '"$QNUM"'.*/\1/p' | sort -u)
    fi
    _zsw_saved=""
    if [ -s "$ENODIA_STATE/.desync-ips" ]; then
        _zsw_saved=$(tr -d '\r' < "$ENODIA_STATE/.desync-ips" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u)
    fi
    _zsw_live_sp=" $(printf '%s' "$_zsw_live" | tr '\n' ' ') "
    _zsw_saved_sp=" $(printf '%s' "$_zsw_saved" | tr '\n' ' ') "
    if [ -n "$_zsw_live" ]; then
        for _zsw_ip in $_zsw_live; do
            case "$_zsw_saved_sp" in
                *" $_zsw_ip "*) echo "  $_zsw_ip" ;;
                *) echo "  $_zsw_ip  (проводнено, но не сохранено — пропадёт после перезагрузки)" ;;
            esac
        done
    else
        echo "  (нет)"
    fi
    echo "--- сохранено в .desync-ips ---"
    if [ -n "$_zsw_saved" ]; then
        for _zsw_ip in $_zsw_saved; do
            case "$_zsw_live_sp" in
                *" $_zsw_ip "*) echo "  $_zsw_ip" ;;
                *) echo "  $_zsw_ip  (сохранено, но не проводнено)" ;;
            esac
        done
    else
        echo "  (нет)"
    fi
    echo "--- правила mangle ---"
    # Цепочка пулов + её место в PREROUTING (позицию держит apply-bypass; строка легаси-формы,
    # если она ещё осталась в RAM у обновлённой установки, тоже видна этим грепом).
    iptables -t mangle -S "$ZCHAIN" 2>/dev/null | grep '^-A' || echo "  $ZCHAIN: нет"
    iptables -t mangle -S PREROUTING 2>/dev/null | grep -e "$ZCHAIN" -e "zapret_" || echo "  PREROUTING: нет"
    iptables -t mangle -S POSTROUTING 2>/dev/null | grep NFQUEUE || echo "  POSTROUTING NFQUEUE: нет"
    iptables -t mangle -S OUTPUT 2>/dev/null | grep "$MARK" || echo "  OUTPUT RETURN (анти-петля): нет"
    echo "--- offload (info; глушить НЕ нужно) ---"
    echo "  ecm stop ipv4/ipv6 = $(cat /sys/kernel/debug/ecm/front_end_ipv4_stop 2>/dev/null)/$(cat /sys/kernel/debug/ecm/front_end_ipv6_stop 2>/dev/null)"
    _ze=$(nfq_platform ecm 2>/dev/null)
    [ -z "$_ze" ] || echo "  ecm accel_delay_pkts = $_ze (проводным клиентам ClientHello виден только при задержке)"
}

# presets — курированная библиотека стратегий nfqws (label|args). Портированы из
# zapret-discord-youtube 1.9.9c (winws-пресеты general / ALT…ALT12 / FAKE TLS AUTO / SIMPLE FAKE):
# из каждого взят основной TCP-десинк-рецепт (port 443) + QUIC-fake-профиль; winws-only (hostlist/
# ipset/filter-l7/wf/game/отдельные .bin-фейки) выкинуты, фейки → токены @tls/@quic. Все флаги
# СВЕРЕНЫ с бинарём на железе (форк = upstream zapret v72.12: multisplit/multidisorder/fakedsplit/
# hostfakesplit, split-seqovl[-pattern], fake-tls-mod=rnd,dupsid,sni=, fooling ts/badseq/md5sig,
# split-pos маркеры sniext/midsld — ВСЕ поддержаны). Один рецепт применяется ко всем выбранным
# категориям (наша ipset-модель). Питает выпадашку и браузер-свип.
cmd_presets() {
    cat <<'PRESETS'
Авто — multidisorder + QUIC (по умолчанию)|
Только QUIC fake (YouTube QUIC)|--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multisplit seqovl=568 (general)|--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=568 --dpi-desync-split-seqovl-pattern=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multisplit seqovl=652 pos=2 (ALT2)|--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=2 --dpi-desync-split-seqovl=652 --dpi-desync-split-seqovl-pattern=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake+fakedsplit fooling=ts (ALT)|--filter-tcp=443 --dpi-desync=fake,fakedsplit --dpi-desync-repeats=6 --dpi-desync-fooling=ts --dpi-desync-fakedsplit-pattern=0x00 --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake fooling=ts (SIMPLE FAKE, лёгкий)|--filter-tcp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fooling=ts --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake TLS AUTO — multidisorder+SNI (FAKE TLS AUTO)|--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,midsld --dpi-desync-repeats=11 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --dpi-desync-fake-tls-mod=rnd,dupsid,sni=www.google.com --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake badseq-increment (ALT8)|--filter-tcp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fooling=badseq --dpi-desync-badseq-increment=2 --dpi-desync-fake-tls=@tls --dpi-desync-fake-tls-mod=none --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Hostfakesplit (ALT9)|--filter-tcp=443 --dpi-desync=hostfakesplit --dpi-desync-repeats=4 --dpi-desync-fooling=ts,md5sig --dpi-desync-hostfakesplit-mod=host=ozon.ru --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake+hostfakesplit SNI (ALT3)|--filter-tcp=443 --dpi-desync=fake,hostfakesplit --dpi-desync-fake-tls=@tls --dpi-desync-fake-tls-mod=rnd,dupsid,sni=ya.ru --dpi-desync-hostfakesplit-mod=host=ya.ru,altorder=1 --dpi-desync-fooling=ts --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multidisorder repeats=6 (Meta/Facebook)|--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,sniext --dpi-desync-repeats=6 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multidisorder repeats=11 (агрессивный)|--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,sniext --dpi-desync-repeats=11 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fakedsplit (только TCP, лёгкий)|--filter-tcp=443 --dpi-desync=fakedsplit --dpi-desync-split-pos=1 --dpi-desync-repeats=6 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls
Fake repeats=2 (минимальный TCP)|--filter-tcp=443 --dpi-desync=fake --dpi-desync-repeats=2 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls
Multisplit seqovl=336 pos=1 (лёгкий seqovl)|--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=336 --dpi-desync-split-seqovl-pattern=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multidisorder midsld repeats=8|--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,midsld --dpi-desync-repeats=8 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Fake+fakedsplit fooling=badseq repeats=8|--filter-tcp=443 --dpi-desync=fake,fakedsplit --dpi-desync-split-pos=1 --dpi-desync-repeats=8 --dpi-desync-fooling=badseq --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multisplit seqovl=652 pos=2,sniext|--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=2,sniext --dpi-desync-split-seqovl=652 --dpi-desync-split-seqovl-pattern=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Multidisorder sniext repeats=4 fooling=ts|--filter-tcp=443 --dpi-desync=fake,multidisorder --dpi-desync-split-pos=1,sniext --dpi-desync-repeats=4 --dpi-desync-fooling=ts --dpi-desync-fake-tls=@tls --new --filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=11 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
Только QUIC fake repeats=6 (лёгкий)|--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=@quic
PRESETS
}

# ============================================================
# БРАУЗЕР-СВИП (управляется панелью ИЗ БРАУЗЕРА — честный forward+QUIC-путь). Для zapret это
# ЕДИНСТВЕННЫЙ честный тест: curl С РОУТЕРА мерил бы путь OUTPUT (там десинк «проходит», а на
# форварде — нет). Панель применяет КАЖДУЮ стратегию к боевому nfqws, реальный браузер грузит
# favicon заблок-сайтов через настоящий форвард. Здесь — router-сторона: применить + восстановить.
# (Свип nfqws НЕ влияет на health транспорта → не нужен lock-vs-watchdog как у byedpi; lock держим
#  лишь чтобы apply при выключении/repair посреди свипа не затёр временную стратегию.)
sweep_fresh() {
    [ -f "$SWEEP_LOCK" ] || return 1
    ts=$(cat "$SWEEP_LOCK" 2>/dev/null | tr -d ' \r\n'); case "$ts" in ''|*[!0-9]*) return 1 ;; esac
    [ "$(age_since "$ts")" -lt "$SWEEP_TTL" ]
}
sweep_touch() { date +%s > "$SWEEP_LOCK"; }
sweep_restore() {
    if [ -f "$SWEEP_BAK" ]; then
        if [ -s "$SWEEP_BAK" ]; then mv "$SWEEP_BAK" "$ARGS_FILE" 2>/dev/null
        else rm -f "$ARGS_FILE" 2>/dev/null; fi
    fi
    rm -f "$SWEEP_LOCK" "$SWEEP_BAK" 2>/dev/null
}
cmd_sweep_begin() {
    zt_desync_live || { log "sweep-begin: десинк выключен — свип возможен только при включённом zapret (транспорт или доп-выход)"; return 1; }
    if [ ! -f "$SWEEP_BAK" ]; then
        if [ -f "$ARGS_FILE" ]; then cp "$ARGS_FILE" "$SWEEP_BAK" 2>/dev/null; else : > "$SWEEP_BAK"; fi
    fi
    sweep_touch
    log "sweep-begin: браузер-свип начат (исходная стратегия сохранена)"
    return 0
}
# применить ОДНУ стратегию к боевому nfqws. $1 = args (санитизированы в CGI); пусто = дефолт.
cmd_sweep_apply() { nfq_daemon_run sweep_apply_locked "$1"; }
sweep_apply_locked() {
    zt_desync_live || { log "sweep-apply: десинк выключен"; return 1; }
    [ -f "$SWEEP_BAK" ] || { log "sweep-apply: свип не начат — отказ"; return 1; }
    sweep_touch
    a=$(strip_sani "$1")
    if [ -n "$a" ]; then printf '%s\n' "$a" > "$ARGS_FILE.new" && mv "$ARGS_FILE.new" "$ARGS_FILE"; else rm -f "$ARGS_FILE"; fi
    if restart_nfqws_if_live; then
        sweep_touch
        log "sweep-apply: применена стратегия ($(desync_args))"
        return 0
    fi
    sweep_touch
    log "sweep-apply: nfqws не поднялся на этой стратегии"
    return 1
}
cmd_sweep_end() { nfq_daemon_run sweep_end_locked; }
sweep_end_locked() {
    sweep_restore
    restart_nfqws_if_live allow-idle >/dev/null 2>&1 || return 1
    log "sweep-end: исходная стратегия восстановлена, свип завершён"
    return 0
}

# ============================================================
# ИМПОРТ ДЕСКТОПНОГО КОНФИГА (winws/Flowseal и подобные .bat/.cmd) → флаги nfqws.
# Читает текст со STDIN. В stdout — ОДНА строка готовых аргументов (её кладёт в поле панель),
# в stderr — отчёт человеку. Разделение потоков здесь принципиально: отчёт нужен глазам, а
# строка — валидатору и файлу, и склеить их значило бы разбирать текст обратно.
# ЧЕГО КОНВЕРТЕР НЕ ДЕЛАЕТ: он не «умный». Он снимает обёртку .bat, выкидывает то, чего у nfqws
# нет вовсе, и НЕ пытается угадать замену — вместо этого называет выброшенное поимённо.
cmd_import() {
    _raw=$(cat 2>/dev/null)
    [ -n "$_raw" ] || { echo "[import] пусто — вставьте текст конфига" >&2; return 1; }
    # .bat переносит строки каретом (^) и CRLF; кавычки снимаем целиком — у флагов nfqws пробелов
    # внутри значения не бывает, а наш валидатор кавычку не пропустит.
    _flat=$(printf '%s' "$_raw" | tr -d '\r"' | sed 's/\^$//' | tr '\n' ' ' | sed 's/[[:space:]]\{1,\}/ /g')
    _out=""; _dropw=""; _dropl=""; _dropf=""; _dropb=""; _warn=""; _unk=""
    # ГЛОББИНГ ВЫКЛЮЧАЕМ НА ВРЕМЯ РАЗБОРА. `for _w in $_flat` — это не только разбиение по
    # пробелам, но и подстановка имён файлов: токен вроде `%BIN%*.bin` из чужого конфига
    # раскрылся бы по содержимому текущего каталога, и в стратегию уехали бы имена файлов.
    set -f
    for _w in $_flat; do
        case "$_w" in
            # 1. winws-only: nfqws отвергает ВЕСЬ запуск, увидев их, — это не «лишний флаг», это отказ старта
            --wf-tcp=*|--wf-udp=*|--wf-raw=*|--wf-l3=*|--ssid-filter=*|--nlm-filter=*) _dropw="$_dropw $_w"; continue ;;
            # 2. файловые списки: у нас список — ipset в ядре, файлов нет вовсе
            --hostlist=*|--hostlist-exclude=*|--hostlist-auto=*|--hostlist-auto-fail-threshold=*|--hostlist-auto-fail-time=*|--ipset=*|--ipset-exclude=*) _dropl="$_dropl $_w"; continue ;;
            # 3. фейки: у нас РОВНО ДВА вшитых, и адресуются они токенами @tls/@quic, а не путём
            --dpi-desync-fake-tls=*)  _out="$_out --dpi-desync-fake-tls=@tls";  continue ;;
            --dpi-desync-fake-quic=*) _out="$_out --dpi-desync-fake-quic=@quic"; continue ;;
            --dpi-desync-fake-*=*) _dropf="$_dropf $_w"; continue ;;
            # 4. обёртка запуска: имя бинаря, путь, демонизация и номер очереди — наши
            --daemon|--pidfile=*|--user=*|--uid=*|--qnum=*|--queue-num=*) continue ;;
            "") continue ;;
        esac
        # 4б. У nfqws ВСЕ аргументы — флаги вида `--что-то[=значение]`. Всё остальное в строке
        #     десктопного конфига — обёртка .bat: имя бинаря, путь, `start /min`, `@echo off` и
        #     ЗАГОЛОВОК ОКНА (`start "zapret: general"`). Пропустить их «на всякий случай» нельзя:
        #     nfqws отвергает запуск с посторонним словом, а поймано это было ЗАМЕРОМ — первый же
        #     прогон конвертера на настоящем конфиге Flowseal вынес в стратегию «zapret: general».
        case "$_w" in --*) ;; *) _dropb="$_dropb $_w"; continue ;; esac
        # 5. фильтры портов: флаг сохраняем, но если он НЕ про 443 — предупреждаем. Наш крючок
        #    NFQUEUE ловит только dport 443 (tcp+udp, connbytes 1:8), и секция на 80 или на
        #    UDP-диапазон Discord не заработает ни при какой стратегии. Молчать об этом нельзя:
        #    человек будет думать, что дело в стратегии, и перебирать её вечно.
        case "$_w" in
            # РОВНО 443, а не «упоминает 443»: у секции `--filter-tcp=80,443` половина здесь
            # мертва, и молчать про неё — то же самое, что молчать про секцию целиком.
            --filter-tcp=443|--filter-udp=443) ;;
            --filter-tcp=*|--filter-udp=*) _warn="$_warn $_w" ;;
        esac
        # 6. всё остальное пропускаем, но то, что не пройдёт наш валидатор, называем отдельно —
        #    иначе панель ответит «недопустимые символы» на строку, которую сама же и собрала.
        case "$_w" in
            *[!A-Za-z0-9+,.:/=_@-]*) _unk="$_unk $_w"; continue ;;
        esac
        _out="$_out $_w"
    done
    set +f
    _out=$(printf '%s' "$_out" | sed 's/^ //; s/ $//')
    # ОТЧЁТ — в stderr, по одной теме на строку.
    [ -n "$_dropw" ] && echo "[import] выброшено (только для winws, nfqws не примет):$_dropw" >&2
    [ -n "$_dropl" ] && echo "[import] выброшено (списки у нас в ядре, файловых нет):$_dropl" >&2
    [ -n "$_dropf" ] && echo "[import] выброшено (свой файл фейка; у нас только @tls и @quic):$_dropf" >&2
    [ -n "$_unk"  ] && echo "[import] выброшено (символы, которых не принимает поле стратегии):$_unk" >&2
    [ -n "$_dropb" ] && echo "[import] выброшена обёртка запуска (не флаги nfqws):$_dropb" >&2
    [ -n "$_warn" ] && echo "[import] ВНИМАНИЕ: эти секции здесь не заработают — перехват идёт только по порту 443:$_warn" >&2
    if [ -z "$_out" ]; then
        echo "[import] после чистки не осталось ни одного флага nfqws — похоже, это не конфиг zapret" >&2
        return 1
    fi
    echo "[import] готово. Проверьте строку и нажмите «Сохранить» — сама по себе она не применяется" >&2
    # РЕЗУЛЬТАТ ПОМЕЧЕН ТОКЕНОМ. `log()` в этом файле печатает в STDOUT (`echo "[zapret] …"`), и
    # любая строка, залогированная до нас, оказалась бы в том же потоке. Вызыватель берёт строку
    # по префиксу `ARGS:`, а не «первую непохожую на отчёт» — иначе он однажды сохранит в
    # стратегию чужой лог.
    printf 'ARGS:%s\n' "$_out"
    return 0
}

case "$1" in
    # транспорт-контракт (зовёт transport.sh: switch/up/down/health/failover) — zapret как 5-й транспорт.
    # Прежних on|off здесь НЕТ: вкл/выкл идёт через оркестратор (up/down), чтобы .zapret-on и
    # .transport не разъезжались (раньше панельный zapret_toggle on/off рассинхронизировал статус).
    # Тихий вопрос «возможен ли десинк на этом роутере» (0 = да). Зовёт transport.sh
    # transport_ready: незачем предлагать в панели транспорт, который здесь физически не встанет
    # (AX3600: iptables без libxt_NFQUEUE). Проба кэширована — вызовов много, ответ один.
    nfq-ok)    nfq_supported ;;
    installed) nfq_installed ;;
    # Вербы, которые БЕРУТ несущую (весь дом через десинк или выход), — через carrier_run (daemon-lib.sh): при выключенном вручную VPN
    # отказ, выключение по ходу отпускает поднятое. Десинк УСТРОЙСТВ (src-*) — не VPN и живёт при выключенном; reload и свип при нём
    # служат только устройствам (см. zt_transport_active).
    up)        carrier_run cmd_t_down cmd_t_up ;;
    down)      cmd_t_down ;;
    main-release-pids) # Same remaining consumers as main teardown. Still-used nfqws contributes no RSS.
        proc_alive "$NFQ_PID" && ! zt_any_slot_enabled && ! zt_any_src_wired keep && printf '%s\n' "$p" ;;
    cold)      : ;;                       # тёплого резерва нет: несущей у десинка нет вовсе (nfqws правит пакеты на форварде)
    health)    cmd_t_health ;;
    failover)  carrier_run cmd_t_down cmd_t_failover ;;
    # zapret-СЛОТ (десинк рядом с VPN, Ф1) — зовёт оркестратор transport.sh slot-up/slot-down.
    slot-up)   carrier_run -s zapret cmd_slot_down cmd_slot_up "$2" "$3" ;;
    slot-health) cmd_slot_health "$2" ;;
    slot-health-list) shift; slot_health_report "$@" ;;
    slot-pkts) cmd_slot_pkts ;;
    slot-off-clean) cmd_slot_off_clean ;;
    slot-down) cmd_slot_down "$2" ;;
    # десинк по ИСТОЧНИКУ (устройство целиком в десинк) — зовёт apply-bypass.sh, владелец списка.
    src-wire)   zt_source_run cmd_src_wire "$2" ;;
    src-unwire) zt_source_run cmd_src_unwire "$2" ;;
    src-clear)  zt_source_run cmd_src_clear ;;
    src-list)   cmd_src_list ;;   # что РЕАЛЬНО проводнено в mangle (машинно, по строке на IP)
    dns)       set_direct_dns ;;   # переиграть DNS (DoH toggle/смена резолвера) — прямой режим через doh_apply_dns
    install)   cmd_install "$2" ;;
    remove)    zt_source_run cmd_remove ;;
    apply)     cmd_apply ;;
    rewire)    cmd_rewire ;;   # досборка правил под пулы источников (зовут lists-update.sh zapret-*)
    status)    cmd_status ;;
    wired)     cmd_wired ;;   # машинно: есть ли ЖИВОЙ десинк (0 да · 1 нет · 2 = старая копия не знает верба)
    t-wired)   cmd_t_wired "$2" ;;     # машинно: проводка ГЛАВНОГО транспорта (+ опц. `empty` одним форком для status)
    pools-empty) zt_pools_empty ;;     # machine verdict: 0 = all desync pools empty, 1 = at least one target exists
    reload)    cmd_reload ;;
    import)    cmd_import ;;   # STDIN = десктопный конфиг → stdout: флаги nfqws, stderr: отчёт
    presets)   cmd_presets ;;
    defaults)  echo "$DEFAULT_ARGS" ;;
    categories) cmd_categories ;;
    sweep-begin) cmd_sweep_begin ;;
    sweep-apply) cmd_sweep_apply "$2" ;;
    sweep-end)   cmd_sweep_end ;;
    *) echo "usage: $0 up|down|cold|health|failover|nfq-ok|slot-up <id>|slot-down <id>|slot-pkts|src-wire <ip>|src-unwire <ip>|src-clear|install [update]|remove|apply|rewire|status|wired|t-wired|reload|import|presets|defaults|categories|sweep-begin|sweep-apply <args>|sweep-end"; exit 2 ;;
esac
