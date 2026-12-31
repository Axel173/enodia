#!/bin/sh
#
# install.sh
# Полная автоматическая настройка AmneziaWG + split-tunneling по доменам
# на стоковой прошивке Xiaomi BE7000 (CN).
#
# Что делает:
#   1) Скачивает и запускает официальный установщик AmneziaWG от @T7m
#      (github.com/alexandershalin/amneziawg-be7000)
#   2) Поднимает интерфейс awg0 на основе твоего awg.conf
#   3) Настраивает ipset + dnsmasq + ip rule для маршрутизации
#      ТОЛЬКО выбранных доменов через AWG.
#   4) Скачивает список доменов re-filter (itdoginfo/allow-domains)
#   5) Ставит автообновление списка по cron в 5 утра.
#   6) Регистрирует автозапуск в /etc/rc.local.
#
# Требования:
#   - Скрипт запущен от root на стоковой прошивке BE7000
#   - В /data/usr/app/enodia/ лежит файл awg.conf (от твоего VPS)
#   - Роутер имеет доступ в интернет
#
# Запуск:
#   chmod +x /data/usr/app/enodia/install.sh
#   /data/usr/app/enodia/install.sh
#
# Версия: 2.1 / май 2026
#
# Что нового в v2.1:
#   - ЛЕГАСИ-ПУТЬ re-filter УБРАН ЦЕЛИКОМ (был опционален, `ENABLE_REFILTER`,
#     и по умолчанию выключен). Он качал сырой список itdoginfo/allow-domains
#     прямо в `/etc/dnsmasq.d/enodia-domains.conf` и заводил рядом свой
#     `update-lists.sh` — то есть ВТОРОГО владельца «доменов в dnsmasq», мимо
#     всех гардов проекта: мимо `dom_ok` (метка >63 символов роняет DNS ВСЕЙ
#     сети на ребуте, а на AX3600/BE3600 `/etc` персистентен ⇒ навсегда), мимо
#     парной копии в `/tmp/dnsmasq.d`, мимо агрегатора `dns-merge.sh` и без
#     `--cacert` (на части прошивок ЛЮБОЙ `curl https://` = rc=60). Теперь
#     домены ведёт ОДИН движок — менеджер источников (`lists-update.sh`,
#     категория `tunnel-domains`) из панели: там и `dom_ok`, и DoH-фолбэк, и
#     оба conf-dir. Установщик стирает оставшийся от старых версий
#     `update-lists.sh` и его cron-строку; уже скачанный `enodia-domains.conf`
#     НЕ трогаем — это живой список человека, его снимет только удаление.
#
# Что нового в v2 (после реального прохождения 26 мая 2026):
#   - Чистим пустые I1..I5 из awg.conf (AmneziaVPN 4.8.12.9+ их добавляет
#     даже в Legacy-режим, старый awg-tools падает на них с
#     "Line unrecognized: I2=")
#   - Сами создаём amnezia_for_awg.conf из awg.conf (иначе вендорный
#     awg_setup.sh на ПЕРВОМ запуске падает с "File amnezia_for_awg.conf
#     not found")
#   - Уважаем пользовательские бинарники: если в $ENODIA_DIR/bin/ лежат
#     amneziawg-go.user и awg.user — они копируются на место и
#     вендорный awg_setup.sh их не перезатирает (он проверяет наличие)
#   - transport-awg.sh up идемпотентно держит FORWARD ACCEPT для awg0 — без
#     него на стоковой прошивке политика FORWARD DROP и весь LAN-трафик
#     к awg0 дропается (типа открываются только российские сайты).
#   - НЕ полагаемся на /etc/rc.local — он сбрасывается при ребуте на
#     стоковой BE7000. Автозапуск — через cron + heal.sh.
#
# ОБОСНОВАНИЕ:
#   Решения опираются на опыт сообщества BE7000 и проверки на живом
#   железе; «почему именно так» поясняется в комментариях к разделам.
#

set -e

# Цвета для красивого вывода
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color
# Из пакета обновления (pkg-install.sh) наш вывод уходит в журнал экрана «Обновление» — escape-коды там мусор.
if [ -n "$INSTALL_FROM_PKG" ]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''; fi

log()  { _ILAST=$1; printf "${BLUE}[INFO]${NC}  %s\n" "$1"; }
ok()   { _ILAST=$1; printf "${GREEN}[ OK ]${NC}  %s\n" "$1"; }
warn() { _ILAST=$1; printf "${YELLOW}[WARN]${NC}  %s\n" "$1"; }
err()  { _IERR=1; printf "${RED}[FAIL]${NC}  %s\n" "$1" >&2; }
# A STOP UNDER `set -e` IS NEVER SILENT: a command that fails without a word (busybox `find` over a directory an entry vanished from
# mid-walk, a guard idiom as the last command) ended the installer with nothing in its log but the line before — the update said
# «установщик кончился ошибкой» and nobody could tell where (BE7000, the test release of 15.10.2026: the log held «Проверяю
# окружение…» alone). The exit trap names the last thing it said; an `err` already said why.
_ILAST=""; _IERR=0
trap '_irc=$?; if [ "$_irc" != 0 ] && [ "$_IERR" = 0 ]; then printf "%s\n" "[FAIL]  установщик оборвался молча (код $_irc) после шага «${_ILAST:-начало}» — повторите установку; если повторится, пришлите диагностику" >&2; fi; command -v il_drop >/dev/null 2>&1 && il_drop' EXIT
# A signal ends the run THROUGH the exit trap (C121): it drops the switching lock step 5b holds (il_drop) — a lock of a killed installer
# otherwise stayed for the watchdog to reap, and its reap waits while «work» of the holder lives (review s.175 r2).
trap 'exit 1' INT TERM HUP PIPE

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# ЧЕТВЁРТЫЙ каталог — резидентный бутстрап (boot.sh + библиотеки поиска накопителя + заглушка).
# Он и есть ЕДИНСТВЕННАЯ цель всех cron-строк: код может уехать на внешний накопитель целиком
# (режим `full`), и тогда прямой путь `$ENODIA_DIR/heal.sh` указывает в пустоту. Cron про это
# знать не должен, поэтому строку пишем через boot.sh — ВСЕГДА, в любом режиме (следит C58).
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
CRON_RUN="$ENODIA_BOOT/boot.sh"
INSTALL_CRON=${ENODIA_CRONTAB:-/etc/crontabs/root}
# Где лежит бинарь и КУДА его класть (store-lib.sh). Установщику важны оба ответа: раскладка
# payload обязана попасть туда же, где его ищет рантайм, иначе переустановка при включённом
# внешнем накопителе положила бы свежий xray на /data, а bin_path продолжил бы отдавать СТАРЫЙ
# с накопителя. Шим — прежний плоский путь: без файла (или без накопителя) всё как раньше.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
# Имя LAN-моста — у владельца (router-lib.sh::lan_if): им печатается адрес панели в итоге
# установки, а ошибиться тут = дать человеку ссылку, по которой ничего не откроется.
if [ -f "$ENODIA_DIR/router-lib.sh" ]; then . "$ENODIA_DIR/router-lib.sh"; fi
command -v lan_if >/dev/null 2>&1 || lan_if() { echo br-lan; }   # lan-lit: шим без router-lib.sh
# Имя WAN-интерфейса — у владельца (ip-lib.sh::wan_iface, следит C81): им биндится проба
# интернета «в обход туннеля» ниже. Шим = прежняя строка на случай payload без библиотеки.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
command -v bin_path    >/dev/null 2>&1 || bin_path()    { printf '%s' "$ENODIA_BIN/$1"; }
command -v bin_install >/dev/null 2>&1 || bin_install() { chmod 755 "$1" && [ -x "$1" ] && mv -f "$1" "$ENODIA_BIN/$2"; }
# The switching lock for step 5b — its owner's way of taking it (daemon-lib.sh::switch_hold: waits for a live watchdog tick or heal
# run, which drive the carrier WITHOUT the lock, and reaps a dead holder's lock). Shim: the lock only when free (packages.sh does it so).
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v switch_hold >/dev/null 2>&1 || switch_hold() { ( set -C; echo $$ > "$1" ) 2>/dev/null && { ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }; }
# The update's progress for the «Обновление» screen: this installer is its last stage («Применить настройки заново»), and it says
# which step runs now (prog-lib.sh owns the file; outside a run the panel started every writer is a no-op).
if [ -f "$ENODIA_DIR/prog-lib.sh" ]; then . "$ENODIA_DIR/prog-lib.sh"; fi
command -v prog_now >/dev/null 2>&1 || { prog_now() { :; }; prog_sub() { :; }; }
prog_now prep
: "${BIN_DIR:=$ENODIA_DIR}"
# Провал раскладки бинаря обязан быть ГРОМКИМ: `bin_install` возвращает 1 (нет места, файл занят,
# накопитель выдернули), а под `set -e` это роняло установщик БЕЗ ЕДИНОЙ СТРОКИ — «мигнуло и
# закрылось», причём ровно в момент, когда причина ещё известна.
put_bin() { bin_install "$1" "$2" || { err "Не удалось положить $2 на место (нет места на /data / накопителе? файл занят?)"; exit 1; }; }
AWG_CONF="$ENODIA_STATE/awg.conf"
INSTALL_SCRIPT_URL="https://github.com/alexandershalin/amneziawg-be7000/raw/refs/heads/main/awg_setup.sh"
RC_LOCAL="/etc/rc.local"
DNSMASQ_CONF="/etc/dnsmasq.conf"
DNSMASQ_DIR="/etc/dnsmasq.d"
ENODIA_LIST_NAME="enodia_list"
ROUTE_TABLE="1000"
FWMARK="0x1"

# ============================================================================
# Очистка НЕ оставляемых альт-транспортов. INSTALL_ALT (env от enodia.py / proto-install) =
# СПИСОК альтов, которые ОСТАВЛЯЕМ (через пробел или запятую): «xray» · «xray byedpi» · «none».
#   * АКТИВЕН один альт за раз (общий socks 10808 + hev), но УСТАНОВЛЕНЫ могут быть несколько:
#     «основной xray + byedpi как карриер выхода №2» — легальный сценарий, который был у автора
#     на роутере ещё когда код считал его невозможным. Отсюда список, а не одно слово: чистка
#     нужна ради МЕСТА на флеше, а не ради «взаимоисключения», и решает про место вызывающий
#     (packages.sh plan-ok) — здесь только исполнение.
#   * Удаляем БИНАРЬ неоставляемого альта (тяжёлый: xray ~8.2 МБ, hysteria ~5.2 МБ) — освобождаем
#     флеш и убираем «призрак» из меню (transport_ready без бинаря = false).
#   * Конфиги (xray-configs/ · hy2-configs/ · .xray-active · .hy2-active) НЕ трогаем —
#     лёгкие, дают вернуться переустановкой без повторной вставки ссылок.
#   * awg НИКОГДА здесь не удаляем (база/тёплый резерв; снос awg — только Uninstall).
#   * hev общий для xray/hy2/byedpi → снимаем, лишь когда не осталось НИ ОДНОГО его потребителя
#     (ни оставляемого альта, ни слота) — тот же ref-count, что в packages.sh.
#   * INSTALL_ALT пуст (старый ПК / прямой запуск без переменной) → НЕ чистим (обратная совместимость).
# Идемпотентно. ПК зовёт субкомандой `purge-alt` ДО заливки тяжёлых бинарей (чтобы пик
# флеша на свопе альта awg+xray->awg+hy2 не переполнил /data). rm живёт ЗДЕСЬ, в .sh на
# роутере (а не в команде с ПК) — обходит PS-guard на литерал rm.
INSTALL_ALT="${INSTALL_ALT:-}"
# ВАЖНО про `set -e` (вверху файла): хелперы чистки вызываются ПОСЛЕДОВАТЕЛЬНО (`A; B; C`)
# в ветках purge_unselected_alt. Идиома `[ -f x ] && { … }` возвращает 1, когда файла НЕТ
# (а это норма: пидфайл мог уже снять релинквиш, бинарь — прошлая чистка). Простая команда
# с кодом 1 под `set -e` РОНЯЕТ скрипт → следующий шаг не выполняется. Реальный баг: при
# свопе hy2<->xray релинквиш убивал демон и удалял пидфайл, затем _kill_alt_daemon на
# отсутствующем пидфайле возвращал 1 → set -e обрывал ветку ДО _purge_bin → бинарь старого
# альта НЕ удалялся, оба альта копились на флеше → переполнение /data. Поэтому хелперы
# ЯВНО возвращают 0 (best-effort чистка не должна валить установщик).
# Снимаем ОБЕ возможные копии — резидентную и на внешнем накопителе (имя берём из пути, каталог
# игнорируем). Инвариант «копия ровно одна»: bin_path предпочитает накопитель, и забытый там файл
# выдавал бы снятый бинарь за живой. Тот же довод, что в packages.sh do_remove.
# Ветки — явными `if`, а не `[ … ] && {…}`: в этом файле `set -e`, и страж-идиома уже роняла
# чистку (см. абзац выше). Явный `return 0` в конце — по той же причине.
_purge_bin() {
    _n=${1##*/}; _hit=0
    if [ -f "$ENODIA_BIN/$_n" ]; then rm -f "$ENODIA_BIN/$_n"; _hit=1; fi
    if [ "$BIN_DIR" != "$ENODIA_BIN" ] && [ -f "$BIN_DIR/$_n" ]; then rm -f "$BIN_DIR/$_n"; _hit=1; fi
    if [ "$_hit" = 1 ]; then ok "Снят бинарь $2 (оставляем: ${INSTALL_ALT})"; fi
    return 0
}
# ГАРД МУЛЬТИ-ТРАНСПОРТА: бинарь «невыбранного» альта может нести ДОП-ВЫХОД (слот, .slots) —
# кейс «основной awg, нейронки через xray-выход» или «byedpi поставлен только как слот-карриер».
# Альт-ось (какой протокол активен основным) и слоты — РАЗНЫЕ вопросы: снос бинаря по смене оси
# молча ломал бы выход, который юзер настроил в панели и в этом диалоге даже не упоминается.
# Считаем ВСЕ слоты, включая выключенные: выключенный слот = сохранённая настройка, а не мусор.
# Формат .slots: id<TAB>name_b64<TAB>transport<TAB>config<TAB>fallback<TAB>on|off (см. slots.sh).
_slot_carrier_in_use() {   # $1 = ключ транспорта (xray|hy2|byedpi); 0 = бинарь нужен выходу
    [ -s "$ENODIA_STATE/.slots" ] || return 1
    cut -f3 "$ENODIA_STATE/.slots" 2>/dev/null | grep -qx "$1"
}
# Обёртка _purge_bin со слот-гардом: пропускает снос, если транспорт несёт хотя бы один выход.
_purge_alt_bin() {   # $1 = путь бинаря ; $2 = метка ; $3 = ключ транспорта
    if _slot_carrier_in_use "$3"; then
        [ -f "$1" ] && warn "$2 оставлен: он несёт дополнительный выход (см. «Соединение → Дополнительные выходы»)."
        return 0
    fi
    _purge_bin "$1" "$2"
}
# hev (tun2socks) общий: его держат и альт-транспорты, и ЛЮБОЙ слот на socks-несущей
# (byedpi/xray/hy2 через slot-tun-lib.sh). Снимаем только когда не нужен никому.
_hev_in_use_by_slot() { _slot_carrier_in_use byedpi || _slot_carrier_in_use xray || _slot_carrier_in_use hy2; }
# Снять РАБОТАЮЩИЙ демон убираемого альта. ЗАЧЕМ: _purge_bin убирает лишь файл-бинарь,
# а ПРОЦЕСС остаётся жив и держит общий socks-порт 10808 (xray и hysteria делят и порт,
# и hev). При свопе альта (xray<->hy2) живой старый демон не даёт новому забиндить порт
# → новый транспорт молча не встаёт, hev продолжает гнать трафик через СТАРЫЙ протокол
# (egress чужого сервера). Бьём по пидфайлу + чистим его (плагин при старте тоже
# подстрахуется через free_foreign_socks, но тут снимаем зомби сразу + освобождаем RAM).
_kill_alt_daemon() { [ -f "$1" ] || return 0; start-stop-daemon -K -p "$1" 2>/dev/null || true; rm -f "$1"; return 0; }
# Если убираемый альт СЕЙЧАС несёт трафик (.transport == он) — СНАЧАЛА чисто отпустить его
# несущую через оркестратор (transport.sh down → fail-open в прямой). ЗАЧЕМ: _kill_alt_daemon
# гасит лишь демон-socks, но xtun с `default` в table 1000 ОСТАЁТСЯ → весь маркированный трафик
# (вкл. собственную интернет-пробу установщика и DNS роутера — оба замаркированы в туннель)
# блэкхолится → pre-flight «Нет интернета» → установка падает, причём В ПЕТЛЮ (каждая повторная
# упрётся в тот же осиротевший дохлый xtun). down флашит table 1000 + ставит прямой DNS → проба
# проходит; новую несущую поднимет основной проход установщика (transport.sh up). Зовётся ТОЛЬКО
# при cur==убираемый → awg-несущую (default dev awg0) не трогает.
# Гард — `-f` + запуск через `sh` (класс Б5-9), а не `-x` с прямым exec: снятый бит выполнения
# у оркестратора означал бы ТИХИЙ пропуск релинквиша, то есть ровно ту петлю, что описана выше.
_relinquish_if_active() {
    cur=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    [ "$cur" = "$1" ] || return 0
    [ -f "$ENODIA_DIR/transport.sh" ] && sh "$ENODIA_DIR/transport.sh" down "$1" >/dev/null 2>&1
    warn "Убираемый альт ($1) нёс трафик — несущая снята (релинквиш → прямой режим до подъёма новой)."
}
# Метаданные альта в ОДНОМ месте (ключ → бинарь · метка · пидфайл). Раньше тут стояли четыре
# почти одинаковые ветки case, и правка «забывала альт» ровно так же, как в других вилках
# проекта (см. грабли про byedpi в `case "$t"`): цикл по списку такого класса ошибок не имеет.
# Путь спрашиваем у bin_path: альт мог уехать на внешний накопитель, и «бинаря нет на /data» ≠
# «бинаря нет» — иначе чистка молча не находила бы то, что собирается снять.
_alt_bin()   { case "$1" in xray) bin_path xray ;; hy2) bin_path hysteria ;; byedpi) bin_path byedpi ;; esac; }
_alt_label() { case "$1" in xray) echo "Xray" ;; hy2) echo "Hysteria2" ;; byedpi) echo "ByeDPI" ;; esac; }
_alt_pid()   { case "$1" in xray) echo /tmp/enodia-xray.pid ;; hy2) echo /tmp/enodia-hysteria.pid ;; byedpi) echo /tmp/enodia-byedpi.pid ;; esac; }
purge_unselected_alt() {
    [ -n "$INSTALL_ALT" ] || return 0
    _keep=$(printf '%s' "$INSTALL_ALT" | tr ',' ' ')
    case " $_keep " in *" none "*) _keep="" ;; esac      # «none» = не оставляем ни одного
    for _a in xray hy2 byedpi; do
        case " $_keep " in *" $_a "*) continue ;; esac
        _relinquish_if_active "$_a"
        _kill_alt_daemon "$(_alt_pid "$_a")"
        _purge_alt_bin "$(_alt_bin "$_a")" "$(_alt_label "$_a")" "$_a"
    done
    # hev (tun2socks) общий: держится, пока на флеше остаётся хоть один альт-бинарь (в т.ч.
    # уцелевший по слот-гарду) или слот на socks-несущей. Проверяем ПОСЛЕ чистки — по факту
    # файлов, а не по намерению: так ref-count совпадает с packages.sh hev_needed_after().
    _hev_keep=0
    for _a in xray hy2 byedpi; do [ -f "$(_alt_bin "$_a")" ] && { _hev_keep=1; break; }; done
    if _hev_in_use_by_slot; then _hev_keep=1; fi
    if [ "$_hev_keep" = 1 ]; then
        { [ -z "$_keep" ] && [ -f "$ENODIA_BIN/hev" ] && warn "hev (tun2socks) оставлен: его ещё держит установленный альт или дополнительный выход."; } || true
    else
        _purge_bin "$ENODIA_BIN/hev" "hev (tun2socks)"
    fi
    return 0
}
# Субкоманда от ПК: ТОЛЬКО очистка невыбранного альта и выход (до заливки тяжёлых бинарей).
if [ "${1:-}" = purge-alt ]; then purge_unselected_alt; exit 0; fi

