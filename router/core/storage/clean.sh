#!/bin/sh
# Private enodia-proton.work/input in RAM belong to the probe job. They are
# outside the RAM log patterns. Module removal retires them through proton.sh.
#
# clean.sh — БЕЗОПАСНАЯ чистка флеша /data (на BE7000 это ~20 МБ UBIFS, склонен
# забиваться под 100% от бэкапов переустановок/gh-update; полный /data = «No space»:
# записи виснут/падают, GC тормозит, отсюда транзиентные обрывы и сбросы состояния).
#
# Что делает:
#   1) показывает df НАШЕГО тома + ТОП потребителей (du) в НАШИХ каталогах (код + состояние +
#      бинари) и в корне /data — прозрачно
#      видно, что реально ест флеш (в т.ч. если это НЕ наш мусор, а напр. docker-образы);
#   2) удаляет ТОЛЬКО заведомый мусор НАШЕГО тулинга по белому списку паттернов:
#      .gh-backup/ в каталоге КОДА (снимки пофайлового апдейтера; снимок отката пакета — не мусор) · backups/ · *.bak · *.new (и времянки-точки .*.new) · *.tar.gz/.tgz/.zip ·
#      *.log (на /data) · *.dl брошенной закачки (только пока апдейтер не жив).
#
# КАТАЛОГОВ У НАС ТРИ и судьба у них разная: $ENODIA_DIR (код) обновление заменяет целиком,
# $ENODIA_STATE (настройки) и $ENODIA_BIN (бинари протоколов) его переживают. Мусор заводится
# во ВСЕХ трёх — `*.new` от оборванной закачки бинаря лежит рядом с бинарём, а не с кодом.
#
# ЧТО НИКОГДА НЕ ТРОГАЕТ (нет в списке удаления): рабочие конфиги (awg.conf, configs/,
# xray.json, xray-configs/, hev.yaml, notify.conf), бинари (xray/hev/amneziawg-go),
# скрипты *.sh, файлы состояния (.transport/.active/.failover-*/.bypass-*/.iplist.*).
# Удаление идёт по КОНКРЕТНЫМ паттернам, а не «всё кроме» — сломать рабочее нельзя.
#
# ВЕРБЫ:
#   (без аргумента) — текстовый отчёт + чистка мусора. Артефакт уходит в мессенджер.
#   dryrun          — то же, но НИЧЕГО не удалять (только показать кандидатов).
#   json            — МАШИННЫЙ срез для панели: разбивка занятого по категориям (наше —
#                     `cats[]`, стоковое роутера — `sys[]` покусочно) + кандидаты на чистку
#                     с размерами. Ничего не меняет.
#   clean [группы]  — чистка для панели, ответ JSON. Группы через пробел/запятую:
#                     junk (деф.) · snaps · ramlogs · stocklogs. Без аргументов = только junk.
#
# ЧЕТЫРЕ ГРУППЫ ЧИСТКИ, а не одна — потому что цена у них РАЗНАЯ, и валить их в одну кнопку
# нечестно:
#   * junk    — безусловный мусор (бэкап обновления, архивы, *.bak/*.new, логи на флеше).
#               Сносится смело: восстановление не нужно никому.
#   * snaps   — снимки списков и гео. Это ФОЛБЭК: `iplist-update.sh` поднимает из снимка
#               маршрутизацию, когда источник умер. Снос не теряет данные (докачаются), но
#               теряет страховку до следующей удачной закачки ⇒ ОТДЕЛЬНАЯ галочка.
#   * ramlogs — логи в /tmp. Это ОЗУ, а не флеш: чистка НЕ добавит ни байта на /data, зато
#               снимет мегабайты с tmpfs (у doh.log ротации нет вовсе, на живом роутере он
#               доходил до 1.1 МБ). Подписано в панели именно так, иначе цифра врёт.
#   * stocklogs — СТОКОВЫЙ системный лог роутера на флеше. ЕДИНСТВЕННАЯ группа, где мы трогаем
#               НЕ СВОЁ, и единственная, где потеря необратима: это тот самый лог, что переживает
#               ребут и уезжает в диаг-архив. Зато он же — второй по величине потребитель /data
#               после нашего каталога (замер BE7000 18.08.2026: 3.8 МБ). Деф. ВЫКЛ, галочка
#               отдельная, цена названа прямо в панели.
#
# ПОЧЕМУ БИНАРИ ОПОЗНАЮТСЯ ЭВРИСТИКОЙ, а не списком из packages.sh: список там ведётся ради
# УСТАНОВКИ (связка → файлы), а здесь нужен ответ «что вообще лежит», включая бинарь, которого
# ни одна связка не знает (руками положенный, осиротевший после отката). Правило «исполняемый
# файл в корне ENODIA_DIR, не *.sh и не мусор» самоподдерживающееся: новый бинарь считается сам.
#
# Вывод текстового режима — чистый текст (артефакт уходит в мессенджер), JSON-вербов — одна
# строка JSON (busybox без jq: собираем printf'ом, как остальные CGI-движки проекта).

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# ...А ЕСЛИ ПО ЛИТЕРАЛАМ НИЧЕГО НЕТ — СПРОСИМ ВЛАДЕЛЬЦА. Нас зовут ТРИ разных места, и одно из
# них — самодостаточный инструмент тестера (enodia-diag.py / enodia-clean.py): он исполняет нас
# через `base64 -d | sh`, то есть БЕЗ единой переменной окружения. В режиме «всё на накопителе»
# каталоги на флеше пусты, и артефакт описал бы НЕ ТУ систему: «нет VERSION», «каталог пуст»,
# «транспорт не выбран» при живом туннеле. Спрашиваем бутстрап и только по ФАКТУ отсутствия —
# у роутера с обычной раскладкой не тратится ни одного форка.
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
if [ ! -f "$ENODIA_DIR/VERSION" ] && [ -f "$ENODIA_BOOT/boot.sh" ]; then
    _bp=$(sh "$ENODIA_BOOT/boot.sh" paths 2>/dev/null)
    _bd=$(printf '%s\n' "$_bp" | sed -n 's/^dir=//p' | tail -1)
    _bs=$(printf '%s\n' "$_bp" | sed -n 's/^state=//p' | tail -1)
    _bb=$(printf '%s\n' "$_bp" | sed -n 's/^bin=//p' | tail -1)
    case "$_bd" in /*) ENODIA_DIR="$_bd" ;; esac
    case "$_bs" in /*) ENODIA_STATE="$_bs" ;; esac
    case "$_bb" in /*) ENODIA_BIN="$_bb" ;; esac
    unset _bp _bd _bs _bb
fi
# Наши каталоги ОДНИМ списком: их перечисляют разбивка занятого, обход «не нашего» и
# текстовый ТОП. Три копии перечня разъехались бы на первом же новом каталоге, и цена
# у расхождения разная в каждом месте — от «состояние засчиталось в систему роутера»
# до «мусор в каталоге бинарей не виден кнопке очистки».
# ЧЕТВЁРТЫЙ — резидентный бутстрап на /data (boot.sh + библиотеки поиска накопителя +
# заглушка). Он маленький (десятки килобайт), но в режиме полной установки на накопитель это
# ЕДИНСТВЕННОЕ наше, что лежит на флеше роутера: не назови мы его — разбивка занятого показала
# бы «наших файлов на флеше нет», хотя они есть, и он же не попал бы в обход «не нашего».
# Сам $ENODIA_BOOT объявлен ВЫШЕ — там, где у него первый потребитель (разбор путей бутстрапа).
# Check writers with daemon-lib.sh::pid_runs before classifying downloads or space probes as junk.
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
DRY=0
MODE=text
# Пустой аргумент = историчный text-режим (отчёт + чистка) — так нас зовёт enodia-clean.py.
# А вот НЕИЗВЕСТНЫЙ верб раньше проваливался СЮДА ЖЕ, то есть опечатка в вызове («jsno», будущий
# верб на старом роутере) молча УДАЛЯЛА мусор вместо того, чтобы отказаться. Отвечаем usage.
case "${1:-}" in
    "")     : ;;
    dryrun) DRY=1 ;;
    json)   MODE=json ;;
    clean)  MODE=clean ;;
    # ТОЛЬКО перечислить непустые логи в ОЗУ и выйти. Верб read-only и нужен ЧУЖОЙ стороне:
    # «Логи роутера» в enodia.py держал СВОЙ список имён и отстал ровно так же, как отставал
    # дамп (04.08.2026: мимо ПК-просмотра проходили doh, subs-update, support, panel-tls,
    # enodia-dnsq, transport-awg-setup и все пер-слотовые). Список мусора и логов в ОЗУ — истина
    # ОДНА, и живёт она здесь; потребители обязаны СПРАШИВАТЬ, а не копировать.
    ramlogs-list) MODE=ramlogs-list ;;
    stocklogs-set|stocklogs-apply|stocklogs-restore) MODE=$1 ;;
    *) echo "usage: $0 [dryrun|json|clean [junk snaps ramlogs stocklogs]|ramlogs-list|stocklogs-set <stock|compact|ram>|stocklogs-apply|stocklogs-restore]" >&2; exit 2 ;;
esac

# --- примитивы размера ---------------------------------------------------------------
# busybox du умеет только -s -k (нет -b/-c): считаем в КИЛОБАЙТАХ и переводим в байты сами.
# Размер блочный (с хвостом кластера) — это и правильно: панель показывает, сколько реально
# занято на UBIFS, а не сумму логических длин.
#
# `-x` (не пересекать границу ФС) ОБЯЗАТЕЛЕН, и вот почему (измерено на BE7000): в `/data`
# смонтирована ЧУЖАЯ файловая система — `/dev/mapper/sec_cfg` (ext4) на `/data/etc/config`,
# а её образ лежит тут же файлом `/data/sec_cfg/data.vol` (4 МБ). Без `-x` содержимое образа
# считалось ДВАЖДЫ: один раз как сам файл-контейнер, второй — как смонтированный каталог, и
# «Система роутера» раздувалась на ~140 КБ из воздуха. `--exclude` у busybox НЕТ, `-x` есть.
sz_k() {                        # суммарный размер СУЩЕСТВУЮЩИХ путей, КБ
    _t=0
    for _p in "$@"; do
        [ -e "$_p" ] || continue
        _v=$(du -xsk "$_p" 2>/dev/null | awk '{print $1}')
        case "$_v" in ''|*[!0-9]*) _v=0 ;; esac
        _t=$((_t+_v))
    done
    echo "$_t"
}
# ТОМ, о котором идёт речь, спрашиваем ПО ПУТИ нашего каталога: `df /data` — литерал, а на
# BE10000 `/data` = стоковый cfg-том (4.7 МБ), тогда как наш код и мусор живут на `/data/usr`.
# Разбивка «чем занято» и цифра «освободилось» обязаны быть про ОДИН И ТОТ ЖЕ том (следит C50).
# ГАРД ЧИСЛОВОЙ (`+0`). `df` по НЕСУЩЕСТВУЮЩЕМУ пути печатает в stdout один ЗАГОЛОВОК, и
# `tail -1` отдаёт его как строку данных ($NF="on", $(NF-4)="Used"). Прежний `$(NF-4)>0`
# его НЕ отсекал: у awk сравнение нечислового поля с числом идёт как СТРОКОВОЕ, а
# "Used" > "0" истинно (замерено на busybox awk 1.25.1 31.08.2026) — отсюда «Флеш on» в
# панели и «Division by zero» в дампе. `+0` принуждает поле к числу.
# ПО ПУТИ — ОДНО выражение на любой том: у чистки их бывает ДВА (том кода и том стокового лога — см. режим clean).
df_k_at()  { df -k "$1" 2>/dev/null | tail -1 | awk 'NF>=5 && $(NF-4)+0>0{print $(NF-4)" "$(NF-3)" "$(NF-2)}'; }
df_mp_at() {
    df -k "$1" 2>/dev/null | tail -1 | awk '{
        for (i=NF; i>1; i--) if ($i ~ /^[0-9]+%$/) break
        if (i>=4 && $(i-3)+0>0 && i<NF) {
            m=$(i+1); for (j=i+2; j<=NF; j++) m=m " " $j
            print m
        }
    }'
}
flash_mount() {
    _flash_anchor="$ENODIA_BOOT"
    while [ -n "$_flash_anchor" ] && [ ! -d "$_flash_anchor" ]; do
        _flash_anchor="${_flash_anchor%/*}"
    done
    df_mp_at "${_flash_anchor:-/}"
}
df_k()  { df_k_at "$ENODIA_DIR"; }
df_mp() { df_mp_at "$ENODIA_DIR"; }

# --- ЕДИНЫЙ список мусора (используют ВСЕ три режима) ---------------------------------
# Одна копия на текстовый отчёт, json и clean: разъехавшиеся списки — ровно та грабля, из-за
# которой инлайн-дубль правил в vpn-toggle отставал от mark-core. Печатает пути по одному в
# строке; несуществующие отсеивает сам (busybox без nullglob оставляет литерал глоба).
junk_candidates() {
    # ТОЛЬКО пути на /data: сумма отсюда идёт в разбивку «чем занят ФЛЕШ», и один путь из /tmp
    # (RAM) добавил бы к обещанию «освободится» байты, которых на флеше нет — тот самый класс
    # «панель называет разные числа про одно место». Мусор в ОЗУ убирают другие руки: остаток
    # отработавшего снималщика подбирает установщик (см. install.sh).
    # СНИМОК ОТКАТА — НЕ МУСОР (ревью ветки pkg-update, круг 1). Он живёт в $ENODIA_STATE/.gh-backup (пакетное обновление,
    # 30.09.2026), он ОДИН и он — единственная точка отката: экран чистки звал его «бэкапом обновления, восстанавливать нечего», и
    # отмеченный по умолчанию «Мусор» молча снимал «Откатить». Место под него держит сам установщик пакета (снимает прежний после
    # удачной замены). Мусор — только каталог в КОДЕ: снимки пофайлового апдейтера, откатывать к которым новый путь не умеет.
    for _t in "$ENODIA_DIR/.gh-backup" "$ENODIA_DIR/backups" "$ENODIA_DIR/.dl"; do
        [ -e "$_t" ] && echo "$_t"
    done
    # Расширения-мусор ищем в КАЖДОМ нашем каталоге: `iplist.conf.new` рождается у состояния,
    # `xray.new` — у бинарей (оборванный перенос на накопитель), `*.bak` — у кода.
    # ВРЕМЯНКИ-ТОЧКИ — ОТДЕЛЬНЫМ ГЛОБОМ: `*` у шелла НЕ совпадает с ведущей точкой, а почти всё
    # состояние у нас — файлы-точки, и их времянки тоже (`.panel-layout.<pid>.new`,
    # `.sub-info.<pid>.new`, `.subs.new`). Писатель кладёт такую рядом и тут же делает `mv`, так
    # что осиротеть она может, только если его убили между записью и переносом, — но тогда её
    # не видел никто, хотя код писателя уверял, что «хвост .new опознаёт чистка».
    # ТОЛЬКО `.new`, А НЕ ВСЕ МАСКИ СРАЗУ: файлы-точки `.proto-install.log`, `.zapret-install.log`,
    # `.gh-update.log` — не мусор, а СОСТОЯНИЕ, панель читает из них последнюю строку («что
    # сейчас идёт»); `.*.log` снёс бы ответ на вопрос, который человек задаёт прямо сейчас.
    _cl_installing=0
    if [ -f "$ENODIA_STATE/.gh-update.recovery" ] || [ -f "$ENODIA_STATE/.proto-install.tx" ] ||
        [ -f "$ENODIA_BOOT/.mod-recovery" ] ||
        ( [ -f "$ENODIA_DIR/daemon-lib.sh" ] && . "$ENODIA_DIR/daemon-lib.sh" && pkg_install_alive ) ||
        { [ -f "$ENODIA_DIR/packages.sh" ] && sh "$ENODIA_DIR/packages.sh" busy >/dev/null 2>&1; }; then
        _cl_installing=1
    fi
    _cl_swlock=${ENODIA_SWITCH_LOCK:-/tmp/enodia-switching.lock}
    for _d in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do
        for _t in "$_d"/*.bak "$_d"/*.new "$_d"/.*.new "$_d"/*.tar.gz "$_d"/*.tgz "$_d"/*.zip "$_d"/*.log; do
            case "${_t##*/}" in
                .doh-*.stage-*.new|.dns-fwd.*.new) [ ! -e "$_cl_swlock" ] || continue ;;
                *.new|*.stage|.proto-install.tx*) [ "$_cl_installing" = 0 ] || continue ;;
            esac
            [ -e "$_t" ] && echo "$_t"
        done
    done
    # The installer owns the stage namespace and the live-owner check.
    if [ "$_cl_installing" = 0 ] && [ -f "$ENODIA_DIR/store-lib.sh" ]; then
        ( . "$ENODIA_DIR/store-lib.sh"; if command -v bin_install_junk >/dev/null 2>&1; then bin_install_junk "$ENODIA_BIN"; fi )
    fi
    # БРОШЕННАЯ ЗАКАЧКА — `<файл>.dl` от gh-update.sh (бинарь до 8 МБ рядом с бинарями, манифест у состояния): закачку
    # оборвали (ребут, `kill -9` операции), и файл лежал до следующей закачки ТОГО ЖЕ файла, невидимый кнопке (бэклог ревью
    # ветки fix/dot-tails, круг 2). Мусор он, только пока апдейтера нет в живых: идущую закачку сносить нельзя, а ВОЗРАСТ
    # тут не судья — у брошенной в прошлую загрузку отметка «старше загрузки», и age_since честно отдаёт 0.
    set --
    for _d in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do
        for _t in "$_d"/*.dl "$_d"/.*.dl; do [ -f "$_t" ] && set -- "$@" "$_t"; done
    done
    if [ "$#" -gt 0 ] && ! junk_writer_alive 'gh-update\.sh'; then
        printf '%s\n' "$@"
    fi
    # A power cut can strand the synchronized flash probe before the installer unlinks it.
    set --
    for _t in "$ENODIA_DIR"/.enodia-space-probe.*; do
        [ -f "$_t" ] && set -- "$@" "$_t"
    done
    if [ "$#" -gt 0 ] && ! junk_writer_alive '(^|[ /])pkg-install\.sh( |$)'; then
        printf '%s\n' "$@"
    fi
    # A killed DNS edit can strand .doh-*.stage-* files in $ENODIA_STATE; sweep only while no switch holds the lock.
    if [ ! -e "$_cl_swlock" ]; then
        for _t in "$ENODIA_STATE"/.doh-*.stage-new "$ENODIA_STATE"/.doh-*.stage-old; do
            [ -f "$_t" ] && printf '%s\n' "$_t"
        done
    fi
    return 0
}
# The packaged standalone cleaner carries the same mount helpers as the installed script.
if ! command -v mount_tree_clear >/dev/null 2>&1; then
    if [ -f "$ENODIA_DIR/mount-lib.sh" ]; then . "$ENODIA_DIR/mount-lib.sh"
    elif [ -f "$ENODIA_BOOT/mount-lib.sh" ]; then . "$ENODIA_BOOT/mount-lib.sh"; fi
fi

clean_unmounted_tree() {
    for _cut_root in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do
        case "$1" in "$_cut_root"/*) mount_tree_clear "$_cut_root" "$1"; return $? ;; esac
    done
    return 1
}

junk_targets() {
    junk_candidates | while IFS= read -r _jt; do
        if clean_unmounted_tree "$_jt"; then printf '%s\n' "$_jt"; fi
    done
}

# Match the script in argv through pid_runs. If the library is absent, preserve the candidates.
junk_writer_alive() {
    command -v pid_runs >/dev/null 2>&1 || return 0
    for _p in /proc/[0-9]*; do pid_runs "${_p#/proc/}" "$1" && return 0; done
    return 1
}

# Снимки списков/гео — ФОЛБЭК, не мусор (см. шапку): отдельная группа, отдельная галочка.
snap_targets() {
    for _t in "$ENODIA_STATE/.iplist.snapshot" "$ENODIA_STATE"/geo/.snap-* \
              "$ENODIA_STATE"/lists/*/.snapshot; do
        [ -e "$_t" ] && clean_unmounted_tree "$_t" && printf '%s\n' "$_t"
    done
    return 0
}

