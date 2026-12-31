#!/bin/sh
# usb-offload.sh — ДВИЖОК внешнего накопителя: смонтировать «наше» хранилище и переселить на
# него тяжёлые бинари (и вернуть обратно). Пара к store-lib.sh: тот ОТВЕЧАЕТ, где лежит бинарь,
# этот — ДЕЛАЕТ так, чтобы ответ был правдой.
#
# ЗАЧЕМ. /data на BE7000 = 20.6 МБ, и 13.4 из 14.3 МБ бинарей — это ДВА файла (xray 8.2 +
# hysteria 5.2). Отсюда весь блок «альты взаимоисключающи»: три транспорта разом просто не
# влезают. Накопитель снимает потолок, но остаётся ОПЦИЕЙ: у большинства флешки нет и не будет,
# поэтому без маркера .bin-store каждый верб здесь — no-op, а роутер работает как прежде.
#
# ГРАНИЦА «что уезжает» ЖИВЁТ НЕ ЗДЕСЬ, а в store-lib.sh ($STORE_MOVABLE): движок обязан
# двигать ровно то, что резолвер потом найдёт. Два списка разъехались бы на первой же правке.
#
# ИДЕНТИЧНОСТЬ НАКОПИТЕЛЯ — ПО СЕНТИНЕЛУ, не по устройству и не по точке монтирования:
# `blkid` на роутере НЕТ, имя sdX динамическое (на переткычке ядро давало то sda, то sdb),
# серийник тома есть только у exFAT. Ищем каталог с $STORE_SENTINEL — это работает при любой
# ФС, любой букве и нескольких воткнутых накопителях.
#
# СВОЙ МОНТАЖ НУЖЕН В ЛЮБОМ СЛУЧАЕ, хотя сток монтирует флешку сам (/mnt/usb-<серийник>,
# hotplug.d/block): /mnt — ramfs, стоковый automount асинхронен нашему cron, и рассчитывать на
# то, что к первому тику heal.sh флешка уже смонтирована, нельзя. Порядок такой: сперва ищем
# УЖЕ смонтированное (не плодим второй монтаж того же устройства — на FAT/exFAT два писателя
# = битая ФС), и только если не нашли — монтируем сами в $MNT.
#
# МАРКЕР — СЛЕД, А НЕ КОНФИГ. Точка монтирования от загрузки к загрузке может меняться, поэтому
# mount-ensure ПЕРЕПИСЫВАЕТ .bin-store фактическим путём. Протухший маркер безопасен: store-lib
# на каждом source проверяет сентинел и молча возвращается к резидентным путям.
#
# ПЕРЕЕЗД — С ПРОВЕРКОЙ, А НЕ `mv`. Бинарь, который несёт трафик, нельзя потерять из-за битой
# копии: сперва копия + md5 + запуск («ELF реально исполняется с этой ФС» — ровно то, что
# проверял спайк), и только потом удаление исходника. Не сошлось — файл остаётся резидентным,
# остальные едут дальше: СМЕШАННАЯ раскладка законна (store-lib судит по факту, не по реестру).
#
# ДВИЖУЩИЕ ВЕРБЫ СЕРИАЛИЗОВАНЫ. Источников вызова два, и оба двигают одни и те же файлы:
# кнопки панели и тик watchdog'а раз в 2 минуты (mount-ensure → resolve_dups). Гонка кончается
# ПОТЕРЕЙ БИНАРЯ: в окне между `mv` и `rm` внутри move_verified копии две и они одинаковы —
# ровно условие, по которому resolve_dups сносит «лишнюю». Лок берётся в ДИСПЕТЧЕРЕ (cmd_enable
# сам зовёт cmd_mount_ensure — лок внутри обоих сцепился бы сам с собой), читающие вербы его не
# берут вовсе, а на чужой лок установки компонентов мы только СМОТРИМ (см. PKG_LOCK).
#
# rm живёт ЗДЕСЬ (PS-guard на литерал rm). НЕ используем set -e — шаги best-effort.
#
# Вербы:
#   usb-offload.sh detect            — какие накопители видит роутер (TSV: dev fs точка наш?)
#   usb-offload.sh mount-ensure      — идемпотентно сделать хранилище доступным (boot/hotplug)
#   usb-offload.sh enable [dev|точка] — подготовить хранилище и переселить на него тяжёлые бинари
#   usb-offload.sh disable           — вернуть всё на /data и забыть накопитель
#   usb-offload.sh forget            — забыть ПРОПАВШИЙ накопитель, ничего не перенося (возвращать неоткуда)
#   usb-offload.sh place <имя> router|store — где жить ОДНОМУ бинарю (поштучно)
#   usb-offload.sh mode [data|bins|full]   — РАСКЛАДКА ЦЕЛИКОМ: что именно живёт на накопителе
#                                            (без аргумента — показать нынешнюю)
#   usb-offload.sh status            — человеку: где что лежит и сколько где свободно
#   usb-offload.sh json              — то же машине (панель)

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# Бутстрап — ЗДЕСЬ, рядом с остальными путями, а не в разделе режимов ниже. Он и раньше был
# нужен только тем функциям, которые лежат под своим объявлением, но json-срез (cmd_json)
# спрашивает у него ФЛЕШ РОУТЕРА, а определён на 80 строк выше — работало бы лишь потому, что
# диспетчер идёт последним. Пустой $ENODIA_BOOT молча дал бы df по «/» (squashfs) вместо /data.
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}

# SWITCHING-ЛОК ПЕРЕНОСА (move_hold ниже) — ЗДЕСЬ, выше загрузки библиотек, ради ПРОДОЛЖЕНИЯ смены раскладки: `exec` ловушек не
# переносит, владение лока приезжает в ENODIA_MOVE_SW, и умри продолжение раньше своей ловушки (на старой библиотеке в копии, на
# сигнале) — лок провисел бы до SWITCH_STALE (30 мин) с выключенными сторожем и heal. Переменную ОТВЯЗЫВАЕМ от окружения: иначе
# «лок наш» унаследовал бы любой наш потомок, позвавший движок сам.
SWITCH_LOCK=/tmp/enodia-switching.lock
_mvsw=$ENODIA_MOVE_SW; unset ENODIA_MOVE_SW
case "$_mvsw" in 1) ENODIA_MOVE_SW=1 ;; *) ENODIA_MOVE_SW=0 ;; esac
move_release() { [ "$ENODIA_MOVE_SW" = 1 ] && rm -f "$SWITCH_LOCK" 2>/dev/null; ENODIA_MOVE_SW=0; return 0; }
move_finish() {
    [ "$ENODIA_MOVE_SW" = 1 ] || return 0
    # The final layout owns this trap, even across a mode-change exec.
    if [ -s /tmp/.enodia-dns-fwd.ports ] && [ -f "$ENODIA_DIR/dns-fwd.sh" ]; then
        sh "$ENODIA_DIR/dns-fwd.sh" replay held moved >/dev/null 2>&1 || : >> /tmp/.enodia-dns-fwd.pending
    fi
    move_release
}
# ЛОВУШКИ — ОДНОЙ ФОРМОЙ НА ФАЙЛ: локи снимает EXIT, а сигнал только ВЫХОДИТ (его `exit` и зовёт EXIT). Ловушка без `exit` лишь
# гасила смерть, и шелл шёл дальше — переносил бинари уже без обоих локов, окно от сторожа открыто (ревью ветки, круг 2). Уборка в
# самой сигнальной ловушке звалась бы ДВАЖДЫ — второй `rm` снимал бы лок конкурента, успевшего его взять (C121). SIGPIPE — не смерть:
# uhttpd, убив CGI, оставляет нас писать в мёртвую трубу, и перенос, начатый под локами, обязан ими и кончиться (`echo` не дойдёт).
set_traps() { trap "$1" EXIT; trap 'exit 1' INT TERM HUP; trap '' PIPE; }
[ "$ENODIA_MOVE_SW" = 1 ] && set_traps 'move_release'

# store-lib.sh — REQUIRED: без него у движка нет ни маркера, ни списка «что можно выносить».
# Шима тут быть не может (в отличие от потребителей bin_path): нечего было бы двигать.
# Гард `if [ -f ]` обязателен: провалившийся `.` в busybox ash убивает шелл НА МЕСТЕ (см. шапку
# store-lib.sh) — без гарда сообщение ниже не напечаталось бы никогда, а панель получила бы
# пустой ответ CGI, то есть «сбой запроса» вместо «обнови скрипты».
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
# `bin_pinned` в списке НЕ для красоты: apply-scripts обновляет ПОФАЙЛОВО и переживает провал
# отдельного файла, то есть новый движок рядом со старой библиотекой — штатно достижимое
# состояние. Без этой проверки `place` дошёл бы до keep_write с пустым KEEP_MARK и насорил бы
# файлом `.new` в текущем каталоге, а bin_pinned молча возвращал бы «не закреплён» (rc=127).
if ! command -v bin_dest >/dev/null 2>&1 || ! command -v bin_pinned >/dev/null 2>&1 \
   || ! command -v store_is_ours >/dev/null 2>&1 || ! command -v store_state >/dev/null 2>&1 \
   || [ -z "$STORE_SUB" ] || [ -z "$STORE_MNT" ] || [ -z "$DATA_RESERVE_B" ] || [ -z "$KEEP_MARK" ]; then
    echo "нет store-lib.sh (или он старый) — обновите скрипты" >&2
    exit 1
fi

# mount-lib.sh — REQUIRED: поиск и монтирование носителя. Отдельным файлом он живёт потому, что
# ровно та же логика нужна резидентному boot.sh на /data (режим `full` обязан смонтировать
# накопитель ДО того, как узнает, где лежит код), а вторая копия перебора кандидатов разъехалась
# бы с этой при первой правке. Сорсить ПОСЛЕ store-lib.sh: mount-lib спрашивает у него сентинел.
if [ -f "$ENODIA_DIR/mount-lib.sh" ]; then . "$ENODIA_DIR/mount-lib.sh"; fi
if ! command -v store_locate >/dev/null 2>&1 || ! command -v try_mount >/dev/null 2>&1; then
    echo "нет mount-lib.sh (или он старый) — обновите скрипты" >&2
    exit 1
fi
# Older mount libraries can still serve the external layout during a partial upload.
if ! command -v internal_store_mount >/dev/null 2>&1; then
    internal_store_mount() { return 1; }
    internal_store_path() { return 1; }
fi
# …а вот `fs_keeps_perms` в этот REQUIRED-список НЕ добавлен, и это осознанно: он выбирает ФРАЗУ
# («хранит ли накопитель права доступа»), а не двигает файлы. Ронять из-за него весь движок —
# несоразмерно: человек остался бы без раскладки, кнопок и статуса ради одной подсказки.
# Поэтому шим-фолбэк, как у router-lib/ip-lib/json-lib. Отвечает «НЕ хранит» — тот же
# консервативный ответ, что у самой функции на неизвестной ФС: лишнее предупреждение стоит
# предупреждения, а обещанная и не выданная защита стоит ключей.
# ЗАМЕР 02.09.2026 (BE7000): новый движок рядом со старой библиотекой — состояние ШТАТНО
# достижимое (apply-scripts обновляет пофайлово и переживает провал отдельного файла, точечный
# `--push` — тем более). Без шима json молча отдавал `"fs_perm":false` и сыпал
# `fs_keeps_perms: not found` в stderr: ответ верный, способ — нет.
if ! command -v fs_keeps_perms >/dev/null 2>&1; then
    fs_keeps_perms() { return 1; }
fi
# …и `harden_perms` (store-lib.sh) — ПО ТОЙ ЖЕ ПРИЧИНЕ, что и сосед выше, но с ГРОМКИМ отказом:
# он не выбирает фразу, а восстанавливает права после переезда, и молчаливое «нет функции» —
# это ровно та дыра, ради которой он написан (0777 с exFAT приезжает на ФС, где права настоящие;
# замер 02.09.2026: `web/cgi-bin` стал world-writable, а CGI оттуда uhttpd запускает от root).
# Ронять движок всё равно нельзя — человек остался бы на полпути между двумя раскладками, — но и
# делать вид, что права выставлены, мы не вправе: пишем в лог переезда, его читает панель.
# Состояние «новый движок рядом со старой библиотекой» штатно достижимо (apply-scripts обновляет
# пофайлово), поэтому это не «на всякий случай». Ревью 02.09.2026.
if ! command -v img_capable >/dev/null 2>&1; then
    img_capable() { return 1; }
    img_present() { return 1; }
    img_host_capable() { return 1; }
    img_probe() { return 1; }
    img_ensure() { return 1; }
    img_unmount() { return 0; }
    img_mounted() { return 1; }
    img_sync_mounts() { return 0; }
    img_lock_take() { return 0; }
    img_lock_drop() { return 0; }
    bin_dir_key() { [ -f "$1/$2" ] && printf '%s' "$2"; }
    bin_file() { bin_path "$1"; }
    bin_form() { [ -x "$(bin_path "$1")" ] && printf 'upx'; }
fi
if ! command -v harden_perms >/dev/null 2>&1; then
    harden_perms() {
        echo "ВНИМАНИЕ: store-lib.sh старый (нет harden_perms) — права на каталоги НЕ выставлены;" >&2
        echo "          обновите скрипты и повторите переезд, иначе на флеше могут остаться права 0777 с накопителя" >&2
        return 0
    }
fi

# Раскладка ($STORE_SUB) и резерв /data ($DATA_RESERVE_B) приходят из store-lib.sh, своя точка
# монтирования ($MNT) и списки монтирований — из mount-lib.sh: эти имена знает не только движок,
# но и uninstall.sh с packages.sh, а теперь ещё и бутстрап.
# ИМЕНА С ПРЕФИКСОМ: /tmp — ОБЩИЙ namespace со стоком, и наше там ищут ПО ИМЕНИ (уборка
# uninstall.sh по маске /tmp/enodia-*, дамп — своими масками). Прежние `.usb-offload-*` под маски
# не попадали вовсе: purge их не снимал, и переустановка В ТУ ЖЕ ЗАГРУЗКУ видела чужой штамп
# «дубли уже разбирали» и пропускала разбор. Миграции не нужно — /tmp это ОЗУ.
MISS_STAMP=/tmp/enodia-usb-missing     # «уже говорили, что накопителя нет» — /tmp=RAM, живёт до ребута
DEDUP_STAMP=/tmp/enodia-usb-dedup      # «дубли уже разбирали в эту загрузку» (см. resolve_dups)
# ЛОК НА ДВИЖУЩИЕ ВЕРБЫ. У нас ДВА независимых источника вызовов, и оба двигают ОДНИ И ТЕ ЖЕ
# файлы: кнопки панели (enable/disable/place) и тик watchdog'а раз в 2 минуты (mount-ensure →
# resolve_dups). Гонка не теоретическая и кончается ПОТЕРЕЙ БИНАРЯ: move_verified удаляет
# исходник ПОСЛЕ того, как копия встала на место, и в это окно обе копии существуют и
# одинаковы — ровно условие, по которому resolve_dups сносит «лишнюю». Снесёт он ту, что
# осталась целью (при возврате на роутер — резидентную), а move_verified следом штатно снимет
# вторую. Итог тот же, что у бага 01.09: бинаря нет нигде.
# Каталог (mkdir атомарен) + pid внутри — идиома do_update/dns-merge. /tmp = ОЗУ ⇒ ребут снимает.
USB_LOCK=/tmp/enodia-usb.lock
# ЧУЖОЙ лок — установки компонентов (packages.sh и proto-install.sh делят его между собой).
# Они качают и раскладывают ТЕ ЖЕ бинари (bin_dest/bin_prune) и так же считают место, поэтому
# в их окно мы не лезем. Смотрим на него ОДНОСТОРОННЕ и просто отказываемся: захватывать оба
# лока значило бы заводить порядок захвата и риск взаимной блокировки в самом дорогом пути
# проекта, а установка идёт МИНУТАМИ против нашей секунды — ждать должен тот, кто короче.
# ВЛАДЕЛЕЦ ПУТИ — packages.sh, мы его только ЧИТАЕМ (`-d`), и потому не заводим его сами и не
# снимаем: захват и снятие — дело владельца. Внутри каталога с 03.09.2026 лежит pid держателя,
# нам он не нужен — сам факт каталога и есть ответ «установка идёт».
PKG_LOCK=/tmp/enodia-proto-install.lock
# ЧТО ЛЕЖИТ В ХРАНИЛИЩЕ — снимок имён на флеше роутера, рядом с маркером. Нужен ровно тогда, когда
# хранилища НЕТ: пропавший накопитель про себя не расскажет, а «забыть его» — решение с ЦЕНОЙ
# (бинари на нём станут неустановленными), и назвать её обязан тот, кто предлагает решение.
# Отсутствие файла = «не знаем» (снимка ещё не было), пустой файл = «знаем: нашего там нет» —
# это разные ответы, и второй делает забывание безопасным. Имя производное от маркера: владелец
# имён — store-lib.sh, своего литерала пути здесь нет. Пишет ТОЛЬКО seen_note (ниже).
STORE_SEEN="$STORE_MARK-seen"

# --- примитивы --------------------------------------------------------------------------

# Свободно/всего байт на ФС, которой принадлежит путь. df -k: busybox печатает 1К-блоки,
# у разных сборок разное число колонок ⇒ считаем от КОНЦА строки (NF), как в packages.sh.
# ВСЕГДА печатаем число: пустой ответ df (нет пути, чужой формат) уходил бы в json панели
# как `"data_free_b":,` — синтаксически битый JSON, то есть «карточка не открылась».
num()        { case "$1" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac; }
# Считает store-lib.sh (fs_*) — он же владелец знания «у КАКОГО тома спрашивать» (на BE10000
# `/data` чужой). Своей формулы тут нет: остаётся имя, под которым этот файл её знает, и гард
# num() на пустой ответ df. У кого ещё есть своё выражение с df — у clean.sh, dump.sh и трёх
# CGI: они библиотеку не сорсят, форму им сторожит C50.
df_free_b()  { num "$(fs_free_b "$1")"; }
df_total_b() { num "$(fs_total_b "$1")"; }
# Точка монтирования НАШЕГО тома — ею подписаны все строки «свободно» ниже. Пустой ответ df
# (нет пути, чужой формат) не имеет права оставить подпись пустой: «Свободно на : 0 МБ»
# читается как поломка вывода, а не как «не смогли спросить».
our_mp()     { _omp=$(fs_mount "$ENODIA_DIR"); printf '%s' "${_omp:-/data}"; }
size_b()     { _n=$(stat -c%s "$1" 2>/dev/null); case "$_n" in ''|*[!0-9]*) _n=0 ;; esac; printf '%s' "$_n"; }
mb()         { _v=${1:-0}; echo "$((_v/1048576)).$(( (_v%1048576)*10/1048576 ))"; }

