#!/bin/sh
# heal.sh — самовосстановление AmneziaWG + iplist после ребута.
# Запускается из cron каждую минуту; lock-файл в /tmp гарантирует выполнение
# один раз за загрузку. НЕ зависит от re-filter и dnsmasq-обвязки.
#
# Версия 2.0 / май 2026:
#   - Чистит пустые I1..I5 в awg.conf перед запуском awg_setup.sh
#   - Восстанавливает amnezia_for_awg.conf если он пропал
#   - (исторически восстанавливал бинарники из .working.bak; .working.bak ретайрнут
#     июнь 2026 — curl-угроза в awg_setup.sh устранена, восстановление = переустановка с ПК)
#   - Добавляет FORWARD ACCEPT на awg0 (без этого fw3 дропает LAN-трафик)
#   - Кладёт ядро маркировки (mark-core.sh — правила в одном месте)

LOCK=/tmp/enodia-heal.lock
# Отметка «когда последний раз грели доменные правила» — ОБЩАЯ со сторожем (его `domain_warm_sweep`
# по ней троттлится). Владелец файла — `watchdog.sh::DOMWARM_STAMP`; здесь та же форма
# `${VAR:-литерал}`, чтобы переименование у владельца ловилось грепом по имени переменной, а не
# оставляло heal писать в мёртвый путь (ревью 3, 06.09.2026).
DOMWARM_STAMP=${DOMWARM_STAMP:-/tmp/enodia-domwarm.stamp}
SWITCH_LOCK=/tmp/enodia-switching.lock
# МЕТКА «ПРОГОН БЫЛ, НО ВЫШЕЛ ПО switching-ЛОКУ» — читает её сторож (watchdog.sh::HEAL_SKIPPED).
# Он судит «heal после наших пробуждений так и не запускался» по двум согласным признакам (лока
# нет + причина цела), а ранний выход ниже даёт ровно их: лок мы не берём, причину не съедаем.
# «Спросить switching-лок в момент письма» закрывает только случай, когда переключение ИДЁТ
# ПРЯМО СЕЙЧАС; снятый к тому времени лок оставлял совет «проверь строку heal.sh в cron» при
# исправном cron. Флаг, а не отметка времени: снимает его сторож — тем же `rm`, которым снимает
# наш лок, — поэтому «файл есть» значит «после ПОСЛЕДНЕГО пробуждения heal стартовал и ушёл».
HEAL_SKIPPED=/tmp/enodia-heal.skipped
LOG=/tmp/enodia-startup.log
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}   # для ПОДСКАЗОК в письмах: команду человеку даём только через запускатель
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
TABLE=1000

# Каталоги состояния и бинарей заводит установщик, но НЕ он один их видит: до ближайшей
# установки роутер живёт на cron, а `> "$ENODIA_STATE/<имя>"` в НЕСУЩЕСТВУЮЩЕМ каталоге —
# не «пусто», а ошибка записи, то есть тихо потерянный персист. Поэтому heal (он бежит
# раньше всех и чаще всех) держит их наличие сам. Гард `[ -d ]` — БИЛТИН: на роутере без
# происшествий это ноль форков в минуту, mkdir рождается только в аварии.
[ -d "$ENODIA_STATE" ] || { mkdir -p "$ENODIA_STATE" 2>/dev/null; chmod 700 "$ENODIA_STATE" 2>/dev/null; }
[ -d "$ENODIA_BIN" ]   || { mkdir -p "$ENODIA_BIN" 2>/dev/null; chmod 755 "$ENODIA_BIN" 2>/dev/null; }

# Recovery and updates outrank the completed-boot shortcut. Keep unusual locks
# on the full path, where the retry limit and legacy lock handling live.
# The default lease files share the heal lock directory in boot fixtures too.
if [ "$#" -eq 0 ] && [ -f "$LOCK" ] && [ -r "$LOCK" ] && [ ! -e "$LOCK.free-save" ] &&
    [ ! -e "$ENODIA_STATE/.gh-update.recovery" ] && [ ! -e "$ENODIA_STATE/.proto-install.tx" ] &&
    [ ! -e "$ENODIA_BOOT/.mod-recovery" ] && [ ! -e "$ENODIA_BOOT/.mod-recovery.lock" ] &&
    [ ! -e "$ENODIA_BOOT/.bin-parked" ] && [ ! -e "$SWITCH_LOCK" ] &&
    [ ! -e "${ENODIA_UPDATE_WORK_LOCK:-${LOCK%/*}/enodia-update-work.lock}" ] &&
    [ ! -e "${ENODIA_PKG_INST_LOCK:-${LOCK%/*}/enodia-pkg-install.lock}" ]; then
    _hl_extra=
    if { IFS= read -r _hl_done && ! IFS= read -r _hl_extra && [ -z "$_hl_extra" ]; } 2>/dev/null < "$LOCK"; then
        case "$_hl_done" in 'done '?*) exit 0 ;; esac
    fi
fi

# A busy config writer defers only the Save rollback, even after boot is done.
HEAL_FREE_SAVE_RETRY="$LOCK.free-save"
heal_free_save_recover() {
    (
        if ! command -v pid_runs >/dev/null 2>&1 && [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
        [ -f "$ENODIA_DIR/label-lib.sh" ] || exit 1
        . "$ENODIA_DIR/label-lib.sh"
        cfg_row_edit_lock "$$" || exit 1
        trap 'cfg_row_unlock "$$"' EXIT
        lbl_free_save_reap && rm -f "$HEAL_FREE_SAVE_RETRY"
    ) || {
        : > "$HEAL_FREE_SAVE_RETRY"
        echo 'Free server Save recovery incomplete' >> "$LOG"
    }
}
if [ -e "$HEAL_FREE_SAVE_RETRY" ]; then heal_free_save_recover; fi

# Подсистемы ниже зовём `sh ./x.sh` с гардом по НАЛИЧИЮ файла: бут — это единственный проход,
# на котором персист возвращается в ядро, и слетевший бит исполнения у одного файла означал бы
# тихо пропущенную подсистему при зелёном логе. Полный разбор — у plugin_for в transport.sh.

# Общий примитив «внешний IPv4» (ip-lib.sh) для строки «Внешний IP» в boot-письме: IP-литерал,
# DNS-free — на ядре 4.4 hostname api.ipify.org молча пустел. Шим на случай установки без lib.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# Имя LAN-моста (router-lib.sh::lan_if): оба гарда подъёма панели ниже смотрят на ЕГО адрес,
# а `br-lan` — имя моста ИМЕННО BE7000. Нет файла — шим отдаёт прежний литерал байт-в-байт.
if [ -f "$ENODIA_DIR/router-lib.sh" ]; then . "$ENODIA_DIR/router-lib.sh"; fi
command -v lan_if >/dev/null 2>&1 || lan_if() { echo br-lan; }   # lan-lit: шим без router-lib.sh
command -v probe_ext_ip >/dev/null 2>&1 || probe_ext_ip() { curl -s $1 --max-time "${2:-7}" https://api.ipify.org 2>/dev/null; }

if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
# The update's progress for the «Обновление» screen: a replay inside an update says which step runs now (prog-lib.sh owns the
# file; outside a run the panel started — boot, «Включить VPN», a backup import — every writer is a no-op).
if [ -f "$ENODIA_DIR/prog-lib.sh" ]; then . "$ENODIA_DIR/prog-lib.sh"; fi
command -v prog_now >/dev/null 2>&1 || { prog_now() { :; }; prog_sub() { :; }; }
# Возраст отметки времени (clock-lib.sh). Здесь по нему решается «поднялся ли VPN после загрузки»,
# то есть уйдёт ли письмо boot-ok или boot-fail. Часы на буте заведомо КРИВЫЕ (RTC нет, стоковый ntp
# в это окно ещё не прошёл) ⇒ голая разность «now - hs» тут врёт по определению. Шим = прежнее.
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v age_since >/dev/null 2>&1 || age_since() {
    case "$1" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$1" -gt 0 ] && echo $(( $(date +%s) - $1 )) || echo 999999
}

# Язык boot-письма/события — панельный pref lang (деф. ru). Шим на случай установки без файла.
if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
command -v nf_lang >/dev/null 2>&1 || nf_lang() { echo ru; }

# Где лежит бинарь (store-lib.sh) — нужен ОДНОМУ месту: диагностическому срезу `awg show` в конце
# (секция 6). С внешним накопителем awg живёт не в $ENODIA_DIR, и путь оттуда знает только lib.
# Шим — прежний путь байт-в-байт, как у всех остальных потребителей.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }

# ВЕРБ `replay` — переигрыш ПЕРСИСТА ПОДСИСТЕМ без бутового сценария.
#
# ЗАЧЕМ. Порядок восстановления групп/гео/доп-выходов/десинка/«доступа домой» описан РОВНО
# ЗДЕСЬ (секции 5.5–5.14) и больше нигде: `install.sh` поднимает только базу, а
# `vpn-toggle.sh repair` — только семью вырезов. Но heal гейтится бутовым локом (1×/boot), и
# тот, кто отключил VPN и включил обратно БЕЗ РЕБУТА, молча оставался без групп, гео, десинка
# и доп-выходов: настройки на месте, панель показывает их включёнными, а в ядре их нет.
# Замерено на железе 08.08.2026 дважды (панельное «Отключить VPN» и полный цикл
# uninstall deactivate → установка поверх): из 13 наших ipset оставалось 2.
#
# ПОЧЕМУ ВЕРБ, А НЕ КОПИЯ ПОРЯДКА У ВЫЗЫВАЮЩИХ: копия немедленно разъедется с оригиналом —
# порядок здесь не произвольный (mark-core ПОСЛЕ groups/geo, иначе слот-сетов ещё нет; слоты
# ПОСЛЕ mark-core; прогрев доменов ПОСЛЕ подъёма транспорта). Владелец порядка остаётся один.
#
# ЧЕМ replay ОТЛИЧАЕТСЯ от бутового прогона: без бутового лока (иначе он и есть причина), без
# `awg_setup.sh` (тот кончается `firewall reload` = СНОС всех iptables — на живом роутере это
# разрыв связи), без перезаписи туннельного DNS (его уже поставил живой транспорт, а при
# включённом DoH секция 2 вернула бы upstream в туннель), без тяжёлой перекачки iplist и без
# бутового письма «загрузка OK» (роутер не перезагружался — письмо было бы ложью).
REPLAY=0
if [ "${1:-}" = replay ]; then REPLAY=1; fi
# `replay held` — лок смены транспорта держит ВЫЗЫВАТЕЛЬ ЭТОГО ЖЕ действия (`transport.sh switch` под локом, который взял его
# вызыватель: CGI `hold_switch`, `proto-install.sh`, `packages.sh`), и ждать его — ждать самого себя: 15 с и код 3 при каждом
# выборе протокола после деактивации (ревью шага 6d, круг 3). Признак ставит только transport.sh, когда лок не его.
REPLAY_HELD=0; [ "$REPLAY" = 1 ] && [ "${2:-}" = held ] && REPLAY_HELD=1

# Recovery is independent of the once-per-boot replay, and the dead installer
# may still own the switching lock. Take both leases before touching the code.
if [ -f "$ENODIA_STATE/.gh-update.recovery" ] &&
    command -v update_ws_recover >/dev/null 2>&1; then
    (
        [ -f "$ENODIA_DIR/daemon-lib.sh" ] && . "$ENODIA_DIR/daemon-lib.sh"
        update_ws_take code || exit 0
        trap '[ "${DL_HOLD_MINE:-0}" != 1 ] || switch_lock_reap "$$"; update_ws_clean' EXIT
        trap 'exit 1' HUP INT TERM
        pkg_install_alive && exit 0
        switch_hold "$SWITCH_LOCK" 0 || exit 0
        _heal_recovery=
        [ "$REPLAY" != 0 ] || _heal_recovery=boot
        update_ws_recover "$_heal_recovery" || echo "    [!] не удалось завершить восстановление прежнего обновления" >> "$LOG"
    )
fi
# A package replay must still recover a cut update, but only activation may resume suspended work.
[ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || exit 0

# ЛОК ЗДЕСЬ ЗНАЧИТ «heal в ЭТУ загрузку уже отработал», а не «идёт прямо сейчас» — потому он и
# остаётся после успеха. Беда была в том, что УБИТЫЙ прогон оставлял РОВНО ТАКОЙ ЖЕ след: heal,
# срезанный OOM-киллером на буте (176 МБ ОЗУ, awg-go растит кучу — см. карту проекта), выглядел как
# отработавший, и автозапуск оставался мёртвым ДО РЕБУТА при зелёной панели. Различаем по
# СОДЕРЖИМОМУ: «<pid> try<N> <дата>» пока идём, «done <дата>» когда дошли до конца.
#   done…  — отработал, выходим (прежнее поведение)
#   пусто  — лок чужой формы (старая копия скрипта, `touch` руками) ⇒ судим как раньше: выходим
#   pid жив И это правда heal (по cmdline) — прогон идёт ПРЯМО СЕЙЧАС, второму тут делать нечего
#   pid мёртв и «done» не написано — держателя убили: забираем лок и пробуем снова, но НЕ вечно
# Судим о смерти держателя по /proc, а не по возрасту: «нет pid-файла ≠ лок протух» — этой граблёй
# уже платили в менеджере списков.
# ПОТОЛОК ПОПЫТОК ОБЯЗАТЕЛЕН. Разовая смерть (OOM на буте) обязана лечиться, а вот падение
# ДЕТЕРМИНИРОВАННОЕ — нет: cron гонял бы полный бутовый сценарий каждую минуту ВЕЧНО, а в нём
# `awg_setup.sh` с его `firewall reload` (снос ВСЕХ iptables). Три обрыва подряд ⇒ считаем «heal
# в эту загрузку не жилец», пишем это в лок словами (его печатает dump.sh) и ведём себя
# как раньше. Разбудить может человек или сторож — оба снимают лок `rm -f`.
HEAL_TRY=1
if [ "$REPLAY" = 0 ] && [ -e "$LOCK" ]; then
    _hlk=$(cat "$LOCK" 2>/dev/null | tr -d '\r')
    case "$_hlk" in
        done*|'') exit 0 ;;
    esac
    _hlp=${_hlk%% *}
    case "$_hlp" in ''|*[!0-9]*) exit 0 ;; esac          # непонятное содержимое = чужой лок
    if [ -d "/proc/$_hlp" ]; then
        # ПИД МОГ БЫТЬ ПЕРЕИСПОЛЬЗОВАН: «каталог есть» значит лишь «какой-то процесс есть», а
        # ядро раздаёт номера по кругу. Спрашиваем cmdline — тем же приёмом проект гасит СВОЙ
        # инстанс демона, а не первый попавшийся (никаких killall/pidof). Не прочли cmdline ⇒
        # НЕ отнимаем: неизвестность трактуем в пользу прежнего поведения.
        case "$(tr '\000' ' ' 2>/dev/null < "/proc/$_hlp/cmdline")" in
            ''|*heal.sh*) exit 0 ;;
        esac
    fi
    _hlr=${_hlk#* }; _hlr=${_hlr%% *}; _hlr=${_hlr#try}  # «try<N>» из второго поля
    case "$_hlr" in ''|*[!0-9]*) _hlr=1 ;; esac
    if [ "$_hlr" -ge 3 ]; then
        echo "done (три прогона подряд оборвались — heal в эту загрузку остановлен) $(date 2>/dev/null)" > "$LOCK" 2>/dev/null
        exit 0
    fi
    HEAL_TRY=$((_hlr + 1))
    rm -f "$LOCK" 2>/dev/null