# Логи В ОЗУ. Список ЯВНЫЙ, а не `/tmp/*.log`: рядом лежат СТОКОВЫЕ логи Xiaomi
# (wifi_analysis.log, ssh_patch.log, *.bootcheck.log) — обрезать чужое мы не вправе.
RAM_LOGS="enodia-dnsq enodia-restore enodia-startup enodia-bin-purge enodia-store-mode enodia-watchdog enodia-pkg-restart enodia-dns-filter enodia-img
enodia-byedpi enodia-byedpi-test-run enodia-doh enodia-dnsfwd-5054 enodia-dnsfwd-5055 enodia-dnsfwd-5056 enodia-hev enodia-hysteria
enodia-iplist-update enodia-notify enodia-notify-event enodia-panel-tls enodia-subs-update
enodia-support enodia-switch-vpn-setup enodia-transport-awg-setup enodia-xiaomi-bypass
enodia-zapret-nfqws hytest ussl-dbg xray xray-access
byedpi byedpi-test-run doh hev hysteria iplist-update notify notify-event panel-tls
subs-update support switch-vpn-setup transport-awg-setup zapret-nfqws"
# ХВОСТ СПИСКА — ИМЕНА ДО 02.09.2026, когда наши логи в /tmp получили префикс `enodia-`. Они не
# «на всякий случай»: обновление меняет СКРИПТЫ, а демон (hev, byedpi, hysteria) продолжает
# писать в файл, открытый по СТАРОМУ пути, — до собственного перезапуска. Не знай мы старого
# имени, кнопка «очистить логи» перестала бы видеть ровно тот мегабайт, который сейчас растёт.
# Уйдут отсюда, когда уйдёт последняя установка тех версий; ребут снимает их сам (/tmp = ОЗУ).
# `xray*` префикса НЕ получил осознанно: путь его логов лежит ВНУТРИ конфигов на /data.
# `xray-access` остаётся в списке НАРОЧНО, хотя с 29.08.2026 его никто не пишет: генераторы
# конфига ставят "access": "none", а старый путь гасит xray-transport.sh (access_off). Но конфиг
# живёт на /data и переживает обновление скриптов ⇒ на роутере, который ещё ни разу не поднимал
# xray после апдейта, простыня на 15 МБ/сут лежит в ОЗУ и убрать её должно быть чем.
# У ДОП-ВЫХОДА свой инстанс демона и свой лог (`xray-s3.log`, `hev-s3.log`, `byedpi-s3.log`,
# `hysteria-s3.log`, `xray-s3.access.log` — этот с 30.08.2026 тоже НИКТО не пишет, слот получает
# «none», но у ставившихся раньше он лежит), а у проверки конфигов — свой на каждый временный
# порт (`xray-test.10812.log`). Список выше их не знал, то есть логи выходов росли в ОЗУ, и
# кнопка «очистить логи» их не видела — а именно они пишутся так же бойко, как основные.
# Имена ПРОИЗВОДНЫЕ, но перечень остаётся явным: маску `/tmp/*.log` брать по-прежнему нельзя.
RAM_LOGS_SLOT="xray enodia-hev enodia-hysteria enodia-byedpi hev hysteria byedpi"  # демоны с пер-слотовым инстансом (+ имена до префикса)
RAM_SLOT_IDS="2 3 4 5 6 7 8 9 10 11 12 13"                     # диапазон номеров выходов (slots.sh)
RAM_XTEST_PORTS="10812 10813 10814 10815 10816 10817 10818 10819"   # xray-test.sh
# The free-server ticket under /tmp/enodia-panel-jobs is a private result,
# retained by its owner until a new search or reboot.
# The watchdog keeps /tmp/enodia-failback.stamp.premium.* until reboot to preserve the probe interval.
# The probe failure log keeps /tmp/enodia-probe-fail.* until reboot to preserve its rate limit.
# The Premium request marks /tmp/enodia-premium-gate.* likewise expire by uptime and stay until reboot.
# /tmp/enodia-free-mod/lease stays in place until reboot so flock always sees the same inode.
# /tmp/enodia-heal.lock.free-save is removed by heal after it retries the rollback.
# A carrier daemon's start keeps the previous run's tail beside its log as `<log>.prev` (daemon-lib.sh::daemon_log_fresh) — the
# same RAM, so «очистить логи» sees it next to its log.
ramlog_one() { [ -s "$1" ] && echo "$1"; [ -s "$1.prev" ] && echo "$1.prev"; return 0; }
ramlog_targets() {
    for _n in $RAM_LOGS; do ramlog_one "/tmp/$_n.log"; done
    for _i in $RAM_SLOT_IDS; do
        for _n in $RAM_LOGS_SLOT; do ramlog_one "/tmp/$_n-s$_i.log"; done
        [ -s "/tmp/xray-s$_i.access.log" ] && echo "/tmp/xray-s$_i.access.log"
    done
    for _p in $RAM_XTEST_PORTS; do
        [ -s "/tmp/xray-test.$_p.log" ] && echo "/tmp/xray-test.$_p.log"
        [ -s "/tmp/xray-test.$_p.access.log" ] && echo "/tmp/xray-test.$_p.access.log"
    done
    return 0
}