# Сколько на накопителе занимаем МЫ — du по каталогу-хранилищу, а не сумма size_b бинарей:
# на FAT/exFAT кластер крупный, и «сколько файл весит» расходится с «сколько он занял» тем
# сильнее, чем мельче файл. ЧУЖОЕ (файлы юзера) НЕ обходим ни здесь, ни где-либо ещё: его
# объём панель считает разностью с df — гулять по чужой файлопомойке ради цифры незачем, да
# и du по гигабайтам чужого добра стоил бы секунд на каждом открытии карточки.
du_b() {
    _k=$(du -xsk "$1" 2>/dev/null | awk 'NR==1{print $1}')
    case "$_k" in ''|*[!0-9]*) _k=0 ;; esac
    printf '%s' "$((_k * 1024))"
}

# Записать/снять маркер и ПЕРЕСЧИТАТЬ резолвер: store-lib вычисляет STORE_DIR/BIN_DIR при
# source, поэтому после смены маркера его надо перечитать — иначе bin_dest в этом же процессе
# продолжит указывать на старое место.
# Гард `if [ -f ]` и здесь: файл проверен на старте, но исчезни он к этому моменту (обновление
# скриптов ровно в этот миг) — без гарда мы умерли бы ПОСРЕДИ переезда, а так просто доработаем
# со старым резолвером.
# Код возврата — ВЕРДИКТ БИБЛИОТЕКИ, а не факт записи: перечитав себя, она маркер может и
# ОТВЕРГНУТЬ (каталог без сентинела, флешку выдернули между проверкой и записью). Молчаливый
# rc=0 в этом месте означал бы «хранилище есть» при BIN_DIR = резидентный каталог — то самое
# состояние, в котором переезд превращается в удаление (см. move_verified).
store_purge_arrival() {
    if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
        sh "$ENODIA_DIR/gh-update.sh" bin-purge store "$1"
        case "$?" in 0|2) ;; *) return 1 ;; esac
    fi
    if command -v harden_bin_tree >/dev/null 2>&1 && [ ! -L "$1" ] && store_is_ours "$1"; then
        harden_bin_tree "$1/bin"
    fi
    return 0
}

mark_write() {
    if internal_store_path "$1"; then internal_store_safe "$1" || return 1; fi
    store_purge_arrival "$1" || return 1
    if command -v store_bin_identity >/dev/null 2>&1 && command -v lbl_commit >/dev/null 2>&1; then
        _umw_id=$(store_bin_identity "$1") && lbl_commit "$STORE_MARK-id" "$_umw_id" &&
            lbl_commit "$STORE_MARK" "$1" && sync || return 1
    else
        printf '%s\n' "$1" > "$STORE_MARK" || return 1
    fi
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
    img_sync_mounts && store_ready
}
# Снимок уходит ВМЕСТЕ с маркером: без маркера хранилища нет, и «что лежало на нём» остался бы
# ответом про накопитель, которого система больше не ждёт.
mark_drop()  { rm -f "$STORE_MARK" "$STORE_SEEN" "$STORE_MARK-id" || return 1; if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi; img_sync_mounts; }

# seen_note — записать снимок «какие наши бинари лежат в хранилище», если он РАЗОШЁЛСЯ с прежним.
# Зовут её тик (mount-ensure, раз в 2 минуты) и движущие вербы: писатели файлов в хранилище —
# ещё и packages.sh с апдейтером, и снимок догоняет их ближайшим тиком, а не своей копией в
# каждом. Сравнение — ДО записи: /data смонтирован `sync`, и перезапись одинакового снимка раз в
# 2 минуты — это 720 записей на флеш в сутки ради нуля информации. Только builtin'ы и одна
# запись на изменение: у роутера без накопителя сюда не доходит (store_ready).
# Ступень — без ведущей точки и в ТОМ ЖЕ каталоге (разбор у keep_write): метла clean.sh её видит,
# а mv атомарен только внутри одной ФС.
seen_note() {
    store_ready || return 0
    _ssn=
    for _ssb in $STORE_MOVABLE; do
        [ -n "$(bin_dir_key "$BIN_DIR" "$_ssb")" ] && _ssn="${_ssn:+$_ssn }$_ssb"
    done
    if [ -f "$STORE_SEEN" ]; then
        _sso=
        read -r _sso < "$STORE_SEEN" 2>/dev/null || :
        if [ "$_sso" = "$_ssn" ]; then unset _ssn _ssb _sso; return 0; fi
    fi
    _sst="${STORE_SEEN%/*}/bin-store-seen.new"
    if printf '%s\n' "$_ssn" > "$_sst" 2>/dev/null && mv -f "$_sst" "$STORE_SEEN" 2>/dev/null; then :; else rm -f "$_sst" 2>/dev/null; fi
    unset _ssn _ssb _sso _sst
    return 0
}
# seen_read — снимок в SEEN_NAMES; код 0 = снимок есть (пусто — «нашего там нет»), 1 = не знаем.
# ВХОД НЕДОВЕРЕННЫЙ, хотя пишем его только мы (та же мера, что у keep_write): файл правится руками,
# а имена уезжают в JSON панели и в вопрос человеку — мусорное слово не проходит фильтр по форме.
seen_read() {
    SEEN_NAMES=
    [ -f "$STORE_SEEN" ] || return 1
    _srr=
    read -r _srr < "$STORE_SEEN" 2>/dev/null || :
    set -f
    for _srx in $_srr; do
        case "$_srx" in ''|*[!a-z0-9-]*) ;; *) SEEN_NAMES="${SEEN_NAMES:+$SEEN_NAMES }$_srx" ;; esac
    done
    set +f
    unset _srr _srx
    return 0
}

# --- ЗАКРЕПЛЕНИЯ («этот бинарь держать на роутере») -------------------------------------------
# Читает их store-lib.sh (BIN_KEEP/bin_pinned), ПИШЕТ только этот файл — ровно как с .bin-store:
# резолвер отвечает «где лежит», движок делает так, чтобы ответ был правдой.
# После записи ОБЯЗАТЕЛЬНО перечитываем библиотеку: иначе bin_dest в ЭТОМ ЖЕ процессе ответит
# по-старому и move_verified поедет не в ту сторону (та же причина, что у mark_write выше).
# ВХОД НЕДОВЕРЕННЫЙ, хотя пишем файл только мы: его можно поправить руками, и он приезжает в
# бэкапе. Отсюда две меры, обе на разделении `$1` по словам:
#   * `set -f` — иначе `*` в файле РАСКРЫЛСЯ БЫ по текущему каталогу, и в список закреплений
#     попали бы имена посторонних файлов;
#   * фильтр по ФОРМЕ (та же форма, что у CGI) — мусорная строка не должна пережить перезапись.
keep_write() {      # $1 = имена через пробел; пустой список = файл снимаем
    set -f
    _kn=0
    for _kw in $1; do case "$_kw" in ''|*[!a-z0-9-]*) continue ;; esac; _kn=1; break; done
    if [ "$_kn" = 0 ]; then
        rm -f "$KEEP_MARK" 2>/dev/null
    else
        mkdir -p "${KEEP_MARK%/*}" 2>/dev/null
        # СТУПЕНЬ БЕЗ ВЕДУЩЕЙ ТОЧКИ, и это не косметика: метла мусора в clean.sh идёт по
        # "$_d"/*.new, а шелловский `*` ведущую точку НЕ матчит. `.bin-keep.new` от писателя,
        # убитого между записью и mv, не подмела бы ни одна маска — и осталась бы в персисте
        # навсегда ($ENODIA_STATE переживает и ребут, и обновление).
        # В ТОМ ЖЕ каталоге: mv атомарен только внутри одной ФС, а /tmp это другая.
        _kt="${KEEP_MARK%/*}/bin-keep.new"
        rm -f "$_kt" 2>/dev/null
        for _kw in $1; do
            case "$_kw" in ''|*[!a-z0-9-]*) continue ;; esac
            echo "$_kw" >> "$_kt"
        done
        if ! mv -f "$_kt" "$KEEP_MARK" 2>/dev/null; then
            rm -f "$_kt" 2>/dev/null; unset _kn _kw _kt; set +f; return 1
        fi
        unset _kt
    fi
    unset _kn _kw
    set +f
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
    return 0
}
keep_add() { _ka="$BIN_KEEP"; for _kx in "$@"; do if ! bin_pinned "$_kx"; then _ka="$_ka $_kx"; fi; done; keep_write "$_ka"; _kr=$?; unset _ka _kx; return "$_kr"; }
keep_del() { _kd=; for _kx in $BIN_KEEP; do if [ "$_kx" != "$1" ]; then _kd="$_kd $_kx"; fi; done; keep_write "$_kd"; _kr=$?; unset _kd _kx; return "$_kr"; }

# need_router_b <имя> — СКОЛЬКО БАЙТ придётся вернуть на роутер, чтобы закрепить <имя>: он сам
# плюс его зависимости (bin_deps), которые сейчас ФИЗИЧЕСКИ лежат в хранилище. Судим по наличию
# файла, а не по намерению: уже закреплённая, но ещё не переехавшая зависимость место всё равно
# займёт.
need_router_b() {
    _nb=0
    if [ "$BIN_DIR" != "$ENODIA_BIN" ]; then
        for _nx in "$1" $(bin_deps "$1"); do
            _nk=$(bin_dir_key "$BIN_DIR" "$_nx")
            [ -n "$_nk" ] && _nb=$((_nb + $(size_b "$BIN_DIR/$_nk")))
        done
    fi
    printf '%s' "$_nb"
    unset _nx _nk
}
# fits_router <имя> — влезет ли возврат, не съев неснижаемый резерв /data. Считает РОУТЕР, а не
# панель: своей арифметики во фронте нет. Место спрашиваем по ПУТИ каталога (C50), не по /data.
fits_router() {
    _fr=$(df_free_b "$ENODIA_DIR")
    _fn=$(need_router_b "$1")
    [ "$((_fr - _fn))" -ge "$DATA_RESERVE_B" ]
}

# Запускается ли файл С ЭТОЙ ФС. Коды 126 (не исполняемый) и 127 (не найден) — единственные
# «нет»; всё прочее, включая ошибку самого бинаря и таймаут, означает «ядро его запустило».
# Универсально по бинарям: у каждого свои ключи, и таблица «чем проверять xray, а чем nfqws»
# протухла бы на первой новой связке. Снятый риск — не exec-бит (его даёт fmask), а
# самораспаковка UPX: ей нужен анонимный исполняемый маппинг.
#
# ЗАВЕДОМО НЕВЕРНЫЙ АРГУМЕНТ ОБЯЗАТЕЛЕН, и это не косметика. Без аргументов ciadpi не «стартует
# и выходит», а штатно поднимает SOCKS на СВОИХ дефолтах — 0.0.0.0:1080, и здесь ещё и от root
# (весь остальной проект зовёт его `-c nobody -i 127.0.0.1`). При стоковой политике INPUT=ACCEPT
# это открытый прокси, видимый из LAN и гостевой, на каждом enable/disable. Getopt/cobra у всех
# пятерых отвергают неизвестный ключ и выходят сразу, а exec и распаковка UPX к этому моменту
# уже случились — то есть проба меряет ровно то же, но ничего не слушает.
# cd /tmp: демоны без аргументов читают конфиг из текущего каталога, и делать это в $ENODIA_DIR
# незачем; 3 с — потолок на случай бинаря, который неизвестный ключ проглотит.
exec_ok() {
    ( cd /tmp 2>/dev/null && timeout -t 3 "$1" --enodia-exec-probe >/dev/null 2>&1 )
    _rc=$?
    [ "$_rc" != 126 ] && [ "$_rc" != 127 ]
}

# ПРОГРАММА ЛИ ЭТО (ELF или сценарий с `#!`). Проба запуска после копии имеет смысл ТОЛЬКО у программы: файл данных в каталоге
# бинарей (на BE7000 там лежал `awg3.conf`, положенный руками) проба объявляла «с этой ФС не запускается (noexec?)», файл
# оставался на месте, а смена раскладки советовала «воткните накопитель и повторите» — повторять было нечего (замер 28.09.2026);
# в обратную сторону (переезд в full) тот же файл заваливал бы весь переезд. Данные везём как данные: md5 сверяет и их.
is_program() {
    _ipm=$(head -c 4 "$1" 2>/dev/null)
    case "$_ipm" in "$(printf '\177ELF')"|'#!'*) return 0 ;; esac
    return 1
}

is_sqfs() {
    [ "$(head -c 4 "$1" 2>/dev/null)" = hsqs ]
}

md5_of() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'
    else
        md5_of "$1"
    fi
}

# Хвосты прерванного переезда (питание, выдернутая флешка). Сами они не рассосутся: clean.sh
# знает про `*.new` ТОЛЬКО в $ENODIA_DIR, а на накопителе это до 8.2 МБ, которые du_b честно запишет
# в «наше» — и человек увидит, что хранилище занимает вдвое больше, чем в нём лежит. Метём ИМЕНА
# ИЗ СПИСКА, а не маску `*.new`: рядом ходит apply-scripts, который пишет `<скрипт>.sh.new`, и
# снести его на полпути — уже наша поломка, а не уборка.
drop_stale_new() {
    for _sn in $STORE_MOVABLE; do
        rm -f "$ENODIA_BIN/$_sn.new" "$ENODIA_BIN/$_sn.sqfs.new" 2>/dev/null
        [ "$BIN_DIR" != "$ENODIA_BIN" ] && rm -f "$BIN_DIR/$_sn.new" "$BIN_DIR/$_sn.sqfs.new" 2>/dev/null
    done
    return 0
}

# Переселить ОДИН бинарь: копия → sync → сверка md5 → проба запуска → и только потом удаление
# исходника. Порядок именно такой: до последнего шага рабочий файл на месте, а прервись мы в
# любой точке — хуже некуда не станет (две одинаковые копии безопасны, bin_path возьмёт любую).
move_verified() {   # $1 = source, $2 = destination, $3 = name, $4 = copy to retain source
    if [ "$3" = byedpi ] && ! command -v bin_check_exec >/dev/null 2>&1; then
        echo "  $3: не удалось проверить доступ — обновите скрипты"; return 1
    fi
    # ПЕРЕЕЗД САМОГО В СЕБЯ — ОТКАЗ, и громкий. Ниже стоит `rm -f "$1"` ПОСЛЕ того, как копия
    # встала на место: при src == dst он сносит РОВНО ТОТ ФАЙЛ, который только что «перенесли»,
    # а вызыватель слышит «переселено». Так на живом BE7000 (01.09.2026) исчезли hev, byedpi и
    # nfqws — при зелёном выводе «Переселено: 3». Причина была выше по стеку (хранилище не
    # опознали, BIN_DIR остался резидентным), но последний рубеж — здесь: функция, которая
    # ПЕРЕНОСИТ файл, не имеет права его УДАЛИТЬ, о чём бы её ни попросили.
    # Сверяем и строки, и УСТРОЙСТВО:INODE — путь к одному файлу пишется по-разному (лишний
    # слэш в $ENODIA_BIN, свой монтаж поверх стокового); пустой ответ stat (нет файла, чужой
    # busybox) в сравнение не идёт, иначе «нет обоих» читалось бы как «один и тот же».
    # Имя СВОЁ (`_mvid`), а не `_sid`: в этом проекте `_sid` занят «номером слота» (slots.sh,
    # zapret.sh, apply-bypass.sh). В busybox нет `local`, и однажды позаимствованное имя
    # подменяется у вызывателя — на этом уже погорели с `_t` (направление против типа ФС).
    _mvid=$(stat -c '%d:%i' "$1" 2>/dev/null)
    if [ "$1" = "$2" ] || { [ -n "$_mvid" ] && [ "$_mvid" = "$(stat -c '%d:%i' "$2" 2>/dev/null)" ]; }; then
        echo "  $3: источник и цель — ОДИН файл ($2), хранилище не опознано — не двигаю"
        return 1
    fi
    _sz=$(size_b "$1")
    _dstdir=${2%/*}
    mkdir -p "$_dstdir" 2>/dev/null
    _free=$(df_free_b "$_dstdir"); case "$_free" in ''|*[!0-9]*) _free=0 ;; esac
    if [ "$_free" -lt "$((_sz + 262144))" ]; then
        echo "  $3: не хватает места в $_dstdir ($(mb "$_free") МБ) — пропускаю"
        return 1
    fi
    rm -f "$2.new" 2>/dev/null
    if ! cp "$1" "$2.new" 2>/dev/null; then
        echo "  $3: не скопировался — пропускаю"; rm -f "$2.new" 2>/dev/null; return 1
    fi
    _mv_sqfs=0; _mv_base=${3%.sqfs}
    case "$3" in *.sqfs) img_capable "$_mv_base" && _mv_sqfs=1 ;; esac
    if [ "$_mv_sqfs" = 1 ]; then
        chmod 644 "$2.new" 2>/dev/null || :; sync
        _mv_h1=$(sha256_of "$1"); _mv_h2=$(sha256_of "$2.new")
        if [ -z "$_mv_h1" ] || [ "$_mv_h1" != "$_mv_h2" ]; then echo "  $3: копия не сошлась по sha256 — оставляю на месте"; rm -f "$2.new" 2>/dev/null; return 1; fi
        if ! img_probe "$_mv_base" "$2.new" >/dev/null 2>&1; then echo "  $3: образ не смонтировался/не запустился с этой ФС (${IMG_WHY:-probe}) — оставляю на месте"; rm -f "$2.new" 2>/dev/null; return 1; fi
    elif is_program "$1"; then
        # Config data keeps its private mode. Prepare the program and its directory before checking the copy.
        if ! { if command -v bin_check_exec >/dev/null 2>&1; then
            if [ "$3" = byedpi ]; then harden_bin_access "$_dstdir"; fi
            bin_exec_mode "$2.new" && bin_check_exec "$3" "$2.new"
        else
            chmod a+x "$2.new" 2>/dev/null || [ -x "$2.new" ]
        fi; }; then
            echo "  $3: с этой ФС не запускается (noexec?) — оставляю на месте"; rm -f "$2.new" 2>/dev/null; return 1
        fi
        _mv_program=1
    else
        _mv_program=0
    fi
    sync
    if [ "$_mv_sqfs" != 1 ] && [ "$(md5_of "$1")" != "$(md5_of "$2.new")" ]; then
        echo "  $3: копия не сошлась по md5 — оставляю на месте"; rm -f "$2.new" 2>/dev/null; return 1
    fi
    if [ "$_mv_sqfs" != 1 ] && [ "$_mv_program" = 1 ] && ! exec_ok "$2.new"; then
        echo "  $3: с этой ФС не запускается (noexec?) — оставляю на месте"; rm -f "$2.new" 2>/dev/null; return 1
    fi
    if [ "$4" != copy ] && { [ "$_mv_sqfs" = 1 ] || img_present "$3"; }; then
        if ! ENODIA_IMG_MOVE_SWHELD="${ENODIA_MOVE_SW:-0}" sh "$ENODIA_DIR/packages.sh" img-move "$_mv_base" "$1" "$2"; then
            rm -f "$2.new"; echo "  $3: перенос не завершился"; return 1
        fi
    elif ! mv -f "$2.new" "$2"; then
        echo "  $3: не встал на место — оставляю на месте"; rm -f "$2.new"; return 1
    elif [ "$4" != copy ]; then
        rm -f "$1" || return 1
    fi
    sync
    echo "  $3: $(mb "$_sz") МБ → $_dstdir"
    return 0
}

# НАШИ ДЕМОНЫ, РАБОТАЮЩИЕ С ПРЕЖНЕГО МЕСТА (замер BE7000 30.09.2026: после переезда nfqws исполнял удалённый
# `/data/usr/app/enodia-bin/nfqws`). Файл переехал, а живой процесс исполняет удалённый inode прежнего места — до перезапуска. Движок
# демонов НЕ перезапускает, и это решение, а не забывчивость: рвать живой туннель ради переезда файла — не его дело (тот же довод,
# что у обновления компонента: «работает прежняя сборка»). Но и молчать нельзя: удалённый файл держит МЕСТО (xray — 8 МБ на
# флеше), а при возврате на роутер — сам НАКОПИТЕЛЬ (выдернутый, он уронит демон), и «где лежит» у панели врёт до перезапуска.
# Имя берём, только если наш бинарь с этим именем стоит ТЕПЕРЬ в ДРУГОМ месте: тот же путь — это замена сборки, её ведёт
# `gh-update.sh bin-status`. Имена — через пробел, в порядке сортировки (форма [a-z0-9-], JSON их не экранирует).
# `drive` — только те, чья ПРЕЖНЯЯ копия лежала на накопителе (вне каталога приложений на флеше — там живёт и бутстрап): иначе
# «не вынимайте накопитель» говорилось и про демон, работающий с удалённой копии НА ФЛЕШЕ (ревью ветки, круг 2).
old_place_names() {    # $1 = drive | пусто
    _opr="${ENODIA_BOOT%/*}/"
    exe_deleted | while read -r _opp _opf; do
        _opn=${_opf##*/}
        case "$_opn" in ''|*[!a-z0-9-]*) continue ;; esac
        if [ "$1" = drive ]; then case "$_opf" in "$_opr"*) continue ;; esac; fi
        _opc=$(bin_path "$_opn")
        [ -f "$_opc" ] && [ "$_opc" != "$_opf" ] && echo "$_opn"
    done | sort -u | tr '\n' ' ' | sed 's/ $//'
}
# ИТОГ ПЕРЕЕЗДА — ПОСЛЕДНЕЙ СТРОКОЙ (панель берёт `tail -1`): сколько свободно и, если кто-то держит прежнее место, — кто и до
# какого момента. Иначе «Свободно N МБ» обещало место, которого до перезапуска нет. `drive` — файлы ушли С НАКОПИТЕЛЯ: цена тогда
# не место, а сам накопитель (выдернутый, он уронит демон), и сказать это обязана именно последняя строка — тост видит только её
# (ревью ветки pkg-update, круг 1: предупреждение стояло строкой выше и до панели не доходило).
free_line() {    # $1 = drive | пусто
    _flo=$(old_place_names)
    _fld=""; [ "$1" = drive ] && _fld=$(old_place_names drive)
    printf 'Свободно на %s: %s МБ' "$(our_mp)" "$(mb "$(df_free_b "$ENODIA_DIR")")"
    if [ -n "$_fld" ]; then
        printf '. До перезапуска с накопителя работают: %s — не вынимайте его до перезапуска (проще всего — перезагрузить роутер)' "$_fld"
    elif [ -n "$_flo" ]; then
        printf '. До перезапуска с прежнего места работают: %s — оно освободится после перезапуска (проще всего — перезагрузить роутер)' "$_flo"
    fi
    echo
}

