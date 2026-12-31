#!/bin/sh
# gh-update.sh — апдейтер с GitHub (Ф4). Скачивает код и бинари из ПУБЛИЧНОГО репо
# Axel173/enodia (дефолт и его история — в блоке REPO ниже). На роутере НЕТ
# ПК-источника бинарей, поэтому смена набора протоколов (proto-install.sh) и обновление кода
# идут отсюда.
#
# ДВА ПУТИ, И ОНИ РАЗНЫЕ. Бинари протоколов — поштучно из папки `bin/` (fetch-bin, «Компоненты»).
# Код — ОДНИМ ПОДПИСАННЫМ ПАКЕТОМ (`apply`, блок «ПАКЕТНОЕ ОБНОВЛЕНИЕ» ниже): проверить подпись,
# скачать, сверить, распаковать в ОЗУ и отдать установщику ИЗ ПАКЕТА. Пофайлового обновления кода
# (94 запроса, удаления не приезжали, апдейтер обновлял сам себя) больше нет.
#
# ПОЧЕМУ так / грабли:
#   * curl -fsSL к raw.githubusercontent.com на роутере РАБОТАЕТ (установщик так же качает
#     RE_FILTER_URL). При живом VPN запрос идёт через туннель (Fastly-IP в iplist), при
#     мёртвом — напрямую (safety_off делает DNS публичным). Сетевой сбой не фатален.
#   * Замена файла НЕ роняет демоны (они в RAM) и НЕ перезапускает их — после apply нужен
#     repair/ребут. Авто-switch НЕ делаем.
#   * Защита от ДАУНГРЕЙДА: публичный репо может ОТСТАВАТЬ от рантайма роутера (на роутере
#     бывают НЕвыпущенные dev-скрипты). apply обновляет ТОЛЬКО если CODE релиза > local CODE;
#     нет описания релиза → отказ (не «обновляем в ноль»).
#   * Бинарь качаем в .dl, проверяем (ELF-magic + размер + sha256 из ПОДПИСАННОГО манифеста — он едет
#     в пакете кода), atomic mv — обрыв закачки не оставит полу-файл вместо рабочего бинаря.
#   * rm живёт ЗДЕСЬ, в .sh на роутере (PS-guard ложно блокирует литерал rm в SSH-командах).
#   * busybox этого роутера БЕЗ od/hexdump → ELF-magic сверяем через printf '\177ELF' + cmp.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Резидентный бутстрап — цель всех cron-строк. Апдейтеру он нужен ровно затем, чтобы передать его
# путь установщику пакета (тот пересобирает бутстрап из свежего кода через install.sh).
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
# The same directory inode locks fetches and cleanup. Its body is group-writable only
# by the dedicated fetch identity. Ordinary nobody services do not have that group.
GH_WAN_DIR=/tmp/enodia-gh-fetch
GH_WAN_BODY="$GH_WAN_DIR/body"
GH_WAN_UID=65534
GH_WAN_GID=64554
# THE TICK'S GATE: the watchdog's `fetch-reap` leaves before the libraries when no fetch left anything — no body, no desync daemon of a
# fetch, no work directory (its sweep, gh_tmp_sweep), no exemption rule. A table that does not read is not «no rule»: the full way.
gh_fetch_left() {
    for _gfl in "$GH_WAN_BODY" /tmp/enodia-byedpi-fetch.pid /tmp/enodia-byedpi-fetch.users /tmp/enodia-byedpi-fetch.log \
        /tmp/enodia-gh.* /tmp/enodia-gh-work/enodia-gh.*; do
        if [ -e "$_gfl" ] || [ -L "$_gfl" ]; then return 0; fi
    done
    _gfl=$(iptables -t mangle -S OUTPUT 2>/dev/null) || return 0
    case "$_gfl" in *enodia-byedpi-fetch*) return 0 ;; esac
    return 1
}
if [ "$1" = fetch-reap ] && ! gh_fetch_left; then exit 0; fi
gh_wan_rule() {
    iptables -t mangle "$1" OUTPUT -m owner --uid-owner "$GH_WAN_UID" --gid-owner "$GH_WAN_GID" \
        -m comment --comment enodia-byedpi-fetch -j RETURN
}
gh_wan_has_rule() {
    local rules
    rules=$(iptables -t mangle -S OUTPUT) || return 2
    printf '%s\n' "$rules" | grep -qE ' --comment "?enodia-byedpi-fetch"? '
}
gh_wan_ensure() {
    gh_wan_has_rule
    case "$?" in
        0) return 0 ;;
        1) gh_wan_rule -I >&2 ;;
        *) return 1 ;;
    esac
}
gh_wan_clean() {
    rm -f "$GH_WAN_BODY" || return 1
    gh_wan_has_rule
    case "$?" in
        1) return 0 ;;
        0) gh_wan_rule -D >&2 || return 1 ;;
        *) return 1 ;;
    esac
    # A duplicate or a concurrent firewall writer can leave the tag in place.
    # Let the next reap retry so one watchdog/heal call has a fixed bound.
    gh_wan_has_rule
    [ "$?" -eq 1 ] && return 0
    echo "Не удалось подтвердить снятие правила прямой загрузки с GitHub" >&2
    return 1
}
gh_wan_run() {
    local end=${GH_CHECK_END:-${GH_FETCH_DEADLINE:-}} now
    command -v flock >/dev/null 2>&1 || { echo "Нет flock — прямой канал GitHub недоступен" >&2; return 1; }
    mkdir -m 0711 "$GH_WAN_DIR" 2>/dev/null || :
    [ ! -L "$GH_WAN_DIR" ] && [ -d "$GH_WAN_DIR" ] &&
        [ "$(stat -c '%a:%u' "$GH_WAN_DIR" 2>/dev/null)" = "711:$(id -u)" ] || return 1
    (
        # FD 9 stays open in the foreground curl as well as this round.
        while ! flock -n 9; do
            [ "$1" = reap ] && exit 0
            now=$(uptime_s)
            # Detached callers have a separate 60 s admission budget.
            [ -n "$end" ] || end=$((now + 60))
            if [ "$now" -ge "$end" ] || [ "$now" -eq 999999999 ]; then
                gh_code_note busy
                exit 1
            fi
            sleep 1
        done
        if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
        [ "$1" != reap ] || { gh_wan_clean; exit $?; }
        trap 'gh_wan_clean || echo "Не удалось снять правило прямой загрузки с GitHub" >&2' EXIT
        trap 'exit 1' INT TERM HUP PIPE
        echo "GitHub по обычному маршруту не отвечает — пробую через WAN напрямую" >&2
        "$@"
    ) 9<"$GH_WAN_DIR"
}
# Репозиторий-источник. Override: строка `владелец/репо` в $ENODIA_STATE/.gh-repo — ею тестовый
# роутер переключается на черновой репозиторий, не трогая код. Форму ПРОВЕРЯЕМ: кривая строка
# построила бы URL, который просто не резолвится, и отказ читался бы как «нет сети».
# Обрезаем ТОЛЬКО обрамляющие пробелы, а не все подряд (у соседних `.gh-ref`/`.gh-bin-tag` стоит
# `tr -d ' \r\n'`, и здесь это ловушка): «Axel173/enodia test» склеилось бы в «Axel173/enodiatest»
# — синтаксически верное, но ЧУЖОЕ имя, и опечатка увела бы источник кода молча. Пробел внутри
# обязан отвергаться гардом ниже, а не исправляться.
# GH_READ — the verbs the Components screen asks on every opening. They answer from the installed files alone, so they neither read
# where the source is nor make or sweep a workspace in /tmp: that was most of their cost. The sweep stays with every other verb.
case "${1:-}" in bin-meta-all|bin-status|bin-stale|bin-staged|bin-arch|module-staged) GH_READ=1 ;; *) GH_READ=0 ;; esac
# fetch-reap still sweeps local state and restores WAN routing.
GH_REMOTE=0
[ "$GH_READ" = 0 ] && [ "${1:-}" != fetch-reap ] && GH_REMOTE=1
REPO=
[ "$GH_REMOTE" = 0 ] || REPO=$(cat "$ENODIA_STATE/.gh-repo" 2>/dev/null | tr -d '\r\n' | sed 's/^[ 	]*//; s/[ 	]*$//')
# `..` отвергаем отдельно: точки в именах GitHub законны, но `../x` проходит проверку формы и
# строит URL, который сервер РАЗЫМЕНУЕТ в чужой путь — то есть код приехал бы не из того места,
# что написано в файле, и по логу это выглядело бы нормально.
case "$REPO" in ''|*[!A-Za-z0-9._/-]*|/*|*/|*/*/*|*..*) REPO= ;; */*) : ;; *) REPO= ;; esac
# Дефолт — `Axel173/enodia` с релиза 1.0.0. Из этой переменной живёт НЕ ТОЛЬКО проверка обновлений: по ней же
# `fetch-bin` тянет бинари, то есть «Компоненты» в панели ⇒ дефолт переключали ОДНОЙ строкой в момент публикации, когда в
# репо уже лежат `bin/` и релиз (замер AX3600 30.08.2026: с пустым репо в дефолте `fetch-bin awg` получал 404 и протокол
# не ставился вовсе), вместе с пользовательскими ссылками в README/notify.sh/панели.
[ -n "$REPO" ] || REPO="Axel173/enodia"
# Ветка/тег источника. Override: положить строку в $ENODIA_STATE/.gh-ref (напр. v0.4.0).
GH_REF=
[ "$GH_REMOTE" = 0 ] || GH_REF=$(cat "$ENODIA_STATE/.gh-ref" 2>/dev/null | tr -d ' \r\n'); [ -n "$GH_REF" ] || GH_REF=main
RAW="https://raw.githubusercontent.com/$REPO/$GH_REF"
# --- ОТКУДА БЕРЁМ БИНАРИ: из папки `bin/` через raw; ассет релиза — РЕЗЕРВНЫЙ канал. ---------
# Байты у всех каналов ОДНИ И ТЕ ЖЕ — файл `bin/<арка>/<имя>.user` этого репозитория; а КАКИЕ байты верны, решает
# не канал, а sha256 из манифеста бинарей в ПОДПИСАННОМ пакете кода (разбор — у BM_FILE ниже). Каналы по очереди:
# дерево репо НА ТЕГЕ установленного релиза (TAG= в VERSION пакета: неизменно, там ровно подписанные сборки), ветка
# источника $GH_REF (на ней те же, пока бинарь не пересобрали к следующему релизу) и ассет тега `bin` — плоское имя
# `<арка>-<файл>.user` (в релизах нет папок); тег `bin` переносится при обновлении бинарей, к версии кода он
# отношения не имеет.
#
# ПОПРАВКА 30.08.2026 — чтобы не решить это второй раз неверно. Здесь стояло «ассет ОСНОВНОЙ,
# raw защищается от массовой закачки бинарей», со ссылкой на замер 17.08.2026 (AX3600: raw дал
# 429 на `bin/arm64/amneziawg-go.user`, тот же файл ассетом приехал за 1.05 с). ЗАМЕРЕН был
# только сам факт; ПРИЧИНА была ДОГАДКОЙ, и она неверна: в тот день шла глобальная авария
# GitHub (13:28–21:15 UTC, ~7.5 ч), при которой загрузка raw-контента и архивов шла с ~50%
# ошибок. То есть 429 — почти наверняка сброс нагрузки во время аварии, а не наш «скрейпинг».
# КОНТРЗАМЕР 30.08.2026: десять бинарей подряд (16 МБ) с raw — ВСЕ 200, суммарно 5.6 с, ни
# одного 429. Рейт-лимита на такой объём у raw нет.
# ⇒ Порядок вернулся к прежнему: сперва raw, ассет — резерв на случай аварии (в тот день
# работал именно он). Ассеты при этом можно НЕ ЗАЛИВАТЬ вовсе: отсутствующий ассет = 404, а
# отказом (`gh_code_refused`) считаются только 429/403 ⇒ цикл спокойно уходит дальше. Понадобится
# запасной канал — залил тег `bin`, и он включился сам, без обновления роутеров.
GH_BIN_TAG=
[ "$GH_REMOTE" = 0 ] || GH_BIN_TAG=$(cat "$ENODIA_STATE/.gh-bin-tag" 2>/dev/null | tr -d ' \r\n'); [ -n "$GH_BIN_TAG" ] || GH_BIN_TAG=bin
GH_REL="https://github.com/$REPO/releases/download/$GH_BIN_TAG"
# Надёжная закачка с raw.githubusercontent ЧЕРЕЗ VPN. ВАЖНО (поймано на железе 2026-06-16):
# у raw.githubusercontent.com 4 anycast-IP (185.199.108-111.133), ВСЕ в iplist_set → идут через
# VPN/VPS. Часть anycast-узлов через VPS «мёртвая»: TCP-connect к ним УСПЕШЕН и быстрый
# (t_connect≈0.03с), но дальше соединение МОЛЧИТ (данные не идут). Поэтому --connect-timeout НЕ
# спасает (connect-то прошёл!), curl коммитится на мёртвый IP и висит до --max-time, не пробуя
# живые, а --retry переснимает тот же набор → закачка «то идёт, то нет» (лотерея, какой IP DNS
# отдал первым; замер: .110.133 мёртв, .108/.109/.111 живы). Решение — gh_get(): ЯВНО перебираем
# известные IP (--resolve) до первого живого + рубим «молчащее» соединение через --speed-time.
CURL_TIMEOUT=150
# Опции ОДНОЙ попытки. --speed-limit/--speed-time — главное: рубит соединение, которое
# подключилось, но отдаёт <4 КБ/с дольше 8с (мёртвый узел = 0 Б/с → обрыв за 8с). connect-timeout
# на случай реально недоступного узла. БЕЗ --retry: перебор IP делает gh_get сам (curl --retry
# переснял бы тот же набор и мог снова сесть на мёртвый IP).
CURL_OPTS="--connect-timeout 8 --speed-limit 4096 --speed-time 8"
GH_CHECK_END=
GH_RAW_HOST=raw.githubusercontent.com
GH_RAW_IPS="185.199.108.133 185.199.109.133 185.199.110.133 185.199.111.133"
# Хосты, на которые уезжает РЕДИРЕКТ за ассетом релиза (сам запрос идёт на github.com по DNS).
# Замерено: они резолвятся в ТЕ ЖЕ четыре anycast-адреса, что и raw, — значит и болезнь та же
# («узел подключился и молчит»), и лечится тем же списком. Имён два: GitHub отдаёт то одно, то
# другое; пиним оба, незадействованное просто не встретится.
GH_ASSET_HOSTS="release-assets.githubusercontent.com objects.githubusercontent.com"
# The first HTTPS request for an asset goes to github.com before its anycast redirect.
GH_WEB_IPS="140.82.121.4 140.82.112.4 140.82.114.3"