# --- РАЗБИВКА занятого по категориям --------------------------------------------------
# Бинари: см. шапку (эвристика). Мусорные расширения исключаем ЗДЕСЬ же, иначе `xray.new`,
# оставшийся от оборванного обновления, посчитался бы дважды — и как бинарь, и как мусор.
bin_targets() {
    for _f in "$ENODIA_BIN"/*; do
        [ -f "$_f" ] || continue
        # ГРАБЛЯ: перенос строки внутри case-паттерна писать НЕЛЬЗЯ — обратный слэш склеит
        # его с отступом следующей строки, и получится паттерн с ВЕДУЩИМИ ПРОБЕЛАМИ,
        # который не совпадёт ни с чем. Держим одной строкой.
        case "$_f" in
            *.sh|*.conf|*.json|*.yaml|*.yml|*.txt|*.md|*.example|*.bak|*.new|*.dl|*.tar.gz|*.tgz|*.zip|*.log|*/VERSION) continue ;;
        esac
        case "$_f" in *.sqfs) echo "$_f"; continue ;; esac
        [ -x "$_f" ] && echo "$_f"
    done
    # Стейдж bin/*.user приезжает ВМЕСТЕ С КОДОМ и живёт в его каталоге, пока установщик
    # его не съест (`mv`). Считаем в бинари: человек ищет мегабайты xray, а не их место.
    [ -d "$ENODIA_DIR/bin" ] && echo "$ENODIA_DIR/bin"
    return 0
}
cfg_targets() {
    for _t in "$ENODIA_STATE/configs" "$ENODIA_STATE/xray-configs" "$ENODIA_STATE/server" \
              "$ENODIA_STATE"/*.conf "$ENODIA_STATE"/*.json "$ENODIA_STATE"/*.yaml \
              "$ENODIA_STATE"/*.yml; do
        [ -e "$_t" ] && echo "$_t"
    done
    return 0
}
lst_targets() {
    for _t in "$ENODIA_STATE/lists" "$ENODIA_STATE/geo"; do [ -e "$_t" ] && echo "$_t"; done
    [ -e "$ENODIA_STATE/.iplist.snapshot" ] && echo "$ENODIA_STATE/.iplist.snapshot"
    return 0
}
sh_targets() { for _t in "$ENODIA_DIR"/*.sh; do [ -e "$_t" ] && echo "$_t"; done; return 0; }

# --- НЕ наше на /data: перечислить КУСКАМИ, а не одной строкой «прочее» ------------------
# Раньше это была ОДНА цифра «Система роутера ≈ 7 МБ» = `du(/data) − du(ENODIA_DIR)`, и она не
# отвечала на единственный вопрос, ради которого её открывают: «а это ВООБЩЕ что и можно ли
# с этим что-то сделать?». На BE7000 внутри сидят четыре разные сущности с разной судьбой
# (контейнер настроек фиксированного размера · логи прошивки · конфиги прошивки · служебное),
# и валить их в одну строку — то же самое, что валить в одну кнопку три группы чистки.
#
# Список строим ОБХОДОМ, а не жёстким перечнем путей: на AX3600/BE3600 состав /data другой, и
# захардкоженные `/data/sec_cfg`&Co молча показали бы там ноль, а весь объём свалился бы в
# «прочее» — ровно та непрозрачность, от которой уходим. Правило обхода: печатаем верхний
# уровень, но ветку, ВЕДУЩУЮ к нашему каталогу, раскрываем глубже — иначе получили бы
# «/data/usr — 15 МБ», где 13 из них наши собственные.
# Каталогов у нас ТРИ, и все три — соседи: пропустить надо КАЖДЫЙ. Пропустив только каталог
# кода, мы записали бы настройки и бинари в «Систему роутера» — графу «сделать нельзя ничего».
# Порядок проверок важен: сперва «это МЫ?» (пропуск), и только потом «мы ВНУТРИ?» (спуск).
sys_walk() {
    for _p in "${1%/}"/* "${1%/}"/.[!.]*; do
        [ -e "$_p" ] && [ ! -L "$_p" ] && [ "$(df_mp_at "$_p")" = "$2" ] || continue
        _ours=0
        for _o in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do
            if [ "$_p" = "$_o" ]; then _ours=1; break; fi
            case "$_o" in "$_p"/*) _ours=2 ;; esac
        done
        if [ "$_ours" = 1 ]; then continue; fi
        if [ "$_ours" = 2 ]; then sys_walk "$_p" "$2"; else echo "$_p"; fi
    done
    return 0
}

# --- СТОКОВЫЙ СИСТЕМНЫЙ ЛОГ НА ФЛЕШЕ (группа stocklogs) -------------------------------
# ЕДИНСТВЕННОЕ место, где мы трогаем НЕ СВОЁ, поэтому список предельно узкий и явный.
# Замер BE7000 18.08.2026: /data/usr/log = 3.8 МБ (messages.0 — 3.1 МБ + пять .gz), держателя
# дескриптора нет ни у одного файла (живой syslog пишет в /tmp/messages, то есть в ОЗУ).
# Правило то же, что у наших логов: РОТАЦИЯ (имя с точкой) — удаляем, ЖИВОЙ файл (без точки) —
# обрезаем. Живого на BE7000 тут нет вовсе, но на прошивке, где syslog пишет прямо на флеш,
# удаление отдало бы место лишь после перезапуска демона — а обрезание работает всегда.
#
# ЧТО СЮДА НЕ ВХОДИТ И ПОЧЕМУ (иначе допишут «за компанию»):
#   login_records          — история входов, это ДАННЫЕ пользователя, а не лог;
#   wifi_analysis.log.*    — 394 байта, цена внимания выше выигрыша;
#   /data/sec_cfg          — стоковое защищённое хранилище, переписывается по cron;
#   /data/etc/mipctl       — данные mipctld, того самого, над чьими цепочками стоит наша маркировка;
#   /data/etc/crontabs/*   — там лежит dropbearmulti от xmir-patcher: снести = потерять SSH.
# ЦЕНА, которую панель обязана назвать: это ЕДИНСТВЕННЫЙ лог, переживающий ребут, и ровно его
# кладёт в архив `dump.sh archive`. Снёс — разбирать «что было до перезагрузки» будет нечем.
STOCK_LOG_DIR=/data/usr/log
STOCK_LOG_RULE=/etc/logrotate.d/messages
STOCK_LOG_SOURCE=/var/messages
STOCK_LOG_RAM=/tmp/enodia-stocklogs
STOCK_LOG_LOCK=/tmp/enodia-stocklogs-mode.lock
STOCK_LOG_PREF="$ENODIA_STATE/.stocklogs-mode"
STOCK_LOG_ORIGINAL="$ENODIA_STATE/.stocklogs-original"
STOCK_LOG_COMPACT_COUNT=3

stocklogs_rule() {
    case "$1" in
        stock)   _sl_dir=$STOCK_LOG_DIR; _sl_rotate=6; _sl_perm=755; _sl_delay=delaycompress ;;
        compact) _sl_dir=$STOCK_LOG_DIR; _sl_rotate=$STOCK_LOG_COMPACT_COUNT; _sl_perm=755; _sl_delay=nodelaycompress ;;
        ram)     _sl_dir=$STOCK_LOG_RAM; _sl_rotate=1; _sl_perm=700; _sl_delay=delaycompress ;;
        *) return 1 ;;
    esac
    [ "$1" = stock ] || printf '# Managed by Enodia (system log)\n'
    printf '%s {\n\tsize 3072k\n\tcreateolddir %s root root\n\tolddir %s\n\tcopytruncate\n\tsu root root\n\tstart 0\n\trotate %s\n\t%s\n\tcompress\n}\n' \
        "$STOCK_LOG_SOURCE" "$_sl_perm" "$_sl_dir" "$_sl_rotate" "$_sl_delay"
}
stocklogs_signature() { awk '{ sub(/#.*/, ""); if (NF) { $1=$1; print } }' "$@"; }
stocklogs_stock_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(wc -c < "$1")" -le 4096 ] &&
        [ "$(stocklogs_signature "$1")" = "$(stocklogs_rule stock | stocklogs_signature)" ]
}
stocklogs_current() {
    if [ -L "$STOCK_LOG_RULE" ]; then echo custom; return; fi
    if [ ! -f "$STOCK_LOG_RULE" ]; then echo unavailable; return; fi
    if [ "$(wc -c < "$STOCK_LOG_RULE")" -gt 4096 ]; then echo custom; return; fi
    _sl_text=$(cat "$STOCK_LOG_RULE")
    for _sl_mode in compact ram; do
        [ "$_sl_text" != "$(stocklogs_rule "$_sl_mode")" ] || { echo "$_sl_mode"; return; }
    done
    if stocklogs_stock_file "$STOCK_LOG_RULE"; then echo stock; else echo custom; fi
}
stocklogs_valid() { case "$1" in stock|compact|ram) return 0 ;; *) return 1 ;; esac; }
stocklogs_allow() {
    case "$1" in
        unavailable) echo "В этой прошивке нет поддерживаемого правила ротации системного лога."; return 1 ;;
        custom) echo "У системного лога своё правило ротации. Измените его вручную."; return 1 ;;
    esac
    return 0
}
stocklogs_save_original() {
    # Called only with a stock rule live. Firmware can refresh those bytes even on persistent /etc.
    if stocklogs_stock_file "$STOCK_LOG_ORIGINAL"; then
        cmp -s "$STOCK_LOG_ORIGINAL" "$STOCK_LOG_RULE" && return 0
    fi
    ( umask 077; lbl_commit_out "$STOCK_LOG_ORIGINAL" cat "$STOCK_LOG_RULE" )
}
stocklogs_compact_latest() {
    _sl_raw="$STOCK_LOG_DIR/messages.0"
    [ -e "$_sl_raw" ] || [ -L "$_sl_raw" ] || return 0
    [ -f "$_sl_raw" ] && [ ! -L "$_sl_raw" ] || return 1
    _sl_held="$_sl_raw.enodia-$$"
    _sl_stage="$_sl_held.partial.gz"
    [ ! -e "$_sl_held" ] && [ ! -L "$_sl_held" ] || return 1
    mv "$_sl_raw" "$_sl_held" || return 1
    # A rotation may have occupied .0.gz since we took the raw archive. Never replace it.
    if ( umask 077; lbl_commit_out "$_sl_stage" gzip -c "$_sl_held" ) && {
        { [ ! -e "$_sl_raw.gz" ] && [ ! -L "$_sl_raw.gz" ] && ln "$_sl_stage" "$_sl_raw.gz"; } ||
        { [ ! -e "$_sl_held.gz" ] && [ ! -L "$_sl_held.gz" ] && ln "$_sl_stage" "$_sl_held.gz"; }
    }; then
        rm -f "$_sl_held" "$_sl_stage"
        return $?
    fi
    rm -f "$_sl_stage" 2>/dev/null
    # If a rotation already put a new file there, keep the archived copy under its separate name.
    [ -e "$_sl_raw" ] || [ -L "$_sl_raw" ] || mv "$_sl_held" "$_sl_raw"
    return 1
}
stocklogs_trim_compact() {
    for _sl_file in "$STOCK_LOG_DIR"/messages.[0-9]*; do
        [ -f "$_sl_file" ] && [ ! -L "$_sl_file" ] || continue
        _sl_index=${_sl_file##*/messages.}; _sl_index=${_sl_index%.gz}
        case "$_sl_file" in
            */messages.0.enodia-*)
                _sl_pid=${_sl_index#0.enodia-}
                case "$_sl_pid" in ''|*[!0-9]*) continue ;; esac
                rm -f "$_sl_file" || return 1
                continue ;;
        esac
        case "$_sl_index" in ''|*[!0-9]*) continue ;; esac
        [ "$_sl_index" -ge "$STOCK_LOG_COMPACT_COUNT" ] || continue
        rm -f "$_sl_file" || return 1
    done
}
stocklogs_apply_mode() {
    _sl_prev=$(stocklogs_current)
    stocklogs_allow "$_sl_prev" || return 1
    if [ "$1" = ram ] && { [ -L "$STOCK_LOG_RAM" ] || { [ ! -d "$STOCK_LOG_RAM" ] && ! mkdir -m 700 "$STOCK_LOG_RAM"; }; }; then
        echo "Не удалось подготовить каталог архива в ОЗУ."
        return 1
    fi
    if [ "$_sl_prev" = "$1" ]; then
        [ "$1" != compact ] || stocklogs_trim_compact
        return $?
    fi
    if [ "$_sl_prev" = stock ] && ! stocklogs_save_original; then
        echo "Не удалось сохранить исходное правило ротации."
        return 1
    fi
    # Immediate rotation would otherwise strand the uncompressed stock archive as a .backup.
    if [ "$1" = compact ] && ! stocklogs_compact_latest; then
        echo "Не удалось сжать предыдущий архив системного лога."
        return 1
    fi
    # Stage on the same filesystem under a suffix ignored by logrotate's include.
    if ( umask 022
         [ "$(stocklogs_current)" = "$_sl_prev" ] || exit 1
         if [ "$1" = stock ] && stocklogs_stock_file "$STOCK_LOG_ORIGINAL"; then
             lbl_commit_out_as "$STOCK_LOG_RULE.enodia-$$.disabled" "$STOCK_LOG_RULE" cat "$STOCK_LOG_ORIGINAL"
         else
             lbl_commit_out_as "$STOCK_LOG_RULE.enodia-$$.disabled" "$STOCK_LOG_RULE" stocklogs_rule "$1"
         fi ); then return 0; fi
    echo "Не удалось применить режим системного лога."
    return 1
}
stocklogs_finish_mode() {
    [ "$1" != compact ] || stocklogs_trim_compact || {
        echo "Сжатие включено, но не удалось убрать лишние архивы системного лога. Выберите этот режим ещё раз."
        return 1
    }
}
stocklogs_mutate() {
    [ ! -f "$ENODIA_DIR/label-lib.sh" ] || . "$ENODIA_DIR/label-lib.sh"
    command -v lbl_lock_take >/dev/null 2>&1 || { echo "Обновите скрипты роутера."; return 1; }
    lbl_lock_take "$STOCK_LOG_LOCK" 'clean\.sh' || { echo "Режим системного лога уже меняется. Повторите через несколько секунд."; return 1; }
    trap 'lbl_lock_drop "$STOCK_LOG_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    case "$MODE" in
        stocklogs-set)
            stocklogs_valid "$1" || { echo "Выберите режим системного лога."; return 1; }
            stocklogs_allow "$(stocklogs_current)" || return 1
            _sl_old=$(cat "$STOCK_LOG_PREF" 2>/dev/null)
            if [ "$_sl_old" != "$1" ] && ! ( umask 077; lbl_commit "$STOCK_LOG_PREF" "$1" ); then
                echo "Не удалось сохранить режим системного лога."
                return 1
            fi
            if ! stocklogs_apply_mode "$1"; then
                [ "$_sl_old" = "$1" ] || ( umask 077; lbl_commit "$STOCK_LOG_PREF" "$_sl_old" ) || echo "Сохранённый выбор будет применён при следующем запуске."
                return 1
            fi
            stocklogs_finish_mode "$1" || return 1
            echo "Режим системного лога сохранён."
            ;;
        stocklogs-apply)
            [ -f "$STOCK_LOG_PREF" ] || return 0
            _sl_choice=$(cat "$STOCK_LOG_PREF" 2>/dev/null)
            stocklogs_valid "$_sl_choice" || { echo "Выберите режим системного лога."; return 1; }
            stocklogs_apply_mode "$_sl_choice" && stocklogs_finish_mode "$_sl_choice"
            ;;
        stocklogs-restore)
            case "$(stocklogs_current)" in
                compact|ram) stocklogs_apply_mode stock ;;
                custom) stocklogs_allow custom || return 0 ;;
            esac
            ;;
    esac
}
case "$MODE" in
    stocklogs-*) stocklogs_mutate "$2"; exit $? ;;