# ДВЕ КОПИИ ОДНОГО БИНАРЯ — разбираем в момент, когда хранилище снова доступно.
#
# Откуда они берутся. Пока накопителя нет, store_ready ложно ⇒ bin_dest указывает на /data, и
# установка/обновление кладут бинарь ТУДА. Снять при этом копию с накопителя bin_prune не может
# (BIN_DIR = ENODIA_DIR, накопителя-то нет). Флешку вернули — и bin_path, который предпочитает
# хранилище, начинает отдавать СТАРЫЙ файл: «обновил, и ничего не изменилось» — ровно тот
# симптом, ради которого в store-lib.sh записан инвариант «копия РОВНО одна».
#
# Across volumes compare modification times. On a tie keep the resident
# repair. A failed attempt leaves both copies available for the next tick.
# Reconcile in the same transaction as a move, even if the preferred copy
# already occupies its destination. A tick cannot wait for itself in switch_hold.
reconcile_image() {
    _ri_dst=$(bin_dest "$1"); _ri_dir=${_ri_dst%/*}
    _ri_best=
    for _ri_d in "$ENODIA_BIN" "$BIN_DIR"; do
        _ri_key=$(bin_dir_key "$_ri_d" "$1")
        [ -n "$_ri_key" ] || continue
        _ri_file=$_ri_d/$_ri_key
        if [ "$_ri_key" = "$1.sqfs" ] && [ -x "$_ri_d/$1" ] && ! img_probe "$1" "$_ri_file"; then
            _ri_file=$_ri_d/$1
        fi
        if [ -z "$_ri_best" ] || [ "$_ri_file" -nt "$_ri_best" ]; then _ri_best=$_ri_file; fi
    done
    [ -n "$_ri_best" ] || return 1
    _ri_dst=$_ri_dir/${_ri_best##*/}
    if [ "$_ri_dst" = "$_ri_best" ]; then
        ENODIA_IMG_MOVE_SWHELD="$ENODIA_MOVE_SW" sh "$ENODIA_DIR/packages.sh" img-keep "$1" "" "$_ri_dst"
    else
        move_verified "$_ri_best" "$_ri_dst" "${_ri_best##*/}"
    fi
}
resolve_dups() {
    _rd_any=0; _rd_bad=0
    for _b in $STORE_MOVABLE; do
        _rd_img=0
        if img_capable "$_b" && { [ -f "$ENODIA_BIN/$_b.sqfs" ] || [ -f "$BIN_DIR/$_b.sqfs" ]; }; then
            [ -f "$ENODIA_BIN/$_b" ] || [ -f "$BIN_DIR/$_b" ] ||
                { [ "$BIN_DIR" != "$ENODIA_BIN" ] && [ -f "$ENODIA_BIN/$_b.sqfs" ] && [ -f "$BIN_DIR/$_b.sqfs" ]; } || continue
            _rd_img=1
        else
            [ "$BIN_DIR" != "$ENODIA_BIN" ] && [ -f "$ENODIA_BIN/$_b" ] && [ -f "$BIN_DIR/$_b" ] || continue
        fi
        _rd_any=1
        rm -f "$DEDUP_STAMP"
        if [ "$_rd_img" = 1 ]; then
            if carrier_busy; then
                (
                    _rd_wait=0
                    while carrier_busy; do
                        [ "$_rd_wait" -lt 120 ] || exit 1
                        sleep 1; _rd_wait=$((_rd_wait + 1))
                    done
                    exec sh "$ENODIA_DIR/usb-offload.sh" mount-ensure
                ) </dev/null >/dev/null 2>&1 &
                return 0
            fi
            reconcile_image "$_b" || _rd_bad=1
            continue
        fi
        _rd_ef="$ENODIA_BIN/$_b"; _rd_sf="$BIN_DIR/$_b"
        if [ "$_b" = byedpi ] && ! command -v bin_check_exec >/dev/null 2>&1; then _rd_bad=1; continue; fi
        if bin_pinned "$_b"; then
            chmod a+x "$_rd_ef" 2>/dev/null
            if { ! command -v bin_check_exec >/dev/null 2>&1 || bin_check_exec "$_b" "$_rd_ef"; } && exec_ok "$_rd_ef"; then
                rm -f "$_rd_sf" || _rd_bad=1
            else
                echo "usb-offload: $_b закреплён, но резидентная копия не запускается — копию в хранилище ОСТАВЛЯЮ"
                _rd_bad=1
            fi
        elif [ "$(md5_of "$_rd_ef")" = "$(md5_of "$_rd_sf")" ]; then
            { ! command -v bin_check_exec >/dev/null 2>&1 || bin_check_exec "$_b" "$_rd_sf"; } &&
                rm -f "$_rd_ef" || _rd_bad=1
        else
            move_verified "$_rd_ef" "$_rd_sf" "$_b" || _rd_bad=1
        fi
    done
    [ "$_rd_bad" = 0 ] || return 1
    [ "$_rd_any" = 0 ] || : > "$DEDUP_STAMP"
    return 0
}

# --- вербы ------------------------------------------------------------------------------

# detect — что роутер видит ПРЯМО СЕЙЧАС, без монтирования: dev, ФС, точка, наш ли.
# Несмонтированное честно печатается с «?» вместо ФС: узнать её без монтирования нечем
# (blkid на роутере нет), а монтировать в информационном вербе — побочный эффект.
cmd_detect() {
    # ЦЕЛОЕ УСТРОЙСТВО ПРЯЧЕМ, если его раздел уже в списке: физически это ОДНА флешка, а
    # панель по этому списку предлагает выбор («перенести на какой?») — две строки на один
    # носитель читались бы как два накопителя. Разделы у mount_candidates идут первыми, поэтому
    # к моменту разбора sdX список их дисков уже полон.
    # «Is it a drive» and «whose disk» — mount-lib.sh's answer (ext_is_*/ext_disk_of): an NVMe partition's disk is not its name
    # cut at the first digit (nvme0n1p1 → «nvme»).
    _seen=""
    while read -r _d _m _t _rest; do
        case "$_d" in /dev/*) ;; *) continue ;; esac
        case "$_m" in *'\011'*|*'\012'*) continue ;; esac
        unesc_mount "$_m"; _m="$MNT_UNESC"
        [ "$(external_mount_device "$_m")" = "$_d" ] || continue
        _n=${_d#/dev/}
        _o=no; [ -n "$(store_of_mount "$_m")" ] && _o=yes
        ext_is_part "$_n" && { ext_disk_of "$_n"; _seen="$_seen $EXT_DISK"; }
        printf '%s\t%s\t%s\t%s\n' "$_d" "$_t" "$_m" "$_o"
    done < "$MOUNTS"
    _it=$(internal_store_mount)
    _ip="$INTERNAL_STORE_MP/$STORE_SUB"
    if [ -n "$_it" ] && internal_store_safe "$_ip"; then
        _o=no
        if store_is_ours "$_ip"; then _o=yes; fi
        printf '%s\t%s\t%s\t%s\n' "$INTERNAL_STORE_DEV" "$_it" "$INTERNAL_STORE_MP" "$_o"
    fi
    for _dev in $(mount_candidates); do
        _n=${_dev#/dev/}
        if ext_is_disk "$_n"; then
            case " $_seen " in *" $_n "*) continue ;; esac
        else
            ext_disk_of "$_n"; _seen="$_seen $EXT_DISK"
        fi
        printf '%s\t?\t-\t?\n' "$_dev"
    done
}

# Взять лок. Аргумент — СКОЛЬКО СЕКУНД ЖДАТЬ, и он разный по смыслу вызова: кнопке панели ждать
# нормально (перенос 8-МБ xray на медленной флешке — это секунды), а тику cron ждать НЕЛЬЗЯ:
# ждущие тики копятся, и через полчаса их десяток. Тик просто уходит — он идемпотентен и
# повторится через 2 минуты.
# ПРОТУХШИЙ ЛОК СНИМАЕМ ПО ФАКТУ СМЕРТИ ДЕРЖАТЕЛЯ (`/proc/<pid>`), а не по возрасту: перенос
# бывает и правда долгим. Пустой pid — это ОКНО между `mkdir` и записью pid, а не протухший
# лок: снять его сразу значило бы завести двух писателей, то есть ровно то, от чего лок и
# заведён. Ждём подтверждения — пусто три тика подряд (идиома dns-merge.sh::lock_take).
# СНЯЛИ ПРОТУХШИЙ ЛОК — ТУТ ЖЕ И ПРОБУЕМ СНОВА (`continue`), не тратя бюджет ожидания: бюджет
# про то, «сколько ждать ЖИВОГО держателя», а мёртвого ждать нечего. Замерено на BE7000: без
# этого тик cron честно снимал лок и всё равно уходил ни с чем, то есть накопитель поднимался
# только следующим тиком — через 2 минуты. Число снятий ограничено (`_ulb`): если mkdir падает
# по ДРУГОЙ причине (в /tmp кончилось место, на месте каталога лежит файл), цикл обязан
# кончиться отказом, а не крутиться вечно.
usb_lock() {
    _ulw=${1:-0}; _uli=0; _ule=0; _ulb=0
    while :; do
        if mkdir "$USB_LOCK" 2>/dev/null; then printf '%s' "$$" > "$USB_LOCK/pid" 2>/dev/null; return 0; fi
        _ulp=$(cat "$USB_LOCK/pid" 2>/dev/null)
        case "$_ulp" in
            # Пусто — ОКНО между mkdir и записью pid, а не протухший лок: ждём подтверждения
            # (пусто три ОПРОСА подряд, между ними sleep), иначе заведём двух писателей.
            ''|*[!0-9]*)
                _ule=$((_ule + 1))
                if [ "$_ule" -ge 3 ] && [ "$_ulb" -lt 3 ]; then
                    rm -rf "$USB_LOCK" 2>/dev/null; _ulb=$((_ulb + 1)); _ule=0; continue
                fi ;;
            # Держатель мёртв — свидетельство окончательное, снимаем и идём на второй заход.
            *)
                _ule=0
                if [ ! -d "/proc/$_ulp" ] && [ "$_ulb" -lt 3 ]; then
                    rm -rf "$USB_LOCK" 2>/dev/null; _ulb=$((_ulb + 1)); continue
                fi ;;
        esac
        [ "$_uli" -ge "$_ulw" ] && return 1
        _uli=$((_uli + 1)); sleep 1
    done
}
usb_unlock() {
    case "${UPDATE_WS_TOKEN:-}" in
        "$$".*) UPDATE_WS_OWNER=1; update_ws_clean || : ;;
    esac
    rm -rf "$USB_LOCK" 2>/dev/null
}
# Снять лок, ТОЛЬКО ЕСЛИ ОН НАШ. Нужно продолжению переезда: `exec` сохраняет PID, но
# ловушку EXIT — нет, поэтому лок в новый образ приезжает «висящим», и снять его обязан
# он же. Слепой `rm -rf` тут был бы кражей чужого лока при вызове верба руками.
usb_unlock_mine() {
    _ulm=
    [ -f "$USB_LOCK/pid" ] && read -r _ulm < "$USB_LOCK/pid" 2>/dev/null
    [ "$_ulm" = "$$" ] && usb_unlock
    return 0
}

# ПЕРЕНОС БИНАРЕЙ — ОКНО, ЗАКРЫТОЕ ДЛЯ СТОРОЖА И HEAL, И ЗАКРЫВАЕТ ЕГО ТОТ ЖЕ ЛОК, что у установки компонентов (packages.sh):
# switching-лок. Перенос двигает бинари, которыми они судят о несущей и поднимают её. Замер на BE7000 28.09.2026: тик сторожа
# пришёлся на смену раскладки full → bins, `awg` в этот момент не было ни на старом месте, ни на новом — «VPS МЁРТВ (handshake
# 999999с) → прямой режим», две минуты мимо VPN при живом туннеле. Своего гейта сторожу не заводим: switching-лок — его ПЕРВЫЙ
# гейт, его же знают вердикт панели и heal, а протухание судит сторож (`SWITCH_STALE`).
# ПОРЯДОК (ревью ветки, круг 1): СПЕРВА дождаться, что несущую не ведёт НИКТО — ни тик сторожа (`wd_tick_alive`, daemon-lib.sh), ни
# чужая смена (switching-лок уже лежит), — и ЛИШЬ ПОТОМ взять лок самим и исключительно (noclobber). Лок, взятый до ожидания,
# обрывал тику перебор резервов xray/hy2 (плагин проверяет лок на каждой итерации и уходит в эскалацию), а «прокатиться» на чужом
# локе нельзя: держатель снимет его посреди переноса, и следующий тик попадёт внутрь. Взяв, переспрашиваем тик через секунду: между
# его гейтом и записью пида есть щель, и проскочившего в неё дожидаемся уже с локом в руках (новых он не пустит). Потолок
# MOVE_TICK_WAIT — ради синхронной кнопки панели (uhttpd режет долгий CGI); не дождались — отказ ДО первого движения.
MOVE_TICK_WAIT=${MOVE_TICK_WAIT:-30}
MOVE_MODE_WAIT=${MOVE_MODE_WAIT:-300}         # смена раскладки — фоном, ей ждать можно дольше (cmd_mode)
MOVE_GAP_WAIT=${MOVE_GAP_WAIT:-1}
MOVE_LISTS_WAIT=${MOVE_LISTS_WAIT:-300}       # смена раскладки ждёт сборку списков/гео (cmd_mode; разбор там)
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v lists_work_alive >/dev/null 2>&1 || lists_work_alive() { return 1; }   # старая библиотека — не ждём, как раньше
command -v wd_tick_alive >/dev/null 2>&1 || wd_tick_alive() { return 1; }   # старая библиотека — тика не ждём, как раньше
command -v heal_alive >/dev/null 2>&1 || heal_alive() { return 1; }
command -v pkg_install_alive >/dev/null 2>&1 || pkg_install_alive() {   # старая библиотека — та же строка владельца
    _pia=$(cat /tmp/enodia-pkg-install.lock/pid 2>/dev/null | tr -cd '0-9'); [ -n "$_pia" ] && [ -r "/proc/$_pia/cmdline" ] \
        && tr '\000' ' ' 2>/dev/null < "/proc/$_pia/cmdline" | grep -q 'pkg-install\.sh'; }
command -v exe_deleted >/dev/null 2>&1 || exe_deleted() { ls -l /proc/[0-9]*/exe 2>/dev/null | sed -n 's#^.* /proc/\([0-9][0-9]*\)/exe -> \(.*\) (deleted)$#\1 \2#p'; }
command -v store_mode_alive >/dev/null 2>&1 || store_mode_alive() {   # старая библиотека — прежнее «жив ли pid»
    _sma=$(cat /tmp/enodia-store-mode.pid 2>/dev/null | tr -cd '0-9'); [ -n "$_sma" ] && [ -d "/proc/$_sma" ]; }