# ============================================================================
# 0. ПРЕДВАРИТЕЛЬНЫЕ ПРОВЕРКИ
# ============================================================================
log "Проверяю окружение..."

if [ "$(id -u)" -ne 0 ]; then
    err "Скрипт должен запускаться от root. Текущий пользователь: $(whoami)"
    exit 1
fi

mkdir -p "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN"

# ИМЕНА ПРОШЛОЙ ЭПОХИ В /tmp — ДО ПЕРВОГО ШАГА. Переустановка идёт ПОВЕРХ работающей системы:
# демоны живы и держат пидфайлы под старыми именами, а код на диске уже новый и ищет новые
# (разбор — в шапке ram-lib.sh). Сорсим свою копию — она приехала вместе с этим файлом.
# В подоболочке: у этого файла `set -e`, а провалившийся `.` фатален и без него — перенос имён
# не тот повод, чтобы установка не началась вовсе (тот же довод в boot.sh).
if [ -f "$ENODIA_DIR/ram-lib.sh" ]; then ( . "$ENODIA_DIR/ram-lib.sh"; ram_migrate ) 2>/dev/null || true; fi
chmod 700 "$ENODIA_STATE" 2>/dev/null || true
chmod 755 "$ENODIA_BIN" 2>/dev/null || true
# Суммы пакета (.pkg-sums) описывают набор, который поставил ПАКЕТ. Установка НЕ из пакета (руками по SSH поверх `--push`)
# кладёт исходники с комментариями — сверка «Целостности» с прежними суммами сказала бы «всё расходится». Снимаем: без них
# сверка идёт по суммам репо. Из пакета (INSTALL_FROM_PKG: обновление и установка с ПК) суммы только что положил pkg-install.sh.
if [ -z "$INSTALL_FROM_PKG" ]; then rm -f "$ENODIA_DIR/.pkg-sums" 2>/dev/null || true; fi
# Кэш манифеста бинарей в настройках (`.bin-manifest`, качался с GitHub) — до 30.09.2026: манифест теперь едет в подписанном
# пакете кода и лежит в каталоге кода (разбор у gh-update.sh::BM_FILE). Прежний кэш больше никто не читает и не освежает.
rm -f "$ENODIA_STATE/.bin-manifest" 2>/dev/null || true
# The package removes cheburcheck.sh from code. Retire its local opt-in and answers here.
rm -f "$ENODIA_STATE/.chebur" "$ENODIA_STATE/.chebur-auto" 2>/dev/null || true
if [ ! -L /tmp ]; then
    if [ -L /tmp/enodia-chebur ]; then
        rm -f /tmp/enodia-chebur 2>/dev/null || true
    elif [ -d /tmp/enodia-chebur ] && [ -f "$ENODIA_DIR/mount-lib.sh" ]; then
        ( . "$ENODIA_DIR/mount-lib.sh"
          mount_tree_clear /tmp/enodia-chebur /tmp/enodia-chebur && rm -rf /tmp/enodia-chebur
        ) 2>/dev/null || true
    fi
fi
# …и то же самое ВГЛУБЬ. Двух chmod выше хватало ровно до появления накопителя: exFAT монтируется
# с `dmask=0000`, оттуда 0777 приезжает `cp -rp`-ом на любую ФС, которая права хранит, — и на
# ext4-флешку, и обратно на флеш роутера. На BE7000 02.09.2026 так стали 0777 каталоги `web` и
# `web/cgi-bin`, а CGI оттуда uhttpd запускает ОТ ROOT (проба из-под `nobody` создала там файл).
# Установщик бежит на каждом обновлении — значит это же и чинилка для тех, кто уже попробовал
# накопитель. Политика режимов живёт в store-lib.sh (harden_perms), второй копии тут нет.
# Гард по наличию: apply-scripts обновляет пофайлово, и новый install.sh рядом со старой
# библиотекой — штатно достижимое состояние (тогда просто остаётся прежнее поведение).
if command -v harden_perms >/dev/null 2>&1; then
    harden_perms "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN"
fi
cd "$ENODIA_DIR"

# …и та же роль чинилки — для ХРАНИЛИЩА xray-конфигов. Путь access-лога (`/tmp/xray-access.log`,
# то есть ОЗУ, ~15 МБ/сут) генераторы больше не пишут, но конфиги живут на /data и переживают
# обновление кода: у поставившихся раньше он лежит во ВСЕХ (замер 31.08.2026 — 137 штук), а
# лечился только тот, который поднимают. Разовый прогон дешевле, чем правка на каждом подъёме.
# Гард — по НАЛИЧИЮ файла, не по биту +x (chmod на exFAT = no-op, --push кладёт 644), и `|| true`
# обязателен: выше set -e, а чистка хранилища не повод ронять установку.
if [ -f "$ENODIA_DIR/xray-transport.sh" ]; then
    sh "$ENODIA_DIR/xray-transport.sh" access-purge >/dev/null 2>&1 || true
fi

# ЯЗЫК ПАНЕЛИ ПО УМОЛЧАНИЮ — из env INSTALL_LANG (его шлёт мастер установки, ru|en).
# Зачем: мастер двуязычен, и поставивший роутер английским мастером ждёт английскую панель.
# Язык панели живёт РОВНО в одном месте — строке `lang=` в .prefs (её читают cgi-bin/data →
# panel.js и nf-i18n.sh для писем), поэтому здесь мы лишь кладём НАЧАЛЬНОЕ значение.
# ТОЛЬКО ЕСЛИ ЕГО ЕЩЁ НЕТ: на обновлении человек мог выбрать язык в самой панели, и
# переустановка не имеет права его переучивать. Пусто или незнакомое — не пишем ничего:
# у всех читателей отсутствие строки и так значит ru.
case "$INSTALL_LANG" in
    ru|en)
        _inst_lang=$INSTALL_LANG
        # Defense in depth: never persist lang=en when the modular catalog is present
        # and lang-en is not installed (e.g. EN wizard installing RU-only Lite/Full).
        if [ "$_inst_lang" = en ] && [ -f "$ENODIA_DIR/modules-lib.sh" ]; then
            if ! ( . "$ENODIA_DIR/modules-lib.sh" && mod_code_installed lang-en ) >/dev/null 2>&1; then
                _inst_lang=ru
            fi
        fi
        if ! grep -q '^lang=' "$ENODIA_STATE/.prefs" 2>/dev/null; then
            # ДОПИСЫВАЕМ, а не переписываем — значит обязаны начать со СВОЕЙ строки. Файл без
            # хвостового перевода строки склеил бы наш ключ с чужим (`theme=darklang=en`), и
            # потерялась бы ЧУЖАЯ настройка, а не наша. Свой писатель (cgi-bin/action set_pref)
            # хвост ставит всегда, но файл переживает бэкап, ручную правку и чужие версии.
            # `$(...)` съедает хвостовой перевод строки ⇒ непустой ответ = последним байтом НЕ он.
            if [ -s "$ENODIA_STATE/.prefs" ] && [ -n "$(tail -c 1 "$ENODIA_STATE/.prefs" 2>/dev/null)" ]; then
                printf '\n' >> "$ENODIA_STATE/.prefs"
            fi
            printf 'lang=%s\n' "$_inst_lang" >> "$ENODIA_STATE/.prefs"
        fi
        ;;
esac

# Package installs sweep the resident stores under the switch lock. Both
# entries guard staging here, before inventory or any binary move/start.
if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
    if [ -z "$INSTALL_FROM_PKG" ]; then
        ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BIN="$ENODIA_BIN" \
            sh "$ENODIA_DIR/gh-update.sh" bin-purge || :
    fi
    ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BIN="$ENODIA_BIN" \
        sh "$ENODIA_DIR/gh-update.sh" bin-stage-guard || exit 1
fi

# A PC update brings the three bootstrap programs to every router. On a set without their modules (Lite) they are dead weight, and
# «Компоненты» would open with a plan to complete them that nobody made. The committed receipt decides; without one that speaks for
# THIS code (a pre-modular router holds every module) nothing is dropped.
if [ -f "$ENODIA_DIR/modules-lib.sh" ]; then
    for _ins_bs in byedpi:proto-byedpi nfqws:proto-zapret hev:shared-socks-tun; do
        _ins_bin="$ENODIA_DIR/bin/${_ins_bs%%:*}.user"
        [ -f "$_ins_bin" ] || continue
        if ( . "$ENODIA_DIR/modules-lib.sh" && mod_state_matches && mod_receipt_valid "$ENODIA_STATE/.code-modules" || exit 1
             case " $(mod_field "$ENODIA_STATE/.code-modules" modules) " in *" ${_ins_bs#*:} "*) exit 1 ;; esac ) >/dev/null 2>&1; then
            rm -f "$_ins_bin"
            log "${_ins_bs%%:*}.user не нужен: его компонент не установлен"
        fi
    done
fi