esac

stocklog_rotated() {   # ротации — удаляем
    for _t in "$STOCK_LOG_DIR"/messages.*; do [ -f "$_t" ] && echo "$_t"; done
    return 0
}
stocklog_live() {      # живой лог, если он на этой прошивке лежит на флеше, — обрезаем
    [ -s "$STOCK_LOG_DIR/messages" ] && echo "$STOCK_LOG_DIR/messages"
    return 0
}
stocklog_targets() { stocklog_rotated; stocklog_live; return 0; }

sum_of() { sz_k $("$@" | tr '\n' ' '); }   # КБ по списку из функции-перечислителя

# =====================================================================================
# РЕЖИМ ramlogs-list — перечень непустых логов в ОЗУ (по одному пути в строке). Read-only.
# Стоит ДО json/clean: отвечает и выходит, ничего не считая (его зовут по SSH за одну строку).
# =====================================================================================
if [ "$MODE" = ramlogs-list ]; then
    ramlog_targets
    exit 0
fi

# =====================================================================================
# РЕЖИМ json — срез для панели. НИЧЕГО не меняет.
# =====================================================================================
if [ "$MODE" = json ]; then
    set -- $(df_k); TOT_K=${1:-0}; USED_K=${2:-0}; FREE_K=${3:-0}

    ENODIA_K=$(sz_k "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT")
    BIN_K=$(sum_of bin_targets)
    WEB_K=$(sz_k "$ENODIA_DIR/web")
    SCR_K=$(sum_of sh_targets)
    CFG_K=$(sum_of cfg_targets)
    LST_K=$(sum_of lst_targets)
    JNK_K=$(sum_of junk_targets)
    SNP_K=$(sum_of snap_targets)
    # ЗАПУСКАТЕЛЬ — СВОЕЙ категорией: он резидентен (всегда на флеше), а остальные наши каталоги в раскладке «всё на
    # накопителе» — на накопителе. В остатке «состояния» он записывался бы на чужой том (найдено ревью шага 6b, 23.09.2026).
    BOOT_K=$(sz_k "$ENODIA_BOOT")
    # «Состояние» — ОСТАТОК, а не своя сумма: десятки точек `.transport`/`.bypass-*`/`.events`
    # перечислять руками бессмысленно (список протухнет с первой новой фичей), а остаток
    # гарантирует, что категории СХОДЯТСЯ с du по каталогу и полоса не врёт.
    # Снимки уже сидят внутри LST_K/ENODIA_K — второй раз не прибавляем.
    ST_K=$((ENODIA_K - BIN_K - WEB_K - SCR_K - CFG_K - LST_K - JNK_K - BOOT_K))
    [ "$ST_K" -lt 0 ] && ST_K=0
    # Не наше — ПОКУСКОВО (sys_walk), плюс остаток «прочее»: он обязан быть около нуля, но
    # если прошивка заведёт новую сущность прямо в корне нашей ветки, лучше увидеть её в
    # «прочем», чем недосчитаться мегабайта в полосе.
    #
    # ГРАБЛЯ (измерено на живом BE7000): считать «не наше» как `df_used − du(ENODIA_DIR)` НЕЛЬЗЯ —
    # это вычитание ДВУХ РАЗНЫХ единиц. UBIFS ПРОЖИМАЕТ данные: du отдаёт ЛОГИЧЕСКИЙ размер,
    # df — реально занятые блоки. На роутере автора du по всему /data = 20944 КБ при df-занято
    # 15884 КБ, то есть сжатие «съедает» ~5 МБ разницы, и «прочее» вышло бы вдвое меньше
    # правды. Поэтому вся разбивка живёт в ОДНОЙ системе координат (du), а df отдаём отдельными
    # полями total/used/free — панель нормирует полосу на data_b, а не на used_b, и ПОДПИСЫВАЕТ
    # обе цифры рядом (иначе сумма по du ≈ ёмкости флеша читается как «занято всё»).
    FLASH_MP=$(flash_mount)
    DATA_K=0
    SYS_LIST=
    if [ -n "$FLASH_MP" ]; then
        DATA_K=$(sz_k "$FLASH_MP")
        SYS_LIST=$(sys_walk "$FLASH_MP" "$FLASH_MP" | while IFS= read -r _p; do
            [ -n "$_p" ] && echo "$(sz_k "$_p") $_p"
        done | sort -rn)
    fi
    SYS_K=0
    for _v in $(echo "$SYS_LIST" | awk '{print $1}'); do
        case "$_v" in ''|*[!0-9]*) continue ;; esac
        SYS_K=$((SYS_K+_v))
    done
    OTH_K=$((DATA_K - ENODIA_K - SYS_K)); [ "$OTH_K" -lt 0 ] && OTH_K=0

    kb() { echo $(( ${1:-0} * 1024 )); }
    printf '{"total_b":%s,"used_b":%s,"free_b":%s,"awg_b":%s,"data_b":%s,"sys_b":%s,"cats":[' \
        "$(kb "$TOT_K")" "$(kb "$USED_K")" "$(kb "$FREE_K")" "$(kb "$ENODIA_K")" "$(kb "$DATA_K")" \
        "$(kb "$SYS_K")"
    _first=1
    for _c in "bin $BIN_K" "web $WEB_K" "scripts $SCR_K" "configs $CFG_K" \
              "lists $LST_K" "state $ST_K" "junk $JNK_K" "boot $BOOT_K" "other $OTH_K"; do
        set -- $_c
        [ "$_first" = 1 ] || printf ','
        _first=0
        printf '{"id":"%s","b":%s}' "$1" "$(kb "$2")"
    done
    # sys[] — уже отсортирован по убыванию: панель рисует его как есть (своей сортировки не
    # держит), человеческие названия путей — там же, незнакомый путь показывается как есть.
    printf '],"sys":['
    _first=1
    # `ours` — НАШЕ ПО ИМЕНИ вне наших каталогов: по правилу именования проекта всё наше вне своих каталогов носит префикс
    # `enodia-` (так лежала /data/enodia-backup, и панель называла её прошивкой). Числом «не наше» (sys_b) не меняем.
    # `enodia.*` — времянки переезда кода (`usb-offload.sh` кладёт `enodia.new`/`enodia.old` рядом с каталогом): оборванный
    # питанием переезд оставляет копию кода в несколько мегабайт, и она не прошивка (ревью шага 6b, круг 3).
    echo "$SYS_LIST" | while read -r _b _p; do
        [ -n "$_p" ] || continue
        [ "$_first" = 1 ] || printf ','
        _first=0
        case "${_p##*/}" in enodia|enodia-*|enodia.*) _ou=true ;; *) _ou=false ;; esac
        printf '{"path":"%s","b":%s,"ours":%s}' "$_p" "$(kb "$_b")" "$_ou"
    done
    printf '],"junk":['
    _first=1
    junk_targets | while IFS= read -r _p; do
        [ "$_first" = 1 ] || printf ','
        _first=0
        printf '{"path":"%s","b":%s}' "$_p" "$(kb "$(sz_k "$_p")")"
    done
    printf '],"junk_b":%s,"snaps_b":%s,"snaps_n":%s,"ramlogs_b":%s,"ramlogs_n":%s,"stocklogs_b":%s,"stocklogs_n":%s,"stocklogs_mode":"%s"}\n' \
        "$(kb "$JNK_K")" "$(kb "$SNP_K")" "$(snap_targets | wc -l)" \
        "$(kb "$(sum_of ramlog_targets)")" "$(ramlog_targets | wc -l)" \
        "$(kb "$(sum_of stocklog_targets)")" "$(stocklog_targets | wc -l)" "$(stocklogs_current)"
    exit 0