# Несущую ведёт тик сторожа ЛИБО прогон heal: heal проверяет switching-лок один раз, на старте, и начатый до переноса прогон идёт
# насквозь — поднимает несущую бинарём, которого в эту секунду нет ни на одном месте (ревью ветки, круг 2).
command -v carrier_busy >/dev/null 2>&1 || carrier_busy() { wd_tick_alive || heal_alive; }   # старая библиотека — тот же ответ
move_hold() {
    [ "$ENODIA_MOVE_SW" = 1 ] && return 0          # продолжение смены раскладки: лок уже наш
    _mhw=0
    while :; do
        if ! carrier_busy && ( set -C; : > "$SWITCH_LOCK" ) 2>/dev/null; then
            ENODIA_MOVE_SW=1
            sleep "$MOVE_GAP_WAIT"
            while carrier_busy && [ "$_mhw" -lt "$MOVE_TICK_WAIT" ]; do sleep 1; _mhw=$((_mhw + 1)); done
            carrier_busy || break
            move_release
        fi
        if [ "$_mhw" -ge "$MOVE_TICK_WAIT" ]; then
            echo "роутер сейчас проверяет или поднимает туннель — ничего не переносил, повторите через минуту" >&2
            return 1
        fi
        sleep 1; _mhw=$((_mhw + 1))
    done
    # Установка компонентов могла начаться, пока мы ждали: диспетчер спросил её лок ДО ожидания.
    if [ -d "$PKG_LOCK" ]; then
        move_release
        echo "идёт установка компонентов — дождитесь её окончания (экран «Компоненты») и повторите" >&2
        return 1
    fi
    # …и установка КОДА (обновление, откат, установка с ПК) или обновление, ещё качающее пакет (ревью ветки pkg-update, круг 1):
    # переезд сносит каталог, в который они пишут, — на флеше вырастала вторая, пустая система. Ответы — у владельцев
    # (daemon-lib.sh::pkg_install_alive, gh-update.sh upd-busy); спрашиваем ПОСЛЕ своего лока и пидфайла — хотя бы один из двух
    # увидит другого (обратную сторону держит pkg-install.sh::pi_gate и gh-update.sh::upd_store_busy).
    if { command -v update_work_alive >/dev/null 2>&1 && update_work_alive && ! update_ws_lease_ok; } ||
        pkg_install_alive || { [ -f "$ENODIA_DIR/gh-update.sh" ] && sh "$ENODIA_DIR/gh-update.sh" upd-busy >/dev/null 2>&1; }; then
        move_release
        echo "идёт обновление кода — дождитесь его окончания и повторите" >&2
        return 1
    fi
    return 0
}

# Хранилище нашли, а резолвер его НЕ ПРИНЯЛ: сентинел исчез, ФС ушла в ro, флешку выдернули
# между сканированием и записью маркера. Говорим ОДИН раз на загрузку — ТЕМ ЖЕ штампом, что и
# «накопитель не найден» (беда одного класса: бинарей на месте нет). Без штампа это тик cron
# каждые 2 минуты = 720 строк в сутки в watchdog-лог, который лежит в /tmp и не ротируется.
# МАРКЕР НЕ СНИМАЕМ: «забыть накопитель» — решение человека, а у нас, скорее всего, временная
# беда; честный ответ «хранилища сейчас нет» и так возвращает всех к резидентным путям.
# И СВОЙ МОНТАЖ НЕ ОТПУСКАЕМ (если монтировали мы): следующий тик найдёт его быстрым путём
# через /proc/mounts и, если сентинел вернулся, поднимет хранилище без второго монтажа.
store_rejected() {
    if [ ! -f "$MISS_STAMP" ]; then
        : > "$MISS_STAMP" 2>/dev/null
        echo "usb-offload: каталог $1 больше не опознаётся как хранилище — бинари ищутся на флеше роутера"
    fi
    return 1
}

# mount-ensure — сделать хранилище доступным. Зовут heal.sh (ДО подъёма несущей на буте) и
# watchdog.sh (переткнули флешку на ходу). Молчит, когда делать нечего: в норме это тик cron.
# Код 0 = хранилище доступно, 1 = нет (в т.ч. «оффлоад не включали» — самый частый случай).
store_write_guard() {
    # While waiting for the move lock the kernel can remount the store.
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
    if store_ro; then
        echo "Накопитель доступен только для чтения" >&2
        return 1
    fi
}

# THE TICK'S PLAIN ANSWER: the store is mounted and ours, and there is nothing cmd_mount_ensure would do. Three claims (the drive, the
# update workspace, each mounted image) used to be taken and given back for this every two minutes. Anything to tidy — a lock left
# behind, an unfinished transaction, somebody's staging, a second copy, an image of another generation — is the full way, claims and all.
mount_standing() {
    store_ready && [ -s "$STORE_MARK-id" ] && [ ! -e "$MISS_STAMP" ] && [ -z "${ENODIA_ONLY_DEV:-}" ] || return 1
    command -v _bin_dir_key >/dev/null 2>&1 && command -v img_gen_ok >/dev/null 2>&1 || return 1
    for _mst_f in "$USB_LOCK" "$UPDATE_WORK_LOCK" "$ENODIA_BOOT/.mod-recovery" "$UPDATE_RECOVERY_FILE" "$ENODIA_STATE/.proto-install.tx" \
        "$ENODIA_BOOT/.bin-parked" "${ENODIA_BOOT%/*}"/enodia-pkg.?????? "${ENODIA_BOOT%/*}"/enodia-pkg-inst.?????? \
        "$STORE_DIR"/enodia-pkg.?????? "$STORE_DIR"/enodia-pkg-inst.?????? "$UPDATE_WS_RAM"/enodia-pkg.?????? "$UPDATE_WS_RAM"/enodia-pkg-inst.??????; do
        if [ -e "$_mst_f" ] || [ -L "$_mst_f" ]; then return 1; fi
    done
    for _mst_n in $IMG_BINS; do
        img_mounted "$_mst_n" || [ -e "$IMG_ROOT/.gen.$_mst_n" ] || continue
        _bin_locate "$_mst_n"
        [ "$_BL_FORM" = image ] && img_gen_ok "$_mst_n" "$_BL_FILE" || return 1
    done
    _mst_seen=
    for _mst_n in $STORE_MOVABLE; do   # one copy of each program, and the list seen_note keeps
        _mst_c=0
        for _mst_f in "$ENODIA_BIN/$_mst_n" "$ENODIA_BIN/$_mst_n.sqfs" "$BIN_DIR/$_mst_n" "$BIN_DIR/$_mst_n.sqfs"; do
            [ ! -e "$_mst_f" ] || _mst_c=$((_mst_c + 1))
        done
        [ "$BIN_DIR" != "$ENODIA_BIN" ] || _mst_c=$((_mst_c / 2))
        [ "$_mst_c" -le 1 ] || return 1
        _bin_dir_key "$BIN_DIR" "$_mst_n"
        [ -z "$_BD_KEY" ] || _mst_seen="${_mst_seen:+$_mst_seen }$_mst_n"
    done
    _mst_c=; [ -f "$STORE_SEEN" ] && read -r _mst_c < "$STORE_SEEN" 2>/dev/null
    [ "$_mst_c" = "$_mst_seen" ]
}

cmd_mount_ensure() {
    store_write_guard || return 1
    [ -f "$STORE_MARK" ] || { img_sync_mounts && resolve_dups; return 1; }
    # A store already resolved at its recorded path has no admission to gate.
    if store_ready && { [ -f "$MISS_STAMP" ] || [ "${1:-}" = boot ] || [ -n "$ENODIA_ONLY_DEV" ]; }; then
        store_purge_arrival "$STORE_DIR" || :
    fi
    if store_ready && [ ! -s "$STORE_MARK-id" ] && command -v store_bin_identity >/dev/null 2>&1 &&
        command -v lbl_commit >/dev/null 2>&1; then
        _ume_uuid=$(store_bin_identity "$STORE_DIR") && lbl_commit "$STORE_MARK-id" "$_ume_uuid" && sync || return 1
    fi
    store_ready && { rm -f "$MISS_STAMP" 2>/dev/null; img_sync_mounts || return 1; resolve_dups; seen_note; return 0; }
    # Сам ПОИСК носителя живёт в mount-lib.sh — его же зовёт резидентный boot.sh. Здесь остаётся
    # то, чего бутстрап не делает: маркер, разбор дублей и сообщения движка.
    # Предупреждение печатаем ДО вердикта: накопитель, не поднявшийся на запись, — единственная
    # причина отказа, которую человек может починить сам (перевоткнуть, размонтировать начисто).
    _mounted_mark=
    IFS= read -r _mounted_mark < "$STORE_MARK" || :
    _ume_uuid=
    if [ -f "$STORE_MARK-id" ]; then IFS= read -r _ume_uuid < "$STORE_MARK-id" || return 1; fi
    if ! internal_store_path "$_mounted_mark" && store_locate bins external "$_ume_uuid"; then
        [ -n "$STORE_FOUND_WARN" ] && echo "usb-offload: $STORE_FOUND_WARN"
        mark_write "$STORE_FOUND" || { store_rejected "$STORE_FOUND"; return 1; }
        rm -f "$MISS_STAMP" 2>/dev/null
        if [ "$STORE_FOUND_HOW" = system ]; then
            echo "usb-offload: хранилище $STORE_FOUND (смонтировано системой)"
        else
            echo "usb-offload: хранилище $STORE_FOUND ($STORE_FOUND_HOW, $(fs_of_mount "$MNT"))"
        fi
        resolve_dups
        img_sync_mounts
        seen_note
        return 0
    fi
    [ -n "$STORE_FOUND_WARN" ] && echo "usb-offload: $STORE_FOUND_WARN"
    img_sync_mounts
    # «Накопитель включён, но выдернут» — ШТАТНОЕ состояние (панель показывает его третьим),
    # а зовут нас с cron каждые 2 минуты: без штампа это 720 строк в сутки в watchdog-лог,
    # который лежит в /tmp (=ОЗУ) и не ротируется, да ещё и ломает инвариант «в здоровом NORMAL
    # watchdog молчит». Говорим ОДИН раз на загрузку (штамп тоже в /tmp ⇒ после ребута скажем
    # снова), а вернулся накопитель — штамп снимаем, чтобы следующая пропажа не осталась немой.
    if [ ! -f "$MISS_STAMP" ]; then
        : > "$MISS_STAMP" 2>/dev/null
        echo "usb-offload: накопитель с хранилищем не найден — бинари ищутся на флеше роутера"
    fi
    return 1
}