fi

# Если прямо сейчас идёт переключение страны через switch-vpn.sh —
# не лезем. Иначе мы можем поднять awg0 с НЕправильным конфигом
# (старый amnezia_for_awg.conf) посреди операции переключения,
# или подсунуть свои iptables-правила пока switch-vpn делает свою
# работу. switch-vpn.sh ставит этот лок при старте и снимает в конце.
if [ -e "$SWITCH_LOCK" ]; then
    # Метку ставит ТОЛЬКО бутовый прогон: сторож считает пробуждения ИМЕННО его (cron), а `replay`
    # зовут панель, установщик и vpn-toggle — его уход под чужим локом о cron-строке не
    # свидетельствует и заглушил бы верный совет ровно там, где cron и правда снесён (ревью 1).
    if [ "$REPLAY" = 0 ]; then
        : > "$HEAL_SKIPPED" 2>/dev/null || true
        exit 0
    fi
    # У REPLAY ОТВЕТ СВОЙ, И «0» ТУТ БЫЛА ЛОЖЬ. Переигрыш зовут `install.sh` (установка поверх),
    # `vpn-toggle on` (тумблер панели) и человек руками — и все они после нашего молчаливого
    # `exit 0` рапортовали «персист переигран», хотя не вернулось НИЧЕГО: ни групп, ни гео, ни
    # списков, ни десинка, ни доп-выходов. Ждём коротко (типовой держатель лока — `switch` с его
    # ожиданием рукопожатия), а не дождавшись — ГОВОРИМ ЭТО ВСЛУХ и уходим отдельным кодом 3.
    # Срок короткий НАМЕРЕННО: нас зовут из CGI, у uhttpd свой потолок на скрипт, и «панель
    # молчит минуту» — ответ хуже, чем «занято, повтори». Держателя по локу не опознать (файл
    # пустой, владельцев пятеро), поэтому ждём по ЧАСАМ, а не по жизни процесса.
    _rw=0
    while [ "$REPLAY_HELD" = 0 ] && [ -e "$SWITCH_LOCK" ] && [ "$_rw" -lt 15 ]; do sleep 1; _rw=$((_rw + 1)); done
    if [ "$REPLAY_HELD" = 0 ] && [ -e "$SWITCH_LOCK" ]; then
        echo "Переигрыш НЕ выполнен: идёт смена транспорта/сервера (занят $SWITCH_LOCK). Персист подсистем не тронут — повторите, когда операция закончится."
        echo "===== heal.sh replay $(date 2>/dev/null): отказ, занят $SWITCH_LOCK =====" >> "$LOG" 2>/dev/null
        exit 3
    fi
fi

# ПЕРЕИГРЫШ — ТОЖЕ «КТО-ТО ВЕДЁТ НЕСУЩУЮ»: он поднимает несущую, выходы и маркировку, а бутового лока не пишет. Без отметки
# доводчик «Отключить VPN» (vpn-toggle.sh off-settle) и перенос бинарей (usb-offload.sh move_hold) его не видели (ревью ветки, круг 2).
# Спрашивает daemon-lib.sh::heal_alive — по пиду и cmdline; снимаем только СВОЮ отметку (второй переигрыш мог её переписать).
REPLAY_PID=/tmp/enodia-heal-replay.pid
if [ "$REPLAY" = 1 ]; then
    echo $$ > "$REPLAY_PID" 2>/dev/null
    trap '[ "$(cat "$REPLAY_PID" 2>/dev/null)" = "$$" ] && rm -f "$REPLAY_PID" 2>/dev/null' EXIT
    trap 'exit 1' HUP INT TERM
fi

if [ "$REPLAY" = 0 ]; then
    # ЛОК БЕРЁМ ДО ОЖИДАНИЯ СЕТИ И АТОМАРНО. Раньше он ставился ПОСЛЕ тридцатисекундного ожидания,
    # а проверка выше — обычный `[ -e ]`: cron-тик, попавший в это окно (а на буте тики идут каждую
    # минуту), проверку проходил и запускал ВТОРОЙ heal параллельно первому — оба чинили одни и те
    # же правила и оба звали awg_setup.sh с его `firewall reload`. `set -C` даёт O_EXCL: «проверил
    # и создал» ОДНИМ системным вызовом, без окна между ними.
    # ФОРМА — ФАЙЛ, а не mkdir-каталог, хотя каталог «атомарнее по учебнику»: этот лок снимают
    # ЧУЖИЕ руки — `rm -f` у сторожа (три ветки) и человек по подсказке из vpn-toggle. Каталог им
    # не удалить, и цена «правильной» формы была бы мёртвый автозапуск до ребута.
    # Содержимое (pid + номер попытки + время) — это и есть механизм различения «идёт / отработал /
    # убит», а заодно разбор: `dump.sh` печатает непустые локи, и «кто держит» раньше
    # приходилось угадывать.
    ( set -C; echo "$$ try$HEAL_TRY $(date 2>/dev/null)" > "$LOCK" ) 2>/dev/null || exit 0
    # A switch can claim its lock after our first check. Publish our claim
    # first, then yield before either path can start changing the carrier.
    if [ -e "$SWITCH_LOCK" ]; then
        : > "$HEAL_SKIPPED" 2>/dev/null || :
        rm -f "$LOCK"
        exit 0
    fi
    # TRAP тут НЕ помощник, и это ЗАМЕРЕНО на роутере 23.08.2026: ash откладывает обработчик до
    # конца текущей команды (в `sleep 5` он ждёт её целиком), а OOM-киллер бьёт SIGKILL, которого
    # не поймать вовсе. Поэтому «прогон умер» распознаём НЕ ловушкой, а содержимым лока — см.
    # разбор у проверки выше; последняя строка файла пишет сюда «done».

    # The switch owner defers orphan recovery while prerequisites start.
    if [ -f "$ENODIA_DIR/selection-journal.sh" ]; then
        sh "$ENODIA_DIR/transport.sh" select-boot start
    fi

    # Ждём поднятия сети (до 30 сек)
    i=0
    while [ $i -lt 6 ]; do
        ip route get 1.1.1.1 >/dev/null 2>&1 && break
        sleep 5; i=$((i+1))
    done

    : > "$LOG"
else
    # Лог НЕ обнуляем: бутовый прогон — единственный след того, как поднялся роутер, и
    # затирать его ручным переигрышем нельзя. fd 3 — исходный stdout: всё остальное уедет
    # в лог, а вызывающему (панель, vpn-toggle, установщик) нужна одна честная строка.
    exec 3>&1
fi
exec >>"$LOG" 2>&1
if [ "$REPLAY" = 1 ]; then
    echo "===== heal.sh replay $(date) ====="
else
    echo "===== heal.sh $(date) ====="
fi

cd "$ENODIA_DIR" || exit 1

if [ -f ./gh-update.sh ]; then
    sh ./gh-update.sh fetch-reap 3>&- || echo "    [!] не удалось снять правило прямой загрузки с GitHub"
fi

# --- ГЛОБАЛЬНОЕ ВЫКЛЮЧЕНИЕ VPN — это СОСТОЯНИЕ, а не разовое действие -------------------------
# `vpn-toggle.sh off` снимает правила из ЯДРА, то есть из ОЗУ, — и до появления флага ребут
# возвращал всё обратно: heal переигрывал маркировку и поднимал несущую, а лестница сторожа
# воскрешала даже zapret. Человек читал это как «выключение не работает», и был прав: он
# выключал VPN, а не «до ближайшей перезагрузки». Флаг живёт на /data (переживает и ребут, и
# обновление кода), снимает его только `vpn-toggle.sh on`.
# Гасит РОВНО ТО ЖЕ, что и «транспорта нет вовсе»: разводку доменных сетов, ядро маркировки,
# вырезы «мимо VPN», подъём несущей и бутовый вердикт. Всё прочее (панель, накопитель,
# закреплённые адреса, группы, гео, «доступ домой», DoH) на буте нужно ровно так же —
# выключен VPN, а не роутер. Тот же флаг читает сторож: без этого его лестница подняла бы
# несущую обратно через две минуты.
# ПЕРЕЧИТЫВАЕМ НА КАЖДОМ ШАГЕ, а не один раз на старте: бутовый прогон идёт минуту-две (сеть, часы, списки), и «Отключить VPN»,
# нажатое посреди него, обязано остановить и оставшиеся шаги, и бутовое письмо «VPN не поднялся» (ревью ветки, круг 2). Раз
# выключили — до конца прогона выключено: «Включить VPN» поднимет всё своим путём.
vpn_off=0
vpn_off_now() { [ -f "$ENODIA_STATE/.vpn-off" ] && vpn_off=1; [ "$vpn_off" = 1 ]; }
vpn_off_now
skip_vpn() { [ "$active_t" = none ] || vpn_off_now; }
why_skip() { if [ "$vpn_off" = 1 ]; then echo "VPN выключен"; else echo "транспорт не настроен"; fi; }

# 0a. ВНЕШНИЙ НАКОПИТЕЛЬ — ДО подъёма чего бы то ни было. /mnt = ramfs, а стоковый automount
# (hotplug.d/block) отрабатывает по своему таймингу, асинхронно нашему cron: не смонтируем сами —
# bin_path отдаст резидентный путь, которого нет, и транспорт честно окажется «не готов»
# (fail-open вместо несущей). Роутер БЕЗ накопителя (основной сценарий) не платит ничего: нет
# маркера .bin-store — usb-offload.sh выходит первой строкой. Ошибка нефатальна: без накопителя
# загрузка обязана идти как всегда, поэтому дальше heal работает по резидентным путям.
# The mount owner's duplicate resolution can execute a binary. Purge the
# visible paths first; the mount owner checks a late USB before admitting it.
if [ "$REPLAY" = 0 ] && [ -f "$ENODIA_DIR/gh-update.sh" ]; then
    sh "$ENODIA_DIR/gh-update.sh" bin-purge || :
fi
[ -f "$ENODIA_DIR/usb-offload.sh" ] && sh "$ENODIA_DIR/usb-offload.sh" mount-ensure boot
# Re-read store-lib after mount-ensure so BIN_DIR reflects a just-mounted drive, then mount
# all squashfs-xz binary images early before transport readiness and carrier raise (D5).
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
if [ "$REPLAY" = 0 ] && [ -f "$ENODIA_STATE/.proto-install.reimage" ] && [ -f "$ENODIA_DIR/packages.sh" ]; then
    sh "$ENODIA_DIR/packages.sh" reimage-recover "$$" 3>&- || echo "    [!] восстановление компонента продолжится после загрузки"
fi
if command -v img_mount_all >/dev/null 2>&1; then img_mount_all; fi

# Roll back a cut Free Save even if Subscriptions was removed since the cut.
if [ -e "$ENODIA_STATE/.free-save" ] || [ -e "$ENODIA_STATE/.free-save.publish" ] || [ -e "$ENODIA_STATE/.free-save.enodia-new" ]; then
    heal_free_save_recover
fi

# Inspect interrupted selection before even a warm AWG carrier can start.
_selection_phase=
if [ "$REPLAY" = 0 ]; then _selection_phase=files; fi
if [ -f "$ENODIA_DIR/selection-journal.sh" ]; then
    _selection_scope=$(ENODIA_GEO_REPLAY=1 sh "$ENODIA_DIR/transport.sh" select-recover "$_selection_phase") ||
        echo 'Server selection recovery incomplete' >&2
fi