# Что ставим — AmneziaWG / Xray / оба — по наличию конфигов (+ опц. env INSTALL_PROTO
# от be7000.ps1). Это снимает ЖЁСТКОЕ требование awg.conf: возможна установка ТОЛЬКО
# Xray (без AmneziaWG). Гарды [ "$HAVE_AWG" = 1 ] ниже пропускают awg-секции при xray-only.
HAVE_AWG=0;  [ -f "$AWG_CONF" ] && HAVE_AWG=1
HAVE_XRAY=0; ls "$ENODIA_STATE"/xray-configs/*.json >/dev/null 2>&1 && HAVE_XRAY=1
[ -s "$ENODIA_STATE/xray.json" ] && HAVE_XRAY=1
HAVE_HY2=0;  ls "$ENODIA_STATE"/hy2-configs/*.yaml >/dev/null 2>&1 && HAVE_HY2=1
[ -s "$ENODIA_STATE/hysteria.yaml" ] && HAVE_HY2=1
# deferred-config: xray/hy2-ИНФРАСТРУКТУРУ можно поставить БЕЗ её конфига (vless/hy2
# добавят позже — веб-панель «Серверы» или меню «Протокол»). Тогда «есть» = наличие
# БИНАРЯ (стейдж bin/*.user ИЛИ уже установленный), симметрично HAVE_BYEDPI ниже.
# БЕЗОПАСНО без конфига: несущая чисто падает в fail-open (transport.sh up -> 1 -> default
# в table $ROUTE_TABLE НЕ ставится -> прямой режим), а DNS уводится на публичный резолвер
# (секция 3 keyed на ACTIVE_PROTO, не на HAVE_*). Без этого гейт «ничего не найдено» ниже
# блокировал бы установку инфры альта без сервера. HAVE_XRAY/HAVE_HY2 секции обработки
# конфига НЕ гейтят — только гейт-«ничего нет», ACTIVE_PROTO-детект и лог (проверено).
# Установленный бинарь ищем через bin_path: уехавший на внешний накопитель обязан считаться
# установленным, иначе повторная установка сочла бы альт отсутствующим.
{ [ -f "$ENODIA_DIR/bin/xray.user" ] || [ -x "$(bin_path xray)" ]; } && HAVE_XRAY=1
{ [ -f "$ENODIA_DIR/bin/hysteria.user" ] || [ -x "$(bin_path hysteria)" ]; } && HAVE_HY2=1
# ByeDPI (ciadpi) конфига НЕ имеет (DPI-десинк без VPS) — «есть» = бинарь, стейджинговый
# (bin/byedpi.user, ещё не перенесён) ИЛИ уже установленный. Иначе byedpi-only установка
# (нет ни одного конфига) ложно падала бы в гард «ничего не найдено» ниже.
HAVE_BYEDPI=0; { [ -f "$ENODIA_DIR/bin/byedpi.user" ] || [ -x "$(bin_path byedpi)" ]; } && HAVE_BYEDPI=1
# INSTALL_PROTO=none — установка «ТОЛЬКО ПАНЕЛЬ»: раскладываем скрипты, панель и cron, а протоколы
# человек добирает уже в браузере («Компоненты» качает их с GitHub). Транспорта в этот момент нет
# ВООБЩЕ, и это не аварийное состояние, а штатное: роутер работает ровно как сток, наших правил в
# ядре нет (см. transport.sh cmd_configured). Гейт «ничего не найдено» ниже для такой установки —
# ложный: искать нечего по замыслу.
PANEL_ONLY=0
# Форма `if`, а НЕ `[ … ] && PANEL_ONLY=1`: скрипт под `set -e`, и на ОБЫЧНОЙ установке (где
# INSTALL_PROTO пуст) такой страж возвращает 1. На ash роутера он в середине тела выживает, но
# ставить единственный путь всех не-панельных установок в зависимость от квирка незачем.
if [ "$INSTALL_PROTO" = none ]; then PANEL_ONLY=1; fi
# ...НО «только панель» ПОВЕРХ УЖЕ НАСТРОЕННОЙ системы — это НЕ установка с нуля. `enodia.py`
# зовёт нас и как «переустановить/починить», то есть типовой повод — обновить скрипты на рабочем
# роутере. Снять там чужой выбор транспорта значит уронить работающий VPN, причём ХУЖЕ, чем
# честным сносом: правила ядра и демоны остаются в живых, а `.transport` пропадает ⇒ сторож
# считает роутер ненастроенным и замолкает (не проверяет health, не делает failover, не уводит
# в fail-open), heal после ребута ничего не поднимает, а панель пишет «Протокол не выбран» при
# живом туннеле. Поэтому: транспорт выбран — не трогаем НИЧЕГО из его хозяйства (флаг, DNS,
# маркировку, несущую), ставим только скрипты, панель и cron. Владелец ответа один — оркестратор;
# код 2 (старая копия скрипта) = «настроен», то есть ведём себя осторожно.
KEEP_TRANSPORT=0
if [ "$PANEL_ONLY" = 1 ] && [ -f "$ENODIA_DIR/transport.sh" ]; then
    sh "$ENODIA_DIR/transport.sh" configured >/dev/null 2>&1 && _kt=0 || _kt=$?
    if [ "$_kt" != 1 ]; then KEEP_TRANSPORT=1; fi
fi
if [ "$PANEL_ONLY" = 0 ] && [ "$HAVE_AWG" = 0 ] && [ "$HAVE_XRAY" = 0 ] && [ "$HAVE_HY2" = 0 ] && [ "$HAVE_BYEDPI" = 0 ]; then
    err "Не найдено ни $AWG_CONF, ни xray-/hy2-конфигов, ни byedpi-бинаря."
    err "Положите awg.conf (AmneziaWG) и/или альт-конфиг (Xray/Hysteria2) либо bin/byedpi.user и запустите снова."
    err "Нужна установка без транспорта (только веб-панель) — запустите с INSTALL_PROTO=none."
    exit 1
fi
# Активный транспорт: awg (если awg.conf), иначе xray, иначе hy2, иначе byedpi. Переопределяется env INSTALL_PROTO.
if [ "$HAVE_AWG" = 1 ]; then ACTIVE_PROTO=awg; elif [ "$HAVE_XRAY" = 1 ]; then ACTIVE_PROTO=xray; elif [ "$HAVE_HY2" = 1 ]; then ACTIVE_PROTO=hy2; else ACTIVE_PROTO=byedpi; fi
[ -n "$INSTALL_PROTO" ] && ACTIVE_PROTO="$INSTALL_PROTO"
if [ "$PANEL_ONLY" = 1 ] && [ "$KEEP_TRANSPORT" = 1 ]; then
    ok "Режим: ТОЛЬКО ПАНЕЛЬ поверх настроенной системы — транспорт и его правила не трогаю"
elif [ "$PANEL_ONLY" = 1 ]; then
    ok "Режим: ТОЛЬКО ПАНЕЛЬ — транспорт не активируем, протоколы добираются в браузере"
else
    ok "Ставим: AmneziaWG=$HAVE_AWG, Xray=$HAVE_XRAY, Hysteria2=$HAVE_HY2, ByeDPI=$HAVE_BYEDPI; активный транспорт = $ACTIVE_PROTO"
fi
# Архитектура — в лог ВСЕГДА: чужие логи с других моделей (BE3600 и т.п.) приходят без неё,
# а это первое, что нужно знать, когда бинари не стартуют.
ok "Роутер: $(uname -m), ядро $(uname -r)"

# ============================================================================
# УСТАНОВКА ПРЕЖНЕЙ ВЕРСИИ РЯДОМ (до ребрендинга каталог звался /data/usr/app/awg)
# ============================================================================
# Мы поставим себя в ДРУГОЙ каталог и заведём СВОИ cron-строки — а прежние никуда не денутся и
# продолжат каждую минуту звать старый heal из старого каталога. Две копии системы разом дерутся
# за одни и те же iptables/ipset/dnsmasq: правила ставит одна, снимает другая, и разобрать это
# по логам почти невозможно — каждая половина уверена, что работает правильно.
# ОТКАЗЫВАЕМСЯ, А НЕ ЧИСТИМ САМИ. Снять прежнюю установку умеет только её собственный
# uninstall.sh: он знает свои имена цепочек, сетов и cron-строк, а мы — уже нет. Запускать чужой
# код из установщика — это выполнять то, чего мы в этой версии не выпускали; тихо оставить как
# есть — отдать человеку роутер с двумя хозяевами. Честный ответ здесь один: остановиться и
# сказать, чем это снимается.
# Признаков ДВА, и второй важнее. Вред создаёт не файл, а ЖИВАЯ cron-строка на старый каталог:
# именно она каждую минуту поднимает вторую копию. Каталог без uninstall.sh (частично удалённый
# руками, очень старая сборка) первый признак пропустил бы, а cron продолжил бы звать прежний
# heal — то есть гард молчал бы ровно в том случае, ради которого он и написан.
LEGACY_DIR=/data/usr/app/awg
_legacy=0
if [ -f "$LEGACY_DIR/uninstall.sh" ]; then _legacy=1; fi
if grep -qF "$LEGACY_DIR/" /etc/crontabs/root 2>/dev/null; then _legacy=1; fi
if [ "$LEGACY_DIR" != "$ENODIA_DIR" ] && [ "$_legacy" = 1 ]; then
    err "На роутере стоит ПРЕЖНЯЯ версия — $LEGACY_DIR (каталог переехал при ребрендинге)."
    err "Две копии разом дерутся за iptables и cron, поэтому ставить поверх нельзя."
    err "Снимите прежнюю — панель: «Настройки» → «Удаление» → «Удалить всё»,"
    err "либо по SSH:  sh $LEGACY_DIR/uninstall.sh purge"
    err "После этого запустите установку заново."
    exit 1
fi

# Проверяем интернет. TCP-проба (curl) надёжнее ICMP: ping не пройдёт, если трафик к
# 1.1.1.1 уже маркирован в туннель (xray несёт через SOCKS, а SOCKS не передаёт ICMP;
# при awg — через awg0), либо провайдер режет ICMP. Фолбэк на ping — для сетей, где
# curl к этим хостам закрыт.
# ВТОРОЙ ЗАХОД — С БИНДОМ К WAN, и без него проверка ВРЁТ (разбор со скрином тестера 14.08.2026).
# Все три пробы выше едут ровно теми путями, которые ломает ПРОШЛАЯ установка: 1.1.1.1 и 8.8.8.8
# лежат в iplist_set ⇒ маркируются в table 1000, то есть в туннель; имя gstatic резолвится нашим
# dnsmasq, а его upstream заперт туда же (при «Шифрованном DNS» — единственный, через прокси).
# Мёртвая несущая + живой провайдер = все три промаха, и человек читал «подключи WAN-кабель» при
# воткнутом кабеле, а установку, которая это и чинит, инсталлер отказывался начинать.
# Бинд к WAN обходит `ip rule` (SO_BINDTODEVICE решает раньше таблиц) — инвариант проекта: фолбэк
# «в обход туннеля» обязан биндиться, иначе он не в обход.
# ЗАХОД ОБЯЗАН БЫТЬ БЕЗ TLS-ВЕРИФИКАЦИИ (`-k`) И С ПИНГОМ-ФОЛБЭКОМ. Замерено на AX3600 (ядро 4.4,
# CA-бандл Feb 2023, OpenSSL 1.0.2q 2018): ЛЮБОЙ `curl https://…` там даёт rc=60 «unable to get
# local issuer certificate» — и по туннелю, и по WAN, при живом интернете. То есть на старых сборках
# обе прямые https-пробы выше бесполезны ВСЕГДА, а WAN-заход через https повторял бы их судьбу и
# «спасал» ровно там, где спасать не от чего. Мы проверяем ДОСТИЖИМОСТЬ, а не подлинность узла ⇒
# `-k` тут не ослабление (тот же приём уже у закачек списков), а `ping -I` закрывает случай, когда
# TCP/443 к 1.1.1.1 режет провайдер.
WAN_IF=$(wan_iface)   # владелец имени — ip-lib.sh (шим в шапке)
if curl -fsSk --max-time 5 -o /dev/null https://1.1.1.1 2>/dev/null || \
   curl -fsSk --max-time 5 -o /dev/null https://www.gstatic.com/generate_204 2>/dev/null || \
   ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
    ok "Интернет на роутере есть"
elif [ -n "$WAN_IF" ] && { curl -fsSk --max-time 5 --interface "$WAN_IF" -o /dev/null https://1.1.1.1 2>/dev/null || \
                           ping -I "$WAN_IF" -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; }; then
    warn "Интернет ЕСТЬ (проверено через $WAN_IF), но трафик роутера заворачивается в неработающий туннель"
    warn "— это следы прошлой установки. Продолжаю: установка их перезапишет."
elif [ -n "$INSTALL_FROM_PKG" ]; then
    # Из пакета (обновление с GitHub И установка с ПК — путь один) отказывать ПОЗДНО: файлы уже новые, и оборванный
    # установщик оставил бы cron и бутстрап прежними. И незачем: пакету сеть не нужна — ПК привёз его в архиве.
    warn "Нет интернета на роутере: панель встанет, но протоколы и списки ей качать будет неоткуда, пока не появится связь."
    warn "Кабель на месте, а связи нет? Похоже на правила прошлой установки — снимите её (панель → «Удаление») и повторите."
else
    err "Нет интернета на роутере. Подключите WAN-кабель/проверьте настройки."
    err "Кабель на месте? Тогда снимите прошлую установку (в панели «Удаление» либо enodia-setup.bat) и повторите:"
    err "её правила могли остаться и уводить трафик роутера в туннель, которого больше нет."
    exit 1
fi

# ============================================================================
# 0.1–0.2 Normalize the working pair before starting AWG.
if [ "$HAVE_AWG" = 1 ]; then
    ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" sh "$ENODIA_DIR/transport.sh" select-awg-prepare ||
        { err "Не удалось подготовить конфиги AmneziaWG."; exit 1; }
fi

# =============================================================================
# 0.2b АРХИТЕКТУРА БИНАРЕЙ: наши bin/*.user vs этот роутер
# ============================================================================
# В $ENODIA_DIR/bin/ приезжает набор ОДНОЙ арки: ПК-сторона (enodia.py) опознаёт роутер и
# льёт bin/arm64/ или bin/armv7/ уже плоско, сюда — значит этот гард ловит не «набор один
# на всех», а РАССОГЛАСОВАНИЕ (лили не тем путём, ручная копия, старый снимок с одним
# набором). Если арка не та — execve отдаёт ENOEXEC, и busybox ash молча берётся читать
# ELF как СКРИПТ, печатая «line 0: syntax error: unexpected word». Раньше этот текст
# уезжал внутрь ok "... ($(бинарь --version))",
# т.е. установка РАПОРТОВАЛА УСПЕХ, гоняла полный fw3 reload и падала только через 30 с
# на ожидании awg0 — с ложным диагнозом «проверь awg.conf, ключи и endpoint VPS» (лог
# тестера на BE3600, 2026-07-15: два полных прогона, причина ни разу не названа).
# Отказываем СРАЗУ, до первого mv, и называем настоящую причину.
#
# КАК: сравниваем поле e_machine (байты 18-19 ELF-заголовка) нашего бинаря и заведомо
# рабочего /bin/busybox. Какой именно там код — знать не нужно, важно «совпало/нет».
# `od` в busybox НЕТ (грабля) → 2 байта достаём через dd и сравниваем cmp. Нет dd/cmp
# или busybox не читается — гард молча пропускаем (fail-open: не мешать установке там,
# где мы просто не смогли проверить).
_elf_machine() { dd if="$1" of="$2" bs=1 skip=18 count=2 2>/dev/null; }
bin_arch_matches() {
    _ref=/bin/busybox
    [ -r "$_ref" ] || return 0
    command -v dd >/dev/null 2>&1 || return 0
    command -v cmp >/dev/null 2>&1 || return 0
    # Все bin/*.user собраны под одну арх ⇒ достаточно первого попавшегося.
    _probe=""
    for _f in "$ENODIA_DIR"/bin/*.user; do
        if [ -f "$_f" ]; then _probe="$_f"; break; fi
    done
    [ -n "$_probe" ] || return 0
    _elf_machine "$_ref" /tmp/.enodia-arch-ref.$$ || return 0
    _elf_machine "$_probe" /tmp/.enodia-arch-bin.$$ || return 0
    if cmp -s /tmp/.enodia-arch-ref.$$ /tmp/.enodia-arch-bin.$$; then _rc=0; else _rc=1; fi
    rm -f /tmp/.enodia-arch-ref.$$ /tmp/.enodia-arch-bin.$$
    return $_rc
}
if ! bin_arch_matches; then
    err "Бинари bin/*.user НЕ подходят к архитектуре этого роутера — установка невозможна."
    err "Роутер: $(uname -m); в bin/ лежит набор под ДРУГУЮ арку."
    err "Ядро откажется их запускать (ENOEXEC), busybox напечатает «syntax error» вместо"
    err "версии, и туннель не поднимется. Наборы собраны под arm64 и armv7 — ПК-сторона"
    err "(enodia.py) выбирает нужный сама; сюда, похоже, приехал не тот. Переустановите с ПК."
    err "Пришлите разработчику: uname -a; cat /proc/cpuinfo"
    exit 1
fi

# ============================================================================
# 0.3 ПОДКЛАДЫВАЕМ ПОЛЬЗОВАТЕЛЬСКИЕ БИНАРНИКИ (если есть)
# ============================================================================
# Если ты собрал свежие amneziawg-go и awg вручную (нужно для AWG 2.0 —
# поля S3/S4, диапазоны H1=N-M, заполненные I1) и положил их в
#   $ENODIA_DIR/bin/amneziawg-go.user
#   $ENODIA_DIR/bin/awg.user
# мы их установим. вендорный awg_setup.sh проверяет наличие бинарников
# через "AmneziaWG binaries exist" — и НЕ перезатрёт их.
#
# Как собрать — см. инструкцию (Приложение Г, раздел "Сборка бинарников").
# ----------------------------------------------------------------------------
# mv (rename на том же ФС), НЕ cp. ЗАЧЕМ (бюджет флеша /data ~20 МБ): cp оставлял ВТОРУЮ
# копию (bin/*.user + рабочий бинарь) до чистки 7.5 → на awg+<альт> пик (amneziawg-go.user
# 4.85 + xray.user 7.75 в bin/ ОДНОВРЕМЕННО + удвоение awg при cp) НЕ влезал в 20 МБ → cp
# обрывался «No space» и оставлял ОБРЕЗАННЫЙ бинарь (rename так не умеет: либо весь файл,
# либо никак). Теперь awg-бинари переносятся как xray/hev — без удвоения и без риска обрезка.
# Источник bin/*.user — в git/payload, зальётся при следующей установке (7.5 уже не нужна
# для awg, но безвредна).
if [ "$HAVE_AWG" = 1 ] && [ -f "$ENODIA_DIR/bin/amneziawg-go.user" ]; then
    log "Найден пользовательский amneziawg-go.user, ставлю (mv, без удвоения флеша)..."
    mv "$ENODIA_DIR/bin/amneziawg-go.user" "$ENODIA_BIN/amneziawg-go"
    chmod +x "$ENODIA_BIN/amneziawg-go"
    ok "amneziawg-go установлен ($("$ENODIA_BIN/amneziawg-go" --version 2>&1 | head -1))"
fi
if [ "$HAVE_AWG" = 1 ] && [ -f "$ENODIA_DIR/bin/awg.user" ]; then
    log "Найден пользовательский awg.user, ставлю (mv, без удвоения флеша)..."
    mv "$ENODIA_DIR/bin/awg.user" "$ENODIA_BIN/awg"
    chmod +x "$ENODIA_BIN/awg"
    ok "awg установлен ($("$ENODIA_BIN/awg" --version 2>&1 | head -1))"
fi

# Xray + tun2socks (hev) — альт-транспорт (Фаза 1). ВАЖНО про бюджет флеша: /data
# всего ~20 МБ, а xray.user ~8.2 МБ. Если cp'нуть (как amneziawg-go), на момент
# установки была бы ВТОРАЯ копия (+8.2 МБ) → пик не влезает. Поэтому xray/hev
# переносим ЧЕРЕЗ mv (rename на том же ФС = без удвоения места). Источник bin/*.user
# в git/payload → при следующей установке зальётся снова. xray-configs/ — для
# vless/JSON-конфигов (be7000.ps1). Наличие бинарей необязательно: awg-only установка
# просто пропустит этот блок.
# bin_install (store-lib.sh) вместо mv+chmod: он же решает, куда класть (флеш или внешний
# накопитель) и сносит копию с другой стороны — «копия ровно одна». Без накопителя это ТОТ ЖЕ
# mv на то же место.
if [ -f "$ENODIA_DIR/bin/xray.user" ]; then
    log "Найден xray.user, ставлю (mv, без удвоения флеша)..."
    put_bin "$ENODIA_DIR/bin/xray.user" xray
    ok "xray установлен ($("$(bin_path xray)" version 2>&1 | head -1))"
fi
if [ -f "$ENODIA_DIR/bin/hev.user" ]; then
    log "Найден hev.user (tun2socks), ставлю..."
    put_bin "$ENODIA_DIR/bin/hev.user" hev
    ok "hev (tun2socks) установлен"
fi
# Hysteria2-клиент — альт-транспорт ВМЕСТО xray (на флеше живёт один альт). mv (без
# удвоения флеша), как xray. Заливается ТОЛЬКО при выборе hy2 (be7000.ps1 шлёт лишь
# нужный bin/*.user) → при xray-установке этого файла нет и блок пропускается.
if [ -f "$ENODIA_DIR/bin/hysteria.user" ]; then
    log "Найден hysteria.user, ставлю (mv, без удвоения флеша)..."
    put_bin "$ENODIA_DIR/bin/hysteria.user" hysteria
    ok "hysteria установлен"
fi
# ByeDPI (ciadpi) — альт-транспорт БЕЗ VPS (DPI-десинк, ~0.3 МБ). mv как остальные альты;
# заливается ТОЛЬКО при выборе byedpi (be7000.ps1 шлёт нужный bin/*.user). Конфиг не нужен.
if [ -f "$ENODIA_DIR/bin/byedpi.user" ]; then
    log "Найден byedpi.user (ciadpi, DPI-десинк), ставлю..."
    command -v bin_check_exec >/dev/null 2>&1 || { err "Не удалось проверить доступ к ByeDPI: обновите скрипты"; exit 1; }
    put_bin "$ENODIA_DIR/bin/byedpi.user" byedpi
    ok "byedpi (ciadpi) установлен"
fi
# nfqws (zapret) — ОРТОГОНАЛЬНЫЙ транспорт (DPI-десинк через NFQUEUE, alt-ось НЕ занимает), ~0.13 МБ.
# Льётся при любом протоколе (be7000 шлёт всегда). Управляется zapret.sh (опционален, OFF по умолчанию).
if [ -f "$ENODIA_DIR/bin/nfqws.user" ]; then
    log "Найден nfqws.user (zapret, DPI-десинк направо), ставлю..."
    put_bin "$ENODIA_DIR/bin/nfqws.user" nfqws
    ok "nfqws (zapret) установлен"
fi
# https-dns-proxy (DoH) — локальный DoH-прокси для опции «Шифрованный DNS», OFF по умолчанию
# (управляется doh-lib.sh + панелью). Собран под ОБЕ арки (bin/arm64 и bin/armv7, см. bin-manifest.txt).
if [ -f "$ENODIA_DIR/bin/https-dns-proxy.user" ]; then
    log "Найден https-dns-proxy.user (DoH-прокси), ставлю..."
    mv "$ENODIA_DIR/bin/https-dns-proxy.user" "$ENODIA_BIN/https-dns-proxy"
    chmod +x "$ENODIA_BIN/https-dns-proxy"
    ok "https-dns-proxy (DoH) установлен"
fi
# The one-shot DNS helper belongs to the encrypted-DNS component, not a daemon.
if [ -f "$ENODIA_DIR/bin/dnsq.user" ]; then
    mv "$ENODIA_DIR/bin/dnsq.user" "$ENODIA_BIN/dnsq" && chmod +x "$ENODIA_BIN/dnsq"
fi
# dot-proxy (DoT) — наш DNS-over-TLS форвардер (RFC 7858), альтернативный ПРОТОКОЛ того же слоя
# «Шифрованный DNS» (пикер в панели). Статик mbedTLS под обе арки, ~300 КБ, OFF по умолчанию.
if [ -f "$ENODIA_DIR/bin/dot-proxy.user" ]; then
    log "Найден dot-proxy.user (DoT-прокси), ставлю..."
    mv "$ENODIA_DIR/bin/dot-proxy.user" "$ENODIA_BIN/dot-proxy"
    chmod +x "$ENODIA_BIN/dot-proxy"
    ok "dot-proxy (DoT) установлен"
fi
# quic-dns-proxy (DoQ, DoH3) — our DNS-over-QUIC / DNS-over-HTTP/3 forwarder, the QUIC protocols of the same layer; its own component
# («DoQ и DoH3», packages.sh `quic`) on its own TLS stack (wolfSSL), ~350 KB, OFF by default.
if [ -f "$ENODIA_DIR/bin/quic-dns-proxy.user" ]; then
    log "Найден quic-dns-proxy.user (DoQ и DoH3), ставлю..."
    mv "$ENODIA_DIR/bin/quic-dns-proxy.user" "$ENODIA_BIN/quic-dns-proxy"
    chmod +x "$ENODIA_BIN/quic-dns-proxy"
    ok "quic-dns-proxy (DoQ и DoH3) установлен"
fi
# panel-tls (HTTPS панели) — наш TLS-терминатор перед uhttpd панели (статик mbedTLS, ~290 КБ).
# Стоковый uhttpd свой HTTPS не поднимет: он грузит крипто плагином libustream-ssl, которого в
# прошивке нет, а собранный нами не заводится (вендорски патченый struct ustream — см. web-ui.sh).
# OFF по умолчанию, включается вербом web-ui.sh tls-on из панели.
if [ -f "$ENODIA_DIR/bin/panel-tls.user" ]; then
    log "Найден panel-tls.user (HTTPS панели), ставлю..."
    mv "$ENODIA_DIR/bin/panel-tls.user" "$ENODIA_BIN/panel-tls"
    chmod +x "$ENODIA_BIN/panel-tls"
    ok "panel-tls (HTTPS панели) установлен"
fi
# dns-filter (фильтр по категориям) — DNS-фильтр «ограничено» расписаний доступа (static musl, ~40 KB). Runs only while some
# device is limited; the schedule tick starts and stops it.
if [ -f "$ENODIA_DIR/bin/dns-filter.user" ]; then
    log "Найден dns-filter.user (фильтр по категориям), ставлю..."
    mv "$ENODIA_DIR/bin/dns-filter.user" "$ENODIA_BIN/dns-filter"
    chmod +x "$ENODIA_BIN/dns-filter"
    ok "dns-filter (фильтр по категориям) установлен"
fi
# ИТОГ ПО БИНАРЯМ — ОБЯЗАТЕЛЕН. Десять блоков выше гейтятся на СТЕЙДЖ-файл `bin/<имя>.user`, а
# ставится бинарь через `mv`/bin_install, то есть стейдж ИСЧЕЗАЕТ. Ветки else у блоков нет ⇒
# отсутствие строки «[ OK ] X установлен» НЕОТЛИЧИМО от успеха: повторный прогон установщика (или
# неполный payload с ПК) молча пропускает всё подряд, а лог выглядит ровно как при удачной
# установке. Отсюда и жалоба «половину пакетов будто не видит». Печатаем ФАКТ, и спрашиваем его у
# bin_path — он знает про внешний накопитель, поэтому «нет на /data» ≠ «нет вообще».
_have=""; _miss=""
for _b in amneziawg-go awg xray hev hysteria byedpi nfqws https-dns-proxy dot-proxy quic-dns-proxy dnsq panel-tls dns-filter; do
    if [ -x "$(bin_path "$_b")" ]; then _have="$_have $_b"; else _miss="$_miss $_b"; fi
done
ok "Бинари на роутере:${_have:- (ни одного!)}"
# «Не установлены» — предупреждение ровно там, где отсутствие бинаря НЕОЖИДАННО (ставили набор,
# а половина не доехала). На установке «только панель» отсутствие xray/hysteria/DoH/TLS — это
# ЗАМЫСЕЛ, а не сбой: их добирают в браузере, и жёлтая строка про пять «не установленных»
# компонентов пугала бы человека ровно на том экране, где всё идёт правильно.
if [ -n "$_miss" ]; then
    if [ "$PANEL_ONLY" = 1 ]; then log "Остальное ставится из панели («Компоненты»):$_miss"
    else warn "Не установлены:$_miss"; fi
fi

# `|| true` тут не украшение: под `set -e` страж-идиома `[ -f x ] && cmd` — ПРОСТАЯ команда, и при
# отсутствии файла она возвращает 1, роняя установщик НА МЕСТЕ (грабля проекта). Ровно эти файлы
# приезжают с ПК, и неполная папка payload'а обрывала бы установку здесь — за десяток секций до
# cron, панели и подъёма транспорта.
[ -f "$ENODIA_DIR/xray-transport.sh" ] && chmod +x "$ENODIA_DIR/xray-transport.sh" || true
[ -f "$ENODIA_DIR/transport-hy2.sh" ] && chmod +x "$ENODIA_DIR/transport-hy2.sh" || true
[ -f "$ENODIA_DIR/transport-byedpi.sh" ] && chmod +x "$ENODIA_DIR/transport-byedpi.sh" || true
[ -f "$ENODIA_DIR/byedpi-test.sh" ] && chmod +x "$ENODIA_DIR/byedpi-test.sh" || true
[ -f "$ENODIA_DIR/zapret.sh" ] && chmod +x "$ENODIA_DIR/zapret.sh" || true
mkdir -p "$ENODIA_STATE/xray-configs" "$ENODIA_STATE/hy2-configs"

# Подсказка для AWG 2.0. Гард HAVE_AWG обязателен: при установке без awg.conf (xray/hy2/byedpi)
# оба grep'а печатали в лог «No such file or directory» — установка выглядит сломанной на ровном месте.
if [ "$HAVE_AWG" = 1 ] && { grep -qE '^(S3|S4)\s*=' "$AWG_CONF" || grep -qE '^H[1-4]\s*=\s*[0-9]+-[0-9]+' "$AWG_CONF"; }; then
    if [ ! -x "$ENODIA_BIN/amneziawg-go" ] || [ ! -x "$ENODIA_BIN/awg" ]; then
        warn "Конфиг AWG 2.0 (есть S3/S4 или диапазон H), но нет рабочих бинарников"
        warn "AmneziaWG. Вендорный awg_setup.sh их БОЛЬШЕ НЕ качает (старые версии с"
        warn "github ломали S3/S4) — он просто упадёт с exit 1, awg0 не поднимется."
        warn "Соберите бинарники по инструкции (Приложение Г) и положите в"
        warn "$ENODIA_DIR/bin/{amneziawg-go.user,awg.user}, потом перезапустите этот скрипт."
        warn "Альтернатива: добавьте на VPS протокол AmneziaWG Legacy и используйте его конфиг."
    fi
fi

# ============================================================================
# 1. УСТАНОВКА AMNEZIA WG (СКРИПТ ШАЛИНА) — только при HAVE_AWG (есть awg.conf).
# При xray-only вся секция пропускается: awg0 не нужен.
# ...и ЦЕЛИКОМ пропускается в режиме «только панель» — В ТОМ ЧИСЛЕ когда awg.conf на флеше лежит.
# Секция не безобидна: она зовёт `awg_setup.sh`, а тот КОНЧАЕТСЯ `/etc/init.d/firewall reload` =
# сносом ВСЕХ iptables, и она же выходит с кодом 1, если awg0 не встал за 30 с. В панельном режиме
# оба исхода — чужие: транспорт мы не активируем (heal, сторож и repair судят об этом по пустому
# `.transport`), поэтому подъём awg0 «на всякий случай» противоречит собственному обещанию секции 5
# («роутер работает как сток»), а на ПЕРЕустановке поверх настроенного роутера (KEEP_TRANSPORT)
# он ещё и смывает правила ЖИВОГО альта — при выбранном xray/hy2 awg0 законно опущен, и `ip link
# show awg0` тут промахивается ВСЕГДА. Цена промаха — снос цепочек + глобальный `conntrack -F`
# на переигрыше, а при неудачном подъёме — обрыв установки ДО регистрации cron, то есть роутер
# без сторожа. Ни один сценарий панельной установки awg0 не требует: несущую поднимает панель,
# когда человек выберет протокол.
# ============================================================================
FW3_WIPED=0     # выставит секция 1, если реально звали awg_setup.sh (он делает fw3 reload)
if [ "$HAVE_AWG" = 1 ] && [ "$PANEL_ONLY" = 0 ] && [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
log "Проверяю установщик AmneziaWG (awg_setup.sh, вендорится с бандлом)..."

# awg_setup.sh теперь ВЕНДОРИТСЯ: лежит в репо и едет в пакете кода вместе
# с остальными скриптами (update-manifest.txt) ДО запуска этого
# скрипта — github убран из критического пути установки. Если файла почему-то нет
# (напр. ручной запуск install.sh без бандла) — это ошибка установки:
# НЕ тянем с сети, просим перезалить (историч. источник — $INSTALL_SCRIPT_URL).
if [ ! -f "$ENODIA_DIR/awg_setup.sh" ]; then
    err "awg_setup.sh не найден в $ENODIA_DIR — он поставляется с установщиком (вендорится)."
    err "Перезалейте файлы бандла. Историч. источник: $INSTALL_SCRIPT_URL"
    exit 1
fi
chmod +x "$ENODIA_DIR/awg_setup.sh"
ok "Установщик AWG на месте (вендорится с бандлом, github не нужен)"

# Запускаем установщик AWG. Он сам:
# - скачивает amneziawg-go под нужную архитектуру
# - создаёт интерфейс awg0
# - поднимает его на основе awg.conf
# - вешает в автозапуск
log "Запускаю установщик AmneziaWG (может занять 1-2 минуты)..."
if ! ip link show awg0 >/dev/null 2>&1; then
    # ПОСЛЕДНЯЯ строка awg_setup.sh — `/etc/init.d/firewall reload`, то есть СНОС ВСЕХ iptables:
    # цепочки apply-bypass (вырезы/порты/устройства/KEEP), jump ENODIA_ZAPRET, FORWARD и маршруты
    # доп-выходов, PANEL_WAN(+hairpin), VPNSRV_* «доступа домой». Мы вернём ниже только ЯДРО
    # (mark-core) и несущую, поэтому помечаем факт сноса и в секции 5b просим канонический
    # переигрыш. На ПЕРВОЙ установке это no-op, а вот ПЕРЕустановка поверх настроенного роутера
    # без него оставляла всё перечисленное мёртвым до ребута — при том что панель показывала
    # «включено». proto-install.sh и transport-awg.sh этот переигрыш делают, установщик — нет.
    FW3_WIPED=1
    sh "$ENODIA_DIR/awg_setup.sh" || {
        err "Установщик AWG завершился с ошибкой"
        err "Откройте $ENODIA_DIR/awg_setup.sh глазами, разберитесь с конфигом"
        exit 1
    }
    ok "AmneziaWG установлен"
else
    ok "Интерфейс awg0 уже поднят, переустановку пропускаю"
fi

# Ждём, пока интерфейс поднимется
log "Жду поднятия awg0..."
for i in $(seq 1 30); do
    if ip link show awg0 >/dev/null 2>&1; then
        ok "awg0 поднят"
        break
    fi
    sleep 1
done

if ! ip link show awg0 >/dev/null 2>&1; then
    err "awg0 не появился за 30 секунд. Проверьте awg.conf, ключи и endpoint VPS."
    err "Команда для диагностики: ip a; cat $ENODIA_STATE/awg_setup.log (если есть)"
    exit 1
fi

# Проверяем handshake (если хотя бы один пир ответил — туннель работает)
log "Проверяю handshake с VPS..."
sleep 3
if command -v wg >/dev/null 2>&1; then
    WG_CMD="wg"
elif command -v amnezia-wg >/dev/null 2>&1; then
    WG_CMD="amnezia-wg"
elif [ -x "$ENODIA_BIN/awg" ]; then
    # ВАЖНО: CLI-утилита это awg (amneziawg-tools), а НЕ amneziawg-go — последний
    # это ДЕМОН и на 'show' печатает "Usage: amneziawg-go ... INTERFACE-NAME" и
    # выходит. Раньше тут стоял amneziawg-go → проверка handshake в установке
    # всегда печатала Usage впустую (видно в логах установки на железе).
    WG_CMD="$ENODIA_BIN/awg"
fi

if [ -n "$WG_CMD" ]; then
    "$WG_CMD" show awg0 2>/dev/null || warn "Не удалось получить wg show, но интерфейс есть"
fi
elif [ "$HAVE_AWG" = 1 ] && [ "$PANEL_ONLY" = 0 ]; then
    # VPN ВЫКЛЮЧЕН ВРУЧНУЮ (переустановка поверх роутера с флагом): awg0 при флаге не рождается (awg_setup.sh отказывает сам —
    # daemon-lib.sh::carrier_barred), и прежде установка обрывалась здесь «Установщик AWG завершился с ошибкой» (ревью ветки, круг 3).
    # Поднимет «Включить VPN» — тем же путём, что после ребута.
    log "VPN выключен вручную — awg0 не поднимаю (поднимется при включении VPN)"
elif [ "$HAVE_AWG" = 1 ]; then
    # Сюда попадаем только панельным режимом (гейт выше): конфиг на флеше есть, а поднимать его
    # нечем и незачем. Говорим об этом ВСЛУХ — молчание читалось бы как «установщик не заметил
    # awg.conf», и человек полез бы искать несуществующую поломку.
    log "Только панель: awg.conf на флеше есть, но awg0 не трогаю — протокол включают в браузере"
fi   # /HAVE_AWG (конец секции 1: установка/подъём awg0)

# ============================================================================
# 2. УСТАНОВКА IPSET (если нет)
# ============================================================================
log "Проверяю наличие ipset..."

if ! command -v ipset >/dev/null 2>&1; then
    warn "ipset не найден, пробую установить через opkg..."
    if command -v opkg >/dev/null 2>&1; then
        opkg update || warn "opkg update не удался, продолжаю"
        opkg install ipset || {
            err "Не удалось установить ipset через opkg."
            err "Ставьте вручную через Entware или ImmortalWrt репо."
            exit 1
        }
    else
        err "opkg недоступен. ipset нужно поставить вручную."
        exit 1
    fi
fi
ok "ipset на месте: $(ipset --version | head -1)"

# Создаём ipset (идемпотентно)
if ! ipset list -n | grep -q "^${ENODIA_LIST_NAME}$"; then
    ipset create "$ENODIA_LIST_NAME" hash:net family inet hashsize 1024 maxelem 1000000
    ok "ipset $ENODIA_LIST_NAME создан"
else
    ok "ipset $ENODIA_LIST_NAME уже существует"
fi

# ============================================================================
# 3. НАСТРОЙКА DNSMASQ
# ============================================================================
# Используем упрощённый upstream: no-resolv + server=1.1.1.1/8.8.8.8 (через
# туннель). Если нужен полноценный DoH — подними cloudflared или dnscrypt-proxy
# и укажи server=127.0.0.1#5053.
# ----------------------------------------------------------------------------
log "Настраиваю dnsmasq..."

mkdir -p "$DNSMASQ_DIR"

# Подключаем директорию conf-dir в основной конфиг
if ! grep -q "^conf-dir=$DNSMASQ_DIR" "$DNSMASQ_CONF" 2>/dev/null; then
    echo "" >> "$DNSMASQ_CONF"
    echo "# Подключение split-tunnel конфигов (добавлено Enodia)" >> "$DNSMASQ_CONF"
    echo "conf-dir=$DNSMASQ_DIR,*.conf" >> "$DNSMASQ_CONF"
    ok "conf-dir добавлен в $DNSMASQ_CONF"
else
    ok "conf-dir уже подключён"
fi

# DNS: подменяем upstream на DNS внутри VPN-туннеля.
# КРИТИЧНО: некоторые провайдеры подменяют DNS-ответы (DNS-спуфинг) для части
# доменов, возвращая адрес-заглушку. Прямые 1.1.1.1/8.8.8.8 не спасают —
# провайдер перехватит UDP/53 на пути. Поэтому DNS должен быть внутри туннеля
# и недоступен снаружи.
# У конфигов от Amnezia это обычно 172.29.172.254 — берём его из awg.conf.
DNS_OVERRIDE="$DNSMASQ_DIR/00-upstream.conf"
# ЖИВАЯ копия того же сниппета. Каталога ДВА, и демон читает ОБА всегда: стоковый init на КАЖДОМ
# рестарте делает `cp -a /etc/dnsmasq.d/* /tmp/dnsmasq.d` АДДИТИВНО, без чистки (грабля проекта).
# Значит удаление одной только /etc-копии НИЧЕГО не выключает: `no-resolv` + туннельный резолвер
# продолжают жить в /tmp до ребута, и «вернул стоковый» было бы неправдой ровно там, где сразу
# после нас замолкает сторож. Тот же обход, что в uninstall.sh::step_dnsmasq — по обоим каталогам.
DNS_OVERRIDE_LIVE="/tmp/dnsmasq.d/00-upstream.conf"
if [ "$PANEL_ONLY" = 1 ] && [ "$KEEP_TRANSPORT" = 1 ]; then
    # Переустановка поверх настроенной системы: upstream'ом владеет выбранный транспорт, а не мы.
    ok "DNS upstream: не трогаю — им владеет уже выбранный транспорт"
elif [ "$PANEL_ONLY" = 1 ]; then
    # «Только панель»: транспорта нет — значит нет и владельца upstream'а. Резолвер оставляем
    # СТОКОВЫМ (dnsmasq работает на серверах провайдера из resolv.conf): подменять его нашим
    # файлом означало бы менять поведение роутера ради VPN, которого ещё не настроили. Владелец
    # появится вместе с транспортом — его DNS-сеттер и напишет 00-upstream.conf. Прошлый файл
    # (переустановка поверх) снимаем: он мог указывать в туннель, которого уже нет.
    if [ -f "$DNS_OVERRIDE" ] || [ -f "$DNS_OVERRIDE_LIVE" ]; then
        rm -f "$DNS_OVERRIDE" "$DNS_OVERRIDE_LIVE"
        /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null || true
        ok "DNS upstream: вернул стоковый (снял 00-upstream.conf в /etc и /tmp от прошлой установки)"
    else
        ok "DNS upstream: стоковый (транспорта нет — не трогаю)"
    fi
elif [ "$ACTIVE_PROTO" = xray ] || [ "$ACTIVE_PROTO" = hy2 ] || [ "$ACTIVE_PROTO" = byedpi ]; then
    # Альт-транспорт (xray/hy2/byedpi) несёт DNS публичным резолвером. У xray/hy2 он
    # МАРКИРУЕТСЯ в туннель (<transport>.sh up ниже); у byedpi DNS идёт ПРЯМО (десинк без
    # туннеля) — плагин set_direct_dns это финализирует на up. Здесь — публичная заглушка,
    # чтобы dnsmasq резолвил и до подъёма транспорта. Внутренний Amnezia-DNS при альте недостижим.
    # upstream-own: легаси-путь полной установки (не PANEL_ONLY); рестарт ниже безусловный и обязателен — разбор под ним.
    printf 'no-resolv\nserver=1.1.1.1\nserver=8.8.8.8\n' > "$DNS_OVERRIDE"
    ok "DNS upstream: публичный 1.1.1.1/8.8.8.8 (альт-транспорт)"
    # КРИТИЧНО: dnsmasq держит СТАРЫЙ upstream в памяти, пока его не перезапустить.
    # На ПЕРЕустановке (был awg → ставим альт) в памяти остаётся туннельный DNS прошлого
    # awg (no-resolv; server=172.29.x) — туннель уже мёртв, и ЛЮБОЙ резолв через dnsmasq
    # падает. Тогда iplist-update в секции 4b НЕ может скачать список, а busybox-nslookup-
    # «фолбэк мимо dnsmasq» в iplist-update тоже бьёт в мёртвый dnsmasq (busybox nslookup
    # ИГНОРИРУЕТ аргумент сервера). Поэтому перезапускаем dnsmasq СЕЙЧАС: публичный upstream
    # (1.1.1.1/8.8.8.8) достижим напрямую (mark-core ещё не заворачивает их в туннель) →
    # резолв оживает ДО закачки списков. Поймано на железе 2026-06-25 (byedpi-only: iplist
    # пуст → десинку нечего заворачивать → YouTube не открывался, тесты стратегий пустые).
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null || true
    ok "dnsmasq перезапущен на публичный upstream (резолв для закачки списков до подъёма транспорта)"
else
    # AmneziaWG: upstream ВНУТРИ туннеля (адрес из awg.conf поля DNS=, fallback 172.29.172.254).
    # dns-raw: the legacy full install (not the panel-only one the PC uses); a first value that is not an address is dropped (dnsmasq would refuse `server=<word>`)
    VPN_DNS=$(grep -E '^DNS\s*=' "$AWG_CONF" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | awk -F',' '{print $1}' | tr -d ' ')
    case "$VPN_DNS" in *[!0-9.]*) VPN_DNS="" ;; esac
    [ -z "$VPN_DNS" ] && VPN_DNS="172.29.172.254"
    # upstream-own: легаси-путь полной установки (не PANEL_ONLY), файл с шапкой-комментарием для человека.
    cat > "$DNS_OVERRIDE" <<EOF
# DNS-сервер внутри VPN-туннеля (защита от подмен провайдером).
# Адрес взят из awg.conf поля DNS=. Если у вас другой — поправьте здесь
# и убедитесь, что heal.sh использует тот же (переменная VPN_DNS).
no-resolv
server=$VPN_DNS
EOF
    ok "DNS upstream настроен ($DNS_OVERRIDE → $VPN_DNS)"
    # Маршрут к VPN DNS через туннель — иначе dnsmasq до него не достучится
    if ip link show awg0 >/dev/null 2>&1; then
        # best-effort: на переустановке awg0 может быть DOWN (туннель ещё/уже не несёт) →
        # `ip route replace … dev awg0` отвечает «Network is down» ненулевым кодом, и под
        # set -e это роняло весь установщик с code 1 (маршрут к DNS — не критичен). || true.
        ip route replace "$VPN_DNS/32" dev awg0 2>/dev/null || true
        ok "Маршрут к $VPN_DNS прописан через awg0"
    fi
fi

# ============================================================================
# 4. СПИСОК ДОМЕНОВ — здесь БОЛЬШЕ НИЧЕГО НЕ ДЕЛАЕМ
# ============================================================================
# Раньше тут жил re-filter: установщик качал сырой список itdoginfo/allow-domains
# и клал его прямо в `$DNSMASQ_DIR/enodia-domains.conf`. Путь убран целиком — он был
# ВТОРЫМ владельцем «доменов в dnsmasq» и обходил все гарды, которые проект
# оплатил железом: `dom_ok` (метка >63 роняет DNS всей сети на РЕБУТЕ), парную
# копию в `/tmp/dnsmasq.d`, агрегатор `dns-merge.sh` и `--cacert`.
# Единственный владелец теперь один — менеджер источников (`lists-update.sh`,
# категория `tunnel-domains`), и включается он из панели.
# ----------------------------------------------------------------------------
log "Домены: ведёт менеджер источников (панель → «Сайты, домены, IP»)."
log "  IP-пул (CIDR от opencck.org) наполняет iplist-update.sh, он уже настроен."

# ============================================================================
# 4b. CIDR-СПИСКИ ОТ iplist.opencck.org (доп. к доменам)
# ============================================================================
# Доменный re-filter надёжен для крупных сайтов, но плохо ловит CDN с
# рандомными хостнеймами (Cloudflare, OpenAI, Discord). iplist.opencck.org
# отдаёт готовые CIDR-блоки крупнейших сервисов. Скрипт iplist-update.sh
# создаёт ipset iplist_set и маркирует трафик к этим подсетям тем же
# fwmark 0x1. Если iplist-update.sh не залит — пропустим.
# ----------------------------------------------------------------------------
if [ -f "$ENODIA_DIR/iplist-update.sh" ]; then
    log "Подгружаю CIDR от iplist.opencck.org..."
    chmod +x "$ENODIA_DIR/iplist-update.sh"
    sh "$ENODIA_DIR/iplist-update.sh" || warn "iplist-update вернул ошибку — см. /tmp/enodia-iplist-update.log"
    if ipset list -n 2>/dev/null | grep -qx iplist_set; then
        # «Number of entries:» нет на ядре 4.4 → фолбэк на подсчёт строк-членов (см. ipset_count в lists-lib.sh).
        ipl_count=$(ipset list iplist_set 2>/dev/null | sed -n 's/^Number of entries:[[:space:]]*//p' | head -1)
        # `|| true` ОБЯЗАТЕЛЕН (тот же класс, что в финальном отчёте): busybox `grep -c` на пустом
        # наборе возвращает 1, а под `set -e` присваивание из такой подстановки роняет установщик
        # ПРЯМО ЗДЕСЬ — до маркировки, транспорта и регистрации cron. Ветка эта не гипотетическая:
        # её берут ядра без «Number of entries:» (AX3600, 4.4), а пустой iplist на установке —
        # известная грабля проекта (dnsmasq заперт в ещё не поднятый туннель).
        case "$ipl_count" in ''|*[!0-9]*) ipl_count=$(ipset list iplist_set 2>/dev/null | grep -cE '^[0-9]' || true) ;; esac
        case "$ipl_count" in ''|*[!0-9]*) ipl_count=0 ;; esac
        ok "iplist_set наполнен: $ipl_count CIDR"
    fi