# Выбрать накопитель под НОВОЕ хранилище. Явный аргумент (устройство или готовая точка) главнее
# всего; без аргумента годится РОВНО ОДИН кандидат — при нескольких отказываемся и показываем
# список: угадывать, на какую из двух флешек селиться, движок не вправе.
prepare_store() {   # $1 = device | mount point | empty
    _mp=""; _dev=""
    if [ -n "$1" ] && { [ "$1" = "$INTERNAL_STORE_DEV" ] || [ "$1" = "$INTERNAL_STORE_MP" ]; }; then
        _mp="$INTERNAL_STORE_MP"
    elif [ -n "$1" ]; then
        case "$1" in
            /dev/*) _dev="$1" ;;
            /*)     [ -d "$1" ] || { echo "нет такого каталога: $1" >&2; return 1; }
                    _mp=$(cd "$1" && pwd -P) || return 1
                    _dev="" ;;
            *)      _dev="/dev/$1" ;;
        esac
        if [ -n "$_dev" ]; then
            _name=${_dev#/dev/}
            ext_is_part "$_name" || ext_is_disk "$_name" || {
                echo "неизвестное устройство: $_dev" >&2; return 1
            }
            while read -r _d _m _t _rest; do
                [ "$_d" = "$_dev" ] || continue
                unesc_mount "$_m"; _mp="$MNT_UNESC"; break
            done < "$MOUNTS"
        fi
    else
        # Считаем ФИЗИЧЕСКИЕ накопители, а не узлы: у одной флешки видны И раздел (sda1,
        # смонтирован стоком), И целое устройство (sda, свободно) ⇒ подсчёт по узлам объявлял
        # единственную воткнутую флешку «несколькими» и требовал указать её руками.
        _n=0; _disks=""; _cand=""
        while read -r _d _m _t _rest; do
            case "$_d" in /dev/*) ;; *) continue ;; esac
            ext_is_part "${_d#/dev/}" || ext_is_disk "${_d#/dev/}" || continue
            case "$_m" in *'\011'*|*'\012'*) continue ;; esac
            unesc_mount "$_m"; _m="$MNT_UNESC"
            [ "$(external_mount_device "$_m")" = "$_d" ] || continue
            ext_disk_of "${_d#/dev/}"; _dsk=$EXT_DISK
            case " $_disks " in *" $_dsk "*) ;; *) _disks="$_disks $_dsk"; _n=$((_n+1)) ;; esac
            [ -z "$_mp" ] && _mp="$_m"     # смонтированное предпочтительнее: второй монтаж того же не нужен
        done < "$MOUNTS"
        for _dev in $(mount_candidates); do
            ext_disk_of "${_dev#/dev/}"; _dsk=$EXT_DISK
            case " $_disks " in *" $_dsk "*) ;; *) _disks="$_disks $_dsk"; _n=$((_n+1)) ;; esac
            [ -z "$_cand" ] && _cand="$_dev"
        done
        if internal_store_safe "$INTERNAL_STORE_MP/$STORE_SUB"; then
            _n=$((_n+1))
            [ -n "$_mp" ] || _mp="$INTERNAL_STORE_MP"
        fi
        if [ "$_n" = 0 ]; then
            echo "накопитель не найден: воткните флешку в USB-порт роутера или SSD в слот M.2, если он есть" >&2; return 1
        fi
        if [ "$_n" -gt 1 ]; then
            echo "накопителей несколько — укажите нужный явно (usb-offload.sh enable /dev/sdX1):" >&2
            cmd_detect >&2
            return 1
        fi
        _dev=
        [ -n "$_mp" ] || _dev=$_cand
    fi
    if [ -z "$_mp" ]; then
        [ -b "$_dev" ] || { echo "нет такого устройства: $_dev" >&2; return 1; }
        if fs_of_mount "$MNT" >/dev/null; then
            echo "точка монтирования занята ($MNT)" >&2; return 1
        fi
        mkdir -p "$MNT" 2>/dev/null && try_mount "$_dev" "$MNT" || {
            echo "не смонтировался $_dev (ФС не опознана?)" >&2; return 1
        }
        _mp="$MNT"
    fi
    # Готовим раскладку. Запись ПРОВЕРЯЕМ: ФС могла смонтироваться read-only (грязный размонтаж
    # NTFS/exFAT — штатное поведение ядра), и тогда «хранилище создано» было бы враньём.
    _ps_store="$_mp/$STORE_SUB"
    _ps_dev=$(store_device "$_ps_store") || {
        echo "хранилище недоступно для записи на выбранном разделе ($_mp)" >&2; return 1
    }
    [ -z "$_dev" ] || [ "$_ps_dev" = "$_dev" ] || {
        echo "выбранное устройство $_dev не смонтировано в $_mp" >&2; return 1
    }
    # Explicit selections can adopt an existing store on that same volume.
    _ps_existing=$(store_of_mount "$_mp")
    if [ -n "$_ps_existing" ] && store_device "$_ps_existing" >/dev/null; then
        printf '%s' "$_ps_existing"; return 0
    fi
    mkdir -p "$_mp/$STORE_SUB/bin" 2>/dev/null || return 1
    # СОЗДАЁМ хранилище и проверяем СВОЮ ЖЕ запись — это не опознание чужого каталога (им занят
    # один store_is_ours в store-lib.sh; следит C57).
    # sentinel-write: an existing link must not redirect the sentinel write outside the store.
    [ ! -L "$_mp/$STORE_SUB/$STORE_SENTINEL" ] || return 1
    printf 'enodia bin store\n' > "$_mp/$STORE_SUB/$STORE_SENTINEL" 2>/dev/null || return 1  # sentinel-write:
    if [ ! -f "$_mp/$STORE_SUB/$STORE_SENTINEL" ] || [ ! -d "$_mp/$STORE_SUB/bin" ]; then   # sentinel-write:
        echo "на накопителе не пишется ($_mp) — смонтирован только для чтения?" >&2; return 1
    fi
    printf '%s' "$_mp/$STORE_SUB"
    return 0
}

# Match the user selection to the active store before any operation can copy data.
active_target() {
    [ -n "$1" ] || return 0
    _at_store=$2
    _at_dev=$(store_device "$_at_store")
    if [ -n "$_at_dev" ]; then
        case "$1" in
            /dev/*) [ "$1" = "$_at_dev" ] && return 0 ;;
            /*) [ "$(cd "$1" 2>/dev/null && pwd -P)" = "$(store_mp "$_at_store")" ] && return 0 ;;
            *) [ "/dev/$1" = "$_at_dev" ] && return 0 ;;
        esac
    fi
    echo "выбранное хранилище ($1) не совпадает с действующим ($_at_store). Сначала верните данные на роутер." >&2
    return 1
}

cmd_enable() {   # $1 = target, $2 = full when settings will follow the programs
    _ce_origin=
    if ! store_ready && [ -z "$1" ]; then cmd_mount_ensure >/dev/null 2>&1; fi
    if store_ready; then
        _store=$(store_root)
        active_target "$1" "$_store" || return 1
        echo "Хранилище: $_store (уже подготовлено)"
    else
        if [ -z "$1" ] && [ -f "$STORE_MARK" ]; then
            echo "действующее хранилище недоступно — подключите его или укажите нужное устройство" >&2
            return 1
        fi
        # Маркера нет, но на воткнутом накопителе УЖЕ лежит наш сентинел (переустановка, снесённый
        # маркер, флешка от прошлой машины) — это то же хранилище: усыновляем. Иначе выбор диска
        # пошёл бы общим путём и мог сесть на ДРУГОЙ накопитель, оставив прежние бинари сиротами.
        _store=
        if [ -z "$1" ] && [ ! -f "$STORE_MARK" ]; then _store=$(find_mounted_store) || :; fi
        if [ -n "$_store" ] && [ -z "$1" ]; then
            _ce_origin='найдено на накопителе'
        else
            _store=$(prepare_store "$1") || return 1
            _ce_origin='создано'
        fi
    fi
    if [ "${2:-}" = full ] && { [ -e "$M_STATE/.masque-profile" ] || [ -e "$M_STATE/.masque-pending" ]; }; then
        store_probe_private "$_store" || {
            echo 'Для WARP · MASQUE нужен накопитель с правами 0600. Оставьте настройки на флеше роутера (режим bins).' >&2
            return 1
        }
    fi
    if [ -n "$_ce_origin" ]; then
        mark_write "$_store" || return 1
        echo "Хранилище: $_store ($_ce_origin)"
        # Until the resolver accepts the store, BIN_DIR still names the source.
        store_ready || { echo "хранилище $_store не опознано (нет сентинела или каталога bin?) — ничего не переношу" >&2; return 1; }
    fi
    mount_tree_clear "$ENODIA_BIN" "$ENODIA_BIN" || return 1
    drop_stale_new
    echo "Переселяю тяжёлые бинари:"
    _moved=0; _failed=0; _had=0; _kept=0; _back=0
    for _b in $STORE_MOVABLE; do
        # Общее включение накопителя НЕ отменяет поштучного решения человека: закреплённый бинарь
        # остаётся на роутере. Иначе кнопка «включить» молча стирала бы настройку, ради которой
        # закрепление и заводили.
        _ce_ek=$(bin_dir_key "$ENODIA_BIN" "$_b")
        _ce_sk=$(bin_dir_key "$BIN_DIR" "$_b")
        if bin_pinned "$_b"; then
            if [ "$BIN_DIR" != "$ENODIA_BIN" ] && [ -n "$_ce_sk" ] && [ -z "$_ce_ek" ]; then
                if fits_router "$_b" && move_verified "$BIN_DIR/$_ce_sk" "$ENODIA_BIN/$_ce_sk" "$_ce_sk"; then
                    _back=$((_back+1))
                else
                    echo "  $_b: закреплён, но забрать с накопителя не вышло (место? битая копия?) — остаётся там"
                    _failed=$((_failed+1))
                fi
            elif [ -n "$_ce_ek" ]; then
                echo "  $_b: закреплён за роутером — оставляю на месте"
            fi
            _kept=$((_kept+1)); continue
        fi
        [ -n "$_ce_ek" ] || continue
        _had=$((_had+1))
        if move_verified "$ENODIA_BIN/$_ce_ek" "$BIN_DIR/$_ce_ek" "$_ce_ek"; then _moved=$((_moved+1)); else _failed=$((_failed+1)); fi
    done
    if [ "$_had" = 0 ] && [ "$_kept" = 0 ]; then echo "  (переселять нечего — тяжёлых бинарей на флеше роутера нет)"; fi
    # Снимок — сразу, а не ближайшим тиком: флешку могут выдернуть через минуту после переезда, и
    # «что на ней было» обязано быть известно уже тогда.
    seen_note
    echo "Переселено: $_moved, забрано обратно: $_back, не вышло: $_failed, закреплено за роутером: $_kept"
    free_line
    # Несущую НЕ трогаем: запущенный демон продолжает работать со СВОЕГО (уже удалённого) inode,
    # а следующий подъём — хоть watchdog'ом, хоть ребутом — возьмёт копию с накопителя. Рвать
    # рабочий туннель ради проверки, которую только что сделал exec_ok, незачем. Но место этот
    # inode держит до перезапуска — о нём говорит итоговая строка (free_line → old_place_names).
    if [ "$_failed" -gt 0 ]; then
        # ПРИЧИНА — ПОСЛЕДНЕЙ СТРОКОЙ. Панель берёт у этого верба `tail -1`, а последней до сих
        # пор была «Свободно на /data: N МБ»: под красным тостом стояла ПОЛОЖИТЕЛЬНАЯ фраза, по
        # которой невозможно понять, что именно не поехало. Подробности остаются выше.
        echo "Не переехало файлов: $_failed — причина у каждого строкой выше (место? битая копия? не запускается с этой ФС?)" >&2
        return 1
    fi
    return 0
}

cmd_disable() {
    if ! store_ready; then
        cmd_mount_ensure >/dev/null 2>&1
        if ! store_ready; then
            # Пропавший накопитель, на котором НАШЕГО не было (снимок пуст): возвращать нечего и
            # терять нечего — «вернуть на роутер» здесь и есть «забыть». Ровно случай тестера
            # (02.09.2026): компоненты с накопителя сняли, потом сменили диск. Снимка нет — не
            # знаем, что там лежало, и молча забывать не вправе: отказ с дверью к forget.
            if seen_read && [ -z "$SEEN_NAMES" ]; then cmd_forget; return $?; fi
            _missing=
            if [ -f "$STORE_MARK" ]; then read -r _missing < "$STORE_MARK" || :; fi
            if internal_store_path "$_missing"; then
                echo "внутренний раздел недоступен — проверьте, что прошивка смонтировала его на запись" >&2
            else
                echo "хранилище недоступно — воткните накопитель, иначе возвращать нечего; если он потерян насовсем — забудьте его (usb-offload.sh forget)" >&2
            fi
            return 1
        fi
    fi
    _store=$(store_root)
    drop_stale_new      # ДО гарда места: хвост прошлого прогона на /data сам по себе решал бы «не влезет»
    # Гард места СНАЧАЛА и целиком: вернуть половину бинарей и упереться в ENOSPC — худший из
    # исходов (часть транспортов на /data, часть на флешке, места нет ни на что).
    _need=0
    for _b in $STORE_MOVABLE; do
        _cd_sk=$(bin_dir_key "$BIN_DIR" "$_b")
        [ -n "$_cd_sk" ] && _need=$((_need + $(size_b "$BIN_DIR/$_cd_sk")))
    done
    _free=$(df_free_b "$ENODIA_DIR"); case "$_free" in ''|*[!0-9]*) _free=0 ;; esac
    if [ "$((_free - _need))" -lt "$DATA_RESERVE_B" ]; then
        echo "не влезет: вернуть надо $(mb "$_need") МБ, свободно $(mb "$_free") МБ при резерве $(mb "$DATA_RESERVE_B") МБ." >&2
        echo "Снимите лишние компоненты в «Компонентах» и повторите." >&2
        return 1
    fi
    echo "Возвращаю бинари на роутер:"
    _moved=0; _failed=0
    for _b in $STORE_MOVABLE; do
        _cd_sk=$(bin_dir_key "$BIN_DIR" "$_b")
        [ -n "$_cd_sk" ] || continue
        if move_verified "$BIN_DIR/$_cd_sk" "$ENODIA_BIN/$_cd_sk" "$_cd_sk"; then _moved=$((_moved+1)); else _failed=$((_failed+1)); fi
    done
    if [ "$_failed" -gt 0 ]; then
        echo "Часть бинарей осталась на накопителе — маркер НЕ снимаю (иначе они стали бы недоступны)." >&2
        return 1
    fi
    [ "$1" != prepare ] || return 0
    disable_finish "$_store"
}
disable_finish() {
    _store=$1; _mp=$1
    # Remove the empty internal layout before dropping the only marker that identifies it.
    if internal_store_path "$_store" && internal_store_safe "$_store" &&
        rmdir "$_store/bin" 2>/dev/null; then
        rm -f "$_store/$STORE_SENTINEL" "$_store/.bin-store-id" 2>/dev/null  # sentinel-write: retire an empty internal store
        rmdir "$_store" 2>/dev/null || :
    fi
    mark_drop
    # «Больше не используется» — только если с него не исполняется НИЧЕГО: демон, запущенный до возврата, держит файл на накопителе
    # до перезапуска, и выдернутый накопитель его уронит (разбор у old_place_names).
    if [ -n "$(old_place_names)" ]; then echo "Переселено обратно: $_moved."
    else echo "Переселено обратно: $_moved. Накопитель больше не используется."; fi
    free_line drive
    # Свою точку отпускаем, стоковую не трогаем: её монтировал не мы.
    case "$_mp" in "$MNT"/*) umount "$MNT" 2>/dev/null ;; esac
    return 0
}

# forget — ЗАБЫТЬ ПРОПАВШИЙ НАКОПИТЕЛЬ. Выход из состояния «включён, но не найден», в которое
# система входит САМА (флешку вынули, сменили разметку, диск умер), а выхода из него не было
# вовсе: disable требует живого хранилища (возвращать неоткуда), mount-ensure усыновляет только
# каталог с НАШИМ сентинелом, а маркер переживает и ребут, и обновление. Итог — переустановка
# (баг тестера 02.09.2026: сменил диск, и панель «наотрез» не видела новый). Решение «забыть»
# принадлежит человеку (store_rejected маркер не снимает намеренно) — верб его руки, не автомата.
# ЧТО ЗНАЧИТ «ЗАБЫТЬ»: снять маркер со снимком и отпустить СВОЮ точку монтирования. Файлов не
# трогаем нигде: на пропавшем накопителе они недостижимы, на флеше роутера — рабочие. Вернётся
# прежний накопитель — его сентинел цел, и `enable` усыновит его вместе со всем, что на нём лежит.
# СМЕНА НАКОПИТЕЛЯ отдельного верба не требует: `enable <dev>` в этом состоянии сам перезаписывает
# маркер (prepare_store) — прежний забывается тем же движением.
# ОТКАЗЫВАЕМ, когда забывать опасно или незачем:
#   * хранилище на месте (в том числе нашлось прямо сейчас) — бинари на нём живые, и забыть его
#     значит молча потерять их; путь человека тут — disable («Вернуть на роутер»);
#   * раскладка `full` — на накопителе КОД И НАСТРОЙКИ, и «забыть» = остаться без системы. Живьём
#     сюда не попасть (без накопителя этот верб нечему исполнить), гард — от вызова руками.
# ИТОГ — ПОСЛЕДНЕЙ СТРОКОЙ (панель берёт `tail -1`), и в нём ЦЕНА: что стало неустановленным.
cmd_forget() {
    if [ ! -f "$STORE_MARK" ]; then echo "Накопитель и так не используется — забывать нечего."; return 0; fi
    if mode_load 2>/dev/null && [ "$M_MODE" = full ]; then
        echo "в раскладке «всё на накопителе» забыть его нельзя: там код и настройки" >&2
        return 1
    fi
    if ! store_ready; then cmd_mount_ensure >/dev/null 2>&1; fi
    store_write_guard || return 1
    if store_ready; then
        echo "накопитель на месте ($(store_root)) — забывать его незачем; чтобы перестать им пользоваться, верните бинари на роутер (usb-offload.sh disable)" >&2
        return 1
    fi
    _fw=
    read -r _fw < "$STORE_MARK" 2>/dev/null || :
    if seen_read; then _fk=1; else _fk=0; fi
    _fj=
    for _fx in $SEEN_NAMES; do _fj="${_fj:+$_fj, }$_fx"; done
    mark_drop || return 1
    rm -f "$MISS_STAMP" 2>/dev/null
    # Свою точку отпускаем (стоковую не трогаем — её монтировали не мы): запись о выдернутом диске
    # держала бы $MNT занятой, и следующий накопитель на неё бы не сел.
    case "$_fw" in "$MNT"/*) umount "$MNT" 2>/dev/null ;; esac
    echo "Снят маркер хранилища: ${_fw:-?}"
    if [ "$_fk" = 0 ]; then
        echo "Накопитель забыт. Что на нём лежало, роутер не знает — сверьте «Компоненты»."
    elif [ -z "$_fj" ]; then
        echo "Накопитель забыт. Нашего на нём не было — терять нечего."
    else
        echo "Накопитель забыт. Не установлено то, что лежало на нём: $_fj. Поставьте заново в «Компонентах»."
    fi
    unset _fw _fk _fj _fx
    return 0
}

# place <имя> router|store — ГДЕ ЖИТЬ ОДНОМУ бинарю. Второй вопрос поверх «включён ли накопитель»:
# тот глобальный, этот поимённый. Просьба «на флешку только xray» выражается ровно здесь.
#
# ПОРЯДОК: сперва пишем НАМЕРЕНИЕ (закрепление), и лишь потом двигаем файл. Не наоборот: между
# перемещением и записью маркера bin_dest ещё указывал бы на прежнее место, и ближайший
# resolve_dups утащил бы файл обратно. Перенос может не удаться (нет места, битая копия) — тогда
# намерение остаётся записанным, а bin_path честно продолжает запускать то, что реально лежит:
# «где лежит» и «где должно лежать» у нас разные вопросы с самого начала.
# Имена локальных — СВОИ (_p*): в busybox нет `local`, а по пути отсюда лежит
# cmd_mount_ensure, под которым функции читают /proc/mounts в `while read -r _d _m _t _rest`.
# Сегодня все они вызываются под $( ) и ничего не затирают, но направление, лежащее в
# общем `_t`, однажды подменилось бы типом чужой ФС — и «на роутер» стало бы «на накопитель».
cmd_place() {
    _pn="$1"; _pt="$2"
    if [ -z "$_pn" ] || [ -z "$_pt" ]; then echo "usage: $0 place <имя> router|store" >&2; return 2; fi
    case "$_pt" in router|store) ;; *) echo "куда: router или store" >&2; return 2 ;; esac
    if ! store_movable "$_pn"; then
        echo "«$_pn» резидентен по замыслу проекта, на накопитель не селится (можно: $STORE_MOVABLE)" >&2
        return 2
    fi
    # Хранилище поднимаем, но его отсутствие НЕ повод отказать: закрепление — намерение, его
    # законно записать и при выдернутой флешке. Сработает при следующем включении.
    if ! store_ready; then cmd_mount_ensure >/dev/null 2>&1; fi

    if [ "$_pt" = router ]; then
        # Зависимости едут ВМЕСТЕ. Закрепить xray без hev значит закрепить неработающее: hev —
        # общая несущая tun2socks, и без флешки альт всё равно не поднимется.
        # Набор = сам бинарь + ВСЕ его зависимости, БЕЗ фильтра «уже закреплён». Фильтр был
        # ошибкой: зависимость, закреплённую прошлым прогоном, у которого не удался перенос,
        # он выкидывал из набора — и она навсегда оставалась в хранилище при закреплённом альте,
        # то есть ровно в том состоянии, от которого зависимость и защищает. Повторное
        # закрепление безвредно: keep_add сам пропускает то, что уже в списке.
        _pset="$_pn $(bin_deps "$_pn")"
        # Гард места — ЦЕЛИКОМ и ДО первого движения: вернуть половину набора и упереться в
        # ENOSPC хуже, чем не начинать (часть на /data, часть на флешке, места нет ни на что).
        if store_ready && ! fits_router "$_pn"; then
            echo "не влезет: вернуть надо $(mb "$(need_router_b "$_pn")") МБ, свободно $(mb "$(df_free_b "$ENODIA_DIR")") МБ при резерве $(mb "$DATA_RESERVE_B") МБ." >&2
            echo "Снимите лишние компоненты в «Компонентах» или оставьте этот бинарь на накопителе." >&2
            return 1
        fi
        if ! keep_add $_pset; then echo "не смог записать закрепление" >&2; return 1; fi
        printf 'Закреплено за роутером:'
        for _px in $_pset; do printf ' %s' "$_px"; done
        echo
        _pfail=0
        if store_ready; then
            for _px in $_pset; do
                _cp_sk=$(bin_dir_key "$BIN_DIR" "$_px")
                if [ -n "$_cp_sk" ]; then
                    if ! move_verified "$BIN_DIR/$_cp_sk" "$ENODIA_BIN/$_cp_sk" "$_cp_sk"; then _pfail=$((_pfail+1)); fi
                fi
            done
        fi
        if [ "$_pfail" -gt 0 ]; then
            echo "Часть файлов осталась в хранилище — закрепление записано, но запускается пока копия оттуда." >&2
            return 1
        fi
        if ! store_ready; then
            echo "Накопителя сейчас нет — переносить нечего, закрепление учтётся при его включении."
        fi
    else
        # Отпускаем — но не из-под тех, кто на нём держится: иначе закреплённый xray остался бы
        # на роутере без hev, то есть закреплённым и неработающим.
        _pblk=
        for _px in $STORE_MOVABLE; do
            if [ "$_px" = "$_pn" ]; then continue; fi
            if ! bin_pinned "$_px"; then continue; fi
            case " $(bin_deps "$_px") " in *" $_pn "*) _pblk="$_pblk $_px" ;; esac
        done
        if [ -n "$_pblk" ]; then
            echo "«$_pn» держат закреплённые:$_pblk — сперва отпустите их" >&2
            return 1
        fi
        if ! keep_del "$_pn"; then echo "не смог снять закрепление" >&2; return 1; fi
        # Говорим ровно то, что произошло. «Отпущен на накопитель» при выдернутой флешке — ложь:
        # файл никуда не уехал, и человек уходит в уверенности, что место освободилось.
        _cp_ek=$(bin_dir_key "$ENODIA_BIN" "$_pn")
        if store_ready && [ -n "$_cp_ek" ]; then
            if ! move_verified "$ENODIA_BIN/$_cp_ek" "$BIN_DIR/$_cp_ek" "$_cp_ek"; then
                echo "Перенести не вышло — файл пока остаётся на роутере." >&2
                return 1
            fi
            echo "Отпущен на накопитель: $_pn"
        elif store_ready; then
            echo "Закрепление снято: $_pn (на роутере такого файла нет — переносить нечего)"
        else
            echo "Закрепление снято: $_pn. Накопителя сейчас нет — файл уедет на него, когда он появится."
        fi
    fi
    seen_note
    if [ "$_pt" = router ]; then free_line drive; else free_line; fi
    return 0
}

cmd_status() {
    if store_ready; then
        _store=$(store_root)
        _mp=$(store_mp "$_store")
        echo "Внешний накопитель: ВКЛЮЧЁН"
        echo "  хранилище: $_store"
        echo "  ФС: $(fs_of_mount "$_mp" || echo '?'), свободно $(mb "$(df_free_b "$_store")") МБ из $(mb "$(df_total_b "$_store")")"
        echo "  занимаем: $(mb "$(du_b "$_store")") МБ (остальное занятое на накопителе — не наше)"
    elif store_ro; then
        _store=$(store_ro_root)
        _mp=$(store_mp "$_store")
        echo "Внешний накопитель: ТОЛЬКО ЧТЕНИЕ (ядро перемонтировало том ro)"
        echo "  хранилище: $_store"
        echo "  ФС: $(fs_of_mount "$_mp" || echo '?'), свободно $(mb "$(df_free_b "$_store")") МБ из $(mb "$(df_total_b "$_store")")"
    elif [ -f "$STORE_MARK" ]; then
        echo "Внешний накопитель: ВКЛЮЧЁН, но НЕДОСТУПЕН (маркер есть, хранилища нет)"
        echo "  ожидался: $(cat "$STORE_MARK" 2>/dev/null)"
        if seen_read; then echo "  лежало на нём: ${SEEN_NAMES:-ничего нашего}"; else echo "  что лежало на нём — неизвестно (снимка нет)"; fi
        echo "  бинари ищутся на флеше роутера; транспорт, чей бинарь уехал, считается неустановленным."
        echo "  потерян насовсем — забыть его: usb-offload.sh forget"
    else
        echo "Внешний накопитель: выключен (всё на флеше роутера)"
    fi
    echo "  $(our_mp): свободно $(mb "$(df_free_b "$ENODIA_DIR")") МБ из $(mb "$(df_total_b "$ENODIA_DIR")") МБ"
    echo "Тяжёлые бинари:"
    for _b in $STORE_MOVABLE; do
        _w=$(bin_where "$_b")
        # НОСИТЕЛЬ ВАЖНЕЕ КАТАЛОГА. `bin_where` отвечает «в резидентном ли он каталоге», а в
        # раскладке `full` резидентный каталог САМ на накопителе — и строка печатала «роутер»
        # про файл на флешке. Тот же вопрос и тот же ответ, что в dump.sh и в json панели.
        if [ -n "$_w" ] && bin_on_store "$_b"; then _w=store; fi
        if bin_pinned "$_b"; then _p='  <- закреплён за роутером'; else _p=''; fi
        case "$_w" in
            store)  printf '  %-12s накопитель  %s МБ%s\n' "$_b" "$(mb "$(size_b "$(bin_file "$_b")")")" "$_p" ;;
            router) printf '  %-12s роутер      %s МБ%s\n' "$_b" "$(mb "$(size_b "$(bin_file "$_b")")")" "$_p" ;;
            *)      printf '  %-12s не установлен%s\n' "$_b" "$_p" ;;
        esac
    done
}

# json — ЕДИНЫЙ срез для панели (Ф3). Второй копии «что где лежит» во фронте быть не должно.
store_kind_json() {
    if [ -z "$1" ]; then
        printf '"kind":"","removable":false'
    elif [ "$1" = "$INTERNAL_STORE_DEV" ] || internal_store_path "$1"; then
        printf '"kind":"internal","removable":false'
    else
        printf '"kind":"external","removable":true'
    fi
}

# Paths are data. Preserve spaces and terminal-looking sequences in their names.
store_json_string() { printf '%s' "$1" | jtxt 4096; }

cmd_json() {
    [ -f "$ENODIA_DIR/json-lib.sh" ] || return 1
    . "$ENODIA_DIR/json-lib.sh"
    _store=$(store_root)
    _jro=false
    _show=$_store
    if store_ro; then _jro=true; _show=$(store_ro_root); fi
    _recorded=
    if [ -f "$STORE_MARK" ]; then read -r _recorded < "$STORE_MARK" || :; fi
    _mp=$(store_mp "$_show")
    # РЕЖИМ РАСКЛАДКИ — у бутстрапа (он владелец ответа «где сейчас код»). Не ответил (бутстрап
    # не собран: установка старее фичи либо `boot.sh sync` не прошёл) — отдаём ПУСТО, а не
    # «data». Разница видна на кнопке: при `data` панель предложила бы «перенести всё на
    # накопитель», а движок отказал бы («бутстрап не собран») уже в фоне — то есть человек
    # нажимал бы кнопку, которая молчит. Пусто ⇒ раздел выбора раскладки не рисуется вовсе.
    # Когда full-накопитель ушёл в ro на лету, boot.sh paths отдаёт mode=none (rw-проба не проходит),
    # но мы сами исполняемся с него — честно отдаём full, чтобы разбивка места называла тот том.
    _jm=
    if mode_load 2>/dev/null; then _jm="$M_MODE"; fi
    if [ "$_jro" = true ] && [ "$_jm" = none ] && [ "$ENODIA_DIR" = "$_show/enodia" ]; then _jm=full; fi
    # Переключение идёт прямо сейчас — фронт обязан знать: кнопки на это время гасятся, а
    # «панель исчезла» получает объяснение. Ответ — у владельца (daemon-lib.sh::store_mode_alive,
    # по живому процессу: pid-файл в /tmp переживает убитый движок, и кнопка залипла бы до ребута).
    _jb=false
    store_mode_alive && _jb=true
    if [ "$_jro" = true ]; then _jdev=$(store_device "$_show" ro); else _jdev=$(store_device "$_store"); fi
    printf '{"mode":"%s","switching":%s,%s,' "$_jm" "$_jb" "$(store_kind_json "${_recorded:-$_show}")"
    # store_used_b — НАШЕ на накопителе (du хранилища). Занятое ВСЕГО панель берёт как
    # total−free, чужое = разность: так «разбивка накопителя» сходится с df без обхода чужих
    # файлов. Нет хранилища ⇒ нули, и блок разбивки во фронте просто не рисуется.
    # data_* — это ФЛЕШ РОУТЕРА, и якорь тут ОБЯЗАН быть бутстрапом, а не $ENODIA_DIR:
    # в режиме `full` каталог кода лежит на НАКОПИТЕЛЕ, и оба поля повторяли бы store_*,
    # то есть панель рисовала бы флешку под подписью «флеш роутера». Бутстрап резидентен
    # на /data по определению, а в обычной раскладке это тот же том, что и код.
    # fs_perm — «хранит ли эта ФС права доступа». Считает РОУТЕР (mount-lib.sh::fs_keeps_perms):
    # у фронтов своей таблицы файловых систем нет и быть не должно. Без хранилища отдаём false —
    # это же значение и у неизвестной ФС, а панель в обоих случаях просто не обещает защиты.
    _jfs=$([ -n "$_show" ] && fs_of_mount "$_mp")
    # `state` — ГОТОВОЕ СЛОВО про хранилище (none|ok|ro|lost) от владельца (store-lib.sh::store_state).
    # `on`/`ready`/`ro` рядом остаются: это СЫРЬЁ, и экран хранилища показывает их по отдельности.
    printf '"on":%s,"ready":%s,"ro":%s,"state":"%s","store":"%s","fs":"%s","fs_perm":%s,"store_free_b":%s,"store_total_b":%s,"store_used_b":%s,"data_free_b":%s,"data_total_b":%s' \
        "$([ -f "$STORE_MARK" ] && echo true || echo false)" \
        "$(store_ready && echo true || echo false)" \
        "$_jro" \
        "$(store_state)" \
        "$(store_json_string "$_show")" "$_jfs" \
        "$(fs_keeps_perms "$_jfs" && echo true || echo false)" \
        "$([ -n "$_show" ] && df_free_b "$_show" || echo 0)" \
        "$([ -n "$_show" ] && df_total_b "$_show" || echo 0)" \
        "$([ -n "$_show" ] && du_b "$_show" || echo 0)" \
        "$(df_free_b "$ENODIA_BOOT")" "$(df_total_b "$ENODIA_BOOT")"
    # `seen` — что из наших бинарей лежало в хранилище при последней встрече с ним (снимок seen_note),
    # `seen_known:false` — снимка нет, и «ничего» тут было бы выдумкой. Нужно ровно пропавшему
    # накопителю: панель называет цену «забыть» и «сменить» поимённо, а не «что-то пропадёт».
    # Имена прошли фильтр формы [a-z0-9-] в seen_read — экранировать нечего.
    if seen_read; then printf ',"seen_known":true,"seen":"%s"' "$SEEN_NAMES"
    else printf ',"seen_known":false,"seen":""'; fi
    # `old_place` — наши демоны, до перезапуска работающие с ПРЕЖНЕГО места (разбор у old_place_names): у них «где лежит» уже
    # новое, а место (или сам накопитель) держит удалённый файл. Имена любые наши, не только $STORE_MOVABLE: раскладка `full`
    # увозит и базу AmneziaWG, и HTTPS панели. Форма имён [a-z0-9-] — экранировать нечего.
    printf ',"old_place":"%s","dev":"%s"' "$(old_place_names)" "$_jdev"
    printf ',"bins":['
    _f=1
    for _b in $STORE_MOVABLE; do
        [ "$_f" = 1 ] || printf ','
        _f=0
        # fits_router считает РОУТЕР: своей арифметики места во фронте нет, он лишь рисует отказ.
        # `where` — про КАТАЛОГ (резидентный или хранилище), `on_store` — про ТОМ. В раскладке
        # `full` это РАЗНЫЕ ответы: резидентный каталог САМ уехал на накопитель, и `where` честно
        # печатает «router» про файл, лежащий на флешке. Ярлык в панели отвечает на вопрос «на
        # чём он лежит» — значит спрашивать обязан про том (та же развилка, что у daemon-lib.sh).
        printf '{"name":"%s","where":"%s","on_store":%s,"size_b":%s,"pinned":%s,"deps":"%s","fits_router":%s}' \
            "$_b" "$(bin_where "$_b")" \
            "$(bin_on_store "$_b" && echo true || echo false)" \
            "$(size_b "$(bin_file "$_b")")" \
            "$(bin_pinned "$_b" && echo true || echo false)" \
            "$(bin_deps "$_b")" \
            "$(fits_router "$_b" && echo true || echo false)"
    done
    # Preserve the existing cands field for older panels and wizards.
    _jcands=$(
    _f=1
    # Ёмкость кандидата отдаём, ТОЛЬКО если он уже смонтирован (стоком или нами): монтировать
    # чужую флешку ради красивой цифры в информационном срезе — побочный эффект, а `blkid`,
    # который сказал бы размер без монтирования, на роутере нет. Не смонтирован ⇒ нули, и
    # панель просто не показывает размер — это честнее выдуманного «≈ 32 ГБ».
    cmd_detect | while IFS="$(printf '\t')" read -r _d _t _m _o; do
        [ "$_f" = 1 ] || printf ','
        _f=0
        # `perm` — про ЭТОГО кандидата, а не про действующее хранилище: мастер спрашивает
        # согласие ДО переезда, то есть про накопитель, которого система ещё не касалась.
        # У несмонтированного ФС неизвестна (`?`) ⇒ false — обещать права мы не вправе.
        printf '{"dev":"%s",%s,"fs":"%s","perm":%s,"mnt":"%s","ours":%s,"free_b":%s,"total_b":%s}' \
            "$_d" "$(store_kind_json "$_d")" "$_t" "$(fs_keeps_perms "$_t" && echo true || echo false)" \
            "$(store_json_string "$_m")" "$([ "$_o" = yes ] && echo true || echo false)" \
            "$([ -d "$_m" ] && df_free_b "$_m" || echo 0)" \
            "$([ -d "$_m" ] && df_total_b "$_m" || echo 0)"
    done
    )
    printf '],"cands":[%s],"candidates":[%s]}\n' "$_jcands" "$_jcands"
}

# --- РЕЖИМЫ РАСКЛАДКИ: data | bins | full ------------------------------------------------------
#
# ЧТО ГДЕ ЛЕЖИТ:
#   data — всё на флеше роутера (дефолт: накопителя у большинства нет и не будет);
#   bins — на накопителе только тяжёлые бинари (сегодняшний оффлоад: enable/disable/place);
#   full — на накопителе КОД, НАСТРОЙКИ и бинари, на /data остаётся резидентный бутстрап.
#
# ЗАЧЕМ full, если на BE7000 места хватает: размер /data на ЧУЖИХ роутерах неизвестен (бывает
# 10–15 МБ), плюс «ничего лишнего на роутере» как принцип и место под гео-списки, которые в
# /data не влезают. Решение пользователя 31.08.2026; там же принято, что секреты (ключи awg,
# TOTP, хэш пароля панели, пароль SMTP) на съёмном exFAT — приемлемо: «это домашние устройства».
#
# ПУТИ ФЛЕША СПРАШИВАЕМ У БУТСТРАПА, а не пишем литералами: владелец этого знания ОДИН —
# boot.sh (тот же довод, что у store-lib.sh для имён хранилища). Литерала здесь нет ни одного.
#
# ПЕРЕЕЗД КОНЧАЕТСЯ ПЕРЕЗАПУСКОМ СЕБЯ С ЦЕЛЕВОЙ СТОРОНЫ: сносить каталог, из которого
# исполняешься, — риск, которого можно не брать (тот же приём, что у uninstall.sh purge).
# Cron-таблицу мы только ЧИТАЕМ (гард «строки идут через бутстрап»): пишут её install.sh и
# update-sched.sh, переводит прежние — boot.sh. Отдельной переменной она ради ПРОВЕРЯЕМОСТИ:
# без подменяемого пути ветка гарда не гоняется стендом вовсе (тот же довод, что у списков
# монтирований в mount-lib.sh).
CRON=/etc/crontabs/root
PATHS_TMP=/tmp/enodia-usb-paths.$$
FIND_TMP=/tmp/enodia-usb-files.$$      # список файлов дерева: `for f in $(find …)` рвёт путь с пробелом

# mode_load — спросить бутстрап, где что лежит. Ответ в M_*.
# Через ФАЙЛ, а не через `|`: конвейер в ash крутит цикл в подоболочке, и переменные умерли бы
# вместе с ней. `IFS='='` режет только ПЕРВЫЙ знак равенства — путь со знаком «=» переживёт.
mode_load() {
    M_MODE=; M_DIR=; M_STATE=; M_BIN=; M_STORE=; M_DDIR=; M_DSTATE=; M_DBIN=
    if [ ! -f "$ENODIA_BOOT/boot.sh" ]; then
        echo "нет $ENODIA_BOOT/boot.sh — бутстрап не собран, режимы недоступны (обновите скрипты)" >&2
        return 1
    fi
    sh "$ENODIA_BOOT/boot.sh" paths > "$PATHS_TMP" 2>/dev/null
    while IFS='=' read -r _mk _mv; do
        case "$_mk" in
            mode)       M_MODE="$_mv" ;;
            dir)        M_DIR="$_mv" ;;
            state)      M_STATE="$_mv" ;;
            bin)        M_BIN="$_mv" ;;
            store)      M_STORE="$_mv" ;;
            data_dir)   M_DDIR="$_mv" ;;
            data_state) M_DSTATE="$_mv" ;;
            data_bin)   M_DBIN="$_mv" ;;
        esac
    done < "$PATHS_TMP"
    rm -f "$PATHS_TMP" 2>/dev/null
    [ -n "$M_MODE" ] && [ -n "$M_DDIR" ]
}

# tree_bytes — сколько дерево ЗАНИМАЕТ ПО СОДЕРЖИМОМУ (байты), а не по выделенным блокам.
#
# ЗАМЕРЕНО НА ЖИВОМ BE7000 01.09.2026, и цена ошибки — запертая на накопителе установка. `du`
# считает ВЫДЕЛЕННЫЕ блоки, а на exFAT кластер 128 КБ: 105 наших файлов (в основном по 5–40 КБ)
# дали 16.3 МБ вместо 5.8, и возврат кода на флеш отказал «не хватает места» при 14.1 МБ
# свободных. Обратно человеку было бы не вернуться вовсе — а это единственная дорога назад.
# `du --apparent-size` в busybox НЕТ, поэтому считаем tar'ом: один проход по дереву, оверхед
# заголовков (512 Б на файл + хвостовые блоки) играет в БЕЗОПАСНУЮ сторону — оценка чуть
# завышена. Направление «на накопитель» от этого тоже честнее: на exFAT копия РАЗБУХНЕТ по
# кластерам, но там гигабайты, а на 20-МБ флеше важен каждый мегабайт.
tree_bytes() {      # $1 = каталог
    _tb=$(tar cf - -C "${1%/*}" "${1##*/}" 2>/dev/null | wc -c)
    case "$_tb" in ''|*[!0-9]*) _tb=0 ;; esac
    printf '%s' "$_tb"
}