# АКТИВНЫЙ ТРАНСПОРТ читаем В САМОМ НАЧАЛЕ (флаг переживает ребут; нет файла => awg). Раньше он
# читался только перед секцией 5.6, а секция 2 БЕЗУСЛОВНО прописывала dnsmasq ТУННЕЛЬНЫЙ DNS из
# awg.conf — даже когда несёт xray/hy2/byedpi/zapret. Цена: на буте альт-установки резолвер весь
# отрезок 2→5.6 смотрел в мёртвый туннель (а на установке БЕЗ awg.conf — в фолбэк 172.29.172.254,
# которого не существует нигде), и если несущая не поднималась, DNS так и оставался мёртвым —
# полный SPOF вместо честного «идём напрямую». Теперь туннельный DNS ставит ВЛАДЕЛЕЦ: awg-ветка
# здесь, у прочих — DNS-сеттер их плагина в секции 5.6.
active_t=none
active_t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
# Пусто = ЛИБО роутер, установленный до появления флага (несущая там awg — историческое
# поведение, ломать нельзя), ЛИБО установка «только панель», где транспорта нет вовсе. Отличает
# их наличие awg.conf, и владелец этого ответа один — оркестратор (transport.sh configured);
# код 2 = старая копия скрипта, тогда как раньше. active_t=none гасит РОВНО ЧЕТЫРЕ шага ниже —
# те, что кладут наши правила в ядро или поднимают несущую: разводку доменных сетов (2b, и то
# лишь когда правил нет вовсе), ядро маркировки (5), вырезы «мимо VPN» (5.5) и подъём несущей
# (5.6), плюс бутовый вердикт/письмо. Всё прочее (панель, накопитель, закреплённые адреса,
# группы, гео, «доступ домой», DoH, прогрев доменов) на буте нужно ровно так же.
if [ -z "$active_t" ]; then
    active_t=awg                                   # исторический фолбэк: роутер старше флага
    if [ -f "$ENODIA_DIR/transport.sh" ]; then
        sh "$ENODIA_DIR/transport.sh" configured >/dev/null 2>&1
        [ "$?" = 1 ] && active_t=none
    fi
fi

# Resolve encrypted DNS paths only after the purge and mount. A removed USB
# copy may have hidden a compatible flash binary when heal first started.
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_enabled >/dev/null 2>&1 || doh_enabled() { return 1; }
command -v doh_want >/dev/null 2>&1 || doh_want() { return 1; }   # старая lib без авто-режима

# 0a+. …и ВТОРОЙ вопрос про транспорт, которого прежде не задавали вовсе: а ПОДНИМЕТСЯ ли он на
# ЭТОМ роутере. `configured` выше судит по НАМЕРЕНИЮ, а намерение приезжает и ИЗ БЭКАПА ЧУЖОГО
# роутера: замерено на AX3600 16.08.2026 — импорт архива с BE7000 вернул `.transport=awg` и
# `awg.conf`, бинарей AmneziaWG тут не было НИ РАЗУ. Heal каждую минуту (сторож снимал ему лок)
# гонял полный бутовый сценарий ради несущей, которой неоткуда взяться, а вердикт слал письмо
# «после загрузки VPN НЕ поднялся» — то же по классу враньё, ради которого заведён active_t=none.
# Владелец ответа один — оркестратор (`transport.sh ready`); код 2 = старая копия скрипта ⇒ ведём
# себя как раньше. Гасит РОВНО ДВА шага: подъём несущей (5.6) и бутовый вердикт/письмо. Маркировку
# и вырезы оставляем: они переживают ребут как персист человека, а без несущей table 1000 пуста =
# честный fail-open, и в ту же минуту, когда компонент поставят, всё уже разведено.
# МЕСТО НЕ ПРОИЗВОЛЬНО — строго ПОСЛЕ 0a: «есть ли бинарь» отвечает store-lib (`bin_path`), а он
# на роутере с накопителем смотрит в /mnt, который ДО mount-ensure ещё не смонтирован. Спроси мы
# раньше — на таком роутере heal сам объявил бы транспорт неподъёмным на весь бут.
active_ready=1
if [ "$active_t" != none ] && [ -f "$ENODIA_DIR/transport.sh" ]; then
    sh "$ENODIA_DIR/transport.sh" ready "$active_t" >/dev/null 2>&1
    [ "$?" = 1 ] && active_ready=0
fi
# Тот же вопрос про САМ AmneziaWG — отдельно от активного транспорта: awg0 поднимается и как
# ТЁПЛЫЙ РЕЗЕРВ при активном xray, а секция 0+1 гейтилась одним `awg.conf`. Без бинарей
# `awg_setup.sh` честно падает (exit 1), но до того heal успевает снести живой awg0 (`ip link del`)
# и переписать конфиги — и на роутере с импортированным намерением это повторялось КАЖДУЮ минуту.
awg_ready=1
if [ -f "$ENODIA_DIR/transport.sh" ]; then
    sh "$ENODIA_DIR/transport.sh" ready awg >/dev/null 2>&1
    [ "$?" = 1 ] && awg_ready=0
fi

# 0b. ВЕБ-ПАНЕЛЬ — КАК МОЖНО РАНЬШЕ, а не в конце (жалоба тестера 14.08.2026: «после ребута
# панель отваливается, помогает перезапуск с ПК»). Подъём панели стоял шагом 5.17, ПОСЛЕ всего:
# несущей, списков, гео, слотов, прогрева доменов. На здоровом роутере это 49 с от буты (замер
# BE7000: старт uhttpd на 49-й секунде) — почти незаметно. Но каждый из этих шагов ходит в СЕТЬ, и
# ровно когда с сетью беда, они и тянутся минутами: подъём несущей ПО ИМЕНИ — до шести ожиданий
# резолва, закачки списков и гео — свои таймауты. То есть панель приходила тем позже, чем сильнее
# она была нужна: это ЕДИНСТВЕННЫЙ инструмент, которым человек видит, что пошло не так, и меняет
# сервер. Панель ни от чего в этом списке не зависит (свой uhttpd, статика + CGI по файлам
# состояния), поэтому её место — здесь.
# 0a+. ЧАСЫ — РАНЬШЕ ВСЕГО, ЧТО ПИШЕТ ОТМЕТКИ. RTC нет; на буте сток ставит время по mtime файла
# (= прошлый бут, дни назад), а сервер AWG отбрасывает рукопожатие с отметкой старее последней
# виденной — молча, как повтор. Замер 05.09.2026: три минуты «handshake 999999с» при живом
# сервере, сторож ушёл на резерв; после `date -s` тот же сервер ответил за 5 с. Стоковый ntp
# бессилен: пул по именам, а DNS у нас в это окно заперт в ещё не вставшую несущую. Источник —
# HTTP-дата двух согласных IP-литералов МИМО туннеля; владелец — clock-lib.sh (clock_boot_sync:
# отметка 1×/boot, лимит попыток, лок от гонки со сторожем). Стоит ДО панели (0b): её старт
# записывает базу часов для починки сессий 2FA, и база обязана быть уже верной. Тот же гейт
# стоит и в самом плагине awg (cmd_up) — на случай подъёма мимо heal (панель, repair).
# В REPLAY не лезем: там роутер живёт давно, а часы уже поправил стоковый ntp.
if [ "$REPLAY" = 0 ] && command -v clock_boot_sync >/dev/null 2>&1 && ! clock_synced; then
    echo "--- часы: сверка с HTTP-датой мимо туннеля (DNS-free; до панели и несущей) ---"
    clock_boot_sync || true
    [ -n "$CLOCK_MSG" ] && echo "$CLOCK_MSG"
fi

# Шаг 5.17 ОСТАЁТСЯ и нужен: `start` при живой панели идёт к tls_start + wan_rule_apply, а
# «доступ снаружи» смывает `firewall reload` из awg_setup.sh ниже. Плюс это второй заход, если
# сейчас у br-lan ещё нет адреса (гард тот же, что в 5.17: без адреса LISTEN упал бы на литерал
# 192.168.31.1 и uhttpd занял бы ЧУЖОЙ адрес насовсем).
# В REPLAY не лезем: там панель заведомо жива, а поведение переигрыша менять незачем — 5.17 своё
# сделает.
if [ "$REPLAY" = 0 ] && [ -f ./web-ui.sh ] && ip -4 addr show "$(lan_if)" 2>/dev/null | grep -q 'inet '; then
    echo "--- панель: поднимаю uhttpd:8088 (рано, до сетевых шагов) ---"
    # Вывод НЕ глушим: `start` обязан назвать причину отказа (под `-b` stdio уходит в /dev/null,
    # и это ЕДИНСТВЕННОЕ место, где она видна). Глушилка означала «панель не поднялась, а в логе
    # бута только заголовок» — ровно то, ради чего лог и читают.
    sh ./web-ui.sh start 2>&1 3>&- || true
fi

# A named main peer already needs DNS at "prepare", before the slots-up pass.
if [ "$REPLAY" = 0 ] && [ -z "$_selection_scope" ] && [ -s "$ENODIA_STATE/.doh-exit" ] && [ -f ./transport.sh ]; then
    sh ./transport.sh dns-exit-before 3>&- || :
fi

# 0+1. AmneziaWG: подготовка конфига + поднятие awg0 — несущая (если активен awg)
# The config preparation also serves a later on-demand raise. The orchestrator decides whether
# to start awg0 in this boot pass. The selected transport still gets its own up in 5.6.
# В replay эта секция ПРОПУСКАЕТСЯ целиком: `awg_setup.sh` кончается `firewall reload`, то есть
# сносом ВСЕХ iptables. На буте это штатно (heal сразу переигрывает своё), а на живом роутере —
# разрыв связи ради правил, которые и так стоят.
# ВЫКЛЮЧЕННЫЙ ТУМБЛЕР гасит и ТЁПЛЫЙ РЕЗЕРВ, хотя ниже он и не «несущая». Причина не в следах
# в ядре, а в цене: `amneziawg-go` — демон, у которого пул буферов растёт по объёму прошедшего
# трафика и ядру не возвращается (лечим GOMEMLIMIT), плюс `awg_setup.sh` кончается
# `firewall reload`. Держать всё это ради несущей, которой запрещено везти, незачем.
if [ -n "$_selection_scope" ]; then :
elif [ "$REPLAY" = 0 ] && vpn_off_now && [ -s "$ENODIA_STATE/awg.conf" ]; then
    echo "VPN выключен — awg0 не поднимаю даже тёплым резервом (везти ему нечего)"
elif [ "$REPLAY" = 0 ] && [ -s "$ENODIA_STATE/awg.conf" ] && [ "$awg_ready" = 0 ]; then
    echo "awg.conf есть, а компонента AmneziaWG нет (бинари не установлены) — awg0 не трогаю"
elif [ "$REPLAY" = 0 ] && [ -s "$ENODIA_STATE/awg.conf" ] && [ -f ./awg_setup.sh ]; then
    echo "--- preparing awg config ---"
    _boot_awg=2
    if [ -f ./transport.sh ]; then
        sh ./transport.sh awg-needed >/dev/null 2>&1; _boot_awg=$?
    fi
    if sh ./awg_setup.sh prepare; then
        if [ "$_boot_awg" = 0 ] || { [ "$_boot_awg" = 2 ] && [ "$active_t" = awg ]; }; then
            echo "--- bringing up awg0 ---"
            ip link del awg0 2>/dev/null
            if [ "$active_t" = awg ]; then
                sh ./awg_setup.sh
            else
                ENODIA_AWG_RESERVE=1 sh ./awg_setup.sh
                [ "$?" = 0 ] || sh ./awg_setup.sh guest-dns
            fi
        else
            # The DNS redirect belongs to the guest network even while awg0 is cold.
            sh ./awg_setup.sh guest-dns
        fi
    else
        echo "Не удалось подготовить конфиги AmneziaWG — awg0 не трогаю" >&2
        # Guest DNS does not depend on the AWG config; keep it even when preparation failed.
        sh ./awg_setup.sh guest-dns
    fi
fi

# 2. Прописываем upstream DNS изнутри VPN (защита от подмен провайдером) — ТОЛЬКО когда несущая
# наша, awg. У прочих транспортов свой DNS-режим (xray/hy2 — через туннель, byedpi/zapret —
# ПРЯМОЙ), и ставит его DNS-сеттер плагина в секции 5.6; до него dnsmasq работает на upstream'ах
# провайдера из resolv.conf — то есть интернет на буте жив в любом случае (см. шапку про active_t).
# DNS адрес берём из awg.conf, fallback — 172.29.172.254 (типовой у Amnezia)
mkdir -p /etc/dnsmasq.d
# В replay upstream НЕ трогаем: его уже поставил живой транспорт (или слой DoH — там upstream
# смотрит на 127.0.0.1#5053, и запись туннельного адреса поверх увела бы резолвер в туннель).
if [ "$REPLAY" = 1 ]; then
    echo "DNS: replay — upstream не трогаю (его владелец — активный транспорт / DoH)"