# --- ЧТО ИМЕННО ОТВЕТИЛ GITHUB. Отдельный слой, потому что вопрос «почему не скачалось» имеет
# РАЗНЫЕ ответы с разными действиями человека, а раньше все они схлопывались в одну строку
# «не скачался (сеть/нет места?)». Поймано на железе AX3600 17.08.2026: raw.githubusercontent
# ответил 429 (ограничение по частоте — за день сделали десяток чистых установок с одного
# внешнего адреса), панель написала «Часть компонентов не установилась», и в логе не было НИ
# ОДНОГО намёка, что ждать надо минут десять, а не чинить сеть.
# Состояние держим В ФАЙЛЕ, а не в переменной: закачку fetch_bin гоняет в ФОНОВОЙ подоболочке
# (`gh_get … &` ради строк прогресса), а присваивание оттуда наружу не возвращается.
# ЛИЧНЫЙ РАБОЧИЙ КАТАЛОГ ПРОЦЕССА для мелких времянок (этот код ответа, суммы, пробы, сверка) — `mktemp -d`: 0700 и
# непредсказуемое имя. Прежние `/tmp/.enodia-gh-*.$$` угадывались по pid: процесс nobody (dnsmasq, пробы десинка) мог
# заранее положить туда СВОЙ файл сумм и переписать его после закачки (бинарь-подмена при «сумма сошлась») или симлинк,
# по которому root обрезал бы чужой файл (класс закрыт у подписи и пакета в ревью ветки pkg-update, круг 2; здесь — его
# соседи). An inherited claim keeps the workspace alive even if its parent is killed.
GH_TMP_BASE=/tmp
case "$1" in receipt|receipt-repo) GH_TMP_BASE=${GH_RECEIPT_TMP:-$GH_TMP_BASE} ;; esac
GH_TMP_ROOT="$GH_TMP_BASE/enodia-gh-work"
GH_TMP_PREFIX="$GH_TMP_ROOT/enodia-gh"
GH_TMP_MARK=.enodia-gh-owner
gh_tmp_root() {
    [ ! -L "$GH_TMP_BASE" ] && [ "$(readlink -f "$GH_TMP_BASE")" = "$GH_TMP_BASE" ] || return 1
    [ ! -L "$GH_TMP_ROOT" ] || return 1
    [ -d "$GH_TMP_ROOT" ] || { [ "$1" = create ] && mkdir -m 700 "$GH_TMP_ROOT" 2>/dev/null; }
    [ ! -L "$GH_TMP_ROOT" ] && [ -d "$GH_TMP_ROOT" ] &&
        [ "$(stat -c '%a:%u' "$GH_TMP_ROOT" 2>/dev/null)" = "700:$_gh_tmp_uid" ]
}
gh_tmp_delete() (
    [ ! -L "$1/$GH_TMP_MARK" ] && [ -f "$1/$GH_TMP_MARK" ] || exit 1
    case "$(cat "$1/$GH_TMP_MARK" 2>/dev/null)" in
        flock)
            [ ! -L "$1" ] && [ -d "$1" ] || exit 1
            exec 8<"$1" || exit 1
            flock -n 8 || exit 1 ;;
        mkdir)
            mkdir "$1/.reap" 2>/dev/null || exit 1
            for _gt_child in "$1"/.child.*; do
                [ -d "$_gt_child" ] || continue
                if kill -0 "${_gt_child##*.}" 2>/dev/null; then
                    rmdir "$1/.reap"
                    exit 1
                fi
            done ;;
        *) exit 1 ;;
    esac
    rm -rf "$1"
)
gh_tmp_sweep() {
    local _gts_dir _gts_name _gts_pid _gts_random _gts_mtime _gts_ps _gts_dir_mode
    [ "$GH_READ" = 0 ] || return 0
    [ ! -L "$GH_TMP_BASE" ] && [ "$(readlink -f "$GH_TMP_BASE")" = "$GH_TMP_BASE" ] || return 0
    set -- "$GH_TMP_BASE"/enodia-gh.*
    if gh_tmp_root read; then set -- "$@" "$GH_TMP_PREFIX".*; fi
    for _gts_dir do
        [ ! -L "$_gts_dir" ] && [ -d "$_gts_dir" ] || continue
        _gts_name=${_gts_dir##*/enodia-gh.}
        _gts_pid=${_gts_name%%.*}; _gts_random=${_gts_name##*.}
        case "$_gts_random" in *[!A-Za-z0-9]*) continue ;; esac
        [ "${#_gts_random}" = 6 ] || continue
        _gts_dir_mode=$(stat -c '%a:%u' "$_gts_dir" 2>/dev/null)
        [ "$_gts_dir_mode" = "700:$_gh_tmp_uid" ] || continue
        if [ "$_gts_pid" = "$_gts_name" ]; then
            # The old format had no PID. Only reclaim old empty directories, and defer while another updater is alive.
            _gts_mtime=$(stat -c '%Y' "$_gts_dir" 2>/dev/null)
            case "$_gts_mtime" in ''|*[!0-9]*) continue ;; esac
            command -v age_since >/dev/null 2>&1 && [ "$(age_since "$_gts_mtime")" -gt 86400 ] || continue
            _gts_ps=$(ps w 2>/dev/null) || continue
            printf '%s\n' "$_gts_ps" | awk -v owner="$$" '$1 != owner && /[g]h-update\.sh([[:space:]]|$)/ { live=1 } END { exit !live }' && continue
            rmdir "$_gts_dir" 2>/dev/null || :
        else
            case "$_gts_pid" in ''|0*|*[!0-9]*) continue ;; esac
            [ "$_gts_name" = "$_gts_pid.$_gts_random" ] || continue
            kill -0 "$_gts_pid" 2>/dev/null && continue
            case "$_gts_dir" in
                "$GH_TMP_ROOT"/*)
                    gh_tmp_delete "$_gts_dir" 2>/dev/null || rmdir "$_gts_dir" 2>/dev/null || : ;;
                *) rmdir "$_gts_dir" 2>/dev/null || : ;;
            esac
        fi
    done
}
gh_tmp_create() {
    local dir mode=mkdir
    gh_tmp_root create || return 1
    dir=$(mktemp -d "$GH_TMP_PREFIX.$$.XXXXXX" 2>/dev/null) || return 1
    if command -v flock >/dev/null 2>&1; then
        exec 8<"$dir" || return 1
        flock -n 8 || return 1
        mode=flock
    fi
    printf '%s\n' "$mode" > "$dir/$GH_TMP_MARK" || return 1
    GH_TMP=$dir
    GH_TMP_MODE=$mode
}
gh_code_reset() { : > "$GH_CODE_FILE" 2>/dev/null; }
gh_code_note() {
    case "$1" in ''|000) return 0 ;; esac   # 000 = не соединились, это не ответ сервера
    # УСПЕШНЫЙ код причиной ОТКАЗА не бывает, а попасть сюда может: `--speed-time` рубит закачку,
    # которая началась (заголовок 200 уже пришёл) и замолчала на середине — curl отдаёт rc=28 и
    # http_code=200. Запиши мы его, и оборванный на полпути бинарь объяснялся бы человеку строкой
    # «GitHub ответил HTTP 200». Молчим — пусть говорит вызвавший («нет связи/нет места»).
    case "$1" in [123]??) return 0 ;; esac
    # Отказ ПО ЧАСТОТЕ старше прочих кодов: перебор anycast-IP и второго пути даёт после него
    # 404/000, и «последний увиденный код» затёр бы единственный, который что-то объясняет.
    case "$(cat "$GH_CODE_FILE" 2>/dev/null)" in 429|403) return 0 ;; esac
    printf '%s' "$1" > "$GH_CODE_FILE" 2>/dev/null
}
gh_code_get() { cat "$GH_CODE_FILE" 2>/dev/null; }
# Человеческая причина по коду; пусто = сказать нечего (обычный сетевой сбой, пусть говорит вызвавший).
gh_code_reason() {
    case "$1" in
        busy) echo "Другая проверка обновления уже идёт" ;;
        429) echo "GitHub ограничил скачивание с вашего внешнего адреса (HTTP 429, слишком много обращений) — подождите 10-15 минут и повторите" ;;
        403) echo "GitHub отказал в выдаче файла (HTTP 403) — как правило, то же ограничение по частоте; подождите и повторите" ;;
        404) echo "на GitHub нет файла по этому пути (HTTP 404)" ;;
        5??) echo "GitHub отвечает ошибкой $1 — это на его стороне, повторите позже" ;;
        ''|000) echo "" ;;
        *)   echo "GitHub ответил HTTP $1" ;;
    esac
}
# «Сеть жива, но качать не дадут» — вердикт, при котором не пробуем другое доверие TLS или
# сменой маршрута. Это также останавливает перебор узлов.
gh_code_refused() { case "$(gh_code_get)" in 429|403) return 0 ;; *) return 1 ;; esac; }

# --- ДОВЕРИЕ TLS НА СБОРКАХ, ГДЕ curl НЕ НАХОДИТ СИСТЕМНОГО ХРАНИЛИЩА -----------------------
# ЗАМЕРЕНО на AX3600 15.08.2026: ЛЮБОЙ `curl https://` падал rc=60 «unable to get local issuer
# certificate», хотя нужный корень в бандле ЕСТЬ и с `--cacert` на ЭТОТ ЖЕ файл всё проходит —
# curl собран с CApath, где нет хешированных симлинков. Цена: на таких прошивках канал обновления
# закрыт целиком (панель пишет «обновление недоступно», proto-install отказывается менять набор).
# Разбор и сам примитив — В `dns-lib.sh::curl_ca_opt`: вопрос «чем ЭТОМУ curl доверять» про
# РОУТЕР, а не про GitHub, и ответ на него в проекте ОДИН (им же ходит DoH-цикл). Здесь только
# шим: старая установка без свежей библиотеки обязана вести себя ровно как раньше, а не падать.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
command -v curl_ca_opt >/dev/null 2>&1 || curl_ca_opt() { return 0; }
if [ -f "$ENODIA_DIR/clock-lib.sh" ] && ! command -v age_since >/dev/null 2>&1; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
# Keep the CGI deadline when dns-lib is missing during a partial upgrade.
command -v _dns_time_left >/dev/null 2>&1 || _dns_time_left() {
    local now left
    now=$(uptime_s)
    [ "$now" -ne 999999999 ] || return 1
    left=$((DNS_SEED_DEADLINE - now))
    [ "$left" -gt 0 ] || return 1
    [ "$left" -le "$1" ] || left=$1
    printf '%s\n' "$left"
}
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
# The run's progress by stages for the «Обновление» screen: this file writes the download and the checks, status-json reads it all
# (the owner of the file and its format — prog-lib.sh). A code dir without the library (a mixed install) — no progress, the screen
# draws the run as before.
if [ -f "$ENODIA_DIR/prog-lib.sh" ]; then . "$ENODIA_DIR/prog-lib.sh"; fi
command -v prog_json >/dev/null 2>&1 || { prog_stage() { :; }; prog_dl() { :; }; prog_ver() { :; }; prog_close() { :; }; prog_json() { printf 'null'; }; }

# Опция доверия для ЭТОГО роутера. Пусто = системного доверия хватает (обычный случай).
gh_ca_opt() { curl_ca_opt; }

# Выяснить рабочий бандл. Зовётся ТОЛЬКО после провала обычного пути; 0 = нашли (и запомнили).
# ПРОБА ОБЯЗАНА ХОДИТЬ ТЕМ ЖЕ ПУТЁМ, ЧТО И ЗАКАЧКА. Для raw.githubusercontent это `--resolve` на
# известный anycast-IP: сюда попадают ровно тогда, когда DNS роутера мёртв (бут, несущая не встала,
# upstream заперт в туннель) — а проба «по имени» в этот момент не дозвонится никуда, вернёт
# «не помогло» и (до фикса в curl_ca_opt) запомнила бы это на весь бут, закрыв канал обновления
# насовсем. Один IP достаточно: вопрос не «жив ли GitHub», а «чем доверять сертификату».
gh_ca_probe() {   # $1 = URL, на котором споткнулись
    case "$1" in
        https://$GH_RAW_HOST/*) _capr="--resolve $GH_RAW_HOST:443:${GH_RAW_IPS%% *}" ;;
        *) _capr="" ;;
    esac
    _cap=$(curl_ca_opt "$1" $_capr)
    [ -n "$_cap" ] || return 1
    log "TLS: системное хранилище curl пусто — доверяю системному бандлу" >&2
    return 0
}

log() { printf '%s\n' "$*"; }

# Надёжно скачать $1 → $2. Для raw.githubusercontent перебираем известные anycast-IP по очереди
# (--resolve), останавливаемся на ПЕРВОМ живом; __dns__ в конце — фолбэк через обычный DNS (вдруг
# GitHub сменил IP). Прочие хосты — одиночная попытка. Код 0 = успех. НЕ печатает (фон/прогресс
# наружи — в fetch_bin).
# Круг попыток (все anycast-IP либо одиночный хост) с ЗАДАННОЙ опцией доверия. Код 60 от curl =
# «не проверить сертификат» — его отличаем от прочих, чтобы знать, есть ли смысл во втором круге.
# ВЕРДИКТ КРУГА — ПО ВСЕМ ПОПЫТКАМ, А НЕ ПО ПОСЛЕДНЕЙ. Попытки идут в порядке «anycast-IP …, потом
# __dns__ по имени», а зовут этот круг как раз при мёртвом DNS ⇒ последняя попытка штатно падает
# с rc=6 («не резолвится») и ЗАТИРАЛА бы код 60 от всех предыдущих. Итог был бы ровно тот, от
# которого фикс и заведён: на роутере со сломанным CApath второй круг по доверию не запускается
# никогда, канал обновления закрыт. Поэтому 60, увиденный ХОТЬ РАЗ, и есть вердикт круга.
# `-w %{http_code}` пишет В STDOUT, поэтому забираем его подстановкой, а не отпускаем наружу:
# gh_get зовут внутри `$( )`, и лишняя строка ушла бы в разбор ответа.
# Какие ИМЕНА пришпиливаем к перебираемому anycast-адресу. У raw это он сам; у ассета релиза —
# хосты РЕДИРЕКТА (запрос уходит на github.com по DNS, а файл отдают они). Пусто = хост нам
# незнаком, перебирать нечего, одна честная попытка.
gh_pin_hosts() {
    case "$1" in
        https://$GH_RAW_HOST/*) echo "$GH_RAW_HOST" ;;
        https://github.com/*)   echo "$GH_ASSET_HOSTS" ;;
        *)                      echo "" ;;
    esac
}
gh_fetch_left() {   # $1 = cap -> remaining seconds under GH_FETCH_DEADLINE (or $1 if unset), rc=1 on expiry
    [ -n "${GH_FETCH_DEADLINE:-}" ] || { echo "$1"; return 0; }
    _gfl_now=$(uptime_s); _gfl_rem=$((GH_FETCH_DEADLINE - _gfl_now))
    [ "$_gfl_now" != 999999999 ] && [ "$_gfl_rem" -gt 0 ] || return 1
    [ "$_gfl_rem" -lt "$1" ] && echo "$_gfl_rem" || echo "$1"
}
gh_wan_curl() {   # max time, URL, curl arguments
    local limit=$1 url=$2 curl_path
    shift 2
    # A firewall reload may have removed the exemption during the previous attempt.
    gh_wan_ensure || return 1
    if [ -n "$GH_CHECK_END" ]; then limit=$(_dns_time_left "$limit") || return 28; fi
    if [ -n "${GH_FETCH_DEADLINE:-}" ]; then limit=$(gh_fetch_left "$limit") || return 28; fi
    curl_path=$(command -v curl) || return 1
    start-stop-daemon -S -c "$GH_WAN_UID:$GH_WAN_GID" -u "$GH_WAN_UID" -x "$curl_path" -- \
        -q --noproxy '*' --max-time "$limit" "$@" "$url"
}
gh_pin_curl() {   # route, max time, URL, CA option, output, then resolve arguments
    local mode=$1 limit=$2 url=$3 ca=$4 out=$5 opts code rc
    shift 5
    if [ "$out" = /dev/null ]; then opts='-s --connect-timeout 8'; else opts="-fsSL $CURL_OPTS --proto-redir =https"; fi
    if [ "$mode" != wan ]; then
        gh_curl_out "$out" curl --max-time "$limit" $ca $opts -w '%{http_code}' "$@" "$url"
        return $?
    fi
    ca=$(gh_ca_opt)
    code=$(gh_curl_out "$out" gh_wan_curl "$limit" "$url" $ca $opts -w '%{http_code}' "$@"); rc=$?
    case "$rc" in
        60|77)
            # Probe trust on the same pins, through the same UID. HEAD avoids downloading the package twice.
            if [ -z "$ca" ] && command -v curl_ca_opt_via >/dev/null 2>&1; then
                ca=$(curl_ca_opt_via gh_wan_curl "$url" -IL --proto-redir '=https' "$@")
                if [ -n "$ca" ]; then
                    gh_curl_out "$out" gh_wan_curl "$limit" "$url" $ca $opts -w '%{http_code}' "$@"
                    return $?
                fi
            fi ;;
    esac
    printf '%s' "$code"
    return "$rc"
}
gh_curl_out() (   # output, command, curl arguments (normal: URL last)
    _gco_out=$1; _gco_cmd=$2; _gco_pipe=; _gco_reader=; _gco_rc=0
    shift 2
    if [ -z "$GH_GET_LIMIT" ]; then
        if [ "$_gco_cmd" = curl ]; then "$_gco_cmd" -o "$_gco_out" "$@"; else "$_gco_cmd" "$@" -o "$_gco_out"; fi
        return $?
    fi
    _gco_pipe="$_gco_out.pipe"
    [ "$_gco_cmd" != gh_wan_curl ] || _gco_pipe="$GH_WAN_BODY"
    [ ! -p "$_gco_pipe" ] || rm -f "$_gco_pipe" || return 1
    (umask 077; mkfifo "$_gco_pipe") || return 1
    trap 'rm -f "$_gco_pipe"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    if [ "$_gco_cmd" = gh_wan_curl ]; then
        chown "0:$GH_WAN_GID" "$_gco_pipe" && chmod 660 "$_gco_pipe" || return 1
    fi
    update_ws_capture "$GH_GET_LIMIT" "$_gco_out" < "$_gco_pipe" &
    _gco_reader=$!
    # Keep one writer open until curl returns, including DNS/HTTP failures.
    exec 8>"$_gco_pipe" || return 1
    if [ "$_gco_cmd" = curl ]; then "$_gco_cmd" -o "$_gco_pipe" "$@" 8>&- || _gco_rc=$?
    else "$_gco_cmd" "$@" -o "$_gco_pipe" 8>&- || _gco_rc=$?; fi
    exec 8>&-
    if ! wait "$_gco_reader"; then : > "$GH_TMP/limit"; return 63; fi
    return "$_gco_rc"
)
gh_get_round() {   # url output CA-option [wan]
    local url=$1 out=$2 ca=$3 mode=$4 pins ips webs=__dns__ web ip host code rc=1 badca=0 limit
    pins=$(gh_pin_hosts "$url")
    ips=__dns__
    if [ "$mode" = wan ]; then
        ips=$GH_RAW_IPS
        case "$url" in https://github.com/*) webs=$GH_WEB_IPS ;; esac
    elif [ -n "$pins" ]; then
        ips="$GH_RAW_IPS __dns__"
    fi
    for web in $webs; do
        for ip in $ips; do
            set --
            [ "$web" = __dns__ ] || set -- "$@" --resolve "github.com:443:$web"
            if [ "$ip" != __dns__ ]; then
                for host in $pins; do set -- "$@" --resolve "$host:443:$ip"; done
            fi
            if [ "$mode" = wan ]; then : > "$out" || return 1; fi
            limit=$CURL_TIMEOUT
            if [ -n "$GH_CHECK_END" ]; then limit=$(_dns_time_left 8) || break 2; fi
            if [ -n "${GH_FETCH_DEADLINE:-}" ]; then limit=$(gh_fetch_left "$limit") || { rc=28; break 2; }; fi
            if [ -n "$GH_DL_TOTAL" ]; then prog_dl "$GH_DL_TOTAL" "$GH_DL_PATH"; fi
            code=$(gh_pin_curl "$mode" "$limit" "$url" "$ca" "$out" "$@" 2>/dev/null)
            rc=$?
            gh_code_note "$code"
            [ "$rc" = 0 ] && return 0
            [ -e "$GH_TMP/limit" ] && return 63
            [ "$rc" = 60 ] && badca=1
            [ "$mode" = wan ] || rm -f "$out"
            gh_code_refused && break 2
        done
    done
    [ "$badca" = 0 ] || return 60
    return "$rc"
}
gh_wan_get() {
    if [ -n "$GH_GET_LIMIT" ]; then
        gh_get_round "$1" "$2" "" wan
        return $?
    fi
    (umask 077; : > "$GH_WAN_BODY") &&
        chown "0:$GH_WAN_GID" "$GH_WAN_BODY" && chmod 660 "$GH_WAN_BODY" || return 1
    # The panel can size the package through its private path during an unprivileged download.
    [ -z "$GH_DL_TOTAL" ] || ln "$GH_WAN_BODY" "$2" || return 1
    if gh_get_round "$1" "$GH_WAN_BODY" "" wan &&
       chmod 600 "$GH_WAN_BODY" && chown 0:0 "$GH_WAN_BODY"; then
        [ -n "$GH_DL_TOTAL" ] || mv -f "$GH_WAN_BODY" "$2"
        return $?
    fi
    rm -f "$2"
    return 1
}
gh_get() {
    _gg_url=$1; _gg_out=$2; _gg_rc=0; _gg_ca=
    _gg_old_tot=${GH_DL_TOTAL:-}; _gg_old_path=${GH_DL_PATH:-}; _gg_old_lim=${GH_GET_LIMIT:-}
    GH_DL_TOTAL=$3; GH_DL_PATH=$2; GH_GET_LIMIT=${4:-$3}
    rm -f "$GH_TMP/limit" 2>/dev/null
    gh_code_reset
    _gg_ca=$(gh_ca_opt)
    if gh_get_round "$_gg_url" "$_gg_out" "$_gg_ca"; then
        GH_DL_TOTAL=$_gg_old_tot; GH_DL_PATH=$_gg_old_path; GH_GET_LIMIT=$_gg_old_lim
        return 0
    fi
    _gg_rc=$?
    if [ "$_gg_rc" = 60 ] && [ -z "$_gg_ca" ] && gh_fetch_left 1 >/dev/null && gh_ca_probe "$_gg_url"; then
        _gg_ca=$(gh_ca_opt)
        if gh_get_round "$_gg_url" "$_gg_out" "$_gg_ca"; then
            GH_DL_TOTAL=$_gg_old_tot; GH_DL_PATH=$_gg_old_path; GH_GET_LIMIT=$_gg_old_lim
            return 0
        fi
        _gg_rc=$?
    fi
    if [ "$_gg_rc" != 22 ] && [ ! -e "$GH_TMP/limit" ] && ! gh_code_refused && gh_fetch_left 1 >/dev/null && [ -n "$(gh_pin_hosts "$_gg_url")" ]; then
        # Leave the synchronous check time for the pinned WAN round after trying the ordinary route.
        if [ -n "$GH_CHECK_END" ]; then DNS_SEED_DEADLINE=$GH_CHECK_END
        elif [ -n "${GH_FETCH_DEADLINE:-}" ]; then DNS_SEED_DEADLINE=$GH_FETCH_DEADLINE; fi
        gh_wan_run gh_wan_get "$_gg_url" "$_gg_out"
        _gg_rc=$?
    else
        _gg_rc=1
    fi
    GH_DL_TOTAL=$_gg_old_tot; GH_DL_PATH=$_gg_old_path; GH_GET_LIMIT=$_gg_old_lim
    return "$_gg_rc"
}

# ФОНОВАЯ ЗАКАЧКА (fetch_bin_one) — ТОЖЕ в уборке выхода: сигнал теперь выходит (C121), а `curl` — внук, подоболочку gh_get
# переживает и докачивал бы в ОЗУ/на флеш уже ничей `.dl`. Потомков — ВСЕХ уровней —
# собираем, ПОКА жив родитель: после его смерти их PPid = 1. `.dl` снимаем и без живого фона: файл лежит рядом с местом установки
# до самого `mv` (проверки размера, ELF и суммы — секунды), а это пик 20-МБ /data.
gh_get_bg() {
    if [ "$GH_TMP_MODE" = mkdir ]; then
        # /proc/self is this shell when opened by the read builtin.
        local worker_pid worker_rest
        read -r worker_pid worker_rest < /proc/self/stat || return 1
        mkdir "$GH_TMP/.child.$worker_pid" 2>/dev/null || return 1
        [ ! -d "$GH_TMP/.reap" ] || return 1
    fi
    gh_get "$@"
}
gh_bg_stop() {
    if [ -n "$GH_BGPID" ] && command -v proc_tree_kill >/dev/null 2>&1; then   # the tree's owner — daemon-lib.sh (frozen first)
        proc_tree_kill "$GH_BGPID"
    elif [ -n "$GH_BGPID" ] && command -v proc_tree >/dev/null 2>&1; then   # an older daemon-lib.sh: its walk
        kill $(proc_tree "$GH_BGPID") 2>/dev/null   # tree-kill-fallback:
    elif [ -n "$GH_BGPID" ]; then   # an older daemon-lib.sh without proc_tree: the former walk, byte for byte
        _gbk="$GH_BGPID"; _gbq="$GH_BGPID"
        while [ -n "$_gbq" ]; do
            _gbn=""
            for _gbp in $_gbq; do
                for _gbf in /proc/[0-9]*/status; do
                    grep -q "^PPid:[[:space:]]*$_gbp\$" "$_gbf" 2>/dev/null || continue   # tree-kill-fallback:
                    _gbc=${_gbf#/proc/}; _gbn="$_gbn ${_gbc%/status}"
                done
            done
            _gbk="$_gbk$_gbn"; _gbq=$_gbn
        done
        kill $_gbk 2>/dev/null
    fi
    [ -n "$GH_BGDL" ] && rm -f "$GH_BGDL" 2>/dev/null
    GH_BGPID=; GH_BGDL=
    return 0
}
# Signals ignored for the cleanup itself (review s.177): in busybox ash a second trapped signal inside the EXIT trap runs `exit 1`
# and drops the rest of it — between proc_tree_kill's STOP and its CONT that left the download tree frozen for good.
gh_exit() {
    trap '' INT TERM HUP PIPE
    gh_bg_stop
    case "$GH_TMP" in "$GH_TMP_PREFIX.$$".*) rm -rf "$GH_TMP" 2>/dev/null ;; esac
    if [ "${GH_UPLOAD_OWNER:-0}" = 1 ]; then update_ws_clean; fi
}
trap 'gh_exit' EXIT
trap 'exit 1' INT TERM HUP PIPE
# --- ДОСТИЖИМОСТЬ raw.githubusercontent (НЕ наличие файла). Для pre-check в proto-install:
#     цель — убедиться, что сетевой путь к GitHub жив ПЕРЕД сносом рабочего альта, а НЕ что
#     конкретный файл существует. Публичный репо может НЕ содержать пробный файл (напр. VERSION
#     туда не публикуется) → raw отдаёт HTTP 404, а `gh dl` c `curl -f` считал это «GitHub
#     недоступен» и блокировал смену набора (хотя bin/*.user на месте и качаются). Здесь
#     перебираем те же anycast-IP, но принимаем ЛЮБОЙ валидный HTTP-код (2xx/3xx/4xx/5xx) как
#     «сеть до GitHub жива»; только 000/пусто (нет коннекта) = недоступен. Пробный путь дешёвый
#     (тело отбрасываем в /dev/null), файл может и не существовать. Поймано на железе 2026-07-11.
#     ВТОРОЙ ПРОХОД ПО ДОВЕРИЮ (замерено на AX3600, разбор — в шапке gh_ca_probe): на сборках,
#     где curl не находит системного хранилища, КАЖДЫЙ IP отвечает `000` при живой сети, и проба
#     сообщала «GitHub недоступен» ВСЕГДА. Поэтому: не нашли путь обычным доверием — выясняем
#     рабочий бандл и пробуем ещё раз. Проверку сертификата НЕ отключаем (`-k` здесь больше нет):
#     раз проверяемый путь существует, пользоваться непроверяемым незачем.
#     ОТКАЗ ПО ЧАСТОТЕ — НЕ «доступен» (AX3600, 17.08.2026). Приняв ЛЮБОЙ код, проба зеленела на
#     429 «Too Many Requests»: пре-чек говорил «GitHub доступен», packages.sh шёл СНОСИТЬ старый
#     компонент, а закачка нового валилась на том же 429 — то есть ровно та авария («роутер без
#     транспорта»), ради которой пре-чек и написан. 429/403 значат «сеть до GitHub жива, но файла
#     он не даст», а вопрос здесь именно «дадут ли скачать».
gh_reach_round() {   # $1 = path, $2 = CA option, $3 = optional wan round
    _reach_ips=$GH_RAW_IPS
    _reach_url="$RAW/$1"; _reach_ca=$2; _reach_mode=$3
    [ "$_reach_mode" = wan ] || _reach_ips="$_reach_ips __dns__"
    for _ipx in $_reach_ips; do
        case "$_ipx" in
            __dns__) set -- ;;
            *) set -- --resolve "$GH_RAW_HOST:443:$_ipx" ;;
        esac
        _c=$(gh_pin_curl "$_reach_mode" 12 "$_reach_url" "$_reach_ca" /dev/null "$@" 2>/dev/null)
        gh_code_note "$_c"
        case "$_c" in
            ''|000)  : ;;             # не соединились — пробуем следующий узел
            429|403) return 1 ;;      # лимит навешен на КЛИЕНТСКИЙ адрес ⇒ соседние узлы ответят тем же
            *)       return 0 ;;
        esac
    done
    return 1
}
# Печатает ПРИЧИНУ отказа в stdout (успех молчит): вызывающие — packages.sh/proto-install.sh —
# показывают её человеку вместо своего «GitHub недоступен», за которым он идёт чинить сеть.
gh_reachable() {
    _p="$1"
    _pgiven="$1"      # спрашивали КОНКРЕТНЫЙ путь? ниже `_p` уже подменён дефолтом VERSION
    gh_code_reset
    # ПРОБУЕМ ТОТ КАНАЛ, КОТОРЫМ ПОТОМ КАЧАЕМ — а качаем из папки `bin/` через raw (разбор
    # порядка в шапке файла). Значит первым спрашиваем raw, и только если он отшил ПО ЧАСТОТЕ —
    # второй канал: у ассетов другой хост и лимиты СВОИ. Обратный порядок стоил бы полного круга
    # на 404 при КАЖДОЙ проверке: ассетов в репозитории может не лежать вовсе, это норма.
    [ -n "$_p" ] || _p=VERSION
    gh_reach_round "$_p" "$(gh_ca_opt)" && return 0
    # Развилка. Ни второй круг (доверие TLS), ни третий (WAN) не нужны после отказа ПО ЧАСТОТЕ:
    # соединение состоялось, сертификат проверен, GitHub явно сообщил об отказе. Поэтому при
    # 429/403 идём во второй канал, а круги доверия и прямого маршрута — при ИНОМ отказе. Это не
    # осторожность, а экономия полуминуты на экране установки и честный текст вместо «недоступен».
    if gh_code_refused; then
        # Проба дешёвая: SHA256SUMS ассетом — 4 КБ, и это ровно тот путь (github.com → редирект).
        # Через gh_get, а не своим curl: у него перебор anycast-узлов и круг доверия — одиночный
        # запрос сел бы на молчащий узел и отчитался «канала нет».
        # Код raw ЗАПОМИНАЕМ и возвращаем при неудаче: иначе поверх «ограничил по частоте» ляжет
        # 404 от ненайденного ассета, и человек вместо «подождите 10-15 минут» прочтёт безликое
        # «GitHub недоступен» — то есть пойдёт чинить сеть.
        # ТОЛЬКО для общей пробы (`reachable` без аргумента): SHA256SUMS — это ДРУГОЙ файл, и
        # выдавать его доступность за доступность запрошенного пути нельзя. Спрашивали про
        # конкретный путь — про него и отвечаем, пусть даже отказом.
        _ru=$(rel_flat_url "$SUMS_REL")
        if [ -z "$_pgiven" ] && [ -n "$_ru" ]; then
            _rc=$(gh_code_get)
            _rt="$GH_TMP/reach"
            gh_get "$_ru" "$_rt"; _rr=$?
            rm -f "$_rt"
            [ "$_rr" = 0 ] && return 0
            gh_code_note "$_rc"
        fi
    else
        # Если рабочий бандл известен, переходим сразу к прямому маршруту.
        if [ -z "$(gh_ca_opt)" ] && gh_ca_probe "$RAW/$_p"; then
            gh_reach_round "$_p" "$(gh_ca_opt)" && return 0
        fi
        # Аварийный канал спрашиваем и ЗДЕСЬ, а не только в закачке: `reachable` — это пре-чек, на
        # котором packages.sh/proto-install останавливаются ДО удаления и закачки. Отвечай он «нет»,
        # пока прямой канал работает, — установка компонентов из панели была бы закрыта наглухо,
        # причём с формулировкой «GitHub недоступен», которая для человека означает «ждите».
        gh_wan_run gh_reach_round "$_p" "" wan && return 0
    fi
    _why=$(gh_code_reason "$(gh_code_get)")
    [ -n "$_why" ] || _why="GitHub недоступен — ни один канал не ответил"
    printf '%s\n' "$_why"
    return 1
}

# --- ELF-magic (7f 45 4c 46). printf '\177ELF' даёт ровно эти 4 байта. Без od/hexdump. ---
# Сверяем два РЕАЛЬНЫХ файла (не stdin '-' — busybox cmp с ним капризен). Если cmp нет
# или эталон не создать — НЕ блокируем (size-проверка в fetch_bin страхует от обрыва).
elf_ok() {
    f="$1"
    command -v cmp >/dev/null 2>&1 || return 0
    m="$GH_TMP/elfmagic"; t="$GH_TMP/elfhead"
    printf '\177ELF' > "$m" 2>/dev/null || { rm -f "$m" "$t"; return 0; }
    head -c 4 "$f" > "$t" 2>/dev/null
    cmp -s "$m" "$t"; rc=$?
    rm -f "$m" "$t"
    return $rc
}
sqfs_ok() {
    f="$1"
    command -v cmp >/dev/null 2>&1 || return 0
    m="$GH_TMP/sqfsmagic"; t="$GH_TMP/sqfshead"
    printf 'hsqs' > "$m" 2>/dev/null || { rm -f "$m" "$t"; return 0; }
    head -c 4 "$f" > "$t" 2>/dev/null
    cmp -s "$m" "$t"; rc=$?
    rm -f "$m" "$t"
    return $rc
}
bin_magic_ok() {
    case "$1" in
        *.sqfs) sqfs_ok "$2" ;;
        *)      elf_ok "$2" ;;
    esac
}
bin_name_ok() {
    _bno=${1%.sqfs}
    case "$_bno" in ''|*[!a-z0-9-]*) return 1 ;; esac
    return 0
}

# --- СУММЫ РЕПО (SHA256SUMS) — ТОЛЬКО ДЛЯ СВЕРКИ КОДА ПРЕЖНИХ УСТАНОВОК ---------------------------------
# Формат — coreutils: «<64hex>␠␠<репо-путь>» (на ПК/Linux его читает `sha256sum -c SHA256SUMS`). Суммы едут ТЕМ ЖЕ каналом, что и
# файлы, — это защита от битой закачки, не от подмены. Ставить по ним больше нечего: код едет подписанным пакетом, бинарь
# сверяется только с bin-manifest.txt из него. Верб `dl` (файл репо «по суммам репо», а без файла сумм — вовсе без сверки)
# снят вместе с verify_file и строгим режимом `.gh-strict` (ревью ветки релиза, круг 2): вызывателей не было, а открытая дверь
# клала бинарь мимо подписанного манифеста. Суммы репо читает только «Целостность» у кода, поставленного не пакетом.
# ЧЕМ СЧИТАЕМ: `sha256sum` на стоке Xiaomi НЕТ (busybox несёт только md5sum — замер на BE7000
# 30.07.2026), считает стоковый openssl 1.1.1l, который уже вендорится ради notify.sh/panel-tls/
# totp.sh. Цена незаметна: 8-МБ xray хешируется меньше секунды.
SUMS_REL=SHA256SUMS
SUMS_STATE=            # ''=ещё не пробовали · ok=скачали · no=в репо нет