# copy_tree_verified <откуда> <куда> — копия дерева со СВЕРКОЙ КАЖДОГО ФАЙЛА по md5.
# Почему не «скопировали и ладно»: накопитель монтируется без sync, и оборванная на середине
# копия выглядит как удавшаяся. Сверяем ПОСЛЕ sync и по СОДЕРЖИМОМУ — это единственный честный
# ответ на «доехало ли», а цена (md5 по 4.5 МБ) платится один раз за переезд.
copy_tree_verified() {
    rm -rf "$2" 2>/dev/null
    mkdir -p "$2" 2>/dev/null || { echo "  не создался $2" >&2; return 1; }
    # `cp -rp` на exFAT возвращает ошибку, скопировав ВСЁ (права там не хранятся) ⇒ его код
    # возврата не вердикт: вердикт выносит сверка ниже. Без `-p` повторяем на всякий случай.
    cp -rp "$1/." "$2/" 2>/dev/null || cp -r "$1/." "$2/" 2>/dev/null || true
    sync
    _ctv_n=0; _ctv_bad=0; _ctv_moving=0; _ctv_gone=0
    # СПИСОК — В ФАЙЛ, а не в `$(find …)`: подстановка режет вывод по IFS, и путь с ПРОБЕЛОМ
    # («/mnt/My Flash/enodia-store» — законная точка стокового automount, ради неё же в boot.sh
    # нет ни одного `set -- $строка`) разъехался бы на два несуществующих. Сверка тогда не
    # находит ни одного файла и объявляет удавшуюся копию битой. Не в конвейер `find | while`:
    # цикл ушёл бы в подоболочку вместе со счётчиками, и вердикт был бы всегда «сошлось».
    find "$1" -type f 2>/dev/null > "$FIND_TMP"
    while IFS= read -r _ctv_f || [ -n "$_ctv_f" ]; do
        [ -n "$_ctv_f" ] || continue
        _ctv_r=${_ctv_f#"$1"/}
        _ctv_n=$((_ctv_n+1))
        # ИСЧЕЗ — не то же, что «не сошёлся». Список файлов снят `find`-ом заранее, и за время
        # копирования 232 файлов чужой временный файл (или наш `.new` от соседнего процесса)
        # успевает родиться и умереть. Его отсутствие в копии — ПРАВИЛЬНЫЙ итог, а не порча;
        # без этой ветки повтор ниже трижды не смог бы его скопировать и уронил бы весь переезд.
        if [ ! -e "$_ctv_f" ]; then
            _ctv_gone=$((_ctv_gone+1))
            _ctv_n=$((_ctv_n-1))
            continue
        fi
        if [ "$(md5_of "$_ctv_f")" != "$(md5_of "$2/$_ctv_r")" ]; then
            # The router's check records can change while a panel-triggered move is in progress.
            # Retry against the digest at copy time and distinguish a changing source from a bad copy.
            _ctv_try=0
            while [ "$_ctv_try" -lt 3 ]; do
                _ctv_try=$((_ctv_try+1))
                _ctv_was=$(md5_of "$_ctv_f")
                cp -p "$_ctv_f" "$2/$_ctv_r" 2>/dev/null || cp "$_ctv_f" "$2/$_ctv_r" 2>/dev/null
                sync
                [ "$(md5_of "$2/$_ctv_r")" = "$_ctv_was" ] && break
            done
            if [ "$(md5_of "$2/$_ctv_r")" = "$_ctv_was" ]; then
                :   # копия сошлась с источником на момент копии — файл доехал целым
            elif [ "$(md5_of "$_ctv_f")" != "$_ctv_was" ]; then
                _ctv_moving=$((_ctv_moving+1))
                [ "$_ctv_moving" -le 3 ] && echo "  меняется на ходу, взята последняя версия: $_ctv_r" >&2
            else
                _ctv_bad=$((_ctv_bad+1))
                [ "$_ctv_bad" -le 3 ] && echo "  не сошёлся: $_ctv_r" >&2
            fi
        fi
    done < "$FIND_TMP"
    rm -f "$FIND_TMP" 2>/dev/null
    if [ "$_ctv_n" = 0 ]; then echo "  нечего копировать из $1" >&2; return 1; fi
    if [ "$_ctv_bad" != 0 ]; then echo "  файлов не сошлось: $_ctv_bad из $_ctv_n" >&2; return 1; fi
    # Про движущиеся цели говорим ВСЛУХ, а не молчим: переезд удался, но один-два файла уехали
    # в той версии, какая была в момент копии. Для кэша это норма, а для человека — разница
    # между «всё сошлось» и «сошлось, кроме вот этого».
    if [ "$_ctv_moving" != 0 ]; then echo "  менялись во время копии, взята последняя версия: $_ctv_moving" >&2; fi
    # Исчезнувшие тоже называем: «сверено 231 из 232» без объяснения читается как потеря.
    if [ "$_ctv_gone" != 0 ]; then echo "  исчезли во время копии (временные, копировать нечего): $_ctv_gone" >&2; fi
    echo "  скопировано и сверено файлов: $_ctv_n"
    return 0
}

# swap_in <ступень .new> <боевой путь> — поставить подготовленную копию на место.
# Окно между двумя rename — единственный момент, когда каталога нет вовсе; чинит его БУТСТРАП
# (boot.sh::store_repair), потому что чинить изнутри исчезнувшего каталога некому.
swap_in() {
    if [ -d "$2" ]; then
        rm -rf "$2.old" 2>/dev/null
        mv "$2" "$2.old" 2>/dev/null || { echo "  не отодвинулся прежний $2" >&2; return 1; }
    fi
    if ! mv "$1" "$2" 2>/dev/null; then
        [ -d "$2.old" ] && mv "$2.old" "$2" 2>/dev/null      # вернуть как было
        echo "  не встал на место $2" >&2; return 1
    fi
    sync
    rm -rf "$2.old" 2>/dev/null
    return 0
}

# exec_probe_store — ЗАПУСКАЕТСЯ ли скрипт с этой файловой системы. В режиме `full` с накопителя
# исполняется всё, включая CGI панели, и бит `+x` нужен по-настоящему: на exFAT права даёт
# монтирование (fmask=0000), на ext4-флешке — chmod, а на смонтированной с `noexec` не даст
# ничто. Узнать это можно ТОЛЬКО пробой: «chmod прошёл» на exFAT не значит ничего (там он no-op).
exec_probe_store() {
    _eps="$1/.enodia-exec-probe"
    printf '#!/bin/sh\nexit 0\n' > "$_eps" 2>/dev/null || return 1
    chmod +x "$_eps" 2>/dev/null
    sync
    if [ ! -x "$_eps" ]; then rm -f "$_eps" 2>/dev/null; return 1; fi
    ( "$_eps" >/dev/null 2>&1 )
    _eprc=$?
    rm -f "$_eps" 2>/dev/null
    [ "$_eprc" = 0 ]
}

# bins_carry <откуда> <куда> — перенести бинари ЦЕЛИКОМ, без разбора имён.
#
# ЗАЧЕМ ОТДЕЛЬНО ОТ cmd_enable. Тот уносит на накопитель РОВНО пятерых «тяжёлых»
# (STORE_MOVABLE), а рядом с ними на флеше лежат резидентные СОЗНАТЕЛЬНО — база AmneziaWG,
# panel-tls, прокси шифрованного DNS — и поимённо закреплённые человеком (.bin-keep). В режиме
# `full` резидентного каталога НЕТ ВООБЩЕ: $ENODIA_BIN сам указывает на накопитель, и снос
# каталога на флеше стёр бы их насовсем — второй копии нет нигде, а вернуть их можно только
# закачкой из интернета. Поэтому переезд режима забирает ВЕСЬ каталог, а «кому можно на съёмный
# носитель» решает сам режим, а не белый список.
# Код 1 = хоть один не переехал: следом идёт удаление источника, и «часть потерялась» тут
# недопустима. Пустой источник — законный успех.
bins_carry() {      # $1 = откуда, $2 = куда
    [ -d "$1" ] || return 0
    [ "$1" = "$2" ] && return 0
    mkdir -p "$2" 2>/dev/null
    _bc_n=0; _bc_bad=0
    for _bc_f in "$1"/*; do
        [ -f "$_bc_f" ] || continue          # пустой каталог даёт саму маску — её отсекает -f
        case "${_bc_f##*/}" in *.mvold|*.prev) return 1 ;; *.new) continue ;; esac   # ступень прерванного переезда — не бинарь
        _bc_b=${_bc_f##*/}
        # Copy, sha-verify, probe and sync every remaining pinned image onto USB before commit-store writes .full-store
        # so a power cut before mode-drop-router still boots cleanly from USB; flash source stays until restart.
        if img_capable "${_bc_b%.sqfs}" && [ -f "$1/${_bc_b%.sqfs}.sqfs" ] && [ "$_bc_b" != "${_bc_b%.sqfs}.sqfs" ]; then continue; fi
        if move_verified "$_bc_f" "$2/$_bc_b" "$_bc_b" copy; then _bc_n=$((_bc_n+1)); else _bc_bad=$((_bc_bad+1)); fi
    done
    [ "$_bc_n" != 0 ] && echo "Бинарей перенесено: $_bc_n"
    [ "$_bc_bad" = 0 ]
}

# bins_carry_home <откуда (накопитель)> <куда (флеш роутера)> — ОБРАТНО, но не всех.
# Возвращаем тех, кого политика проекта держит на роутере (не из STORE_MOVABLE) и кого человек
# закрепил поимённо; «тяжёлые» незакреплённые остаются на накопителе — это и есть режим `bins`.
# Для режима `data` остаток заберёт прежний движок (cmd_disable): у него свой гард места и своя
# отчётность, второй копии этой логики не нужно.
bins_carry_home() {
    [ -d "$1" ] || return 0
    [ "$1" = "$2" ] && return 0
    mkdir -p "$2" 2>/dev/null
    _bh_n=0; _bh_bad=0
    for _bh_f in "$1"/*; do
        [ -f "$_bh_f" ] || continue
        case "${_bh_f##*/}" in *.new|*.mvold|*.prev) continue ;; esac   # ступень прерванного переезда — не бинарь
        _bh_b=${_bh_f##*/}
        _bh_name=${_bh_b%.sqfs}
        if img_capable "$_bh_name" && [ -f "$1/$_bh_name.sqfs" ]; then
            [ "$3" != copy ] && [ "$_bh_b" = "$_bh_name.sqfs" ] || continue
        fi
        if store_movable "$_bh_name" && ! bin_pinned "$_bh_name"; then continue; fi
        # «Резидентный» — это про ПРОГРАММЫ, которые политика держит на роутере; файл данных (чужой, положенный руками) на
        # флеш роутера не тащим — он остаётся с накопителем, и это не отказ переезда (is_program).
        { is_program "$_bh_f" || is_sqfs "$_bh_f"; } || continue
        if move_verified "$_bh_f" "$2/$_bh_b" "$_bh_b" "$3"; then _bh_n=$((_bh_n+1)); else _bh_bad=$((_bh_bad+1)); fi
    done
    [ "$_bh_n" != 0 ] && echo "Бинарей возвращено на роутер: $_bh_n"
    [ "$_bh_bad" = 0 ]
}

# ТИХИЙ ОТКАЗ В ФОНЕ — худший исход у кнопки панели. Она честно сказала «переезд запущен», а
# движок упёрся в место, битую копию или чужой лок — и человек видит РОВНО НИЧЕГО: карточка та
# же, тост уже погас, отчёт лежит в /tmp/enodia-store-mode.log, о котором он не знает. Событие
# кладём тем же путём, что и весь проект (notify-event.sh): он и в журнал панели пишет, и письмо
# шлёт, и троттлит. Ключ несёт «fail» ⇒ events.sh покажет его КРАСНЫМ (level_of), а не новостью.
# Троттл 0: смену раскладки жмут руками, спама быть не может по определению.
# Язык писем сорсим ВНУТРИ функции, а не на верхнем уровне: этот файл зовёт cron вербом
# mount-ensure (heal раз в минуту, сторож раз в две), и лишний разбор библиотеки на КАЖДОМ
# тике — плата ни за что у тех, у кого накопителя нет и не будет.
mode_event_fail() {     # $1 = режим, в который не переехали
    [ -f "$ENODIA_DIR/events.sh" ] || return 0
    if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
    if command -v nf_lang >/dev/null 2>&1; then _mef_l=$(nf_lang); else _mef_l=ru; fi
    if [ "$_mef_l" = en ]; then
        sh "$ENODIA_DIR/events.sh" emit store-mode-fail 0 \
            "Storage layout switch failed" \
            "Switching to the «$1» layout did not go through; the layout is unchanged. Details: /tmp/enodia-store-mode.log (it is also in the diagnostics archive)." >/dev/null 2>&1
    else
        sh "$ENODIA_DIR/events.sh" emit store-mode-fail 0 \
            "Смена раскладки не удалась" \
            "Переезд в режим «$1» не прошёл, раскладка осталась прежней. Подробности — /tmp/enodia-store-mode.log (он же лежит в диагностическом архиве)." >/dev/null 2>&1
    fi
    return 0
}

cmd_mode() {        # $1 = пусто (показать) | data | bins | full; $2 = устройство (как у enable)
    mode_load || return 1
    if [ -z "$1" ]; then
        case "$M_MODE" in
            data) echo "Режим: data — всё на флеше роутера" ;;
            bins) echo "Режим: bins — тяжёлые бинари на накопителе, код и настройки на флеше роутера" ;;
            full) echo "Режим: full — код, настройки и бинари на накопителе ($M_STORE)" ;;
            *)    echo "Режим: full, но накопитель НЕ НАЙДЕН — панели нет, поднята заглушка" ;;
        esac
        return 0
    fi
    case "$1" in data|bins|full) ;; *) echo "режим бывает data, bins или full" >&2; return 2 ;; esac
    if [ "$1" = bins ] || [ "$1" = full ]; then
        if [ "$M_MODE" = full ] || store_ready || [ "$1" = "$M_MODE" ]; then
            active_target "$2" "${M_STORE:-$STORE_DIR}" || return 1
        fi
    fi
    [ "$1" = "$M_MODE" ] && { echo "Режим уже $1 — ничего не делаю"; return 0; }
    [ "$M_MODE" = none ] && { echo "накопитель с кодом не найден — сперва верните флешку, потом меняйте режим" >&2; return 1; }
    # Смена раскладки идёт ФОНОМ (CGI и мастер зовут её отвязанно): потолка uhttpd у неё нет, а тик с перебором резервов и прогон heal
    # длятся минуты — ждём дольше синхронной кнопки, иначе «переезд запущен» кончался ложным «не удалось» (ревью ветки, круг 2).
    _mtw=$MOVE_TICK_WAIT; MOVE_TICK_WAIT=$MOVE_MODE_WAIT
    move_hold; _mhr=$?; MOVE_TICK_WAIT=$_mtw
    [ "$_mhr" = 0 ] || { mode_event_fail "$1"; return 1; }
    # СБОРКА СПИСКОВ ИЛИ ГЕО ИДЁТ — её процессы держат ПРЕЖНИЕ пути и после переезда допишут результат на флеш (на BE7000 30.09.2026
    # вырос пустой двойник `enodia-state/lists/…/blob`, в худшем случае туда уезжает и РЕЗУЛЬТАТ). Ждём с локом в руках (новые тики
    # не придут), потолок — MOVE_LISTS_WAIT: гео у больших категорий собирается минутами; не дождались — отказ ДО первого движения.
    _mlw=0
    while lists_work_alive && [ "$_mlw" -lt "$MOVE_LISTS_WAIT" ]; do sleep 1; _mlw=$((_mlw + 1)); done
    if lists_work_alive; then
        move_release
        echo "идёт сборка списков или гео-категорий — раскладку не меняю, повторите, когда она закончится" >&2
        mode_event_fail "$1"; return 1
    fi
    case "$1" in
        full)      mode_to_full "$2" ;;
        data|bins) mode_to_router "$1" "$2" ;;
    esac
    # Успех сюда НЕ ВОЗВРАЩАЕТСЯ: обе ветки кончаются `exec` с целевой стороны, и отчитывается
    # уже она (вербы mode-drop-*). Значит всё, что дошло до этой строки, — отказ ДО первого
    # движения, и о нём надо сказать.
    _cm_rc=$?
    [ "$_cm_rc" = 0 ] || mode_event_fail "$1"
    return "$_cm_rc"
}