elif skip_vpn || [ "$active_ready" = 0 ]; then
    # ТРЕТИЙ СЛУЧАЙ ТОЙ ЖЕ БЕДЫ — транспорт ВЫБРАН, а поднять его нечем (бинарей нет: типовой
    # переезд «бэкап настроек на новый роутер»). Секция 5.6 в этом состоянии честно говорит
    # «несущую не поднимаю», то есть DNS опять остаётся без владельца. Условие спрашиваем у уже
    # посчитанного выше `active_ready`, своей проверки не заводим.
    _dnswhy=$(why_skip); skip_vpn || _dnswhy="транспорт $active_t выбран, но поднять его нечем"
    # НЕСУЩЕЙ НА ЭТОМ БУТЕ НЕ БУДЕТ ВООБЩЕ (VPN выключен либо транспорт не выбран) —
    # значит и upstream в секции 5.6 никто не поставит, а у файла `00-upstream.conf` не осталось
    # ВЛАДЕЛЬЦА. На роутере, где `/etc` переживает ребут (AX3600/BE3600 — ubifs, у BE7000 ramfs),
    # там лежит запись ПРОШЛОЙ сессии: у awg это ТУННЕЛЬНЫЙ адрес (172.29.172.254 dev awg0), и
    # dnsmasq форвардит в интерфейс, которого больше нет, — ВСЯ СЕТЬ БЕЗ ИМЁН при зелёной панели.
    # Ровно этот класс ловили живьём 31.08.2026 (transport.sh cmd_dns: «включил-выключил» на
    # установке «только панель» оставлял AX3600 без DNS).
    # Снять НАШ указатель = вернуть стоковый резолв (dnsmasq пойдёт по resolv.conf провайдера) —
    # то же самое делает install.sh в режиме «только панель». Обе копии обязательны: стоковый
    # init копирует /etc → /tmp АДДИТИВНО, без чистки. Рестарт демона не нужен: он идёт ниже
    # одной общей строкой (dns-merge.sh reload).
    # DoH СПРАШИВАЕМ ПЕРВЫМ: если резолв ведёт он, файл принадлежит ему, и трогать нечего.
    #
    # …А ЕСЛИ НЕ ОН — СУДИМ ПО СОДЕРЖИМОМУ, А НЕ ПО ФАКТУ НАЛИЧИЯ ФАЙЛА. Первая редакция этой
    # ветки (ревью 02.09.2026) сносила `00-upstream.conf` всегда, и это ломало соседний, НАРОЧНО
    # выставленный режим: у карантина шифрованного DNS (`doh_restore_plain_dns`) откат — это
    # ОТКРЫТЫЙ upstream 1.1.1.1/8.8.8.8, записанный именно потому, что «на провале обязаны вернуть
    # открытый»; снеся его на буте, мы отдавали резолв всего дома ПРОВАЙДЕРУ — тому самому, от
    # чьих подмен здесь и защищаются, причём молча и при зелёной панели «шифрованный DNS: вкл».
    # Владельцев ответа два, и оба уже есть: `doh_release_upstream` снимает УКАЗАТЕЛЬ НА ПРОКСИ
    # (и только его, судя по строке), а «туннельный ли это адрес» решает `is_private_ip` из
    # ip-lib.sh — 172.29.172.254 у Amnezia, 10.x/192.168.x у прочих. Публичный адрес без туннеля
    # РАБОТАЕТ, поэтому его не трогаем вовсе. Своего третьего ответа не заводим.
    _dns_apply_rc=1
    if command -v doh_apply_dns >/dev/null 2>&1; then
        doh_apply_dns direct; _dns_apply_rc=$?
    fi
    if [ "$_dns_apply_rc" = 0 ]; then
        echo "DNS: $_dnswhy — резолв ведёт шифрованный DNS (прямой режим), upstream не трогаю"
    elif [ "$_dns_apply_rc" = 2 ]; then
        echo "DNS: не удалось обновить upstream, оставляю прежний" >&2
    elif command -v doh_release_upstream >/dev/null 2>&1 && doh_release_upstream; then
        echo "DNS: $_dnswhy — снял указатель на погашенный шифрованный DNS, резолв стоковый"
    elif [ "$?" = 2 ]; then
        echo "DNS: не удалось вернуть стоковый upstream, оставляю прежний" >&2
    elif [ -f /etc/dnsmasq.d/00-upstream.conf ] || [ -f /tmp/dnsmasq.d/00-upstream.conf ]; then
        # Приватный адрес в НАШЕМ файле = запись прошлой сессии с туннельным DNS: несущей на этом
        # буте не будет, dnsmasq форвардил бы в интерфейс, которого нет. Такой файл снимаем.
        # СУДИТЬ НЕЧЕМ ⇒ СНИМАЕМ. Библиотеки может не быть (частично доехавший apply-scripts), и
        # тогда «не смог доказать, что адрес публичный» обязано читаться как СНЯТЬ, а не оставить:
        # цена ошибок несимметрична — оставленный туннельный адрес это ВСЯ СЕТЬ БЕЗ ИМЁН, а лишнее
        # снятие открытого резолвера всего лишь возвращает стоковый (сеть работает).
        _dnsprv=0
        command -v is_private_ip >/dev/null 2>&1 || _dnsprv=1
        for _dnsf in /etc/dnsmasq.d/00-upstream.conf /tmp/dnsmasq.d/00-upstream.conf; do
            [ -f "$_dnsf" ] || continue
            for _dnsa in $(sed -n 's/^server=\([0-9][0-9.]*\).*/\1/p' "$_dnsf" 2>/dev/null); do
                command -v is_private_ip >/dev/null 2>&1 && is_private_ip "$_dnsa" && _dnsprv=1
            done
        done
        if [ "$_dnsprv" = 1 ]; then
            rm -f /etc/dnsmasq.d/00-upstream.conf /tmp/dnsmasq.d/00-upstream.conf 2>/dev/null
            echo "DNS: $_dnswhy — снял наш upstream (в нём остался туннельный адрес), резолв стоковый"
        else
            echo "DNS: $_dnswhy — в upstream публичный резолвер, он работает и без туннеля — не трогаю"
        fi
    else
        echo "DNS: $_dnswhy — нашего upstream нет, резолв стоковый (как у стока)"
    fi
elif [ "$active_t" = awg ] && { [ -f ./transport.sh ] || [ -f ./transport-awg.sh ]; }; then
    # ГРАБЛЯ (железо 10.08.2026): раньше туннельный адрес прописывался ЗДЕСЬ — то есть ДО того, как
    # несущая поднята (она встаёт в 5.6). Всё это окно роутер резолвит через адрес, которого ещё нет,
    # а если несущая не встала вовсе (VPS молчит — ровно наш случай), то и до самого failover'а.
    # Слепнет не только наш код: стоковый ntpsetclock резолвит пул ПО ИМЕНАМ и в это окно падает,
    # его htp-фолбэк рапортует «ok», часы не поправив, и время уезжает на часы вперёд позже
    # (см. [[watchdog-clock-step-false-death]]); туда же Xiaomi-облако, OTA и всё стоковое.
    # Владелец туннельного DNS — ПЛАГИН (transport-awg cmd_up → restore_vpn_dns), и он же знает про
    # DoH (тут этого знания нет — при включённом DoH секция уводила резолвер мимо прокси, в туннель).
    # Поэтому на буте upstream НЕ трогаем: до 5.6 dnsmasq работает на резолверах провайдера из
    # resolv.conf — как уже сделано у всех остальных транспортов. Несущая не встала ⇒ так и остаёмся
    # напрямую, это штатный fail-open, а не потеря DNS.
    echo "DNS: upstream ставит плагин awg при подъёме несущей (5.6) — на буте не трогаю"
elif [ "$active_t" = awg ]; then
    # Фолбэк для установки без transport.sh (старый layout): владельца DNS нет, пишем сами, как было.
    # dns-raw: the branch of an install WITHOUT the carrier plugin (no library to ask either); a first value that is not an address (wg-quick takes search domains there) is dropped — dnsmasq would refuse `server=<word>`
    VPN_DNS=$(grep -E '^DNS\s*=' "$ENODIA_STATE/awg.conf" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | awk -F',' '{print $1}' | tr -d ' ')
    case "$VPN_DNS" in *[!0-9.]*) VPN_DNS="" ;; esac
    [ -z "$VPN_DNS" ] && VPN_DNS=172.29.172.254
    echo "VPN_DNS: $VPN_DNS (нет плагина awg — ставлю сам)"
    # upstream-own: бут старого layout — dnsmasq перезапускает следующая секция heal, свой рестарт здесь лишний (dns_upstream_put).
    cat > /etc/dnsmasq.d/00-upstream.conf <<UPSTREAM
no-resolv
server=$VPN_DNS
UPSTREAM
else
    echo "DNS: транспорт $active_t — upstream ставит его плагин (секция 5.6), туннельный DNS не прописываю"
fi
# conf-dir — БЕЗУСЛОВНО: /etc = ramfs, строка нужна на КАЖДОМ буте и любому транспорту (без неё
# dnsmasq не увидит ни ipset=-правил доменов, ни блокировок).
grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf || \
    echo 'conf-dir=/etc/dnsmasq.d,*.conf' >> /etc/dnsmasq.conf

# 2b. Пользовательские правила доменов («в VPN» / «мимо VPN», domain.sh) живут в
# /etc/dnsmasq.d/enodia-custom.conf = ramfs → на ребуте стираются, и раньше их ничто не
# восстанавливало (юзер: «очистился список, который добавлял»). Персист .enodia-custom.conf
# на /data переживает ребут — кладём его обратно в /etc ДО рестарта dnsmasq ниже, чтобы
# ipset=/дом/enodia_list|enodia_bypass снова заработали одним рестартом. Без персиста/доменов — no-op.
# Сама копия персист→/etc живёт в domain.sh (верб `restore`) — ОДИН владелец на всех потребителей.
# Строка стояла здесь, и это значило «восстановление бывает только на буте, под локом 1×/boot»:
# импорт бэкапа клал персист, живой файл не трогал, и панель показывала пустой список правил.
prog_now domains
if [ -f ./domain.sh ]; then
    echo "--- custom domains: восстановление из персиста (.enodia-custom.conf) ---"
    sh ./domain.sh restore || _heal_domain_failed=1
fi
# Сеты доменных правил (RAM → на ребуте их нет). Обязательно ДО apply-bypass ниже: правило
# «сет enodia_bypass → мимо VPN» ставится только для СУЩЕСТВУЮЩЕГО сета (см. rule_add_set_dst).
# ПРОПУСКАЕМ ровно в одном случае: транспорта нет И правил доменов нет ни одного. Тогда `apply`
# заводит цепочку VPN_EXCLUDE, её jump'ы и reply-guard в mangle — на чистом роутере это
# единственные наши следы в ядре, и они там ни за чем (сеты пусты, метить некому). Условие
# ДВОЙНОЕ: есть хоть одно правило — ведём себя как раньше, чтобы не оставить его без проводки.
if skip_vpn && [ ! -s "$ENODIA_STATE/.enodia-custom.conf" ]; then
    echo "$(why_skip), доменных правил нет — сеты не развожу (нечего)"
else
    [ -f ./domain.sh ] && sh ./domain.sh apply 2>/dev/null || true
fi

# 2c. ЗАКРЕПЛЁННЫЕ АДРЕСА (dhcp-static.sh). Сниппет `dhcp-host=` лежит РОВНО В ОДНОМ месте —
# /tmp/dnsmasq.d, и это не мелочь: копия в /etc/dnsmasq.d размножается стоковым init'ом обратно
# в /tmp, а на дубле `dhcp-host` демон НЕ СТАРТУЕТ («duplicate dhcp-host IP address») и сеть
# остаётся без DNS вообще (поймано 10.08.2026, разбор — в шапке dhcp-static.sh; там же `place_conf`
# сносит /etc-копию всегда). /tmp гибнет на ребуте, а персист резерваций живёт на /data. Без переигрыша
# закрепление действовало бы до первой перезагрузки: устройство получило бы адрес из общего пула,
# и все правила, ключованные по адресу, тихо разъехались бы — ровно то, от чего резервация лечит.
# Собственного рестарта dnsmasq здесь не нужно: он идёт ниже одной общей строкой.
if [ -f "$ENODIA_STATE/.dhcp-static" ] && [ -f ./dhcp-static.sh ]; then
    echo "--- dhcp: восстановление закреплённых адресов ---"
    sh ./dhcp-static.sh apply norestart 2>/dev/null || true
fi

# Download shaping is independent of the VPN toggle.
if command -v speed_cap_dispatch >/dev/null 2>&1; then
    speed_cap_dispatch
fi

# Маршрут к туннельному резолверу нужен только СТАРОМУ layout'у: там `VPN_DNS` присвоен ветвью выше
# и awg0 уже поднят установщиком. На современном пути DNS целиком ведёт плагин (5.6) — переменная
# пуста, awg0 ещё не существует, и вызов был бы дважды бессмысленным. Гейт по непустоте, а не по
# транспорту: именно она и отличает один путь от другого.
[ "$active_t" = awg ] && [ -n "$VPN_DNS" ] && ip route replace "$VPN_DNS/32" dev awg0 2>/dev/null
# Через агрегатор ipset=-строк: на буте рядом оживают личные правила (enodia-custom.conf) и большой
# список re-filter (enodia-domains.conf), а dnsmasq применяет к домену РОВНО ОДНУ строку — без
# склейки личное правило человека проиграло бы массовому списку (его файл читается раньше по
# алфавиту). Нет агрегатора → прежний путь байт-в-байт.
sh "$ENODIA_DIR/dns-merge.sh" reload ||
    dns_restart_checked /etc/init.d/dnsmasq restart ||
    echo "DNS: reload failed" >&2

# 3. ipset enodia_list — наполняется dnsmasq'ом по ipset-правилам из
# /etc/dnsmasq.d/enodia-domains.conf (если re-filter включён, v2.1+) и/или
# /etc/dnsmasq.d/enodia-custom.conf (твои `domain add ...`).
# Если re-filter выключен и ручных доменов нет — ipset остаётся пустым,
# и это нормально: маршрутизация работает через iplist_set (CIDR).
ipset list -n 2>/dev/null | grep -qx enodia_list || \
    ipset create enodia_list hash:net family inet hashsize 1024 maxelem 1000000