# sha256 файла (64 hex) или пусто, если считать нечем. `openssl dgst` печатает «SHA256(f)= hex»
# — тот же разбор, что в totp.sh (одна идиома на проект).
file_sha256() {
    _fh=""
    if command -v sha256sum >/dev/null 2>&1; then _fh=$(sha256sum "$1" 2>/dev/null | awk '{print $1; exit}'); fi
    if [ "${#_fh}" != 64 ]; then _fh=$(openssl dgst -sha256 "$1" 2>/dev/null | sed 's/.*= *//' | awk '{print $1; exit}'); fi
    case "$_fh" in *[!0-9a-f]*) _fh="" ;; esac
    [ "${#_fh}" = 64 ] || _fh=""
    printf '%s\n' "$_fh"
}

# Скачать SHA256SUMS ОДИН раз на процесс. Всегда 0 — вердикт живёт в $SUMS_STATE.
# Канонический источник сумм — репо (оттуда же едет код), ассет релиза — РЕЗЕРВ. Без резерва
# мёртвый raw означал бы «бинарь по второму каналу скачали, а проверить нечем» — то есть
# установку без сверки ровно в той аварии, ради которой второй канал и заведён.
sums_load() {
    [ -z "$SUMS_STATE" ] || return 0
    SUMS_STATE=no
    for _su in "$RAW/$SUMS_REL" "$(rel_flat_url "$SUMS_REL")"; do
        [ -n "$_su" ] || continue
        if gh_get "$_su" "$SUMS_CACHE" && [ -s "$SUMS_CACHE" ]; then SUMS_STATE=ok; return 0; fi
        rm -f "$SUMS_CACHE"
    done
    return 0
}

# --- Арка роутера для выбора набора bin/<арка>/ на GitHub. --------------------------
# Бинари в репозитории разложены по аркам (bin/arm64/, bin/armv7/) — качать надо СВОЙ
# набор, иначе ENOEXEC и busybox печатает «syntax error» вместо версии (BE3600, лог
# тестера 2026-07-15). Опознаём по e_machine (байты 18-19 ELF) заведомо рабочего
# /bin/busybox, а НЕ по `uname -m`: при 64-битном ядре с 32-битным userspace uname
# говорит aarch64, но исполнять придётся armv7. Тот же критерий, что у гарда
# bin_arch_matches в install.sh. Не опознали → пусто, fetch_bin уйдёт на легаси-путь (fail-open).
# Base64 preserves the NULs in e_machine without a scratch file or an od applet.
# Downloads retain the historical fallback. Destructive maintenance needs a verdict.
# The header is read once per run when the caller loads it in its own shell: nothing replaces /bin/busybox but a firmware flash.
BA_ELF=
bin_elf_load() {
    [ -z "$BA_ELF" ] || return 0
    _class=$(dd if=/bin/busybox bs=1 count=5 2>/dev/null | base64)
    _machine=$(dd if=/bin/busybox bs=1 skip=18 count=2 2>/dev/null | base64)
    BA_ELF="$_class:$_machine"
}
bin_arch() {
    _ba_req=${1%.sqfs}
    # Both ARMv7 assets require VFPv3.
    [ "$_ba_req" != usque ] || _ba_req=trusttunnel-client
    if [ -z "${BA_ELF:-}" ]; then
        _class=$(dd if=/bin/busybox bs=1 count=5 2>/dev/null | base64)
        _machine=$(dd if=/bin/busybox bs=1 skip=18 count=2 2>/dev/null | base64)
        BA_ELF="$_class:$_machine"
    fi
    case "$BA_ELF" in
        'f0VMRgI=:twA=') echo arm64; return 0 ;;
        'f0VMRgE=:KAA=') : ;;
        *) [ "$_ba_req" != trusttunnel-client ] || return 1
           [ "$_ba_req" = strict ] || return 0
           echo 'soft-float: purge skipped (BusyBox ELF architecture unknown)' >&2; return 1 ;;
    esac
    _reason=cpuinfo
    if _cpu=$(cat /proc/cpuinfo 2>/dev/null); then
        _reason='cpuinfo Features'
        _ab=$(printf '%s\n' "$_cpu" | awk -v binary="$_ba_req" '
            BEGIN { seen=0; missing=0; bad=0 }
            tolower($0) ~ /^[ \t]*features[ \t]*:/ {
                sub(/^[^:]*:/, ""); $0=tolower($0); seen++
                if (NF == 0) { bad=1; next }
                fp=0
                for (i=1; i<=NF; i++) {
                    if (binary=="trusttunnel-client") {
                        if ($i ~ /^(vfpv3|vfpv3d16|vfpv4|vfpv4d16|neon)$/) fp=1
                    } else if ($i ~ /^vfp(v3|v3d16|v4)?$/) fp=1
                }
                if (!fp) missing=1
            }
            END { if (seen && !bad) print (missing ? "armv7sf" : "armv7") }
        ')
        if [ -n "$_ab" ]; then
            [ "$_ba_req" != trusttunnel-client ] || [ "$_ab" = armv7 ] || return 1
            echo "$_ab"; return 0
        fi
    fi
    if [ "$_ba_req" = strict ]; then
        echo "soft-float: purge skipped ($_reason unavailable or incomplete)" >&2
        return 1
    fi
    [ "$_ba_req" != trusttunnel-client ] || return 1
    echo armv7
}

# --- МАНИФЕСТ БИНАРЕЙ: сколько займёт, что за версия и КАКИЕ БАЙТЫ ставить -----------
# ЗАЧЕМ: «размер» и «версия» бинаря не были известны роутеру НИОТКУДА. Размеры жили хардкодом
# (need=$((need+8)) в proto-install, minsize в восьми вызовах fetch-bin) и врали при каждой
# пересборке, а версию нельзя было даже показать: UPX-сжатый бинарь её не отдаёт (`go version -m`
# на паке не работает, у amneziawg-go к тому же const Version не меняется между тегами). Панель
# à la carte обязана сказать «Hysteria2 v2.10.0, 4.55 МБ, после установки останется 0.5 МБ» ПЕРЕД
# тем, как что-то качать — отсюда bin-manifest.txt (генерит dev/build-bin-manifest.ps1).
# Формат — TSV «имя⇥арка⇥байты⇥версия⇥sha256» (пятая колонка — с 29.09.2026, ею `bin-status` судит «свежий ли стоящий»).
# ПОД ПОДПИСЬЮ (с 30.09.2026, решение пользователя). Манифест едет В ПОДПИСАННОМ ПАКЕТЕ КОДА (update-manifest.txt) и
# лежит в каталоге кода рядом с этим файлом — копии с GitHub больше нет. Прежде он качался из репо и сверялся по
# SHA256SUMS оттуда же: бинарь, который исполняет root, проверялся суммой, которую взявший аккаунт GitHub подменил бы
# вместе с ним, — при том что код уже был под подписью. Теперь подпись пакета покрывает и бинари: СУММА — только
# отсюда, БАЙТЫ — откуда угодно (каналы выше, загрузка с компьютера), и чужие не встанут ни одним путём. Цена —
# сборки ПРИВЯЗАНЫ К ВЕРСИИ КОДА: новая сборка бинаря приезжает с обновлением кода, а не сама по себе (код версии N
# знает, с какими бинарями он проверен). Отсюда же: манифест всегда под рукой, сеть за ним не нужна никогда, и
# «сверено с GitHub N назад» на экране «Компоненты» отмечать больше нечего.
BM_REL=bin-manifest.txt
BM_FILE="$ENODIA_DIR/$BM_REL"

# bm_field <имя> <3=байты|4=версия> [min|max] — поле из кэша для СВОЕЙ арки.
# Арку опознать не вышло (fail-open bin_arch) → берём крайнее значение по всем аркам, и какое
# именно — зависит от вопроса: «сколько займёт» = MAX (гард места должен ошибаться в запас),
# «порог обрыва закачки» = MIN (иначе 563-КБ armv7-сборка https-dns-proxy забракует законные
# 21 КБ arm64). Одна функция, режим параметром — двух копий разбора не заводим.
bin_arch_for() {
    _baf_req=${1%.sqfs}
    if [ "$_baf_req" != trusttunnel-client ] && [ "$_baf_req" != usque ] && [ "$BA_DONE" = 1 ]; then printf '%s\n' "$BA_VAL"
    else bin_arch "$1"; fi
}
bm_field() {
    [ -s "$BM_FILE" ] || return 0
    # Арку спрашиваем ОДИН раз на срез (`bin_status` кладёт её в BA_VAL): опознание читает ELF BusyBox, а срез
    # зовёт bm_field дважды на КАЖДЫЙ бинарь. Присваивание из `$(…)` наружу не возвращается ⇒ память — в вызывающем.
    _bf_a=$(bin_arch_for "$1") || return 0
    awk -F'\t' -v n="$1" -v c="$2" -v a="$_bf_a" -v m="${3:-max}" '
        $1 != n { next }
        a != "" && $2 == a { print $c; found=1; exit }
        a == "" { s=$3+0
                  if (best=="" || (m=="max" && s>best) || (m=="min" && s<best)) { best=s; val=$c } }
        END { if (!found && best!="") print val }
    ' "$BM_FILE"
}

# Публичные хелперы (их же зовут proto-install.sh и панель через вербы bin-size/bin-ver).
bin_size() { _bs=$(bm_field "$1" 3 "${2:-max}"); case "$_bs" in ''|*[!0-9]*) _bs=0 ;; esac; echo "$_bs"; }
bin_ver()  { bm_field "$1" 4 max; }
# bin-meta-all — the same answers for EVERY name at once, for the Components screen: «@arch⇥arch», «@trusttunnel-client⇥arch⇥code of
# bin-arch» (it has its own requirements), then «name⇥bin-size⇥bin-ver» per name of the manifest. The rule of choice is bm_field's.
cmd_bin_meta_all() {
    bin_elf_load
    _bma_arch=$(bin_arch)
    _bma_tt=$(bin_arch trusttunnel-client); _bma_rc=$?
    printf '@arch\t%s\n@trusttunnel-client\t%s\t%s\n' "$_bma_arch" "$_bma_tt" "$_bma_rc"
    [ -s "$BM_FILE" ] || return 0
    awk -F'\t' -v OFS='\t' -v arch="$_bma_arch" -v tt="$_bma_tt" -v ttrc="$_bma_rc" '
        $1 !~ /^[a-z0-9-]+(\.sqfs)?$/ { next }
        !($1 in seen) { seen[$1]=1; name[++n]=$1 }
        { a=arch; if ($1 ~ /^(usque|trusttunnel-client)(\.sqfs)?$/) { if (ttrc != 0) next; a=tt } }
        a != "" { if ($2 == a && !($1 in best)) { best[$1]=1; size[$1]=$3; ver[$1]=$4 }; next }
        { s=$3+0; if (!($1 in best) || s > best[$1]) { best[$1]=s; size[$1]=$3; ver[$1]=$4 } }
        END { for (i=1; i<=n; i++) print name[i], (size[name[i]] ~ /^[0-9]+$/ ? size[name[i]] : 0), ver[name[i]] }
    ' "$BM_FILE"
}
# Тег релиза, из которого стоит код: TAG= пишет сборщик в VERSION пакета (dev/build-release.py). Пусто — код поставлен
# не пакетом релиза (рабочая копия, старый пакет): тогда бинари ищем только в ветке источника и в резерве.
local_tag() {
    # Снимаем только CR: пробел внутри — повод ОТКАЗАТЬ гардом формы, а не склеить «a b» в чужое, но законное «ab» (та же
    # ловушка, что у `.gh-repo` выше; поймал стенд, ревью ветки круг 1).
    _lt=$(sed -n 's/^TAG=//p' "$ENODIA_DIR/VERSION" 2>/dev/null | head -n 1 | tr -d '\r')
    case "$_lt" in ''|.*|*[!A-Za-z0-9._-]*) : ;; *) echo "$_lt" ;; esac
}

# --- СВЕЖ ЛИ СТОЯЩИЙ БИНАРЬ — БЕЗ СЕТИ (`bin-status`) ---------------------------------------------
# ЗАЧЕМ (29.09.2026): версию УСТАНОВЛЕННОГО бинаря не знал никто. `bin-ver` отвечает про ОПУБЛИКОВАННЫЙ, а обновление кода
# (пакет кода) бинарей не касается вовсе ⇒ исправленная сборка (dot-proxy 1.2: срок рукопожатия через VPS) доезжала до
# человека только снятием и повторной установкой компонента, о которой ему никто не говорил, — старый бинарь продолжал уводить
# DoT на DoH. «Какой стоит» ЗАПИСЬЮ ПРИ УСТАНОВКЕ не решается: бинарь кладут четыре дороги (движок компонентов, установщик с ПК
# `--push-bin`, переезд на накопитель, руки), и запись одной из них врала бы про остальные три. Судим ПО ФАКТУ: sha256 самого
# файла против пятой колонки манифеста (хеш опубликованного `bin/<арка>/<имя>.user`); манифест — под подписью пакета кода.
# ЦЕНА ФАКТА — чтение бинаря (замер BE7000 29.09.2026 с накопителя: все десять — 0.6 с, 8-МБ xray — 0.45 с; на флешке тестера
# с 448 КБ/с это десятки секунд) ⇒ хеш КЭШИРУЕМ по «путь + размер + mtime»: замена файла любой дорогой меняет хотя бы
# одно из них, и хеш считается заново — один раз. Закачка кладёт свой хеш сразу (`bs_seed`).
# INODE В КЛЮЧЕ НЕТ СОЗНАТЕЛЬНО (ревью ветки, круг 1): на exFAT/vfat номер inode выдаётся заново при каждой загрузке inode
# в память (iunique) — после ребута кэш промахивался бы на КАЖДОМ бинаре накопителя, и первый показ экрана перечитывал бы их
# все в синхронном CGI (флешка тестера — 448 КБ/с, ~30 с). Цена — подмена ДРУГОЙ сборкой того же размера в ту же секунду
# мимо закачки (своя закачка сеет хеш сама); у UPX-сборок разных версий размер практически всегда разный.
# ВЕРСИЯ СТОЯЩЕГО — та, чей хеш хоть раз совпал с манифестом (запоминаем её рядом с хешем): после выхода новой сборки манифест
# про старую молчит, а человеку надо сказать «стоит A, доступна B», а не «стоит ?».
# «РАБОТАЕТ ЛИ ПРЕЖНЯЯ» — тоже по факту: замена файла под живым демоном его НЕ перезапускает (он исполняет старый inode, и
# `/proc/<pid>/exe` показывает путь с « (deleted)» — замер BE7000 29.09.2026, у UPX-бинаря так же). Переезд на накопитель даёт тот
# же « (deleted)» при ТОЙ ЖЕ сборке ⇒ сверяем содержимое: размер (у разных сборок он почти всегда разный), при равном — хеш через
# сам `/proc/<pid>/exe` (удалённый inode читается).
# Кэш — в $ENODIA_STATE (переживает обновление кода); пишем ТОЛЬКО при изменении — /data смонтирован sync.
BS_CACHE="$ENODIA_STATE/.bin-sha"
GH_TAB='	'
GH_NL='
'
# Ключ файла «размер mtime»; пусто — файла нет. Путь — отдельным полем строки кэша.
bs_key() { stat -c '%s %Y' "$1" 2>/dev/null; }
# Строка кэша: имя⇥путь⇥ключ⇥sha⇥версия[⇥архитектура] — ОДНА на имя. Атомарно, рядом + `mv`.
# The last field records a digest verified against the manifest for that binary and architecture. It survives version changes and moves.
_bs_text() {   # the cache's new text: the other names' lines, then this name's
    if [ -f "$BS_CACHE" ]; then awk -F'\t' -v n="$1" '$1 != n' "$BS_CACHE" || return 1; fi
    _bst_arch=${6:-$(bs_arch_known "$1" "$4")}
    if [ -n "$_bst_arch" ]; then printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$_bst_arch"
    else printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5"; fi
}
bs_put() { lbl_commit_out "$BS_CACHE" _bs_text "$@" 2>/dev/null; return 0; }   # whole or not at all (label-lib.sh; its temp ends in .new — under clean.sh's mask)
# sha256 стоящего файла: из кэша, если ключ тот же, иначе считаем и запоминаем. Версию при НОВОМ содержимом забываем, а при
# том же хеше (сменился только ключ: переезд на накопитель, сдвиг mtime) — держим: иначе «стоит A» пропадало бы на ровном месте.
bs_sha() {   # $1 = имя, $2 = путь
    _bk=$(bs_key "$2"); [ -n "$_bk" ] || return 0
    _bh=$(awk -F'\t' -v n="$1" -v p="$2" -v k="$_bk" '$1 == n && $2 == p && $3 == k && length($4) == 64 { print $4; exit }' "$BS_CACHE" 2>/dev/null)
    if [ -z "$_bh" ]; then
        _bh=$(file_sha256 "$2"); [ -n "$_bh" ] || return 0
        bs_put "$1" "$2" "$_bk" "$_bh" "$(bs_ver_known "$1" "$_bh")"
    fi
    printf '%s\n' "$_bh"
}
# Версия, запомненная при ЭТОМ хеше (пусто — не знаем).
bs_ver_known() { awk -F'\t' -v n="$1" -v h="$2" '$1 == n && $4 == h { print $5; exit }' "$BS_CACHE" 2>/dev/null; }
bs_arch_known() { awk -F'\t' -v n="$1" -v h="$2" '$1 == n && $4 == h { print $6; exit }' "$BS_CACHE" 2>/dev/null; }
# Запомнить версию при хеше — только если она изменилась (иначе каждый показ экрана писал бы флеш).
bs_ver_note() {   # $1 = имя, $2 = путь, $3 = sha, $4 = версия
    _bvn_arch=$(bin_arch_for "$1") || return 0
    if [ "$(bs_ver_known "$1" "$3")" = "$4" ] &&
       { [ -z "$_bvn_arch" ] || [ "$(bs_arch_known "$1" "$3")" = "$_bvn_arch" ]; }; then return 0; fi
    bs_put "$1" "$2" "$(bs_key "$2")" "$3" "$4" "$_bvn_arch"
}
# Версия опубликованной сборки с ЭТИМ хешем — своей арки (чужая арка у нас не исполнится); арка не опознана — любой.
bm_ver_of() {   # $1 = имя, $2 = sha
    [ -s "$BM_FILE" ] || return 0
    _bvo_arch=$(bin_arch_for "$1") || return 0
    awk -F'\t' -v n="$1" -v h="$2" -v a="$_bvo_arch" '$1 == n && $5 == h && $4 != "" && (a == "" || $2 == a) { print $4; exit }' "$BM_FILE"
}
# 0 = approved bytes, 1 = incompatible, 2 = hash unavailable. Never use the
# size/mtime cache to decide removal. The tagged cache field proves a past digest.
bin_sf_keep() {
    _sf_hash=$(file_sha256 "$2")
    [ -n "$_sf_hash" ] || return 2
    _sf_arch=$(bin_arch_for "$1") && [ -n "$_sf_arch" ] || return 1
    [ -n "$(bm_ver_of "$1" "$_sf_hash")" ] || [ "$(bs_arch_known "$1" "$_sf_hash")" = "$_sf_arch" ]
}

bin_sf_names() {
    awk -F'\t' '$1 ~ /^[a-z0-9][a-z0-9-]*$/ && NF == 5 {
        names[$1]=1; if ($2=="armv7sf" && $4!="" && length($5)==64 && $5 !~ /[^0-9a-f]/) found=1
        } END { if (!found) exit 1; for (n in names) print n }' "$BM_FILE" 2>/dev/null ||
        { log 'soft-float: armv7sf manifest unavailable' >&2; return 1; }
}

bin_stage_guard() {
    if [ -n "${UPDATE_WS_DIR:-}" ]; then
        update_ws_valid || { pkg_bound apply; return 1; }
    fi
    # An empty staging directory needs no verdict, even during package replay.
    for _sf_file in "$ENODIA_DIR"/bin/*.user; do
        if [ -f "$_sf_file" ] || [ -L "$_sf_file" ]; then break; fi
    done
    [ -f "$_sf_file" ] || [ -L "$_sf_file" ] || return 0
    BA_VAL=$(bin_arch strict) || return 0
    [ "$BA_VAL" = armv7sf ] || return 0
    BA_DONE=1
    bin_sf_names >/dev/null || return 1
    _sf_staged_rc=0
    for _sf_file in "$ENODIA_DIR"/bin/*.user; do
        [ -f "$_sf_file" ] || [ -L "$_sf_file" ] || continue
        _sf_name=${_sf_file##*/}; _sf_name=${_sf_name%.user}
        _sf_size=$(bm_field "$_sf_name" 3)
        _sf_want=$(bm_field "$_sf_name" 5)
        _sf_got=; [ -L "$_sf_file" ] || _sf_got=$(file_sha256 "$_sf_file")
        if [ "${#_sf_want}" != 64 ] || [ "$_sf_got" != "$_sf_want" ] ||
           [ "$(wc -c < "$_sf_file" | tr -d ' ')" != "$_sf_size" ]; then
            if rm -f "$_sf_file"; then
                log "soft-float: removed incompatible staged binary: ${_sf_file##*/}"
            else
                log "soft-float: cannot clear incompatible staged binary: ${_sf_file##*/}" >&2
                _sf_staged_rc=1
            fi
        fi
    done
    return "$_sf_staged_rc"
}

bin_purge() {
    BA_VAL=$(bin_arch strict) || return 0
    [ "$BA_VAL" = armv7sf ] || return 0
    BA_DONE=1
    _sf_names=$(bin_sf_names) || return 1
    [ -f "$ENODIA_DIR/store-lib.sh" ] || { log 'soft-float: purge skipped (store-lib.sh unavailable)'; return 1; }
    . "$ENODIA_DIR/store-lib.sh"
    _sf_store=; [ "$1" = store ] && _sf_store=$2
    store_purge_bins "$_sf_store" bin_sf_keep $_sf_names
}