mode_to_full() {   # $1 = устройство/точка (как у enable), необязательно
    if [ -f "$M_DIR/masque.sh" ] && sh "$M_DIR/masque.sh" busy; then
        echo 'Идёт настройка WARP · MASQUE. Дождитесь её завершения и повторите.' >&2
        return 1
    fi
    # 0. CRON ОБЯЗАН ИДТИ ЧЕРЕЗ БУТСТРАП. После переезда каталога кода на флеше НЕ БУДЕТ, а
    #    установка, обновлённая из панели, живёт с прежними строками — прямым путём в него
    #    (install.sh на такой роутер не приезжал). Оставь мы их — роутер после ребута поднимется
    #    стоковым: ни heal, ни сторожа, ни панели, которой это чинят. Сперва пробуем перевести
    #    сами (владелец перевода — бутстрап, `boot.sh sync`), и только если не вышло — отказ.
    if grep -q "$M_DDIR/" "$CRON" 2>/dev/null; then
        sh "$ENODIA_BOOT/boot.sh" sync "$M_DIR" "$M_STATE" >/dev/null 2>&1
    fi
    if grep -q "$M_DDIR/" "$CRON" 2>/dev/null; then
        echo "cron всё ещё зовёт код напрямую ($M_DDIR/…) — после переезда роутер не поднимется" >&2
        echo "обновите установку (панель → «Обновление» либо установщик с ПК) и повторите" >&2
        return 1
    fi
    # 1. ПОДГОТОВКА НАКОПИТЕЛЯ И БИНАРЕЙ — прежним движком: у него уже есть и усыновление чужого
    #    хранилища, и выбор диска, и сверка md5, и проба запуска, и уважение к закреплениям.
    #    Своей копии этой логики здесь быть не должно. Заодно это делает `full` надмножеством
    #    `bins`: не вышло ничего дальше — раскладка остаётся рабочей, просто прежней.
    cmd_enable "$1" full || return 1
    store_ready || { echo "хранилище не опознано — режим не меняю" >&2; return 1; }
    _mf_store=$(store_root)
    echo "Переезд кода и настроек на накопитель: $_mf_store"
    # 2. ПРОБА ИСПОЛНЕНИЯ — ДО единого копирования. ФС, которая не отдаёт бит +x, оставила бы
    #    роутер без панели, и вернуть его было бы нечем.
    if ! exec_probe_store "$_mf_store"; then
        echo "с этого накопителя скрипты не запускаются (смонтирован noexec или не хранит права) — режим full невозможен" >&2
        echo "раскладка осталась прежней: бинари на накопителе, код и настройки на флеше (режим bins)" >&2
        return 1
    fi
    # 3. МЕСТО. Оценка по du завышена (UBIFS сжимает) — для гарда это верная сторона ошибки.
    _mf_need=$(( $(tree_bytes "$M_DIR") + $(tree_bytes "$M_STATE") ))
    _mf_free=$(df_free_b "$_mf_store")
    if [ "$_mf_free" -lt "$((_mf_need + 1048576))" ]; then
        echo "на накопителе не хватает места: нужно $(mb "$_mf_need") МБ + запас, свободно $(mb "$_mf_free") МБ" >&2
        return 1
    fi
    for _mf_tree in "$M_DIR" "$M_STATE" "$M_BIN"; do
        mount_tree_clear "$_mf_tree" "$_mf_tree" || return 1
    done
    mount_tree_clear "$_mf_store" "$_mf_store" || return 1
    # 4. КОД и НАСТРОЙКИ — через ступень `.new`, со сверкой каждого файла.
    echo "Копирую код:"
    copy_tree_verified "$M_DIR" "$_mf_store/enodia.new" || { rm -rf "$_mf_store/enodia.new" 2>/dev/null; return 1; }
    echo "Копирую настройки:"
    copy_tree_verified "$M_STATE" "$_mf_store/enodia-state.new" || { rm -rf "$_mf_store/enodia.new" "$_mf_store/enodia-state.new" 2>/dev/null; return 1; }
    swap_in "$_mf_store/enodia-state.new" "$_mf_store/enodia-state" || return 1
    swap_in "$_mf_store/enodia.new" "$_mf_store/enodia" || return 1
    # Права — ПОСЛЕ постановки на место, а не до: swap_in двигает подготовленную ступень, и
    # выставленное на `.new` пережило бы переезд, но не пережило бы падение на полпути.
    # Владелец режимов один — store-lib.sh::harden_tree (там же и замер, из-за которого это есть).
    harden_perms "$_mf_store/enodia" "$_mf_store/enodia-state" "$_mf_store/bin"
    # Stage the resident-only binaries before publishing a complete full layout.
    bins_carry "$M_DBIN" "$_mf_store/bin" || return 1
    sh "$_mf_store/enodia/boot.sh" sync "$_mf_store/enodia" "$_mf_store/enodia-state" >/dev/null 2>&1 &&
        sh "$ENODIA_BOOT/boot.sh" commit-store "$_mf_store" &&
        [ "$(sh "$ENODIA_BOOT/boot.sh" paths | sed -n 's/^store=//p')" = "$_mf_store" ] || {
        echo "бутстрап не подтвердил новое хранилище — копию на роутере сохраняю" >&2; return 1
    }
    # 6. ФИНАЛ — уже С НАКОПИТЕЛЯ.
    echo "Убираю копию с флеша роутера…"
    ENODIA_DIR="$_mf_store/enodia" ENODIA_STATE="$_mf_store/enodia-state" ENODIA_BIN="$_mf_store/bin" ENODIA_MOVE_SW="$ENODIA_MOVE_SW" \
        exec sh "$_mf_store/enodia/usb-offload.sh" mode-drop-router
}