fi

# =====================================================================================
# РЕЖИМ clean — чистка по группам, ответ JSON. Группы: junk (деф.) · snaps · ramlogs.
# =====================================================================================
if [ "$MODE" = clean ]; then
    shift
    # ГРАБЛЯ: переменную НЕЛЬЗЯ звать GROUPS — в bash это встроенный массив с GID'ами
    # пользователя, присваивание молча игнорируется (проверено: `GROUPS=junk` даёт «197609»,
    # и ни одна группа не срабатывает). busybox ash такого не знает, то есть на роутере
    # прошло бы, а на любом bash — нет; имя с префиксом снимает вопрос навсегда.
    CL_GROUPS=$(echo "$*" | tr ',' ' ')
    [ -z "$CL_GROUPS" ] && CL_GROUPS=junk
    has_g() { case " $CL_GROUPS " in *" $1 "*) return 0 ;; esac; return 1; }

    set -- $(df_k); BEFORE_K=${3:-0}
    freed_ram=0; n=0
    # ТОМОВ У ЧИСТКИ БЫВАЕТ ДВА (найдено 23.09.2026 на раскладке «всё на накопителе»). Мусор и снимки лежат на томе КОДА, а
    # стоковый лог — на флеше роутера всегда. Пока код на флеше, это один том; в раскладке `full` код на накопителе, и дельта
    # df тома кода стокового лога не видела вовсе (чистка лога отвечала «чистить было нечего»), а свою называла «на флеше».
    # Том кода — на накопителе, когда он не тот, где резидентный бутстрап (то же правило по факту, что packages.sh::
    # disk_on_store; своей библиотеки clean.sh не тянет — он вшит в enodia-clean.py). Том лога меряем отдельно, если он другой.
    CODE_ON_STORE=""; [ -d "$ENODIA_BOOT" ] && [ "$(df_mp)" != "$(df_mp_at "$ENODIA_BOOT")" ] && CODE_ON_STORE=1
    LOG_APART=""; [ -d "$STOCK_LOG_DIR" ] && [ "$(df_mp_at "$STOCK_LOG_DIR")" != "$(df_mp)" ] && LOG_APART=1
    LBEFORE_K=0; if [ -n "$LOG_APART" ]; then set -- $(df_k_at "$STOCK_LOG_DIR"); LBEFORE_K=${3:-0}; fi

    if has_g junk;  then junk_targets | while IFS= read -r _p; do clean_unmounted_tree "$_p" && rm -rf "$_p" 2>/dev/null; done; fi
    if has_g junk && [ -f "$ENODIA_DIR/proton.sh" ] &&
        { [ -e "$ENODIA_STATE/.proton-source.conf.enodia-new" ] || [ -e "$ENODIA_STATE/.proton-results.enodia-new" ]; }; then
        sh "$ENODIA_DIR/proton.sh" clean >/dev/null 2>&1
    fi
    if has_g snaps; then snap_targets | while IFS= read -r _p; do clean_unmounted_tree "$_p" && rm -rf "$_p" 2>/dev/null; done; fi
    # Логи не УДАЛЯЕМ, а обрезаем: демон держит дескриптор открытым (`>>`), удалённый файл
    # продолжил бы расти невидимкой до перезапуска демона — место бы не вернулось.
    if has_g ramlogs; then
        freed_ram=$(sum_of ramlog_targets)
        ramlog_targets | while IFS= read -r _p; do : > "$_p" 2>/dev/null; done
    fi
    # Стоковый лог: ротации удаляем, живой (если он на флеше) обрезаем — см. блок STOCK_LOG_DIR.
    # Выигрыш считает та же дельта df ниже: своей арифметики тут не заводим, иначе она разойдётся
    # с реальностью на сжатии UBIFS (текст жмётся втрое, и «освободил 3.8 МБ» было бы неправдой).
    if has_g stocklogs; then
        stocklog_rotated | while IFS= read -r _p; do rm -f "$_p" 2>/dev/null; done
        stocklog_live    | while IFS= read -r _p; do : > "$_p" 2>/dev/null; done
    fi
    # UBIFS пишет лениво: без sync `df` ещё несколько секунд показывает старое «занято»
    # и панель отрапортует «освобождено 0» при успешной чистке.
    sync 2>/dev/null
    set -- $(df_k); AFTER_K=${3:-0}
    n=$((AFTER_K - BEFORE_K)); [ "$n" -lt 0 ] && n=0
    nl=0
    if [ -n "$LOG_APART" ]; then set -- $(df_k_at "$STOCK_LOG_DIR"); nl=$(( ${3:-0} - LBEFORE_K )); [ "$nl" -lt 0 ] && nl=0; fi
    # msg собираем ЗДЕСЬ, а не в CGI: числа уже в переменных, а разбирать собственный JSON
    # обратно на busybox (без jq) — это sed по фигурным скобкам, который сломается первым же
    # новым полем. Флеш и ОЗУ называем РАЗДЕЛЬНО: чистка логов не даёт на /data ни байта, и
    # свести их в одну цифру значило бы соврать.
    # Единицу выбираем по величине: «0.0 МБ» на 4-килобайтном логе выглядит как «ничего не
    # сделал», хотя сделал.
    hum() { awk -v k="${1:-0}" 'BEGIN{ if(k<1024) printf "%d КБ", k; else printf "%.1f МБ", k/1024 }'; }
    msg=""
    if [ "$n" -gt 0 ]; then
        if [ -n "$CODE_ON_STORE" ]; then msg="освобождено $(hum "$n") на накопителе"; else msg="освобождено $(hum "$n") на флеше"; fi
    fi
    if [ "$nl" -gt 0 ]; then
        [ -n "$msg" ] && msg="$msg, "
        msg="${msg}освобождено $(hum "$nl") на флеше"
    fi
    if [ "$freed_ram" -gt 0 ]; then
        [ -n "$msg" ] && msg="$msg, "
        msg="${msg}освобождено $(hum "$freed_ram") в ОЗУ (логи)"
    fi
    [ -z "$msg" ] && msg="чистить было нечего"
    # freed_b — том КОДА (как было), freed_log_b — отдельный том стокового лога (0, когда том один).
    printf '{"ok":1,"freed_b":%s,"freed_log_b":%s,"freed_ram_b":%s,"free_b":%s,"msg":"%s"}\n' \
        $((n * 1024)) $((nl * 1024)) $((freed_ram * 1024)) $((AFTER_K * 1024)) "$msg"
    exit 0