bin_purge_report() {
    if _bpr_out=$(bin_purge "$@" 2>&1); then
        [ -z "$_bpr_out" ] || log "$_bpr_out"
        return 0
    fi
    log "$_bpr_out" >&2
    # Keep the last failure for the dump, even when the caller discards output.
    _bpr_tmp=$(mktemp /tmp/enodia-bin-purge.XXXXXX 2>/dev/null) || return 1
    _bpr_log=/tmp/enodia-bin-purge.log
    { printf '[%s] soft-float: bin-purge %s failed\n%s\n' "$(date '+%F %T')" "${1:-resident}" "$_bpr_out" > "$_bpr_tmp" &&
        [ ! -d "$_bpr_log" ] && mv -f "$_bpr_tmp" "$_bpr_log"; } 2>/dev/null || rm -f "$_bpr_tmp"
    return 1
}
# Где лежат бинари — у владельца ответа (store-lib.sh), ОДНИМ заходом в библиотеку на весь срез:
# «имя⇥форма⇥файл-на-диске⇥путь-запуска» построчно. Для образа файл — `<dir>/<name>.sqfs` (его
# сверяем с манифестом), а путь запуска — `/tmp/enodia-img/<name>/<name>` (его сверяем с `/proc/<pid>/exe`).
bs_paths() {
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then
        ( . "$ENODIA_DIR/store-lib.sh" >/dev/null 2>&1
          for _n in "$@"; do
              _fm=$(command -v bin_form >/dev/null 2>&1 && bin_form "$_n"); [ -n "$_fm" ] || _fm=upx
              _ff=$(command -v bin_file >/dev/null 2>&1 && bin_file "$_n" || bin_path "$_n")
              printf '%s\t%s\t%s\t%s\n' "$_n" "$_fm" "$_ff" "$(bin_path "$_n")"
          done )
    else
        for _n in "$@"; do printf '%s\tupx\t%s\t%s\n' "$_n" "$ENODIA_BIN/$_n" "$ENODIA_BIN/$_n"; done
    fi
}
bs_scan_procs() {   # single /proc/[0-9]*/exe scan for deleted UPX (BS_DEL) and live/detached image (BS_IMG)
    _bsp_p=${BS_PROC:-/proc}
    _bsp_ls=$(ls -l "$_bsp_p"/[0-9]*/exe 2>/dev/null)
    BS_DEL=$(printf '%s\n' "$_bsp_ls" | sed -n "s#^.* $_bsp_p/\\([0-9][0-9]*\\)/exe -> \\(.*\\) (deleted)\$#\\1 \\2#p")
    BS_IMG=$(command -v img_procs_from_ls >/dev/null 2>&1 && printf '%s\n' "$_bsp_ls" | img_procs_from_ls "$_bsp_p" || :)
}
# 0 = живой процесс исполняет ДРУГУЮ сборку этого бинаря (файл заменили под ним). Список — из $BS_DEL и $BS_IMG.
# «Та же сборка» по хешу удалённого/отсоединённого exe запоминаем В ОЗУ (`$BS_RUN_SAME`, ключ «pid размер mtime + sha стоящего»):
# после переезда на накопитель демон работает с удалённого файла до перезапуска, и без памяти КАЖДЫЙ показ экрана и каждый клик
# плана заново читал 8 МБ xray на каждый экземпляр (ревью ветки, круг 2). Ключ с pid — перезапуск даёт новый; файл гибнет с ребутом.
BS_RUN_SAME=/tmp/enodia-bin-run.same
# The pids themselves (one per line), not just "is there one": the restart in Components has to know WHICH processes, so it can
# hand each to its owner (packages.sh::rst_unit). One loop serves both answers, so "flagged stale" and "restarted" can't disagree.
bs_stale_pids() {   # $1 = имя, $2 = путь исполняемого (`bin_path`), $3 = sha (для UPX) или пусто (для образа: считаем лениво по $2), $4 = form (upx|image)
    [ -n "$BS_DEL" ] || [ -n "$BS_IMG" ] || return 0
    _bsp_proc=${BS_PROC:-/proc}
    _brs=$(stat -c %s "$2" 2>/dev/null)
    _bdi=$(stat -c '%d:%i' "$2" 2>/dev/null)
    _brh=""; [ "${4:-upx}" != image ] && _brh=$3
    _bsp_check() {
        _bpid=$1
        if [ -n "$_bdi" ]; then
            _bpdi=$(stat -L -c '%d:%i' "$_bsp_proc/$_bpid/exe" 2>/dev/null) || return 0
            [ "$_bpdi" = "$_bdi" ] && return 0
        fi
        _bps=$(stat -L -c '%s %Y' "$_bsp_proc/$_bpid/exe" 2>/dev/null) || return 0
        [ -n "$_brs" ] && [ "${_bps% *}" = "$_brs" ] || { echo "$_bpid"; return 0; }
        [ -n "$_brh" ] || _brh=$(file_sha256 "$2")
        [ -n "$_brh" ] || { echo "$_bpid"; return 0; }
        _brk="$_bpid $_bps $_brh"
        grep -qxF "$_brk" "$BS_RUN_SAME" 2>/dev/null && return 0
        if [ "$(file_sha256 "$_bsp_proc/$_bpid/exe")" = "$_brh" ]; then echo "$_brk" >> "$BS_RUN_SAME" 2>/dev/null; else echo "$_bpid"; fi
    }
    { [ -z "$BS_DEL" ] || printf '%s\n' "$BS_DEL" | awk -v n="$1" '{ x=$2; sub(/^.*\//,"",x); if (x==n) print $1 }'
      [ -z "$BS_IMG" ] || printf '%s\n' "$BS_IMG" | awk -v n="$1" '$2 == n { print $1 }'; } | while read -r _bpid; do
        [ -n "$_bpid" ] && _bsp_check "$_bpid"
    done
    return 0
}
# Cheap first answer, without a process: nobody runs a replaced file or an image of this name.
bs_proc_seen() {
    case "$BS_DEL$GH_NL" in *"/$1$GH_NL"*|*"/$1 "*) return 0 ;; esac
    case "$BS_IMG$GH_NL" in *" $1$GH_NL"*) return 0 ;; esac
    return 1
}
bs_run_old() { bs_proc_seen "$1" && [ -n "$(bs_stale_pids "$1" "$2" "$3" "$4" | head -n 1)" ]; }
# bin-status [имя…] — строка на бинарь: имя⇥состояние⇥стоит⇥доступна⇥работает.
#   состояние: absent (файла нет) · current (хеш совпал с опубликованной сборкой своей арки) · outdated (манифест знает хеш
#   своей арки, и он другой — новая сборка приехала с обновлением кода)
#   · unknown (сверять не с чем: в коде нет манифеста);
#   стоит — версия стоящего, если её удалось узнать; доступна — версия в манифесте; работает — `old`, когда живой процесс
#   исполняет сборку, которую уже заменили. Без имён — все бинари манифеста.
# В СЕТЬ НЕ ХОДИТ: манифест лежит в каталоге кода (его зовут синхронно экран «Компоненты», план движка и дамп).
bm_names() { [ -s "$BM_FILE" ] && awk -F'\t' '$1 !~ /^#/ && $1 !~ /\.sqfs$/ && NF >= 4 { print $1 }' "$BM_FILE" | sort -u; }
bs_pick_col() { printf '%s\n' "$_bsp" | awk -F'\t' -v n="$1" -v c="$2" '$1 == n { print $c; exit }'; }
# ONE table for the whole slice: for every name of $_bsp — form, file, path to run, the manifest's name for that form, the version
# available, the digest remembered for exactly these bytes (path, size, mtime), and what follows from it: the published version with
# that digest, the version remembered with it, «the manifest knows a digest» and «there is nothing new to remember». The rules are
# bm_field's, bm_ver_of's, bs_sha's and bs_ver_note's.
bs_table() {   # [$1 = the manifest's name, $2 = its digest]: just computed, whether or not the cache could take it
    _btt_name=${1:-}; _btt_sha=${2:-}
    _btt_ok=0; if _btt=$(bin_arch trusttunnel-client); then _btt_ok=1; fi
    _btf=; _btt_ifs=$IFS; IFS=$GH_NL
    set -f; set --
    for _btl in $_bsp; do
        _btl=${_btl#*"$GH_TAB"}; _btl=${_btl#*"$GH_TAB"}; _btl=${_btl%%"$GH_TAB"*}
        if [ -f "$_btl" ]; then set -- "$@" "$_btl"; fi
    done
    set +f; IFS=$_btt_ifs
    [ "$#" = 0 ] || _btf=$(stat -c "S$GH_TAB%s %Y %n" "$@" 2>/dev/null)
    set --
    [ ! -s "$BM_FILE" ] || set -- "$@" src=1 "$BM_FILE"
    [ ! -s "$BS_CACHE" ] || set -- "$@" src=2 "$BS_CACHE"
    printf '%s\n%s\n' "$_bsp" "$_btf" | awk -F'\t' -v OFS='\t' -v src=0 -v arch="$BA_VAL" -v tt="$_btt" -v ttok="$_btt_ok" -v fresh="$_btt_name" -v digest="$_btt_sha" '
        function arch_of(b) { sub(/\.sqfs$/, "", b); known=1; if (b != "trusttunnel-client" && b != "usque") return arch; known=ttok+0; return tt }
        src == 0 && $1 == "S" {
            i=index($2, " "); r=substr($2, i+1); j=index(r, " ")
            key[substr(r, j+1)]=substr($2, 1, i+j-1); next
        }
        src == 0 { if ($1 != "" && !($1 in form)) { name[++n]=$1; form[$1]=($2 == "" ? "upx" : $2); file[$1]=$3; run[$1]=$4 }; next }
        src == 1 {
            a=arch_of($1); if (!known) next
            if (a != "") { if ($2 == a && !($1 in best)) { best[$1]=1; ver[$1]=$4; sum[$1]=$5 } }
            else { s=$3+0; if (!($1 in best) || s > best[$1]) { best[$1]=s; ver[$1]=$4; sum[$1]=$5 } }
            if ($4 != "" && (a == "" || $2 == a) && !(($1, $5) in pub)) pub[$1, $5]=$4
            next
        }
        length($4) == 64 && !(($1, $2, $3) in sha) { sha[$1, $2, $3]=$4 }
        !(($1, $4) in was) { was[$1, $4]=$5; wasarch[$1, $4]=$6 }
        END {
            for (i=1; i<=n; i++) {
                b=name[i]; m=(form[b] == "image" ? b ".sqfs" : b); a=arch_of(b)
                h=(file[b] in key) ? sha[m, file[b], key[file[b]]] : ""
                if (m == fresh) h=digest
                v=ver[m]; if (v == "") v=ver[b]
                c=(h == "" ? "" : pub[m, h]); w=(h == "" ? "" : was[m, h])
                quiet=(!known || (("v" w) == ("v" c) && (a == "" || wasarch[m, h] == a)))   # as text: "1.10" is not "1.1"
                print b, form[b], file[b], run[b], m, v, h, c, w, (length(sum[m]) == 64 ? 1 : 0), (quiet ? 1 : 0)
            }
        }' - "$@"
}
bs_row() {   # $1 = name -> its fields; cut by hand, `read` with a tab in IFS would swallow an empty one
    _fm=upx; _fp=; _rp=; _mn=$1; _av=; _h=; _cv=; _wv=; _bx=0; _quiet=0
    _bsr_ifs=$IFS; IFS=$GH_NL
    set -f
    for _bsr in $_bst_tab; do
        case "$_bsr" in "$1$GH_TAB"*) ;; *) continue ;; esac
        _bsr=${_bsr#*"$GH_TAB"}; _fm=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _fp=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _rp=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _mn=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _av=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _h=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _cv=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _wv=${_bsr%%"$GH_TAB"*}
        _bsr=${_bsr#*"$GH_TAB"}; _bx=${_bsr%%"$GH_TAB"*}
        _quiet=${_bsr#*"$GH_TAB"}
        break
    done
    set +f; IFS=$_bsr_ifs
}
bin_status() {
    bin_elf_load
    BA_VAL=$(bin_arch); BA_DONE=1
    bs_scan_procs
    _bsn="$*"
    [ -n "$_bsn" ] || _bsn=$(bm_names)
    _bsp=$(bs_paths $_bsn)
    _bst_tab=$(bs_table)
    for _n in $_bsn; do
        bs_row "$_n"
        if [ -z "$_fp" ] || [ ! -f "$_fp" ]; then printf '%s\tabsent\t\t%s\t\n' "$_n" "$_av"; continue; fi
        if [ -z "$_h" ]; then
            _h=$(bs_sha "$_mn" "$_fp")
            if [ -n "$_h" ]; then _bst_tab=$(bs_table "$_mn" "$_h"); bs_row "$_n"; fi
        fi
        _st=unknown; _run=""
        if [ -n "$_h" ]; then
            if [ -n "$_cv" ]; then
                _st=current; [ "$_quiet" = 1 ] || bs_ver_note "$_mn" "$_fp" "$_h" "$_cv"
            else
                _cv=$_wv
                [ "$_bx" = 1 ] && _st=outdated
            fi
            if [ -f "$_rp" ]; then
                bs_run_old "$_n" "$_rp" "$_h" "$_fm" && _run=old
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$_n" "$_st" "$_cv" "$_av" "$_run"
    done
    return 0
}
# bin-stale [имя…] — WHO runs a replaced build: one line `pid⇥имя` per process. Same judgement as bin-status's `old` (bs_stale_pids),
# for the restart in Components. Empty output = nothing to restart. No network, like bin-status.
bin_stale() {
    bs_scan_procs
    [ -n "$BS_DEL" ] || [ -n "$BS_IMG" ] || return 0
    _bsn="$*"
    [ -n "$_bsn" ] || _bsn=$(bm_names)
    _bsp=$(bs_paths $_bsn)
    for _n in $_bsn; do
        _fm=$(bs_pick_col "$_n" 2); [ -n "$_fm" ] || _fm=upx
        _fp=$(bs_pick_col "$_n" 3)
        _rp=$(bs_pick_col "$_n" 4)
        _mn="$_n"; [ "$_fm" = image ] && _mn="$_n.sqfs"
        [ -n "$_fp" ] && [ -f "$_fp" ] && [ -f "$_rp" ] || continue
        _h=$(bs_sha "$_mn" "$_fp"); [ -n "$_h" ] || continue
        bs_stale_pids "$_n" "$_rp" "$_h" "$_fm" | while read -r _sp; do printf '%s\t%s\n' "$_sp" "$_n"; done
    done
    return 0
}
# Закачка кладёт хеш того, что положила, сразу: следующему показу экрана читать восемь мегабайт заново незачем. Версию — только
# если хеш совпал с манифестом ЭТОЙ арки (иначе молчим: «стоит ?» честнее выдуманного).
bs_seed() {   # $1 = имя, $2 = куда легло, $3 = путь по репо (bin/<арка>/<имя>.user), [$4 = хеш, уже посчитанный сверкой]
    _bsh=$4; [ -n "$_bsh" ] || _bsh=$(file_sha256 "$2"); [ -n "$_bsh" ] || return 0
    _bsa=""; case "$3" in bin/*/*) _bsa=${3#bin/}; _bsa=${_bsa%%/*} ;; esac
    _bsv=""; [ -s "$BM_FILE" ] && _bsv=$(awk -F'\t' -v n="$1" -v h="$_bsh" -v a="$_bsa" '$1 == n && $5 == h && $4 != "" && (a == "" || $2 == a) { print $4; exit }' "$BM_FILE")
    _bs_as=""; [ -n "$_bsv" ] && _bs_as=$_bsa
    bs_put "$1" "$2" "$(bs_key "$2")" "$_bsh" "$_bsv" "$_bs_as"
}

# --- Скачать бинарь bin/<арка>/<name>.user в dst (рабочее имя без .user) с проверкой.
#     fetch-bin <name> <dst> [minsize]. Используется packages.sh, proto-install.sh, zapret.sh.
#     ЯКОРЬ — строка СВОЕЙ арки в подписанном манифесте (размер + sha256, разбор у BM_FILE): её нет — не ставим ничего,
#     ни скачанного, ни загруженного. minsize можно не передавать: размер своей сборки — из той же строки (FB_SIZE), и
#     файл ДРУГОГО размера, скачанный целиком, — другая сборка, а не обрыв (обрыв curl отдаёт кодом ≠ 0).
#     КАНАЛЫ — по очереди (bin_srcs). Сборка по адресу не та — это не подмена и не повод стоп: на ветке к следующему
#     релизу лежит уже другая сборка, а верную держит тег. Не сошлось нигде — «на GitHub другая сборка, обновите систему».
# URL каналов построчно, без повторов (тег может совпасть с $GH_REF при пришпиленном `.gh-ref`).
bin_srcs() {
    _bst=$(local_tag)
    { [ -n "$_bst" ] && echo "https://raw.githubusercontent.com/$REPO/$_bst/$1"
      echo "$RAW/$1"
      bin_asset_url "$1"; } | awk 'NF && !s[$0]++'
}
fetch_bin() {
    name="$1"; dst="$2"; minsz="$3"
    FB_ARCH=$(bin_arch "$name") || { log 'This program requires ARM64 or ARMv7 VFPv3'; return 1; }
    case "$minsz" in ''|*[!0-9]*|0) minsz="" ;; esac
    # Файл, загруженный с компьютера (bin-stage), — первым: человек положил его именно потому, что GitHub недоступен. Затем — скачанный
    # заранее движком (bin-prefetch). Чужой каталог — мимо, не трогая его файлов (разбор у bstage_ok). Закачка заранее сама локальные
    # источники не спрашивает (FB_NOLOCAL).
    FB_WHY=""
    if [ "$FB_NOLOCAL" != 1 ]; then
        if bstage_ok && [ -f "$BIN_STAGE/$name" ] && fetch_bin_staged "$name" "$dst"; then return 0; fi
        if bstage_ok "$BIN_PREFETCH" && [ -f "$BIN_PREFETCH/$name" ] && fetch_bin_staged "$name" "$dst" "$BIN_PREFETCH"; then return 0; fi
    fi
    [ "${FB_LOCAL_ONLY:-0}" != 1 ] || { log "[fetch-bin] FAIL: ${FB_WHY:-подготовленный файл $name пропал}"; return 1; }
    if [ -z "$FB_ARCH" ]; then log "[fetch-bin] FAIL: архитектуру роутера опознать не вышло — какую сборку $name ставить, неизвестно"; return 1; fi
    _fbl=$(bm_line "$name" "$FB_ARCH"); FB_WANT=${_fbl#* }; FB_SIZE=${_fbl%% *}
    if [ "${#FB_WANT}" != 64 ]; then
        if [ -s "$BM_FILE" ]; then log "[fetch-bin] FAIL: «$name» ($FB_ARCH) нет в манифесте бинарей установленной версии — ставить нечего"
        else log "[fetch-bin] FAIL: в установленном коде нет манифеста бинарей ($BM_REL) — сверить сборку не с чем; обновите систему"; fi
        return 1
    fi
    case "$FB_SIZE" in ''|*[!0-9]*) FB_SIZE="" ;; esac
    _rel="bin/$FB_ARCH/$name.user"
    # ИТОГ — ПЕРВАЯ причина, которая не «файла нет» (404) и не «другая сборка»: поверх настоящего «накопитель без exec» или
    # «не ELF» последней строкой FAIL (её берут движок компонентов и Zapret) выходило бы «на GitHub нет файла по этому пути» от
    # резервного канала (ревью шага 6c, круг 3). И только ДО первой «другой сборки»: адрес с другой сборкой уже сказал, что GitHub
    # жив и файл там есть, — сбой следующего канала (сеть, 429 резерва) перебил бы честное «обновите систему» (ревью ветки, круг 1).
    _fbw=""; _fbo=0; _bref=0; _brc=
    for _bsrc in $(bin_srcs "$_rel"); do
        gh_fetch_left 1 >/dev/null || { [ -n "$_fbw" ] || _fbw="превышено время ожидания закачки $name"; break; }
        if fetch_bin_one "$_bsrc" "$_rel" "$name" "$dst" "$minsz"; then return 0; fi
        [ "$FB_OTHER" = 1 ] && _fbo=1
        [ "$_fbo" = 1 ] && continue
        [ "$FB_404" = 1 ] || [ -n "$_fbw" ] || _fbw=$FB_WHY
        gh_code_refused && { _bref=1; _brc=$(gh_code_get); }
    done
    # Отказ ПО ЧАСТОТЕ (429/403) хотя бы от одного канала — главная причина: судим по ЛЮБОМУ каналу, а не по последнему
    # (последний может ответить 404 — ассет не залит — и «нас отшили» потерялось бы). Код отказа ВОЗВРАЩАЕМ: иначе поверх 429
    # остаётся 404 от ненайденного ассета, и первый же, кто покажет человеку gh_code_reason, отправит его чинить не то.
    if [ "$_bref" = 1 ]; then [ -n "$_brc" ] && gh_code_note "$_brc"; log "[fetch-bin] FAIL: не скачался $name — $(gh_code_reason "$_brc")"; return 1; fi
    if [ -n "$_fbw" ]; then log "[fetch-bin] FAIL: $_fbw"
    # Дорога — та, что есть ВСЕГДА (ревью ветки, круг 2): экран «Обновление» бывает скрыт (канал заморожен), а файл из архива
    # установщика ЭТОЙ версии — ровно та сборка, что знает её манифест.
    elif [ "$_fbo" = 1 ]; then _fbv=$(local_name); log "[fetch-bin] FAIL: на GitHub лежит другая сборка $name, чем та, что знает установленная версия — обновите систему или загрузите bin/$FB_ARCH/$name.user из архива установщика${_fbv:+ $_fbv} («Файлы с компьютера»)"
    else log "[fetch-bin] FAIL: на GitHub нет $_rel ни на теге релиза, ни в ветке $GH_REF"; fi
    return 1
}

# --- ЗАГРУЗКА БИНАРЯ С КОМПЬЮТЕРА: установка без доступа к GitHub (решение пользователя 30.09.2026) --------------------------
# Человек с закрытым GitHub (или архивом проекта из Telegram/флешки) кладёт бинарь из архива (`bin/<арка>/<имя>.user`) через
# панель. Меняется ТОЛЬКО ИСТОЧНИК файла: ставит его тот же движок компонентов тем же fetch_bin, в то же место и с теми же
# проверками. ЯКОРЬ ДОВЕРИЯ — тот же подписанный манифест из пакета кода (BM_FILE): размер и sha256 сборки своей арки. Без
# суммы в манифесте загрузку не принимаем вовсе: «что-то исполняемое мимо сверки» — ровно то, от чего сверка заведена.
# ХРАНИЛИЩЕ — /tmp (ОЗУ: 8-МБ xray не должен ложиться на 20-МБ флеш дважды), каталог СВОЙ (наш uid, 0700, не симлинк). Он в
# общем /tmp, и процесс nobody мог бы завести его заранее и подменить файл после приёма ⇒ чужой каталог сносим и заводим
# заново, а fetch_bin сверяет ЕЩЁ РАЗ свою копию, уже лёгшую рядом с местом установки, а не файл в /tmp. До ребута: принятый,
# но не поставленный файл живёт в ОЗУ, пока его не заберёт установка (или ребут).
BIN_STAGE=/tmp/enodia-bin-stage
# Hidden from the binary inventory. update_upload_ram accounts for the pair.
MOD_ARCHIVE="$BIN_STAGE/.module-archive"
MOD_RECEIPT="$BIN_STAGE/.module-receipt"
# ЗАКАЧКА ЗАРАНЕЕ (решение пользователя 01.10.2026): движок компонентов сперва кладёт СЮДА всё, что качает план, и лишь потом снимает
# и ставит — не скачалось хоть что-то ⇒ не тронуто ничего. Прежде снятия шли ДО закачки, а пре-чек спрашивал только сеть: «на GitHub
# другая сборка» (нет тега, чужой .gh-repo, дев-код) оставляла без обоих компонентов. Каталог — ОТДЕЛЬНЫЙ от загрузок с компьютера:
# перечень `bin-staged` (панель: «загружено с компьютера») его не видит; гарды — те же (bstage_ok/bstage_dir с каталогом аргументом),
# а установка сверяет копию с манифестом ещё раз — тем же fetch_bin_staged.
BIN_PREFETCH=/tmp/enodia-bin-prefetch
if [ -n "${UPDATE_WS_DIR:-}" ]; then BIN_PREFETCH=$UPDATE_WS_DIR/prefetch; fi
# «Каталог наш» (наш uid, 0700, не симлинк) — ТОЛЬКО ЧИТАЕТ, и спрашивают его ВСЕ потребители. Для перечня и установки чужой
# каталог = «ничего не загружено»: его файлы не в счёт и не трогаются. Прежде проверял только приём, и симлинк хранилища на каталог
# бинарей превращал установочное «не сошлось — убрать из хранилища» в удаление СТОЯЩЕГО бинаря (ревью с.88, подтверждено песочницей).
bstage_ok() {   # [$1 = каталог; по умолчанию — хранилище загрузок с компьютера]
    _bsd=${1:-$BIN_STAGE}; _bsd_me="$(id -u 2>/dev/null) 700"
    [ -d "$_bsd" ] && [ ! -L "$_bsd" ] && [ "$(stat -c '%u %a' "$_bsd" 2>/dev/null)" = "$_bsd_me" ]
}
# Приём: свой каталог. Чужой — НЕ СНОСИМ, а отодвигаем переименованием: `rm -rf` обходит дерево (lstat, потом opendir), и процесс
# nobody, подменив вложенный каталог симлинком в этом окне, увёл бы root сносить чужое, например настройки (ревью с.88, круг 2). `mv`
# дерево не обходит (симлинк переименовывается сам, цель не тронута); отодвинутое — мусор чужого процесса в /tmp, уйдёт с ребутом.
# КУДА отодвигать — в СВЕЖИЙ `mktemp -d` (0700, имя непредсказуемо), а не на имя `…foreign.<pid>` (ревью порции «закачка заранее»,
# находка 4): то имя nobody мог заготовить симлинком на каталог root, и `mv` положил бы его подложенный файл ВНУТРЬ цели (web/cgi-bin,
# hotplug) — а с закачкой заранее через этот гард идёт КАЖДАЯ установка компонента.
bstage_dir() {   # [$1 = каталог]
    _bdd=${1:-$BIN_STAGE}
    bstage_ok "$_bdd" && return 0
    if [ -e "$_bdd" ] || [ -L "$_bdd" ]; then
        _bdq=$(mktemp -d /tmp/enodia-foreign.XXXXXX 2>/dev/null) || return 1
        mv -f "$_bdd" "$_bdq/" 2>/dev/null || return 1
    fi
    mkdir -m 700 "$_bdd" 2>/dev/null
    bstage_ok "$_bdd"
}
# «байты sha256» опубликованной сборки СВОЕЙ арки (пусто — строки нет или арка не опознана: чужую арку не подставляем, она у нас
# не исполнится). Сеть не нужна — манифест лежит в каталоге кода.
bm_line() {
    [ -s "$BM_FILE" ] || return 0
    _bla=$2; [ -n "$_bla" ] || _bla=$(bin_arch_for "$1") || return 0
    [ -n "$_bla" ] || return 0
    awk -F'\t' -v n="$1" -v a="$_bla" '$1 == n && $2 == a { print $3 " " $5; exit }' "$BM_FILE"
}
# bin-stage <имя> <файл> — принять загруженный файл. 0 + «OK: …» — лёг в хранилище; 1 + «FAIL: причина». Источник — времянка
# вызывающего (CGI), убираем её в обоих исходах. Причину называем ПО ДЕЛУ: чужая арка, оборванный файл, чужой файл — у каждой
# своё действие человека.
cmd_bin_stage() {
    _sn="$1"; _sf="$2"
    _stage_arch=$(bin_arch "$_sn") || { echo 'FAIL: This program requires ARM64 or ARMv7 VFPv3'; return 1; }
    bin_name_ok "$_sn" || { rm -f "$_sf"; echo "FAIL: имя компонента не по форме"; return 1; }
    [ -f "$_sf" ] || { echo "FAIL: файл не получен"; return 1; }
    bstage_dir || { rm -f "$_sf"; echo "FAIL: не завести своё хранилище в /tmp (место в ОЗУ?)"; return 1; }
    _sl=$(bm_line "$_sn" "$_stage_arch")
    if [ -z "$_sl" ]; then
        rm -f "$_sf"; echo "FAIL: «$_sn» нет в манифесте бинарей для этого роутера — это не файл проекта (или архитектура роутера не опознана)"; return 1
    fi
    _ssz=${_sl%% *}; _ssh=${_sl#* }
    if [ "${#_ssh}" != 64 ]; then
        rm -f "$_sf"; echo "FAIL: в манифесте нет суммы «$_sn» — проверить файл нечем (обновите систему)"; return 1
    fi
    _sgot=$(stat -c %s "$_sf" 2>/dev/null)
    _sh=$(file_sha256 "$_sf")
    if [ -z "$_sh" ]; then rm -f "$_sf"; echo "FAIL: нечем посчитать sha256 (нет openssl)"; return 1; fi
    if [ "$_sh" != "$_ssh" ]; then
        _soa=$(awk -F'\t' -v n="$_sn" -v h="$_sh" '$1 == n && $5 == h { print $2; exit }' "$BM_FILE" 2>/dev/null)
        rm -f "$_sf"
        # Самый частый случай с подписанным манифестом — файл из архива ДРУГОЙ версии (ревью ветки, круг 1): называем версию,
        # которую знает стоящий код, — её архив и нужен.
        if [ -n "$_soa" ]; then echo "FAIL: это «$_sn» для другой архитектуры ($_soa), а роутеру нужна $_stage_arch — возьмите bin/$_stage_arch/$_sn.user"
        else _slv=$(local_name); echo "FAIL: это не та сборка «$_sn», что знает установленная версия${_slv:+ $_slv} — файл из архива другой версии или оборван (у своей $_ssz байт, у этого $_sgot); возьмите bin/$_stage_arch/$_sn.user из архива${_slv:+ $_slv}"; fi
        return 1
    fi
    # Уже стоит ЭТА сборка — принимать нечего: перечень убрал бы файл тут же, а «принят — его поставит установка» было бы неправдой
    # (ревью с.88, круг 2). Хеш стоящего — из кэша bin-status (bs_sha), тот же ответ, что у перечня.
    _snb=${_sn%.sqfs}
    _sp=$(bs_paths "$_snb" | awk -F'\t' 'NR==1{print $3}')
    if [ -f "$_sp" ] && [ "$(bs_sha "$_sn" "$_sp")" = "$_ssh" ]; then
        rm -f "$_sf"; echo "FAIL: «$_sn» $(bm_field "$_sn" 4 max) уже стоит — загружать не нужно"; return 1
    fi
    # Сумма принятого — рядом, ДО самого файла (перечень видит файл только вместе с ней): по ней bin-staged дёшево, без чтения
    # мегабайт, узнаёт, что манифест с тех пор сменился и файл уже не та сборка.
    { printf '%s\n' "$_sh" > "$BIN_STAGE/$_sn.sha" && mv -f "$_sf" "$BIN_STAGE/$_sn"; } 2>/dev/null || {
        rm -f "$_sf" "$BIN_STAGE/$_sn.sha"; echo "FAIL: не положить файл в хранилище"; return 1; }
    echo "OK: $_sn $(bm_field "$_sn" 4 max) принят — его поставит установка компонента"
}
# Что принято и ЕЩЁ НУЖНО — имена построчно. Движок решает по ним, спрашивать ли GitHub (ДО удалений), панель — что загружено. Отсюда
# два фильтра, оба дешёвые: (1) сумма, записанная при приёме, равна сумме СЕГОДНЯШНЕГО манифеста — иначе он сменился (переустановка
# с ПК, «Проверить»), файл уже не та сборка, и движок пропустил бы проверку сети, снял бы старое и не поставил новое; (2) стоящий
# бинарь — не эта же сборка (хеш — из кэша bin-status): такой файл установка не заберёт никогда, а панель обещала бы «поставит
# „Применить“». Не прошедший фильтр убираем — он в ОЗУ и больше не пригодится. Чужой каталог — пусто (разбор у bstage_ok).
cmd_bin_staged() {
    bstage_ok || return 0
    BA_VAL=$(bin_arch); BA_DONE=1
    for _bf in "$BIN_STAGE"/*; do
        [ -f "$_bf" ] || continue
        _bn=${_bf##*/}
        bin_name_ok "$_bn" || continue
        _bl=$(bm_line "$_bn"); _bm=${_bl#* }
        if [ "${#_bm}" != 64 ] || [ "$(cat "$_bf.sha" 2>/dev/null)" != "$_bm" ]; then rm -f "$_bf" "$_bf.sha"; continue; fi
        _bnb=${_bn%.sqfs}
        _bp=$(bs_paths "$_bnb" | awk -F'\t' 'NR==1{print $3}')
        if [ -f "$_bp" ] && [ "$(bs_sha "$_bn" "$_bp")" = "$_bm" ]; then rm -f "$_bf" "$_bf.sha"; continue; fi
        echo "$_bn"
    done
    return 0
}
# Убрать всё принятое (кнопка панели «Убрать»): принятое живёт в ОЗУ до установки или ребута, и панель, показав «загружено», обязана
# уметь это снять — не заводим того, чего сами не снимем (ревью с.88, круг 2). Чужой каталог не трогаем (разбор у bstage_ok).
# С аргументом — тот же разбор для другого своего каталога (скачанное заранее: движок снимает его в начале операции и ловушкой выхода).
cmd_bin_unstage() {   # [$1 = каталог]
    _bud=${1:-$BIN_STAGE}
    bstage_ok "$_bud" || return 0
    for _bf in "$_bud"/*; do if [ -f "$_bf" ]; then rm -f "$_bf"; fi; done
    return 0
}
ws_bound_message() {
    case "$1" in
        data_free)  printf '%s' 'не хватает места на флеше' ;;
        store_free) printf '%s' 'не хватает места на накопителе' ;;
        *)          printf 'предел рабочего места (%s)' "$1" ;;
    esac
}

# bin-prefetch <имя> — скачать заранее в ОЗУ (разбор у BIN_PREFETCH): тот же fetch_bin с той же сверкой по подписанному манифесту, но
# в свой каталог, МИМО локальных источников (иначе он взял бы файл из самого этого каталога — перенос в себя кончается `rm` исходника)
# и без записи в кэш хеша (кэш — про файл на месте установки; его посеет установка из скачанного). Итог — последней строкой FAIL, как
# у закачки: её поднимает движок.
cmd_bin_prefetch() {
    bin_name_ok "$1" || { log "[fetch-bin] FAIL: имя компонента не по форме"; return 1; }
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then
        _cbp_sz=$(bin_size "$1")
        if [ "$_cbp_sz" -le 0 ] || ! update_ws_grow "$(update_ws_round "$_cbp_sz")"; then
            log "[fetch-bin] FAIL: $(ws_bound_message "${UPDATE_WS_BOUND:-size}")"; return 1
        fi
    fi
    bstage_dir "$BIN_PREFETCH" || { log "[fetch-bin] FAIL: не завести каталог для закачки заранее в /tmp (место в ОЗУ?)"; return 1; }
    rm -f "$BIN_PREFETCH/$1"
    FB_NOLOCAL=1; FB_NOSEED=1
    fetch_bin "$1" "$BIN_PREFETCH/$1" ""
}
# Загруженный файл — ВМЕСТО СЕТИ. Сверяем СВОЮ копию (уже рядом с местом установки) с манифестом: файл в общем /tmp мог смениться
# после приёма. Прочее — как у закачки: ELF/squashfs, право на исполнение/чтение, кэш хеша. Не сошлось — файл из хранилища убираем
# (второй раз он не сойдётся) и отдаём слово закачке с GitHub.
fetch_bin_staged() {   # $1 = имя, $2 = куда, [$3 = каталог-источник: по умолчанию — загрузки с компьютера; BIN_PREFETCH — скачанное заранее]
    _fsn="$1"; _fsd="$2"; _fsc=${3:-$BIN_STAGE}
    if [ "$_fsc" = "$BIN_PREFETCH" ]; then _fsw="скачанный заранее"; log "[fetch-bin] $_fsn <- скачан заранее"
    else _fsw="загруженный"; log "[fetch-bin] $_fsn <- файл, загруженный с компьютера"; fi
    _fsl=$(bm_line "$_fsn" "$FB_ARCH"); _fss=${_fsl#* }
    [ "${#_fss}" = 64 ] || { rm -f "$_fsc/$_fsn" "$_fsc/$_fsn.sha"; fb_fail "$_fsn: в манифесте нет суммы — $_fsw файл не проверить"; return 1; }
    GH_BGDL="$_fsd.dl"   # уборка выхода (gh_bg_stop) снимает копию, не доехавшую до `mv`
    cp "$_fsc/$_fsn" "$_fsd.dl" 2>/dev/null || { rm -f "$_fsd.dl"; fb_fail "не скопировать $_fsw $_fsn (место?)"; return 1; }
    _fsh=$(file_sha256 "$_fsd.dl")
    if [ "$_fsh" != "$_fss" ]; then rm -f "$_fsd.dl" "$_fsc/$_fsn" "$_fsc/$_fsn.sha"; fb_fail "$_fsw $_fsn не совпал с манифестом"; return 1; fi
    if ! bin_magic_ok "$_fsn" "$_fsd.dl"; then
        rm -f "$_fsd.dl" "$_fsc/$_fsn" "$_fsc/$_fsn.sha"
        case "$_fsn" in *.sqfs) fb_fail "$_fsw $_fsn не squashfs (не образ)" ;; *) fb_fail "$_fsw $_fsn не ELF (не бинарь)" ;; esac
        return 1
    fi
    fetch_bin_publish "$_fsn" "$_fsd" || return 1
    rm -f "$_fsc/$_fsn" "$_fsc/$_fsn.sha"
    bs_seed "$_fsn" "$_fsd" "bin/$FB_ARCH/$_fsn.user" "$_fsh"
    if [ "$_fsc" = "$BIN_PREFETCH" ]; then log "[fetch-bin] OK: $_fsn (скачан заранее) -> $_fsd"
    else log "[fetch-bin] OK: $_fsn (загружен с компьютера) -> $_fsd"; fi
}

# --- Путь по репо → URL ассета релиза. Пусто = ассета для него не бывает. ------------
# Пусто отдаём в двух случаях: путь не вида `bin/<арка>/<файл>` (в релизе лежат только бинари)
# ИЛИ источник пришпилен к своему тегу через `.gh-ref` — там бинари обязаны ехать ИЗ ЭТОГО
# СНИМКА, а тег `bin` несёт всегда свежие, и подменять одно другим нельзя.
bin_asset_url() {
    case "$1" in
        bin/*/*) _ba=${1#bin/}; _bn=${_ba#*/}; _ba=${_ba%%/*}; rel_flat_url "$_ba-$_bn" ;;
        *) : ;;
    esac
}
# URL ассета по ПЛОСКОМУ имени — для того, что лежит в релизе рядом с бинарями (SHA256SUMS,
# bin-manifest.txt). Пусто при пришпиленном `.gh-ref`: тег `bin` несёт всегда свежее, и
# подсовывать его снимку под чужим тегом нельзя.
rel_flat_url() { [ "$GH_REF" = main ] || return 0; echo "$GH_REL/$1"; }

# --- Одна попытка закачки конкретного пути. Возвращает 0 только при рабочем бинаре. --
# Отказ канала: строка журнала + причина в FB_WHY и «это 404» в FB_404 — ИТОГ выбирает fetch_bin (разбор там).
# FB_OTHER — «по адресу другая сборка» (sha не тот): не подмена и не сбой, а другой релиз — итог выбирает fetch_bin.
# Строки этой попытки — «[fetch-bin] мимо: …», а не FAIL: итог FAIL пишет fetch_bin, и движок берёт ПОСЛЕДНЮЮ такую строку.
fb_fail() { FB_WHY="$1"; if [ "$2" = 404 ]; then FB_404=1; else FB_404=0; fi; log "[fetch-bin] мимо: $1"; }
fetch_bin_publish() {    # name, destination, [keep verified .dl on failure]
    case "$1" in
        *.sqfs)
            chmod 644 "$2.dl" 2>/dev/null || :
            if [ ! -r "$2.dl" ]; then
                [ "${3:-}" = keep ] || rm -f "$2.dl"
                fb_fail "$1 лёг нечитаемым ($2)"
                return 1
            fi
            sync 2>/dev/null
            mv "$2.dl" "$2" && sync 2>/dev/null || { [ "${3:-}" = keep ] || rm -f "$2.dl"; fb_fail "не смог поставить $1"; return 1; }
            GH_BGDL=
            return 0 ;;
    esac
    # An explicit mode works under a private umask. On exFAT/NTFS the mount decides; check the staged file on the
    # same filesystem before replacing a working executable.
    if ! (
        if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
        if command -v bin_check_exec >/dev/null 2>&1; then
            if [ "$1" = byedpi ] && [ "${2%/*}" != "${BIN_PREFETCH:-}" ]; then
                harden_bin_access "${2%/*}"
                bin_exec_mode "$2.dl" && bin_check_exec "$1" "$2.dl"
            else
                bin_exec_mode "$2.dl"
            fi
        else
            if [ "$1" = byedpi ] && [ "${2%/*}" != "${BIN_PREFETCH:-}" ]; then exit 1; fi
            chmod 755 "$2.dl" 2>/dev/null || :
            [ -x "$2.dl" ]
        fi
    ); then
        [ "${3:-}" = keep ] || rm -f "$2.dl"
        fb_fail "$1 лёг без права на исполнение ($2) — накопитель смонтирован без exec?"
        return 1
    fi
    sync 2>/dev/null; mv "$2.dl" "$2" && sync 2>/dev/null || { [ "${3:-}" = keep ] || rm -f "$2.dl"; fb_fail "не смог поставить $1"; return 1; }
    GH_BGDL=
}
fetch_bin_one() {
    url="$1"; rel="$2"; name="$3"; dst="$4"; minsz="$5"; FB_OTHER=0
    log "[fetch-bin] $name <- $url"
    # Закачка В ФОНЕ (gh_get перебирает anycast-IP) + опрос размера .dl → прогресс/скорость в лог
    # (его опрашивает панель, показывая последнюю строку). Без HEAD за Content-Length (лишний
    # connect-цикл) — печатаем скачанные КБ и среднюю скорость. Быстрая закачка (<2с) проскочит
    # цикл без строк прогресса — норма. Мёртвый IP даст «0 КБ» на ≤8с, затем gh_get берёт живой.
    t0=$(date +%s)
    gh_code_reset          # чтобы ответ прошлого канала не выдали за причину этого
    _fbo_cap=
    if command -v update_ws_capture >/dev/null 2>&1; then _fbo_cap=$FB_SIZE; fi
    gh_get_bg "$url" "$dst.dl" "" "$_fbo_cap" &
    cpid=$!; GH_BGPID=$cpid; GH_BGDL="$dst.dl"
    while kill -0 "$cpid" 2>/dev/null; do
        if ! gh_fetch_left 1 >/dev/null; then gh_bg_stop; break; fi
        sleep 2
        cur=$(stat -c%s "$dst.dl" 2>/dev/null || echo 0); case "$cur" in ''|*[!0-9]*) cur=0;; esac
        # clock-raw: не возраст отметки, а длительность ВНУТРИ одного прогона (t0 взят строкой выше) —
    # клампу по аптайму тут нечего делать.
    el=$(( $(date +%s) - t0 )); [ "$el" -gt 0 ] || el=1
        log "[fetch-bin] $name: $((cur/1024)) КБ ($((cur/1024/el)) КБ/с)"
    done
    wait "$cpid" 2>/dev/null; rc=$?; GH_BGPID=
    # ПРИЧИНУ НАЗЫВАЕМ, а не гадаем. «(сеть/нет места?)» стояло тут годом раньше и оба раза мимо:
    # на 429 сеть в порядке и места вдоволь, а человек по такой строке идёт чинить не то.
    if [ "$rc" != 0 ]; then
        rm -f "$dst.dl"
        _fbc=$(gh_code_get); _why=$(gh_code_reason "$_fbc")
        [ -n "$_why" ] || _why="нет связи с GitHub (или кончилось место)"
        fb_fail "не скачался $name — $_why" "$_fbc"
        return 1
    fi
    sz=$(stat -c%s "$dst.dl" 2>/dev/null || echo 0)
    if [ -n "$minsz" ] && [ "${sz:-0}" -lt "$minsz" ]; then rm -f "$dst.dl"; fb_fail "$name мал ($sz < $minsz) — обрыв закачки"; return 1; fi
    if ! bin_magic_ok "$name" "$dst.dl"; then
        rm -f "$dst.dl"
        case "$name" in *.sqfs) fb_fail "$name не squashfs (не образ)" ;; *) fb_fail "$name не ELF (не бинарь)" ;; esac
        return 1
    fi
    # Закачка целая (код curl 0), а размер не тот — это ДРУГАЯ СБОРКА (на ветке уже следующая), а не обрыв: «мал — обрыв»
    # звал бы человека жать «Применить» по кругу вместо «обновите систему» (ревью ветки, круг 1).
    if [ -n "$FB_SIZE" ] && [ "$sz" != "$FB_SIZE" ]; then
        rm -f "$dst.dl"; fb_fail "$name по этому адресу — другая сборка ($sz байт, а у своей $FB_SIZE)"; FB_OTHER=1; return 1
    fi
    # sha256 ПОСЛЕ размера/ELF (дешёвые отсевы первыми) и ДО chmod+mv — не пускаем на диск исполняемым то, чего
    # установленная версия не знает: сумма — из ПОДПИСАННОГО манифеста (FB_WANT ставит fetch_bin).
    _fbh=$(file_sha256 "$dst.dl")
    if [ -z "$_fbh" ]; then rm -f "$dst.dl"; fb_fail "нечем посчитать sha256 $name (нет openssl) — сверить сборку нечем"; return 1; fi
    if [ "$_fbh" != "$FB_WANT" ]; then
        rm -f "$dst.dl"; fb_fail "$name по этому адресу — другая сборка, не та, что знает установленная версия"; FB_OTHER=1; return 1
    fi
    fetch_bin_publish "$name" "$dst" || return 1
    [ "$FB_NOSEED" = 1 ] || bs_seed "$name" "$dst" "$rel" "$_fbh"
    log "[fetch-bin] OK: $name ($sz байт) -> $dst"
}