fi

# ============================================================================
# 5. МАРШРУТИЗАЦИЯ: ядро (mark-core) + активный транспорт (плагин)
# ============================================================================
# split-route.sh РЕТАЙРНУТ (июнь 2026): ЕДИНЫЙ источник правды — mark-core.sh (ядро:
# маркировка ipset->MARK + ip rule fwmark->table $ROUTE_TABLE) + плагины транспорта
# (несущую default в table $ROUTE_TABLE кладёт transport-awg.sh / xray-transport.sh).
# Отдельный awg0-генератор больше не нужен и НЕ создаётся; mark-core.sh и
# transport-awg.sh — REQUIRED payload. Раскладка ровно как heal.sh на boot.
# THE GUESTS' DNS RULE OF THE OLD FORM (DNAT to the tunnel's resolver — dead under encrypted DNS, an off VPN or another transport;
# review s.152): moved to the router's dnsmasq by its owner now, at the update, not at the next reboot. Only where such a rule
# exists — the verb lays nothing on a router that never had one. `|| true`: this script runs under `set -e`.
if [ -f "$ENODIA_DIR/awg_setup.sh" ]; then
    _gdm=$(sh "$ENODIA_DIR/awg_setup.sh" guest-dns migrate 2>/dev/null || true)
    [ -n "$_gdm" ] && ok "$_gdm"