# 4. CIDR от iplist (создаёт ipset iplist_set + mangle PREROUTING)
# Boot fills the RAM set here. Replay can restore the snapshot after
# publishing the firewall and must leave network refresh outside the switch lock.
prog_now lists
_ipl_n=$(ipset list iplist_set 2>/dev/null | grep -c '^[0-9]' || true)
case "$_ipl_n" in ''|*[!0-9]*) _ipl_n=0 ;; esac
if [ "$REPLAY" = 0 ] && [ -f ./iplist-update.sh ]; then
    sh "$ENODIA_DIR/iplist-update.sh"   # полным путём: смена раскладки ждёт движки списков по argv (daemon-lib.sh::lists_work_alive)
fi

# 5. ОБЩЕЕ ЯДРО маршрутизации (транспорт-агностично): маркировка ipset -> MARK 0x1
# + ip rule fwmark -> table $TABLE. Несущую (default в table $TABLE) + FORWARD/MASQ/DNS
# кладёт АКТИВНЫЙ транспорт ниже (секция 5.6). Нет mark-core.sh — inline-ядро.
prog_now mark
echo "--- mark-core (ядро: маркировка + ip rule) ---"
if skip_vpn; then
    # Установка «только панель»: транспорта нет, метить некуда. Ставить ядро всё равно —
    # значит подписать роутер нашими правилами там, где человек ещё ничего не выбрал.
    # Выключенный тумблер — тот же случай по СЛЕДАМ В ЯДРЕ: обещали «как сток» — значит как сток.
    echo "$(why_skip) — ядро маркировки не ставлю (роутер работает как сток)"
elif [ -f ./mark-core.sh ]; then
    # mark-core can wire only existing sets. Give it empty targets now, leaving
    # population and the rule checks (including retries after fw3) to the owners.
    # Never recreate a missing set over a set_sync snapshot of a previous fill.
    if [ "$REPLAY" = 0 ] && [ -f "$ENODIA_DIR/set-lib.sh" ]; then
        (
            . "$ENODIA_DIR/set-lib.sh"
            [ -s "$ENODIA_STATE/.vpn-dst" ] && set_ensure enodia_ip_vpn
            if [ -f ./groups.sh ] && [ -s "$ENODIA_STATE/groups/groups.tsv" ] && [ ! -f "$SET_SNAP-grp_vpn.cidr" ]; then
                set_ensure grp_vpn
            fi
            if [ -f ./geo.sh ] && [ -s "$ENODIA_STATE/geo/actions.tsv" ] && [ ! -f "$SET_SNAP-geo_vpn.cidr" ]; then
                SET_HASHSIZE=4096 SET_MAXELEM=1000000   # geo.sh uses larger sets
                set_ensure geo_vpn
            fi
        ) || :
    fi
    sh ./mark-core.sh || _heal_mark_failed=1
else
    pbr_main_ensure || _heal_mark_failed=1
    for set in enodia_list iplist_set; do
        if ipset list -n 2>/dev/null | grep -qx "$set"; then
            iptables -t mangle -C PREROUTING -m set --match-set "$set" dst -j MARK --set-mark 0x1$PBR_SUFFIX 2>/dev/null || \
                iptables -t mangle -A PREROUTING -m set --match-set "$set" dst -j MARK --set-mark 0x1$PBR_SUFFIX
            iptables -t mangle -C OUTPUT -m set --match-set "$set" dst -j MARK --set-mark 0x1$PBR_SUFFIX 2>/dev/null || \
                iptables -t mangle -A OUTPUT -m set --match-set "$set" dst -j MARK --set-mark 0x1$PBR_SUFFIX
        fi
    done
fi

# 5.5. Восстанавливаем «вырезы мимо VPN» (исключения устройств / SSID / guest).
# Базовую маршрутизацию (трафик из списков->VPN) подняли выше; здесь возвращаем то, что
# пользователь увёл НАПРЯМУЮ через меню/vpn-toggle — иначе после ребута эти
# исключения (живут только в iptables/ip rule = RAM) молча уходят обратно в VPN.
# Безопасно: apply работает только с прямым путём, awg0 не затрагивает.
# Транспорта нет вовсе — восстанавливать нечего: «мимо VPN» без VPN бессмысленно, а «целиком в
# VPN» и «целиком в десинк» требуют несущей, которой не заводили. Пропуск здесь — не мелочь, а
# буквальность обещания «роутер работает как сток»: apply создаёт цепочку VPN_EXCLUDE и
# reply-guard в mangle ДАЖЕ на пустом персисте, и на чистом роутере это единственные наши следы
# в ядре (замерено на AX3600 15.08.2026). Появится транспорт — heal/repair позовут apply как
# раньше, персист от этого не страдает (он на /data).
prog_now bypass
if skip_vpn; then
    echo "$(why_skip) — вырезы «мимо VPN» не переигрываю (нечего и не от чего)"
elif [ -f ./apply-bypass.sh ]; then
    echo "--- restoring bypass carve-outs ---"
    sh ./apply-bypass.sh apply || _heal_mark_failed=1
fi
if [ "$REPLAY" = 1 ] && [ "$_ipl_n" = 0 ] && [ -f ./lists-update.sh ]; then
    sh "$ENODIA_DIR/lists-update.sh" reapply tunnel-cidr >/dev/null 2>&1 || :
fi

# 5.6. АКТИВНЫЙ ТРАНСПОРТ кладёт несущую (default в table $TABLE) + FORWARD/MASQ/DNS,
# каждый через свой плагин (единый контракт up). awg0 уже поднят выше (секция 1) как
# несущая (для awg) или тёплый резерв (для xray). $active_t прочитан в начале файла
# (флаг переживает ребут; нет файла => awg).
prog_now carrier
echo "--- active transport: $active_t ---"
# Несущую активного транспорта поднимает ОРКЕСТРАТОР (transport.sh up <name>) — единая
# точка, через неё же подключатся будущие транспорты (hysteria2…) без правок heal.
# mark-core применён выше; transport.sh up идемпотентно переиграет его. Фолбэк — прямой
# вызов плагина (старый роутер без transport.sh).
# ПРОГРАММА МОГЛА ПОЯВИТЬСЯ, ПОКА HEAL БЕЖАЛ: между 0a+ (там посчитан active_ready) и этой секцией —
# списки, гео, группы, то есть десятки секунд, и накопитель с бинарями успевает примонтироваться
# (сток или наш hotplug-хук). Переспрашиваем один раз (один fork): иначе heal печатал бы «нечем»
# при уже лежащем бинаре, а подъём уезжал сторожу (ревью 05.09.2026).
# НЕ ДЛЯ awg, и это не мелочь: его конфиг (`amnezia_for_awg.conf`) готовит СЕКЦИЯ 1, а она осталась
# позади под гейтом `awg_ready=0`. Перевернув флаг здесь, мы позвали бы `up awg` → `awg_setup.sh`
# без конфига (он честно падает) → «awg0 не поднялся» + бутовое письмо, а через две минуты сторож
# снял бы лок и второй heal сделал бы всё правильно — два противоречивых письма подряд. У awg
# бинари резидентны, так что «программа приехала позже» — это про альты (ревью 06.09.2026).
if [ "$active_ready" = 0 ] && [ "$active_t" != awg ] && ! skip_vpn && [ -f ./transport.sh ] && sh ./transport.sh ready "$active_t" >/dev/null 2>&1; then
    echo "транспорт $active_t: программа появилась, пока heal бежал (накопитель примонтировался) — поднимаю"
    active_ready=1
fi
# ПРЯМОЙ РЕЖИМ СТОРОЖА ПРИ ОБНОВЛЕНИИ (install.sh 5c зовёт нас с ENODIA_NO_CARRIER=1, когда сторож в FAILOPEN): несущую не
# поднимаем — она вернула бы маршрут в table 1000 и DNS в мёртвый туннель, а сторож, который это снимает, ждёт лок установщика
# весь переигрыш (ревью с.175, круг 3). Её вернёт сам сторож, когда сервер оживёт. Только в replay: бутовый прогон признака не знает.
if [ -n "$_selection_scope" ]; then
    _selection_scope=$(ENODIA_GEO_REPLAY=1 sh ./transport.sh select-recover boot) ||
        echo 'Server selection recovery incomplete' >&2
fi
if [ "${_selection_scope%%:*}" = 1 ]; then :
elif [ "$REPLAY_HELD" = 1 ] && [ "${3:-}" = carrier-ready ]; then :
elif [ "$REPLAY" = 1 ] && [ "${ENODIA_NO_CARRIER:-}" = 1 ]; then
    echo "сторож в прямом режиме (сервер не отвечал) — несущую не поднимаю: её вернёт сторож, когда сервер оживёт"
elif skip_vpn; then
    if [ "$vpn_off" = 1 ]; then
        echo "VPN выключен — несущую не поднимаю (включить: тумблер в панели :8088)"
    else
        echo "транспорт не настроен — несущую не поднимаю (всё через панель: «Компоненты» → «Серверы»)"
    fi
elif [ "$active_ready" = 0 ]; then
    # Транспорт ВЫБРАН, но подняться ему нечем (см. 0a+). Причин у «не готов» три — нет программы,
    # нет конфига сервера, ядро не умеет, — и все три лечатся в панели, поэтому тут общая формула:
    # называть одну из них наугад хуже, чем честно сказать «нечем». Плагин и сам не найдёт бинарей,
    # но платит за это КАЖДЫЙ вызыватель, а лог получает «up» без результата вместо причины.
    # …и это НЕ приговор до ребута: бинарь мог лежать на накопителе, который смонтируется
    # секундой позже (heal бежит 1×/boot и второй попытки у него нет). Вторую попытку делает
    # сторож — веткой «несущую в эту загрузку не поднимали ни разу» (watchdog.sh, carrier_seen).
    # Говорим об этом ЗДЕСЬ, потому что читают именно эту строку: без неё лог обещает, что
    # роутер останется без туннеля до перезагрузки, а это неправда.
    echo "транспорт $active_t выбран, но поднять его нечем (нет программы/конфига) — несущую не поднимаю, см. панель :8088"
    echo "  (если программа появится позже — например вместе с накопителем, — несущую поднимет сторож)"
elif [ -f ./transport.sh ]; then
    ENODIA_GEO_REPLAY=1 sh ./transport.sh up "$active_t" && _heal_up_ok=1
else
    case "$active_t" in
        xray) [ -f ./xray-transport.sh ] && sh ./xray-transport.sh up ;;
        *)    [ -f ./transport-awg.sh ] && sh ./transport-awg.sh up ;;
    esac
fi

if [ "$REPLAY" = 0 ] && [ -f "$ENODIA_DIR/selection-journal.sh" ]; then
    sh "$ENODIA_DIR/transport.sh" select-boot done
fi

# 5.7. Zapret теперь 5-й ТРАНСПОРТ (десинк направо БЕЗ VPS), а не параллельный слой: его
# несущую поднимает секция 5.6 (transport.sh up zapret), когда .transport=zapret. Здесь —
# одноразовая МИГРАЦИЯ: если остался флаг .zapret-on от старой ПАРАЛЛЕЛЬНОЙ версии, а активен
# ДРУГОЙ транспорт, снимаем старый параллельный десинк (apply при снятом ON_FLAG = teardown),
# чтобы не плодить phantom-правила поверх туннеля. [[zapret-as-5th-transport]]
# ПУТЬ К ФЛАГУ — В $ENODIA_STATE, а не «рядом со скриптом»: с 30.08.2026 состояние живёт в своём
# каталоге, а cwd у heal — каталог КОДА, и относительное `./.zapret-on` перестало указывать на
# что бы то ни было. Ревью 02.09.2026: миграция молча превратилась в no-op (класс «четвёртая
# форма» C46 — относительный путь к персисту; полный разбор у C69).
if [ -f ./zapret.sh ] && [ -f "$ENODIA_STATE/.zapret-on" ] && [ "$active_t" != zapret ]; then
    echo "--- zapret: миграция parallel→transport (снимаю старый параллельный десинк) ---"
    rm -f "$ENODIA_STATE/.zapret-on"
    sh ./zapret.sh apply
fi