# --- Версии. CODE — целое для busybox-сравнения; VERSION — человекочитаемое имя. ----
local_code() { c=$(sed -n 's/^CODE=//p' "$ENODIA_DIR/VERSION" 2>/dev/null | head -1 | tr -d ' \r'); case "$c" in ''|*[!0-9]*) echo 0;; *) echo "$c";; esac; }
# A VERSION file's name — one parse for the installed set and a package (test releases quote it: VERSION="x").
ver_name_of() { sed -n 's/^VERSION=//p' "$1" 2>/dev/null | head -1 | tr -d ' \r"\\'; }
local_name() { ver_name_of "$ENODIA_DIR/VERSION"; }
# --- ПАКЕТНОЕ ОБНОВЛЕНИЕ КОДА -------------------------------------------------------------------------
# КОНТРАКТ (формат 1) — его держит КАЖДЫЙ установленный апдейтер, поэтому менять его НЕЛЬЗЯ; ПК-половина —
# dev/build-release.py, там же подробный разбор. Коротко:
#   * `release.txt` в корне ветки ($RAW): FORMAT=1 · VERSION · CODE · TAG · PKG · SIZE · SHA256 и
#     последней строкой SIG=<base64> — подпись ECDSA P-256/SHA-256 всех байтов ДО неё (DER);
#   * пакет — ассет релиза github.com/<репо>/releases/download/<TAG>/<PKG>, tar.gz ровно с путями
#     update-manifest.txt, внутри VERSION с тем же CODE и pkg-install.sh;
#   * вход установщика: `sh <корень>/pkg-install.sh install <корень>`, код 0 = успех.
# ЗАМОРОЖЕННАЯ ЧАСТЬ ЗДЕСЬ — только проверка и передача. Решений о файлах апдейтер НЕ принимает: как
# только он начнёт что-то решать, он снова станет тем, что придётся обновлять раньше всего остального.
# ПОЧЕМУ ПОДПИСЬ, А НЕ SHA256SUMS. Суммы едут тем же каналом, что и файлы, — это защита от битой закачки,
# а не от подмены: взявший аккаунт GitHub подменил бы и то и другое. Подпись ставится ключом, который
# на GitHub не бывает никогда; публичных ключей ДВА (основной и резервный): утрата основного лечится
# релизом, подписанным резервным и везущим новый набор ключей.
# ЧЕМ ПРОВЕРЯЕМ: стоковым `openssl dgst -sha256 -verify` — ECDSA P-256 умеют и 1.0.2q (AX3600), и
# 1.1.1l (BE7000); ed25519 в 1.0.2 нет. Без openssl обновление ОТКАЗЫВАЕТ: без проверки не ставим.
REL_REL=release.txt
REL_KEYS="1 2"
SNAP_DIR="$ENODIA_STATE/.gh-backup"
# Рабочие каталоги проверки подписи и пакета — `mktemp -d` (0700, имя непредсказуемо), а не `…$$` (ревью ветки pkg-update, круг 2):
# процесс с правами nobody (dnsmasq, пробы десинка) мог заранее занять `/tmp/enodia-pkg.<pid>` в окне между `rm -rf` и `mkdir -p`
# и после сверки sha256 подменить `root/pkg-install.sh`, который root затем исполняет. Пусто — каталога нет.
PKG_TMP=""
rel_key() {
    case "$1" in
        1) cat <<'EOF'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYMy2nkBwcDrbrYINLqB++poqqwSj
5uwJDict7DbZ/MlZvfx3X5/BWyhXiKCIqDzclOMkfJS5lQKyGoG4n0XyDw==
-----END PUBLIC KEY-----
EOF
        ;;
        2) cat <<'EOF'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEVajsejkbpxbm9fFpMaITwkTpbhxv
yIwwQgUmGMWzDiCqqLNE6r1IXmjEgvr1nCk2WWwQyL9O1oymwC8zlkrUDw==
-----END PUBLIC KEY-----
EOF
        ;;
    esac
}
# rel_sig_ok <тело> <подпись DER> — 0: сходится хотя бы с одним вшитым ключом.
rel_sig_ok() {
    _rk="${2%/*}/key"; _rok=1          # рядом с подписью: это личный каталог rel_load
    for _ki in $REL_KEYS; do
        rel_key "$_ki" > "$_rk" 2>/dev/null || continue
        if openssl dgst -sha256 -verify "$_rk" -signature "$2" "$1" >/dev/null 2>&1; then _rok=0; break; fi
    done
    rm -f "$_rk"
    return "$_rok"
}
# rel_load — скачать и ПРОВЕРИТЬ описание релиза. Итог — в переменных REL_* и REL_STATE:
#   ok · none (404: этим каналом не публикуют) · refused (429/403) · fail (сеть; причина в REL_WHY,
#   если GitHub что-то ответил) · badsig · bad (поле вне правил) · newfmt (формат новее этого
#   апдейтера) · nossl (нечем проверить). Код 0 — только ok.
# Поля проверяем ФОРМОЙ даже под верной подписью: из них строится URL и путь в /tmp, и ошибка сборки
# не должна становиться запросом «куда-то не туда».
rel_load() {
    REL_STATE=fail; REL_WHY=""; REL_VERSION=""; REL_CODE=""; REL_TAG=""; REL_PKG=""; REL_SIZE=""; REL_SHA=""; REL_KILLSWITCH=""
    _rt="$GH_TMP/rel"; _rc=
    if ! gh_get "$RAW/$REL_REL" "$_rt" "" 8192 || [ ! -s "$_rt" ]; then
        if [ -e "$GH_TMP/limit" ]; then
            REL_STATE=bad; REL_WHY="описание релиза превышает предел 8 КиБ"
            prog_bound metadata_size
            return 1
        fi
        _rc=$(gh_code_get)
        case "$_rc" in
            404)     REL_STATE=none ;;
            429|403) REL_STATE=refused; REL_WHY=$(gh_code_reason "$_rc") ;;
            *)       REL_STATE=fail; REL_WHY=$(gh_code_reason "$_rc") ;;
        esac
        return 1
    fi
    rel_parse "$_rt"
}