fi
CARRIER_UP=0
if [ "$PANEL_ONLY" = 1 ] && [ "$KEEP_TRANSPORT" = 1 ]; then
    # Переустановка ПОВЕРХ настроенной системы (см. KEEP_TRANSPORT в секции 2). Флаг, маркировку
    # и несущую не трогаем вовсе: чужой выбор — не наш, а снятый флаг при живых правилах и демонах
    # выключил бы сторожа на работающем роутере. Правила, что стоят в ядре, поставил ПРЕЖНИЙ код —
    # их ставит заново новым кодом шаг 5b (`vpn-toggle.sh repair`), тем же путём, что кнопка
    # «Починить правила»; правила, смытые ЧУЖИМ reload'ом позже (вебморда Xiaomi), вернёт сторож.
    _kt_name=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null) || _kt_name=
    [ -n "$_kt_name" ] || _kt_name=awg
    log "Транспорт уже выбран ($_kt_name) — маршрутизацию не трогаю"
    ok "Обновлены скрипты, панель и cron; транспорт остался как был — правила новым кодом поставит шаг ниже"
elif [ "$PANEL_ONLY" = 1 ]; then
    # Ни маркировки, ни несущей, ни флага `.transport`: пустой флаг + отсутствие awg.conf — и есть
    # признак «транспорта нет вовсе», по которому heal, сторож и repair понимают, что чинить
    # нечего. Записать сюда что-нибудь «на всякий случай» значило бы соврать им всем сразу.
    rm -f "$ENODIA_STATE/.transport"
    log "Только панель: маршрутизацию не трогаю — роутер работает как сток"
    ok "Транспорт не активирован (выбор за человеком, в панели)"