# 5.8. Блокировка рекламы/вредоносных IP (менеджер источников). ВСЁ тяжёлое (сырьё списков,
# кэш-фолбэк, снимок block-категорий) живёт в ОЗУ (/tmp/enodia-lists): на 20-МБ флеше мегабайтные
# блоклисты (StevenBlack/OISD/Hagezi) держать нельзя — переполняли /data → падал DNS/туннель.
# ОЗУ на ребуте стирается → списки перекачиваем заново ФОНОМ (сеть уже поднята выше; тянем через
# туннель/DoH). Флаг lists/<cat>/.enabled на /data переживает ребут и решает, качать ли. Выключено
# → ничего. (tunnel-cidr отдельно: его снимок на /data, офлайн-reapply — это iplist-update, не тут.)
if [ -f ./lists-update.sh ]; then
    # Список опциональных категорий — ЕДИНЫЙ, из lists-lib.sh (ls_opt_cats): дописывать новую
    # категорию в три цикла (тут, iplist-update 7, cat_enabled) — гарантия, что один отстанет.
    # Сорсим в СУБШЕЛЛЕ, чтобы библиотека не занесла свои переменные в окружение heal.
    _optc="adblock ipblock zapret-cidr zapret-dom"   # шим-фолбэк: старый lists-lib.sh без ls_opt_cats
    [ -f ./lists-lib.sh ] && _optc=$( . ./lists-lib.sh 2>/dev/null; ls_opt_cats 2>/dev/null )
    [ -n "$_optc" ] || _optc="adblock ipblock zapret-cidr zapret-dom"
    for bc in $_optc; do
        case "$bc" in adblock|ipblock) [ -f "$ENODIA_DIR/geo.sh" ] || continue ;; esac
        # ПУТЬ АБСОЛЮТНЫЙ (ревью 02.09.2026): реестр категорий уехал в $ENODIA_STATE 30.08.2026,
        # а cwd тут — каталог КОДА ⇒ условие было ВСЕГДА ложным, и на буте не случалось НИ
        # офлайн-reapply, ни фоновой перекачки: пулы десинка (их снимок на флеше — весь смысл
        # «интернет жив, когда VPS нет») и блокировка рекламы оставались ПУСТЫМИ до планового
        # обновления, а у zapret-* это неделя. Следит C69.
        [ -f "$ENODIA_STATE/lists/$bc/.enabled" ] || continue
        prog_sub lists now
        # Сперва МГНОВЕННЫЙ офлайн-reapply из снимка: у пулов десинка (zapret-cidr по IP, zapret-dom
        # свои домены) снимок на ФЛЕШЕ, и пул обязан подниматься без сети (весь смысл zapret —
        # «интернет жив, когда VPS нет»). Для adblock/ipblock снимок в ОЗУ и после ребута его нет →
        # это дешёвый no-op, не мешает.
        sh "$ENODIA_DIR/lists-update.sh" reapply "$bc" >/dev/null 2>&1 || true
        [ "$REPLAY" = 0 ] || [ "${_heal_mark_failed:-0}" = 0 ] || continue
        echo "--- blocklist $bc включён — фоновая перекачка списков в ОЗУ ---"
        # `3>&-` ОБЯЗАТЕЛЕН: в режиме `replay` fd 3 — это stdout ВЫЗЫВАТЕЛЯ (см. `exec 3>&1`), а
        # `-b` подменяет демону только 0/1/2. Унеси демон нашу трубу — и вызыватель, читающий нас
        # подстановкой, ждал бы EOF до конца перекачки (замерено на железе 09.09.2026).
        daemon_exec_nofile start-stop-daemon -S -b -m -p "/tmp/enodia-lists-$bc.pid" \
            -x /bin/sh -- "$ENODIA_DIR/lists-update.sh" update "$bc" 3>&-
    done
    # «Списки ✓» = put back from their snapshot and their download started (it runs on in the background, its own screen tells).
    prog_sub lists ok
fi

# 5.9. Статические DNS-hosts (оверрайд домен→IP). Живой conf /tmp/dnsmasq.d/08-dns-hosts.conf в
# ОЗУ стирается на ребуте; персист $ENODIA_STATE/.dns-hosts на /data — переживает. Пересобираем conf +
# reload ТОЛЬКО если оверрайды есть (иначе лишний рестарт dnsmasq на буте не нужен). Офлайн-безопасно.
prog_now dns
_boot_hosts=0
if [ -f ./dns-hosts.sh ] && [ -s "$ENODIA_STATE/.dns-hosts" ]; then
    echo "--- DNS-hosts: переигрываю оверрайды ---"
    _boot_hosts=1
fi

# 5.10. Раздельный резолв рунета (.ru/.рф/.su → напрямую через RF-резолвер). Живой conf в ОЗУ
# стирается на ребуте; флаг .split-runet на /data переживает. Пересобираем conf + reload при вкл.
# ПУТЬ АБСОЛЮТНЫЙ (ревью 02.09.2026): голое `.split-runet` — это каталог КОДА (cwd heal), а флаг с
# 30.08.2026 живёт в $ENODIA_STATE ⇒ условие было ВСЕГДА ложным, и опция молча выключалась на
# первом же ребуте — живой conf-то в /tmp. Тот же класс, что у `.zapret-on` выше; следит C69.
_boot_split=0
if [ -f ./dns-split.sh ] && { [ -f "$ENODIA_STATE/.split-runet" ] ||
    [ -e /tmp/dnsmasq.d/09-split-runet.conf.new ] || [ -e /etc/dnsmasq.d/09-split-runet.conf.new ]; }; then
    echo "--- split-runet: переигрываю раздельный резолв рунета ---"
    _boot_split=1
fi
# Neither snippet changes ipset pairs. Keep both writes and the checked
# restart in one child so a killed heal cannot strand the hosts override.
# If the child dies or split fails, replay each owner immediately.
if [ "$REPLAY:$_boot_hosts:$_boot_split" != 0:1:1 ] ||
    ! ( sh ./dns-hosts.sh build && sh ./dns-split.sh apply ) >/dev/null 2>&1; then
    [ "$_boot_hosts" = 0 ] || sh ./dns-hosts.sh apply >/dev/null 2>&1
    [ "$_boot_split" = 0 ] || sh ./dns-split.sh apply >/dev/null 2>&1 || echo "DNS: split-runet reload failed" >&2
fi

# 5.11. Сетевые тумблеры (MTU туннеля awg0 + блок клиентского IPv6-интернета). Флаги на /data
# переживают ребут; правило ip6tables/MTU в RAM/на интерфейсе — переигрываем. Оба no-op без флага.
if [ -f ./net-tune.sh ]; then
    sh ./net-tune.sh apply >/dev/null 2>&1
fi

# 5.12. Именованные группы правил «в VPN / мимо VPN» (groups.sh). Реестр групп и их члены на
# /data переживают ребут, а ВСЁ применение эфемерно: ipset grp_vpn/grp_out живут в RAM,
# dnsmasq-conf лежит в /tmp (см. шапку groups.sh — в /etc его класть нельзя, стоковый init.d
# копирует /etc/dnsmasq.d в /tmp аддитивно и не чистит → выключенная группа воскресала бы).
# apply пересобирает всё из персиста; без групп в реестре он почти no-op. Офлайн-безопасен —
# в сеть не ходит (домены-члены раскладывает dnsmasq по мере резолва).
# A pipe to tail hides the owner's failure from the installer. Keep replaying
# independent subsystems, then return the accumulated rule verdict.
heal_apply_rules() {
    prog_sub "$1" now
    if sh "$ENODIA_DIR/$1.sh" "$2" $_cold_dns 2>&1; then
        prog_sub "$1" ok
    else
        _heal_mark_failed=1
        prog_sub "$1" bad
    fi
}
_cold_dns=
[ "$REPLAY" = 0 ] && _cold_dns=boot
if [ -f ./groups.sh ] && [ -s "$ENODIA_STATE/groups/groups.tsv" ]; then
    echo "--- groups: переигрываю группы правил ---"
    heal_apply_rules groups apply
fi

# 5.13. Гео-категории (geo.sh: страны/сервисы → в VPN / мимо VPN, CIDR из фетча). Снимок агрегата
# geo_vpn/geo_out — на /data (офлайн-reapply, маршрутизация переживает ребут без сети, как
# tunnel-cidr). Реестр действий actions.tsv на /data переживает ребут; сам фетч тяжёлый и требует
# сети → отдельно ФОНОМ (сеть уже поднята выше). reapply офлайн-безопасен; без гео в реестре — no-op.
if [ -f ./geo.sh ] && [ ! -f "$ENODIA_STATE/geo/actions.tsv" ]; then
    sh "$ENODIA_DIR/geo.sh" defaults || echo "Не удалось записать начальные гео-правила"
fi
if [ -f ./geo.sh ] && [ -s "$ENODIA_STATE/geo/actions.tsv" ] &&
   ! sh "$ENODIA_DIR/geo.sh" default-deferred; then
    echo "--- geo: офлайн-восстановление гео-категорий из снимка ---"
    heal_apply_rules geo reapply
    # Пидфайл ОБЩИЙ с цепочкой импорта (`cgi-bin/backup`) — сознательно: второй фетч гео роутеру
    # не нужен. Спрашиваем ПИДФАЙЛ заранее и сами говорим по-человечески, а вывод демонизатора
    # глушим: при совпадении heal печатал в лог сырое «/bin/sh is already running» и голый pid —
    # строка читается как отказ, хотя это ровно то, ради чего лок и заведён. Судить по ВЫВОДУ
    # `start-stop-daemon` нельзя было бы иначе как через `$(…)`, а подстановка вокруг фонового
    # запуска — это ожидание EOF на трубе, то есть риск повесить тик heal на всю перекачку.
    _geo_pid=$(cat /tmp/enodia-geo-update.pid 2>/dev/null | tr -d ' \r\n')
    if [ -n "$_geo_pid" ] && kill -0 "$_geo_pid" 2>/dev/null; then
        echo "--- geo: перекачка уже идёт (её начал импорт настроек) — второй раз не запускаю ---"
    else
        echo "--- geo: фоновая перекачка гео-источников ---"
        # `3>&-` — по той же причине, что у списков выше: фоновому демону наш fd 3 (stdout
        # вызывателя в режиме replay) не нужен, а унесённая труба вешает вызывателя.
        sh "$ENODIA_DIR/geo.sh" start-update
    fi
fi

# 5.13b. Доп-выходы (слоты мульти-транспорта, slots.sh). Слот-сеты grp_vpn_sN/geo_vpn_sN
# создают groups/geo ВЫШЕ (5.12/5.13), а mark-core последний раз бежал в up-пути несущей
# (5.6) — ДО них, слот-сетов ещё не видел. slots-up поднимает несущие включённых слотов
# (Ф1: zapret-слот ставит ACCEPT+scoped NFQUEUE на свои сеты рядом с VPN; awg/xray/hy2 пока
# не умеют слоты → живут по fallback-политике) и переигрывает mark-core: марки слот-сетов +
# fallback-aware ip rule (main|direct). Нет slots.sh или реестр пуст => секция no-op, поведение прежнее.
# ВЫКЛЮЧЕННЫЙ VPN гасит и доп-выходы: их ip rule снимает тот же `vpn-toggle off` (обе формы
# марки, 0x2..0xd), а mark-core мы выше не звали — поднимать несущие слотов было бы работой
# вхолостую и следами в ядре там, где обещали «как сток». Транспорта нет вовсе — слот тем более.
if [ -f ./slots.sh ] && [ -n "$(sh ./slots.sh list-admitted 2>/dev/null)" ]; then
    echo "--- slots: доп-выходы (несущие + слот-марки) ---"
    # `3>&-` — как у фоновых перекачек выше: слоты поднимают ПОСТОЯННЫХ демонов (hev/xray/
    # hysteria/ciadpi), и унесённый ими fd 3 (в режиме replay это stdout вызывателя) держал бы
    # трубу вызывателя открытой НАВСЕГДА (ревью 11).
    [ -f ./transport.sh ] && sh ./transport.sh slots-up "${_selection_scope#*:}" 3>&-
elif skip_vpn; then
    echo "$(why_skip) — доп-выходы (слоты) не поднимаю"
fi

# 5.13c. «Доступ домой» (роутер как VPN-СЕРВЕР, vpn-server.sh). Несущая awgs0 и её правила живут
# в RAM/iptables ⇒ ребут снимает их подчистую, а флаг «включено» на /data остаётся: без этой
# секции карточка в панели после каждой перезагрузки честно показывала бы «включён, но несущая
# не поднялась», а телефон снаружи молча не подключался. Идёт ПОСЛЕ groups/geo/slots: пиры с
# режимом vpn|direct раскладываются в apply-bypass, а его цепочки ставят секции выше.
# cmd_up идемпотентен (живая несущая = только правила), нет флага/скрипта => секция no-op.
# Гард по -f и запуск через `sh`, а не `-x` + прямой вызов: снятый бит (дрейф деплоя, ручная
# копия, чужой архиватор) давал ТИХИЙ пропуск секции — «доступ домой» не поднимался после
# КАЖДОГО ребута, а панель показывала «включён». Класс Б5-9; сторож на `-f` переведён в батче 6.
prog_now home
if [ -f ./vpn-server.sh ] && [ -f "$ENODIA_STATE/server/.on" ]; then
    echo "--- vpn-server: доступ домой (несущая awgs0 + правила) ---"
    sh ./vpn-server.sh recover
    case "$?" in
        0) : ;;
        7) echo "    доступ домой отложен из-за нехватки памяти" ;;
        *) echo "    [!] доступ домой не поднялся" ;;
    esac
fi

# 5.14. DoH-прокси (шифрованный DNS): демон https_dns_proxy на 127.0.0.1:5053. При активном
# транспорте его подъём + DNS-марку уже сделал DNS-сеттер несущей (doh_apply_dns в up-пути секции
# 5.6) — здесь belt-and-suspenders на случай, если несущая поднималась мимо transport.sh (старый
# фолбэк) или demon не встал. Идемпотентно: без .doh-on/бинаря doh_start сам no-op. Гейт doh_want
# покрывает и АВТО-режим прямых транспортов (стамп в /tmp ставит doh_apply_dns из up-пути секции
# 5.6, т.е. к этому моменту он уже есть). [[doh-direct-modes-backlog]]
prog_now doh
if [ "$REPLAY" = 1 ] && command -v doh_reconcile_retired >/dev/null 2>&1; then
    doh_reconcile_retired 3>&-
fi
if doh_want 2>/dev/null && ! doh_running 2>/dev/null; then
    echo "--- DoH: поднимаю https_dns_proxy (включён/авто, но не запущен) ---"
    # Функция ЗАСОРСЕНА, то есть демон родится в НАШЕМ процессе и унесёт наши дескрипторы:
    # закрываем fd 3 на время вызова (самому heal он нужен только в самом конце).
    doh_start 3>&-
fi
if [ -f ./dns-fwd.sh ] && { [ -s "$ENODIA_STATE/.dns-fwd" ] || [ -s /tmp/.enodia-dns-fwd.desync ] || [ -f /tmp/.enodia-dns-fwd.pending ]; }; then
    sh ./dns-fwd.sh replay held 3>&- >/dev/null || {
        : >> /tmp/.enodia-dns-fwd.pending
        echo "DNS: site rules pending" >&2
    }
fi