# Verify a staged receipt using the same parser and trust roots as the online update.
rel_parse() {
    _rt="$GH_TMP/rel"
    [ -s "$1" ] && [ "$(wc -c < "$1" | tr -d ' ')" -le 8192 ] || return 1
    [ "$1" = "$_rt" ] || cp "$1" "$_rt" || return 1
    if ! command -v openssl >/dev/null 2>&1; then
        REL_STATE=nossl
        REL_WHY="на роутере нет openssl — подпись релиза проверить нечем, а без проверки не ставим; обновите с компьютера"
        return 1
    fi
    # Тело = файл без строки подписи, байт в байт (у сборщика каждая строка кончается LF).
    sed '$d' "$_rt" > "$_rt.body" 2>/dev/null
    tail -n 1 "$_rt" | sed -n 's/^SIG=\([A-Za-z0-9+\/=]*\)$/\1/p' | tr -d '\n' > "$_rt.b64"
    openssl base64 -d -A -in "$_rt.b64" -out "$_rt.sig" 2>/dev/null
    if [ ! -s "$_rt.sig" ] || ! rel_sig_ok "$_rt.body" "$_rt.sig"; then
        REL_STATE=badsig
        REL_WHY="подпись релиза на GitHub не сошлась — такой релиз не ставим (подмена или ошибка публикации)"
        return 1
    fi
    _rf() { sed -n "s/^$1=//p" "$_rt.body" | head -n 1; }
    _rfm=$(_rf FORMAT); REL_VERSION=$(_rf VERSION); REL_CODE=$(_rf CODE); REL_TAG=$(_rf TAG)
    REL_PKG=$(_rf PKG); REL_SIZE=$(_rf SIZE); REL_SHA=$(_rf SHA256); REL_KILLSWITCH=$(_rf KILLSWITCH)
    if [ "$_rfm" != 1 ]; then
        REL_STATE=newfmt
        REL_WHY="релиз опубликован в формате «$_rfm», а этот апдейтер знает формат 1 — обновите с компьютера"
        return 1
    fi
    _rbad=""
    awk -F= '/^(FORMAT|VERSION|CODE|TAG|PKG|SIZE|SHA256|KILLSWITCH|SIG)=/ {if (seen[$1]++ || $1=="SIG") exit 1}' "$_rt.body" ||
        _rbad=" duplicate"
    case "$REL_CODE" in ''|*[!0-9]*) _rbad="$_rbad CODE" ;; esac
    case "$REL_SIZE" in ''|0*|*[!0-9]*) _rbad="$_rbad SIZE" ;; esac
    [ "${#REL_CODE}" -le 9 ] || _rbad="$_rbad CODE"
    if [ "${#REL_SIZE}" -gt 8 ] || { [ -z "$_rbad" ] && [ "$REL_SIZE" -gt "${UPDATE_WS_MAX_B:-67108864}" ]; }; then
        _rbad="$_rbad SIZE"
    fi
    case "$REL_TAG" in ''|*[!A-Za-z0-9._-]*|.*) _rbad="$_rbad TAG" ;; esac
    case "$REL_VERSION" in ''|*[!A-Za-z0-9._+-]*) _rbad="$_rbad VERSION" ;; esac
    [ "${#REL_SHA}" = 64 ] || _rbad="$_rbad SHA256"
    case "$REL_SHA" in *[!0-9a-f]*) _rbad="$_rbad SHA256" ;; esac
    case "$REL_KILLSWITCH" in ''|1) ;; *) _rbad="$_rbad KILLSWITCH" ;; esac
    [ "$REL_PKG" = "enodia-$REL_CODE.tar.gz" ] || _rbad="$_rbad PKG"
    if [ -n "$_rbad" ]; then
        REL_STATE=bad; REL_WHY="описание релиза на GitHub вне правил (поле:$_rbad) — не ставим"
        return 1
    fi
    REL_STATE=ok
    return 0
}

cmd_receipt() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    if [ -f "$3" ]; then
        rel_parse "$3" || return 1
    elif gh_get "$RAW/releases/$1.txt" "$GH_TMP/rel" "" 8192 ||
         gh_get "$RAW/releases/$1.txt" "$GH_TMP/rel" "" 8192; then
        rel_parse "$GH_TMP/rel" || return 1
    elif ! rel_load; then
        # A shipped updater may have passed only the archive. Keep stdout exclusively for verified bytes.
        case "$REL_STATE" in
            fail|none|refused) echo '[apply] СТОП: не удалось скачать описание релиза с GitHub — проверьте сеть и повторите. Ничего не изменено.' >&2 ;;
        esac
        return 1
    fi
    [ "$REL_CODE" = "$1" ] && [ "$REL_TAG" = "$2" ] || return 1
    if [ -n "$4" ]; then
        [ -f "$4" ] && [ "$(wc -c < "$4" | tr -d ' ')" = "$REL_SIZE" ] &&
            [ "$(file_sha256 "$4")" = "$REL_SHA" ] || return 1
    fi
    cat "$GH_TMP/rel"
}

mod_release_load() {
    [ -f "$ENODIA_DIR/modules-lib.sh" ] && [ -f "$ENODIA_STATE/.pkg-sums.full" ] || return 1
    . "$ENODIA_DIR/modules-lib.sh"
    [ -n "$MOD_CODE" ] && [ "$MOD_CODE" = "$(local_code)" ] || return 1
    _ghm_repo=$(cat "$ENODIA_STATE/.pkg-release.repo" 2>/dev/null) || return 1
    case "$_ghm_repo" in ''|*[!A-Za-z0-9._/-]*|/*|*/|*/*/*|*..*) return 1 ;; */*) ;; *) return 1 ;; esac
}

mod_stage_current() {
    bstage_ok && [ -s "$MOD_RECEIPT" ] &&
        [ "$(mod_field "$MOD_RECEIPT" CODE)" = "$MOD_CODE" ] &&
        [ "$(mod_field "$MOD_RECEIPT" TAG)" = "$MOD_TAG" ]
}

mod_unstage_legacy() {
    [ -f "$ENODIA_STATE/.module-archive" ] || [ -f "$ENODIA_STATE/.module-receipt" ] || return 0
    update_ws_lease_ok && rm -f "$ENODIA_STATE/.module-archive" "$ENODIA_STATE/.module-receipt"
}

mod_unstage() {
    bstage_ok || return 0
    rm -f "$MOD_ARCHIVE" "$MOD_RECEIPT"
}

# Called under the workspace lease, after commit. A receipt alone was not used for an add.
mod_stage_retire() {
    case "$1" in after-add|after-install) ;; *) return 0 ;; esac
    mod_unstage_legacy || return 1
    [ -d "$BIN_STAGE" ] || return 0
    bstage_ok || return 0
    case "$1" in
        after-add) [ -f "$MOD_ARCHIVE" ] || return 0 ;;
        after-install)
            [ -f "$MOD_ARCHIVE" ] || [ -f "$MOD_RECEIPT" ] || return 0
            (mod_release_load && mod_stage_current) && return 0 ;;
    esac
    update_ws_lease_ok && mod_unstage
}

cmd_mod_stage_status() (
    mod_release_load && mod_stage_current || exit 0
    if [ -f "$MOD_ARCHIVE" ]; then
        printf 'enodia-%s.tar.gz\n' "$MOD_CODE"
    else
        printf 'release.txt\n'
    fi
)