else
    log "Применяю ядро маршрутизации + активный транспорт ($ACTIVE_PROTO)..."
    echo "$ACTIVE_PROTO" > "$ENODIA_STATE/.transport"
    if [ -f "$ENODIA_DIR/mark-core.sh" ]; then
        sh "$ENODIA_DIR/mark-core.sh"
    else
        err "mark-core.sh отсутствует (payload неполон) — маркировка не применена"
    fi
    # Несущую активного транспорта поднимает ОРКЕСТРАТОР (transport.sh up <proto> — он же
    # идемпотентно переиграет mark-core). Добавить hysteria = расширить ACTIVE_PROTO-детект
    # (HAVE_*) + реестр transport.sh; этот вызов и heal/watchdog тогда не правятся.
    #
    # ВАЖНО (грабля, поправлено июнь 2026): подъём несущей НЕ должен быть фатальным под set -e.
    # Раньше тут было `[ -x … ] && transport.sh up …` — при неудачном подъёме (транзиентная
    # гонка сразу после установки/ребута: холодный QUIC у hysteria, гонка xtun у hev) эта строка
    # под `set -e` роняла ВЕСЬ установщик ДО регистрации cron (heal/watchdog/iplist). Итог:
    # роутер без сторожа и самовосстановления, несущая не встала бы и после ребута, а на экране
    # установка просто «мигала» (плагин при сбое не имел лога → причина была невидна). Теперь:
    #   (1) пробуем подъём дважды (транзиент обычно проходит со 2-й попытки);
    #   (2) при сбое показываем ЯВНО + дампим логи демонов (иначе причина прячется);
    #   (3) ПРОДОЛЖАЕМ установку (fail-open безопасен; cron поднимут несущую на boot/восстановлении).
    if [ -f "$ENODIA_DIR/transport.sh" ]; then
        n=1
        while [ "$n" -le 2 ]; do
            out=$(sh "$ENODIA_DIR/transport.sh" up "$ACTIVE_PROTO" 2>&1) && rc=0 || rc=$?
            [ -n "$out" ] && printf '%s\n' "$out"
            if [ "$rc" = 0 ]; then CARRIER_UP=1; break; fi
            warn "Попытка $n: транспорт $ACTIVE_PROTO не поднялся (код $rc). Повтор через 3с…"
            sleep 3; n=$((n+1))
        done
    else
        warn "transport.sh отсутствует (payload неполон) — несущая не поднята."
    fi
    if [ "$CARRIER_UP" = 1 ]; then
        ok "Маршрутизация + транспорт ($ACTIVE_PROTO) применены"
    else
        err "Несущая ($ACTIVE_PROTO) НЕ поднялась. VPN сейчас в ПРЯМОМ режиме (fail-open: интернет"
        err "работает, трафик идёт МИМО туннеля). Установка продолжается — см. логи демонов ниже."
        # Логи демонов — чтобы причина (сервер/sni/ключи/порт) была ВИДНА, а не пряталась.
        for L in /tmp/enodia-hysteria.log /tmp/xray.log /tmp/enodia-hev.log; do
            [ -s "$L" ] && { warn "--- последние строки $L ---"; tail -n 15 "$L"; }
        done
        warn "cron (heal/watchdog) будет зарегистрирован — несущую поднимут после ребута / при"
        warn "восстановлении. Либо проверьте конфиг в меню (Протокол) и повторите установку."
    fi
fi   # /PANEL_ONLY (конец секции 5: ядро маркировки + подъём несущей)