# 5.15. Глубина стокового syslog. `/etc` = ramfs ⇒ на КАЖДОМ буте возвращается заводской
# `log_size 1024` (КБ) — кольцо /tmp/messages при обычной болтливости прошивки (odhcpd, hostapd,
# sp_lib, dnsmasq) переполняется примерно за 13 часов. Именно этого не хватило при разборе ночных
# ложных rule-heal 30.07.2026: к утру окно уже прокрутилось, и «трогал ли кто-то фаервол ночью»
# было не проверить. 8 МБ (~4 суток) на 800-МБ железке ничего не стоят. Идемпотентно: если значение
# уже наше — ничего не делаем, syslog-ng не дёргаем.
SYSLOG_KB=8192
if command -v uci >/dev/null 2>&1; then
    _cur=$(uci -q get system.@system[0].log_size 2>/dev/null)
    case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
    if [ "$_cur" -lt "$SYSLOG_KB" ]; then
        echo "--- syslog: расширяю кольцо ${_cur}K -> ${SYSLOG_KB}K ---"
        uci set system.@system[0].log_size="$SYSLOG_KB" 2>/dev/null && \
        uci commit system 2>/dev/null && \
        /etc/init.d/syslog-ng restart >/dev/null 2>&1
    fi
fi

# 5.16. ПРОГРЕВ доменных правил (domain.sh warm). Сеты живут в RAM и после ребута пусты, а
# наполняет их dnsmasq по ipset=-правилам — значит греть можно ТОЛЬКО когда (а) правила уже в
# конфиге демона и (б) есть РАБОЧИЙ upstream. Раньше прогрев стоял сразу за рестартом dnsmasq
# (секция 2), то есть ДО подъёма несущей: на awg он попадал в ещё не договорившийся туннель, а на
# альтах — в туннельный DNS, которого в тот момент не существовало вовсе ⇒ nslookup молча падал и
# домен «мимо VPN» ехал В ТУННЕЛЬ (и наоборот) до первого резолва КЛИЕНТА, а тот с DoH/длинным
# кэшем может не случиться очень долго. Теперь — после транспорта, групп, гео и DoH: upstream
# гарантированно чей-то живой. Пауза — демон успевает начать слушать :53 после последнего рестарта.
prog_now warm
if [ -f ./domain.sh ]; then
    echo "--- domains: прогрев правил (после подъёма транспорта) ---"
    # Вывод БОЛЬШЕ НЕ глушим: прогрев научился отличать «адрес лёг в набор» от «резолв есть, а в
    # наборе пусто», и вторая строчка — единственный след аварии, из-за которой доменные правила
    # молча мертвы. Ждать демона умеет сам верб, `sleep` оставлен страховкой.
    sleep 1
    _warmout=$(sh ./domain.sh warm 2>&1 || true)
    printf '%s\n' "$_warmout"
    # ОТМЕТКА ПРОГРЕВА — ОБЩАЯ СО СТОРОЖЕМ (его `domain_warm_sweep` троттлится по ЭТОМУ файлу, а
    # прогрев тут и там — ОДНА И ТА ЖЕ операция): не отметившись, heal оставлял бы сторожу право
    # повторить её через минуту после себя, форкая nslookup на каждый домен.
    # …НО ТОЛЬКО КОГДА ПРОГРЕВ УДАЛСЯ. Верб всегда возвращает 0, а о промахе говорит СТРОКОЙ («не
    # попал», «не ответил», «ПЕРЕПОЛНЕН») — по ним же судит и сам свип. Отметившись после неудачи,
    # heal запер бы свип на час ровно у тех, ради кого тот написан: у сетей со своим резолвером
    # доменные правила остались бы мертвы (ревью 3, 06.09.2026).
    case "$_warmout" in
        *"не попал"*|*ПЕРЕПОЛНЕН*|*"не ответил"*) echo "domains: прогрев прошёл НЕ ПОЛНОСТЬЮ — отметку не ставлю, сторож повторит" ;;
        *) date +%s > "$DOMWARM_STAMP" 2>/dev/null || true ;;
    esac
fi

# 5.17. ВЕБ-ПАНЕЛЬ, ВТОРОЙ ЗАХОД. Её pidfile живёт в /tmp и гибнет на ребуте, а поднимал панель
# ТОЛЬКО cron (*/5) — ни heal, ни watchdog, ни repair к ней не ходили. Значит после КАЖДОЙ
# загрузки роутера панель была недоступна до ближайшего тика (до 5 минут), и это честно читается
# как «панель не поднимается». Сам ПОДЪЁМ переехал в 0b (в начало: он ничего из этого списка не
# ждёт, а нужен тем раньше, чем хуже прошла загрузка). Здесь заход остаётся и обязателен:
# при живой панели `start` идёт к tls_start + wan_rule_apply, а «доступ снаружи» смывает
# `firewall reload` из awg_setup.sh; плюс это шанс для случая, когда в 0b у br-lan ещё не было
# адреса.
# Гард на адрес br-lan ОБЯЗАТЕЛЕН: LISTEN web-ui.sh берёт из br-lan, а без адреса падает на
# литерал 192.168.31.1, и uhttpd занял бы ЧУЖОЙ адрес НАВСЕГДА — при живом pid start не
# перепривязывается, а лечит только TLS и WAN-правило. Нет адреса ⇒ молчим, cron подхватит.
prog_now panel
if [ -f ./web-ui.sh ] && ip -4 addr show "$(lan_if)" 2>/dev/null | grep -q 'inet '; then
    echo "--- панель: второй заход (TLS + доступ снаружи; сама панель уже поднята в 0b) ---"
    sh ./web-ui.sh start 2>&1 3>&- || true
fi

# 5.17b. THE SERVER LIST'S XRAY ROWS (xray-transport.sh meta-warm → xray-profile-lib.sh::xp_meta_rows). Their cache lives in RAM and
# is keyed by the library too: after a boot and after an update it is empty, and the first «Серверы» paid ~0.3 s a profile (91
# profiles: 20 s on AX3600, walk 19.11.2026). Filled here in the background at the lowest priority, never holding heal. A fill
# still running (a replay during the boot's fill) is asked by its pid's OWN argv: start-stop-daemon's `-x /bin/nice` never matches
# it — nice has become the shell by then (probed on AX3600, review 1) — and a second fill would read every profile again beside
# it. `3>&-` — the caller's fd 3 must not ride into a daemon (as for lists above).
_mw_pid=$(cat /tmp/enodia-xray-meta-warm.pid 2>/dev/null | tr -d ' \r\n')
if [ -n "$_mw_pid" ] && { tr '\000' ' ' < "/proc/$_mw_pid/cmdline"; } 2>/dev/null | grep -q 'xray-transport\.sh meta-warm'; then
    echo "--- xray: список серверов уже прогревается — второй раз не запускаю ---"