# module-files: 30 download, 31 RAM, 32 integrity. Older callers reject any nonzero status.
cmd_mod_code_files() (
    mod_release_load || exit 1
    [ -d "$2" ] && [ ! -L "$2" ] || exit 1
    PKG_TMP="$GH_TMP"
    _ghm_receipt="$ENODIA_STATE/.pkg-release"
    _ghm_tar="$GH_TMP/module.tar.gz"
    if ! mod_stage_current; then
        mod_unstage || exit 1
    elif [ -f "$MOD_ARCHIVE" ]; then
        _ghm_tar=$MOD_ARCHIVE
        _ghm_receipt=$MOD_RECEIPT
    fi
    if [ ! -f "$_ghm_receipt" ]; then
        _ghm_receipt="$GH_TMP/rel"
        gh_get "https://raw.githubusercontent.com/$_ghm_repo/main/releases/$MOD_CODE.txt" "$_ghm_receipt" "" 8192 || exit 30
    fi
    rel_parse "$_ghm_receipt" || { [ "$REL_STATE" != badsig ] || exit 32; exit 1; }
    [ "$REL_CODE" = "$MOD_CODE" ] && [ "$REL_TAG" = "$MOD_TAG" ] || exit 1
    if [ "$_ghm_tar" = "$GH_TMP/module.tar.gz" ]; then
        _ghm_ram=$(update_upload_ram) || exit 1
        update_ws_room "$UPDATE_WS_RAM" RAM "$(update_ws_round "$REL_SIZE")" "$_ghm_ram" || exit 31
        if ! gh_get "https://github.com/$_ghm_repo/releases/download/$REL_TAG/$REL_PKG" "$_ghm_tar" "$REL_SIZE"; then
            [ ! -e "$GH_TMP/limit" ] || exit 32
            exit 30
        fi
    fi
    [ "$(wc -c < "$_ghm_tar" | tr -d ' ')" = "$REL_SIZE" ] &&
        [ "$(file_sha256 "$_ghm_tar")" = "$REL_SHA" ] || exit 32
    # Neither listing nor extraction runs until the signed outer bytes match.
    pkg_members "$_ghm_tar" >/dev/null || exit 1
    _ghm_dst=$2
    set -f
    _ghm_paths=
    for _ghm_id in $1; do
        mod_known "$_ghm_id" || exit 1
        _ghm_paths="$_ghm_paths $(mod_paths "$_ghm_id")"
    done
    set -- $_ghm_paths
    [ "$#" -gt 0 ] || exit 1
    for _ghm_path do
        update_ws_safe_rel "$_ghm_path" && grep -qxF "$_ghm_path" "$PKG_TMP/ls" || exit 1
    done
    tar -xzf "$_ghm_tar" -C "$_ghm_dst" "$@" || exit 1
    if [ "$_ghm_tar" = "$GH_TMP/module.tar.gz" ]; then rm -f "$_ghm_tar" || exit 1; fi
    for _ghm_path do
        _ghm_sha=$(awk -v path="$_ghm_path" '$2==path {print $1}' "$ENODIA_STATE/.pkg-sums.full")
        [ "${#_ghm_sha}" = 64 ] && [ "$(file_sha256 "$_ghm_dst/$_ghm_path")" = "$_ghm_sha" ] || exit 32
        case "$_ghm_path" in *.sh|web/cgi-bin/*) sh -n "$_ghm_dst/$_ghm_path" || exit 1 ;; esac
    done
)

cmd_mod_bin_stage() (
    mod_release_load && [ -f "$2" ] && [ -d "$GH_TMP" ] || exit 1
    umask 077
    bstage_dir || exit 1
    case "$1" in
        release.txt)
            cmd_receipt "$MOD_CODE" "$MOD_TAG" "$2" >/dev/null || exit 32
            if [ -f "$MOD_ARCHIVE" ] &&
                { [ "$(stat -c %s "$MOD_ARCHIVE")" != "$REL_SIZE" ] || [ "$(file_sha256 "$MOD_ARCHIVE")" != "$REL_SHA" ]; }; then
                rm -f "$MOD_ARCHIVE" || exit 1
            fi
            ;;
        "enodia-$MOD_CODE.tar.gz")
            _ghm_receipt="$ENODIA_STATE/.pkg-release"
            if mod_stage_current; then _ghm_receipt=$MOD_RECEIPT; fi
            if [ ! -f "$_ghm_receipt" ]; then
                _ghm_receipt="$GH_TMP/rel"
                gh_get "https://raw.githubusercontent.com/$_ghm_repo/main/releases/$MOD_CODE.txt" "$_ghm_receipt" "" 8192 || exit 30
            fi
            cmd_receipt "$MOD_CODE" "$MOD_TAG" "$_ghm_receipt" "$2" >/dev/null || exit 32
            # binup already admitted the body under this lease. Rename it in RAM
            # without a second copy. Direct callers retain their source file.
            case "$2" in
                "$UPDATE_WS_RAM/enodia-binup-${UPDATE_WS_TOKEN%%.*}."??????/f)
                    mv -f "$2" "$MOD_ARCHIVE" || exit 1 ;;
                *)
                    command -v update_upload_room >/dev/null 2>&1 || exit 1
                    update_upload_room "$REL_SIZE" "$1" || { echo "FAIL: $UPDATE_UPLOAD_WHY"; exit 31; }
                    lbl_commit_out "$MOD_ARCHIVE" cat "$2" || exit 1 ;;
            esac ;;
        *) exit 32 ;;
    esac
    mv -f "$GH_TMP/rel" "$MOD_RECEIPT" && mod_unstage_legacy
)

cmd_check() {
    lc=$(local_code); ln=$(local_name); [ -n "$ln" ] || ln="?"
    rel_load
    case "$REL_STATE" in
        ok)
            if [ "$REL_CODE" -gt "$lc" ]; then
                log "локально: $ln (код $lc); на GitHub: $REL_VERSION (код $REL_CODE, подпись сошлась) → ЕСТЬ ОБНОВЛЕНИЕ"
            else
                log "локально: $ln (код $lc); на GitHub: $REL_VERSION (код $REL_CODE) → у вас актуальная версия"
            fi ;;
        none) log "локально: $ln (код $lc); на GitHub нет описания релиза ($GH_REF) → обновление НЕ предлагается" ;;
        *)    log "локально: $ln (код $lc); ${REL_WHY:-GitHub не ответил — нет связи}" ;;
    esac
}

# --- Обновление кода одним пакетом ------------------------------------------------------------------
# Порядок: описание релиза (подпись) → даунгрейд-гард → место в ОЗУ → пакет (размер, sha256 из
# ПОДПИСАННОГО описания) → состав архива → распаковка в /tmp → версия внутри = версия описания →
# установщик ИЗ ПАКЕТА. Всё до последнего шага ничего на роутере не меняет.
pkg_cleanup() {
    if [ -f "${UPDATE_RECOVERY_FILE:-}" ] && command -v update_ws_recover >/dev/null 2>&1; then
        update_ws_recover || :
    fi
    update_ws_clean
    PKG_TMP=""
}
pkg_bound() {
    prog_bound "${UPDATE_WS_BOUND:-workspace}"
    log "[$1] СТОП: $(ws_bound_message "${UPDATE_WS_BOUND:-workspace}")${DAEMON_RAM_WHY:+: $DAEMON_RAM_WHY}"
    return 1
}
pkg_handoff() (
    _tt_hand=''; _hand=''
    pkg_handoff_cleanup() {
        [ -z "$_tt_hand" ] || lbl_lock_drop "$_tt_hand"
        [ -z "$_hand" ] || lbl_lock_drop "$_hand"
        [ -z "${KS_HANDOFF_PID:-}" ] || ks_handoff_drop
    }
    trap 'pkg_handoff_cleanup' EXIT
    if [ -f "$ENODIA_DIR/ks-lib.sh" ]; then
        trap 'exit 1' INT TERM HUP PIPE
        . "$ENODIA_DIR/ks-lib.sh"
        ks_downgrade_gate "$REL_VERSION" '[apply] ' handoff "$PKG_TMP/root" || return 1
    fi
    if [ "$REL_CODE" -le "$lc" ] && grep -qE '^[[:space:]]*owned\)' "$ENODIA_DIR/transport-trusttunnel.sh" 2>/dev/null &&
       ! grep -qE '^[[:space:]]*owned\)' "$PKG_TMP/root/transport-trusttunnel.sh" 2>/dev/null; then
        lbl_lock_take /tmp/enodia-tt-downgrade.lock '(gh-update|pkg-install)\.sh' || return 1
        _tt_hand=/tmp/enodia-tt-downgrade.lock
        tt_retire_native || { log '[apply] не удалось снять интерфейсы TrustTunnel — обновление отменено'; return 1; }
    fi
    if [ "$REL_CODE" -le "$lc" ] && grep -qE '^[[:space:]]*downgrade-fallbacks\)' "$ENODIA_DIR/slots.sh" 2>/dev/null &&
       ! grep -qE '^[[:space:]]*slot-plan\)' "$PKG_TMP/root/slots.sh" 2>/dev/null; then
        # The old installer takes switching itself. Close admission before normalisation, across that handoff.
        lbl_lock_take /tmp/enodia-fallback-handover.lock '(gh-update|pkg-install)\.sh' || return 1
        _hand=/tmp/enodia-fallback-handover.lock
        sh "$ENODIA_DIR/slots.sh" downgrade-fallbacks || { log '[apply] не удалось убрать цепочки запасных выходов'; return 1; }
    fi
    _ghpi="$PKG_TMP/root/pkg-install.sh"
    if [ -f "$ENODIA_DIR/modules-lib.sh" ] && [ ! -f "$PKG_TMP/root/modules-lib.sh" ]; then
        _ghpi="$ENODIA_DIR/pkg-install.sh"
    fi
    ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BIN="$ENODIA_BIN" ENODIA_BOOT="$ENODIA_BOOT" PKG_NEED_PRIOR=1 \
        sh "$_ghpi" install "$PKG_TMP/root"
)
pkg_mkdir() {   # archive growth (zero for rollback), compressed archive bytes
    _pm_floor=$(( $1 + 131072 )); _pm_persist=$UPDATE_WS_RAM_B
    [ "$_pm_persist" -ge "$_pm_floor" ] || _pm_persist=$_pm_floor
    UPDATE_WS_CODE_KB=$(update_ws_swap_preflight_kb "$2")
    update_ws_parent "$_pm_floor" 0 0 "$_pm_persist" || return 1
    update_ws_open || return 1
    PKG_TMP=$UPDATE_WS_DIR
    mkdir "$PKG_TMP/root" || return 1
}

# BusyBox and GNU tar place the size in field 3, with owner/group in
# field 2. Require an unambiguous pathname from each regular member.
# In its awk program:
# - GNU: mode owner/group size date time name. BusyBox: its date and
#   time also precede the name (some versions include seconds).
# - Page-round file data. Charge inode/dirent metadata separately
#   instead of charging a second full data page per file.
pkg_members() {
    _pme_arch=$1
    rm -f "$PKG_TMP/list-error"
    ( LC_ALL=C tar -tvzf "$_pme_arch" || : > "$PKG_TMP/list-error" ) |
        update_ws_capture "$UPDATE_WS_OVERHEAD_B" "$PKG_TMP/lsv" || return 1
    [ ! -e "$PKG_TMP/list-error" ] || return 1
    LC_ALL=C awk -v out="$PKG_TMP/ls" -v limit="$UPDATE_WS_MAX_B" '
        {
            p=$NF
            if ($1 !~ /^-/ || $3 !~ /^[0-9]+$/ || NF!=6 || p !~ /^[A-Za-z0-9._\/-]+$/ ||
                p ~ /\.\.|(^|\/)\.(\/|$)|^\/|\/\/|\/$/ || seen[p]++ || ++n>1024) {bad=1; exit}
            total+=int(($3+4095)/4096)*4096+512
            if (total>limit) {bad=1; exit}
            print p > out
            levels=split(p, parts, "/")
            d=parts[1]
            for (i=2; i<=levels; i++) {dirs[d]=1; d=d "/" parts[i]}
        }
        END {
            for (p in dirs) {if (p in seen) bad=1; total+=4096}
            if (bad || !n || total>limit) exit 1
            printf "%.0f\n",total
        }' "$PKG_TMP/lsv"
}
pkg_payload() {   # exact FORMAT=1 manifest and each payload digest
    _pp_root=$1
    [ -f "$_pp_root/update-manifest.txt" ] && [ -f "$_pp_root/pkg-sums.txt" ] &&
        sh -n "$_pp_root/pkg-install.sh" 2>/dev/null && sh -n "$_pp_root/install.sh" 2>/dev/null || return 1
    awk 'NF && $1 !~ /^#/ {if (NF!=1 || seen[$1]++) exit 1; print $1}' \
        "$_pp_root/update-manifest.txt" > "$PKG_TMP/manifest" || return 1
    awk 'NF!=2 || length($1)!=64 || $1 ~ /[^0-9a-f]/ || seen[$2]++ {exit 1} {print $2}' \
        "$_pp_root/pkg-sums.txt" > "$PKG_TMP/sums-list" || return 1
    sort "$PKG_TMP/manifest" > "$PKG_TMP/expected"
    sort "$PKG_TMP/sums-list" > "$PKG_TMP/actual"
    cmp -s "$PKG_TMP/expected" "$PKG_TMP/actual" || return 1
    printf 'pkg-sums.txt\n' >> "$PKG_TMP/expected"
    sort "$PKG_TMP/expected" > "$PKG_TMP/all"
    sort "$PKG_TMP/ls" > "$PKG_TMP/actual"
    cmp -s "$PKG_TMP/all" "$PKG_TMP/actual" || return 1
    while read -r _pp_hash _pp_path; do
        [ "$(file_sha256 "$_pp_root/$_pp_path")" = "$_pp_hash" ] || return 1
    done < "$_pp_root/pkg-sums.txt"
}
pkg_unpack() {
    _pu_arch=$1; _pu_mode=$2; _pu_growth=
    update_ws_grow 131072 || { pkg_bound "$_pu_mode"; return 1; }
    if ! _pu_growth=$(pkg_members "$_pu_arch"); then
        prog_bound archive_members
        log "[$_pu_mode] СТОП: в пакете состав или путь вне правил — только обычные файлы"
        return 1
    fi
    UPDATE_WS_CODE_KB=$(awk '{print $3, $NF}' "$PKG_TMP/lsv" | (
        update_ws_swap_measure ""
        update_ws_swap_need_kb "$UPDATE_WS_SWAP_BYTES"
    ))
    update_ws_grow "$_pu_growth" || { pkg_bound "$_pu_mode"; return 1; }
    if ! tar -xzf "$_pu_arch" -C "$PKG_TMP/root" 2>/dev/null; then
        log "[$_pu_mode] СТОП: архив не распаковался"
        return 1
    fi
    update_ws_valid || { pkg_bound "$_pu_mode"; return 1; }
}
pkg_begin() {
    update_ws_take || { pkg_bound "$1"; return 1; }
    trap 'gh_exit; pkg_cleanup' EXIT
    trap 'exit 1' INT TERM HUP
    upd_store_busy "$1" && return 1
    if pkg_install_alive; then
        prog_bound busy
        log "[$1] СТОП: другая установка кода уже идёт — дождитесь её конца и повторите"
        return 1
    fi
    if [ -f "$ENODIA_DIR/packages.sh" ] && sh "$ENODIA_DIR/packages.sh" busy >/dev/null 2>&1; then
        prog_bound busy
        log "[$1] СТОП: идёт операция с компонентами — дождитесь её конца и повторите"
        return 1
    fi
    mod_recovery_guard || {
        log "[$1] СТОП: не удалось завершить восстановление прежнего обновления — рабочий каталог сохранён"
        return 1
    }
    return 0
}
# СМЕНА РАСКЛАДКИ ИДЁТ — ОБНОВЛЕНИЕ И ОТКАТ ОТКАЗЫВАЮТ (ревью ветки pkg-update, круг 1): переезд сносит каталог кода, в который
# они пишут, и на флеше вырастала вторая, пустая система. Ответ — у владельца (daemon-lib.sh::store_mode_alive; сорсится ниже, до
# разбора вербов); обратную сторону (переезд посреди обновления) держит usb-offload.sh::move_hold.
# Снятие системы — тот же отказ (ревью ветки, круг 2): установщик откажет и сам (pi_gate), но уже после закачки. Строка — со «СТОП:»:
# по ней `status-json` достаёт причину отказа (`upd_why`), без неё экран показывал FAIL без слов.
upd_store_busy() {
    if command -v store_mode_alive >/dev/null 2>&1 && store_mode_alive; then
        log "[$1] СТОП: идёт смена раскладки (перенос на накопитель или обратно) — отменено; дождитесь её конца и повторите"
        return 0
    fi
    if command -v uninstall_alive >/dev/null 2>&1 && uninstall_alive; then
        log "[$1] СТОП: идёт снятие системы (отключение или полное удаление) — отменено"
        return 0
    fi
    return 1
}
cmd_apply() {
    _force=
    for _opt in "$@"; do
        case "$_opt" in
            --force) _force=--force ;;
            --no-rollback) export PKG_SNAP_ACK=1 ;;
        esac
    done
    pkg_begin apply || return 1
    store_update_guard apply || return 1
    # The download stage opens with the release description: it is the first network step, and the screen's first line must not
    # wait for the first byte of the package.
    prog_stage dl
    lc=$(local_code)
    if ! rel_load; then
        case "$REL_STATE" in
            none) log "[apply] на GitHub нет описания релиза ($REL_REL, ветка $GH_REF) — обновление отменено" ;;
            *)    log "[apply] СТОП: ${REL_WHY:-не удалось получить описание релиза с GitHub (нет связи)} — обновление отменено" ;;
        esac
        return 1
    fi
    # The panel retries the release the user saw, even if the published release has since changed.
    if [ -n "$PKG_RETRY_CODE" ] && { [ "$PKG_RETRY_CODE" != "$lc" ] || [ "$PKG_RETRY_CODE" != "$REL_CODE" ]; }; then
        log "[apply] СТОП: версия для повторной установки изменилась — проверьте обновления снова"; return 1
    fi
    if [ "$_force" != "--force" ] && [ "$REL_CODE" -le "$lc" ]; then
        log "[apply] на GitHub код $REL_CODE <= локального $lc — это даунгрейд, отмена (--force чтобы всё равно)"; return 1
    fi
    prog_ver "$(local_name)" "$lc" "$REL_VERSION" "$REL_CODE"
    # Older signed descriptions predate the capability field; the verified tree is checked again at handoff.
    if [ -f "$ENODIA_DIR/ks-lib.sh" ] && [ "$REL_KILLSWITCH" != 1 ]; then
        . "$ENODIA_DIR/ks-lib.sh"
        ks_downgrade_gate "$REL_VERSION" '[apply] ' || return 1
    fi
    UPDATE_WS_RAM_RESCUE=0
    if update_ws_ram_rescue; then UPDATE_WS_RAM_RESCUE=1; fi
    pkg_mkdir "$(update_ws_round "$REL_SIZE")" "$REL_SIZE" || { pkg_bound apply; return 1; }
    _pu="https://github.com/$REPO/releases/download/$REL_TAG/$REL_PKG"
    log "[apply] релиз $REL_VERSION (код $REL_CODE): подпись сошлась, качаю $REL_PKG ($REL_SIZE байт)"
    # curl writes the package straight to this path, so the screen's bytes and speed are the file's own size (no write per chunk).
    prog_dl "$REL_SIZE" "$PKG_TMP/pkg.tar.gz"
    if ! gh_get "$_pu" "$PKG_TMP/pkg.tar.gz" "$REL_SIZE"; then
        if [ -e "$GH_TMP/limit" ]; then
            prog_bound signed_size
            log "[apply] СТОП: пакет превысил предел подписанного размера (signed_size) — ничего не заменено"
            return 1
        fi
        _pr=$(gh_code_reason "$(gh_code_get)")
        log "[apply] СТОП: пакет не скачался: ${_pr:-нет связи с GitHub} — ничего не заменено"; pkg_cleanup; return 1
    fi
    prog_stage chk
    _psz=$(wc -c < "$PKG_TMP/pkg.tar.gz" 2>/dev/null | tr -d ' ')
    if [ "$_psz" != "$REL_SIZE" ]; then
        log "[apply] СТОП: пакет пришёл не того размера (${_psz:-0} байт вместо $REL_SIZE) — ничего не заменено"; pkg_cleanup; return 1
    fi
    _ph=$(file_sha256 "$PKG_TMP/pkg.tar.gz")
    if [ -z "$_ph" ] || [ "$_ph" != "$REL_SHA" ]; then
        log "[apply] СТОП: sha256 пакета не совпал с подписанным описанием — ничего не заменено"; pkg_cleanup; return 1
    fi
    pkg_unpack "$PKG_TMP/pkg.tar.gz" apply || return 1
    rm -f "$PKG_TMP/pkg.tar.gz" || return 1
    _pvc=$(sed -n 's/^CODE=//p' "$PKG_TMP/root/VERSION" 2>/dev/null)
    if [ "$_pvc" != "$REL_CODE" ]; then
        log "[apply] СТОП: версия внутри пакета (${_pvc:-нет}) не та, что в описании ($REL_CODE) — не ставим"; pkg_cleanup; return 1
    fi
    if [ "$(ver_name_of "$PKG_TMP/root/VERSION")" != "$REL_VERSION" ] ||
        ! pkg_payload "$PKG_TMP/root"; then
        log "[apply] СТОП: VERSION, установщик, манифест или суммы файлов пакета не сошлись"; return 1
    fi
    cp "$GH_TMP/rel" "$PKG_TMP/root/release.txt" || return 1
    pkg_bin_guard "$PKG_TMP/root" apply || { pkg_cleanup; return 1; }
    img_convert_to_upx "$PKG_TMP/root" apply strict || { pkg_cleanup; return 1; }
    log "[apply] пакет проверен (подпись, sha256, состав, версия) — передаю установщику из пакета"
    # Установщик ИЗ ПАКЕТА — в этом весь смысл: его правила приехали вместе с кодом. Пути — явно: нас
    # зовут и из CGI, и из cron-бутстрапа, и наследование окружения не должно решать, куда ставить.
    # PKG_NEED_PRIOR — обновление не ставит систему с нуля: пустой каталог кода у нас = он уехал (смена раскладки), а не «свежая».
    update_ws_valid || { pkg_bound apply; return 1; }
    pkg_handoff
}

# Code replacement retains bins. Both apply and rollback must keep the ability
# to acquire soft-float builds; a package version says nothing about that ability.
# H5: if target code lacks image support, convert installed images to verified UPX (staged -> prefetch -> network).
img_convert_to_upx() {   # $1 = target code dir, $2 = log tag (apply|rollback), $3 = strict|best-effort
    _icu_tgt=$1; _icu_tag=${2:-rollback}; _icu_mode=${3:-strict}
    if [ -f "$_icu_tgt/store-lib.sh" ] && grep -q '^IMG_BINS=' "$_icu_tgt/store-lib.sh" 2>/dev/null &&
        grep -q '^img_ensure()' "$_icu_tgt/store-lib.sh" 2>/dev/null; then return 0; fi
    _icu_list=""
    for _icu_n in ${IMG_BINS:-}; do
        if [ "$(bin_form "$_icu_n" 2>/dev/null)" = image ] || [ -f "$ENODIA_BIN/$_icu_n.sqfs" ] ||
            { store_ready && [ -f "$BIN_DIR/$_icu_n.sqfs" ]; }; then _icu_list="$_icu_list $_icu_n"; fi
    done
    [ -n "$_icu_list" ] || return 0
    log "[$_icu_tag] целевая версия не поддерживает образы squashfs-xz — перевожу в UPX:$_icu_list"
    _icu_bad=""
    for _icu_n in $_icu_list; do
        _icu_local=
        if { bstage_ok && [ -f "$BIN_STAGE/$_icu_n" ]; } ||
           { bstage_ok "$BIN_PREFETCH" && [ -f "$BIN_PREFETCH/$_icu_n" ]; }; then _icu_local=1; fi
        if sh "$ENODIA_DIR/packages.sh" img-convert "$_icu_n" "$_icu_local" &&
            bin_check_exec "$_icu_n" "$(bin_dest "$_icu_n")" && [ "$(bin_form "$_icu_n")" = upx ]; then
            log "[$_icu_tag] $_icu_n переведён из образа в UPX"
        else
            _icu_bad="$_icu_bad $_icu_n"
        fi
    done
    [ -z "$_icu_bad" ] && return 0
    if [ "$_icu_mode" = best-effort ]; then
        log "[$_icu_tag] ВНИМАНИЕ: целевая версия не поддерживает образы squashfs-xz; не переведены в UPX:$_icu_bad — восстановите их на экране «Компоненты»"
        return 0
    fi
    log "[$_icu_tag] СТОП: целевая версия не поддерживает образы squashfs-xz, а перевести в UPX не удалось:$_icu_bad — загрузите UPX-файлы (<имя>.user) с компьютера или проверьте сеть и повторите"
    return 1
}

pkg_bin_guard() {                 # $1 = unpacked code, $2 = operation for the log
    if [ "$(bin_arch)" = armv7sf ]; then
        if ! awk -F'\t' '$1 !~ /^#/ && NF == 5 && $2 == "armv7sf" { found=1 } END { exit !found }' "$1/bin-manifest.txt" 2>/dev/null ||
           ! _rga=$(ENODIA_DIR="$1" sh "$1/gh-update.sh" bin-arch 2>/dev/null) ||
           [ "$_rga" != armv7sf ]; then
            if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
            if command -v nf_lang >/dev/null 2>&1 && [ "$(nf_lang)" = en ]; then
                log "[$2] STOP: The selected package does not support armv7sf. This router needs binaries that do not require VFP."
            else
                log "[$2] СТОП: выбранный пакет не поддерживает armv7sf: этому роутеру нужны бинарные файлы без VFP."
            fi
            return 1
        fi
    fi
}

rb_guard() {
    pkg_bin_guard "$1" rollback || return 1
    if [ -s "$ENODIA_STATE/.transport" ] || [ -s "$ENODIA_STATE/.slots" ]; then
        sh "$ENODIA_DIR/transport.sh" rollback-guard "$1/update-manifest.txt" || return 1
    fi
    # ОТКАТ ЧЕРЕЗ ГРАНИЦУ ФОРМЫ ВХОДА ЗАПРЕЩЁН. Снимок, снятый ДО 03.09.2026, несёт totp.sh, который
    # ещё не знает пароля (`pw_verify` в нём нет), и CGI, у которых гейт был пропуском. Живой uhttpd
    # при этом уже поднят БЕЗ `-c` — то есть сразу после такого отката панель со всеми ДЕЙСТВИЯМИ
    # открыта любому в локалке, а после ближайшего ребута не поднимется вовсе: прежний `start`
    # требует `web/uhttpd.conf`, а тот при миграции удалён (в бэкап он не попадал — файла нет в
    # манифесте). Человек этого пути не выбирал: откат ему предлагает сам апдейтер после неудачи.
    #
    # СУДИМ ПО totp.sh, А ГЕЙТ В CGI — ТОЛЬКО ТАЙБРЕКЕР. Первая редакция проверяла гейт ПЕРВЫМ и
    # запрещала откат на СВЕЖИЙ снимок: ветка «нет totp.sh → 403» появилась той же правкой, значит
    # у снимка предыдущей версии её ещё нет, а форма входа там уже есть. Тайбрекер нужен для
    # другого случая: totp.sh в снимке нет ВООБЩЕ (до 03.09 он был опциональным и на свежих
    # установках не стоял) — тогда «доформенность» видно по однострочному гейту в `status`.
    _rg="$1/totp.sh"
    if [ -f "$_rg" ]; then
        grep -qE "^pw_verify *\(\)" "$_rg" && { img_convert_to_upx "$1" rollback strict; return $?; }
        log "[rollback] снимок СТАРЕЕ формы входа: в его totp.sh нет pw_verify."
    else
        # totp.sh в снимке нет: спрашиваем ЛЮБОЙ гейтованный CGI, какой найдётся (снимок бывает
        # собран и руками, и в нём может не оказаться именно `status`).
        _rs=""
        for _c in status action data list ip ping sysinfo traffic backup diag; do
            [ -f "$1/web/cgi-bin/$_c" ] && { _rs="$1/web/cgi-bin/$_c"; break; }
        done
        [ -n "$_rs" ] || { img_convert_to_upx "$1" rollback strict; return $?; }            # ни totp.sh, ни CGI — это частичный бэкап, откат безопасен
        grep -q "403 Forbidden" "$_rs" && { img_convert_to_upx "$1" rollback strict; return $?; }
        log "[rollback] снимок СТАРЕЕ формы входа: totp.sh в нём нет, а гейт в CGI — прежний, без отказа."
    fi
    log "[rollback] откат туда оставил бы панель открытой всей локалке до ребута, а после ребута"
    log "[rollback] она не поднялась бы вовсе (прежний start требует web/uhttpd.conf, а миграция"
    log "[rollback] его удалила). Отказываюсь. Нужен именно этот снимок — сначала верните файл"
    # СОВЕТ ПЕЧАТАЕМ В ОДИНАРНЫХ КАВЫЧКАХ. В двойных `$(uhttpd -m …)` выполнился бы ПРЯМО ЗДЕСЬ:
    # шелл подставил бы настоящий хэш слова «ПАРОЛЬ», и скопировавший строку задал бы панели
    # именно этот пароль (плюс лишний форк на каждом отказе отката).
    log '[rollback] Basic руками:  printf "/:admin:%s\n" "$(uhttpd -m ВАШПАРОЛЬ)" > <каталог кода>/web/uhttpd.conf'   # c38-text: это ТЕКСТ совета, а не запись файла
    # И СРАЗУ ОТКАТЫВАЙТЕСЬ: cron дёргает `web-ui.sh start` раз в пять минут, а тот (pw_migrate и
    # гард старта) снова снесёт этот файл — окно на выполнение совета случайное, 0…5 минут.
    log '[rollback] и СРАЗУ откатывайтесь: cron-овский web-ui.sh start снова снесёт этот файл (раз в 5 мин).'
    log '[rollback] setpass его НЕ создаёт — он пишет .panel-pass.'
    return 1
}
# Снимки — tar.gz по времени снятия (`ГГГГММДД-ЧЧММСС.tar.gz`), кладёт их pkg-install.sh перед заменой.
snap_retiring() {
    [ ! -f "$ENODIA_BOOT/.mod-recovery" ] && grep -qsxF @tight-flash "$ENODIA_BOOT/.mod-gone"
}
snap_list() (
    [ -f "$ENODIA_DIR/pkg-install.sh" ] && [ ! -L "$SNAP_DIR" ] || exit 0
    snap_retiring && exit 0
    _sl_mod=0
    if command -v update_mod_live >/dev/null 2>&1 && update_mod_live; then _sl_mod=1; fi
    _sl_bad=0 _sl_ok=0
    for _sl_name in $(ls -1 "$SNAP_DIR" 2>/dev/null | grep '^[0-9]\{8\}-[0-9]\{6\}\.tar\.gz$' | sort); do
        _sl_file="$SNAP_DIR/$_sl_name"
        [ -f "$_sl_file" ] && [ ! -L "$_sl_file" ] || continue
        if [ "$_sl_mod" = 1 ] || [ -e "$_sl_file.meta" ]; then
            [ -f "$_sl_file.meta" ] && [ -s "$_sl_file.meta" ] && [ ! -L "$_sl_file.meta" ] || continue
        fi
        _sl_size=$(stat -c %s "$_sl_file") || continue
        if [ "$_sl_size" -eq 0 ] || [ "$_sl_size" -gt "$UPDATE_WS_MAX_B" ]; then _sl_bad=1; continue; fi
        printf '%s\n' "$_sl_name"
        _sl_ok=1
    done
    [ "$_sl_bad" = 0 ] || [ "$_sl_ok" = 1 ]
)
# Откат = установка из последнего снимка ТЕМ ЖЕ установщиком (pkg-install.sh rollback): та же проверка
# до первой замены, тот же самовозврат при сбое, удаление файлов, которых в снимке нет, и установщик
# ВОЗВРАЩЁННОЙ версии. Установщик берём УСТАНОВЛЕННЫЙ: в снимке его может не быть вовсе.
cmd_rollback() {
    pkg_begin rollback || return 1
    prog_stage chk        # opening the snapshot and its guard — the rollback's «check» (prog-lib.sh::prog_plan)
    _rb_points=$(snap_list) || { UPDATE_WS_BOUND=rollback_size; pkg_bound rollback; return 1; }
    last=$(printf '%s\n' "$_rb_points" | tail -n 1)
    [ -n "$last" ] || { log "[rollback] нет снимков в $SNAP_DIR"; return 1; }
    [ -f "$ENODIA_DIR/pkg-install.sh" ] || { log "[rollback] нет $ENODIA_DIR/pkg-install.sh — откатывать нечем; переустановите с компьютера"; return 1; }
    _rb_snap="$SNAP_DIR/$last"; _rb_dir_id=; _rb_id=; _rb_size=
    _rb_dir_id=$(update_ws_id "$SNAP_DIR") &&
        [ -f "$_rb_snap" ] && [ ! -L "$_rb_snap" ] &&
        _rb_id=$(stat -c '%d:%i:%s:%Y' "$_rb_snap") || return 1
    _rb_size=$(stat -c %s "$_rb_snap") || return 1
    [ "$_rb_size" -gt 0 ] && [ "$_rb_size" -le "$UPDATE_WS_MAX_B" ] || {
        UPDATE_WS_BOUND=rollback_size; pkg_bound rollback; return 1;
    }
    UPDATE_WS_RAM_RESCUE=0
    pkg_mkdir 0 "$_rb_size" || { pkg_bound rollback; return 1; }
    pkg_unpack "$_rb_snap" rollback || return 1
    [ "$(update_ws_id "$SNAP_DIR")" = "$_rb_dir_id" ] &&
        [ "$(stat -c '%d:%i:%s:%Y' "$_rb_snap")" = "$_rb_id" ] || { UPDATE_WS_BOUND=mount; pkg_bound rollback; return 1; }
    rb_guard "$PKG_TMP/root" || return 1
    log "[rollback] откат к снимку ${last%.tar.gz}"
    PKG_SNAPSHOT_META="$_rb_snap.meta" ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BIN="$ENODIA_BIN" ENODIA_BOOT="$ENODIA_BOOT" \
        sh "$ENODIA_DIR/pkg-install.sh" rollback "$PKG_TMP/root"
    _prc=$?
    # A legacy snapshot replaces the updater with one that knows nothing about module uploads.
    if [ "$_prc" = 0 ]; then mod_stage_retire after-install || :; fi
    # Снимок, к которому откатились, — теперь ТЕКУЩИЙ набор: второй «Откатить» откатывал бы к тому, что уже стоит (ревью ветки, круг 1).
    if [ "$_prc" = 0 ] && [ "$(update_ws_id "$SNAP_DIR")" = "$_rb_dir_id" ] &&
        [ "$(stat -c '%d:%i:%s:%Y' "$_rb_snap")" = "$_rb_id" ]; then
        rm -f "$SNAP_DIR/$last" && log "[rollback] снимок ${last%.tar.gz} использован — снят"
        if [ ! -f "$SNAP_DIR/$last" ]; then rm -f "$_rb_snap.meta"; fi
    fi
    return "$_prc"
}

# --- АУДИТ: что из установленного расходится с SHA256SUMS в репо (только ЧТЕНИЕ). ------
# Зачем отдельный верб: ровно этот вопрос раньше закрывался ручным md5-аудитом манифеста —
# «на роутере лежит файл не той версии» (дрейф деплоя ловится глазами очень плохо). Дев-сборка
# заведомо новее публичного снимка ⇒ расхождения здесь НОРМА, верб информационный.
# Бинарь в репо лежит как bin/<арка>/<имя>.user, а на роутере — ПЛОСКО $ENODIA_DIR/<имя>: чужую
# арку пропускаем, иначе получили бы «расхождение» на каждом бинаре.
# Обход сверки: считает nsame/ndiff/nmiss и кладёт пути расхождений и отсутствующих в <$1>.diff / <$1>.miss (по строке).
# Один обход на два вида ответа — текстовый (`verify`, консоль) и машинный (`verify-json`, экран «Обновление»): вторая копия
# правил «что сверять» (свой кэш манифеста, чужая арка) разъехалась бы с первой при первой же правке.
# Где лежит бинарь — у владельца ответа (store-lib.sh::bin_path: накопитель, если бинарь там). Библиотеку сорсим в ПОДОБОЛОЧКЕ:
# апдейтеру её переменные и шимы не нужны, а смешанная установка без неё — прежний путь.
bin_file_at() {
    _bfa_bn=$1
    _bfa_base=${_bfa_bn%.sqfs}
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then
        ( . "$ENODIA_DIR/store-lib.sh" >/dev/null 2>&1
          _fm=upx
          if command -v bin_form >/dev/null 2>&1; then _fm=$(bin_form "$_bfa_base"); fi
          case "$_bfa_bn" in
              *.sqfs) [ "$_fm" = image ] && bin_file "$_bfa_base" ;;
              *)      [ "$_fm" != image ] && { if command -v bin_file >/dev/null 2>&1; then bin_file "$_bfa_base"; else bin_path "$_bfa_base"; fi; } ;;
          esac )
    else
        case "$_bfa_bn" in *.sqfs) ;; *) printf '%s' "$ENODIA_BIN/$_bfa_base" ;; esac
    fi
}
# КОД — ПО СУММАМ УСТАНОВЛЕННОГО ПАКЕТА, БИНАРИ — ПО ЕГО ЖЕ МАНИФЕСТУ БИНАРЕЙ. Пакет минифицирован (комментарии срезаны при
# сборке), и суммы репо к его файлам не подходят по построению — сверка с ними сказала бы «всё расходится». Поэтому пакет несёт
# суммы своих байтов, установщик кладёт их в $ENODIA_DIR/.pkg-sums, и код сверяется с ними БЕЗ СЕТИ; бинари — с подписанным
# манифестом (BM_FILE), тоже без сети. Нет .pkg-sums (код поставлен не пакетом) — всё как раньше, по суммам репо.
PKG_SUMS="$ENODIA_DIR/.pkg-sums"
vs_reset() { : > "$1.diff"; : > "$1.miss"; : > "$1.old"; nsame=0; ndiff=0; nmiss=0; nold=0; }
verify_scan() {   # $1 = префикс файлов-списков · $2 = подстрока пути (пусто = всё) · $3 = файл сумм · $4 = all|bin (только бинари)
    only="$2"; _vo="$1"; _vw="${4:-all}"
    BA_VAL=$(bin_arch); BA_DONE=1
    while read -r _h _p; do
        case "$_h" in ''|\#*) continue ;; esac
        [ "${#_h}" = 64 ] || continue
        _p=${_p#\*}
        if [ "$_vw" = bin ]; then case "$_p" in bin/*) : ;; *) continue ;; esac; fi
        if [ -n "$only" ]; then case "$_p" in *"$only"*) : ;; *) continue ;; esac; fi
        # БИНАРИ — ДРУГИЕ ПРАВИЛА, ЧЕМ У КОДА (ревью шага 6c, круг 1): бинарь протокола лежит там, где его держит раскладка
        # (накопитель — `bin_file_at`), а не обязательно в $ENODIA_BIN; не установленный протокол — не «пропажа», а выбор
        # человека (компоненты à la carte), его в сверку не берём; плоская легаси-запись `bin/<имя>.user` — копия набора одной арки,
        # и при известной арке она учла бы каждый бинарь дважды (а на armv7 — как «расходится»).
        case "$_p" in
            bin/*/*.user)
                _pa=${_p#bin/}; _pa=${_pa%%/*}
                _n=${_p##*/}; _arch=$(bin_arch_for "${_n%.user}") || continue
                [ -z "$_arch" ] || [ "$_pa" = "$_arch" ] || continue
                _l=$(bin_file_at "${_n%.user}"); [ -f "$_l" ] || continue ;;
            bin/*.user)
                _n=${_p##*/}; _arch=$(bin_arch_for "${_n%.user}") || continue
                [ -z "$_arch" ] || continue
                _l=$(bin_file_at "${_n%.user}"); [ -f "$_l" ] || continue ;;
            *) _l="$ENODIA_DIR/$_p" ;;
        esac
        if [ ! -f "$_l" ]; then printf '%s\n' "$_p" >> "$_vo.miss"; nmiss=$((nmiss+1)); continue; fi
        _g=$(file_sha256 "$_l")
        if [ "$_g" = "$_h" ]; then nsame=$((nsame+1)); continue; fi
        # УСТАРЕЛА ≠ РАСХОДИТСЯ (ревью ветки, круг 2): сборка бинаря привязана к версии кода, и после обновления с новой сборкой
        # стоящая законно не совпадает с новым манифестом. Хеш, который хоть раз совпал с подписанным манифестом (его версию
        # помнит кэш `bs_ver_known`; перед заменой кода её записывает pkg-install.sh), — прежняя ПОДПИСАННАЯ сборка: новая ждёт
        # в «Компонентах». Прежде такую звали «правили на роутере или побился».
        if [ "$_vw" = bin ]; then
            _vv=$(bs_ver_known "${_n%.user}" "$_g")
            if [ -n "$_vv" ]; then printf '%s %s\n' "$_p" "$_vv" >> "$_vo.old"; nold=$((nold+1)); continue; fi
        fi
        printf '%s\n' "$_p" >> "$_vo.diff"; ndiff=$((ndiff+1))
    done < "$3"
    return 0
}
# Бинари — по подписанному манифесту: строки СВОЕЙ арки той же формой, что у файла сумм, и тем же обходом (стоящие — по месту
# раскладки; не установленный протокол — выбор человека, а не пропажа). Арка не опознана — бинари не сверяем вовсе.
VS_BINS=1         # 0 — бинари не сверяли (нет манифеста или арка не опознана): итог обязан это сказать
verify_bins() {   # $1 = префикс · $2 = подстрока пути
    VS_BINS=0
    [ -s "$BM_FILE" ] || return 0
    _vba=$(bin_arch); [ -n "$_vba" ] || return 0
    VS_BINS=1
    awk -F'\t' '$1 !~ /^#/ && length($5) == 64 { print $5 "  bin/" $2 "/" $1 ".user" }' "$BM_FILE" > "$1.bm" 2>/dev/null
    verify_scan "$1" "$2" "$1.bm" bin
    rm -f "$1.bm"
}
verify_modular() {
    for _gvm_path in modules-lib.sh .pkg-sums .pkg-sums.full .code-modules; do
        case "$_gvm_path" in modules-lib.sh|.pkg-sums) _gvm_dir=$ENODIA_DIR ;; *) _gvm_dir=$ENODIA_STATE ;; esac
        [ -s "$_gvm_dir/$_gvm_path" ] && continue
        # modules-lib.sh is already counted by the projected checksum scan.
        if [ "$_gvm_path" = modules-lib.sh ] && [ -s "$PKG_SUMS" ] && grep -q '  modules-lib\.sh$' "$PKG_SUMS"; then continue; fi
        case "$_gvm_path" in *"$2"*) printf '%s\n' "$_gvm_path" >> "$1.miss"; nmiss=$((nmiss + 1)) ;; esac
    done
    [ -s "$ENODIA_STATE/.pkg-sums.full" ] && [ -s "$PKG_SUMS" ] || return 0
    _gvm_extra=$(awk 'NR==FNR {in_projection[$2]=1; next} !($2 in in_projection) {print $2}' \
        "$PKG_SUMS" "$ENODIA_STATE/.pkg-sums.full") || return 1
    for _gvm_path in $_gvm_extra; do
        update_ws_safe_rel "$_gvm_path" && [ -f "$ENODIA_DIR/$_gvm_path" ] || continue
        case "$_gvm_path" in *"$2"*) printf '%s\n' "$_gvm_path" >> "$1.diff"; ndiff=$((ndiff + 1)) ;; esac
    done
}
# Весь обход: код по .pkg-sums + бинари по манифесту пакета (VS_SRC=pkg) либо, без .pkg-sums, всё по суммам репо (github).
verify_all() {   # $1 = префикс · $2 = подстрока пути
    vs_reset "$1"; VS_SRC=none
    if [ -f "$ENODIA_DIR/modules-lib.sh" ] ||
        grep -qE '^VERSION=[2-9][0-9]*\..+' "$ENODIA_DIR/VERSION" 2>/dev/null; then
        VS_SRC=pkg
        if [ -s "$PKG_SUMS" ]; then verify_scan "$1" "$2" "$PKG_SUMS" all; fi
        verify_modular "$1" "$2" && verify_bins "$1" "$2"
        return $?
    fi
    if [ -s "$PKG_SUMS" ]; then
        VS_SRC=pkg
        verify_scan "$1" "$2" "$PKG_SUMS" all
        verify_bins "$1" "$2"
        return 0
    fi
    sums_load >/dev/null 2>&1
    [ "$SUMS_STATE" = ok ] || return 1
    VS_SRC=github
    verify_scan "$1" "$2" "$SUMS_CACHE" all
}
cmd_verify() {
    _vt="$GH_TMP/vf"
    verify_all "$_vt" "$1" || { rm -f "$_vt.diff" "$_vt.miss" "$_vt.old"; log "[verify] сумм установленного пакета нет, а в репо ($GH_REF) нет $SUMS_REL — сверять не с чем"; return 1; }
    while IFS= read -r _x || [ -n "$_x" ]; do [ -n "$_x" ] && log "[verify] нет на роутере: $_x"; done < "$_vt.miss"
    while IFS= read -r _x || [ -n "$_x" ]; do [ -n "$_x" ] && log "[verify] устарела (стоит прежняя подписанная сборка ${_x##* }, новая — в «Компонентах»): ${_x% *}"; done < "$_vt.old"
    while IFS= read -r _x || [ -n "$_x" ]; do [ -n "$_x" ] && log "[verify] РАСХОЖДЕНИЕ: $_x"; done < "$_vt.diff"
    rm -f "$_vt.diff" "$_vt.miss" "$_vt.old"
    case "$VS_SRC" in
        pkg) if [ "$VS_BINS" = 1 ]; then _vsw="код и бинари — по суммам установленного пакета"
             else _vsw="код — по суммам установленного пакета; бинари НЕ сверены (нет манифеста или арка не опознана)"; fi ;;
        *)   _vsw="по суммам репо $GH_REF" ;;
    esac
    _vso=""; [ "$nold" -gt 0 ] && _vso=", устарело $nold"
    log "[verify] совпало $nsame$_vso, расходится $ndiff, нет на роутере $nmiss ($_vsw, локально $(local_name))"
    [ "$ndiff" = 0 ]
}