# Внутренний верб (в usage не печатается): снести раскладку на флеше роутера. Зовётся ТОЛЬКО из
# mode_to_full и только после удавшегося обмена — но проверяет это САМ, потому что вызов руками
# уничтожил бы рабочую установку.
cmd_mode_drop_router() {
    # Лок УЖЕ НАШ (PID переезд не менял — `exec` его сохраняет), а ловушка EXIT после exec
    # потеряна: ставим свою, иначе лок останется висеть до следующего захода. То же со switching-локом
    # переноса: владение приехало в ENODIA_MOVE_SW (move_hold), снимаем его здесь.
    set_traps 'usb_unlock_mine; move_finish'
    mode_load || return 1
    # ПРЕДПОСЫЛКУ ПРОВЕРЯЕМ ПО СЕБЕ, а не по вопросу «какой сейчас режим»: режим считается ПО
    # ФАКТУ наличия кода на флеше, а этот код ещё лежит — его мы и собираемся снести. Значит
    # спрашивать надо другое: исполняемся ли мы УЖЕ с накопителя и полна ли там копия.
    [ -n "$M_DDIR" ] || { echo "бутстрап не сказал, где флеш роутера — ничего не трогаю" >&2; return 1; }
    [ "$ENODIA_DIR" != "$M_DDIR" ] || { echo "исполняемся с флеша роутера — сносить его нельзя" >&2; return 1; }
    store_ready || { echo "хранилище недоступно — раскладку на флеше НЕ трогаю" >&2; return 1; }
    [ "$ENODIA_DIR" = "$(store_root)/enodia" ] || { echo "исполняемся не из копии на накопителе ($ENODIA_DIR) — ничего не трогаю" >&2; return 1; }
    # totp.sh — В СПИСКЕ НЕ ЗА КОМПАНИЮ: с 03.09.2026 `web-ui.sh start` без него панель не
    # поднимает вовсе, то есть «копия на накопителе работоспособна» без этого файла НЕ ВЕРНО.
    for _dr in heal.sh web-ui.sh totp.sh transport.sh VERSION store-lib.sh boot.sh; do
        [ -f "$ENODIA_DIR/$_dr" ] || { echo "в копии на накопителе нет $_dr — раскладку на флеше НЕ трогаю" >&2; return 1; }
    done
    [ -d "$ENODIA_STATE" ] || { echo "на накопителе нет копии настроек — раскладку на флеше НЕ трогаю" >&2; return 1; }
    [ "$M_MODE" = full ] && [ "$M_STORE/enodia" = "$ENODIA_DIR" ] || return 1
    for _dr in "$M_DSTATE" "$M_DBIN" "$M_DDIR"; do
        mount_tree_clear "$_dr" "$_dr" || { echo "в $_dr есть отдельное монтирование" >&2; return 1; }
    done
    # ПАНЕЛЬ СЛУЖИТ ИЗ КАТАЛОГА, КОТОРЫЙ МЫ СЕЙЧАС СНЕСЁМ. uhttpd держит docroot ПУТЁМ
    # ($ENODIA_DIR/web), а `web-ui.sh start` при живом pid — no-op: cron её не перезапустит, и
    # снаружи это «панель пропала навсегда» при обещании «поднимется на новом месте». Поэтому
    # гасим ДО удаления и поднимаем ПОСЛЕ — уже с накопителя (ENODIA_DIR у нас уже новый).
    for _dr_ib in $IMG_BINS; do
        [ -f "$M_DBIN/$_dr_ib.sqfs" ] || continue
        # Resolve against both volumes until restart commits. Reuse the verified destination prepared
        # before commit-store via img-keep; revert the boot choice on failure so flash stays visible.
        _dr_s1=$(sha256_of "$M_DBIN/$_dr_ib.sqfs")
        _dr_ok=0
        if [ -f "$M_STORE/bin/$_dr_ib.sqfs" ] && [ -n "$_dr_s1" ] &&
            [ "$_dr_s1" = "$(sha256_of "$M_STORE/bin/$_dr_ib.sqfs")" ]; then
            (export ENODIA_BIN="$M_DBIN"
             ENODIA_IMG_MOVE_SWHELD="${ENODIA_MOVE_SW:-0}" sh "$ENODIA_DIR/packages.sh" img-keep "$_dr_ib" "$M_DBIN/$_dr_ib.sqfs" "$M_STORE/bin/$_dr_ib.sqfs") && _dr_ok=1
        else
            (export ENODIA_BIN="$M_DBIN"
             move_verified "$M_DBIN/$_dr_ib.sqfs" "$M_STORE/bin/$_dr_ib.sqfs" "$_dr_ib.sqfs") && _dr_ok=1
        fi
        if [ "$_dr_ok" != 1 ]; then
            sh "$ENODIA_BOOT/boot.sh" commit-store "" "$M_STORE" || echo "не удалось вернуть прежнюю раскладку" >&2
            return 1
        fi
    done
    [ -f "$ENODIA_DIR/web-ui.sh" ] && sh "$ENODIA_DIR/web-ui.sh" stop >/dev/null 2>&1
    _dr_n=0
    for _dr in "$M_DSTATE" "$M_DBIN" "$M_DDIR"; do
        [ -d "$_dr" ] || continue
        rm -rf "$_dr" 2>/dev/null
        if [ -d "$_dr" ]; then echo "ВНИМАНИЕ: $_dr удалить не вышло (занят?) — уберите руками" >&2; else _dr_n=$((_dr_n+1)); fi
    done
    sync
    if [ -f "$ENODIA_DIR/web-ui.sh" ]; then
        sh "$ENODIA_DIR/web-ui.sh" start >/dev/null 2>&1 \
            || echo "ВНИМАНИЕ: панель не поднялась с накопителя — поднимите вручную: sh $ENODIA_BOOT/boot.sh web-ui.sh start" >&2
    fi
    echo "Готово: режим full. С флеша убрано каталогов: $_dr_n, остался только бутстрап ($ENODIA_BOOT)."
    return 0
}

mode_to_router() {   # $1 = data (забрать и бинари) | bins (бинари оставить на накопителе)
    if [ "$M_MODE" != full ]; then
        # bins <-> data при коде на флеше — это прежние enable/disable, второй реализации им не нужно.
        case "$1" in
            data) cmd_disable; return $? ;;
            bins) cmd_enable "$2"; return $? ;;
        esac
    fi
    echo "Возврат кода на флеш роутера (режим $1)"
    # МЕСТО НА /data — с неснижаемым резервом и ДО первого движения: вернуть половину и упереться
    # в ENOSPC хуже, чем не начинать (то же правило, что у гарда бинарей).
    _mr_need=$(( $(tree_bytes "$M_DIR") + $(tree_bytes "$M_STATE") ))
    _mr_free=$(df_free_b "$M_DDIR")
    if [ "$_mr_free" -lt "$((_mr_need + DATA_RESERVE_B))" ]; then
        echo "на флеше роутера не хватает места: нужно $(mb "$_mr_need") МБ + резерв $(mb "$DATA_RESERVE_B") МБ, свободно $(mb "$_mr_free") МБ" >&2
        echo "освободите место (экран «Компоненты» → снять лишние протоколы) и повторите" >&2
        return 1
    fi
    mount_tree_clear "$M_STORE" "$M_STORE" || return 1
    for _mr_tree in "$M_DDIR" "$M_DSTATE" "$M_DBIN"; do
        mount_tree_clear "$_mr_tree" "$_mr_tree" &&
            mount_tree_clear "$_mr_tree.new" "$_mr_tree.new" &&
            mount_tree_clear "$_mr_tree.old" "$_mr_tree.old" || return 1
    done
    echo "Копирую код:"
    copy_tree_verified "$M_DIR" "$M_DDIR.new" || { rm -rf "$M_DDIR.new" 2>/dev/null; return 1; }
    echo "Копирую настройки:"
    copy_tree_verified "$M_STATE" "$M_DSTATE.new" || { rm -rf "$M_DDIR.new" "$M_DSTATE.new" 2>/dev/null; return 1; }
    swap_in "$M_DSTATE.new" "$M_DSTATE" || return 1
    swap_in "$M_DDIR.new" "$M_DDIR" || return 1
    # …и на ОБРАТНОМ пути тоже: 0777 с exFAT приезжает на флеш роутера, где права настоящие
    # всегда. Чинить только ту сторону, куда едем, значило бы оставить дыру ровно у того, кто
    # накопитель попробовал и передумал.
    harden_perms "$M_DDIR" "$M_DSTATE" "$M_DBIN"
    # Keep both binary copies until the resident launcher has committed the return.
    bins_carry_home "$M_BIN" "$M_DBIN" copy || return 1
    (ENODIA_STATE="$M_DSTATE"; STORE_MARK="$M_DSTATE/.bin-store"; mark_write "$M_STORE") || return 1
    sh "$M_DDIR/boot.sh" sync "$M_DDIR" "$M_DSTATE" >/dev/null 2>&1 &&
        sh "$ENODIA_BOOT/boot.sh" commit-store "" "$M_STORE" &&
        [ "$(sh "$ENODIA_BOOT/boot.sh" paths | sed -n 's/^dir=//p')" = "$M_DDIR" ] || {
        echo "бутстрап не подтвердил возврат — копию на накопителе сохраняю" >&2; return 1
    }
    echo "Убираю копию с накопителя…"
    ENODIA_DIR="$M_DDIR" ENODIA_STATE="$M_DSTATE" ENODIA_BIN="$M_DBIN" ENODIA_MOVE_SW="$ENODIA_MOVE_SW" \
        exec sh "$M_DDIR/usb-offload.sh" mode-drop-store "$1"
}

# Внутренний верб: снести код и настройки с накопителя после возврата на флеш. $1 = целевой режим.
cmd_mode_drop_store() {
    set_traps 'usb_unlock_mine; move_finish'
    mode_load || return 1
    # Зеркально предыдущему вербу: спрашиваем не «какой режим», а «исполняемся ли мы уже с
    # флеша и полна ли там копия». Вызов руками в режиме full упрётся ровно в это.
    [ -n "$M_DDIR" ] || { echo "бутстрап не сказал, где флеш роутера — ничего не трогаю" >&2; return 1; }
    [ "$ENODIA_DIR" = "$M_DDIR" ] || { echo "код не вернулся на флеш — с накопителя ничего не сношу" >&2; return 1; }
    # totp.sh — и здесь тоже: верб ЗЕРКАЛЬНЫЙ предыдущему, а список отстал на одну правку.
    # Без него «копия на флеше полна» — неправда: web-ui.sh start панель не поднимет.
    for _ds in heal.sh web-ui.sh totp.sh transport.sh VERSION store-lib.sh boot.sh; do
        [ -f "$M_DDIR/$_ds" ] || { echo "на флеше нет $_ds — с накопителя ничего не сношу" >&2; return 1; }
    done
    # И ПАРНЫЙ ГАРД на настройки — у зеркального верба он был, у этого нет: «копия полна» без
    # каталога состояния неправда, а верб кончается удалением другой стороны.
    [ -d "$M_DSTATE" ] || { echo "на флеше роутера нет копии настроек — накопитель НЕ трогаю" >&2; return 1; }
    # Панель служит из каталога на накопителе — его мы сейчас снесём (см. разбор в парном
    # вербе). Гасим ДО удаления, поднимаем ПОСЛЕ — уже с флеша.
    if ! store_ready; then cmd_mount_ensure >/dev/null 2>&1; fi
    if store_ready; then
        _ds_s=$(store_root)
        # РЕЗИДЕНТНЫХ ЗАБИРАЕМ ОБРАТНО. В режиме full на накопителе лежали ВСЕ бинари, включая
        # базу AmneziaWG, panel-tls и прокси шифрованного DNS: политика проекта держит их на
        # роутере, а `cmd_disable` знает только пятерых «тяжёлых» и до остальных не дошёл бы
        # никогда — они остались бы на съёмном носителе, то есть панель по HTTPS и VPN умирали
        # бы вместе с ним.
        bins_carry_home "$_ds_s/bin" "$M_DBIN" \
            || return 1
        [ "$1" != data ] || cmd_disable prepare || return 1
        mount_tree_clear "$_ds_s" "$_ds_s/enodia" &&
            mount_tree_clear "$_ds_s" "$_ds_s/enodia-state" || return 1
        [ ! -f "$M_DDIR/web-ui.sh" ] || sh "$M_DDIR/web-ui.sh" stop >/dev/null 2>&1
        rm -rf "$_ds_s/enodia" "$_ds_s/enodia-state" 2>/dev/null
        sync
    else
        echo "ВНИМАНИЕ: накопителя нет — бинари остались на нём. Воткните его и повторите смену режима." >&2; return 1
    fi
    [ "$1" != data ] || disable_finish "$_ds_s" || return 1
    if [ -f "$M_DDIR/web-ui.sh" ]; then
        sh "$M_DDIR/web-ui.sh" start >/dev/null 2>&1 \
            || echo "ВНИМАНИЕ: панель не поднялась с флеша — поднимите вручную: sh $M_DDIR/web-ui.sh start" >&2
    fi
    echo "Готово: режим ${1:-bins}. Код и настройки снова на флеше роутера."
    return 0
}

# ЛОК БЕРЁМ ЗДЕСЬ, а не внутри вербов: cmd_enable сам зовёт cmd_mount_ensure, и лок внутри
# обоих сцепился бы сам с собой. Читающие вербы (detect/status/json) лока не берут вовсе —
# панель опрашивает их часто, а испортить ими нечего.
# Ловушка снимает лок и на СИГНАЛЕ: EXIT в busybox ash по сигналу не срабатывает (инвариант
# проекта — в trap нужны HUP PIPE), а нас зовут из CGI, то есть смерть по сигналу — штатный
# исход. Невозвращённый лок заперт бы движок до ребута: /tmp это ОЗУ, а сам себя лок не снимет
# — только следующий заход, увидев мёртвого держателя.
case "$1" in
    mount-ensure|enable|disable|forget|place|mode)
        # ЧУЖАЯ установка компонентов идёт — уходим сразу (см. PKG_LOCK). Тик молчит, человеку
        # говорим ПОЧЕМУ и куда смотреть: «занят» без причины читается как поломка кнопки.
        if [ -d "$PKG_LOCK" ]; then
            [ "$1" = mount-ensure ] && exit 1
            echo "идёт установка компонентов — дождитесь её окончания (экран «Компоненты») и повторите" >&2
            exit 1
        fi
        # РОУТЕР БЕЗ НАКОПИТЕЛЯ НЕ ПЛАТИТ НИЧЕГО. Инвариант этого файла: «без маркера .bin-store
        # каждый верб — no-op, роутер работает как прежде», а лок стоит mkdir+rm, то есть ДВА
        # форка. Тик сторожа раз в 2 минуты на роутере, где флешки нет и не будет, — плата ни за
        # что (той же меркой install.sh не заводит нам cron-строку). Уходим ДО лока.
        # ...но РЕЖИМ спрашивают и без маркера: «в каком мы режиме» — законный вопрос на
        # роутере без накопителя, и ответ на него «data».
        if [ "$1" = mount-ensure ] && [ ! -f "$STORE_MARK" ]; then
            _uw_twins=0
            for _uw_b in $IMG_BINS; do
                [ -f "$ENODIA_BIN/$_uw_b" ] && [ -f "$ENODIA_BIN/$_uw_b.sqfs" ] && _uw_twins=1
            done
            [ "$_uw_twins" = 1 ] || exit 1
        fi
        [ "$1" = mode ] && [ -z "$2" ] && { cmd_mode; exit $?; }
        # СКОЛЬКО ЖДАТЬ. Кнопке панели — 20 с (перенос 8-МБ xray на медленной флешке измеряется
        # секундами). Тику — НЕМНОГО, но НЕ НОЛЬ: на буте heal.sh и watchdog.sh зовут нас
        # ВПЕРЕМЕШКУ (у сторожа этот вызов стоит ДО boot-grace), и нулевое ожидание означало бы,
        # что heal уходит ни с чем, поднимает несущую БЕЗ хранилища и транспорт, чей бинарь
        # уехал на флешку, считается неустановленным — до следующего тика, то есть 2 минуты
        # фолбэка на пустом месте. 8 с покрывают чужой монтаж (проба ro + umount + монтаж на
        # запись), а копиться ждущие тики не могут: интервал 120 с.
        if [ "$1" = mount-ensure ] && [ -z "$2" ] && mount_standing; then exit 0; fi
        case "$1" in mount-ensure) _uw=8 ;; *) _uw=20 ;; esac
        if ! usb_lock "$_uw"; then
            [ "$1" = mount-ensure ] && exit 1        # молча: перенос идёт, тик повторится через 2 минуты
            echo "накопитель занят другой операцией (идёт перенос) — повторите через минуту" >&2
            exit 1
        fi
        set_traps 'usb_unlock; move_finish'
        if command -v mod_recovery_guard >/dev/null 2>&1; then
            update_ws_take store || exit 1
            mod_recovery_guard || exit 1
            . "$ENODIA_DIR/store-lib.sh"
        fi
            [ "$1" = mount-ensure ] || store_write_guard || exit 1
            # Перенос бинарей закрывает окно от сторожа и heal (move_hold). `mode` берёт его сам — после проверки «режим уже тот»,
        # чтобы пустая смена не ждала тика; `forget` и `mount-ensure` бинарей не двигают.
        case "$1" in enable|disable|place) move_hold || exit 1 ;; esac
        ;;
esac
case "$1" in
    detect)       cmd_detect ;;
    mount-ensure) cmd_mount_ensure "$2" ;;
    enable)       cmd_enable "$2" ;;
    disable)      cmd_disable ;;
    forget)       cmd_forget ;;
    place)        cmd_place "$2" "$3" ;;
    mode)             cmd_mode "$2" "$3" ;;
    # Вторая половина переезда идёт УЖЕ ПОСЛЕ `exec`, и её отказ до cmd_mode не доходит —
    # сообщаем отсюда, иначе «панель исчезла и не вернулась» осталось бы без единой строки.
    mode-drop-router) cmd_mode_drop_router; _drc=$?; [ "$_drc" = 0 ] || mode_event_fail full; exit "$_drc" ;;
    mode-drop-store)  cmd_mode_drop_store "$2"; _drc=$?; [ "$_drc" = 0 ] || mode_event_fail "${2:-bins}"; exit "$_drc" ;;
    status|"")    cmd_status ;;
    json)         cmd_json ;;
    *) echo "usage: $0 detect | mount-ensure | enable [dev|точка] | disable | forget | place <имя> router|store | mode [data|bins|full] | status | json"; exit 2 ;;
esac