# 5b. ПЕРЕИГРЫШ ПОСЛЕ firewall reload из awg_setup.sh (см. FW3_WIPED в секции 1). mark-core выше
# вернул только ЯДРО маркировки, а снесено было ВСЁ: вырезы/порты/устройства/KEEP (apply-bypass),
# jump ENODIA_ZAPRET, FORWARD и маршруты доп-выходов, PANEL_WAN + hairpin, «доступ домой».
# Канонический переигрыш ОДИН — `vpn-toggle.sh repair`; своей копии списка тут не держим (тот же
# приём, что в proto-install.sh п.5b и transport-awg.sh::replay_fw3). Зовём ПОСЛЕ подъёма
# несущей: repair читает .transport и иначе поднял бы не тот транспорт. На ПЕРВОЙ установке
# переигрывать нечего — repair отработает как no-op.
#
# …И ВСЕГДА ПОВЕРХ НАСТРОЕННОЙ СИСТЕМЫ (KEEP_TRANSPORT: обновление и переустановка с ПК). Правила в ядре
# поставил ПРЕЖНИЙ код, а новый мог переложить их иначе (новая семья, другой порядок цепочек), — и
# прежде обновление кончалось советом «примените правила: «Починить правила» или перезагрузка».
# Решение пользователя 30.10.2026 (с.174): обновление ставит их само, тем же `repair`, что и кнопка, —
# первым шагом этапа «Применить настройки заново», до переигрыша персиста. Цена та же, что у кнопки:
# repair сбрасывает установленные соединения (ct_flush, инвариант NSS/ECM). Не встали — ВЕРДИКТ, а не
# «переиграны»: причина (первая строка repair) идёт в журнал и на экран, и кнопка «Починить правила»
# возвращается только тогда. Транспорта нет вовсе — ставить нечего (`skip`: экран не рисует шаг).
#
# ЛОК СМЕНЫ ТРАНСПОРТА — НА repair И ПЕРЕИГРЫШ 5c ВМЕСТЕ (ревью с.175, круги 1–2). repair кладёт маршрут несущей, переигрывает ядро
# и сбрасывает соединения: посреди смены, которую ведёт сторож (перебор конфигов, повтор «Выкл», перевыбор дороги, его свип
# выходов), он резал бы её — глобальный ct_flush убивает ответ на первое рукопожатие только что поднятого демона, и лестница
# шагала бы дальше. Переигрыш по той же причине сам ждёт этот лок и отказывает. Берёт лок ВЛАДЕЛЕЦ способа — switch_hold: ждёт и
# живой тик сторожа и heal (они водят несущую БЕЗ лока), и чужой лок, а лок умершего держателя снимает сразу; лок — со СВОИМ пидом.
# Под ним — repair и `heal.sh replay held`. Не дождались за минуту — правила не трогаем и говорим это: шаг красный, «Починить
# правила» вернётся; переигрыш тогда подождёт и откажет по-своему. Снимает лок il_drop — и здесь, и ловушкой выхода.
SWITCH_LOCK=/tmp/enodia-switching.lock
IL_MINE=0; IL_REPLAY_BLOCKED=0
il_drop() { if [ "$IL_MINE" = 1 ] && [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$$" ]; then rm -f "$SWITCH_LOCK"; fi; IL_MINE=0; }
# ПРЯМОЙ РЕЖИМ СТОРОЖА (FAILOPEN: сервер мёртв, трафик идёт мимо туннеля) — без несущей: repair поднял бы её и вернул маршрут в
# table 1000, и помеченный трафик ушёл бы в мёртвый туннель, а сторож, который это снимает, ждал бы наш лок всю установку
# (ревью с.175, круг 2). `rules` — тот же список без шагов несущей; её вернёт сам сторож, когда сервер оживёт.
WD_STATE=/tmp/enodia-watchdog.state
# …и переигрыш 5c — тоже без несущей (ENODIA_NO_CARRIER: его секция 5.6 подняла бы её так же; ревью с.175, круг 3).
IL_DIRECT=0; if [ "$(cat "$WD_STATE" 2>/dev/null)" = FAILOPEN ]; then IL_DIRECT=1; fi
if [ "$INSTALL_FROM_PKG" = 1 ] && [ -n "${MOD_TX_OWNER:-}" ] &&
    [ "${MOD_TX_OWNER%%:*}" = "${ENODIA_SWITCH_HOLDER:-}" ] &&
    [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$ENODIA_SWITCH_HOLDER" ] &&
    pid_runs "$ENODIA_SWITCH_HOLDER" 'pkg-install\.sh'; then
    # The package writer owns the lock through durable retirement.
    IL_MINE=1
fi
if { [ "$FW3_WIPED" = 1 ] || [ "$KEEP_TRANSPORT" = 1 ]; } && [ -f "$ENODIA_DIR/vpn-toggle.sh" ]; then
    prog_now rules
    # Шаг правил — на экран ДО repair: его slots-up иначе первым вписал бы «выходы» (порядок шагов — порядок их появления).
    prog_sub rules now
    if [ "$IL_MINE" = 0 ] && switch_hold "$SWITCH_LOCK" 60; then IL_MINE=1; fi
    # The watchdog may enter or leave FAILOPEN while switch_hold waits for its tick. Choose the carrier policy from the state
    # after the wait; the same snapshot then governs repair and the replay under our lock.
    IL_DIRECT=0; if [ "$(cat "$WD_STATE" 2>/dev/null)" = FAILOPEN ]; then IL_DIRECT=1; fi
    if [ "$IL_MINE" = 0 ]; then
        IL_REPLAY_BLOCKED=1
        warn "Правила НЕ переставлены: идёт смена транспорта (занят $SWITCH_LOCK дольше минуты) — «Починить правила» в панели, когда она кончится"
        prog_sub rules bad 0 0 "идёт смена транспорта — правила не переставлены; поставьте их кнопкой «Починить правила», когда она кончится"
    else
        _rpv=repair; if [ "$IL_DIRECT" = 1 ]; then _rpv=rules; fi
        if [ "$FW3_WIPED" = 1 ]; then log "awg_setup сделал firewall reload — переигрываю цепочки (vpn-toggle $_rpv)…"
        else log "ставлю правила маршрутизации новым кодом (vpn-toggle $_rpv)…"; fi
        # Ход repair не говорит (ENODIA_UPD_PROG=): его slots-up — первый из двух подъёмов выходов, и экран прыгал бы «выходы 4 из 4» →
        # «0 из 4»; выходы рассказывает переигрыш 5c.
        _rpo=$(ENODIA_UPD_PROG= sh "$ENODIA_DIR/vpn-toggle.sh" "$_rpv" 2>&1) && _rpr=0 || _rpr=$?
        if [ "$_rpr" = 0 ]; then
            # Итог — СЛОВАМИ repair («OK: …»): при выключенном VPN он ставит только блокировки и «доступ домой», и общий список
            # «маркировка, вырезы…» был бы неправдой.
            _rpk=$(printf '%s\n' "$_rpo" | grep '^OK:' | tail -n 1 || true)
            ok "${_rpk:-Правила переиграны}"
            prog_sub rules ok
        else
            # Причина — первая непустая строка отказа, без хвостового «:» (за ним у repair идёт команда для консоли, экрану она ни к чему).
            _rpw=$(printf '%s\n' "$_rpo" | grep -v '^[[:space:]]*$' | head -n 1 | sed 's/[:[:space:]]*$//' || true)
            warn "Правила НЕ переиграны: ${_rpw:-repair кончился с кодом $_rpr} — «Починить правила» в панели или перезагрузка"
            prog_sub rules bad 0 0 "${_rpw:-repair кончился с кодом $_rpr}"
        fi
    fi
else
    prog_sub rules skip
fi

# Retire unsafe wired TSO state before replay and watchdog registration.
if [ -f "$ENODIA_DIR/net-tune.sh" ] && ! sh "$ENODIA_DIR/net-tune.sh" wired-tso retire; then
    warn "Не удалось сбросить настройку TSO. Роутер повторит попытку автоматически."
fi

# 5c. ПЕРЕИГРЫШ ПЕРСИСТА ПОДСИСТЕМ (`heal.sh replay`). `repair` выше чинит ПРАВИЛА, но
# наборы и dnsmasq-сниппеты групп/гео/списков/десинка он не пересобирает — их владельцы
# groups.sh/geo.sh/lists-update.sh, и зовёт их РОВНО heal. На буте это происходит само, а вот
# при УСТАНОВКЕ ПОВЕРХ бутовый лок уже взят ⇒ cron-тик heal вырождается в пустышку, и человек
# получал роутер, где настройки на месте, панель показывает группы и гео включёнными, а в ядре
# из 13 наших ipset живут 2. Замерено на железе 08.08.2026 (deactivate → установка поверх).
# На ПЕРВОЙ установке персиста нет — replay отработает как no-op. Нефатально: установка не
# должна падать из-за переигрыша.
if [ "$IL_REPLAY_BLOCKED" = 1 ]; then
    # A watchdog can drive the carrier without a switching-lock file. After switch_hold timed out, replay's file-only gate
    # cannot protect it from that tick either; defer both halves of the operation together.
    warn "Персист подсистем НЕ переигран: идёт смена транспорта — повторите после её завершения"
    prog_sub replay bad 0 0 "настройки не переиграны: идёт смена транспорта — повторите после её завершения"
elif [ -f "$ENODIA_DIR/heal.sh" ]; then
    log "переигрываю персист подсистем (группы, гео, списки, десинк, доп-выходы)…"
    # ВЕРДИКТ — ПО КОДУ. Переигрыш отказывается, когда занят лок смены транспорта (код 3), и
    # безусловное «переигран» было бы ровно тем враньём, ради которого этот шаг и заводили.
    # Лок держим МЫ (5b) — `held`: переигрыш не ждёт сам себя (тот же признак ставит transport.sh под локом своего вызывателя).
    if [ "$IL_MINE" = 1 ]; then _ilh=held; else _ilh=""; fi
    # Признак — в окружение на время переигрыша, а не префиксом вызова: строку `if sh … heal.sh replay` сверяет C85 (код читают).
    if [ "$IL_DIRECT" = 1 ]; then ENODIA_NO_CARRIER=1; export ENODIA_NO_CARRIER; fi
    if sh "$ENODIA_DIR/heal.sh" replay $_ilh >/dev/null 2>&1; then
        ok "Персист подсистем переигран (группы, гео, списки, DNS-hosts, десинк, доп-выходы)"
    elif [ "$?" = 10 ]; then
        warn "Персист подсистем переигран, но часть правил не применилась. «Починить правила» в панели повторит их установку."
    else
        warn "Персист подсистем НЕ переигран (шла смена транспорта или переигрыш не смог). Повторите: sh $ENODIA_BOOT/boot.sh heal.sh replay"
        prog_sub replay bad 0 0 "настройки не переиграны: шла смена транспорта или переигрыш не смог — перезагрузите роутер"
    fi
fi
unset ENODIA_NO_CARRIER    # только переигрышу 5c: дальше установщик зовёт другое, и признак ему не адресован
# Лок 5b — снимаем свой (сверка пида: вторым его мог взять уже другой держатель).
il_drop

# ============================================================================
# 6. АВТОЗАПУСК ЧЕРЕЗ /etc/rc.local
# ============================================================================
log "Настраиваю автозапуск..."
prog_now cron

# ВАЖНО: на стоковой BE7000 /etc/rc.local сбрасывается при ребуте (overlay),
# поэтому рассчитывать на него нельзя. Используем cron + heal.sh —
# по образцу xmir-patcher, чей ssh_patch.sh выживает ребуты тем же путём.

# Для совместимости всё-таки прописываем и в rc.local (если он чудом выживет —
# не помешает; если нет — heal через cron возьмёт своё через минуту).
if [ -f "$RC_LOCAL" ]; then
    sed -i '/# AWG-SETUP-BE7000 START/,/# AWG-SETUP-BE7000 END/d' "$RC_LOCAL"
fi

# Главное — cron-задача heal.sh (запускается каждую минуту, lock в /tmp
# гарантирует выполнение один раз за загрузку).
mkdir -p "${INSTALL_CRON%/*}"

# БУТСТРАП собираем ДО первой cron-строки: строка уже ссылается на него, и порядок «сперва
# ссылка, потом файл» дал бы минуту, в которую cron зовёт несуществующий путь. Из чего бутстрап
# состоит, знает САМ boot.sh (верб sync) — списка файлов у установщика нет и быть не должно.
if [ -f "$ENODIA_DIR/boot.sh" ]; then
    if sh "$ENODIA_DIR/boot.sh" sync "$ENODIA_DIR" >/dev/null 2>&1; then
        ok "Бутстрап собран ($ENODIA_BOOT — его зовёт cron, он же ищет накопитель)"
    else
        [ -z "${MOD_TX_OWNER:-}" ] || exit 1
        warn "не собрался бутстрап в $ENODIA_BOOT — cron-строки будут ссылаться в пустоту"
    fi
else
    warn "нет $ENODIA_DIR/boot.sh — неполный payload; cron-строки ссылаться некуда"
fi

# cron_put <расписание> <скрипт.sh> [аргументы] — ЕДИНСТВЕННАЯ форма cron-строки в установщике.
# Строку СНАЧАЛА снимаем по ИМЕНИ СКРИПТА, потом пишем заново: так же снимается и ПРЕЖНЯЯ форма
# (прямой `$ENODIA_DIR/heal.sh`), которая после переезда кода на накопитель указывала бы в
# пустоту. Ключ снятия — имя, а не полный путь, ровно поэтому.
# One lock around the crontab with its other writers (cron-lib.sh: six of them read-modify-write the file, and the later write
# dropped the earlier one's line); no library (a partial update) — no lock, as before.
if [ -f "$ENODIA_DIR/cron-lib.sh" ]; then . "$ENODIA_DIR/cron-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v cron_hold >/dev/null 2>&1 || { cron_hold() { :; }; cron_drop() { :; }; }
# Return codes: 0 = changed, 1 = already identical (unchanged), 2 = write/lock error.
cron_put() {
    _cp_s="$1"; _cp_t="$2"; shift 2
    if [ $# -gt 0 ]; then
        _cp_line="$_cp_s $CRON_RUN $_cp_t $* >/dev/null 2>&1"
    else
        _cp_line="$_cp_s $CRON_RUN $_cp_t >/dev/null 2>&1"
    fi
    command -v lbl_commit_out_as >/dev/null 2>&1 && command -v cron_owned_replace >/dev/null 2>&1 || return 2
    cron_hold "$INSTALL_CRON" || return 2
    _cp_tmp="$INSTALL_CRON.enodia.$$.tmp"
    _cp_stage="$INSTALL_CRON.enodia.$$.stage.new"
    if ! lbl_commit_out_as "$_cp_stage" "$_cp_tmp" cron_owned_replace "$INSTALL_CRON" "$CRON_RUN" "$ENODIA_DIR" "$_cp_t" "$_cp_line"; then
        rm -f "$_cp_tmp" "$_cp_stage"
        cron_drop
        return 2
    fi
    if [ -f "$INSTALL_CRON" ] && cmp -s "$INSTALL_CRON" "$_cp_tmp"; then
        rm -f "$_cp_tmp"
        cron_drop
        return 1
    fi
    if ! lbl_publish "$_cp_tmp" "$INSTALL_CRON" 600 2>/dev/null; then
        rm -f "$_cp_tmp"
        cron_drop
        return 2
    fi
    cron_drop
    return 0
}
cron_put_rc() {
    _cpr=0; cron_put "$@" || _cpr=$?
    if [ "$_cpr" -gt 1 ]; then
        err "Не удалось обновить cron-задачу $2"
        exit 1
    fi
    return "$_cpr"
}

# Deactivation left only the panel keeper. cron-restore owns the saved lines.
if [ ! -f "$ENODIA_STATE/.vpn-deactivated" ]; then
if [ -f "$ENODIA_DIR/heal.sh" ]; then
    chmod +x "$ENODIA_DIR/heal.sh"
    if cron_put_rc "$(cron_core_schedule heal.sh)" heal.sh; then
        ok "Cron-задача heal.sh зарегистрирована (каждую минуту, через бутстрап)"
    else
        ok "Cron-задача heal.sh уже на месте"
    fi
else
    warn "$ENODIA_DIR/heal.sh не найден — автоматическое восстановление после ребута"
    warn "работать НЕ будет. Залейте heal.sh через WinSCP и перезапустите скрипт."
fi

# iplist-update.sh — по расписанию (дефолт раз в сутки в 5:00, с --notify: утренняя сводка на почту —
# кол-во CIDR + дельта + краткий статус VPN). Вызов из heal.sh идёт БЕЗ
# флага — там о загрузке шлёт письмо сам heal, дайджест при каждом ребуте не нужен.
# СТРОКУ ПИШЕТ ТОЛЬКО ЕЁ ВЛАДЕЛЕЦ — update-sched.sh (маркер .update-interval, выбор в панели). Прежде блок
# сперва клал daily сам, а apply переписывал её обратно: строка моргала на каждой переустановке, сообщение
# называло «ежедневно» расписание, которого строкой ниже уже не было (замер BE7000 30.09.2026: weekly), а
# без маркера apply выводил интервал ИЗ ТОЛЬКО ЧТО ЗАПИСАННОЙ daily-строки — прежний выбор стирался.
# apply без имени задачи переигрывает ОБЕ cron-строки владельца — списки и подписки (subs-update.sh; маркер
# .subs-interval, дефолт off ⇒ на чистой установке строки не будет).
if [ -f "$ENODIA_DIR/iplist-update.sh" ]; then
    chmod +x "$ENODIA_DIR/iplist-update.sh"
    _sched_ok=0
    if [ -f "$ENODIA_DIR/update-sched.sh" ]; then
        chmod +x "$ENODIA_DIR/update-sched.sh"
        [ -f "$ENODIA_DIR/subs-update.sh" ] && chmod +x "$ENODIA_DIR/subs-update.sh"
        if sh "$ENODIA_DIR/update-sched.sh" apply 2>/dev/null; then
            _sched_ok=1
            ok "Расписание обновления списков: $(sh "$ENODIA_DIR/update-sched.sh" get 2>/dev/null) · подписок: $(sh "$ENODIA_DIR/update-sched.sh" get subs 2>/dev/null)"
        else
            err "Не удалось применить расписание обновлений"
            exit 1
        fi
    fi
    if [ "$_sched_ok" = 0 ] && cron_put_rc "0 5 * * *" iplist-update.sh --notify; then
        ok "Cron-задача iplist-update зарегистрирована (5:00 ежедневно, со сводкой на почту)"
    fi
fi
# The user's tasks («Задачи» in the panel): their registry lives in $ENODIA_STATE and survives the update, but their cron lines
# are DERIVED — an install that rewrote the crontab (or a firmware that reset it) must get them back from the registry, the
# same way the update schedule above comes back from its marker. No registry ⇒ `apply` writes nothing.
if [ -f "$ENODIA_DIR/tasks.sh" ] && [ -d "$ENODIA_STATE/tasks" ]; then
    if sh "$ENODIA_DIR/tasks.sh" apply >/dev/null; then
        ok "Расписание задач восстановлено из настроек"
    elif [ -n "${ENODIA_CRON_DRAFT:-}" ]; then
        err "Не удалось восстановить расписание задач в черновик cron"
        exit 1
    fi
fi

# watchdog.sh — сторож VPN: каждые 2 минуты проверяет живость VPS, при
# падении переводит трафик в прямой режим (safety-off) и шлёт письмо. Добавлен
# в установку июнь 2026 (раньше cron ставился вручную после заливки файла).
if [ -f "$ENODIA_DIR/watchdog.sh" ]; then
    chmod +x "$ENODIA_DIR/watchdog.sh"
    if cron_put_rc "$(cron_core_schedule watchdog.sh)" watchdog.sh; then
        ok "Cron-задача watchdog.sh зарегистрирована (каждые 2 минуты)"
    fi
fi

# traffic-acct.sh — накопитель трафика для веб-панели (cron */5): копит дельты счётчиков
# awg0/xtun+eth0 по дням на /data (RAM-счётчики обнуляются на ребуте/смене транспорта).
if [ -f "$ENODIA_DIR/traffic-acct.sh" ]; then
    chmod +x "$ENODIA_DIR/traffic-acct.sh"
    if cron_put_rc "*/5 * * * *" traffic-acct.sh; then
        ok "Cron-задача учёта трафика зарегистрирована (каждые 5 минут)"
    fi
fi

# access-sched.sh — access schedules: a level-triggered tick every minute converges the per-MAC rules to «what must be true now».
# Its own line, not the watchdog's tick: that one can run tens of minutes (failover ladder), and a 23:00 close would wait for it.
# With no schedules the tick is one directory listing.
if [ -f "$ENODIA_DIR/access-sched.sh" ]; then
    chmod +x "$ENODIA_DIR/access-sched.sh"
    if cron_put_rc "*/1 * * * *" access-sched.sh tick; then
        ok "Cron-задача расписаний доступа зарегистрирована (каждую минуту)"
    fi
fi
fi

# web-ui.sh — веб-панель управления VPN (второй uhttpd на LAN:8088 со своей формой входа, НЕ
# трогает стоковый nginx). Cron поднимает её каждые 5 минут: web/ и .panel-pass лежат на
# /data (переживают ребут), pidfile в /tmp сбрасывается на boot → start поднимает заново
# (идемпотентно: уже работает → ничего). Пароль (.panel-pass, владелец totp.sh) задаёт
# установщик с ПК (web-ui.sh setpass); пока он не задан — start панель НЕ поднимает и говорит
# об этом словами (панель без пароля не отдаётся), а cron подхватит её сразу после задания
# пароля. CGI-скрипты web/cgi-bin/* делаем исполняемыми (общий chmod ниже ловит только *.sh).
if [ -f "$ENODIA_DIR/web-ui.sh" ]; then
    chmod +x "$ENODIA_DIR/web-ui.sh"
    [ -d "$ENODIA_DIR/web/cgi-bin" ] && chmod +x "$ENODIA_DIR"/web/cgi-bin/* 2>/dev/null
    # htmlwrap — интерпретатор .html (заголовок no-cache для документа панели), тоже исполняемый
    [ -f "$ENODIA_DIR/web/htmlwrap" ] && chmod +x "$ENODIA_DIR/web/htmlwrap" 2>/dev/null
    [ -f "$ENODIA_DIR/web/gzwrap" ] && chmod +x "$ENODIA_DIR/web/gzwrap" 2>/dev/null
    # totp.sh — ВХОД в панель целиком: пароль (pw_*), сессии и второй фактор. С 03.09.2026 он не
    # дополнение, а фундамент: `web-ui.sh start` без него панель НЕ ПОДНИМАЕТ, а все CGI отвечают
    # 403. Сам второй фактор на свежей установке по-прежнему выключен — его включают в панели.
    [ -f "$ENODIA_DIR/totp.sh" ] && chmod +x "$ENODIA_DIR/totp.sh" 2>/dev/null
    if cron_put_rc "*/5 * * * *" web-ui.sh start; then
        ok "Cron-задача веб-панели зарегистрирована (каждые 5 минут, поднимает uhttpd:8088)"
    fi
    # Поднимаем ПРЯМО СЕЙЧАС, а не «когда-нибудь в ближайшие 5 минут». До этой строки панель
    # воскрешал ТОЛЬКО cron: pidfile лежит в /tmp и гибнет на ребуте, а heal/watchdog/repair к
    # ней не ходят вовсе ⇒ сразу после установки и после КАЖДОГО ребута панель была недоступна
    # до ближайшего тика, и это читалось как «панель не поднимается» (жалоба тестера 06.08.2026).
    # start идемпотентен (живой uhttpd → лечит только TLS/WAN-правило) и без заданного пароля
    # молча выходит — на свежей установке это штатно, пароль задаётся следующим шагом с ПК.
    # `|| true` обязателен: у файла `set -e`, а «пароля ещё нет» — не ошибка установки.
    # Package installs run on the PC path or in the detached updater, which can inherit CGI variables.
    # Clear the CGI marker for this start so it can migrate the running uhttpd before the update completes.
    (
        [ "${INSTALL_FROM_PKG:-}" != 1 ] || unset GATEWAY_INTERFACE
        sh "$ENODIA_DIR/web-ui.sh" start
    ) >/dev/null 2>&1 || true
fi

# gh-update.sh (апдейтер с GitHub, Ф4) + proto-install.sh (смена набора протоколов из
# веб-панели). Зовутся on-demand из панели (cron не нужен) — просто делаем исполняемыми.
# VERSION (маркер установленной версии) — заливается как обычный payload-файл, читается
# апдейтером/панелью; настраивать ничего не надо.
# usb-offload.sh (внешний накопитель) — СВОЕЙ cron-строки намеренно НЕ заводим: монтирование
# зовут heal.sh (первым делом на буте) и watchdog.sh (переткнули флешку на ходу), а лишний
# fork раз в минуту на роутере БЕЗ накопителя — плата ни за что. Верб mount-ensure выходит
# первой строкой, пока нет маркера .bin-store.
for s in gh-update.sh proto-install.sh usb-offload.sh; do
    [ -f "$ENODIA_DIR/$s" ] && chmod +x "$ENODIA_DIR/$s"
done
[ -f "$ENODIA_DIR/VERSION" ] && ok "Версия установки: $(sed -n 's/^VERSION=//p' "$ENODIA_DIR/VERSION" | head -1)"

# ============================================================================
# 7. ЛЕГАСИ update-lists.sh — ВЫКОРЧЁВЫВАЕМ
# ============================================================================
# Прежние версии клали сюда сгенерированный `update-lists.sh` (re-filter). Сам он
# в cron не попадал (флаг по умолчанию выключен), зато лежал с битом +x на КАЖДОЙ
# установке и в старом отчёте предлагался «разово обновить руками» — а запуск
# писал сырой апстрим в персистентный conf-dir мимо `dom_ok` и мимо `dns-merge`.
# Генератор убран, но на роутерах, обновившихся с прошлых версий, файл лежит:
# снимаем его вместе с cron-строкой. Оба шага БЕЗУСЛОВНЫ (не под гейтом): переход
# «было → нет» обязан отработать ровно один раз и на любом роутере.
mkdir -p "${INSTALL_CRON%/*}"

if [ -f "$ENODIA_DIR/update-lists.sh" ]; then
    rm -f "$ENODIA_DIR/update-lists.sh"
    ok "Убран легаси update-lists.sh (домены ведёт менеджер источников)"
fi
cron_hold "$INSTALL_CRON" || exit 1
if grep -qF "$ENODIA_DIR/update-lists.sh" "$INSTALL_CRON"; then
    if ! lbl_durable "$INSTALL_CRON" 600 cron_owned_replace "$INSTALL_CRON" "$CRON_RUN" "$ENODIA_DIR" update-lists.sh ""; then
        cron_drop
        err "Не удалось убрать legacy cron-строку re-filter"
        exit 1
    fi
    [ -n "${ENODIA_CRON_DRAFT:-}" ] || /etc/init.d/cron restart 2>/dev/null || /etc/init.d/crond restart 2>/dev/null || true
    ok "Убрана legacy cron-строка re-filter"
fi
cron_drop
# ОСТАТОК ОТРАБОТАВШЕГО СНИМАЛЬЩИКА. `uninstall.sh purge` перепрыгивает в /tmp (busybox дочитывает
# скрипт по ходу и умереть под собой не может) и потому удалить себя оттуда не в состоянии — 88 КБ
# висят в ОЗУ до ребута, а уборщик их не видит: он считает ФЛЕШ и путей из /tmp не берёт. Типовая
# последовательность «снёс — поставил заново» оставляла их на каждом круге. Убираем здесь: мы —
# первый, кто после purge заведомо запущен ИЗ ДРУГОГО файла.
# ДВА ИМЕНИ: до ребрендинга снимальщик прыгал в /tmp/awg-uninstall.sh — legacy-name: он же в цикле
# ниже. Роутер, снятый ПРЕЖНЕЙ
# версией и поставленный этой, унёс бы старый остаток в вечность — а «убрали всё наше» относится
# и к следу, который мы же оставили под прошлым именем.
for _lft in /tmp/enodia-uninstall.sh /tmp/awg-uninstall.sh; do   # legacy-name: второе имя — след ДОРЕБРЕНДИНГОВОГО снимальщика, подбираем и забываем
    if [ -f "$_lft" ]; then
        rm -f "$_lft"
        ok "Убран остаток прошлого удаления ($_lft)"
    fi
done
# ОТЧЁТ ПРОШЛОГО УДАЛЕНИЯ. Он ЛЕЖИТ ВНЕ $ENODIA_DIR намеренно (purge стирает каталог вместе с логами),
# и потому переживает не только удаление, но и следующую установку: разбивка места считает всё, что
# не наш каталог, СТОКОВЫМ — в панели наш же файл висел под заголовком «Роутер · стоковое, не
# трогаем», а уборщик его не видел вовсе. Отчёт нужен ровно до переустановки: она и есть ответ на
# вопрос «что делать после неудачного удаления». Снимаем ЗДЕСЬ, а не расширением списка мусора: там
# сумма категорий обязана сходиться с du по $ENODIA_DIR, и путь со стороны её бы разбалансировал.
for _lft in /data/usr/enodia-uninstall.log /data/enodia-uninstall.log /data/awg-uninstall.log; do   # legacy-name: текущий путь и оба прежних, см. выше
    if [ -f "$_lft" ]; then
        rm -f "$_lft"
        ok "Убран отчёт прошлого удаления ($_lft)"
    fi
done

# ============================================================================
# 7b. УСТАНОВКА HELPER-СКРИПТОВ (vpn, domain, status.sh)
# ============================================================================
# Если рядом со скриптом лежат switch-vpn.sh / domain.sh / status.sh —
# делаем их исполняемыми и публикуем как короткие команды через /usr/bin.
# Так пользователь сможет писать просто 'vpn germany' или 'domain add chatgpt.com'.
# ----------------------------------------------------------------------------
log "Устанавливаю helper-скрипты..."
for helper in switch-vpn.sh domain.sh status.sh; do
    if [ -f "$ENODIA_DIR/$helper" ]; then
        chmod +x "$ENODIA_DIR/$helper"
    fi
done

# Коротких команд (vpn/domain/awg) в /usr/bin НЕ создаём. На стоке BE7000 корень
# (/) — squashfs (ro): `ln` молча падает, симлинков по факту нет (проверено вживую:
# command -v vpn/domain/awg → not found, PATH = /usr/sbin:/usr/bin:/sbin:/bin без
# $ENODIA_DIR). Плюс имя `awg` в $ENODIA_DIR занято бинарём amneziawg-tools. Управление —
# с ПК через enodia-setup.bat (меню) либо полным путём `sh $ENODIA_DIR/<скрипт>.sh` (см. итог
# ниже). Раньше тут был тщетный `ln -sf ... /usr/bin/...` — убран как мёртвый код.

# Seed the initial server name, saved profile and home in one publication.
ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" sh "$ENODIA_DIR/transport.sh" select-awg-seed ||
    { err "Не удалось сохранить начальный конфиг AmneziaWG."; exit 1; }

# ============================================================================
# 7.5 ЧИСТКА ИЗБЫТОЧНЫХ bin/*.user (экономия флеша — /data на стоке всего ~20 МБ)
# ============================================================================
# bin/{amneziawg-go,awg}.user — КАНОНИЧЕСКИЙ источник бинарей, нужный ТОЛЬКО на
# установке: выше (секция 0.3) мы уже скопировали их в рабочие бинари. В runtime
# (boot/heal/switch/watchdog) bin/*.user не читает НИКТО. На стоке /data всего
# ~20 МБ, а amneziawg-go ~4.8 МБ: держать его второй копией в bin/ расточительно.
# Скрипт дошёл сюда => awg0 поднят, т.е. рабочие бинари ГАРАНТИРОВАННО исправны
# (туннель работает) — можно удалить bin/*.user. Источник не теряется: он в git и
# в payload be7000.ps1 → при следующей установке зальётся снова (и эта же секция
# снова подчистит). Раньше для удаления требовался валидный .working.bak; теперь
# .working.bak НЕ создаём (curl-угроза, ради которой он жил, устранена — см.
# awg_setup.sh), а исправность проверяем НАПРЯМУЮ: рабочий бинарь есть и его размер
# совпадает с источником bin/$b.user (=> copy секции 0.3 прошла успешно).
for b in amneziawg-go awg; do
    [ -f "$ENODIA_DIR/bin/$b.user" ] || continue
    if [ -f "$ENODIA_BIN/$b" ] && \
       [ "$(stat -c%s "$ENODIA_DIR/bin/$b.user" 2>/dev/null)" = "$(stat -c%s "$ENODIA_BIN/$b" 2>/dev/null)" ]; then
        rm -f "$ENODIA_DIR/bin/$b.user"
        ok "bin/$b.user удалён (рабочий бинарь на месте, размер совпал; источник — git/payload)"
    else
        warn "bin/$b.user оставлен: рабочего $b нет или размер не совпал с источником"
    fi
done
rmdir "$ENODIA_DIR/bin" 2>/dev/null || true   # уберём каталог, если опустел

# ============================================================================
# 8. ФИНАЛЬНАЯ ПРОВЕРКА
# ============================================================================
prog_now final
# Ожидаемая скорость: AWG (Go-реализация) на стоке — ориентировочно 200-400
# Мбит. Гигабит на этом железе/прошивке недостижим (нужен модуль ядра/OpenWrt).
# ----------------------------------------------------------------------------
echo ""
echo "========================================================================"
ok "Настройка завершена!"
echo "========================================================================"
echo ""
if [ "$PANEL_ONLY" = 1 ]; then
    # Отчёт «только панели» — свой, короткий. Прежний рассказывает про туннель, страны и
    # failover; здесь ничего этого ещё нет, и печатать его значило бы объяснять человеку
    # систему, которой он пока не выбрал.
    if [ "$KEEP_TRANSPORT" = 1 ]; then
        echo "Обновлены ВЕБ-ПАНЕЛЬ, скрипты и cron. Транспорт ($_kt_name) остался как был:"
        echo "его флаг, правила и несущую установщик не трогал."
    else
        echo "Установлена ВЕБ-ПАНЕЛЬ и вся обвязка. Транспорт (VPN/десинк) НЕ выбран:"
        echo "роутер сейчас работает ровно как из коробки — наших правил в ядре нет."
    fi
    echo ""
    echo "  1. Панель: http://$(ip -4 addr show "$(lan_if)" 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]; exit}'):8088 (форма входа: логин admin, пароль — заданный)"
    echo "  2. Что дальше — прямо в браузере:"
    echo "       «Компоненты» — поставить нужные протоколы (качаются с GitHub)"
    echo "       «Серверы»    — добавить сервер (vless://, hy2://, awg-конфиг) и включить"
    echo "  3. Что уже лежит на роутере (без сервера и VPS работают сразу):"
    _pbin=""
    [ -x "$(bin_path byedpi)" ] && _pbin="$_pbin ByeDPI"
    [ -x "$(bin_path nfqws)" ]  && _pbin="$_pbin Zapret"
    echo "       ${_pbin:- (ничего — все протоколы качаются из панели)}"
    echo "  4. Автозапуск, сторож и обновление — уже в cron; после ребута всё встаёт само."
    echo ""
    echo "========================================================================"
    echo "Диагностика: sh $ENODIA_BOOT/boot.sh status.sh · логи: /tmp/enodia-startup.log"
    echo "========================================================================"
else
echo "Что у вас сейчас работает:"
echo ""
if [ "$ACTIVE_PROTO" = xray ] || [ "$ACTIVE_PROTO" = hy2 ] || [ "$ACTIVE_PROTO" = byedpi ]; then
    echo "  1. Активный транспорт: $ACTIVE_PROTO (TUN xtun). AmneziaWG не используется."
    [ "$ACTIVE_PROTO" = byedpi ] && echo "     (ByeDPI — DPI-десинк напрямую, без VPS; десинк-аргументы в .byedpi-args)"
    ip -br a show xtun 2>/dev/null || echo "     (xtun поднят через transport.sh up)"
else
    echo "  1. AmneziaWG-туннель awg0 поднят:"
    ip -br a show awg0 2>/dev/null || warn "awg0 не виден — проверьте конфиг"
fi
echo ""
echo "  2. ipset $ENODIA_LIST_NAME готов принимать IP-адреса:"
# busybox `grep -c`, насчитав НОЛЬ, печатает «0» И возвращает 1. Прежний `|| echo 0` дописывал
# ВТОРОЙ ноль — свежая установка рапортовала «Размер сейчас: 0 0 записей» (проверено на железе).
# Убрать `||` совсем НЕЛЬЗЯ: под `set -e` присваивание из подстановки с кодом 1 роняет установщик
# на последнем экране (поймано песочницей ровно здесь). Поэтому `|| true` — он гасит код, но,
# в отличие от `echo 0`, НИЧЕГО не печатает. Сет на установке пуст ВСЕГДА: dnsmasq наполнит его
# при первом резолве клиента.
enodia_list_n=$(ipset list "$ENODIA_LIST_NAME" 2>/dev/null | grep -c '^[0-9]' || true)
case "$enodia_list_n" in ''|*[!0-9]*) enodia_list_n=0 ;; esac
echo "     Размер сейчас: $enodia_list_n записей"
echo "     (он будет наполняться по мере того, как устройства будут открывать"
echo "      сайты из списка. Откройте YouTube — IP появятся.)"
echo ""
echo "  3. Маршрутизация через VPN работает по iplist_set (CIDR) +"
echo "     ipset enodia_list (домены). Этого хватает для YouTube, OpenAI,"
echo "     Discord, Meta, Cloudflare и т.п."
echo "     Готовые списки доменов подключаются в панели:"
echo "     «Сайты, домены, IP» → источники. Отдельного скрипта больше нет."
echo ""
echo "  4. После ребута роутера всё поднимется само (cron+heal.sh)."
echo "     Если /etc/rc.local выживет — отлично, нет — heal через минуту всё восстановит."
echo ""
echo "  5. Авто-failover: если активный VPS умрёт, watchdog сам переберёт"
echo "     configs/*.conf по алфавиту и встанет на первый рабочий (режим sticky"
echo "     по умолчанию). Сменить режим off/sticky/home — enodia-setup.bat → 21."
echo ""
echo "========================================================================"
echo "ТЕСТ:"
echo "========================================================================"
echo "  - Через подключённое устройство откройте https://2ip.ru — должен показать"
echo "    IP вашего ПРОВАЙДЕРА (это значит, что обычный трафик идёт мимо VPN)."
echo "  - Откройте https://www.youtube.com и зайдите в любое видео — должно играть"
echo "    без тормозов. Чтобы проверить, что YouTube идёт через VPS:"
echo "    в браузере откройте https://www.youtube.com/about — снизу будет ваша"
echo "    \"страна\" — она должна совпадать со страной вашего VPS."
echo ""
echo "  - Из консоли роутера: 'ipset list $ENODIA_LIST_NAME | head' — должны"
echo "    появиться IP-адреса googlevideo.com и подобных."
echo ""
echo "УПРАВЛЕНИЕ: удобнее всего с ПК через enodia-setup.bat (меню)."
echo ""
echo "В консоли роутера коротких команд awg/vpn/domain НЕТ (на стоке / это"
echo "squashfs ro -> симлинки в /usr/bin не создаются). Вызывайте ЧЕРЕЗ ЗАПУСКАТЕЛЬ:"
echo "  sh $CRON_RUN status.sh           — полный статус AWG + ipset + правила"
echo "  sh $CRON_RUN status.sh test      — проверка популярных сайтов (через VPN или нет)"
echo "  sh $CRON_RUN switch-vpn.sh           — список доступных конфигов стран"
echo "  sh $CRON_RUN switch-vpn.sh germany   — переключиться на конфиг germany.conf"
echo "  sh $CRON_RUN switch-vpn.sh status    — текущий активный конфиг + страна"
echo "  sh $CRON_RUN domain.sh add chatgpt.com      — добавить домен в туннель"
echo "  sh $CRON_RUN domain.sh remove instagram.com — убрать домен из своего списка"
echo "  sh $CRON_RUN domain.sh list          — ваши добавления + статистика"
echo "  sh $CRON_RUN domain.sh search openai — поиск по всем спискам"
echo "  (запускатель — единственный, кто экспортирует пути: код и состояние могут жить"
echo "   на накопителе, и прямой путь тогда указывает в пустоту)"
echo ""
echo "ДОПОЛНИТЕЛЬНЫЕ КОНФИГИ (для смены страны):"
echo "  Положите .conf файлы в $ENODIA_STATE/configs/"
echo "  Например: germany.conf, france.conf, netherlands.conf"
echo "  Затем: sh $CRON_RUN switch-vpn.sh germany   (или enodia-setup.bat -> 9)"
echo ""
echo "НИЗКОУРОВНЕВЫЕ КОМАНДЫ (если что-то не работает):"
echo "  $ENODIA_BIN/awg show awg0        — статус туннеля + handshake (wg тут НЕТ, есть awg)"
echo "  ipset list $ENODIA_LIST_NAME | head — что попало в список"
echo "  iptables -t mangle -L -v -n   — правила маркировки"
echo "  ip rule                       — правила роутинга"
echo "  ip route show table $ROUTE_TABLE  — таблица маршрутизации VPN"
echo "  sh $CRON_RUN iplist-update.sh    — обновить CIDR-список вручную"
echo ""
echo "Если что-то не работает — смотрите /tmp/enodia-startup.log после ребута."
echo "========================================================================"
fi   # /PANEL_ONLY (конец секции 8: финальный отчёт)

# Kick off one bounded background check for ISP plain-DNS:53 interception when encrypted DNS is off (no-op if DoH/tunnel).
if [ -f "$ENODIA_DIR/dns-intercept.sh" ]; then
    sh "$ENODIA_DIR/dns-intercept.sh" on-dns-change >/dev/null 2>&1 || true
fi