# --- ОТВЕТЫ ДЛЯ ПАНЕЛИ (экран «Обновление», шаг 6c) -------------------------------------------------
# Те же вопросы, что у текстовых вербов (check · verify · что с обновлением и откатом), но словами для машины: экран по
# ВЕРДИКТУ решает, какую кнопку показать («Обновить» — только при коде новее), а разбор текстовой фразы в панели разъехался
# бы с ней при первой правке. Текстовые вербы остаются как были — их читают консоль и CLI. Строки — через json-lib.sh
# (одна копия экранирования на проект); без библиотеки ответ всё равно валиден, строки лишь беднее.
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -d "/proc/$1" ]; }
command -v exe_deleted >/dev/null 2>&1 || exe_deleted() { ls -l /proc/[0-9]*/exe 2>/dev/null | sed -n 's#^.* /proc/\([0-9][0-9]*\)/exe -> \(.*\) (deleted)$#\1 \2#p'; }
command -v jesc  >/dev/null 2>&1 || jesc()   { tr -d '\000-\037"\\' | cut -c1-"$1"; }   # диапазон первым — C111
command -v jlines >/dev/null 2>&1 || jlines() { cat >/dev/null; }
# ИДЁТ ЛИ ОБНОВЛЕНИЕ И ЧЕМ КОНЧИЛОСЬ ПОСЛЕДНЕЕ. Фон запускает CGI (`gh_apply_scripts`): состояние RUNNING → OK | FAIL (у
# прежних установок — DONE: итог тогда не записывался). Держатель — ЖИВОЙ ПРОЦЕСС по пидфайлу фона, а не строка в файле:
# перезагрузка посреди обновления оставляет RUNNING навсегда, и экран «идёт обновление» не кончился бы никогда.
GH_UPD_STATE="$ENODIA_STATE/.gh-update.state"
GH_UPD_LOG="$ENODIA_STATE/.gh-update.log"
GH_UPD_PID=/tmp/enodia-gh-update.pid
upd_running() {
    if command -v update_work_alive >/dev/null 2>&1 && update_work_alive code; then return 0; fi
    # RBRUN — идёт откат (CGI `gh_rollback` держит пидфайл своим pid на время отката): для гарда кнопок это то же «занято» —
    # обновление поверх отката и второй откат перемешали бы наборы (ревью шага 6c, круг 2).
    case "$(cat "$GH_UPD_STATE" 2>/dev/null | tr -cd 'A-Z')" in RUNNING|RBRUN) : ;; *) return 1 ;; esac
    # Держатель — ЖИВОЙ и НАШ: фон обновления (`sh -c "… gh-update.sh …"`) или CGI отката (`…/cgi-bin/action`). Сирота RBRUN/RUNNING
    # (CGI убит по таймауту uhttpd, обёртку убили) с переиспользованным pid иначе держала бы «идёт» и запертые кнопки, пока жив чужой
    # процесс (ревью шага 6c, круг 3; разбор у daemon-lib.sh::pid_runs).
    _up=$(cat "$GH_UPD_PID" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_up" 'gh-update\.sh|cgi-bin/action' 
}
# check-json: {"local":{…},"remote":{…}|null,"verdict":"newer|current|none|refused|fail","why":"…","repo","ref"}.
# none — на GitHub НЕТ описания релиза (404: этим каналом не публикуют — штатно); fail — GitHub не ответил вовсе (сеть) ЛИБО
# описание есть, но ставить его нельзя (подпись не сошлась, формат новее, поле вне правил, нечем проверить) — тогда причина в
# `why` обязательна; refused — ответил, но не даст (429/403). `remote` — только у описания, чья подпись СОШЛАСЬ.
cmd_check_json() {
    lc=$(local_code); ln=$(local_name)
    # The CGI has 120 s. Cap HTTP attempts and the CA probe at a single 75 s
    # monotonic deadline, with the ordinary route taking at most the first 41 s.
    GH_CHECK_END=$(($(uptime_s) + 75))
    DNS_SEED_DEADLINE=$((GH_CHECK_END - 34))
    rel_load
    _why="$REL_WHY"; _rem=null
    if [ "$REL_STATE" = fail ] && [ -z "$_why" ] && [ -n "$GH_CHECK_END" ]; then
        DNS_SEED_DEADLINE=$GH_CHECK_END
        if ! _dns_time_left 1 >/dev/null; then _why="Не успели проверить обновления — повторите попытку"; fi
    fi
    case "$REL_STATE" in
        ok)
            if [ "$REL_CODE" -gt "$lc" ]; then _v=newer; else _v=current; fi
            _rem="{\"name\":\"$(printf '%s' "$REL_VERSION" | jesc 60)\",\"code\":$REL_CODE}" ;;
        none)    _v=none ;;
        refused) _v=refused ;;
        *)       _v=fail ;;
    esac
    printf '{"local":{"name":"%s","code":%s},"remote":%s,"verdict":"%s","why":"%s","repo":"%s","ref":"%s"}\n' \
        "$(printf '%s' "$ln" | jesc 60)" "$lc" "$_rem" "$_v" "$(printf '%s' "$_why" | jesc 300)" \
        "$(printf '%s' "$REPO" | jesc 120)" "$(printf '%s' "$GH_REF" | jesc 60)"
}
# verify-json: {"state":"ok|nosums","src":"pkg|github","bins":true|false,"same":N,"diff":[…],"miss":[…],"old":[…],"ref":"…"} — что
# из установленного расходится. src=pkg — код сверен с суммами установленного пакета (расхождение = файл правили на роутере или
# он побился), src=github — с суммами репо (установка с компьютера; дев-сборка новее публичного снимка ⇒ расхождения тогда норма).
# bins=false — бинари НЕ сверяли (нет манифеста или арка не опознана): панель обязана это сказать, иначе «расходится 0» читается
# как «программы протоколов целы» (ревью ветки, круг 2). old — «путь версия» прежних подписанных сборок (см. verify_scan).
cmd_verify_json() {
    # Keep stdout reserved for JSON even when a mixed install prints a notice while loading sums.
    _vt="$GH_TMP/vf"
    if ! verify_all "$_vt" ""; then
        rm -f "$_vt.diff" "$_vt.miss" "$_vt.old"
        printf '{"state":"nosums","src":"none","bins":false,"same":0,"diff":[],"miss":[],"old":[],"ref":"%s"}\n' "$(printf '%s' "$GH_REF" | jesc 60)"; return 0
    fi
    _vjb=false; [ "$VS_SRC" = pkg ] && [ "$VS_BINS" = 1 ] && _vjb=true
    printf '{"state":"ok","src":"%s","bins":%s,"same":%s,"diff":[' "$VS_SRC" "$_vjb" "$nsame"; jlines 200 < "$_vt.diff"
    printf '],"miss":['; jlines 200 < "$_vt.miss"
    printf '],"old":['; jlines 200 < "$_vt.old"
    printf '],"ref":"%s"}\n' "$(printf '%s' "$GH_REF" | jesc 60)"
    rm -f "$_vt.diff" "$_vt.miss" "$_vt.old"
}
# ПОЧЕМУ ОБНОВЛЕНИЕ (ИЛИ ОТКАТ) НЕ УДАЛОСЬ — первая строка-отказ журнала: последняя строка там — совет («набор СМЕШАННЫЙ —
# повторите или откатитесь», «освободить место: …»), а не причина (ревью шага 6c, круг 1). Метку этапа снимаем — её экран не
# показывает. Пусто — отказа в журнале нет (или журнал прежнего формата).
upd_why() {
    if [ -n "$_up_write_why" ]; then printf '%s\n' "$_up_write_why"; return 0; fi
    [ -f "$GH_UPD_LOG" ] || return 0
    grep -E '^\[(apply|rollback)\] (СТОП:|FAIL |на GitHub нет|на GitHub код|нет снимков|нет .*pkg-install\.sh|не открыть|не создать|снимок СТАРЕЕ|Сначала выключите защиту от выхода напрямую|STOP:)' "$GH_UPD_LOG" 2>/dev/null \
        | head -n 1 | sed 's/^\[[a-z]*\] //'
}
# status-json: версия, источник, снимки отката, последнее обновление журналом.
# Без сети: экран «Обновление» спрашивает его на каждый показ и раз в две секунды, пока обновление идёт.
# `rb` reports snapshot availability without unpacking an archive on every poll.
# The actual rollback checks login and binary-set compatibility;
# any refusal reaches the panel through apply.why and the operation log.
cmd_status_json() {
    _sn=""; _last=""
    for _d in $(snap_list); do
        _sn="$_sn${_sn:+,}\"$(printf '%s' "${_d%.tar.gz}" | jesc 40)\""; _last="$_d"
    done
    _rb=null; [ -n "$_last" ] && _rb=true
    _snap_status=
    if ( [ -f "$ENODIA_DIR/store-lib.sh" ] && . "$ENODIA_DIR/store-lib.sh" &&
        command -v data_flash_tight >/dev/null 2>&1 && data_flash_tight "$SNAP_DIR" ); then
        _snap_status=',"snap_no_rollback":true'
    fi
    if [ "$_rb" = null ] && { [ -f "$SNAP_DIR/.tight-flash" ] || snap_retiring; }; then
        _snap_status=$_snap_status',"rb_reason":"tight_flash"'
    fi
    # The holder FIRST, the state AFTER: the background wrapper writes OK/FAIL and only then exits. Read the other way round, a
    # poll landing between its two steps saw RUNNING (old read) with no live holder — «cut», «the update was cut off halfway, roll
    # back» on a finished update, and the screen stopped polling on it (BE7000 1.6.1 trial).
    _run=false; upd_running && _run=true
    # The legacy receipt is plain text. Never unpack a snapshot on a status poll.
    if [ "$_run" = false ] && [ -n "$_last" ] && printf 'legacy=1\n' | cmp -s "$SNAP_DIR/$_last.meta" -; then
        _rb_warn=$(if [ -f "$ENODIA_DIR/modules-lib.sh" ]; then . "$ENODIA_DIR/modules-lib.sh"; fi
                   if command -v mod_policy_rollback >/dev/null 2>&1; then mod_policy_rollback; fi)
        if [ -z "$_rb_warn" ] && [ -s "$ENODIA_STATE/.traffic-daily" ] && [ -f "$ENODIA_DIR/ks-lib.sh" ]; then
            _rb_warn=$( . "$ENODIA_DIR/ks-lib.sh"; ks_legacy_exits history )
        fi
        [ -z "$_rb_warn" ] || _snap_status="$_snap_status,\"rb_warning\":\"$(printf '%s' "$_rb_warn" | jesc 600)\""
    fi
    _st=$(cat "$GH_UPD_STATE" 2>/dev/null | tr -cd 'A-Z'); [ -n "$_st" ] || _st=IDLE
    _up_write_why=
        if command -v prog_gh_failure >/dev/null 2>&1 && _up_ram=$(prog_gh_failure "$_st"); then
            _st=${_up_ram%% *}
            case "${_up_ram#* }" in
                log) _up_write_why="Не удалось открыть журнал операции для записи" ;;
                state) _up_write_why="Не удалось записать итог операции на накопитель" ;;
            esac
        fi
    _recf="${UPDATE_RECOVERY_FILE:-$ENODIA_STATE/.gh-update.recovery}"
    _resf="${UPDATE_RESTORED_FILE:-$ENODIA_STATE/.gh-update.restored}"
    _restored=
    if [ "$_run:$_st" = false:RUNNING ] && [ ! -f "$_recf" ] &&
        [ -f "$_resf" ] && [ ! -L "$_resf" ] && [ -f "$GH_UPD_LOG" ] && [ ! -L "$GH_UPD_LOG" ] && [ -s "$GH_UPD_LOG" ]; then
        _rsh=$(cat "$_resf" 2>/dev/null)
        case "$_rsh" in ''|*[!0-9a-f]*) _rsh= ;; esac
        if [ "${#_rsh}" = 64 ] && [ "$_rsh" = "$(file_sha256 "$GH_UPD_LOG")" ]; then
            _restored=',"boot_restored":true'
        fi
    fi
    _at=$(stat -c %Y "$GH_UPD_LOG" 2>/dev/null); case "$_at" in ''|*[!0-9]*) _at=0 ;; esac
    # СКОЛЬКО ФАЙЛОВ ОСТАЛОСЬ ЗАМЕНЁННЫМИ после прогона — от этого совет на экране: большинство отказов (нет сети, подпись,
    # даунгрейд, мало места) случаются ДО первой замены, сбой посреди замены установщик откатывает сам («итог: заменено 0»), и
    # «откатитесь» тогда унёс бы прошлое УДАЧНОЕ обновление (ревью шага 6c, круг 2). Число — из ПОСЛЕДНЕЙ строки итога.
    _rp=$(grep '^\[\(apply\|rollback\)\] итог: заменено [0-9]' "$GH_UPD_LOG" 2>/dev/null | tail -n 1 | sed 's/.*заменено \([0-9]*\).*/\1/')
    case "$_rp" in ''|*[!0-9]*) _rp=0 ;; esac
    if grep -q '^\[apply\] СТОП: снимок вернуть НЕ удалось' "$GH_UPD_LOG" 2>/dev/null; then _rp=null; fi
    # THE RUN BY STAGES (`prog`, null — no run the panel started since boot). Its stage left running is judged by the outcome here:
    # running · ended well · ended with a refusal · its holder died (RUNNING without a live holder — a reboot, the OOM killer).
    case "$_run:$_st" in
        true:*)              _po=run ;;
        *:OK|*:RBOK|*:DONE)  _po=ok ;;
        *:FAIL|*:RBFAIL)     _po=fail ;;
        *)                   _po=cut ;;
    esac
    printf '{"name":"%s","code":%s,"repo":"%s","ref":"%s","snaps":[%s],"rb":%s%s,"prog":%s,"apply":{"state":"%s","running":%s,"at":%s,"now":%s,"replaced":%s%s,"why":"%s","log":[' \
        "$(printf '%s' "$(local_name)" | jesc 60)" "$(local_code)" "$(printf '%s' "$REPO" | jesc 120)" "$(printf '%s' "$GH_REF" | jesc 60)" \
        "$_sn" "$_rb" "$_snap_status" "$(prog_json "$_po")" "$_st" "$_run" "$_at" "$(date +%s)" "$_rp" "$_restored" "$(printf '%s' "$(upd_why)" | jesc 600)"
    # Потолок строки 600: причина 429 весит ~310–330 байт (разбор у packages.sh::cmd_op_json).
    [ -f "$GH_UPD_LOG" ] && tail -n 60 "$GH_UPD_LOG" 2>/dev/null | jlines 600
    printf ']}}\n'
}

_gh_store_lib="$ENODIA_DIR/store-lib.sh"
case "$1" in
    receipt|receipt-repo)
        # A legacy handoff may have no bounded downloader in its live library.
        if [ -f "${0%/*}/store-lib.sh" ]; then _gh_store_lib="${0%/*}/store-lib.sh"; fi ;;
esac
if [ -f "$_gh_store_lib" ]; then . "$_gh_store_lib"; fi
case "$1" in
    receipt|receipt-repo|bin-arch) ;;
    status-json|upd-busy|why|module-staged|bin-staged|bin-stage-path|bin-pf-path|bin-stage-guard|bin-manifest|bin-meta|bin-meta-all|bin-hash|bin-size|bin-ver|bin-status|bin-stale)
        if [ -f "$ENODIA_BOOT/.mod-recovery" ] && command -v mod_recovery_guard >/dev/null 2>&1; then
            mod_recovery_guard allow-live || exit 1
        fi ;;
    *)
        if [ -f "$ENODIA_BOOT/.mod-recovery" ] && command -v mod_recovery_guard >/dev/null 2>&1; then
            mod_recovery_guard || exit 1
        fi ;;
esac
command -v prog_bound >/dev/null 2>&1 || prog_bound() { :; }
# Install the EXIT trap before allocating. Background downloads share the parent's workspace.
GH_TMP=/dev/null/enodia-gh
GH_TMP_MODE=
_gh_tmp_uid=
[ "$GH_READ" = 1 ] || _gh_tmp_uid=$(id -u)
gh_tmp_sweep
case "$1" in
    fetch-reap)
        reap_rc=0
        if [ -e /tmp/enodia-byedpi-fetch.pid ] || [ -d /tmp/enodia-byedpi-fetch.users ] || [ -e /tmp/enodia-byedpi-fetch.log ]; then
            if [ -f "$ENODIA_DIR/transport-byedpi.sh" ]; then
                sh "$ENODIA_DIR/transport-byedpi.sh" socks-down || reap_rc=1
            elif ! pid_runs "$(cat /tmp/enodia-byedpi-fetch.pid 2>/dev/null)" 'ciadpi|byedpi'; then
                rm -f /tmp/enodia-byedpi-fetch.pid /tmp/enodia-byedpi-fetch.log || reap_rc=1
                [ ! -d /tmp/enodia-byedpi-fetch.users ] ||
                    rm -rf /tmp/enodia-byedpi-fetch.users || reap_rc=1
            fi
        fi
        gh_wan_run reap || reap_rc=1
        exit "$reap_rc" ;;
    bin-arch|bin-purge|bin-stage-guard|receipt-repo|module-staged) : ;; # The checks work even with a full /tmp.
    *) [ "$GH_READ" = 1 ] || gh_tmp_create || : ;;
esac
GH_CODE_FILE="$GH_TMP/code"
# Each run checks sums against its own downloaded manifest.
SUMS_CACHE="$GH_TMP/sums"
case "$1" in fetch-bin|bin-prefetch|img-to-upx)
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then update_ws_join || exit 1; fi
esac
case "$1" in
    bin-stage|bin-unstage|module-files)
        if command -v update_upload_reap >/dev/null 2>&1; then
            if [ -n "${UPDATE_WS_TOKEN:-}" ]; then
                update_ws_lease_ok
            else
                update_ws_take upload && GH_UPLOAD_OWNER=1
            fi || {
                [ "$1" != bin-stage ] || echo 'FAIL: компоненты или загрузка заняты — повторите позже'
                exit 1
            }
            mod_recovery_guard && update_upload_reap || exit 1
        fi ;;
esac
case "$1" in
    receipt)       shift; cmd_receipt "$@" ;;
    receipt-repo)  printf '%s\n' "$REPO" ;;
    module-files)  cmd_mod_code_files "$2" "$3" ;;
    module-staged) cmd_mod_stage_status ;;
    fetch-bin)     fetch_bin "$2" "$3" "$4" ;;
    img-to-upx)    img_convert_to_upx "$2" "$3" "$4" ;;
    # Загрузка бинаря с компьютера (разбор у cmd_bin_stage): принять файл · что принято · арка роутера (имя файла для двери панели).
    bin-stage)     case "$2" in
                       release.txt|enodia-*.tar.gz)
                           cmd_mod_bin_stage "$2" "$3"
                           case $? in
                               0) echo "OK: файл пакета принят" ;;
                               30) echo "FAIL: не удалось скачать описание релиза — загрузите release.txt"; exit 1 ;;
                               31) exit 1 ;;
                               32) echo "FAIL: пакет или подпись не совпадают с установленной версией"; exit 1 ;;
                               *) echo "FAIL: не удалось сохранить файл пакета в ОЗУ"; exit 1 ;;
                           esac ;;
                       *) cmd_bin_stage "$2" "$3" ;;
                   esac ;;
    bin-staged)    cmd_bin_staged ;;
    bin-stage-path) bin_name_ok "$2" && printf '%s/%s\n' "$BIN_STAGE" "$2" ;;
    bin-pf-path)   bin_name_ok "$2" && printf '%s/%s\n' "$BIN_PREFETCH" "$2" ;;
    bin-unstage)   cmd_bin_unstage && mod_unstage && mod_unstage_legacy ;;
    bin-arch)      bin_arch "$2" ;;
    bin-purge)     [ ! -f "$ENODIA_BOOT/.mod-recovery" ] || exit 2
                   mod_stage_retire "$2" || :
                   bin_purge_report "$2" "$3" ;;
    bin-stage-guard) bin_stage_guard ;;
    check)         cmd_check ;;
    # The stage left running ends with the run. The CGI's background node writes the outcome after us.
    apply)         shift; cmd_apply "$@"; _gar=$?; prog_close; exit "$_gar" ;;
    rollback)      cmd_rollback; _gar=$?; prog_close; exit "$_gar" ;;
    verify)        cmd_verify "$2" ;;
    check-json)    cmd_check_json ;;
    verify-json)   cmd_verify_json ;;
    status-json)   cmd_status_json ;;
    upd-busy)      upd_running ;;
    why)           upd_why ;;       # причина отказа последнего обновления/отката одной строкой (итог кнопки «Откатить» в CGI)   # 0 = обновление идёт прямо сейчас (гард кнопки в cgi-bin/action)
    reachable)     gh_reachable "$2" ;;
    # Манифест бинарей установленной версии (он в пакете кода; сети не нужно). bin-size/bin-ver — ответы на «сколько займёт» и
    # «что за версия» одним словом, чтобы вызывающему не разбирать TSV.
    bin-manifest)  cat "$BM_FILE" 2>/dev/null ;;
    bin-meta)      bm_line "$2" ;;
    bin-meta-all)  cmd_bin_meta_all ;;
    bin-hash)      file_sha256 "$2" ;;
    # The locked component recovery has checked the digest against its journal or the manifest.
    bin-publish)   update_ws_lease_ok && bin_name_ok "$2" && [ "${3##*/}" = "$2" ] &&
                   { [ -z "$4" ] || { cp "$4" "$3.dl" && cmp -s "$4" "$3.dl"; }; } &&
                   fetch_bin_publish "$2" "$3" keep ;;
    bin-size)      bin_size "$2" "$3" ;;
    bin-ver)       bin_ver "$2" ;;
    # bin-status — «стоит ли свежая сборка и какая работает» по факту, без сети (разбор у bin_status).
    bin-status)    shift; bin_status "$@" ;;
    bin-stale)     shift; bin_stale "$@" ;;
    # Закачка заранее (движок компонентов, разбор у BIN_PREFETCH): скачать в ОЗУ · убрать скачанное.
    bin-prefetch)  cmd_bin_prefetch "$2" ;;
    bin-unprefetch) cmd_bin_unstage "$BIN_PREFETCH" ;;
    *) echo "usage: $0 fetch-bin <name> <dst> [minsz] | check | apply [--force] [--no-rollback] | rollback | verify [путь] | check-json | verify-json | status-json | upd-busy | reachable [path] | bin-manifest | bin-size <имя> [min|max] | bin-ver <имя> | bin-status [имя…] | bin-stale [имя…] | bin-stage <имя> <файл> | bin-staged | bin-unstage | bin-prefetch <имя> | bin-unprefetch | bin-arch"; exit 2 ;;
esac