fi

# =====================================================================================
# РЕЖИМ text (историчный) — отчёт + чистка. Формат вывода НЕ менять: артефакт уходит в
# мессенджер, и его же гонит enodia-clean.py.
# =====================================================================================
echo "=== df $(df_mp) ДО ==="
df -h "$ENODIA_DIR" 2>/dev/null | tail -1
_cl_img_m=$(grep " ${IMG_ROOT:-/tmp/enodia-img}/" /proc/mounts 2>/dev/null)
_cl_sqfs=""
for _cl_f in "$ENODIA_BIN"/*.sqfs; do [ -f "$_cl_f" ] && _cl_sqfs="$_cl_sqfs ${_cl_f##*/}"; done
if [ -n "$_cl_img_m" ] || [ -n "$_cl_sqfs" ]; then
    echo ""
    echo "=== образы squashfs (/tmp/enodia-img) ==="
    [ -n "$_cl_sqfs" ] && echo "  файлы образов:$_cl_sqfs"
    if [ -n "$_cl_img_m" ]; then printf '%s\n' "$_cl_img_m"; else echo "  (нет смонтированных образов)"; fi
fi

echo ""
echo "=== ТОП потребителей в наших каталогах (KB, du) ==="
# `-x` — тот же инвариант, что и у sz_k выше (см. комментарий там): в /data смонтирована ЧУЖАЯ
# ФС (/data/etc/config), и без -x её содержимое считается ДВАЖДЫ. Замерено на BE7000:
# `du -sk /data/etc` = 1582 КБ против `du -xsk` = 1444, сумма по /data/* — 15430 против 15292.
for _d in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do du -xsk "$_d"/* "$_d"/.[!.]* 2>/dev/null; done | sort -rn | head -25 \
    | awk '{printf "%8d KB  %s\n",$1,$2}'

echo ""
# НЕ `du -xsk /data/*`: он останавливается на `/data/usr` — а внутри лежим и мы, и стоковый
# ротированный syslog `/data/usr/log/messages*`, то есть на главный вопрос («это наше раздулось
# или прошивка?») строка отвечала «6800 KB /data/usr», и дальше начинались догадки. Разбираем тем
# же sys_walk, что и режим json: он спускается ровно в ту ветку, где лежим мы, и печатает всё
# ОСТАЛЬНОЕ покусочно. Одна логика обхода на оба режима — второй копии не заводим.
# Формат текстового отчёта тут МЕНЯЕТСЯ сознательно (см. шапку режима): единственный машинный
# потребитель `enodia-clean.py` вывод не парсит, а печатает как есть — проверено.
# Заголовок — про ОБА тома: в раскладке «всё» каталоги проекта лежат на накопителе, а обход ниже идёт по флешу роутера, и
# прежний заголовок с томом кода подписывал содержимое /data именем накопителя (ревью шага 6b, круг 3).
FLASH_MP=$(flash_mount)
echo "=== покусочно (KB, du): НАШЕ — каталоги проекта; стоковое — $FLASH_MP ==="
for _d in "$ENODIA_DIR" "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT"; do
    printf "%8d KB  %s  <-- наше\n" "$(sz_k "$_d")" "$_d"
done
[ -n "$FLASH_MP" ] && sys_walk "$FLASH_MP" "$FLASH_MP" | while IFS= read -r _p; do
    [ -n "$_p" ] && echo "$(sz_k "$_p") $_p"
done | sort -rn | head -15 | awk '{printf "%8d KB  %s\n",$1,$2}'

# Удаление одного кандидата (с показом размера). В dryrun только сообщает.
rm_target() {
    t="$1"
    [ -e "$t" ] && clean_unmounted_tree "$t" || return 0
    sz=$(du -xsk "$t" 2>/dev/null | awk '{print $1}')
    if [ "$DRY" = 1 ]; then
        echo "  [dry] удалил бы: $t (${sz:-?} KB)"
    else
        rm -rf "$t" 2>/dev/null && echo "  удалено: $t (${sz:-?} KB)" || echo "  НЕ удалить: $t"
    fi
}

echo ""
echo "=== ЧИСТКА (мусор: бэкапы/temp/архивы; конфиги и бинари НЕ трогаем) ==="
[ "$DRY" = 1 ] && echo "(режим DRYRUN — ничего не удаляю, только показываю кандидатов)"
# «Свободно» берём тем же выражением, что и df_k выше: жёсткое `$4` врёт, как только df
# ПЕРЕНОСИТ длинное имя устройства на вторую строку (тогда $4 — это «78%», а не килобайты).
free_k() { set -- $(df_k); echo "${3:-}"; }   # третье поле df_k = свободно (второй копии выражения не заводим)
freed_before=$(free_k)

junk_targets | while IFS= read -r t; do rm_target "$t"; done

# СТОКОВЫЙ лог показываем, но НЕ трогаем даже в боевом текстовом режиме. Этот режим зовёт
# `enodia-clean.py` у ТЕСТЕРА, и удалить там чужой системный лог значило бы стереть
# единственную историю, переживающую ребут, — ровно в тот момент, когда человек собирает данные
# о сбое. Снос делается ОСОЗНАННО, галочкой в панели (группа stocklogs), а тут — только цифра.
_stk=$(sum_of stocklog_targets)
if [ "$_stk" -gt 0 ]; then
    echo "  (не трогаю: стоковый лог роутера $STOCK_LOG_DIR — ${_stk} KB; снимается переключателем «Системный лог роутера» на экране «Место и накопитель»)"
fi

# UBIFS пишет лениво: без sync `df` ещё несколько секунд отдаёт СТАРОЕ «занято», и отчёт
# рапортует «Освобождено: 0» после удачной чистки. В режиме clean sync стоит ровно за этим.
[ "$DRY" != 1 ] && sync 2>/dev/null

echo ""
echo "=== df $(df_mp) ПОСЛЕ ==="
df -h "$ENODIA_DIR" 2>/dev/null | tail -1
freed_after=$(free_k)
if [ "$DRY" != 1 ] && [ -n "$freed_before" ] && [ -n "$freed_after" ]; then
    # Единицу выбираем по величине (как в режиме clean): прежнее округление ВВЕРХ до мегабайта
    # печатало «Освобождено: 1 МБ» на 32 освободившихся килобайтах — цифра, которой нельзя
    # верить, хуже отсутствующей.
    freed_k=$((freed_after - freed_before)); [ "$freed_k" -lt 0 ] && freed_k=0
    echo "Освобождено: $(awk -v k="$freed_k" 'BEGIN{ if(k<1024) printf "%d КБ", k; else printf "%.1f МБ", k/1024 }')"
fi
echo "=== готово ==="