elif [ -f "$ENODIA_DIR/xray-transport.sh" ] && [ -x /bin/nice ] && ls "$ENODIA_STATE"/xray-configs/*.json >/dev/null 2>&1; then
    daemon_exec_nofile start-stop-daemon -S -b -m -p /tmp/enodia-xray-meta-warm.pid \
        -x /bin/nice -- -n 19 /bin/sh "$ENODIA_DIR/xray-transport.sh" meta-warm >/dev/null 2>&1 3>&- || true
fi

# 5.18. THE USER'S TASKS («Задачи», tasks.sh). The cron lines are DERIVED from the registry on /data: replayed here on boot and in
# `replay` (a backup import or a reinstall may have brought the registry without the lines). «At boot» is not cron — busybox crond
# has no @reboot — so the boot-time tasks start HERE, LAST: the user's script must find the network, DNS and VPN already up, and
# it must not hold heal (each one in its own background with its own delay; a hanging script is the runner's timeout's business).
# Not in replay: the router did not reboot. Not under «VPN off»: tasks are not VPN, the human's schedule keeps running.
prog_now tasks
if [ -s "$ENODIA_STATE/.stock-svc" ] && [ -f "$ENODIA_DIR/stock-svc.sh" ]; then
    _heal_stock=resume; [ "$REPLAY" != 1 ] || _heal_stock=replay
    sh "$ENODIA_DIR/stock-svc.sh" "$_heal_stock" 2>&1 3>&- || echo "Stock services: restore incomplete"
fi
if [ -f "$ENODIA_DIR/cron-lib.sh" ]; then
    (
        . "$ENODIA_DIR/cron-lib.sh"
        . "$ENODIA_DIR/label-lib.sh"
        command -v cron_module_prune >/dev/null 2>&1 && cron_module_prune
    ) || :
fi
if [ -f "$ENODIA_DIR/tasks.sh" ] && { [ -d "$ENODIA_STATE/tasks" ] || [ -s "$ENODIA_STATE/.stock-svc" ]; }; then
    echo "--- задачи: расписание из настроек ---"
    sh "$ENODIA_DIR/tasks.sh" apply 2>&1 3>&- || true
    [ "$REPLAY" = 0 ] && sh "$ENODIA_DIR/tasks.sh" boot 2>&1 3>&- || true
elif [ -f "$ENODIA_DIR/tasks.sh" ]; then
    sh "$ENODIA_DIR/tasks.sh" reconcile-stock 2>&1 3>&- || true
fi

# The saved rotation policy also applies when restoring settings while VPN is off.
if [ -f "$ENODIA_DIR/clean.sh" ] && [ -f "$ENODIA_STATE/.stocklogs-mode" ]; then
    sh "$ENODIA_DIR/clean.sh" stocklogs-apply 2>&1 3>&- || true
fi

# 5.19. THE STOCK SETTINGS BACKUP (stock-backup.sh). The person turned the stock's copy off to free the flash; a firmware update
# may bring the flag back, and the copy would quietly take megabytes Xray has filled meanwhile — so the person's choice is applied
# again (user's decision 15.10.2026), with an event. Without their marker the verb does nothing. Last: a copier at work (BE6500's
# boot hook) is waited for up to a minute, and nothing above should wait behind it. Not VPN — runs under «VPN off» too.
if [ -f "$ENODIA_DIR/stock-backup.sh" ] && [ -f "$ENODIA_STATE/.stock-backup-off" ]; then
    echo "--- копия настроек прошивки: выключена вами — проверяю, не вернула ли её прошивка ---"
    sh "$ENODIA_DIR/stock-backup.sh" heal 2>&1 3>&- || true
fi

# КОНЕЦ REPLAY. Дальше — только бутовое: диагностический срез в лог и письмо «загрузка OK».
# Первое в переигрыше не нужно, второе было бы ложью (роутер не перезагружался).
if [ "$REPLAY" = 1 ]; then
    if [ "$_ipl_n" = 0 ] && [ -f ./iplist-update.sh ]; then
        daemon_fork_sh "" "$ENODIA_DIR/iplist-update.sh" 3>&-
    fi
    _n_sets=$(ipset list -n 2>/dev/null | grep -c -E '^(awg_|iplist_|grp_|geo_|zapret_)' || true)
    case "$_n_sets" in ''|*[!0-9]*) _n_sets=0 ;; esac
    echo "--- replay: готово (наборов в ядре: $_n_sets) ---"
    _heal_rc=0; _heal_warning=
    if [ "${_heal_mark_failed:-0}" != 0 ] || [ "${_heal_domain_failed:-0}" != 0 ]; then
        _heal_rc=10
        _heal_warning=' Часть правил не применилась. «Починить правила» повторит их установку.'
        echo "$_heal_warning"
    fi
    echo "Переигрыш завершён: наборов в ядре $_n_sets. Подробности — $LOG${_heal_warning:+.$_heal_warning}" >&3
    exit "$_heal_rc"
fi

# 6. Диагностика
# `awg` — ОПЦИОНАЛЬНЫЙ бинарь: на роутере с xray/hy2/byedpi-несущей его нет вовсе, и безусловный
# вызов писал в лог загрузки `./awg: not found` — строку-пустышку, которая в присланном дампе
# читается как «сломался AmneziaWG» и уводит разбор в сторону. Бинарь может лежать и на внешнем
# накопителе (store-lib), поэтому спрашиваем ПУТЬ, а не текущий каталог.
echo "--- awg0 ---"
_awg_bin=$(bin_path awg); [ -n "$_awg_bin" ] || _awg_bin=./awg
if [ -x "$_awg_bin" ]; then "$_awg_bin" show awg0 2>&1 | head -20
else echo "(awg не установлен — несущая не AmneziaWG)"; fi
echo "--- iplist_set ---"
# `head -7` обрезал ровно по строке `Members:` — в отчёте, который присылают тестеры, пул ВСЕГДА
# выглядел пустым (шапка `ipset list` в этой сборке = 7 строк, а на ядре 4.4 в ней ещё и нет
# «Number of entries»). Счёт спрашиваем у владельца (ipset_count из lists-lib.sh, он знает про
# обе формы) в подоболочке — той же формой, что секция 5 выше; следом первые записи как образец.
echo "элементов: $(if [ -f ./lists-lib.sh ]; then . ./lists-lib.sh; ipset_count iplist_set; else echo '?'; fi 2>/dev/null)"
ipset list iplist_set 2>&1 | head -14
echo "--- ip rule ---"
ip rule show
echo "--- FORWARD (first 5) ---"
iptables -L FORWARD -v -n | head -5

# 7. Вердикт + письмо (1 раз за boot — heal под локом, спама не будет).
#    Ждём handshake до 25 сек, как switch-vpn, чтобы не слать ложный
#    «не поднялся», пока туннель ещё договаривается с VPS.
echo "--- verdict ---"
NOTIFY_EVENT="$ENODIA_DIR/events.sh"
# THROTTLE бутового письма. Раньше стоял 0 = «без ограничения», и это было ВЕРНО, пока держалась
# посылка «heal бывает 1×/boot». Она мертва с тех пор, как сторож научился снимать heal-лок:
# теперь за один бут heal проходит вердикт СКОЛЬКО УГОДНО раз. Единственной защитой оставался
# маркер /tmp/enodia-heal.reason, а он гоночный — сторож пишет его раз в 2 мин, heal УДАЛЯЕТ на
# вердикте, и прогон, попавший в зазор, отправлял письмо (замерено на AX3600 16.08.2026).
# 6 часов не ломают смысл «раз за загрузку»: отметки throttle лежат в /tmp и гибнут с ребутом,
# то есть первое письмо после КАЖДОЙ загрузки проходит сразу, как и задумано.
BOOT_MAIL_THROTTLE=21600
# Порядок: сперва НАШ awg, потом системный wg (инвариант «handshake читает awg, НЕ wg» —
# wg_bin() в transport-awg.sh; обычный wg не понимает A-параметры AmneziaWG).
WG=""
[ -x "$ENODIA_BIN/awg" ] && WG="$ENODIA_BIN/awg"
[ -z "$WG" ] && command -v wg >/dev/null 2>&1 && WG=wg

hs=0
if ip link show awg0 >/dev/null 2>&1 && [ -n "$WG" ]; then
    i=0
    while [ $i -lt 25 ]; do
        hs=$($WG show awg0 latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')
        case "$hs" in ''|*[!0-9]*) hs=0 ;; esac
        [ "$hs" -gt 0 ] && [ "$(age_since "$hs")" -lt 300 ] && break
        sleep 1; i=$((i+1))
    done
fi

# При xray-транспорте вердикт по здоровью Xray (awg0 может не давать handshake,
# если awg заблокирован и держится лишь как тёплый резерв). hs>0 трактуется ниже
# как «VPN жив» -> boot-ok; иначе boot-fail.
heal_t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
[ -z "$heal_t" ] && heal_t=awg
# The protocol's name for the mail — its owner's (transport.sh label); without the owner, the identifier.
tlabel=$(sh "$ENODIA_DIR/transport.sh" label "$heal_t" 2>/dev/null) && [ -n "$tlabel" ] || tlabel=$heal_t
if [ "$heal_t" != "awg" ] && [ -f "$ENODIA_DIR/transport.sh" ]; then
    # tunnel-транспорт (xray/hy2/…): живость берём от health активного транспорта (через
    # оркестратор), а не от awg0-handshake (awg может быть лишь тёплым резервом).
    if "$ENODIA_DIR/transport.sh" health "$heal_t" >/dev/null 2>&1; then hs=$(date +%s); else hs=0; fi
fi
# Имя активного конфига для письма зависит от НЕСУЩЕГО транспорта: tunnel несёт свой
# .<t>-active (xray → .xray-active), а .active — лишь тёплый awg-резерв (иначе письмо
# назвало бы не тот конфиг). «Handshake» — термин awg; у tunnel его нет (живость от health-пробы).
if [ "$heal_t" != "awg" ]; then
    # Тот же `?`, что и в awg-ветке ниже: пустое имя даёт «Конфиг: Xray » с хвостовым пробелом.
    _hl_acta=$(cat "$ENODIA_STATE/.$heal_t-active" 2>/dev/null | tr -d '\r')
    active="$tlabel ${_hl_acta:-?}"
else
    # Пустой `.active` («имя неизвестно») дал бы в письме «Конфиг: AmneziaWG » с хвостовым
    # пробелом — знак вопроса честнее и совпадает с тем, что печатают status.sh и dump.sh.
    _hl_act=$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d '\r')
    active="AmneziaWG ${_hl_act:-?}"
fi
NF_LANG=$(nf_lang)   # язык boot-письма (панельный pref); ru-ветки ниже — байт-в-байт прежние
[ ! -f "$ENODIA_STATE/.killswitch" ] || ks_notice
# ВНЕПЛАНОВЫЙ прогон: сторож снял наш лок, потому что awg0 физически исчез (см. HEAL_REASON в
# watchdog.sh). Роутер НЕ перезагружался, а бутовое письмо читается ровно как «он сам
# ребутнулся» — тот же ложный сигнал, из-за которого `vpn-toggle repair` лок не снимает вовсе
# ([[ruleheal-pseudo-reboot-emails]]). Работу делаем полностью, письмо о ЗАГРУЗКЕ глушим: про
# падение и восстановление awg0 сторож пишет сам (пара «awg0 упал» → «VPN восстановлен»).
HEAL_REASON=/tmp/enodia-heal.reason
# Судим по ФАКТУ файла, а не по его содержимому. Сторож причину пишет всегда, но маркер кладут и
# руками (снял лок, гоняю heal на живом роутере) — а пустой файл, созданный `: >`, прежнее условие
# `[ -n "$heal_why" ]` не ловило, и письмо «загрузка OK» уходило при том, что роутер не
# перезагружался. Проверено 08.08.2026 на себе: ложное письмо в 00:43.
_heal_unplanned=0
[ -e "$HEAL_REASON" ] && _heal_unplanned=1
heal_why=$(cat "$HEAL_REASON" 2>/dev/null | tr -d ' \r\n')
rm -f "$HEAL_REASON" 2>/dev/null
[ "$_heal_unplanned" = 1 ] && [ -z "$heal_why" ] && heal_why="вручную"
if [ -n "$heal_why" ]; then
    echo "verdict: внеплановый прогон (причина: $heal_why) — бутовое письмо не шлю, о событии сообщает watchdog"
    NOTIFY_EVENT=""
fi
# Транспорта нет вовсе (установка «только панель»): вердикт про несущую бессмыслен, а письмо
# «после загрузки VPN НЕ поднялся» на роутере, где VPN ещё не настраивали, — прямая дезинформация.
# Гасим и вердикт, и письмо; вернутся сами, как только человек выберет транспорт в панели.
if skip_vpn; then
    if [ "$vpn_off" = 1 ]; then
        echo "verdict: VPN выключен — роутер работает напрямую, включить в панели :8088"
    else
        echo "verdict: транспорт не настроен — роутер работает напрямую, настройка в панели :8088"
    fi
    NOTIFY_EVENT=""
fi
# ...и ровно то же, когда транспорт ВЫБРАН, а поднять его нечем (импорт бэкапа с другого роутера,
# см. 0a+): «после загрузки VPN НЕ поднялся» отправляет человека искать поломку там, где её нет.
# Письмо про этот случай — за сторожем (ключ transport-missing, раз в сутки; он же отличает «нет
# программы» от «нет конфига»), и второй голос отсюда был бы дублем: вердикт печатаем, письмо гасим.
if [ "$active_ready" = 0 ]; then
    echo "verdict: транспорт $active_t выбран, но поднять его нечем (нет программы/конфига) — настройка в панели :8088"
    NOTIFY_EVENT=""
fi
if [ -f "$NOTIFY_EVENT" ]; then
    if [ "$hs" -gt 0 ]; then
        age=$(age_since "$hs")
        ip=$(probe_ext_ip "" 5)
        if [ "$heal_t" != "awg" ]; then hs_line="Проверка связи: OK"; else hs_line="Handshake: ${age} сек назад"; fi
        if [ "$NF_LANG" = en ]; then
            if [ "$heal_t" != "awg" ]; then hs_line="Link check: OK"; else hs_line="Handshake: ${age} s ago"; fi
        fi
        echo "verdict: VPN up (транспорт $heal_t)"
        if [ "$NF_LANG" = en ]; then
            sh "$NOTIFY_EVENT" emit boot-ok "$BOOT_MAIL_THROTTLE" "BE7000: boot OK, VPN up" \
"After startup/reboot the router brought the tunnel up.
Config: ${active:-?}. ${hs_line}.
External IP: ${ip:-unknown}.

(This email is sent once per boot — if the router rebooted on its own,
that's a signal: power spike, crash, or someone rebooted it.)" >/dev/null 2>&1
        else
            sh "$NOTIFY_EVENT" emit boot-ok "$BOOT_MAIL_THROTTLE" "BE7000: загрузка OK, VPN поднят" \
"После запуска/перезагрузки роутер поднял туннель.
Конфиг: ${active:-?}. ${hs_line}.
Внешний IP: ${ip:-неизвестен}.

(Письмо приходит раз за загрузку — если роутер ребутнулся сам,
это сигнал: скачок питания, краш или кто-то перезагрузил.)" >/dev/null 2>&1
        fi
    else
        if [ "$heal_t" != "awg" ]; then
            # Несущая xtun (общий hev/tun2socks) — у всех альт-транспортов (xray/hy2). Для
            # них даём деталь по xtun; для прочих tunnel с иным tun-именем — обобщённо.
            if { [ "$heal_t" = "xray" ] || [ "$heal_t" = "hy2" ]; } && ip link show xtun >/dev/null 2>&1; then
                carrier_state="xtun есть, но проба egress не прошла"
                [ "$NF_LANG" = en ] && carrier_state="xtun exists but egress probe failed"
            elif [ "$heal_t" = "xray" ] || [ "$heal_t" = "hy2" ]; then
                carrier_state="xtun не создан"
                [ "$NF_LANG" = en ] && carrier_state="xtun not created"
            else
                carrier_state="несущая $tlabel не поднялась"
                [ "$NF_LANG" = en ] && carrier_state="$tlabel carrier did not come up"
            fi
            echo "verdict: $heal_t down ($carrier_state)"
            if [ "$NF_LANG" = en ]; then
                sh "$NOTIFY_EVENT" emit boot-fail "$BOOT_MAIL_THROTTLE" "BE7000: VPN did NOT come up after boot" \
"heal.sh ran, but transport $tlabel did not come up ($carrier_state).
Config: ${active:-?}. Traffic to listed sites is not flowing right now.
Check via SSH: cat /tmp/enodia-startup.log; sh $ENODIA_BOOT/boot.sh status.sh test

${KS_EN:-(If the VPS is simply dead — the watchdog will switch the router to
direct mode within 2 min and send its own email.)}" >/dev/null 2>&1
            else
                sh "$NOTIFY_EVENT" emit boot-fail "$BOOT_MAIL_THROTTLE" "BE7000: после загрузки VPN НЕ поднялся" \
"heal.sh отработал, но транспорт $tlabel не поднялся ($carrier_state).
Конфиг: ${active:-?}. Трафик к сайтам из списка сейчас не идёт.
Загляните по SSH: cat /tmp/enodia-startup.log; sh $ENODIA_BOOT/boot.sh status.sh test

${KS_RU:-(Если VPS просто мёртв — watchdog в ближайшие 2 мин переведёт роутер
в прямой режим и пришлёт своё письмо.)}" >/dev/null 2>&1
            fi
        else
            if ip link show awg0 >/dev/null 2>&1; then awg0_state="есть, но handshake не пришёл"; else awg0_state="не создан"; fi
            if [ "$NF_LANG" = en ]; then
                if ip link show awg0 >/dev/null 2>&1; then awg0_state="exists but no handshake"; else awg0_state="not created"; fi
            fi
            echo "verdict: awg0 down ($awg0_state)"
            if [ "$NF_LANG" = en ]; then
                sh "$NOTIFY_EVENT" emit boot-fail "$BOOT_MAIL_THROTTLE" "BE7000: VPN did NOT come up after boot" \
"heal.sh ran, but the tunnel did not come up (awg0: $awg0_state).
Config: ${active:-?}. Traffic to listed sites is not flowing right now.
Check via SSH: cat /tmp/enodia-startup.log; sh $ENODIA_BOOT/boot.sh status.sh test

${KS_EN:-(If the VPS is simply dead — the watchdog will switch the router to
direct mode within 2 min and send its own email.)}" >/dev/null 2>&1
            else
                sh "$NOTIFY_EVENT" emit boot-fail "$BOOT_MAIL_THROTTLE" "BE7000: после загрузки VPN НЕ поднялся" \
"heal.sh отработал, но туннель не поднялся (awg0: $awg0_state).
Конфиг: ${active:-?}. Трафик к сайтам из списка сейчас не идёт.
Загляните по SSH: cat /tmp/enodia-startup.log; sh $ENODIA_BOOT/boot.sh status.sh test

${KS_RU:-(Если VPS просто мёртв — watchdog в ближайшие 2 мин переведёт роутер
в прямой режим и пришлёт своё письмо.)}" >/dev/null 2>&1
            fi
        fi
    fi
fi

# A boot run that raised the carrier and got to its end has replayed everything a first start owes (transport.sh arms
# .carrier-replay): left in place, the mark made the next switch — often a watchdog failover — replay it all again.
heal_replay_debt_paid() {
    [ "$REPLAY" = 0 ] && [ "${_heal_up_ok:-0}" = 1 ] && ! skip_vpn && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    rm -f "$ENODIA_STATE/.carrier-replay"
    [ "${_heal_mark_failed:-0}" = 0 ] || [ ! -f "$ENODIA_DIR/events.sh" ] ||
        sh "$ENODIA_DIR/events.sh" add replay-warn 1800 'Часть правил не применилась. «Починить правила» повторит их установку.' >/dev/null 2>&1 || :
}
heal_replay_debt_paid

# Прогон ДОШЁЛ до конца ⇒ переписываем лок с «done»: он остаётся отметкой «heal в эту загрузку
# отработал», и теперь её видно ОТДЕЛЬНО от «держатель был убит на полпути» (см. проверку вверху).
# Leave the existing bounded boot retry armed after a domain restore failure.
[ "${_heal_domain_failed:-0}" = 0 ] || exit 1
[ "$REPLAY" = 0 ] && echo "done $(date 2>/dev/null)" > "$LOCK" 2>/dev/null
echo "===== heal.sh done $(date) ====="
