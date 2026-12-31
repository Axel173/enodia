#!/bin/sh
# watchdog.sh — сторож VPN-туннеля на Xiaomi BE7000.
#
# Запускается из cron каждые 2 минуты. Следит за живостью awg0 по возрасту
# последнего handshake (при PersistentKeepalive=25 «старше 180 сек» = VPS
# реально не отвечает, без ложных срабатываний) и переключает режимы:
#
#   NORMAL  → FAILOPEN  (VPS умер): зовёт switch-vpn.sh safety-off —
#             снимает fwmark/mangle/MASQUERADE и переводит DNS на публичный,
#             трафик идёт напрямую через провайдера. Интернет НЕ пропадает
#             (в т.ч. DNS-резолвинг, который у нас завязан на туннель —
#             см. историю инцидента). Сайты из списка на это время
#             недоступны. Шлёт письмо через notify.sh.
#
#   FAILOPEN → NORMAL   (VPS ожил): возвращает VPN-роутинг (mark-core + transport-awg)
#             и DNS-upstream обратно в туннель. Шлёт письмо.
#
# АВТО-FAILOVER (июнь 2026). Детекцию падения НЕ меняем (те же HS_DEAD/HS_ALIVE);
# меняется лишь ДЕЙСТВИЕ при смерти VPS — по режиму из $ENODIA_STATE/.failover-mode:
#   off    — как раньше: safety-off + письмо «VPN упал». У ТУННЕЛЯ (xray/hy2/byedpi/zapret) — фолбэк на
#            установленный AmneziaWG, не вышло — прямой режим и повтор фолбэка по троттлу (ветка «режим off»).
#   sticky — (дефолт, нет файла → sticky) зовёт `switch-vpn.sh failover`: перебор
#            configs/*.conf по алфавиту, встаём на первый рабочий и остаёмся.
#   home   — то же, плюс когда «основной» (`.failover-home`) снова доступен —
#            возвращаемся на него (ALIVE-ветка, троттл FAILBACK_INTERVAL).
# Если резервов нет (один конфиг) — любой режим вырождается в классический
# safety-off, поэтому дефолт-ВКЛ безопасен. Перебор в FAILOPEN повторяется не
# чаще fo_retry (БЭКОФФ: 10→20→40→80→120 мин, сброс при возврате здоровья).
# Письма failover-ok/failover-fail шлёт сам switch-vpn; watchdog по коду
# возврата лишь выставляет STATE.
#
# ГЕЙТ «ЕСТЬ ЛИ ИНТЕРНЕТ ВООБЩЕ» (август 2026). Перед КАЖДЫМ перебором сторож
# отличает «лёг VPS» от «лёг провайдер»: линк и дефолт-маршрут при аварии выше
# по сети остаются на месте, поэтому одного wan_up() мало — нужна egress-проба
# ЧЕРЕЗ WAN (inet_reachable). Подтверждённое отсутствие интернета подавляет
# перебор (все серверы физически недостижимы) и даёт СВОЁ событие wan-down,
# а не «VPN упал, резервы недоступны» — VPN там ни при чём. Промах пробы
# подтверждаем В ТОМ ЖЕ тике, а перед каждой следующей ступенью лестницы
# (cross, эскалация) аплинк спрашиваем снова — ladder_wan_gate (02.10.2026).
#
# Почему это решает инцидент «VPS отвалился → на ПК лёг даже рунет»:
#   DNS на роутере один на все сети и форвардится в туннель. Пока туннель
#   мёртв, не резолвится ничего. safety_off временно ставит публичный DNS —
#   рунет и весь остальной трафик продолжают работать.
#
# Состояние — в /tmp/enodia-watchdog.state (NORMAL/FAILOPEN). Письмо уходит
# ТОЛЬКО на смену режима, а не каждый тик. /tmp сбрасывается при ребуте —
# после загрузки считаем NORMAL, и watchdog переоценит ситуацию заново.
# После ребута выжидаем BOOT_GRACE сек (первичный подъём несущей — забота heal.sh,
# а не watchdog), иначе получаем самонаведённый failopen на буте (см. boot-grace ниже).
#
# Уведомления можно выключить, создав файл .notify-off (см. notify()).
# Туннель watchdog НЕ поднимает сам — если awg0 вообще нет, это территория
# heal.sh, мы просто выходим.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
STATE=/tmp/enodia-watchdog.state
LOCK=/tmp/enodia-watchdog.lock
# ПИД ДЕРЖАТЕЛЯ ЛОКА — своим файлом, а не внутри лока: в локе лежит ОТМЕТКА ВРЕМЕНИ, и `stamp_age`
# на любом нецифровом содержимом отвечает 0, то есть «возраст огромный» ⇒ гейт ниже перехватил бы
# ЖИВОЙ лок и запустил второй тик. Нужен ровно одному вопросу — «держатель жив или его унесло»
# (`tick_running`), и снимается ТЕМ ЖЕ трапом, что лок.
WD_PID=/tmp/enodia-watchdog.pid
SWITCH_LOCK=/tmp/enodia-switching.lock
HEAL_LOCK=/tmp/enodia-heal.lock    # лок heal.sh (1×/boot) — снимаем при мид-дэй смерти awg0, чтобы heal пересоздал
# ПРИЧИНА внепланового прогона heal. Снимая heal-лок, сторож запускает у heal ПОЛНЫЙ бутовый
# сценарий — вместе с письмом «загрузка OK, VPN поднят», которое человек читает как «роутер сам
# перезагрузился» (жалоба 30.07.2026; ровно поэтому `vpn-toggle repair` лок НЕ снимает). Здесь
# снятие ЗАКОННО — awg0 физически исчез, а пересоздавать интерфейс умеет только heal, — но письмо
# про загрузку было бы ложью: сторож уже прислал «awg0 упал» и пришлёт «VPN восстановлен».
# Маркер в /tmp: heal глушит по нему ИМЕННО бутовое письмо, всё остальное делает как всегда.
HEAL_REASON=/tmp/enodia-heal.reason
heal_reason() { echo "$1" > "$HEAL_REASON" 2>/dev/null; }
# «heal СТАРТОВАЛ, но вышел по switching-локу» — ставит сам heal (heal.sh::HEAL_SKIPPED), снимаем мы
# вместе с локом. Нужен ровно одному месту — диагнозу в письме «сторож перестал пересоздавать»:
# ранний выход heal не берёт лок и не съедает причину, то есть выглядит как «heal не запускался
# вовсе», и совет «проверь строку heal.sh в cron» уходил при исправном cron (хвост ревью 7).
HEAL_SKIPPED=/tmp/enodia-heal.skipped
LOG=/tmp/enodia-watchdog.log
NOTIFY="$ENODIA_DIR/notify.sh"
NOTIFY_OFF="$ENODIA_STATE/.notify-off"

# Общий примитив «внешний IPv4» (ip-lib.sh): IP-литерал-проба, DNS-free — чинит пустой egress на
# ядре 4.4 (hostname api.ipify.org там молча пустел). Шим на случай частичной установки без lib.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
command -v slot_rules_show >/dev/null 2>&1 || slot_rules_show() { ip rule show 2>/dev/null; }
command -v probe_ext_ip >/dev/null 2>&1 || probe_ext_ip() { curl -s $1 --max-time "${2:-7}" https://api.ipify.org 2>/dev/null; }

# Возраст отметки времени (clock-lib.sh): БЕЗ него весь этот файл судит по `now - ts`, а часы на
# роутере без RTC прыгают вперёд через ~13 мин после загрузки ⇒ живой туннель выглядит мёртвым, а
# все троттлы разом «протухают». Шим повторяет ПРЕЖНЕЕ поведение (частичная установка без lib —
# не хуже, чем было), но полноценная защита живёт в самой lib. [[watchdog-clock-step-false-death]]
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
# «Ведёт ли кто-то смену» (daemon-lib.sh::switch_work_alive) — для лока смены с мёртвым пидом (switch_lock_held ниже). Нет библиотеки —
# прежнее «мёртвый пид = лок ничей».
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v switch_work_alive >/dev/null 2>&1 || switch_work_alive() { return 1; }
command -v switch_holder_mark >/dev/null 2>&1 || switch_holder_mark() { ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }
command -v switch_lock_reap >/dev/null 2>&1 || switch_lock_reap() { [ "$(cat "$SWITCH_LOCK" 2>/dev/null | tr -d ' \r\n')" = "$1" ] && rm -f "$SWITCH_LOCK" 2>/dev/null; return 0; }
# Секунд с загрузки — оттуда же (uptime_s): своя копия `cut -d. -f1 /proc/uptime` жила тут под
# именем uptime_secs и была одной из ПЯТИ в проекте (следит C83). Смысл прежний: монотоника ядра,
# а не date (RTC нет); не прочитали — заведомо большое, то есть грейс не срабатывает, как и раньше.
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
# …и ЧИСЛО гарантируем у себя. Прежний uptime_secs кончался `printf '%d'` и вернуть не-число не
# мог; теперь ответ приходит из СОРСИМОЙ библиотеки, и обрезанная копия (частичное обновление,
# оборванная заливка) отдала бы пустую строку — а `[ "" -lt 180 ]` это не «ложь», а ошибка
# синтаксиса: весь блок boot-grace молча пропускается, и сторож лезет чинить несущую на первой
# секунде бута (ревью 2, 06.09.2026). Своего чтения /proc/uptime тут нет — только гард над ответом.
up_secs() { _ups=$(uptime_s); case "$_ups" in ''|*[!0-9]*) _ups=999999999 ;; esac; echo "$_ups"; }
command -v age_since >/dev/null 2>&1 || age_since() {
    case "$1" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$1" -gt 0 ] && echo $(( $(date +%s) - $1 )) || echo 999999
}
# Возраст отметки АПТАЙМА (clock-lib.sh::up_age) — у пауз, живущих только в /tmp. Нет библиотеки — «давно»: пауза кончилась, попытка
# будет (лишняя проба лучше выхода, лежащего до ручного включения).
command -v up_age >/dev/null 2>&1 || up_age() { echo 999999; }

# Слой шифрованного DNS (doh-lib.sh): keepalive демона https_dns_proxy (ниже, после лока). Шим —
# без lib doh_want=false ⇒ keepalive no-op. [[doh-direct-modes-backlog]]
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if [ "${1:-}" != standing ] && [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
# Наш upstream dnsmasq пишет ОДИН владелец (dns-lib.sh, разбор там). Нет библиотеки — прежняя пара «записать + рестарт».
command -v dns_upstream_put >/dev/null 2>&1 || dns_upstream_put() { mkdir -p /etc/dnsmasq.d; { echo no-resolv; for _dus in "$@"; do echo "server=$_dus"; done; } > /etc/dnsmasq.d/00-upstream.conf; /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null; }
command -v doh_enabled >/dev/null 2>&1 || doh_enabled() { return 1; }
command -v doh_want >/dev/null 2>&1 || doh_want() { return 1; }   # старая lib без авто-режима
command -v doh_rearm_due >/dev/null 2>&1 || doh_rearm_due() { return 0; }   # lib без паузы ручного DoH — прежний путь

# Язык писем и событий сторожа — тот же панельный pref, что у heal/switch-vpn (nf-i18n.sh).
# Сторож был ПОСЛЕДНИМ отправителем, оставшимся только на русском: у человека с англоязычной
# панелью половина «центра уведомлений» приходила на чужом языке — и именно та половина, где
# написано, почему пропал VPN. Шим = ru, то есть прежнее поведение байт-в-байт.
if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
command -v nf_lang >/dev/null 2>&1 || nf_lang() { echo ru; }
# Lazy evaluation: only read .prefs when a message is emitted (the pref may change between ticks, not within one).
NF_LANG=
ks_emit() { KS_RU= KS_EN= KS_MODE_RU= KS_MODE_EN=; [ ! -f "$ENODIA_STATE/.killswitch" ] || ks_notice; }

# Пороги можно переопределить через окружение (для тюнинга и тестов):
#   HS_DEAD=10 sh watchdog.sh   — заставит счесть VPS мёртвым
HS_DEAD=${HS_DEAD:-180}     # handshake старше этого (сек) => VPS не отвечает
HS_ALIVE=${HS_ALIVE:-120}   # handshake свежее этого (сек) => VPS жив (возврат)
                            # зазор 120..180 — гистерезис против «дребезга»
# keepalive awg-выхода длиннее этого — судить его по рукопожатию нельзя. Зеркало transport-awg.sh SLOT_KEEPALIVE (равенство
# держит dev/slots-key-test.sh, s_kamax).
SLOT_KA_MAX=25

# Грейс после подъёма несущей: столько секунд НЕ судим tunnel-транспорт по egress-пробе.
# ЗАЧЕМ (железо 14.08.2026): enodia-switching.lock отпускается, когда стартовали ДЕМОНЫ, а не когда
# заработал выход, и тик в этом зазоре пишет SUSPECT живому каналу (панель — «проверяю…»), а
# ВТОРАЯ такая осечка уходит в лестницу failover, отменяя ручной выбор сервера. Отметку кладёт
# каждый плагин в своём up (carrier_up_mark, clock-lib.sh). Цена грейса — максимум один
# пропущенный тик: реальная авария подтвердится на следующем, через 2 минуты.
# ЗАМЕР (BE7000, 14.08.2026, xray по имени на здоровой сети): полный подъём несущей до
# проходящего health — 7 с (6 с сам подъём + проба сразу). Наблюдённая осечка была на 19-й
# секунде после старта демона. 60 — это запас к замеру, а не круглое число с потолка: восьмикратно
# перекрывает норму и вдвое — худший наблюдённый случай, оставаясь много меньше тика (120 с).
CARRIER_GRACE=${CARRIER_GRACE:-60}
CARRIER_UP_STAMP="${CARRIER_UP_STAMP:-/tmp/.enodia-carrier-up.stamp}"   # нет свежей clock-lib → stamp_age даст 999999 ⇒ грейса нет, прежнее поведение

# Boot-grace: первые N сек после загрузки несущую поднимает heal.sh (cron */1), а НЕ
# watchdog. Пока идёт первичный подъём, health транспорта закономерно ещё не проходит —
# не даём watchdog'у объявить его мёртвым и свалиться в failover/safety_off (self-inflicted
# failopen на буте, пойман на железе 07.07.2026: xray health «сбой» в 21:13-21:14 ещё до
# того, как heal поднял xray в 21:14:21). Тюнится через окружение (тест/медленный бут).
BOOT_GRACE=${BOOT_GRACE:-180}

# --- Авто-failover на резервный конфиг (см. switch-vpn.sh failover) ---
ACTIVE_NAME="$ENODIA_STATE/.active"
CONFIGS_DIR="$ENODIA_STATE/configs"
SWITCH_VPN="$ENODIA_DIR/switch-vpn.sh"
VPN_TOGGLE="$ENODIA_DIR/vpn-toggle.sh"            # repair: полный переигрыш правил сплита (mark-core + несущая + FORWARD/MASQUERADE + DNS)
FAILOVER_MODE_FILE="$ENODIA_STATE/.failover-mode"   # off|sticky|home; нет файла → sticky
FAILOVER_HOME_FILE="$ENODIA_STATE/.failover-home"   # имя «основного» конфига для home
FAILOVER_ESCALATE_FILE="$ENODIA_STATE/.failover-escalate"  # cross|direct; нет файла → cross
FAILOVER_STAMP=/tmp/enodia-failover.stamp         # троттл повторного перебора в FAILOPEN
OFF_RETRY_SETTLE=${OFF_RETRY_SETTLE:-$CARRIER_GRACE}   # the same retry's second probe waits for the carrier's warm-up this long (s); stands: 0
FO_MODE_SEEN=/tmp/enodia-failover.mode-seen       # режим резервирования, при котором копилась пауза (см. fo_mode_note)
FAILBACK_STAMP=/tmp/enodia-failback.stamp         # троттл попыток возврата на home
FAILOVER_RETRY=${FAILOVER_RETRY:-600}          # БАЗОВАЯ пауза (сек) между переборами в FAILOPEN; дальше — бэкофф (fo_retry)
FAILOVER_BACKOFF=/tmp/enodia-failover.backoff     # текущая пауза бэкоффа (удваивается на каждом безуспешном свипе пула)
FAILOVER_MAX=${FAILOVER_MAX:-7200}             # кап бэкоффа (сек): 10→20→40→80→120 мин
# Кап бэкоффа для TUNNEL-транспортов — НИЖЕ awg-шного, и вот почему. В fail-open несущая awg
# СОЗНАТЕЛЬНО остаётся поднятой (safety_off снимает лишь маршрут), поэтому оживление VPS видно
# по свежему handshake на КАЖДОМ тике, а длинная пауза стоит дёшево. У xray/hy2/byedpi несущая
# в прямом режиме СНЯТА (иначе её default в table 1000 = блэкхол, см. ensure_direct_mode) ⇒
# единственный детектор оживления — сама повторная попытка, и 120 мин означали бы «VPS вернулся,
# а VPN два часа не возвращается». Свип тут дешевле awg-шного (старт двух демонов + одна
# egress-проба, без wait_for_handshake по каждому конфигу), так что лестница 10→20→30 мин честнее.
TUNNEL_RETRY_MAX=${TUNNEL_RETRY_MAX:-1800}
FAILBACK_INTERVAL=${FAILBACK_INTERVAL:-900} # как часто (сек) пробовать возврат на home
WANOUT_EVENT=/tmp/enodia-wanout.event       # эпизод «интернета нет вообще» уже объявлен (гейт события/письма)
WANOUT_SWEEP=/tmp/enodia-wanout.sweep       # когда авария в последний раз ПОДТВЕРЖДЕНА (каждым тиком; по ней wan_out_now)
WANOUT_VALVE=/tmp/enodia-wanout.valve       # когда в последний раз пускали КОНТРОЛЬНЫЙ свип вопреки пробе (предохранитель)
WAN_BLIND=0                                 # 1 = этот тик идёт контрольным свипом: ступени лестницы аплинк не переспрашивают
WAN_RECHECK=${WAN_RECHECK:-10}              # пауза перед ПОДТВЕРЖДАЮЩЕЙ пробой аплинка (ip-lib.sh::wan_recheck; шим ниже)
WANOUT_MAX=${WANOUT_MAX:-3600}              # не реже раза в N сек всё же пробуем перебор вслепую (предохранитель)
REUP_STAMP=/tmp/enodia-reup.stamp           # троттл переподъёма awg-несущей ПЕРЕД перебором резервов (см. ниже)
REUP_RETRY=${REUP_RETRY:-1800}              # не чаще раза в N сек: reup рвёт awg0, крутить его каждый тик нельзя
REUP_WAIT=${REUP_WAIT:-25}                  # s: how long a reup of awg0 waits for its handshake, one ask a second
RULEHEAL_STAMP=/tmp/enodia-ruleheal.stamp   # троттл письма о rule-heal (fw3-reload снёс правила сплита)
RULEHEAL_NOTIFY=${RULEHEAL_NOTIFY:-1800}    # не чаще раза в N сек слать письмо о восстановлении правил (анти-спам, если repair не помог)
WIPE_SEEN=/tmp/enodia-splitwipe.seen        # первый (ещё не подтверждённый) детект «правила сплита снесены»
ROUTELOST_SEEN=/tmp/enodia-routelost.seen   # то же для «пропал default несущей из table 1000» — счёт СВОЙ: болезни разные, путать их подтверждения нельзя
RULELOST_SEEN=/tmp/enodia-rulelost.seen     # …и для ЗЕРКАЛЬНОЙ болезни: маршрут на месте, а `ip rule fwmark→1000` пропал (см. carrier_rule_lost)
NONVPN_SEEN=/tmp/enodia-nonvpnwipe.seen     # то же для правил НЕ про VPN (блокировки, запрет IPv6, «доступ домой») при выключенном VPN — см. nonvpn_rules_sweep
NONVPN_TRIED=/tmp/enodia-nonvpnwipe.tried   # когда их чинили в последний раз (+ `.what` — что именно): починка не помогла ⇒ не по кругу
NONVPN_RETRY=${NONVPN_RETRY:-1800}          # не чаще раза в N сек чинить ТО ЖЕ САМОЕ, если прошлая починка его не вернула
AWG0_FIRSTUP=/tmp/enodia-awg0.firstup       # «FAILOPEN здесь поставили МЫ, ожидая ПЕРВЫЙ подъём awg0» — чтобы возврат из него не слал письмо «VPN восстановлен» (ставит ветка «awg0 не поднимался»; снимают гард «STATE не FAILOPEN», ветки «VPS мёртв» и «VPS жив»). По ней же вердикт `standing` судит `boot`
AWG0_SEEN=/tmp/enodia-awg0.seen           # «в ЭТУ загрузку awg0 хоть раз был живым» — отличает ПАДЕНИЕ несущей от «её ещё не поднимали» (см. ветку «awg0 ИСЧЕЗ»); в /tmp ⇒ умирает вместе с загрузкой, как и положено вопросу «в эту загрузку»
# То же наблюдение, но про TUNNEL-транспорты (xray/hy2/byedpi/zapret), и по ОДНОМУ файлу на
# транспорт: «несущая ИМЕННО ЭТОГО транспорта хоть раз везла в эту загрузку». Отметку кладёт
# сам сторож, когда health ПРОШЁЛ, — то есть по СВОИМ глазам, а не по чужому обещанию.
# ЗАЧЕМ ОТДЕЛЬНО ОТ CARRIER_UP_STAMP: тот один на все транспорты и отвечает на другой вопрос
# («несущую подняли только что» — грейс прогрева), а нам нужно «поднимали ли ВООБЩЕ».
CARRIER_SEEN_PFX=/tmp/enodia-carrier-          # <транспорт>.seen / <транспорт>.tries
CARRIER_UP_TRIES=${CARRIER_UP_TRIES:-3}        # сколько раз пробуем поднять НИ РАЗУ не поднимавшуюся несущую, прежде чем отдать вопрос обычной лестнице
# СКОЛЬКО РАЗ ПОДРЯД СНИМАЕМ heal-ЛОК РАДИ ПЕРЕСОЗДАНИЯ awg0 — и почему потолок вообще нужен.
# awg-ветка ниже кончается «снимаю heal-лок, heal пересоздаст awg0», и делала она это КАЖДЫЙ тик,
# пока интерфейса нет. Собственный потолок heal («три прогона подряд оборвались») тут не работает
# вовсе: каждый наш прогон ДОХОДИТ до конца и честно пишет «done» — обрыва нет, считать нечего.
# Значит при детерминированной причине (битый конфиг, ключи не те, ядро без модуля) роутер каждые
# две минуты гонял ПОЛНЫЙ бутовый сценарий, а в нём `awg_setup.sh` со своим `firewall reload` =
# снос ВСЕХ iptables с последующим восстановлением — и так до ребута. Три быстрые попытки честны
# (бинарь/накопитель/конфиг могли доехать позже), дальше пробуем РЕДКО: причина «доедет само»
# остаётся возможной, а флеш и правила больше не мучаем. Счётчик и отметка — в ОЗУ (ребут = чистый
# лист), сбрасываются, как только awg0 появился.
HEAL_KICK_TRIES=${HEAL_KICK_TRIES:-3}
HEAL_KICK_SLOW=${HEAL_KICK_SLOW:-3600}         # после потолка — не чаще раза в час
HEAL_KICK_CNT=/tmp/enodia-heal-kick.tries
HEAL_KICK_STAMP=/tmp/enodia-heal-kick.stamp
HEAL_KICK_SAID=/tmp/enodia-heal-kick.said      # «про потолок уже сказано» — строка в лог раз за эпизод, а не раз в тик; она же у вердикта `standing` — «потолок ОБЪЯВЛЕН», граница `boot`
# ТРОТТЛ ПИСЬМА «сторож перестал пересоздавать». Флаг `.mailed` гейтит ЭПИЗОД, но он снимается
# КАЖДЫМ появлением awg0 — а при OOM-флапе (поднялся → упал → три кика → потолок) эпизод
# повторяется каждые 10-15 минут, и без троттла это до сотни писем и столько же строк в кольце
# журнала за сутки (ревью 6). Шесть часов: постоянная поломка = одно письмо, а новость «починили,
# и сломалось снова» приходит в тот же день (суточный троттл её съедал).
NORAISE_THROTTLE=${NORAISE_THROTTLE:-21600}
WANOUT_FRESH=${WANOUT_FRESH:-900}              # «эпизод без интернета ещё свежий» — столько письмо про awg молчит (закрыть эпизод в этой ветке некому)
HEAL_KICK_MAILED=/tmp/enodia-heal-kick.mailed  # «письмо про потолок уже ушло» — свой флаг, потому что письмо уходит ПОСЛЕ лестницы, а строка в лог — до неё
HEAL_KICK_CFG=/tmp/enodia-heal-kick.cfg        # слепок mtime конфигов awg на момент последней попытки: правка ЧЕЛОВЕКОМ возвращает бюджет, наш же перебор — нет
WIPE_CONFIRM=${WIPE_CONFIRM:-420}              # окно (сек) подтверждения вторым тиком; больше периода cron (120) с запасом
DOMWARM_STAMP=/tmp/enodia-domwarm.stamp           # троттл периодического прогрева доменных правил
DOMWARM_INTERVAL=${DOMWARM_INTERVAL:-3600}     # не чаще раза в N сек: прогрев форкает nslookup на каждый домен
# Защита от «хождения по кругу» awg<->xray: какие протоколы уже перебраны в ТЕКУЩЕМ
# эпизоде аварии. cross-эскалация не прыгает в протокол, который уже пробовали →
# терминал всегда safety_off, без флаппинга. Чистится, когда транспорт снова здоров.
FAILOVER_EPISODE=/tmp/enodia-failover-episode
TRANSPORT_HOME_FILE="$ENODIA_STATE/.transport-home"  # awg|xray|hy2|trusttunnel — предпочитаемый транспорт (ручной выбор в меню); пусто → авто-возврат транспорта выключен
XT_AWG="$ENODIA_DIR/transport-awg.sh"              # плагин awg-несущей (возврат awg-роутинга вместо split-route)
MARK_CORE="$ENODIA_DIR/mark-core.sh"               # ядро маркировки (транспорт-агностично; было в split-route)
TRANSPORT_SH="$ENODIA_DIR/transport.sh"            # ОРКЕСТРАТОР: switch/up/down/health/failover/next — ВСЯ работа с tunnel-транспортами идёт через него (имя файла плагина знает только он)
XSTATE=/tmp/enodia-watchdog.xstate                 # состояние мониторинга tunnel-транспорта (xray/hy2/…): HEALTHY/SUSPECT/FAILED
SUPPORT_SH="$ENODIA_DIR/support.sh"                 # «режим поддержки»: reap гасит истёкший туннель (DRY — не плодим отдельный cron-демон)
SLOTS_SH="$ENODIA_DIR/slots.sh"                      # реестр доп-выходов (мульти-транспорт Ф2): health слотов ниже
VPNSRV_SH="$ENODIA_DIR/vpn-server.sh"                # «доступ домой» (роутер как VPN-сервер): keepalive несущей awgs0 ниже
NOTIFY_EVENT="$ENODIA_DIR/events.sh"           # событийные письма (throttle по ключу) — для отказа доп-выхода
TAB='	'
NL='
'

# Skip spawning rm when none of the target files exist (common on healthy ticks). The status and the errors are rm's own.
rm_if() {
    _rif_any=0
    for _rif_f in "$@"; do
        if [ -e "$_rif_f" ] || [ -L "$_rif_f" ]; then _rif_any=1; break; fi
    done
    [ "$_rif_any" = 0 ] || rm -f "$@"
}

command -v dl_read_state_word >/dev/null 2>&1 || dl_read_state_word() { DL_STATE_WORD=$(tr -d ' \t\r\n' 2>/dev/null < "$1") || :; }
_wd_rtrim() { dl_read_state_word "$1"; _wrt_v=$DL_STATE_WORD; }

# Field N (1-based) of a tab line without collapsing consecutive tabs -> $_tf_v.
tab_field() {
    _tf_r=$1; _tf_i=$2; _tf_v=
    while [ "$_tf_i" -gt 1 ]; do
        case "$_tf_r" in *"$TAB"*) _tf_r=${_tf_r#*"$TAB"} ;; *) return 0 ;; esac
        _tf_i=$((_tf_i - 1))
    done
    _tf_v=${_tf_r%%"$TAB"*}
}

# Вернуть ТОЛЬКО маркировку (mark-core), без несущей. Используется restore_awg_carrier
# (возврат awg при оживании VPS). Cross/home-переключения транспортов идут через
# transport.sh switch (тот сам кладёт mark-core). Зеркало бывшего split-route.sh, очищенного
# от awg0-несущей. Фолбэк на split-route — для старых роутеров без mark-core.
restore_marking() {
    [ -f "$MARK_CORE" ] && sh "$MARK_CORE" >>"$LOG" 2>&1
}
# Вернуть awg-несущую целиком (mark-core + transport-awg.sh up): default dev awg0 + FORWARD +
# MASQUERADE + туннельный DNS + .transport=awg. Замена split-route.sh для «awg снова активен».
restore_awg_carrier() {
    restore_marking || return 1
    if [ -f "$XT_AWG" ]; then sh "$XT_AWG" up >>"$LOG" 2>&1 || return 1; fi
    carrier_dns_refresh
    off_bail "возврата несущей AmneziaWG"
}

# --- Rule-heal: несущая жива, но правила сплита снесены (fw3/firewall reload) ---
# ГРАБЛЯ [[boot-race-fw3-reload-wipes-rules]]: fw3 reload (изменение в веб-морде Xiaomi,
# /etc/init.d/firewall restart, пересборка на буте ПОСЛЕ heal.sh) флашит ВСЕ iptables. Туннель
# router→VPS цел (handshake/health «ок»), но mangle-MARK + FORWARD ACCEPT + MASQUERADE снесены →
# форвард клиента дропается (fw3 policy FORWARD=DROP) → сплит молча мёртв. Watchdog проверял
# ТОЛЬКО живость несущей, оттого был слеп к этому (heal.sh тоже не спасал — лок 1×/boot).
# Отпечаток (проверен на железе): fw3-reload флашит iptables, но `ip rule`/`ip route table 1000`
# ПЕРЕЖИВАЮТ → default table 1000 всё ещё указывает на несущую (awg0/xtun), а FORWARD ACCEPT для
# неё исчез. Сигнал = FORWARD -o <несущая> ACCEPT отсутствует. mipctld-guard (restore_marking) его
# НЕ маскирует — тот ставит лишь маркировку, FORWARD/MASQUERADE — забота несущей.
# ВЛАДЕЛЕЦ СПИСКА — ОРКЕСТРАТОР (`transport.sh marking`): «везёт ли по марке» спрашивает не
# только сторож, но и тумблер панели, а два списка в двух файлах разъедутся на шестом
# транспорте. Код 2 (старая копия без верба) или нет файла ⇒ прежний вшитый ответ, байт-в-байт.
# zapret — прямой DPI без маркировки, его rule-heal сторожит ОТДЕЛЬНОЙ веткой (jump ENODIA_ZAPRET).
# Cached per transport within a single tick: whether a transport uses fwmark routing is static
# in transport.sh and cannot change during one watchdog tick.
_UM_CACHE=" "
uses_marking() {
    case "$_UM_CACHE" in
        *" $1:0 "*) return 0 ;;
        *" $1:1 "*) return 1 ;;
    esac
    if [ -f "$ENODIA_DIR/transport.sh" ]; then
        sh "$ENODIA_DIR/transport.sh" marking "$1" >/dev/null 2>&1
        case "$?" in
            0) _UM_CACHE="$_UM_CACHE$1:0 "; return 0 ;;
            1) _UM_CACHE="$_UM_CACHE$1:1 "; return 1 ;;
        esac
    fi
    case "$1" in
        awg|xray|hy2|trusttunnel|masque|byedpi) _UM_CACHE="$_UM_CACHE$1:0 "; return 0 ;;
        *) _UM_CACHE="$_UM_CACHE$1:1 "; return 1 ;;
    esac
}
# Устройство несущей = dev у `default` в боевой table 1000. Ставит его ТОЛЬКО плагин несущей,
# поэтому это единственный честный признак «несущая держит маршрут»: пусто = lookup проваливается
# в main = трафик идёт ПРЯМО (ровно это и обещает fail-open, см. switch-vpn.sh safety_off).
# Доп-выходы живут в СВОИХ table 100N и сюда не попадают. Владелец ответа — ip-lib.sh::carrier_iface
# (та же строка спрашивается карточкой адаптеров панели); шим — на случай старой библиотеки.
command -v carrier_iface >/dev/null 2>&1 || carrier_iface() { if command -v slot_map >/dev/null 2>&1; then slot_map "${1:-0}" || return 1; else SM_TABLE=$((1000 + ${1:-0})); fi; ip route show table "$SM_TABLE" 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }
carrier_route_dev() {   # тело — отдельной строкой: стенд failopen-direct вырезает функцию по `^}`
    carrier_iface
}

# Keep the consecutive misses and their baseline together in RAM per carrier.
# Main already waits on its first miss (SUSPECT). Exits sample on healthy probes.
# Even large REDIRECT deltas can be local replies to retries against a dead upstream.
wd_load_defer() {   # transport, exit id (0 main), first or probe status
    slot_map "$2" || return 1
    case "$1" in
        xray|hy2|byedpi) _wld_dev=$SM_TUN ;;
        masque) _wld_dev=$SM_MQ ;;
        trusttunnel) _wld_dev=$SM_TT ;;
        *) return 1 ;;
    esac
    _wld_file=$XSTATE.flow.$2
    case "$3" in
        first) _wld_count=1 ;;
        0) _wld_count=0 ;;
        1)
            [ -s "$_wld_file" ] && read -r _wld_count _wld_old < "$_wld_file" || return 1
            # Consume the sample before recovery can re-raise this very interface.
            # Only a deferred miss below publishes a successor. Miss three must proceed.
            printf '' > "$_wld_file" || return 1
            case "$_wld_count" in 0|1) ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
    _wld_dir=/sys/class/net/$_wld_dev
    if ! { read -r _wld_idx < "$_wld_dir/ifindex" && read -r _wld_rx < "$_wld_dir/statistics/rx_bytes" &&
           read -r _wld_tx < "$_wld_dir/statistics/tx_bytes"; } 2>/dev/null; then
        [ ! -f "$_wld_file" ] || : > "$_wld_file"
        return 1
    fi
    # Forwarded TCP may bypass xtun. Read the accounting owner's generation and raw
    # counters once per tick, without consuming the panel's five-minute baseline.
    _wld_gen=-; _wld_xr=0; _wld_xt=0
    if [ "$1" = xray ] && command -v xrd_requested >/dev/null 2>&1 && xrd_requested &&
        command -v xrd_usage >/dev/null 2>&1; then
        if [ -z "$WD_XRD_SAMPLED" ]; then WD_XRD=$(xrd_usage /dev/null); WD_XRD_SAMPLED=1; fi
        _wld_key=x$2; [ "$2" != 0 ] || _wld_key=x1
        while read -r _wld_row _wld_gen _wld_xr _wld_xt _wld_rest; do
            [ "$_wld_row" != "$_wld_key" ] || break
        done <<EOF
$WD_XRD
EOF
        if [ "$_wld_row" != "$_wld_key" ]; then _wld_gen=-; _wld_xr=0; _wld_xt=0; fi
    fi
    _wld_sample="$1 $_wld_idx ${up:-$(up_secs)} $_wld_rx $_wld_tx $_wld_gen $_wld_xr $_wld_xt"
    if [ "$3" != 1 ]; then
        printf '%s %s\n' "$_wld_count" "$_wld_sample" > "$_wld_file"
        return 1
    fi
    # Strict admission also refuses unknown MemAvailable. Only a measured shortage
    # below its 16 MiB floor is evidence of starvation.
    command -v daemon_ram_room >/dev/null 2>&1 || return 1
    daemon_ram_room 0 strict 16384 && return 1
    [ -n "$_drm" ] || return 1
    [ "$(carrier_iface "$2")" = "$_wld_dev" ] || return 1
    # Byte counters can exceed shell integers. Require 64 KiB in EACH direction
    # on the same path, without mixing TUN retries and REDIRECT replies.
    printf '%s\n' "$_wld_old" "$_wld_sample" | awk '
        NF!=8 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ ||
            $7 !~ /^[0-9]+$/ || $8 !~ /^[0-9]+$/ { exit 1 }
        NR==1 { k=$1; i=$2; t=$3; r=$4; s=$5; g=$6; a=$7; b=$8; next }
        NR==2 && $1==k && $2==i && $3>=t && $3-t<=300 {
            busy=($4-r>=65536 && $5-s>=65536) || ($6!="-" && ("x" $6)==("x" g) && $7-a>=65536 && $8-b>=65536)
        }
        END { exit !busy }' || return 1
    printf '%s %s\n' "$((_wld_count + 1))" "$_wld_sample" > "$_wld_file" || return 1
    log "$1 health ($_wld_dev): перегрузка, не сбой — трафик идёт, проверю на следующем тике"
    return 0
}
# `iptables -C`. ГРАБЛЯ (июль 2026): на стоке iptables 1.6.2 берёт /run/xtables.lock, а стоковые
# демоны Xiaomi (sp_check.sh */5, mobile_accel.sh */3, startscene_crontab.lua ежеминутно, mipctld,
# upnp) дёргают iptables постоянно. Без ожидания вызов при занятом локе не ждёт, а СРАЗУ падает
# кодом 4 — и прежний код («любой ненулевой = правила снесены») по этому коллизионному коду
# запускал полный repair. Само ожидание (`-w 5` там, где сборка его умеет) и ретрай на код 2
# теперь ставит ipt-lib.sh — ЕДИНСТВЕННЫЙ владелец на все 255 мест проекта, эта функция стала его
# частным случаем. Здесь остаётся ровно то, ради чего она заводилась: возвращаем код КАК ЕСТЬ,
# чтобы вызывающий отличил «правила нет» (1) от «проверить не смог» (4/2/…).
ipt_check_t() {   # $1 = таблица, дальше — правило. `-t` ОБЯЗАН стоять ДО `-C`: у `-C` чейн идёт
                  # аргументом опции, и форма `-C -t mangle PREROUTING` разобралась бы как чейн «-t».
    _ipt="$1"; shift
    iptables -t "$_ipt" -C "$@" 2>/dev/null; _iprc=$?
    return "$_iprc"
}
ipt_check() { ipt_check_t filter "$@"; }
# What iptables prints, into WD_ROWS, for one process (ipt-lib.sh: the subshell becomes the program); a failed read — code ≠ 0.
wd_rows() { WD_ROWS=$(_IPT_EXEC=1; iptables "$@" 2>/dev/null); }
WD_CIF=''   # the carrier's device split_rules_wiped has just read: the two checks right after it do not read the table again; a repair forgets it
split_rules_wiped() {
    WD_CIF=''
    # $1 — активный транспорт. true(0) ⇔ ожидаемое правило транспорта пропало И это подтвердил
    # ВТОРОЙ тик подряд. «Не смог проверить»/«нечего проверять» → 1 (иначе ложный repair =
    # conntrack -F каждый тик = дребезг связи). Точность важнее полноты.
    _cif=""
    case "$1" in
        zapret)
            # У zapret НЕТ несущей (десинк идёт прямым путём) ⇒ признака «FORWARD -o dev» не
            # существует, и до 08.2026 этот транспорт был для rule-heal НЕВИДИМ: fw3-reload сносит
            # всю проводку десинка (jump ENODIA_ZAPRET, NFQUEUE в POSTROUTING, анти-петлю), а nfqws
            # остаётся жив ⇒ health «ок», панель показывает «Zapret активен», десинка нет до
            # ребута. Признак: jump на ENODIA_ZAPRET — `rules_add` ставит его БЕЗУСЛОВНО, пока
            # есть .zapret-on (гейт ниже отсекает «zapret ещё/уже не несёт»).
            [ -f "$ENODIA_STATE/.zapret-on" ] || return 1
            _what="mangle PREROUTING -j ENODIA_ZAPRET"
            ipt_check_t mangle PREROUTING -j ENODIA_ZAPRET; _rc=$?
            ;;
        *)
            # Маркирующий транспорт: несущая есть в table 1000, но FORWARD ACCEPT для неё снесён.
            # Пусто/нет default table 1000 → НЕ оцениваем.
            uses_marking "$1" || return 1
            _cif=$(carrier_route_dev); WD_CIF=$_cif
            [ -n "$_cif" ] || return 1
            _what="FORWARD -o $_cif -j ACCEPT"
            ipt_check FORWARD -o "$_cif" -j ACCEPT; _rc=$?
            if [ "$_rc" = 0 ]; then
                _what="FORWARD -i $_cif -j ACCEPT"
                ipt_check FORWARD -i "$_cif" -j ACCEPT; _rc=$?
            fi
            ;;
    esac
    if [ "$_rc" = 0 ]; then rm_if "$WIPE_SEEN" 2>/dev/null; return 1; fi          # правило есть → всё цело
    if [ "$_rc" != 1 ]; then                                                      # 4=лок занят, прочее=сбой вызова
        log "split-check: iptables -C дал код $_rc (лок занят/сбой) — НЕ сужу, жду следующего тика"
        return 1
    fi
    # ВТОРОЙ ТИК ПОДРЯД. Полный repair теперь стоит дорого (conntrack -F = дребезг связи), а
    # одиночный «нет правила» бывает и не от fw3-reload. Первый детект только запоминаем;
    # чиним, если через ~2 мин (WIPE_CONFIRM) правила всё ещё нет. Штамп протух → счёт заново.
    if [ "$(stamp_age "$WIPE_SEEN")" -le "$WIPE_CONFIRM" ]; then
        return 0                                                                  # подтверждено двумя тиками → wiped
    fi
    date +%s > "$WIPE_SEEN"
    # Отпечаток для разбора постфактум: реальный fw3-reload сносит ВСЁ (FORWARD схлопывается до
    # пары строк, MASQUERADE несущей тоже нет), а «пропало одно правило» — совсем другая болезнь.
    if [ -n "$_cif" ]; then
        log "split-check: $_what не найден (строк в FORWARD: $(iptables -S FORWARD 2>/dev/null | wc -l), MASQ несущей: $(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-o $_cif -j MASQUERADE")) — жду подтверждения на следующем тике"
    else
        log "split-check: $_what не найден (правил в mangle PREROUTING: $(iptables -t mangle -S PREROUTING 2>/dev/null | wc -l), NFQUEUE в POSTROUTING: $(iptables -t mangle -S POSTROUTING 2>/dev/null | grep -c -- '--queue-num')) — жду подтверждения на следующем тике"
    fi
    return 1
}
# --- Пропал САМ МАРШРУТ несущей: table 1000 пуста при живой несущей -------------------
# ГРАБЛЯ (замерено на AX3600 14.08.2026): ядро сносит `default dev awg0` ВМЕСТЕ с интерфейсом
# (`ip link set awg0 down` — так делает любой сбой/пересоздание несущей), а `up` маршрут НЕ
# возвращает. Итог: демон жив, handshake свежий, FORWARD -o awg0 ACCEPT на месте — и ВЕСЬ
# маркированный трафик уходит НАПРЯМУЮ (lookup 1000 проваливается в main), а следом умирает DNS
# роутера (upstream доступен только через туннель) ⇒ панель зелёная, «VPN включён», имена не
# резолвятся. split_rules_wiped этот случай не ловит СТРУКТУРНО: устройство несущей он берёт ИЗ
# table 1000 и на пустой таблице честно отвечает «не оцениваю» — там пустота означает намеренный
# fail-open. То есть в NORMAL никто не проверял, что несущая ДЕРЖИТ маршрут.
# ЧЕМ ОТЛИЧАЕМ ДЕФЕКТ ОТ НАМЕРЕННОГО ПРЯМОГО РЕЖИМА — ПО СЕТИ, а не по строке в файле (тот же
# принцип, что у ensure_direct_mode): и глобальное выключение (vpn-toggle off), и safety_off
# снимают САМО правило `ip rule fwmark 0x1 table 1000` — маркированному трафику некуда
# проваливаться, блэкхола нет, судить не о чем. Правило на месте + таблица пуста = дефект.
carrier_route_ready() {
    case "$1" in awg) carrier_route_matches awg0 ;; masque) carrier_route_matches mq0 ;; trusttunnel) carrier_route_matches tt0 ;; xray|hy2|byedpi) carrier_route_matches xtun ;; *) return 1 ;; esac
}
carrier_client_routing() {
    ! uses_marking "$1" || { carrier_route_ready "$1" && carrier_rule_present; }
}
carrier_route_lost() {
    uses_marking "$1" || return 1                  # zapret несущей не держит — сторожить нечего
    # ПОВОД ИСЧЕЗ — СЧЁТ ПОДТВЕРЖДЕНИЙ СБРАСЫВАЕМ (симметрично split_rules_wiped, где это делает
    # ветка «правило есть»). Иначе отметка живёт WIPE_CONFIRM секунд после САМОСТОЯТЕЛЬНОГО
    # выздоровления (маршрут вернул heal/плагин/ручной repair), и СЛЕДУЮЩИЙ штатный однотиковый
    # провал — то самое окно «ip rule уже есть, маршрут ещё нет» — сработает СРАЗУ, без второго
    # тика: глобальный `conntrack -F` всему дому ровно там, где подтверждение и заводилось.
    if [ -n "${WD_CIF:-$(carrier_route_dev)}" ]; then rm_if "$ROUTELOST_SEEN" 2>/dev/null; return 1; fi
    carrier_rule_present || { rm_if "$ROUTELOST_SEEN" 2>/dev/null; return 1; }   # VPN выключен/safety_off — прямой режим НАСТОЯЩИЙ
    # ВТОРОЙ ТИК ПОДРЯД — как у split_rules_wiped: repair стоит conntrack -F (дребезг связи), а
    # окно «правило уже есть, маршрут ещё нет» бывает штатно (mark-core кладёт ip rule ДО того,
    # как плагин поставит default). Смену транспорта тик и так пропускает по SWITCH_LOCK.
    if [ "$(stamp_age "$ROUTELOST_SEEN")" -le "$WIPE_CONFIRM" ]; then return 0; fi
    date +%s > "$ROUTELOST_SEEN"
    log "route-check: table 1000 ПУСТА при живой несущей ($1) и целом ip rule — жду подтверждения на следующем тике"
    return 1
}
# ЗЕРКАЛО carrier_route_lost: маршрут несущей НА МЕСТЕ, а `ip rule fwmark 0x1 → 1000` пропал.
# ЗАМЕРЕНО на живом AX3600 03.09.2026 сценарием FAILOPEN→NORMAL: safety_off снимает И маршрут, И
# правило; выздоровление возвращает МАРШРУТ (его кладёт плагин несущей), а правило кладёт
# mark-core — и в этом пути его не зовёт НИКТО. Итог: пакеты метятся, table 1000 полна, а метке
# некуда вести ⇒ весь «VPN-трафик» идёт мимо туннеля при NORMAL/HEALTHY и зелёной панели, то есть
# УТЕЧКА при зелёном статусе. Соседи это состояние не видят СТРУКТУРНО: split_rules_wiped смотрит
# FORWARD, а carrier_route_lost на пустом ip rule СПЕЦИАЛЬНО молчит (там это признак честного
# прямого режима — но там и table 1000 ПУСТА, здесь она полна: болезни разные).
carrier_rule_lost() {
    uses_marking "$1" || return 1                  # zapret метку не ставит — сторожить нечего
    # Маршрута нет ⇒ либо честный прямой режим, либо болезнь соседа (carrier_route_lost). Не наш повод.
    [ -n "${WD_CIF:-$(carrier_route_dev)}" ] || { rm_if "$RULELOST_SEEN" 2>/dev/null; return 1; }
    if carrier_rule_present; then rm_if "$RULELOST_SEEN" 2>/dev/null; return 1; fi
    # ВТОРОЙ ТИК ПОДРЯД — по той же причине, что у обоих соседей: repair кончается conntrack -F,
    # то есть дребезгом связи всему дому, и платить им за одиночный мигающий детект нельзя.
    if [ "$(stamp_age "$RULELOST_SEEN")" -le "$WIPE_CONFIRM" ]; then return 0; fi
    date +%s > "$RULELOST_SEEN"
    log "rule-check: несущая ($1) держит маршрут, а ip rule fwmark→1000 пропал — жду подтверждения на следующем тике"
    return 1
}
# Полный repair (vpn-toggle): mark-core + несущая + FORWARD/MASQUERADE + DNS + apply-bypass +
# conntrack -F. Идемпотентен и транспорт-aware (vpn-toggle сам читает .transport). Письмо —
# throttl'ом (RULEHEAL_NOTIFY сек), чтобы патологический цикл «repair не помог» не спамил.
# Поводов ТРИ (снесены правила / пропал маршрут несущей / пропало ip rule при живом маршруте),
# действие и троттл — ОДНИ: второй копии `repair` + письма не заводим, иначе они разъедутся по
# условиям отправки.
do_rule_repair() {   # $1=строка в лог  $2=тема письма  $3=тело письма
    log "$1"
    WD_CIF=''
    rm -f "$WIPE_SEEN" "$ROUTELOST_SEEN" "$RULELOST_SEEN" 2>/dev/null   # счёт подтверждений — заново: следующий детект снова начнётся с первого тика
    [ -f "$VPN_TOGGLE" ] && sh "$VPN_TOGGLE" repair --defer-replay >>"$LOG" 2>&1
    _repair_rc=$?
    if [ "$_repair_rc" != 0 ]; then
        log "rule-heal: vpn-toggle.sh repair failed (rc=$_repair_rc)"
        return "$_repair_rc"
    fi
    if [ "$(stamp_age "$RULEHEAL_STAMP")" -ge "$RULEHEAL_NOTIFY" ]; then
        date +%s > "$RULEHEAL_STAMP"
        # Троттл тут СВОЙ (RULEHEAL_STAMP выше), поэтому окно обёртки 0: второго троттла не надо,
        # а журнал панели нужен — «роутер сам восстановил правила» человек должен увидеть в истории.
        notify_ev "rule-heal" 0 "$2" "$3"
    fi
}
heal_split_rules() {
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        do_rule_repair "rule-heal: несущая ($1) жива, но FORWARD/сплит снесён (fw3-reload?) → vpn-toggle.sh repair" \
            "BE7000: VPN rules restored (firewall reset)" \
"Looks like the router firewall reloaded (a change in the Xiaomi web UI or a firewall
restart) and wiped the VPN routing rules, while the tunnel itself stayed up.
The watchdog noticed the carrier FORWARD rule was gone and replayed the rules (vpn-toggle repair):
marking, FORWARD/MASQUERADE and DNS-through-tunnel are back — split tunneling works again."
        return
    fi
    do_rule_repair "rule-heal: несущая ($1) жива, но FORWARD/сплит снесён (fw3-reload?) → vpn-toggle.sh repair" \
        "BE7000: восстановил правила VPN (сброс firewall)" \
"Похоже, firewall роутера перезагрузился (изменение в веб-панели Xiaomi или перезапуск
фаервола) и снёс правила маршрутизации VPN, хотя сам туннель остался жив.
Watchdog заметил пропажу FORWARD-правила несущей и переиграл правила (vpn-toggle repair):
маркировка, FORWARD/MASQUERADE и DNS-через-туннель восстановлены — сплит-туннель снова работает."
}
# ПРАВИЛА НЕ ПРО VPN, КОГДА VPN ВЫКЛЮЧЕН (или транспорта нет вовсе). Три rule-heal'а выше судят по НЕСУЩЕЙ, а в этом состоянии её
# нет — и чужой reload (вебморда Xiaomi, перезапуск фаервола) сносил блокировки по адресам, гео-«Блок», запрет IPv6 и «доступ
# домой» до ребута, при включённых тумблерах (хвост 10 ревью dev233). Ответ «обязано стоять, а нет» — у ВЛАДЕЛЬЦЕВ, верб `wired`
# (0 — стоит или ставить нечего, 3 — снесено, иное — «не знаю»; единицу отдаёт любой общий отказ скрипта — старая копия без
# верба, нет библиотеки, — и по ней сторож чинил бы по кругу): своей копии их гейтов тут нет, иначе вопрос и починка
# разъедутся. Чиним ТЕМ ЖЕ `repair` (с флагом он возвращает ровно эти правила, VPN не трогая) и ВТОРЫМ тиком подряд — как сплит:
# починка кончается сбросом соединений, а одиночное «нет» бывает и от пересборки цепочки владельцем.
nonvpn_q() {   # $1 — скрипт, $2 — что это для человека, дальше — верб с аргументами
    _nvf=$1; _nvl=$2; shift 2
    [ -f "$ENODIA_DIR/$_nvf" ] || return 0
    sh "$ENODIA_DIR/$_nvf" "$@" >/dev/null 2>&1
    [ "$?" = 3 ] && _nvw="${_nvw:+$_nvw, }$_nvl"
    return 0
}
nonvpn_rules_sweep() {
    _nvw=
    [ ! -f "$ENODIA_DIR/geo.sh" ] || nonvpn_q lists-update.sh "блокировки по спискам" wired ipblock
    nonvpn_q geo.sh "гео-«Блок»" wired
    nonvpn_q net-tune.sh "запрет IPv6" wired
    nonvpn_q vpn-server.sh "«доступ домой»" wired
    if [ -z "$_nvw" ]; then rm_if "$NONVPN_SEEN" "$NONVPN_TRIED" "$NONVPN_TRIED.what" 2>/dev/null; return 0; fi
    # Первое «нет» — ОТМЕТКОЙ ВРЕМЕНИ, как у соседних *_SEEN: «второй тик подряд» — это WIPE_CONFIRM секунд, а не «когда-нибудь».
    # Бессрочная отметка доживала бы до следующего выключения VPN (дни), и разовое «нет» в окне пересборки цепочки владельцем
    # чинилось бы сразу, одним тиком — со сбросом соединений и письмом про сброс firewall, которого не было.
    if [ ! -f "$NONVPN_SEEN" ] || [ "$(stamp_age "$NONVPN_SEEN")" -gt "$WIPE_CONFIRM" ]; then
        date +%s > "$NONVPN_SEEN"
        log "nonvpn-check: в ядре нет ($_nvw) — жду подтверждения следующим тиком"
        return 0
    fi
    rm -f "$NONVPN_SEEN" 2>/dev/null
    # ПОЧИНКА НЕ ПОМОГЛА — НЕ ПО КРУГУ. Владелец может честно говорить «обязано стоять», а поставить не выходит (модуля ядра нет,
    # утилита отказывает) — и тогда каждые два тика шли бы починка, сброс соединений и строка в лог. То же самое после починки —
    # повтор не раньше NONVPN_RETRY; другое (снесли ещё что-то) — сразу.
    if [ -f "$NONVPN_TRIED" ] && [ "$(cat "$NONVPN_TRIED.what" 2>/dev/null)" = "$_nvw" ] \
       && [ "$(stamp_age "$NONVPN_TRIED")" -lt "$NONVPN_RETRY" ]; then
        log "nonvpn-check: после починки снова нет ($_nvw) — повтор не раньше чем через ${NONVPN_RETRY} с"
        return 0
    fi
    date +%s > "$NONVPN_TRIED" 2>/dev/null; printf '%s\n' "$_nvw" > "$NONVPN_TRIED.what" 2>/dev/null
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        do_rule_repair "rule-heal: VPN выключен или не настроен, а снесено: $_nvw (fw3-reload?) → vpn-toggle.sh repair" \
            "BE7000: blocking and access rules restored (firewall reset)" \
"Looks like the router firewall reloaded (a change in the Xiaomi web UI or a firewall restart) and wiped
rules that live even with the VPN off: address blocking, the IPv6 block or home access.
The watchdog noticed and put them back (vpn-toggle repair). The VPN stays off."
        return 0
    fi
    do_rule_repair "rule-heal: VPN выключен или не настроен, а снесено: $_nvw (fw3-reload?) → vpn-toggle.sh repair" \
        "BE7000: восстановил блокировки и доступ (сброс firewall)" \
"Похоже, firewall роутера перезагрузился (изменение в веб-панели Xiaomi или перезапуск фаервола) и снёс
правила, которые живут и при выключенном VPN: $_nvw.
Watchdog заметил это и вернул их (vpn-toggle repair). VPN остаётся выключенным."
}
heal_carrier_route() {
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        do_rule_repair "route-heal: несущая ($1) жива, но default из table 1000 пропал → vpn-toggle.sh repair" \
            "BE7000: VPN route restored" \
"The tunnel stayed up (the server answers), but the route into it disappeared from the VPN
routing table — all traffic that should go through the VPN went direct, and site names stopped
resolving. The watchdog noticed and replayed the rules (vpn-toggle repair): the route through the
tunnel and DNS are restored."
        return
    fi
    do_rule_repair "route-heal: несущая ($1) жива, но default из table 1000 пропал → vpn-toggle.sh repair" \
        "BE7000: восстановил маршрут VPN" \
"Туннель остался жив (сервер отвечает), но из таблицы маршрутизации VPN пропал сам маршрут в
него — весь трафик, который должен идти через VPN, уходил напрямую, а имена сайтов переставали
резолвиться. Watchdog заметил это и переиграл правила (vpn-toggle repair): маршрут через туннель
и DNS восстановлены."
}
heal_carrier_rule() {
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        do_rule_repair "rule-heal: несущая ($1) держит маршрут, но ip rule fwmark→1000 пропал → vpn-toggle.sh repair" \
            "BE7000: VPN routing rule restored" \
"The tunnel is up and the route into it is in place, but the rule that sends marked traffic into
the VPN routing table was missing — so everything that should have gone through the VPN was going
direct, while the router still reported the VPN as working. The watchdog replayed the rules
(vpn-toggle repair): split tunneling works again."
        return
    fi
    do_rule_repair "rule-heal: несущая ($1) держит маршрут, но ip rule fwmark→1000 пропал → vpn-toggle.sh repair" \
        "BE7000: восстановил правило маршрутизации VPN" \
"Туннель поднят, маршрут в него на месте, но пропало правило, которое отправляет помеченный
трафик в таблицу маршрутизации VPN. Из-за этого всё, что должно идти через VPN, шло напрямую —
а роутер по-прежнему показывал, что VPN работает. Watchdog заметил расхождение и переиграл
правила (vpn-toggle repair): раздельное туннелирование снова работает."
}

# --- health ДОП-ВЫХОДОВ (слотов мульти-транспорта, Ф2) --------------------------------
# Основной транспорт сторожит весь цикл ниже (failover-лестница). Доп-выходы (slots.sh) — своя
# ЛЁГКАЯ проба БЕЗ авто-перебора серверов слота (v1, дизайн §«Отказ слота»): дохлую несущую слота
# гасим → table 100N пустеет → mark-core уводит трафик слота по его fallback-политике (main|direct),
# а не блэкхолит в мёртвый туннель. Сторожим awg-слоты (дохлую несущую гасим → fallback) и
# byedpi-слоты (Ф1c: ciadpi/hev самовыключаются → ПЕРЕПОДНИМАЕМ на месте idem-slot-up, иначе гасим)
# и xray/hy2-слоты (Ф3: здоровье спрашиваем у плагина вербом slot-health — там egress-проба).
# zapret-слоту сторож не нужен (несущей нет, десинк на прямом пути).
# Событие на слот — throttl'ом (не спамим).
slot_hs_age() {   # $1 = iface (awgN) -> возраст handshake в сек (999999 = нет)
    [ -n "$WG" ] || { echo 999999; return; }
    _hs_out=$($WG show "$1" latest-handshakes 2>/dev/null)
    _hs=
    read -r _ _hs _ <<EOF
$_hs_out
EOF
    age_since "$_hs"          # не «now - hs»: скачок часов иначе хоронит живой выход (clock-lib.sh)
}
# A CARRIER WITHOUT A HANDSHAKE THAT IS SECONDS OLD IS NOT «DEAD» — IT HAS NOT BEEN ASKED YET (BE7000, the walk of 12.10.2026).
# The panel raised exit №5, the tick came seconds later and read «мёртв (handshake 999999с)»: the carrier was taken down, the
# return backoff armed and «сервер не отвечает» mailed — before the raise's own wait for the first handshake had ended. «No
# handshake» on a fresh interface says how long the daemon has lived, not what the server did: WireGuard repeats a lost
# initiation every 5 s, and on a path that loses the first packets the answer came at the 14th second (the same evening, a server
# that then worked). So a carrier with NO handshake whose daemon is younger than SLOT_YOUNG is left to the next tick — by then
# it has asked for two minutes. The age is the plugin's fact (`slot-age`: the daemon's start in /proc), not a mark of ours: an
# answer that is not a number (no daemon, an older plugin without the verb) — the carrier is judged as before.
# The cost is bounded: a dead server behind a carrier raised less than SLOT_YOUNG before a tick keeps the exit's traffic in that
# carrier for one tick more — only then (a tick that comes later judges it as before).
SLOT_YOUNG=${SLOT_YOUNG:-30}
SLOT_AGE=""
slot_young() {   # $1 = id → 0 when the daemon of its carrier is younger than SLOT_YOUNG ; its age → SLOT_AGE
    SLOT_AGE=$(sh "$TRANSPORT_SH" slot-age "$1" 2>/dev/null | head -n 1 | tr -d ' \t\r')
    case "$SLOT_AGE" in ''|*[!0-9]*) SLOT_AGE=""; return 1 ;; esac
    [ "$SLOT_AGE" -lt "$SLOT_YOUNG" ]
}
# ROADS («дорога к серверу», road.sh): a carrier whose packets to its server ride another exit. While that road is down, the
# rider's silence says nothing about its server — no reup, no failover, no probe of the server, no «server is dead» mail; the
# road is an exit like any other and the slot sweep heals it. Cache the selected riders and their routes for the tick; a failed
# raise invalidates both the map and the road's probe. A cold carrier has a selection even without an endpoint publication.
ROADS_LOADED=0; ROADS=""; ROAD_STALE=""
ROAD_FO=/tmp/enodia-road-failopen   # прямой режим поставлен из-за ЛЕЖАЩЕЙ ДОРОГИ (не сервера): ожила — переподъём, а не перебор
road_of() {   # main | exit id → road id, selected rider key, whether the peer is stale
    _rof=""; _rof_key=""; _rof_stale=0
    if [ "$ROADS_LOADED" = 0 ]; then
        ROADS_LOADED=1
        ROADS=""
        [ -f "$ENODIA_DIR/road.sh" ] && [ -s "$ENODIA_STATE/.cfg-via" ] && ROADS=$(sh "$ENODIA_DIR/road.sh" carriers watchdog 2>/dev/null)
        ROAD_STALE=" $(printf '%s\n' "$ROADS" | awk -F"$TAB" '$4==1 && !seen[$2]++ { printf "%s ",$2 }')"
    fi
    [ -n "$ROADS" ] || return 0
    case "$1" in main) _rok=main ;; *) _rok="s$1" ;; esac
    IFS="$TAB" read -r _rof _rof_key _rof_stale <<EOF
$(printf '%s\n' "$ROADS" | awk -F"$TAB" -v c="$_rok" '$1==c { sub(/^[^\t]*\t/, ""); print; exit }')
EOF
    return 0
}
# A YOUNG HANDSHAKE IS NOT A ROAD THAT CARRIES. The rider and the road renew their handshakes each on its own clock (about every two
# minutes), so when the road goes silent the rider's handshake may turn HS_DEAD up to two minutes BEFORE the road's — and a tick that
# lands in that window read «the road is fine» and blamed the server: reup, then the reserves' ladder off a sound server (for an
# exit: «the server does not answer» and the return backoff). With `probe` the road is also asked by the RESULT — a request through
# its interface, two nodes (ip-lib.sh::probe_ext_ip): nothing came back — it does not carry. Only a caller whose rider is ALREADY
# silent asks for it: a healthy rider costs no request.
ROAD_PROBE_T=${ROAD_PROBE_T:-6}   # s per node: a live road answers in well under a second
# …AND THOSE TWO NODES ARE ONE OPERATOR. A road whose far network does not reach Cloudflare's addresses (or Cloudflare itself is
# down) read «carries nothing» while it carried: the rider's dead server was then never judged — direct mode for good, no
# reserves' ladder, the road's exit restarted every tick (review s.123, round 3). Before the verdict two OTHER operators are asked
# by address, and ANY HTTP answer through the road is a road that carries. Measured on BE7000 11.10.2026 through a VPS exit and a
# WARP exit: 8.8.8.8 → 302, 9.9.9.9 → 404, 0.2–0.5 s. Asked only after Cloudflare kept silent: a live road costs one request.
ROAD_PROBE_ALT=${IP_PROBE_ALT_URLS:-"https://8.8.8.8/ https://9.9.9.9/"}
road_carries_alt() {   # $1 = interface → 0 when another operator answered through it
    for _rau in $ROAD_PROBE_ALT; do
        _rac=$(curl -s -k --interface "$1" --max-time "$ROAD_PROBE_T" -o /dev/null -w '%{http_code}' "$_rau" 2>/dev/null)
        case "$_rac" in ''|000) ;; *) return 0 ;; esac
    done
    return 1
}
# The requests themselves → 0 when NOTHING came back through the road.
road_silent() {   # $1 = the road exit's id
    [ -n "$(probe_ext_ip "--interface awg$1" "$ROAD_PROBE_T" "" 2)" ] && return 1
    road_carries_alt "awg$1" && return 1
    return 0
}
# ONE ASKING PER ROAD PER TICK (`ROAD_PV`: « <id>:c » carries, « <id>:s » silent): a silent road costs four requests of
# ROAD_PROBE_T each, and five riders of one road asked it twenty times in one tick (review s.123, round 4).
# …and a road found SILENT is marked for its own line of the sweep (`ROAD_SILENT.<id>`): by its handshake that exit is healthy,
# so nothing ever said a word about it — the riders' mails promised «the router brings the road back up» about an exit the
# sweep had no reason to touch.
ROAD_PV=" "
ROAD_SILENT=/tmp/enodia-road-silent
road_down() {   # exit id, [probe]; 0 down, 1 carrying, 2 deferred
    slot_map "$1" || return 0
    if [ -e "/sys/class/net/$SM_MQ" ]; then
        case "$ROAD_PV" in *" $1:c "*) return 1 ;; *" $1:s "*) return 0 ;; esac
        _mq_v=slot-running; [ "$2" != probe ] || _mq_v=slot-health
        sh "$ENODIA_DIR/transport-masque.sh" "$_mq_v" "$1" WARP-MASQUE >/dev/null 2>&1
        case "$?" in
            0) [ "$2" != probe ] || ROAD_PV="$ROAD_PV$1:c "; return 1 ;;
            4) return 2 ;;
            *) ROAD_PV="$ROAD_PV$1:s "; return 0 ;;
        esac
    fi
    ip link show "$SM_AWG" >/dev/null 2>&1 || return 0
    [ "$(slot_hs_age "$SM_AWG")" -ge "$HS_DEAD" ] && return 0
    [ "$2" = probe ] || return 1
    case "$ROAD_PV" in *" $1:c "*) return 1 ;; *" $1:s "*) return 0 ;; esac
    if road_silent "$1"; then ROAD_PV="$ROAD_PV$1:s "; : > "$ROAD_SILENT.$1"; return 0; fi
    ROAD_PV="$ROAD_PV$1:c "
    return 1
}
rider_road_gate() {   # rider tag, link|probe, [fresh]; true when failure belongs to its road
    [ "$3" != fresh ] || ROADS_LOADED=0
    road_of "$1"
    [ -n "$_rof" ] || return 1
    if [ "$1" != main ]; then
        case "$ROAD_YOUNG" in *" $_rof "*) return 2 ;; esac
    fi
    if [ "$3" = fresh ]; then
        for _rpg in c s; do
            _rpt=" $_rof:$_rpg "
            case "$ROAD_PV" in *"$_rpt"*) ROAD_PV="${ROAD_PV%%"$_rpt"*} ${ROAD_PV#*"$_rpt"}" ;; esac
        done
    fi
    [ "$_rof_stale" = 1 ] || road_down "$_rof" "$2"
}
main_road_gate() {
    rider_road_gate main "$@"
    case "$?" in 0) return 0 ;; 2) finish ;; *) return 1 ;; esac
}
main_road_episode() {
    _wrfo=0; _road_episode=""
    [ -z "$_rof" ] || _road_episode="$_rof ${_rof_key:-$TRANSPORT}"
    [ -f "$ROAD_FO" ] || return 0
    if [ -n "$_road_episode" ] && [ "$(cat "$ROAD_FO" 2>/dev/null)" = "$_road_episode" ]; then _wrfo=1
    else rm -f "$ROAD_FO"; fi
}
alt_road_failed() {
    _wroad=$_rof; main_road_episode
    off_bail "проверки дороги $TRANSPORT"
    if [ "$_wrfo" = 1 ]; then ensure_direct_mode "$TRANSPORT"; return; fi
    wd_switch_take "снятие $TRANSPORT при отказе дороги"
    ensure_direct_mode "$TRANSPORT" force || { wd_switch_drop; return 1; }
    off_bail "снятия $TRANSPORT при отказе дороги"
    echo FAILOPEN > "$STATE"; echo FAILED > "$XSTATE"
    printf '%s\n' "$_road_episode" > "$ROAD_FO"
    wd_switch_drop; ks_emit
    log "$TLABEL: не отвечает дорога через выход №$_wroad → ${KS_MODE_RU:-прямой режим}, без смены сервера"
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        failopen_mail "BE7000: the road to the VPN server is down, ${KS_MODE_EN:-direct mode}" \
            "$TLABEL uses exit #$_wroad to reach its server. ${KS_EN:-The router switched to direct mode and will retry the same server when the exit works again.}"
    else
        failopen_mail "BE7000: дорога к серверу VPN не отвечает, ${KS_MODE_RU:-прямой режим}" \
            "$TLABEL едет через выход №$_wroad. ${KS_RU:-Роутер перешёл в прямой режим и вернёт тот же сервер, когда выход заработает.}"
    fi
}
# A SILENT WARP ROAD: THE ROUTER RE-PICKS ITS PORT ITSELF. «Handshake passes, data is cut» is how an ISP cuts WARP on a port — and
# the cure is known: another port («Подобрать порт заново», warp.sh repick — the ports are tried under a throwaway registration,
# the live exit is not touched; a port that passes is written into the config and the exits on it are restarted). Until s.126
# the mail only pointed at that button. Now the watchdog presses it: at once when the road is found silent, then every
# ROAD_REPICK_GAP while it stays silent (each attempt registers a throwaway device at Cloudflare and takes up to a minute — not
# a thing for every tick). The work runs in warp.sh's own background job: the tick does not wait for it, the next ticks see the
# result — the road carries (the episode is closed, the riders follow) or it does not.
# ONLY WARP: which config is WARP, warp.sh says (`list`); no warp.sh, another server — the mail's old words, nothing is started.
# THE MARK is the UPTIME (up_age) of the last attempt that STARTED, in /tmp, and it OUTLIVES the silence (it goes with the exit
# or a reboot). Two pauses hang on it. Inside one silence — ROAD_REPICK_GAP. A NEW silence starts with an attempt of its own, but
# not sooner than ROAD_REPICK_FLOOR after the last one: the mark of a closed silence is tagged `past` (road_repick_close), and
# such a mark holds the short pause. The other tags are the last pick's outcome, read once (road_repick): `err` — cut short by
# something passing (the short pause, then ONE early repeat, marked `retry`), `made` — an answer (the long pause). Until review s.127 the mark was deleted when the road carried again — a road that flaps
# (carries a minute, silent again) got a throwaway registration at Cloudflare, a restart of the exit and a pair of mails on
# EVERY flap; and it was NOT deleted when the episode closed through the return probe (handshake died, the exit was taken down
# and came back) — the next silence then waited out six hours of somebody else's pause under a mail that said «уже подбирает».
ROAD_REPICK=/tmp/enodia-road-repick
ROAD_REPICK_GAP=${ROAD_REPICK_GAP:-21600}   # s between two attempts while the road stays silent (6 h); 0 — the watchdog never re-picks
ROAD_REPICK_FLOOR=${ROAD_REPICK_FLOOR:-1800} # s between ANY two attempts, across silences (30 min)
# The floor is a NUMBER and never longer than the gap — here, once: the mail prints both in arithmetic, and a word there would
# end the tick in the middle of an episode (the gap's own garbage switches the re-pick off, see road_repick).
case "$ROAD_REPICK_FLOOR" in ''|*[!0-9]*) ROAD_REPICK_FLOOR=1800 ;; esac
case "$ROAD_REPICK_GAP" in ''|*[!0-9]*) ;; *) if [ "$ROAD_REPICK_FLOOR" -gt "$ROAD_REPICK_GAP" ]; then ROAD_REPICK_FLOOR=$ROAD_REPICK_GAP; fi ;; esac
# What road_repick said of the exit it was last asked about — the mail's words depend on it: 0 — not WARP (or the knob is 0),
# 1 — a re-pick STARTED now, 2 — WARP, but nothing started now (the last attempt is too fresh, or the verb refused).
ROAD_WARP=0
road_repick() {   # $1 = the road exit's id ; $2 = its config → 0 when a re-pick was started now
    ROAD_WARP=0
    [ -f "$ENODIA_DIR/warp.sh" ] || return 1
    sh "$ENODIA_DIR/warp.sh" list 2>/dev/null | cut -f1 | grep -xF -- "$2" >/dev/null || return 1
    case "$ROAD_REPICK_GAP" in ''|0|*[!0-9]*) return 1 ;; esac
    ROAD_WARP=2
    slot_boot_window && return 1
    _rrw=$(cat "$ROAD_REPICK.$1" 2>/dev/null)
    _rrm=$(printf '%s' "$_rrw" | tr -cd '0-9')
    case "$_rrw" in
        *past*|*err*) _rrg=$ROAD_REPICK_FLOOR ;;
        *made*) _rrg=$ROAD_REPICK_GAP ;;
        *)  _rrg=$ROAD_REPICK_GAP
            # THE LAST PICK ENDED IN A REFUSAL — the job's own last word, read ONCE: the mark is tagged, the words go to the log.
            # Two kinds, and warp.sh says which (`soon`). A pick that something passing CUT SHORT (another config probe held the
            # lock, the job was killed) was not made — it is repeated after the short pause: tag `err`. Every other refusal is
            # an ANSWER («the ISP cuts WARP on every port», no room to write the config) that half an hour would not change —
            # the long pause stands: tag `made`. Until s.127's walk nobody read the outcome at all (a job that could not
            # register failed in a minute, and the exit stayed silent for six hours); then EVERY refusal took the short pause —
            # and on an ISP that cuts WARP on every port, its steady state, the exit went down for the pick every half an hour
            # for ever, each time with flushes of the whole home's connections (review s.128).
            # …AND A «PASSING» REFUSAL THAT CAME TWICE IN A ROW IS AN ANSWER TOO (review s.128, round 3). The attempt made after
            # an `err` carries `retry` in its mark (below); cut short again — the cause does not pass: a WARP config with an
            # IPv6 Endpoint runs as an exit, and its probe refuses with «the interface did not come up» every single time. With
            # the short pause for each, that exit went down and up every half an hour for ever — the same loop by another door.
            # One early repeat, then the long pause.
            if [ -n "$_rrm" ] && road_pick_failed "$2"; then
                _rrt=0; case "$_rrw" in *retry*) _rrt=1 ;; esac
                if [ "$ROAD_PICK_SOON" = 1 ] && [ "$_rrt" = 0 ]; then
                    _rrw="$_rrm err"; echo "$_rrw" > "$ROAD_REPICK.$1" 2>/dev/null
                    _rrg=$ROAD_REPICK_FLOOR
                    log "slot-health: подбор порта для «$2» прервался ($ROAD_PICK_MSG) — повторю не раньше чем через $((ROAD_REPICK_FLOOR / 60)) мин после прошлого"
                elif [ "$ROAD_PICK_SOON" = 1 ]; then
                    _rrw="$_rrm made"; echo "$_rrw" > "$ROAD_REPICK.$1" 2>/dev/null
                    log "slot-health: подбор порта для «$2» прервался второй раз подряд ($ROAD_PICK_MSG) — помеха не проходит; следующий через $((ROAD_REPICK_GAP / 60)) мин после прошлого, пока выход молчит"
                else
                    _rrw="$_rrm made"; echo "$_rrw" > "$ROAD_REPICK.$1" 2>/dev/null
                    log "slot-health: подбор порта для «$2» не удался ($ROAD_PICK_MSG) — следующий через $((ROAD_REPICK_GAP / 60)) мин после прошлого, пока выход молчит"
                fi
            fi ;;
    esac
    if [ -n "$_rrm" ] && [ "$(up_age "$_rrm")" -lt "$_rrg" ]; then return 1; fi
    log "slot-health: выход №$1 ($2) — WARP: рукопожатие есть, данные не идут → подбираю порт заново его же ключом (warp.sh repick own: выход на время подбора снят; пока молчит — повтор не чаще раза в $((ROAD_REPICK_GAP / 60)) мин)"
    # WITH THE CONFIG'S OWN KEY (`own`): the throwaway registration of the panel's button needs Cloudflare's API, and from an ISP
    # that filters WARP the API answers only through a tunnel — which is exactly what a silent road has taken away (warp.sh,
    # cmd_run_repick_own). The exit carries nothing, so the job may take it down for the pick.
    # the mark — only of an attempt that STARTED: a refusal (another WARP job runs, the verb's own words are a line above) must
    # neither cost six hours nor wipe the pause the last real attempt holds; the next tick asks again
    if sh "$ENODIA_DIR/warp.sh" repick "$2" own >>"$LOG" 2>&1; then
        # the repeat after a pick that was cut short says so: cut short again, it is not repeated early a second time
        case "$_rrw" in *err*) echo "$(up_secs) retry" ;; *) up_secs ;; esac > "$ROAD_REPICK.$1" 2>/dev/null
        ROAD_WARP=1
        return 0
    fi
    log "slot-health: подбор порта для «$2» не начат — попробую следующим тиком"
    return 1
}
# Did the last WARP job on config $1 end as a failed re-pick → 0, its words in ROAD_PICK_MSG; ROAD_PICK_SOON=1 — the job itself
# calls the refusal a passing one (`"soon":true`). The owner's answer (warp.sh status).
ROAD_PICK_MSG=""; ROAD_PICK_SOON=0
road_pick_failed() {
    ROAD_PICK_SOON=0
    _rpf=$(sh "$ENODIA_DIR/warp.sh" status 2>/dev/null)
    case "$_rpf" in *'"state":"error"'*) ;; *) return 1 ;; esac
    case "$_rpf" in *'"op":"repick"'*) ;; *) return 1 ;; esac
    case "$_rpf" in *"\"name\":\"$1\""*) ;; *) return 1 ;; esac
    case "$_rpf" in *'"soon":true'*) ROAD_PICK_SOON=1 ;; esac
    ROAD_PICK_MSG=$(printf '%s' "$_rpf" | sed -n 's/.*"msg":"\([^"]*\)".*/\1/p' | head -n 1)
    return 0
}
# A WARP JOB IS WORKING ON A CONFIG (WARP_JOB — its name, asked once per sweep): the own-key re-pick takes that config's exits
# DOWN on purpose, a re-get restarts them. No verdict and no return probe for them now — the probe would raise a second session
# on the key under the job's hands. The job raises the exits itself; killed in the middle, it is gone by the next tick, and the
# usual branches take over.
WARP_JOB=""
# The silence of exit $1 is over (it carries again, or its episode closed through the return probe): its mark stays as the last
# attempt of a PAST silence — the next one may try at once, but not sooner than ROAD_REPICK_FLOOR after it.
road_repick_close() {
    _rcm=$(cat "$ROAD_REPICK.$1" 2>/dev/null | tr -cd '0-9')
    [ -n "$_rcm" ] || return 0
    echo "$_rcm past" > "$ROAD_REPICK.$1" 2>/dev/null
    return 0
}
# The road's exit shakes hands and carries nothing — its own episode (declared once) and the re-pick. The exit is NOT taken down
# (see slot_fail_event `silent`).
road_silent_own() {   # $1 = id ; $2 = cfg ; $3 = fallback ; $4 = transport ; $5 = what the log says about who found it
    [ -f "$SLOT_DOWN.$1" ] || log "slot-health: awg-выход №$1 ($2): $5 — перезапуск тут не лечит (то же рукопожатие, тот же обрыв)"
    road_repick "$1" "$2"
    slot_boot_window || slot_fail_event "$1" "$2" "$3" silent "$4"
}
# The binding names a server by its file name, and a subscription refresh or a new key keeps the name: the digest of the config
# goes with the teardown, taken for a FAILED exit only (a healthy tick pays nothing), before the probe that decides. None (no such
# file, no library) — the name alone.
judge_digest() {   # $1 = transport ; $2 = cfg → JUDGE_DIGEST
    JUDGE_DIGEST=""
    [ -f "$ENODIA_DIR/label-lib.sh" ] || return 0
    JUDGE_DIGEST=$(. "$ENODIA_DIR/label-lib.sh"; _jdp=$(lbl_cfg_path "$1" "$2") && lbl_cfg_digest "$ENODIA_STATE/$_jdp")
}
slot_down_confirmed() {   # $1 = id ; $2 = transport ; $3 = cfg — the binding the verdict is about (with JUDGE_DIGEST)
    _sdc_rc=1
    if [ -f "$TRANSPORT_SH" ]; then sh "$TRANSPORT_SH" slot-down "$1" judged "$2" "$3" "$JUDGE_DIGEST" >>"$LOG" 2>&1; _sdc_rc=$?; fi
    [ "$_sdc_rc" != 0 ] || ! direct_verified "$1" || return 0
    # A probe takes seconds, and the person may have given the exit another server meanwhile: no teardown, no mail, no pause.
    [ "$_sdc_rc" != 9 ] || { log "slot-health: выход №$1 за время проверки перевели на другой сервер или обновили его конфиг — вердикт о $3 к нему не относится"; return 1; }
    log "slot-health: teardown for exit #$1 is unconfirmed"
    return 1
}
# The exit's road is down: its live carrier goes down as usual (else its groups' traffic would stand in a dead tunnel) and the reason
# named is the road — no probe of its server, no return backoff (it would count the idle time of somebody else's exit).
slot_road_lies() {   # $1 = id ; $2 = cfg ; $3 = fallback ; $4 = the exit's transport ; $5 = the road exit's id
    case "$4" in
        awg) ip link show "awg$1" >/dev/null 2>&1 || return 0 ;;
        trusttunnel)
            [ -f "$SLOT_DOWN.$1" ] && ! ip link show "tt$1" >/dev/null 2>&1 && return 0 ;;
        xray|hy2)
            # The first down also repairs fallback rules when hev already lost its interface.
            [ -f "$SLOT_DOWN.$1" ] && ! ip link show "xtun$1" >/dev/null 2>&1 && return 0 ;;
    esac
    log "slot-health: $4-выход №$1 едет по дороге (выход №$5), а она лежит → гашу несущую → fallback=$3; сервер не сужу"
    slot_down_confirmed "$1" "$4" "$2" || return 1
    slot_boot_window || slot_fail_event "$1" "$2" "$3" "road:$5" "$4"
}
# A settling road postpones judgment. A down road takes its rider to fallback.
slot_road_gate() {
    rider_road_gate "$sid" "${1:-link}" "$2"; _srg_rc=$?
    _sroad=$_rof
    case "$_srg_rc" in
        0) slot_road_lies "$sid" "$scfg" "$sfb" "$st" "$_sroad" ;;
        2) log "slot-health: $st-выход №$sid ($scfg): его дорогу (выход №$_sroad) судить рано — вердикт следующим тиком" ;;
        *) return 1 ;;
    esac
    return 0
}
# ОКНО БУТА: судить доп-выход ещё рано. Тик со СНЯТЫМ грейсом доходит до свипа на 60–120-й секунде
# (раскладка `bins`: несущие слотов только что подняли — heal или мы сами), а egress-проба идёт по
# ХОЛОДНОМУ outbound'у: у основной несущей ради этого заведён прогревочный повтор (health_warm),
# у слота его нет. Приговор «выход недоступен» тут стоил бы гашения живого выхода и письма с
# часовым троттлом на КАЖДОМ буте. Поднять — поднимаем (это и есть польза раннего тика), а вердикт
# откладываем до первого честного тика после грейса (ревью 06.09.2026).
slot_boot_window() { [ "$(up_secs)" -lt "$BOOT_GRACE" ]; }
# A prospective home may have no live endpoint publication yet. Ask for its own typed road row before taking down the reserve.
home_road() {   # kind, the config selected for the next raise
    [ -n "$2" ] && [ -s "$ENODIA_STATE/.cfg-via" ] && [ -f "$ENODIA_DIR/road.sh" ] || return 0
    sh "$ENODIA_DIR/road.sh" get "$1" "$2" 2>/dev/null </dev/null
}
home_road_wait() {   # road ID, log prefix
    case "$1" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
    slot_map "$1" || return 1
    if road_down "$1" probe || [ "$?" = 2 ] || ! ip route show table "$SM_TABLE" 2>/dev/null | grep -q '^default '; then   # not-wan: the road exit's table
        log "$2: жду дорогу через выход №$1"
        return 0
    fi
    return 1
}
home_road_cold() {
    [ -n "$1" ] && _hrc_if=$(slot_road_iface "$1") || return 1
    ! ip link show "$_hrc_if" >/dev/null 2>&1
}
# 29.12.2026: only the person's buttons can ask Amnezia for account data or keys.
# Silence follows the ordinary ladder. Try a Premium home through its own
# key for failback at most once per 30 minutes by uptime.
wd_home_premium() {
    case "$1" in sub-*-awg|sub-*-vless) ;; *) return 1 ;; esac
    [ -f "$ENODIA_DIR/label-lib.sh" ] &&
        ( . "$ENODIA_DIR/label-lib.sh"; sub_premium_parts "$1" ) >/dev/null 2>&1
}
wd_home_probe_left() {
    _wh_stamp="$FAILBACK_STAMP.premium.$1"
    _wh_now=$(up_secs); _wh_last=; _wh_left=0
    { read -r _wh_last < "$_wh_stamp"; } 2>/dev/null || :
    case "$_wh_last" in ''|*[!0-9]*) ;; *)
        if [ "$_wh_now" -ge "$_wh_last" ] && [ $((_wh_now - _wh_last)) -lt 1800 ]; then
            _wh_left=$((1800 - _wh_now + _wh_last))
        fi ;;
    esac
}
wd_home_probe_due() {
    # A cold AWG raise and its immediate switch belong to the same attempt.
    [ "$1" != "${_wh_warm_attempt:-}" ] || return 0
    wd_home_probe_left "$1"
    [ "$_wh_left" -eq 0 ] || return 1
    [ "${2:-}" != check ] || return 0
    printf '%s\n' "$_wh_now" > "$_wh_stamp"
}
wd_home_failback_due() {
    if wd_home_premium "$1"; then wd_home_probe_due "$@"
    else [ "$(stamp_age "$FAILBACK_STAMP")" -ge "$FAILBACK_INTERVAL" ]; fi
}
# ICMP is cheap for a direct AWG home. A routed or Premium home needs egress through its own key:
# the direct path may be blocked and Premium relays do not answer ICMP.
home_alive() {   # config name, endpoint address, [required road ID], [cold road: 1]
    _ha_premium=0
    if wd_home_premium "$1"; then _ha_premium=1; fi
    if [ "${4:-}" = 1 ]; then
        [ "$_ha_premium" = 0 ] || wd_home_probe_due "$1" || return 6
        return 7
    fi
    if [ -n "${3:-}" ] || [ "$_ha_premium" = 1 ]; then
        [ -f "$ENODIA_DIR/transport-awg.sh" ] || return 1
        if [ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" key-holder "$1" none live >/dev/null 2>&1 </dev/null; then return 1; fi
        [ "$_ha_premium" = 0 ] || wd_home_probe_due "$1" || return 6
        _ha_out=$(TRY_REQUIRE_ROAD=${3:-} TRY_ROAD=$1 sh "$ENODIA_DIR/transport-awg.sh" try "$CONFIGS_DIR/$1.conf" https://1.1.1.1/cdn-cgi/trace 10 2>/dev/null </dev/null)
        case "$?" in 0) ;; 5) return 5 ;; 7) return 7 ;; *) return 1 ;; esac
        printf '%s\n' "$_ha_out" | grep -q '^ip='
        return $?
    fi
    ping -c 1 -W 2 "$2" >/dev/null 2>&1
}
# «НЕДОСТУПЕН» И «СНОВА РАБОТАЕТ» — ДВЕ ПОЛОВИНЫ ОДНОГО ЭПИЗОДА (пожелание тестера 02.10.2026: журнал говорил только о падении
# выхода, и после каждого письма приходилось лезть проверять, вернулся ли он). Выходы xray/hy2/byedpi сторож переподнимает сам
# (с растущей паузой, SLOT_RETRY), и удачный подъём знал лишь его лог. Отметка эпизода — `$SLOT_DOWN.<id>`: падение объявляем ОДИН раз на эпизод
# (прежде — на каждом тике, пока выход лежит: ×N в журнале, письмо — по часовому троттлу), возврат — ТОЛЬКО у объявленного
# падения: штатный подъём на буте и переподъём, который помог до вердикта, письма не заслуживают. Ключи — пара одного повода
# (events.sh class_of: slot-fail-*/slot-ok-* = «сбой VPN»), иначе выключенные падения слали бы возвраты. ТРОТТЛ У ОБЕИХ — НОЛЬ:
# «раз на эпизод» и так держит отметка, а часовой троттл у «недоступен» (наследие писем на каждом тике) при втором падении в час
# глушил его, и «снова работает» приходило без пары (ревью с.93).
# Отметка в /tmp: ребут — новый эпизод (выходы поднимает heal, итог загрузки — своё событие boot-ok/boot-fail).
SLOT_DOWN=/tmp/enodia-slot-down
slot_fail_event() {   # $1=id $2=cfg $3=fallback $4=причина: desync|noanswer|gone|nocarrier|hevpath|hs:<сек> $5=транспорт выхода
    # VPN ВЫКЛЮЧИЛИ, ПОКА ШЁЛ СВИП: флаг свип смотрит один раз на входе, а дальше вербы несущих под carrier_run отказывают — и отказ
    # читался бы падением выхода («сервер не отвечает», а после «Включить VPN» — ещё и «снова работает»). Выход снял человек,
    # вместе со всем VPN: эпизода нет (ревью с.93, круг 2).
    slot_admitted "$1" "$5" || return 0
    [ -f "$SLOT_DOWN.$1" ] && return 0
    echo "$2" > "$SLOT_DOWN.$1"
    [ -f "$NOTIFY_EVENT" ] || return 0
    case "$4" in
        desync)   _sfr="десинк не поднялся"; _sfe="desync did not come up" ;;
        noanswer) _sfr="сервер выхода не отвечает"; _sfe="the exit's server does not answer" ;;
        gone)     _sfr="несущая исчезла"; _sfe="the carrier is gone" ;;
        nocarrier) _sfr="несущая не поднялась — причина в логе сторожа"; _sfe="the carrier did not come up — the reason is in the watchdog log" ;;
        hevpath)  _sfr="сервер отвечает, но путь клиентов через прослойку hev не работает и перезапуск её не помог"
                  _sfe="the server answers, but the clients' path through the hev layer does not work and restarting it did not help" ;;
        hs:*)     _sfr="рукопожатие ${4#hs:} с назад"; _sfe="last handshake ${4#hs:} s ago" ;;
        road:*)   _sfr="не отвечает дорога к его серверу — выход №${4#road:}"; _sfe="the road to its server — exit #${4#road:} — does not answer" ;;
        silent)   _sfr="рукопожатие с сервером есть, а данные через него не идут"; _sfe="the handshake with the server is there, but no data passes through it" ;;
        *)        _sfr=$4; _sfe=$4 ;;
    esac
    # ЧТО БУДЕТ ДАЛЬШЕ — по ФАКТУ поведения свипа, а не одной фразой на всех: снятый выход AmneziaWG он пробует без перепроводки
    # (slot_awg_return), выход xray/hy2/byedpi — переподъёмом; оба с растущей паузой, и обещанные сроки обязаны совпадать с
    # SLOT_RETRY_FIRST/SLOT_RETRY_MAX.
    case "$5" in
        awg) _sfn="Роутер проверяет его сервер, не трогая остальной трафик: сперва через 2 минуты, потом всё реже — до раза в полчаса. Когда сервер ответит, выход вернётся сам, и придёт письмо «снова работает»."
             _sfne="The router checks its server without touching the rest of the traffic: first in 2 minutes, then less and less often — down to once every half hour. Once the server answers, the exit comes back by itself and a \"works again\" email follows." ;;
        byedpi) _sfn="Роутер поднимает его заново с растущей паузой — сперва через 2 минуты, потом всё реже, до раза в полчаса; когда десинк заработает, выход вернётся сам, и придёт письмо «снова работает»."
             _sfne="The router brings it up again with a growing pause — first in 2 minutes, then less and less often, down to once every half hour; once the desync works, the exit comes back by itself and a \"works again\" email follows." ;;
        *)   _sfn="Роутер поднимает его заново с растущей паузой — сперва через 2 минуты, потом всё реже, до раза в полчаса; когда сервер ответит, выход вернётся сам, и придёт письмо «снова работает»."
             _sfne="The router brings it up again with a growing pause — first in 2 minutes, then less and less often, down to once every half hour; once the server answers, the exit comes back by itself and a \"works again\" email follows." ;;
    esac
    # Несущая не встала вовсе — сервер не судили, и обещать «когда сервер ответит» нельзя: мешает то, что на роутере.
    _sf_label=''
    if [ "$5" = masque ]; then
        _sf_label=' · WARP · MASQUE'
        _sfn="Роутер повторит проверку WARP · MASQUE после паузы. Посмотреть подключение можно в разделе «Дополнительные выходы»."
        _sfne="The router will retry WARP · MASQUE after a pause. See Additional exits for details."
    elif [ "$4" = nocarrier ]; then
        _sfn="Сервер при этом не проверялся: мешает сам роутер. Проверьте в панели конфиг выхода и компонент AmneziaWG — роутер пробует снова с растущей паузой, и выход вернётся, как только несущая поднимется."
        _sfne="The server was not checked at all: the router itself is in the way. Check the exit's config and the AmneziaWG component in the panel — the router keeps retrying with a growing pause, and the exit comes back as soon as the carrier comes up."
    fi
    if [ "$4" = hevpath ]; then
        _sfn="Роутер поднимает выход заново с растущей паузой — сперва через 2 минуты, потом всё реже, до раза в полчаса; когда путь заработает, выход вернётся сам, и придёт письмо «снова работает»."
        _sfne="The router brings the exit up again with a growing pause — first in 2 minutes, then less and less often, down to once every half hour; once the path works, the exit comes back by itself and a \"works again\" email follows."
    fi
    # «The router brings the road back up» was promised here — true of a road that is DOWN, false of one that shakes hands and
    # carries nothing (the sweep does not restart that one): the words fit both, and the road has a mail of its own.
    case "$4" in road:*)
        _sfn="Сам сервер при этом не проверялся: не работает дорога к нему. Роутер следит за дорогой — о ней приходит своё письмо; когда она заработает, этот выход вернётся следом, и придёт письмо «снова работает»."
        _sfne="The server itself was not checked: the road to it does not work. The router watches the road — it has an email of its own; once the road works, this exit follows, and a \"works again\" email arrives." ;;
    esac
    # WHAT THE ROUTER DID WITH THE EXIT — the mail's second line: taken down (its traffic rides the fallback), or, for `silent`,
    # LEFT UP: a restart gives the same handshake and the same cut, and the return probe (it judges by the handshake) would bring
    # it back every other tick — a pair of mails each time.
    _sfl=""; _sfle=""
    if [ "$4" = silent ]; then
        _sfl="Роутер оставил его поднятым: перезапуск даст то же рукопожатие и тот же обрыв."
        _sfle="The router left it up: a restart gives the same handshake and the same cut."
        _sfn="Так провайдеры обрывают WARP на отдельных портах. Если это WARP — откройте в панели «WARP от Cloudflare» и нажмите у его конфига «Подобрать порт заново». Роутер спрашивает выход каждые 2 минуты; когда данные пойдут, придёт письмо «снова работает»."
        _sfne="This is how ISPs cut WARP on particular ports. If this is WARP, open «WARP from Cloudflare» in the panel and press «Pick the port again» at its config. The router asks the exit every 2 minutes; once data passes, a \"works again\" email follows."
        # It IS WARP and the watchdog re-picks the port itself (road_repick, asked right before this call): the mail says what
        # the router does, not what the human must press — and it says «already picking» ONLY when a pick started now.
        if [ "$ROAD_WARP" = 1 ]; then
            # …and it is NOT «left up» then: the pick takes it down for a minute or two (the mail's second line used to say
            # «оставил поднятым» right above «снимает выход» — review s.128, round 2).
            _sfl="Перезапуск дал бы то же рукопожатие и тот же обрыв, поэтому роутер подбирает ему другой порт."
            _sfle="A restart would give the same handshake and the same cut, so the router picks another port for it."
            _sfn="Так провайдеры обрывают WARP на отдельных портах. Роутер уже подбирает порт заново сам: на время подбора он снимает выход (тот всё равно не везёт); найдётся проходящий порт — выход заработает через несколько минут, и придёт письмо «снова работает». Не найдётся — роутер повторит подбор через $((ROAD_REPICK_GAP / 3600)) ч и продолжит спрашивать выход каждые 2 минуты. Подобрать порт или получить WARP заново можно и вручную: в панели — «WARP от Cloudflare»."
            _sfne="This is how ISPs cut WARP on particular ports. The router is already picking the port again by itself: it takes the exit down for the pick (it carries nothing anyway); if another port passes, the exit works within a few minutes and a \"works again\" email follows. If none does, the router repeats the pick in $((ROAD_REPICK_GAP / 3600)) h and keeps asking the exit every 2 minutes. You can also pick the port or get WARP again by hand: «WARP from Cloudflare» in the panel."
        fi
        # WARP, but nothing started in this tick: the last pick is too fresh (it did not help), or another WARP job holds the verb.
        if [ "$ROAD_WARP" = 2 ]; then
            _sfn="Так провайдеры обрывают WARP на отдельных портах. Роутер подбирает такому выходу порт заново сам, но не чаще раза в $((ROAD_REPICK_FLOOR / 60)) мин: прошлый подбор был совсем недавно (или с WARP сейчас идёт другая работа). Следующая попытка — в ближайшие $((ROAD_REPICK_FLOOR / 60)) мин, дальше раз в $((ROAD_REPICK_GAP / 3600)) ч, пока выход молчит; роутер спрашивает его каждые 2 минуты, и когда данные пойдут, придёт письмо «снова работает». Подобрать порт или получить WARP заново можно и вручную: в панели — «WARP от Cloudflare»."
            _sfne="This is how ISPs cut WARP on particular ports. The router picks the port for such an exit again by itself, but no more often than once in $((ROAD_REPICK_FLOOR / 60)) min: the last pick was made only just now (or another WARP job is running now). The next attempt comes within $((ROAD_REPICK_FLOOR / 60)) min, then every $((ROAD_REPICK_GAP / 3600)) h while the exit stays silent; the router asks it every 2 minutes, and once data passes, a \"works again\" email follows. You can also pick the port or get WARP again by hand: «WARP from Cloudflare» in the panel."
        fi
    fi
    # THIS exit is a ROAD (road.sh): whoever rides it is cut off with it — say so in the same mail, and that the watchdog does not
    # fail them over nor call their servers dead (their own lines in the log say «сервер не трогаю»).
    _sfrd=""
    [ -f "$ENODIA_DIR/road.sh" ] && _sfrd=$(sh "$ENODIA_DIR/road.sh" riders "$1" 2>/dev/null | sed 's#^[a-z0-9]*/##' | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    if [ -n "$_sfrd" ]; then
        _sfn="$_sfn
По этому выходу едут к своим серверам: $_sfrd. Пока он лежит, они недоступны; роутер их не переключает и мёртвыми не считает — сами серверы, скорее всего, исправны."
        _sfne="$_sfne
These ride this exit to their servers: $_sfrd. While it is down they are unreachable; the router does not switch them and does not call them dead — the servers themselves are most likely fine."
    fi
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        sh "$NOTIFY_EVENT" emit "slot-fail-$1" 0 \
            "BE7000: extra exit #$1 is down$_sf_label" \
"Extra exit #$1 (server $2) does not respond ($_sfe).${_sfle:+$NL$_sfle}
$_sfne" >/dev/null 2>&1
    else
        sh "$NOTIFY_EVENT" emit "slot-fail-$1" 0 \
            "BE7000: доп-выход №$1 недоступен$_sf_label" \
"Дополнительный выход №$1 (сервер $2) не отвечает ($_sfr).${_sfl:+$NL$_sfl}
$_sfn" >/dev/null 2>&1
    fi
}
slot_back_event() {   # $1=id $2=cfg — выход прошёл проверку; письмо, только если его падение было объявлено
    [ -f "$SLOT_DOWN.$1" ] || return 0
    _sb_label=; [ "${3:-}" != masque ] || _sb_label=" · WARP · MASQUE"
    rm -f "$SLOT_DOWN.$1" 2>/dev/null
    road_repick_close "$1"   # a road's episode can close HERE too (taken down by its handshake, back by the return probe)
    log "slot-health: выход №$1 ($2) снова работает — эпизод недоступности закрыт"
    [ -f "$NOTIFY_EVENT" ] || return 0
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        sh "$NOTIFY_EVENT" emit "slot-ok-$1" 0 \
            "BE7000: extra exit #$1 works again$_sb_label" \
"Extra exit #$1 (server $2) responds again." >/dev/null 2>&1
    else
        sh "$NOTIFY_EVENT" emit "slot-ok-$1" 0 \
            "BE7000: доп-выход №$1 снова работает$_sb_label" \
"Дополнительный выход №$1 (сервер $2) снова отвечает." >/dev/null 2>&1
    fi
}
# АВТОВОЗВРАТ ВЫХОДА AmneziaWG. Снятый выход (рукопожатие умерло → slot-down, или демон упал сам) прежде лежал до ручного
# «выключить и включить» либо ребута: интерфейса нет, судить нечего, и свип проходил мимо. Пробует плагин (transport.sh slot-probe,
# разбор в transport-awg.sh cmd_slot_probe) БЕЗ перепроводки: неудачная попытка соединений дома не сбрасывает, поэтому пробуем
# сразу со следующего тика, а пауза растёт вдвое до потолка — лежащий долго сервер не стоит демона и 15 с тика каждые 2 минуты.
# Состояние — `<отметка> <пауза>` в $SLOT_RETRY.<id>: отметка ставится и при снятии (первая попытка — через SLOT_RETRY_FIRST),
# отметка — АПТАЙМ (uptime_s), возраст — up_age: часы роутера прыгают, а отметку в /tmp перенос часов не видит (clock-lib.sh, разбор
# у up_age — ревью с.93, круг 3: после скачка на сутки пауза «не кончалась» сутки). Сроки обещает письмо о падении
# (slot_fail_event) — правишь числа, правь и текст. «Сервер не ответил» — повод объявить эпизод (раз на эпизод: отметка
# SLOT_DOWN): прежде выход, снятый в окне бута, письма не получал вовсе — отложенный вердикт не доходил ни до какого тика.
SLOT_RETRY=/tmp/enodia-slot-retry
SLOT_RETRY_FIRST=120
SLOT_RETRY_MAX=1800
# Пауза — «<отметка> <пауза, с> <транспорт>»: у выхода сменили транспорт — чужая пауза новому не мешает (её и снимает slot_retry_wait).
# Ею пользуются ТРИ случая: возврат снятого AmneziaWG-выхода (slot_awg_return), выход xray/hy2/byedpi с мёртвым путём через hev
# (slot_hevpath_down) и он же с мёртвым сервером (снят после неудачного переподъёма, review s.106) — все про то, что переподъём
# каждые 2 минуты платил бы сбросом соединений дома и пробой в 8 с на тик, ничего не меняя.
# NOT IN THE CONTROL SWEEP OF AN ISP OUTAGE (WAN_BLIND, review s.152 r1 L3 / r2 A-L2): the hourly blind tick reaches the exits' sweep
# with no uplink, and every exit fails there — a pause armed or doubled by it is about the internet, and after the uplink came back the
# exits stayed on their fallback up to 30 min. Not armed, they are asked at the first healthy tick; a pause armed BEFORE the outage
# (a long-dead server, a dead hev path) is kept as it was — forgetting all of them at the outage's end reset those too.
slot_retry_arm() {   # $1 = id ; $2 = пауза, с ; $3 = транспорт
    [ "${WAN_BLIND:-0}" = 1 ] && return 0
    echo "$(uptime_s) ${2:-$SLOT_RETRY_FIRST} ${3:-}" > "$SLOT_RETRY.$1"
}
# 0 — пауза ещё идёт. Запас 30 с: тики идут через 2 минуты с дрожанием, и пауза «120» без него пропускала бы целый тик.
slot_retry_wait() {   # $1 = id ; $2 = транспорт выхода. Разобранную паузу оставляет в _srti (её берёт slot_retry_next).
    _srts=; _srti=; _srtt=
    if [ -r "$SLOT_RETRY.$1" ]; then
        { IFS=' ' read -r _srts _srti _srtt _srt_r || :; } 2>/dev/null < "$SLOT_RETRY.$1"
    fi
    case "$_srti" in ''|*[!0-9]*) _srti=0 ;; esac
    if [ -n "$_srtt" ] && [ "$_srtt" != "$2" ]; then rm -f "$SLOT_RETRY.$1"; _srti=0; return 1; fi
    [ "$_srti" -gt 0 ] && [ $(( $(up_age "$_srts") + 30 )) -lt "$_srti" ]
}
slot_retry_next() {   # $1 = id ; $2 = транспорт — следующая пауза: вдвое от прежней (первая — SLOT_RETRY_FIRST), до потолка
    [ "$2" != masque ] || return 0   # Its two-protocol cooldown also guards road and heal starts.
    slot_retry_wait "$1" "$2"
    if [ "$_srti" -gt 0 ]; then _srti=$((_srti * 2)); else _srti=$SLOT_RETRY_FIRST; fi
    [ "$_srti" -gt "$SLOT_RETRY_MAX" ] && _srti=$SLOT_RETRY_MAX
    slot_retry_arm "$1" "$_srti" "$2"
}
# Backoff for optional Go daemons deferred by the shared memory pool (warm AWG, awgs0, exits): distinct from server-dead
# SLOT_RETRY so it is not skipped on WAN outages and does not trigger false failure mails or repeated log lines.
GO_DEFER=/tmp/enodia-go-defer
GO_DEFER_FIRST=240
GO_DEFER_MAX=1800
go_defer_wait() {   # $1 = key (warm|home|slot<id>)
    _gds=; _gdi=; _gd_r=
    if [ -r "$GO_DEFER.$1" ]; then
        { IFS=' ' read -r _gds _gdi _gd_r || :; } 2>/dev/null < "$GO_DEFER.$1"
    fi
    case "$_gdi" in ''|*[!0-9]*) _gdi=0 ;; esac
    [ "$_gdi" -gt 0 ] && [ $(( $(up_age "$_gds") + 30 )) -lt "$_gdi" ]
}
go_defer_next() {   # $1 = key
    go_defer_wait "$1"
    if [ "$_gdi" -gt 0 ]; then _gdi=$((_gdi * 2)); else _gdi=$GO_DEFER_FIRST; fi
    [ "$_gdi" -gt "$GO_DEFER_MAX" ] && _gdi=$GO_DEFER_MAX
    echo "$(uptime_s) $_gdi${2:+ $2}" > "$GO_DEFER.$1"
}
slot_awg_return() {   # $1=id $2=cfg $3=fallback $4=транспорт выхода; 2 = road verdict deferred
    slot_boot_window && return 0    # на буте выходы поднимает heal: проба гонялась бы с его slot-up за один и тот же awgN
    slot_retry_wait "$1" "$4" && return 0
    go_defer_wait "slot$1" && return 0
    # Lift legacy WARP configs (Jc < WARP_JC_MIN) before probing without re-raising: the probe below IS the raise and owns go_defer/backoff.
    # If lift-jc refuses (rc 1: switch lock busy or write failure), skip this tick without arming SLOT_RETRY instead of probing Jc = 4.
    if [ -f "$ENODIA_DIR/warp.sh" ]; then
        sh "$ENODIA_DIR/warp.sh" lift-jc "$2" norestart >>"$LOG" 2>&1
        [ "$?" != 1 ] || return 0
    fi
    _sr_out=$(sh "$TRANSPORT_SH" slot-probe "$1" 2>&1); _srr=$?
    if [ "$_srr" = 7 ]; then
        [ -f "$GO_DEFER.slot$1" ] || log "slot-health: awg-выход №$1 ($2) отложен — ${_sr_out:-недостаточно памяти}"
        go_defer_next "slot$1"
        return 0
    fi
    rm -f "$GO_DEFER.slot$1"
    [ -z "$_sr_out" ] || printf '%s\n' "$_sr_out" >>"$LOG"
    case "$_srr" in
        0) rm -f "$SLOT_RETRY.$1"
           log "slot-health: awg-выход №$1 ($2) — сервер снова отвечает, выход возвращён"
           # A ROAD THAT WAS FOUND SILENT is back by its HANDSHAKE only — and it was never judged by its handshake. Whether it
           # CARRIES, its own line asks by the result while the mark stands (the next tick), and the episode is closed THERE.
           # Closed here, it gave «снова работает», then «недоступен» again by the same tick's riders — and a re-pick every
           # ROAD_REPICK_FLOOR instead of every ROAD_REPICK_GAP: up to 48 throwaway registrations a day (review s.127, round 2).
           [ -f "$ROAD_SILENT.$1" ] || slot_back_event "$1" "$2"
           return 0 ;;
        2) return 0 ;;                  # плагин пробы не умеет (дрейф деплоя) — прежнее поведение: лежит до ручного включения
        5) return 0 ;;                  # occupied carrier or refused handoff: no server verdict or retry backoff
        6) rm -f "$SLOT_RETRY.$1"; log "slot-health: выход №$1 выключили или сменили, пока шла проба возврата — вердикта нет"; return 0 ;;
    esac
    # Проба идёт до 15 с, а выключение/смену выхода в панели она не ждёт (лока у тех вербов нет): выход, который за это время
    # выключили или перевели на другой конфиг, не «сервер не отвечает» — не пишем и паузу не копим (ревью с.93).
    _srs=$(sh "$SLOTS_SH" show "$1" 2>/dev/null)
    tab_field "$_srs" 6; _srs6=$_tf_v
    tab_field "$_srs" 3; _srs3=$_tf_v
    tab_field "$_srs" 4; _srs4=$_tf_v
    if [ "$_srs6" != on ] || [ "$_srs3" != awg ] || [ "$_srs4" != "$2" ]; then
        rm -f "$SLOT_RETRY.$1"
        log "slot-health: выход №$1 выключили или сменили, пока шла проба возврата — вердикта нет"
        return 0
    fi
    if rider_road_gate "$1" probe fresh; then
        slot_fail_event "$1" "$2" "$3" "road:$_rof" "$4"
        return 0
    elif [ "$?" = 2 ]; then
        return 2
    fi
    case "$_srr" in
        3) ;;                           # ключ занят живым держателем: сервер ни при чём, письма нет, пауза растёт
        4) slot_fail_event "$1" "$2" "$3" nocarrier "$4" ;;   # несущая не встала: сервер не судили — и письмо говорит это
        1) slot_fail_event "$1" "$2" "$3" noanswer "$4" ;;
        *) return 0 ;;
    esac
    slot_retry_next "$1" "$4"
    return 0
}
# Выход xray/hy2/byedpi: сервер отвечает, а путь клиентов через ЕГО hev мёртв, и перезапуск hev не помог (slot-health код 5,
# slot-tun-lib.sh::slot_hev_path_check). Переподъём на каждом тике тут лишь рвал бы соединения дома (slot-up + slot-down, ревью с.93,
# круг 2) ⇒ снимаем выход (трафик — запасным путём) и ждём с растущей паузой; причина в письме — правдивая.
slot_hevpath_down() {   # $1=id $2=cfg $3=fallback $4=транспорт выхода
    log "slot-health: $4-выход №$1 ($2): сервер отвечает, а путь клиентов через hev мёртв и перезапуск hev не помог → гашу несущую (fallback=$3), следующая попытка — с растущей паузой"
    slot_down_confirmed "$1" "$4" "$2" || return 1
    slot_retry_next "$1" "$4"
    slot_boot_window || slot_fail_event "$1" "$2" "$3" hevpath "$4"
}
# Свежий лок браузер-свипа byedpi = панель СЕЙЧАС применяет стратегии вживую (ciadpi перезапускается
# на каждой). Сторож обязан молчать: иначе принял бы штатный рестарт за падение и «переподнял» выход
# посреди пробы, испортив замер. Лок общий на основную несущую и выходы (см. transport-byedpi.sh).
bp_sweep_fresh() {
    [ -f /tmp/enodia-byedpi-sweep.lock ] || return 1
    _bts=$(cat /tmp/enodia-byedpi-sweep.lock 2>/dev/null | tr -d ' \r\n')
    case "$_bts" in ''|*[!0-9]*) return 1 ;; esac
    # Через age_since: голая разность после скачка часов делает СВЕЖИЙ лок «старым», сторож
    # перестаёт молчать и переподнимает выход посреди пробы — ровно то, от чего лок и заведён.
    [ "$(age_since "$_bts")" -lt 180 ]
}
slot_health_sweep() {
    # `-f`, а НЕ `-x`: зовём через `sh`, и снятый бит выполнения (дрейф деплоя) тихо выключал бы
    # сторож доп-выходов ЦЕЛИКОМ — ровно грабля Б5-9 (`bd_any_byedpi_slot`).
    [ -f "$SLOTS_SH" ] || return 0
    # Идёт смена транспорта (панель/CLI/cross сторожа держат enodia-switching.lock): несущие сейчас
    # снимаются и поднимаются штатно, и любая проба здоровья слота в этом окне читается как отказ.
    # Тот же гард стоит в health/failover byedpi (батч 5).
    [ -e "$SWITCH_LOCK" ] && return 0
    set -- "$ENODIA_STATE/.slots-unapplied".[1-9]*
    [ ! -f "$1" ] || sh "$SLOTS_SH" retry-pending >>"$LOG" 2>&1
    # The registry through its reader (daemon-lib.sh slot_rows_v — what `slots.sh list-admitted` prints), without reading slots.sh whole.
    if command -v slot_rows_v >/dev/null 2>&1; then slot_rows_v admitted; _sen=$SLOT_ROWS
    else _sen=$(sh "$SLOTS_SH" list-admitted 2>/dev/null); fi
    # Выход выключили или удалили посреди эпизода «недоступен» — отметка осиротела: номер займёт НОВЫЙ выход, и его первый
    # здоровый тик назвался бы «снова работает» (slot_back_event).
    # То же у паузы возврата AmneziaWG-выхода (slot_awg_return): новый выход на этом номере ждал бы чужую паузу.
    # …и у пометки «молчит» (ROAD_SILENT): её читает возврат выхода (slot_awg_return) — новый выход на этом номере не объявил бы
    # «снова работает», пока его не спросили делом.
    _sen_ids="$NL"
    while IFS="$TAB" read -r _sid_i _; do
        [ -n "$_sid_i" ] && _sen_ids="$_sen_ids$_sid_i$NL"
    done <<EOF
$_sen
EOF
    for _sdm in "$SLOT_DOWN".* "$SLOT_RETRY".* "$ROAD_REPICK".* "$ROAD_SILENT".*; do
        [ -f "$_sdm" ] || continue
        case "$_sen_ids" in *"$NL${_sdm##*.}$NL"*) ;; *) rm -f "$_sdm" ;; esac
    done
    for _sdm in "$GO_DEFER".slot*; do
        [ -f "$_sdm" ] || continue
        case "$_sen_ids" in *"$NL${_sdm##*.slot}$NL"*) ;; *) rm -f "$_sdm" ;; esac
    done
    # Reap a dead manual comparison even when no exit has been created yet.
    WARP_JOB=""; _warp_mark=${WD_PID%/*}/enodia-warp
    if [ -f "$ENODIA_DIR/warp.sh" ] && { [ -e "$_warp_mark.pid" ] || [ -e "$_warp_mark.start" ]; }; then
        WARP_JOB=$(sh "$ENODIA_DIR/warp.sh" running sweep 2>/dev/null)
    fi
    [ -n "$_sen" ] || return 0
    # THE ORDER: AN EXIT THAT RIDES A ROAD GOES AFTER THE OTHERS — its road among them (a road rides no road: road.sh, «в один
    # шаг»). In the registry's order a rider with a LOWER number was judged before its road's own line: the road's carrier was
    # gone, the rider was taken down with «не отвечает дорога» — and seconds later the same tick brought the road back; the rider
    # returned only with the next tick: a false «недоступен» mail and two minutes of its traffic on the fallback (hardware walk
    # 12.10.2026, exits №3 on №4). No roads at all — the map is empty, nothing is asked and the order is the registry's.
    _sfirst=""; _slast=""; _sagain_cand=""
    while IFS="$TAB" read -r sid st scfg sfb; do
        [ -n "$sid" ] || continue
        road_of "$sid"
        if [ -n "$_rof" ]; then _slast="${_slast:+$_slast$NL}$sid$TAB$st$TAB$scfg$TAB$sfb"
        else
            _sfirst="${_sfirst:+$_sfirst$NL}$sid$TAB$st$TAB$scfg$TAB$sfb"
            [ "$st" = awg ] && _sagain_cand="${_sagain_cand:+$_sagain_cand$NL}$sid$TAB$st$TAB$scfg$TAB$sfb${TAB}again"
        fi
    done <<EOF
$_sen
EOF
    # …AND A SECOND LOOK AT THE ROADS, after their riders (`again`): a road that shakes hands and carries nothing is found by a
    # RIDER's question (road_down … probe), and the road's own line has already passed by then — its «silent» episode is declared
    # here, in the same tick, not two minutes later. One line per exit of the first part, and only when somebody rides at all.
    _sagain=""
    [ -z "$_slast" ] || _sagain=$_sagain_cand
    ROAD_BACK=" "   # the exits that came back in THIS tick (« <id> »): their riders' handshakes are as old as the outage
    ROAD_YOUNG=" "  # the exits whose carrier is seconds old and has not shaken hands yet (slot_young), or that a WARP job is
                    # restarting right now: no verdict on their riders either
    printf '%s\n' "$_sfirst${_slast:+$NL$_slast}${_sagain:+$NL$_sagain}" | while IFS="$TAB" read -r sid st scfg sfb _spass; do
        [ -n "$sid" ] || continue
        slot_admitted "$sid" "$st" || continue
        [ "$st" != masque ] || [ "$TRANSPORT" != masque ] || carrier_barred || continue
        JUDGE_DIGEST=""
        if [ "$_spass" = again ]; then
            case "$ROAD_PV" in *" $sid:s "*)
                if [ -f "$ROAD_SILENT.$sid" ] && [ ! -f "$SLOT_DOWN.$sid" ] && ip link show "awg$sid" >/dev/null 2>&1; then
                    road_silent_own "$sid" "$scfg" "$sfb" "$st" "рукопожатие свежее, а запросы через него остаются без ответа (спросил его ездок)"
                fi ;;
            esac
            continue
        fi
        if [ "$st" = byedpi ]; then
            bp_sweep_fresh && continue          # идёт браузер-свип — рестарты ciadpi штатны
            # Лок протух, а бэкап выхода остался = браузер закрыли, не завершив свип: на выходе
            # висит СЛУЧАЙНАЯ стратегия последнего раунда. Возвращаем исходную (у основной несущей
            # то же делает transport-byedpi.sh cmd_health, но он бежит, лишь когда byedpi — активный
            # транспорт, а выход живёт и при awg).
            if [ -f "$ENODIA_STATE/.byedpi-args-s$sid.sweepbak" ]; then
                log "slot-health: браузер-свип выхода №$sid брошен — восстанавливаю исходную стратегию"
                sh "$TRANSPORT_SH" byedpi-sweep sweep-end "$sid" >>"$LOG" 2>&1
            fi
            # byedpi-выход (Ф1c): несущая = ciadpi(pid)+hev+xtunN. Здоровье спрашиваем у ПЛАГИНА
            # (verb slot-health): он делает egress-пробу через socks выхода, а не только смотрит
            # pid+tun. Разница существенна: ciadpi умеет БЫТЬ ЖИВЫМ процессом и не форвардить
            # (accept-EINVAL рубит приём соединений, процесс и xtunN остаются) — по pid+tun выход
            # выглядел здоровым, а трафик группы уходил в никуда. rc=2 = плагин старой версии
            # (дрейф деплоя) -> судим по прежним лёгким признакам, чтобы не гасить выход вслепую.
            # Просел -> ПЕРЕПОДНИМАЮ на месте идемпотентным slot-up (он же переиграет mark-core).
            # Не вышло -> гашу -> fallback. Переподнять, а не бросить выход — как reup_carrier у
            # основного byedpi (ciadpi известно самовыключается).
            # Выход снят из-за мёртвого пути через hev (slot_hevpath_down) или после неудачного переподъёма — до конца паузы не
            # поднимаем: каждый подъём со сбросом соединений дома, а hev, который не вылечил перезапуск, следующий тик не вылечит тоже.
            # Пауза — только пока несущей выхода НЕТ: выход, который за это время подняла панель (включила, сменила сервер), судим
            # сразу, иначе он до 30 минут жил бы без присмотра (ревью с.96, круг 2).
            slot_retry_wait "$sid" "$st" && ! ip link show "xtun$sid" >/dev/null 2>&1 && continue
            _rc=2
            [ -f "$TRANSPORT_SH" ] && { sh "$TRANSPORT_SH" slot-health "$sid" >>"$LOG" 2>&1; _rc=$?; }
            wd_load_defer "$st" "$sid" "$_rc" && continue
            if [ "$_rc" = 0 ]; then
                rm_if "$SLOT_RETRY.$sid"
                slot_back_event "$sid" "$scfg"       # жив по пробе: объявленное падение закрыто (переподъём ниже — ещё не вердикт)
                continue                             # плагин: выход жив (демоны + egress) -> не трогаем
            elif [ "$_rc" = 5 ]; then
                slot_hevpath_down "$sid" "$scfg" "$sfb" "$st"   # сервер жив, путь через hev мёртв — не переподнимаем по кругу
                continue
            elif [ "$_rc" = 4 ]; then
                continue                             # путь через hev мёртв, но идёт смена транспорта — не судили, следующий тик спросит
            elif [ "$_rc" = 2 ]; then
                _bp=$(cat "/tmp/enodia-byedpi-s$sid.pid" 2>/dev/null | tr -d ' \r\n')
                if [ -n "$_bp" ] && kill -0 "$_bp" 2>/dev/null && ip link show "xtun$sid" >/dev/null 2>&1; then
                    slot_back_event "$sid" "$scfg"
                    continue                         # старый плагин: ciadpi жив + tun есть -> считаем живым
                fi
            fi
            log "slot-health: byedpi-выход №$sid просел (ciadpi/tun/egress) -> переподнимаю на месте"
            # Переподъём — ещё не вердикт, и проверяем его СРАЗУ, как у xray/hy2 ниже (ревью с.93, круг 3): выход, снятый из-за
            # мёртвого пути через hev, после паузы поднимается сюда же — и без пробы маршрут 100N вёл бы в тот же мёртвый hev до
            # следующего тика, а каждый цикл паузы стоил бы двух сбросов соединений дома.
            _rc=1; _urc=1
            if [ -f "$TRANSPORT_SH" ]; then
                sh "$TRANSPORT_SH" slot-up "$sid" >>"$LOG" 2>&1; _urc=$?
            fi
            if [ "$_urc" = 0 ]; then
                _rc=2; sh "$TRANSPORT_SH" slot-health "$sid" >>"$LOG" 2>&1; _rc=$?
            elif [ "$_urc" = 4 ]; then
                _rc=$_urc
            fi
            # 2 — плагин старой версии: подъём удался, судить пробой нечем (как раньше); 4 — путь через hev судить сейчас нельзя (смена транспорта)
            if [ "$_rc" = 0 ] || [ "$_rc" = 2 ] || [ "$_rc" = 4 ]; then
                log "slot-health: byedpi-выход №$sid переподнят"
                if [ "$_rc" = 0 ]; then rm_if "$SLOT_RETRY.$sid"; slot_back_event "$sid" "$scfg"; fi
            elif [ "$_rc" = 5 ]; then
                slot_hevpath_down "$sid" "$scfg" "$sfb" "$st"
            elif slot_boot_window; then
                log "slot-health: byedpi-выход №$sid не поднялся, но идёт бут — вердикт откладываю до тика после грейса"
            else
                slot_down_confirmed "$sid" "$st" "$scfg" || continue
                slot_fail_event "$sid" "$scfg" "$sfb" desync "$st"
                slot_retry_next "$sid" "$st"         # the next raise after a growing pause (see SLOT_RETRY), not on every tick
            fi
            continue
        fi
        if [ "$st" = xray ] || [ "$st" = hy2 ] || [ "$st" = trusttunnel ] || [ "$st" = masque ]; then
            # xray/hy2-выход (Ф3): несущая = демон+hev+xtunN, но смерть VPS видна ТОЛЬКО
            # egress-пробой (процесс и tun при мёртвом сервере живы) ⇒ здоровье спрашиваем у
            # САМОГО плагина вербом slot-health (он знает свои pid/порт) — в отличие от
            # awg/byedpi-веток, где сторож смотрит признаки сам. Живой -> не трогаем.
            # Просел -> ОДНА попытка переподнять на месте идемпотентным slot-up (типовой
            # случай: демон упал/socks умолк), не вышло -> гасим -> fallback-политика.
            # Перебора РЕЗЕРВОВ у слота нет by design (v1, дизайн §«Отказ слота»).
            [ -f "$TRANSPORT_SH" ] || continue
            slot_road_gate && continue
            slot_map "$sid" || continue
            case "$st" in masque) _slot_health_if=$SM_MQ ;; trusttunnel) _slot_health_if=$SM_TT ;; *) _slot_health_if=$SM_TUN ;; esac
            slot_retry_wait "$sid" "$st" && ! ip link show "$_slot_health_if" >/dev/null 2>&1 && continue    # снят (мёртвый путь через туннель или сервер) — ждём паузу до подъёма
            go_defer_wait "slot$sid" && ! ip link show "$_slot_health_if" >/dev/null 2>&1 && continue
            _sh_out=$(
                # An unavailable log must not turn a health check into a failed exit.
                _sh_diag_fd=2
                { command exec 3>>"$LOG"; } 2>/dev/null && _sh_diag_fd=3
                IP_PROBE_LOG_FD=$_sh_diag_fd sh "$TRANSPORT_SH" slot-health "$sid" 2>&1
            ); _rc=$?
            wd_load_defer "$st" "$sid" "$_rc" && continue
            [ "$_rc" != 0 ] && [ "$_rc" != 4 ] && [ "$_rc" != 5 ] || { [ -z "$_sh_out" ] || printf '%s\n' "$_sh_out" >>"$LOG"; }
            [ "$_rc" = 0 ] && rm_if "$GO_DEFER.slot$sid"
            [ "$_rc" = 0 ] && { rm_if "$SLOT_RETRY.$sid"; slot_back_event "$sid" "$scfg" "$st"; continue; }   # выход жив
            [ "$_rc" = 2 ] && continue                  # плагин старой версии (дрейф деплоя) — судить не по чем, не трогаем
            [ "$_rc" = 4 ] || judge_digest "$st" "$scfg"   # failed: everything below is measured on the file as it stands now
            [ "$_rc" = 5 ] && { slot_hevpath_down "$sid" "$scfg" "$sfb" "$st"; continue; }   # сервер жив, путь через hev мёртв
            [ "$_rc" = 4 ] && continue                  # путь через hev мёртв, но идёт смена транспорта — не судили (ни «жив», ни «упал»)
            slot_road_gate probe && continue
            case "$ROAD_BACK" in *" $_sroad "*) continue ;; esac
            _rc=1
            _su_out=$(sh "$TRANSPORT_SH" slot-up "$sid" 2>&1); _urc=$?
            if [ "$_urc" = 7 ]; then
                [ -f "$GO_DEFER.slot$sid" ] || log "slot-health: $st-выход №$sid ($scfg) отложен — ${_su_out:-недостаточно памяти}"
                go_defer_next "slot$sid"
                continue
            fi
            rm -f "$GO_DEFER.slot$sid"
            [ -z "$_sh_out" ] || printf '%s\n' "$_sh_out" >>"$LOG"
            log "slot-health: $st-выход №$sid ($scfg) не отвечает -> переподнимаю на месте"
            [ -z "$_su_out" ] || printf '%s\n' "$_su_out" >>"$LOG"
            if [ "$_urc:$st" = 0:masque ]; then _rc=0   # slot-up already verified the bound trace
            elif [ "$_urc" = 0 ]; then ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" slot-health "$sid" >>"$LOG" 2>&1; _rc=$?
            elif [ "$_urc" = 4 ]; then _rc=$_urc; fi
            if [ "$_rc" = 0 ]; then
                log "slot-health: $st-выход №$sid переподнят"
                rm -f "$SLOT_RETRY.$sid"
                [ "$st" != masque ] || ROAD_BACK="$ROAD_BACK$sid "
                slot_back_event "$sid" "$scfg" "$st"    # подъём + проба прошли — это уже вердикт
            elif [ "$_rc" = 4 ]; then
                log "slot-health: $st-выход №$sid переподнят; путь клиентов через hev судить сейчас нельзя (смена транспорта) — следующим тиком"
            elif [ "$_rc" = 5 ]; then
                slot_hevpath_down "$sid" "$scfg" "$sfb" "$st"
            elif slot_road_gate probe fresh; then
                continue
            elif slot_boot_window; then
                log "slot-health: $st-выход №$sid ещё не отвечает, но идёт бут (outbound холодный) — вердикт откладываю до тика после грейса"
            else
                slot_down_confirmed "$sid" "$st" "$scfg" || continue
                slot_fail_event "$sid" "$scfg" "$sfb" noanswer "$st"
                slot_retry_next "$sid" "$st"            # the next raise after a growing pause (see SLOT_RETRY), not on every tick
            fi
            continue
        fi
        if [ "$st" = zapret ]; then
            _zrc=0; sh "$TRANSPORT_SH" slot-health "$sid" >/dev/null 2>&1 || _zrc=$?
            if [ "$_zrc" != 0 ] && [ "$_zrc" != 4 ]; then
                sh "$TRANSPORT_SH" slot-up "$sid" >>"$LOG" 2>&1
            fi
        fi
        [ "$st" = awg ] || continue
        # Без бинаря awg возраст handshake не прочитать: slot_hs_age отдаёт 999999, и выход был бы
        # ПОГАШЕН по ложному «мёртв». Нечем судить — не трогаем (как rc=2 у плагинов выше).
        [ -n "$WG" ] || continue
        sif="awg$sid"
        if [ -n "$WARP_JOB" ] && [ "$WARP_JOB" = "$scfg" ]; then   # a WARP job holds this config's exits — see WARP_JOB
            # …AND ITS RIDERS ARE NOT JUDGED BY A ROAD NOBODY HAS LOOKED AT (review s.128, round 2). This line passes by, so neither
            # «young» nor «back» was said of this exit, and a rider's line read the road by its bare handshake: a job that merely
            # RESTARTS a carrying road (a re-get, a masking, a changed port) had every live rider taken down with «не отвечает
            # дорога» and a mail each; a pick that ended in the middle of the sweep left a rider with a stale handshake to
            # «мёртв» and a return backoff. Two cases, and the job says which (`holds`). An own-key pick keeps the road DOWN
            # because it carries nothing: «the road is down» stays true for its riders, only their SERVERS are not judged
            # should the road be back by their line (ROAD_BACK). Any other job — no verdict on the riders at all (ROAD_YOUNG).
            if [ -f "$ENODIA_DIR/warp.sh" ] && sh "$ENODIA_DIR/warp.sh" holds "$scfg" >/dev/null 2>&1; then ROAD_BACK="$ROAD_BACK$sid "
            else ROAD_YOUNG="$ROAD_YOUNG$sid "; fi
            continue
        fi
        slot_road_gate && continue
        case "$ROAD_STALE" in *" $sid "*)
            if sh "$TRANSPORT_SH" slot-up "$sid" >>"$LOG" 2>&1; then ROAD_BACK="$ROAD_BACK$sid "; fi
            ROADS_LOADED=0
            continue ;;
        esac
        if ! ip link show "$sif" >/dev/null 2>&1; then
            # несущая исчезла (демон упал). fallback=main требует ip rule -> table 1000, но mark-core
            # ставил её на 100N при живой несущей; пустая 100N проваливает трафик в main=НАПРЯМУЮ,
            # игнорируя main-политику. Переигрываем — ТОЛЬКО когда правило реально устарело (0xN->100N),
            # иначе churn каждый тик. fallback=direct пустую 100N уже трактует как «напрямую» — цель.
            # Правило чиним ДО пробы (она идёт до 15 с, и всё это время трафик выхода шёл бы напрямую), а объявляем падение ПОСЛЕ:
            # демон, упавший сам, проба обычно поднимает тем же тиком — и пара писем «недоступен»/«снова работает» о минуте,
            # которую никто не заметил, была бы шумом. Не поднялся — проба объявила эпизод сама (noanswer), `gone` её не дублирует.
            _sgone=0
            slot_map "$sid" || continue
            if [ "$sfb" != direct ] && slot_rules_show | grep -qE "fwmark $SM_MARK(/\S+)? lookup $SM_TABLE( |$)"; then
                _sgone=1
            fi
            # THE EXIT RIDES A ROAD THAT SHAKES HANDS AND CARRIES NOTHING (the cheap check above let it through). The return probe
            # goes THROUGH that road: it failed, armed the server's backoff (up to 30 min) and recorded «the server does not
            # answer» — from the SECOND tick of a silent road on, so the exit was protected for one tick only and then waited out
            # a backoff after the road came back (review s.123, round 4; «handshake passes, data is cut» is the measured WARP
            # failure on a filtering ISP — a steady state there, not a two-minute window). The road is asked by the result first
            # — only when the probe would really run now (no boot window, no backoff in flight): otherwise it costs nothing.
            if ! slot_boot_window && ! slot_retry_wait "$sid" "$st" && ! go_defer_wait "slot$sid" && rider_road_gate "$sid" probe; then
                _sroad=$_rof
                # A line in the log and the mail — once per episode (the log lives in RAM and nobody rotates it): an exit taken
                # down a tick ago is declared already, one that fell by itself is not.
                [ -f "$SLOT_DOWN.$sid" ] || log "slot-health: awg-выход №$sid снят, а его дорога (выход №$_sroad) рукопожатие держит, но ничего не везёт → возврат не пробую, сервер не сужу"
                slot_fail_event "$sid" "$scfg" "$sfb" "road:$_sroad" "$st"
                continue
            elif [ "$?" = 2 ]; then
                continue
            fi
            slot_awg_return "$sid" "$scfg" "$sfb" "$st" || continue
            [ "$_sgone" = 1 ] && ! ip link show "$sif" >/dev/null 2>&1 && [ ! -f "$GO_DEFER.slot$sid" ] && slot_fail_event "$sid" "$scfg" "$sfb" gone "$st"
            if ip link show "$sif" >/dev/null 2>&1; then ROAD_BACK="$ROAD_BACK$sid "; fi   # back in this tick — its riders are told below
            continue
        fi
        _age=$(slot_hs_age "$sif")
        if [ "$_age" -lt "$HS_DEAD" ]; then              # выход жив — не трогаем; пауза возврата больше не нужна
            rm_if "$SLOT_RETRY.$sid" "$GO_DEFER.slot$sid"
            # …но ЖИВОЙ awgN без маршрута в 100N (поднят, а не достроен: проба, убитая посреди, гонка с панелью) по рукопожатию не
            # отличить от рабочего — keepalive держит его свежим, и выход навсегда остался бы на запасном пути (ревью с.93, круг 2).
            # slot-up идемпотентен: несущую не пересоздаёт, только кладёт маршрут и правила.
            slot_map "$sid" || continue; _wd_table=$SM_TABLE
            if ! ip route show table "$_wd_table" 2>/dev/null | grep -q '^default'; then   # not-wan: несущая СЛОТА (table 100N)
                log "slot-health: awg-выход №$sid жив, но маршрута в table $_wd_table нет — достраиваю (slot-up)"
                sh "$TRANSPORT_SH" slot-up "$sid" >>"$LOG" 2>&1
                # without the route its riders went past it: it carries them from this tick on — when the route IS there now.
                # A slot-up that keeps failing must not give them «вердикт следующим тиком» on every tick: a rider with a dead
                # handshake would never be taken down, its traffic standing in a dead tunnel (review s.127).
                if ip route show table "$_wd_table" 2>/dev/null | grep -q '^default'; then ROAD_BACK="$ROAD_BACK$sid "; fi   # not-wan: несущая СЛОТА (table 100N)
            fi
            # THIS EXIT WAS FOUND SILENT AS A ROAD (road_down's mark, left when a silent rider had it asked): alive by its
            # handshake, it is asked by the result while the mark stands — nothing came back: its own episode is declared (once),
            # and it is NOT taken down (see slot_fail_event `silent`); it carries again — the mark goes, the episode is closed.
            if [ -f "$ROAD_SILENT.$sid" ]; then
                if road_down "$sid" probe; then
                    road_silent_own "$sid" "$scfg" "$sfb" "$st" "рукопожатие свежее (${_age}с), а запросы через него остаются без ответа"
                    continue
                elif [ "$?" = 2 ]; then
                    continue
                fi
                rm -f "$ROAD_SILENT.$sid"
                road_repick_close "$sid"
                ROAD_BACK="$ROAD_BACK$sid "   # it carries again as of this tick
            fi
            slot_back_event "$sid" "$scfg"
            continue
        fi
        judge_digest "$st" "$scfg"   # the handshake is dead: what is asked from here on (the road, the teardown) is about THIS file
        # A CARRIER THAT IS SECONDS OLD HAS NOT BEEN ASKED YET (slot_young): no handshake on it at all, and its daemon was
        # started moments ago — by the panel, a changed road, a WARP job. No verdict now; the next tick judges a carrier that has
        # been asking its server for two minutes.
        if [ "$_age" -ge 999999 ] && slot_young "$sid"; then
            log "slot-health: awg-выход №$sid ($scfg): несущей ${SLOT_AGE}с, первого рукопожатия ещё не было — судить рано, вердикт следующим тиком"
            ROAD_YOUNG="$ROAD_YOUNG$sid "
            continue
        fi
        # ITS ROAD CAME BACK IN THIS VERY TICK (the roads go first): the handshake is as old as the road's outage and says nothing
        # about the server yet — with the road carrying, the keepalive renews it within seconds. No verdict now: the next tick
        # judges an exit whose road has carried for two minutes (and blames the server then, if it is still silent).
        if [ -n "$_sroad" ]; then
            case "$ROAD_BACK" in *" $_sroad "*)
                log "slot-health: awg-выход №$sid ($scfg): рукопожатию ${_age}с, но его дорога (выход №$_sroad) вернулась этим же тиком — сервер не сужу, вердикт следующим тиком"
                continue ;;
            esac
        fi
        # БЕЗ KEEPALIVE ВОЗРАСТ РУКОПОЖАТИЯ — НЕ СВИДЕТЕЛЬСТВО. WireGuard обновляет рукопожатие, лишь когда через туннель идут
        # пакеты; у выхода без трафика (привязок нет, устройство спит) возраст растёт линейно, и мы гасили ЖИВОЙ выход с письмом
        # «сервер не отвечает» — по кругу, каждые пару минут (замер 10.09.2026 на BE3600 тестера: исправный awg0 резервом рос
        # так же). Keepalive выходу ставит плагин при подъёме (transport-awg.sh slot_keepalive); без него живёт выход, поднятый
        # прежней версией. Такому — ОДИН идемпотентный slot-up за загрузку (тёплый путь плагина включит keepalive; пакет уйдёт
        # сразу, и истёкшие ключи обновятся), вердикт — следующим тиком. Не чаще раза: slot-up сбрасывает conntrack, и
        # несработавший `awg set` иначе превратился бы в сброс соединений каждые две минуты — такой выход просто не судим.
        # «Не годен» = нет вовсе ИЛИ длиннее нашего (при 100–120 с возраст без трафика доходит до 120 + keepalive ≥ HS_DEAD) —
        # тот же предикат, что у плагина (transport-awg.sh slot_keepalive: он такое опускает до SLOT_KEEPALIVE = SLOT_KA_MAX).
        if $WG show "$sif" persistent-keepalive 2>/dev/null | awk -v cap="$SLOT_KA_MAX" '$2=="off" || $2+0>cap {f=1} END {exit !f}'; then
            _ska="/tmp/enodia-slot-ka.$sid"
            if [ ! -f "$_ska" ]; then
                : > "$_ska"
                log "slot-health: awg-выход №$sid ($scfg): рукопожатию ${_age}с, но keepalive нет (или длиннее ${SLOT_KA_MAX}с) — без трафика это норма; переподнимаю на месте (плагин поставит keepalive; если ключ занят — откажет, причина строкой ниже), вердикт — следующим тиком"
                [ -f "$TRANSPORT_SH" ] && sh "$TRANSPORT_SH" slot-up "$sid" >>"$LOG" 2>&1
            fi
            continue
        fi
        # THE EXIT IS SILENT WHILE ITS ROAD'S HANDSHAKE IS STILL YOUNG (the check above let it through): before blaming the server
        # the road is asked by the result (road_down … probe) — the verdict and the words are those of a road that is down.
        slot_road_gate probe && continue
        # несущая поднята, но handshake мёртв (сервер слота лёг) → трафик группы блэкхолит в дохлый
        # туннель. Гасим несущую (transport.sh slot-down: down awgN + mark-core -> fallback).
        # В БУТ-ОКНЕ ДЕЛАЕМ БЕЗОПАСНУЮ ПОЛОВИНУ, А НЕ НИЧЕГО (ревью 3, 06.09.2026). Прежняя правка
        # выходила `continue` ДО всякого действия — и мёртвая несущая слота оставалась в table 100N
        # блэкхолом на все ~3 минуты до честного тика, против инварианта «оставленный маршрут =
        # БЛЭКХОЛ вместо fail-open». Гасим (fallback заработает сразу), а откладываем ровно то, что
        # и должно ждать: ВЕРДИКТ человеку — письмо о падении выхода.
        log "slot-health: awg-выход №$sid ($scfg) мёртв (handshake ${_age}с) → гашу несущую → fallback=$sfb"
        if slot_boot_window; then
            slot_down_confirmed "$sid" "$st" "$scfg" || continue
            slot_retry_arm "$sid" "" "$st"
            log "slot-health: идёт бут — письмо о выходе №$sid откладываю до тика после грейса (его скажет первая проба возврата)"
            continue
        fi
        slot_down_confirmed "$sid" "$st" "$scfg" || continue
        slot_retry_arm "$sid" "" "$st"
        slot_fail_event "$sid" "$scfg" "$sfb" "hs:$_age" "$st"
    done
    [ ! -f "$MARK_CORE" ] || sh "$MARK_CORE" slot-repair >>"$LOG" 2>&1
}

# ВЫХОД ИЗ ТИКА, который НЕ теряет свип доп-выходов. ГРАБЛЯ (ревью 04.08.2026): сам свип стоял
# ОДИН РАЗ в самом низу файла, а ветка tunnel-транспорта (.transport != awg — то есть ВСЕ альты,
# ради которых выходы и заводят) кончается `exit 0` в КАЖДОМ из семи путей ⇒ при активном
# xray/hy2/byedpi/zapret доп-выходы не сторожились ВООБЩЕ: дохлая несущая слота держала трафик
# группы/устройства в блэкхоле до ребута или ручного клика в панели, хотя код сторожа для этого
# написан и работает. Здесь свип идёт ПОСЛЕДНИМ (как и раньше — после всех решений по основному
# транспорту), поэтому порядок действий не меняется. Ветки «интернета нет вообще» и boot-grace
# выходят обычным `exit 0` НАМЕРЕННО: без аплинка egress-пробы слотов провалятся все разом, и
# свип погасил бы живые выходы + прислал по письму на каждый. ИСКЛЮЧЕНИЕ — снятый грейс
# (boot_grace_waived): такой тик доходит сюда до 180 с аптайма, и свипы обязаны это знать —
# прогрев доменов в этом окне пропускается (heal только что прогрел сам), свипы слотов и DoH
# идут (слот с накопителя тут и поднимется, у DoH свой троттл и гейт авто-режима).
# ПЕРИОДИЧЕСКИЙ ПРОГРЕВ ДОМЕННЫХ ПРАВИЛ. Наборы enodia_list/enodia_bypass наполняет dnsmasq в момент,
# когда САМ резолвит домен. Там, где клиенты спрашивают наш dnsmasq, набор пополняется даром — и
# эта функция ничего не меняет. А там, где клиенты ходят мимо (свой AdGuard Home или Pi-hole на
# NAS, DoH в браузере, DNS вписан руками), наполнителей ровно два: прогрев при добавлении правила
# и прогрев на буте. Между ними адреса протухают по TTL и переезжают у CDN, а обновить их некому,
# и правило тихо перестаёт действовать — на ВСЕХ устройствах разом.
# Своей cron-строки не заводим (как у usb-offload): тик сторожа и так ходит каждые 2 минуты,
# троттл дешевле отдельного расписания. WARM_TRIES=1 — без повторов и пауз: свипу надо освежить
# адреса, а не дождаться демона, и задерживать тик на секунды за домен нельзя (следующий встанет
# на локе). Живёт в finish() СОЗНАТЕЛЬНО: сюда не попадают ветки «интернета нет» и boot-grace, а
# без аплинка резолв всё равно провалится и только сожжёт время тика. Тик со СНЯТЫМ грейсом сюда
# доходит — и прогрев пропускает по аптайму: heal прогрел домены секунды назад (5.16), второй
# шторм nslookup на буте ничего не освежит.
domain_warm_sweep() {
    [ -f "$ENODIA_DIR/domain.sh" ] || return 0
    # Отметку пишет и heal (5.16) — прогрев там и тут ОДНА операция, так что троттл ниже сам по
    # себе закрывает бутовое окно. Гейт по аптайму оставлен вторым рубежом: он честно говорит, что
    # тик со СНЯТЫМ грейсом (uptime < 180) греть не должен, даже если отметки почему-то нет.
    # Uptime is monotonic: if $up already passed BOOT_GRACE at tick start, skip re-querying uptime_s — unless it is the word
    # «unknown» (999999999, clock-lib.sh): a read that failed at tick start says nothing about the grace, ask again.
    { [ "${up:-0}" -ge "$BOOT_GRACE" ] 2>/dev/null && [ "$up" != 999999999 ]; } || [ "$(up_secs)" -ge "$BOOT_GRACE" ] || return 0
    [ "$(stamp_age "$DOMWARM_STAMP")" -ge "$DOMWARM_INTERVAL" ] || return 0
    date +%s > "$DOMWARM_STAMP"
    _dw=$(WARM_TRIES=1 sh "$ENODIA_DIR/domain.sh" warm 2>&1)
    # В лог — только когда есть что сказать: в норме верб печатает одну строку «выполнен».
    case "$_dw" in
        *"не попал"*|*ПЕРЕПОЛНЕН*|*"не ответил"*)
            log "domain-warm: $(printf '%s' "$_dw" | tr '\n' ' ')" ;;
    esac
}

# ПЕРИОДИЧЕСКАЯ ЖИВОСТЬ АВТО-DoH. Политика, троттл и сам откат — в doh-lib.sh (второй копии тут
# нет), мы только зовём и рассказываем человеку. Живёт в finish() по той же причине, что и прогрев
# доменов: сюда не попадают ветки «интернета нет вообще» и boot-grace, а без аплинка проба
# провалилась бы вслепую и выключила бы исправный резолвер на час. Keepalive выше (doh_want +
# doh_start) отвечает на «демон упал», эта строка — на «демон жив, а ответов нет»: разные вопросы,
# и второй до 09.08.2026 не задавал никто. Старая установка без doh-lib → команды нет → no-op.
# РЕЗОЛВЕР МИМО НЕСУЩЕЙ, ПОКА ТА ПОД ПОДОЗРЕНИЕМ. Политика и сами правила — в doh-lib.sh (второй
# копии тут нет), мы только зовём в двух точках вердикта (несущая усомнилась / снова везёт) и
# рассказываем человеку. ЗАЧЕМ: при «Шифрованном DNS» upstream у dnsmasq ровно один и он сам
# заперт маркой в несущую ⇒ мёртвая несущая = дом без DNS, а конфиг по имени без DNS не поднять
# (замерено 14.08.2026: 10+ минут без DNS при живом WAN). Старая установка без doh-lib → no-op.
doh_follow_carrier() {   # $1 = suspect|ok
    command -v doh_untunnel >/dev/null 2>&1 || return 0
    if [ "$1" = suspect ]; then
        doh_untunnel && carrier_dns_refresh && log "DoH: несущая под подозрением — резолвер уведён МИМО неё (шифрование сохранено, DNS дома жив)"
    else
        # Код 2 = несущая везёт, а резолвер ЧЕРЕЗ неё не отвечает (VPS не достаёт до резолвера):
        # библиотека вернула его мимо и молчит бэкофф — человеку об этом сказать обязаны мы.
        doh_retunnel; case $? in
            0) carrier_dns_refresh; log "DoH: несущая снова везёт — резолвер вернулся в туннель" ;;
            2) log "DoH: несущая везёт, а резолвер ЧЕРЕЗ неё не отвечает — остаётся мимо неё (шифрование сохранено), повтор через $(( ${DOH_RETUNNEL_BACKOFF:-1800} / 60 )) мин" ;;
        esac
    fi
    return 0
}

doh_health_sweep() {
    command -v doh_health_tick >/dev/null 2>&1 || return 0
    # Идёт смена транспорта: DNS сейчас переставляют штатно, и проба в этом окне читается как
    # отказ резолвера (тот же гард и по той же причине стоит в slot_health_sweep).
    [ -e "$SWITCH_LOCK" ] && return 0
    if command -v doh_exit_tick >/dev/null 2>&1; then doh_exit_tick >>"$LOG" 2>&1; fi
    # ГЕЙТ АПЛИНКА передаём ФУНКЦИЕЙ, а не флагом: политика живёт в doh-lib, а «жив ли аплинк»
    # умеет считать только сторож. Нужен потому, что обещание «в finish() не попадают ветки
    # „интернета нет“» держится не везде: у zapret health чисто локальный (nfqws жив), и при
    # аварии У ПРОВАЙДЕРА тик доходит сюда с ПРОЙДЕННЫМ health — проба валится, и через два
    # тика мы выключили бы исправный резолвер на час. wan_probe_ok платный (curl 4 с), поэтому
    # doh-lib зовёт его ТОЛЬКО когда проба уже провалилась. inet_reachable брать нельзя: он
    # ведёт счётчики эпизода wan-down и слал бы письма про провайдера из DNS-ветки.
    # ПОРТ DoT — ПЕРВЫМ: выбран DoT, а порт 853 текущим путём не проходит (у альт-выхода его не выпускает
    # сервер, 443 идеален — замер 09.09.2026) ⇒ doh-lib переводит прокси на DoH того же резолвера, а раз в
    # час пробует вернуть DoT. Раньше проверки резолвера: судить о нём надо уже на рабочем порте. Событие в
    # журнал пишет сама библиотека (владелец переезда), здесь — строка лога сторожа.
    if command -v doh_port_tick >/dev/null 2>&1; then
        doh_port_tick wan_probe_ok; case $? in
            3) log "DoH: DoT текущим путём не отдаёт имён, а DoH того же резолвера отдаёт — шифрованный DNS переведён на DoH" ;;
            4) log "DoH: DoT снова отдаёт имена — шифрованный DNS вернулся на выбранный DoT" ;;
            # Повтор — не на следующей сверке, а через DOH_DOT_RETRY (бэкофф doh_port_tick; ревью ветки, круг 3).
            5) log "DoH: DoT текущим путём не отдаёт имён, и DoH того же резолвера тоже — остаюсь на DoT, следующая попытка переезда — через $(( ${DOH_DOT_RETRY:-3600} / 60 )) мин" ;;
            # The QUIC level (DoQ/DoH3 → a rung on the other TLS stack): which protocols — the library's labels (doh_proto_label).
            # From a rung that went mute in its turn (DOH_LV_FROM — doh-lib.sh::doh_lv_fallback): both protocols are named.
            6) if [ -n "${DOH_LV_FROM:-}" ]; then
                   log "DoH: ни $(doh_proto_label "$(doh_proto)"), ни $(doh_proto_label "$DOH_LV_FROM") текущим путём не отдают имён, а $(doh_proto_label "$(doh_proto_now)") того же резолвера отдаёт — шифрованный DNS переведён на $(doh_proto_label "$(doh_proto_now)")"
               else
                   log "DoH: $(doh_proto_label "$(doh_proto)") текущим путём не отдаёт имён, а $(doh_proto_label "$(doh_proto_now)") того же резолвера отдаёт — шифрованный DNS переведён на $(doh_proto_label "$(doh_proto_now)")"
               fi ;;
            7) log "DoH: $(doh_proto_label "$(doh_proto)") снова отдаёт имена — шифрованный DNS вернулся на выбранный протокол" ;;
            # «Other rungs», not «below»: since round 2 a mute bottom rung tries the live rungs ABOVE it too (doh_lv_up).
            8) log "DoH: $(doh_proto_label "$(doh_proto_now)") текущим путём не отдаёт имён, и другие ступени тоже — остаюсь как есть, следующая попытка переезда — через $(( ${DOH_QUIC_RETRY:-3600} / 60 )) мин" ;;
        esac
    fi
    # ODoH — та же сверка для посредника: ретранслятор молчит ⇒ другой, затем DoH напрямую к цели; с отката раз в DOH_ODOH_RETRY —
    # обратно на ODoH. Какая ступень сработала, пишет в журнал панели сама библиотека (doh_odoh_event), здесь — строка лога сторожа.
    if command -v doh_odoh_tick >/dev/null 2>&1; then
        doh_odoh_tick wan_probe_ok; case $? in
            3) log "DoH: ODoH не отдавал имён — переключился на следующую ступень (другой ретранслятор или DoH напрямую к цели)" ;;
            4) log "DoH: ретранслятор снова отвечает — шифрованный DNS вернулся на ODoH" ;;
            7) log "DoH: имена через несущую не идут, а мимо неё идут — резолвер уведён МИМО неё (шифрование сохранено, DNS дома жив)" ;;
            # 6 — the ladder found nothing alive recently and waits (doh_odoh_tick): nothing changed, nothing to log every tick.
            5) log "DoH: ODoH не отдаёт имён ни через один ретранслятор, и DoH к цели тоже — DNS остаётся как есть, следующая попытка — через $(( ${DOH_ODOH_RETRY:-900} / 60 )) мин" ;;
        esac
    fi
    doh_health_tick wan_probe_ok; _dhr=$?
    [ "$_dhr" = 0 ] && return 0
    if [ "$_dhr" = 2 ]; then
        log "DoH (авто): карантин истёк — пробую включить шифрованный DNS снова"
        return 0
    fi
    log "DoH (авто): резолвер перестал отвечать — вернул обычный DNS, авто-режим не трогаю час"
    [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "doh-auto-off" 3600 \
        "BE7000: шифрованный DNS не отвечает — вернул обычный" \
"Роутер сам включал шифрованный DNS (DoH), пока туннель не используется. Резолвер перестал
отвечать: имена не резолвились, и из-за этого не открывались даже те сайты, что работают напрямую.
DNS возвращён на обычный ($DOH_PLAIN_DNS1 / $DOH_PLAIN_DNS2), интернет должен заработать сразу.
Через час роутер попробует включить шифрованный DNS снова. Если это повторяется — смените
резолвер в панели (Сеть → Шифрованный DNS) или выключите там авто-режим." >/dev/null 2>&1
    return 0
}

# THE ECM DELAY BY THE FACT (nfq-platform.sh, BE7000: vendor ECM took a wired client's flow before its ClientHello). zapret.sh's
# bricks raise it as they wire a queue and `release` gives it back, but the knob is debugfs — an ECM reload resets it under a live
# queue — and an intent-gated teardown skips release. One level-triggered look per tick puts it right; a router without the knob
# leaves before any lock. In the log only what the platform says: a change, or once per episode that it could not look.
ecm_sweep() {
    [ -f "$ENODIA_DIR/nfq-platform.sh" ] || return 0
    _ecs=$(sh "$ENODIA_DIR/nfq-platform.sh" ecm-sync 2>&1)
    [ -z "$_ecs" ] || log "ecm: $(printf '%s' "$_ecs" | tr '\n' ' ')"
}

# Wired LAN TSO (net-tune.sh wired-tso): measured on AX3600 (04.12.2026) that both a link flap (ip link down/up) and
# /etc/init.d/network restart reset tcp-segmentation-offload back to on. Level-triggered by the live ethtool value (verb
# `wired-tso wired`: 0 = off/nothing to do, 3 = drifted back to on), not merely the flag; runs in finish() so both VPN-on
# and VPN-off ticks keep wired ports off without triggering a firewall repair / conntrack flush on cable replug.
wired_tso_sweep() {
    local _wts _wt_tried=${WIRED_TSO_TRIED:-/tmp/enodia-wired-tso.tried}
    # The wired check retires VLAN-parent state before it can report drift.
    if [ ! -f "$ENODIA_STATE/.wired-tso-off" ] && [ ! -f "$ENODIA_STATE/.wired-tso-orig" ]; then
        [ ! -f "$_wt_tried" ] || rm -f "$_wt_tried"
        return 0
    fi
    [ -f "$ENODIA_DIR/net-tune.sh" ] || return 0
    sh "$ENODIA_DIR/net-tune.sh" wired-tso wired >/dev/null 2>&1
    case "$?" in
        0) [ ! -f "$_wt_tried" ] || rm -f "$_wt_tried"; return 0 ;;
        3) : ;;
        *) return 0 ;;
    esac
    if [ -f "$_wt_tried" ] && [ "$(stamp_age "$_wt_tried")" -lt "$NONVPN_RETRY" ]; then return 0; fi
    if _wts=$(sh "$ENODIA_DIR/net-tune.sh" wired-tso apply 2>&1); then
        [ ! -f "$_wt_tried" ] || rm -f "$_wt_tried"
        [ -z "$_wts" ] || log "$_wts"
    else
        [ -f "$_wt_tried" ] || log "wired-tso: $(printf '%s' "$_wts" | tr '\n' ' ')"
        date +%s > "$_wt_tried" 2>/dev/null
    fi
}

# Reap stale temporary road-probe rules (pref 88 / pref 51) left behind by an OOM-killed check.
# Reuses `_crp_rules` already read by `carrier_rule_present`, so a normal minute spawns zero extra processes.
road_probe_sweep() {
    [ -f "$ENODIA_DIR/road.sh" ] || return 0
    _rps=${_crp_rules:-}
    [ -n "$_rps" ] || _rps=$(slot_rules_show) || return 0
    case "$NL$_rps" in
        *"${NL}88:"*|*"${NL}51:"*) sh "$ENODIA_DIR/road.sh" probe-reap >/dev/null 2>&1 ;;
    esac
}

# Порядок НЕ произволен: живость DNS проверяем ДО прогрева доменов. Прогрев БЕЗУСЛОВНО
# переставляет свой часовой штамп, и на тике отката он сжёг бы слот, резолвя через резолвер,
# который следующей же строкой признаётся мёртвым, — правила по доменам остались бы на протухших
# адресах ещё на час. Обратной зависимости нет: проба резолвера от прогрева не зависит.
# A failed AWG probe cleanup leaves a marker even on installs without roads or WARP.
# Terminal sweeps can block on DNS. Release the tick's switch lock before they start.
finish() { wd_switch_drop; slot_health_sweep; doh_health_sweep; domain_warm_sweep; ecm_sweep; wired_tso_sweep; road_probe_sweep; [ ! -d "${WD_PID%/*}/enodia-awg-try.d" ] || sh "$ENODIA_DIR/transport-awg.sh" try-reap >/dev/null 2>&1; exit "${1:-0}"; }

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

# tsw <транспорт> — ЕДИНСТВЕННЫЙ способ тика сменить транспорт. Флаг `.vpn-off` тик проверяет в начале, но человек может нажать
# «Отключить VPN», пока идёт фолбэк или cross: оркестратор тогда откажет сам (автомат флаг не снимает, а выключение, пришедшее
# по ходу подъёма, доводит владельцем — transport.sh::vpn_off_won). Тик же, дойди он до своей ветки «переход не удался», послал
# бы письмо о прямом режиме и записал FAILED про VPN, выключенный вручную. Уходим МОЛЧА — через finish(), как тик, заставший
# флаг в начале (хвост (7) ревью dev233).
tsw() {
    [ "$TRANSPORT" != masque ] || wd_masque_guard "$3"
    # Ручная смена идёт ПРЯМО СЕЙЧАС (лок появился после начала тика) — она побеждает: cross поверх неё переписал бы выбор человека.
    if [ "$WD_SWL" != 1 ] && [ -e "$SWITCH_LOCK" ]; then log "идёт смена транспорта (лок) — смену на $1 не делаю, тик дальше не ведёт"; finish; fi
    sh "$TRANSPORT_SH" switch "$1" ${2:+"$2"} >>"$LOG" 2>&1; _tswrc=$?
    off_bail "смены на $1"
    [ "$_tswrc" != 10 ] || return 0   # The carrier committed despite a replay warning.
    return "$_tswrc"
}
# ПОДЪЁМ НЕСУЩЕЙ СТОРОЖЕМ (`transport.sh up` — первый подъём и переподъём awg0) — ПОД ЛОКОМ СМЕНЫ ТРАНСПОРТА. `switch` берёт лок
# сам, а `up` — нет, и подъём на десятки секунд шёл без него. ГРАБЛЯ (BE7000 02.10.2026): сторож поднимал xray после аварии
# провайдера, человек в ту же минуту переключил панелью на AmneziaWG — `switch` погасил xray ДО того, как подъём дописал пидфайлы,
# и xray с hev остались жить сиротами при `.transport=awg`. Закончись подъём позже — он переписал бы флаг и маршрут, то есть
# отменил бы ручной выбор. Лок создаём АТОМАРНО (`set -C`: busybox ash умеет, замер BE7000) и кладём в него свой пид — по нему
# панель отличает живого держателя и ЖДЁТ его (cgi-bin/action hold_switch), а не идёт поверх. Снимает и ловушка выхода тика.
# Лок занят — ручная смена идёт сейчас, и она побеждает: тик уходит.
WD_SWL=0
wd_switch_take() {   # $1 — что собирались делать (в лог)
    [ "$WD_SWL" != 1 ] || return 0
    # Метка держателя — потомкам (подъём несущей): тик унесут `kill -9`, а их работу лок обязан держать дальше (daemon-lib.sh).
    if ( set -C; echo $$ > "$SWITCH_LOCK" ) 2>/dev/null; then WD_SWL=1; switch_holder_mark; return 0; fi
    log "идёт смена транспорта (лок) — $1 не делаю, тик дальше не ведёт"
    finish
}
wd_switch_drop() { [ "$WD_SWL" = 1 ] && rm -f "$SWITCH_LOCK" 2>/dev/null; WD_SWL=0; return 0; }
wd_alt_failover() {
    [ "$1:$TRANSPORT" != masque:masque ] || wd_masque_guard
    if [ "$1" = trusttunnel ]; then _wd_tt_profile=$(cat "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null); fi
    sh "$TRANSPORT_SH" failover "$1" >>"$LOG" 2>&1; _wd_fo_rc=$?
    case "$1:$_wd_fo_rc" in masque:4|trusttunnel:4|hy2:4|xray:4|byedpi:4) finish ;; esac
    return "$_wd_fo_rc"
}
# A panel selection can complete between a failed probe and escalation.
wd_tt_escalate() {
    wd_switch_take "эскалацию TrustTunnel"
    off_bail "проверки TrustTunnel"
    if [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null)" != trusttunnel ] ||
        [ "$(cat "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null)" != "$_wd_tt_profile" ] ||
        sh "$TRANSPORT_SH" health trusttunnel >>"$LOG" 2>&1; then
        wd_switch_drop; finish
    fi
}
wd_masque_choice() {
    stat -c '%i:%Y' "$ENODIA_STATE/.transport" "$ENODIA_STATE/.masque-options" 2>/dev/null
}
wd_masque_guard() {
    [ "$WD_SWL" != 1 ] || return 0
    wd_switch_take "эскалацию WARP · MASQUE"
    wd_masque_check "$1"
}
wd_masque_check() {
    off_bail "проверки WARP · MASQUE"
    [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null)" = masque ] &&
        [ "$(wd_masque_choice)" = "$_wd_masque_choice" ] || finish
    [ "$1" != failback ] || return 0
    ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health masque >>"$LOG" 2>&1
    case "$?" in 0|4) finish ;; esac
}
# off_bail <что> — ТО ЖЕ для КАЖДОЙ долгой операции тика, а не только смены транспорта: перебор серверов (минуты), переподъём awg0,
# возврат несущей из прямого режима. Несущую при флаге плагин уже не поднимет (daemon-lib.sh::carrier_run), но тик после такой
# операции писал NORMAL/FAILOPEN, «встали на резерв» и событие «VPN восстановлен» про VPN, выключенный вручную (ревью ветки, круг 2).
off_bail() {
    [ -f "$ENODIA_STATE/.vpn-off" ] || return 0
    log "VPN выключили вручную посреди $1 — тик дальше не ведёт"
    finish
}

notify() {
    # $1 — тема, $2 — текст. Молчим, если уведомления выключены флагом
    # или notify.sh недоступен. notify.sh сам тихо выйдет, если почта ещё
    # не настроена (пустой notify.conf), так что watchdog от этого не падает.
    if [ -f "$NOTIFY_OFF" ]; then
        log "notify выключен флагом .notify-off — письмо не отправлено: '$1'"
        return
    fi
    [ -f "$NOTIFY" ] && sh "$NOTIFY" "$1" "$2" >>"$LOG" 2>&1
}

# То же письмо, но ЧЕРЕЗ обёртку событий: throttle по ключу + запись в «центр уведомлений» панели.
# notify() выше — прямой SMTP, без того и без другого, и для ПОВТОРЯЮЩЕГОСЯ повода это разом спам
# и слепая панель (письмо ушло, а в истории пусто). Нет обёртки (установка старше неё) — шлём как
# раньше: важное письмо не должно молча пропасть из-за порядка обновления файлов.
#
# ПОЧЕМУ ЧЕРЕЗ НЕЁ ИДУТ И РАЗОВЫЕ ПЕРЕХОДЫ (throttle 0). Падение VPN, уход на резерв и возврат —
# самые важные записи журнала, и панель прямо обещает их человеку («здесь появятся: падение VPN и
# уход на резерв, автооткат сервера»). Они звали notify() напрямую, то есть письмо уходило, а в
# истории роутера не оставалось НИЧЕГО — замерено на BE7000 18.08.2026: после импорта пришло письмо
# «VPN восстановлен», а файла `.events` на роутере не существовало вовсе. Троттл этим поводам не
# нужен и вреден (второе падение подряд — это НОВОСТЬ, а не спам): они и так edge-triggered по
# $STATE/$XSTATE, поэтому ключ есть, а окно 0 — почта ведёт себя ровно как раньше, журнал появился.
notify_ev() {   # $1 ключ, $2 throttle_sec, $3 тема, $4 текст
    if [ -f "$NOTIFY_EVENT" ]; then
        sh "$NOTIFY_EVENT" emit "$1" "$2" "$3" "$4" >/dev/null 2>&1
    else
        notify "$3" "$4"
    fi
}
# ПИСЬМО «ПРЯМОЙ РЕЖИМ» — РАЗ НА ЭПИЗОД АВАРИИ, а не на каждый переход в FAILED (хвост ревью с.96). У туннельных транспортов выход из
# FAILED молчит (письма «восстановлен» у них нет), и стойко мёртвый путь через hev давал письмо раз в 30–40 мин: истекла пауза —
# фаза 0 failover «встала» на свежем hev, тик спустя путь снова мёртв — «прямой режим». Эпизод открывает первое письмо; повтор внутри
# него идёт в журнал (notify-event пишет его ДО почтовых гейтов), а письмом — не чаще FAILOPEN_REMIND, напоминанием о затяжной беде.
# Закрывает эпизод письмо «VPN восстановлен» (вернулся AmneziaWG — vpn_ok_mailed) или ТИХОЕ восстановление, продержавшееся
# FAILOPEN_STABLE (vpn_ok_quiet на здоровом тике): короткое «встало» внутри цикла эпизод не закрывает. Отметки — в /tmp, возраст —
# аптайм (up_age): ребут начинает эпизоды заново, а скачок часов их не задевает.
VPN_DOWN_EP=/tmp/enodia-vpn-down.episode
VPN_OK_SINCE=/tmp/enodia-vpn-ok.since
# A «Выкл» move to AmneziaWG made inside a TOLD fall, before AmneziaWG had its first handshake: its «VPN восстановлен» is owed, and
# AmneziaWG's own branch pays it (or, if AmneziaWG never carried, tells its fall as a new one — review s.171 r3).
VPN_BACK_PENDING=/tmp/enodia-vpn-back.pending
FAILOPEN_STABLE=${FAILOPEN_STABLE:-1800}
FAILOPEN_REMIND=${FAILOPEN_REMIND:-86400}
failopen_mail() {   # $1 тема, $2 текст
    _fog=0; [ -f "$VPN_DOWN_EP" ] && _fog=$FAILOPEN_REMIND
    rm -f "$VPN_OK_SINCE" "$VPN_BACK_PENDING"; : > "$VPN_DOWN_EP"
    notify_ev "vpn-failopen" "$_fog" "$1" "$2"
}
vpn_ok_mailed() { rm -f "$VPN_DOWN_EP" "$VPN_OK_SINCE" "$VPN_BACK_PENDING"; }
vpn_ok_quiet() {
    [ -f "$VPN_DOWN_EP" ] || return 0
    _vos=$(cat "$VPN_OK_SINCE" 2>/dev/null)
    case "$_vos" in ''|*[!0-9]*) uptime_s > "$VPN_OK_SINCE"; return 0 ;; esac
    [ "$(up_age "$_vos")" -ge "$FAILOPEN_STABLE" ] && rm -f "$VPN_DOWN_EP" "$VPN_OK_SINCE" "$VPN_BACK_PENDING"
    return 0
}

# ВОЗВРАТ ДОМОЙ — ТОЖЕ СОБЫТИЕ. До 16.09.2026 его знал только лог сторожа: журнал держал уход на
# резерв (cross-switch, failover-ok), а возврата в нём не было НИКОГДА, и история переключений на
# экране «Резервирование» читалась бы как «уехали и не вернулись». КЛЮЧЕЙ ДВА: `failback` — возврат
# протокола (туннель→AmneziaWG, AmneziaWG→туннель), `failback-server` — возврат сервера AmneziaWG. Один ключ с
# разными окнами глушил письмо о возврате сервера отметкой возврата протокола, а журнал сливал оба в одну
# строку ×2 (ревью шага 3c-2, круг 2). Оба ключа панель знает (FO_EV_KEYS) и журнал красит «событием»
# (events.sh level_of). Событие зовут только на УСПЕХЕ, судя по факту, а не по попытке.
failback_event() {   # $1 transport|server, $2 подпись дома (имя протокола либо сервера)
    ip=$(ext_ip)
    if [ "$1" = server ]; then
        # Окно — как у серверного УХОДА (failover-ok, 1800 с): мигающий домашний сервер иначе слал бы письмо о возврате
        # каждые FAILBACK_INTERVAL, а об уходе — вдвое реже. Протокольный возврат — окном 0, как cross-switch.
        if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
            notify_ev "failback-server" 1800 "BE7000: VPN is back on the main server $2" \
"The main server $2 answers again — the router returned to it from the backup.
External IP now: ${ip:-unknown}."
        else
            notify_ev "failback-server" 1800 "BE7000: VPN вернулся на основной сервер $2" \
"Основной сервер $2 снова отвечает — роутер вернулся на него с резервного.
Внешний IP сейчас: ${ip:-неизвестен}."
        fi
    elif [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        notify_ev "failback" 0 "BE7000: back on the home protocol $2" \
"The home protocol $2 carries traffic again — the router returned to it from the backup.
External IP now: ${ip:-unknown}."
    else
        notify_ev "failback" 0 "BE7000: вернулись на домашний протокол $2" \
"Домашний протокол $2 снова везёт — роутер вернулся на него с резервного.
Внешний IP сейчас: ${ip:-неизвестен}."
    fi
}

# ОТКАТ ВЕРНУЛ ПРЕЖНИЙ ТУННЕЛЬ, И ОН СНОВА ВЕЗЁТ (хвост (8) ревью dev233). Туннель провалил пробу, сторож попробовал уйти на
# другой протокол (фолбэк «Выкл» на AmneziaWG либо cross лестницы), тот не поднялся, а откат оркестратора поднял прежний туннель —
# и его VPS за время перехода ожил. Тик остаётся на нём, но до 28.09.2026 молча: письма и события не было ни о провале пробы, ни
# о неудачном переходе, ни о перерыве связи на время смены — история переключений на экране «Резервирование» его не знала. Ключ
# `cross-rollback`: уровень — «работает, но не штатно» (глоб `*rollback` в events.sh), класс — переключения. Окно 1800 с, как у
# ухода на резерв: мигающий VPS иначе слал бы письмо на каждую попытку (их держит пауза лестницы, 10–30 мин).
revived_event() {   # $1 — подпись протокола, на который не ушли
    carrier_client_routing "$TRANSPORT" || return 1
    ip=$(ext_ip)
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        notify_ev "cross-rollback" 1800 "BE7000: $TLABEL carries traffic again — the move to $1 did not happen" \
"$TLABEL failed the health check, and the watchdog tried to move to $1 — it did not come up.
The rollback brought $TLABEL back, and it carries traffic again: its server apparently recovered
during the move. The connection was interrupted for the duration of the move.
External IP now: ${ip:-unknown}."
    else
        notify_ev "cross-rollback" 1800 "BE7000: $TLABEL снова везёт — переход на $1 не удался" \
"$TLABEL не прошёл проверку здоровья, и сторож попробовал перейти на $1 — тот не поднялся.
Откат вернул $TLABEL, и он снова везёт: похоже, его сервер ожил за время перехода. Связь на время
перехода прерывалась.
Внешний IP сейчас: ${ip:-неизвестен}."
    fi
}

# «VPN ВОССТАНОВЛЕН» — ONE EVENT FOR BOTH SIDES. Until 26.10.2026 only the AmneziaWG branch wrote it: a tunnel (Xray, Hysteria2,
# ByeDPI) back from direct mode turned NORMAL in silence, and the BE6500 tester's notification centre showed falls without a single
# return. One text; the first line says WHAT confirmed the return ($1 ru, $2 en), the second what came back ($3/$4; default — the
# VPN routing and DNS through the tunnel, which a carrier that does not mark has none of).
vpn_restored_event() {   # $1 подтверждение (ru), $2 (en), [$3 что вернулось (ru), $4 (en)]
    ip=$(ext_ip)
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        notify_ev "vpn-restored" 0 "BE7000: the VPN is back" \
"$2
${4:-VPN routing and DNS through the tunnel are restored.}
External IP: ${ip:-unknown}."
    else
        notify_ev "vpn-restored" 0 "BE7000: VPN восстановлен" \
"$1
${3:-Вернул VPN-роутинг и DNS через туннель.}
Внешний IP: ${ip:-неизвестен}."
    fi
    vpn_ok_mailed   # эпизод аварии закрыт письмом: следующее падение — снова письмо
}
# …AND A MOVE THAT ENDS A TOLD FALL SAYS IT TOO. The cross branches and the AmneziaWG reserve sweep write NORMAL themselves, so the
# next tick's healthy branch reads NORMAL and stays silent: a fall told by «VPN упал» got no «VPN восстановлен», and its episode
# closed quietly after FAILOPEN_STABLE (AX3600 30.10.2026: vpn-failopen 23:24, a cross to AmneziaWG 23:34 — the journal said
# nothing). Only with the episode OPEN: a move at the first failure told no fall — its own event (cross-switch, failover-ok) is the word.
# A healthy tick since (VPN_OK_SINCE — the quiet return counting to FAILOPEN_STABLE) means that fall is already back: a new failure
# a move ends at its first tick told nothing, and its own event is the word (review s.171 r1).
told_fall_back() {   # $1 what carries now (ru), $2 (en)
    [ -f "$VPN_DOWN_EP" ] || return 0
    [ -f "$VPN_OK_SINCE" ] && return 0
    vpn_restored_event "Сторож перешёл на $1 — трафик снова идёт через VPN." "The watchdog moved to $2 — traffic goes through the VPN again."
}

# ВЫБРАН ТРАНСПОРТ, КОТОРОГО НА РОУТЕРЕ НЕТ. Повод общий у обеих веток ниже (tunnel и awg), потому
# и текст ОДИН: для человека разница между «Xray» и «AmneziaWG» здесь только в имени, а вопрос тот
# же — бэкап настроек переносит выбор сервера и правила, но не программы. Ключ тоже общий: два
# письма об одном и том же за сутки не нужны.
transport_missing_event() {   # $1 — человекочитаемое имя транспорта
    ks_emit
    if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
        notify_ev "transport-missing" 86400 \
            "BE7000: a VPN is selected, but its component is not installed" \
"The router settings select transport $1, but the program itself is not on the router — this is
what a move looks like: a settings backup carries the server choice and the rules, but not the
programs (they are two orders of magnitude heavier).
${KS_EN:-Right now the router works DIRECTLY: the internet is there, listed sites bypass the VPN.}
What to do: open the panel at :8088 → «Components» and install $1 — everything comes up by
itself after that, the settings are already in place."
        return
    fi
    notify_ev "transport-missing" 86400 \
        "BE7000: VPN выбран, но компонент не установлен" \
"В настройках роутера выбран транспорт $1, но самой программы на роутере нет — так бывает после
переезда: бэкап настроек переносит выбор сервера и правила, а программы (они на два порядка
тяжелее) не переносит.
${KS_RU:-Роутер сейчас работает НАПРЯМУЮ: интернет есть, сайты из списка идут мимо VPN.}
Что сделать: откройте панель :8088 → «Компоненты» и поставьте $1 — дальше всё поднимется само,
настройки уже на месте."
}

ext_ip() { probe_ext_ip "" 5; }

# Режим failover: off|sticky|home. Нет файла/мусор → sticky (ВКЛ по умолчанию).
fo_mode() {
    _wd_rtrim "$FAILOVER_MODE_FILE"; m=$_wrt_v
    case "$m" in off|sticky|home) printf '%s' "$m" ;; *) printf 'sticky' ;; esac
}
# СМЕНА РЕЖИМА РЕЗЕРВИРОВАНИЯ — НОВАЯ ПОПЫТКА. Паузу (отметка попытки + лестница бэкоффа) у туннеля копят ДВЕ ветки — лестница
# резервов и фолбэк режима «Выкл» на AmneziaWG, — и она переживала смену режима: «Резерв» → «Выкл» не давал фолбэка до конца
# чужой паузы, «Выкл» → «Резерв» ждал до 30 мин (ревью dev233, круг 3). Человек сменил режим — он ждёт действия СЕЙЧАС.
# Владелец один — тик (он и копит паузу), а не CGI: режим меняет и импорт бэкапа. Первое знакомство (пустой /tmp) — не смена.
fo_mode_note() {
    _fmn=$(cat "$FO_MODE_SEEN" 2>/dev/null)
    [ "$_fmn" = "$1" ] && return 0
    echo "$1" > "$FO_MODE_SEEN"
    [ -n "$_fmn" ] || return 0
    rm -f "$FAILOVER_STAMP" "$FAILOVER_BACKOFF" 2>/dev/null
    log "режим резервирования сменился ($_fmn → $1) — пауза попыток сброшена"
    return 0
}

# Эскалация при исчерпании серверов активного протокола: cross|direct. Нет файла →
# cross (макс. устойчивость). cross — перебрать другой протокол; direct — прямой режим.
fo_escalate() {
    _wd_rtrim "$FAILOVER_ESCALATE_FILE"; e=$_wrt_v
    case "$e" in cross|direct) printf '%s' "$e" ;; *) printf 'cross' ;; esac
}

# Эпизод-гард (анти-петля): помечаем перебранные протоколы; cross не лезет в уже
# пробованный. busybox-safe (grep -w есть).
episode_has() { [ -f "$FAILOVER_EPISODE" ] && grep -qw "$1" "$FAILOVER_EPISODE" 2>/dev/null; }
episode_add() { episode_has "$1" || echo "$1" >> "$FAILOVER_EPISODE"; }
episode_reset() { : > "$FAILOVER_EPISODE"; }

# Предпочитаемый («домашний») транспорт: awg|xray|hy2|trusttunnel. ПУСТО (нет файла) → авто-возврат
# транспорта выключен (пишется только ручным выбором человека в панели — авто-cross
# его НЕ трогает, иначе «дом» уехал бы за аварийным переключением).
transport_home() { _wd_rtrim "$TRANSPORT_HOME_FILE"; printf '%s' "$_wrt_v"; }

# Человекочитаемое имя транспорта для писем (под hy2 добавится строка). Generic-замена
# хардкоду «Xray» — теперь ветка обслуживает любой tunnel-транспорт.
transport_label() {
    case "$1" in
        awg)  echo "AmneziaWG" ;;
        xray) echo "Xray" ;;
        hy2)  echo "Hysteria2" ;;
        masque) echo "WARP · MASQUE" ;;
        trusttunnel)  echo "TrustTunnel" ;;
        byedpi) echo "ByeDPI" ;;
        zapret) echo "Zapret" ;;
        *)    echo "$1" ;;
    esac
}
# Готов ли транспорт <name> к выбору (возврат домой / фолбэк) — спрашиваем ОРКЕСТРАТОР
# (`ready <name> choose`: плагин, бинари, рабочий конфиг, выбранный сервер и HTTP/2-гейт).
# Код 2 (старый оркестратор) → прежний ответ через `list`.
transport_ready() {
    sh "$TRANSPORT_SH" ready "$1" choose >/dev/null 2>&1; _tr_rc=$?
    [ "$_tr_rc" = 2 ] && { sh "$TRANSPORT_SH" list 2>/dev/null | grep -qw "$1"; return; }
    [ "$_tr_rc" = 0 ]
}
# Следующий готовый НЕ-awg транспорт для cross с awg (xray/hy2/… по реестру). Пусто → некуда.
cross_target_from_awg() { sh "$TRANSPORT_SH" next awg 2>/dev/null; }

# Установлен ли AmneziaWG (есть секрет-конфиг). В xray-only awg НЕТ — cross на него
# невозможен (нет awg0/awg.conf), эскалация вырождается в прямой режим. Зеркало
# HAVE_AWG установщика и have_awg из xray-transport.sh.
have_awg() { [ -s "$ENODIA_STATE/awg.conf" ]; }
# A truncated working copy still needs recovery when AWG was explicitly selected.
awg_recoverable() { have_awg || { [ "$1" = awg ] && [ -f "$ENODIA_STATE/awg.conf" ]; }; }

# ПРАВИЛА ВОЗВРАТА ДОМОЙ — ОДНОЙ КОПИЕЙ НА ТИК И НА ВЕРДИКТ `standing` (ниже). Пока условия жили
# литералом внутри веток, ответ «вернётся ли роутер» было не у кого спросить, и экран панели сравнивал
# поля сам — и ошибался. Здесь — только «есть ли у тика такая ветка»: троттл и пробы живости дома
# (handshake, health, ping) остаются у самих веток, вердикт их не делает (он без сети).
# Имя домашнего сервера awg. Пусто → `default`: ровно так ветка возврата судила всегда.
failover_home_name() { _fhn=$(cat "$FAILOVER_HOME_FILE" 2>/dev/null); [ -n "$_fhn" ] || _fhn=default; printf '%s' "$_fhn"; }
# СТОРОЖ ВИДИТ awg0: интерфейс есть И есть чем читать handshake (`$WG`). Это ВХОД тика в awg-ветку (без
# awg0 — ветка «не поднимался / исчез», без бинаря — выход до замера) и единственный способ заметить
# оживление дома с туннеля. Один предикат на тик и на ВСЕ обещания возврата вердикта: пересказанный по
# местам, он расходился три круга подряд (ревью 3–5: то без awg0, то без бинаря, то на стороне awg).
# Бинарь пропадает не с накопителем (бинари awg резидентны), а при неполной установке или снятой утилите.
awg_watchable() { [ -n "$WG" ] && ip link show awg0 >/dev/null 2>&1; }
# Свежо ли рукопожатие настолько, что тик считает несущую живой (и только тогда идёт к веткам возврата).
awg_hs_alive() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -le "$HS_ALIVE" ]; }
# Возраст последнего рукопожатия awg0 (999999 = не было вовсе). Читает ЯДРО, без сети.
awg_hs_age() {
    _hsa_out=$($WG show awg0 latest-handshakes 2>/dev/null)
    _hsa=
    read -r _ _hsa _ <<EOF
$_hsa_out
EOF
    case "$_hsa" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$_hsa" -gt 0 ] && age_since "$_hsa" || echo 999999
}
# Вернёт ли тик домашний ТРАНСПОРТ, когда активен $1: с туннеля — только на awg и только если сторож
# видит awg0 (без него handshake читается как 0 и возврата не будет никогда: резерв снимает
# `vpn-toggle off` через `cold`, без компонента его не держит никто); с awg — на готовый туннель пробным
# подъёмом, и тоже лишь когда тик вообще входит в awg-ветку. Пары «туннель → туннель» у тика НЕТ, и
# обещать её нельзя.
# ПРИЧИНА ОТКАЗА — В `_htb_why`, и пишет её САМ предикат, шагом перед каждой проверкой: экран обязан
# назвать, почему роутер не вернётся, а причину, выведенную где-то рядом, пришлось бы снова пересказывать
# по условиям — ровно тот класс, что шесть кругов ревью ловил в вердикте. Тику переменная не нужна.
# mode — режим не возвращает · not_ready — домашний туннель не готов к запуску · pair — туннель на
# туннель · blind — сторож не видит awg0 (см. awg_watchable). У ветки «с awg» пустой или равный awg дом
# тоже даёт not_ready: вердикт зовёт предикат только при доме, отличном от активного, — туда не попадает.
# ПОРЯДОК ПРОВЕРОК = ПОРЯДОК ГЕЙТОВ ТИКА, и это не вкусовщина: называем ПЕРВУЮ помеху, значит она обязана
# быть первой и у тика — иначе человек чинит НЕ ТО (сменит режим там, где не хватает бинаря awg). На
# стороне awg тик выходит на `awg_watchable || finish` ДО ВСЕГО, включая режим, поэтому blind проверяем
# раньше и режима, и готовности дома; на стороне туннеля такого выхода нет — там первым идёт режим, за ним
# pair (без ветки «туннель → туннель» никакой awg0 не поможет) и лишь потом blind. Код возврата от
# перестановки не меняется: это та же конъюнкция (ревью подшага 2, круги 1 и 2).
fo_home_transport_back() {
    case "$1" in
        awg) _htb_why=blind; awg_watchable || return 1 ;;
    esac
    # ОРКЕСТРАТОР — ТОЖЕ ГЕЙТ ТИКА: туннельная ветка целиком гейтится `[ -f "$TRANSPORT_SH" ]`, и любой
    # возврат транспорта идёт через него. У СЕРВЕРНОЙ стороны такая проверка была всегда (`switch-vpn.sh`
    # в fo_awg_server_away), у транспортной — нет, и вердикт обещал возврат, которого тик сделать не
    # может: оборванное обновление, точечный --push, отвалившийся накопитель (ревью подшага 2, круг 4).
    _htb_why=no_orc; [ -f "$TRANSPORT_SH" ] || return 1
    # Причина — только про ПЛАНОВЫЙ возврат. «Куда уведёт падение» отвечает отдельное поле вердикта
    # (`fo_back_on_fail` ниже): это другой вопрос, и слитый с причиной он врал в обе стороны.
    _htb_why=mode; [ "$(fo_mode)" = home ] || return 1
    _htb=$(transport_home)
    if [ "$1:$_htb" = awg:masque ] && ! sh "$TRANSPORT_SH" reserve-masque; then
        _htb_why=masque_opt_in; return 1
    fi
    case "$1" in
        awg) _htb_why=not_ready; [ -n "$_htb" ] && [ "$_htb" != awg ] && transport_ready "$_htb" ;;
        *)   _htb_why=pair; [ "$_htb" = awg ] || return 1
             # The tick reconciles the reserve before it can look for a reply.
             # The panel can announce that pending step without probing it.
             _htb_why=blind; awg_watchable || { [ "$2" = standing ] && [ -n "$WG" ] && have_awg; } || return 1
             # Seen or not, the switch home asks for the chosen server too: without it every try would be refused.
             _htb_why=not_ready; transport_ready awg ;;
    esac
}
# ПОЛОЖЕНИЕ «стоим НЕ на домашнем сервере» — ОТДЕЛЬНО от ВОЗМОЖНОСТИ вернуться (предикат ниже): под
# одним вопросом пропажа `switch-vpn.sh` или конфига дома меняла бы САМО ПОЛОЖЕНИЕ, и роутер на чужом
# сервере звался бы «дома» либо «дом не задан» (ревью круга 2 нашло это для явного дома; при НЕявном —
# стенд подшага 2). Явный дом — сравнения имён достаточно; дом не выбран — судим как тик: без файла
# `default.conf` сравнивать не с чем.
fo_awg_server_off_home() {
    _aoh_h=$(failover_home_name); _aoh_a=$(cat "$ACTIVE_NAME" 2>/dev/null)
    [ -n "$_aoh_a" ] && [ "$_aoh_a" != "$_aoh_h" ] || return 1
    [ -n "$(cat "$FAILOVER_HOME_FILE" 2>/dev/null)" ] || [ -f "$CONFIGS_DIR/$_aoh_h.conf" ]
}
# Стоим ли НЕ на домашнем сервере awg — и есть ли куда вернуться (режим и троттл — у вызывающего).
# Причина отказа — в `_asa_why`, тем же приёмом: gone — конфига домашнего сервера нет · no_switch —
# нет switch-vpn.sh, возвращать нечем. ИМЕНА РАЗНЫЕ У РАЗНЫХ ФАЙЛОВ: одно значение на оба (прежнее
# `incomplete`) заставляло панель называть один файл за оба, и человек искал не то (ревью, круг 6). Первая проверка («стоим не на доме») причины НЕ называет: это
# ПОЛОЖЕНИЕ, его отдельно считает fo_awg_server_off_home выше, и вердикт зовёт нас уже стоя не на доме.
# Собственное имя у неё было бы значением, которое верб не печатает никогда, — и его пришлось бы
# вычитать руками в сверке «причины ⊂ белый список» (ревью подшага 2).
fo_awg_server_away() {
    _asa_h=$(failover_home_name); _asa_a=$(cat "$ACTIVE_NAME" 2>/dev/null)
    _asa_why=""; [ -n "$_asa_a" ] && [ "$_asa_a" != "$_asa_h" ] || return 1
    _asa_why=gone; [ -f "$CONFIGS_DIR/$_asa_h.conf" ] || return 1
    _asa_why=no_switch; [ -f "$SWITCH_VPN" ]
}
# КУДА УВЕДЁТ ПАДЕНИЕ АКТИВНОГО ТРАНСПОРТА — И НЕ ДОМОЙ ЛИ. Это ВТОРОЙ ФАКТ, а не причина: планового
# возврата может не быть (режим, пара туннель→туннель, не видно awg0), а роутер всё равно окажется дома,
# когда текущий транспорт перестанет везти. Печатаем ИМЯ транспорта, только если это ДОМ, — иначе молчим:
# «уедем куда-то» человеку не помогает. Слитый с причиной, этот факт врал в обе стороны (ревью, круг 5).
# A lost program rules out the local pool, not an independent reserve. AWG has its own ladder gate.
#   · режим off: туннель не прошёл health → `switch awg` (ветка «режим=off → фолбэк на AmneziaWG»);
#     только С ТУННЕЛЯ и только при установленном компоненте — иначе switch молча откажет;
#   · иначе: пул исчерпан → `cross` на ПЕРВЫЙ готовый по реестру (`transport.sh next <активный>`),
#     при эскалации cross. ГЕЙТ ЭПИЗОДА НЕ СПРАШИВАЕМ: тик обнуляет эпизод на ПЕРВОЙ осечке health и
#     доходит до эскалации лишь следующим тиком — вопрос «пробовали ли в этом эпизоде» к тому моменту
#     уже про ДРУГОЙ эпизод, и ответ «пробовали» заставил бы вердикт молчать там, где тик уходит домой
#     (ревью 7: правило «тот же гейт» имеет вторую половину — гейт обязан отвечать НА ТОТ ЖЕ МОМЕНТ).
# ВТОРОЕ СЛОВО ОТВЕТА — КОГДА: `now` (режим «Выкл»: фолбэк срабатывает сразу по падению) либо `pool`
# (сперва тик переберёт резервные серверы текущего протокола, и лишь потом эскалация).
# ЗОВЁТ ТОЛЬКО ВЕРДИКТ: у тика этот вопрос возникает лишь дойдя до эскалации, и ответ у него тот же.
# Дойдёт ли тик до awg-лестницы. Устройство тика тут несимметрично: при ЖИВОМ awg0 он входит в замер
# и гаснет на `awg_watchable || finish` (без бинаря `awg` читать handshake нечем), а при ОТСУТСТВУЮЩЕМ
# awg0 лестница живёт в else-ветке «не поднимался / исчез» и отрабатывает. Глухой `awg_watchable` соврал
# бы в обратную сторону — молчанием там, где тик уводит домой (ревью 8).
fo_awg_ladder_reachable() {
    if ip link show awg0 >/dev/null 2>&1; then [ -n "$WG" ]; else awg_recoverable awg; fi
}
fo_back_on_fail() {
    _bof_h=$(transport_home); [ -n "$_bof_h" ] || return 1
    [ -f "$TRANSPORT_SH" ] || return 1
    carrier_installed "$1" || carrier_lost_program "$1" || return 1
    [ "$1" != awg ] || fo_awg_ladder_reachable || return 1
    if [ "$(fo_mode)" = off ]; then
        [ "$1" != awg ] && [ "$_bof_h" = awg ] && awg_fallback_ok && { printf 'awg now'; return 0; }
        return 1
    fi
    [ "$(fo_escalate)" = cross ] || return 1
    _bof_n=$(sh "$TRANSPORT_SH" next "$1" 2>/dev/null)
    [ -n "$_bof_n" ] && [ "$_bof_n" = "$_bof_h" ] && { printf '%s pool' "$_bof_n"; return 0; }
    return 1
}

# ЛЕЖИТ ЛИ НА РОУТЕРЕ САМА ПРОГРАММА транспорта — вопрос ОТДЕЛЬНЫЙ от have_awg выше: тот про
# КОНФИГ, то есть про намерение, а намерение приезжает и ИЗ БЭКАПА ЧУЖОГО роутера (`awg.conf` в
# архиве). Спрашиваем владельца ответа — оркестратор (верб `installed <t>`).
# Именно про БИНАРИ, а не про `ready`: «не готов» бывает от трёх причин (нет бинаря · нет конфига ·
# ядро не умеет), и совет «поставьте компонент» верен ровно для первой — на ядре 4.4 zapret не
# встанет НИКОГДА, и звать туда установку значило бы гонять человека по кругу.
# Код 2 = старая копия скрипта не знает верба ⇒ считаем, что программа есть, и ведём себя как
# раньше: обновление в любом порядке не должно выключать починку на рабочем роутере.
# Отдельно от transport_ready() выше СОЗНАТЕЛЬНО: та судит по СОДЕРЖИМОМУ `list`, и пустой вывод
# (старый скрипт) читает как «не готов» — для выбора цели cross это безопасно, а для «чинить или
# нет» дало бы ровно обратное, опасное умолчание.
# ПРОБА ВЕРСИИ — ОТДЕЛЬНЫМ вербом, и это не перестраховка: спросить сразу `installed <имя>` НЕЛЬЗЯ.
# Верб `installed` существовал и РАНЬШЕ, но БЕЗ аргумента: старая копия аргумент проглотит, напечатает
# СПИСОК и вернёт код ПОСЛЕДНЕЙ итерации своего цикла (SELECTABLE кончается zapret) — то есть 1 на
# любом роутере без nfqws. Вышло бы «программы нет» там, где стоит всё, и обновление ОДНОГО файла
# (точечный --push, частичный apply-scripts) выключало бы авто-починку awg0 до ребута. Верб `ready`
# приехал ВМЕСТЕ с `installed <имя>`, поэтому его код 2 = честный признак старой копии.
carrier_installed() {
    [ -f "$TRANSPORT_SH" ] || return 0
    sh "$TRANSPORT_SH" ready "$1" >/dev/null 2>&1
    [ "$?" = 2 ] && return 0
    sh "$TRANSPORT_SH" installed "$1" >/dev/null 2>&1; _circ=$?
    [ "$_circ" != 1 ]
}
# ЕСТЬ ЛИ КУДА УЙТИ НА AmneziaWG — КОНФИГ И ПРОГРАММА ВМЕСТЕ. Один `have_awg` (есть awg.conf) врал после импорта бэкапа на
# установку «только панель»: конфиг приехал, бинарей нет — ветка «режим off» звала `switch awg`, тот отказывал («не готов»), а
# тик писал FAILED и слал письмо «вернулись на AmneziaWG» КАЖДЫЙ тик, оставляя мёртвую несущую туннеля в table 1000
# (подтверждающий круг ревью пачки 5). Одна функция на тик, вердикт `standing` и «куда уведёт падение».
# Вопрос — РОВНО гейт `switch` (`transport.sh ready awg`: плагин, обе программы, awg.conf), а не своя сборка из двух половин:
# половины расходились с ним при оборванном обновлении без transport-awg.sh (ревью dev233). Код 2 = старая копия оркестратора
# верба не знает ⇒ прежний ответ по одному awg.conf (как у `carrier_installed`: обновление в любом порядке безопасно).
awg_fallback_ok() {
    [ -f "$TRANSPORT_SH" ] || { have_awg; return; }
    sh "$TRANSPORT_SH" ready awg choose >/dev/null 2>&1; _afo=$?
    if [ "$_afo" = 2 ]; then have_awg; return; fi
    [ "$_afo" = 0 ]
}

# --- «НЕСУЩАЯ ЭТОГО ТРАНСПОРТА ХОТЬ РАЗ ВЕЗЛА В ЭТУ ЗАГРУЗКУ?» -------------------------------
# Зеркало $AWG0_SEEN, но для tunnel-транспортов, и заведено ради ровно того же различия:
# «несущая УПАЛА» и «несущую ЕЩЁ НЕ ПОДНИМАЛИ» дают ОДИНАКОВЫЙ провал health, а лечатся
# по-разному. У awg этот вопрос был задан, у альтов — нет, и асимметрия стоила живого случая:
# бинарь альта лежит на USB-накопителе, на буте тот ещё не смонтирован ⇒ `heal.sh` печатает
# «транспорт выбран, но поднять его нечем» и БОЛЬШЕ НЕ БЕЖИТ (лок 1×/boot). Накопитель
# монтируется секундой позже (hotplug либо mount-ensure в начале нашего же тика) — и поднять
# несущую становится некому: сторож умеет чинить ПАДЕНИЕ, а падения не было.
# ОТМЕТКУ КЛАДЁМ ПО СВОИМ ГЛАЗАМ — когда health ПРОШЁЛ, а не когда кто-то позвал `up`: «демон
# жив» ≠ «сервис работает» — инвариант проекта, и здесь он тем более уместен, что цена ошибки —
# не поднять несущую вовсе.
# Кладёт её и принятый выбор сервера (transport.sh sel_apply): там трафик клиентов уже проверен. И ещё один случай, без пробы: маршрут
# клиентов стоит на этой несущей, а сервер молчит, — её поднимали, это падение (ветка «не везла» ниже).
carrier_seen()       { [ -f "$CARRIER_SEEN_PFX$1.seen" ]; }
# Only this boot's evidence distinguishes a lost binary store from imported intent.
carrier_lost_program() {
    case "$1" in xray|hy2) carrier_seen "$1" ;; *) return 1 ;; esac
}
fo_missing_reserve() {
    carrier_lost_program "$1" || return 1
    if [ "$2" = off ]; then awg_fallback_ok
    else [ "$(fo_escalate)" = cross ] && [ -n "$(sh "$TRANSPORT_SH" next "$1" 2>/dev/null)" ]; fi
}
carrier_seen_mark()  { : > "$CARRIER_SEEN_PFX$1.seen" 2>/dev/null || true; }
# Сколько раз мы уже пробовали поднять НИ РАЗУ не поднимавшуюся несущую. Счётчик — анти-петля:
# без него тик раз в 2 минуты дёргал бы `up` вечно на роутере, где несущей взяться неоткуда.
carrier_tries()      { _cts=$(cat "$CARRIER_SEEN_PFX$1.tries" 2>/dev/null | tr -d ' \r\n')
                       case "$_cts" in ''|*[!0-9]*) _cts=0 ;; esac; printf '%s' "$_cts"; }
carrier_tries_add()  { echo $(( $(carrier_tries "$1") + 1 )) > "$CARRIER_SEEN_PFX$1.tries" 2>/dev/null || true; }
carrier_tries_reset(){ rm_if "$CARRIER_SEEN_PFX$1.tries" 2>/dev/null || true; }

# --- «ГРЕЙСУ БОЛЬШЕ НЕЧЕГО ОХРАНЯТЬ» ---------------------------------------------------------
# Boot-grace (см. тик ниже) держит сторожа в стороне, пока heal поднимает несущую на буте. Но в
# раскладке `bins` бинари приезжают ПОЗЖЕ кода: heal бежит на 61-й секунде, сток монтирует
# накопитель на 90-й (тестер, 01.09.2026) — heal честно печатает «поднять нечем», ставит лок
# `done` и больше не возвращается. Хук hotplug монтирует хранилище и сразу спавнит наш тик, а тот
# до 180 с аптайма ГИБ на грейсе ⇒ несущую поднимал первый cron-тик ПОСЛЕ грейса: до двух минут
# без транспорта при живом накопителе (разобрано кодом 05.09.2026). Грейс охраняет ровно одно —
# ПЕРВИЧНЫЙ ПОДЪЁМ heal'ом; у отработавшего heal (лок `done*`, в том числе «три прогона
# оборвались») охранять уже нечего. Снимаем грейс ТОЛЬКО при трёх условиях разом, каждое куплено:
#   · heal ОТРАБОТАЛ (лок `done`). Бегущий (пид в локе) или ещё не стартовавший heal — грейс
#     держим: иначе два подъёма наперегонки, ровно то, от чего грейс и заведён;
#   · несущая этого транспорта в эту загрузку НИ РАЗУ не везла (carrier_seen / $AWG0_SEEN) —
#     иначе это ПАДЕНИЕ, а не «не поднимали», и его судит лестница после честного грейса;
#   · маршрута несущей НЕТ ВОВСЕ (пусто в table 1000): поднятая, но ещё не прошедшая health
#     несущая (рукопожатие идёт) под ранним тиком получила бы повторный `up` поверх живого старта.
# При всех трёх тик делает ровно то, что сделал бы после грейса, — ветку «не поднимали ни разу»
# (`transport.sh up`; у awg — safety_off + снятие heal-лока, и heal поднимет awg0 сам) — просто
# на две минуты раньше. Гейты «VPN выключен», «транспорт не настроен», «программы нет», WAN и
# интернет стоят НИЖЕ и работают как прежде. Признак «нас позвал hotplug» не заводим нарочно:
# cron-тик на 60-й/120-й секунде в том же состоянии ничем не хуже, а лишняя сущность — лишний
# способ разойтись. Сценарий 21 в dev/watchdog-tick-test.sh (+ мутант R).
# carrier_absent_unraised <транспорт> — «несущей нет ВОВСЕ, и подъём ещё в наших руках»: ни разу
# не везла, маршрута в table 1000 нет, попытки ветки «не поднимали ни разу» не исчерпаны. Это же
# условие снимает у такой несущей ГИСТЕРЕЗИС SUSPECT в tunnel-ветке: гистерезис охраняет ЖИВУЮ
# несущую от разовой осечки пробы, а тут пробовать нечего — «жду подтверждения» стоило бы ещё две
# минуты без транспорта ровно там, где грейс уже снят. Исчерпанные попытки возвращают прежний
# порядок (SUSPECT → лестница), чтобы лестница входила в том же состоянии, что и раньше.
carrier_absent_unraised() {
    carrier_seen "$1" && return 1
    [ -z "$(carrier_route_dev)" ] || return 1
    heal_running && return 1                       # heal ПРЯМО СЕЙЧАС её и поднимает — не наперегонки
    [ "$(carrier_tries "$1")" -lt "$CARRIER_UP_TRIES" ]
}
# --- HEAL ПРЯМО СЕЙЧАС РАБОТАЕТ? -------------------------------------------------------------
# Лок heal несёт ПИД (`<pid> try<N> <дата>`) либо слово `done`. Вопрос нужен ДВУМ решениям, и оба
# куплены (ревью 06.09.2026):
#   * не поднимать несущую ПАРАЛЛЕЛЬНО с heal. `transport.sh up` лока не берёт, а heal доходит до
#     подъёма на 100–200-й секунде (списки, гео, ожидание сети, медленный накопитель). Тик после
#     грейса, попавший в это окно, раньше ставил SUSPECT и давал две минуты форы; со снятым
#     гистерезисом он звал бы `up` ВТОРЫМ — два `set_*_dns` наперегонки, два `doh_apply_dns`, у
#     обоих проба падает под чужим рестартом прокси, и DoH сносится в откат;
#   * не снимать лок ЖИВОГО heal (три `rm -f` в awg-ветке): снятый лок = второй heal через минуту,
#     а его `ip link del awg0` сносит интерфейс, который первый только что создал, плюс два
#     `firewall reload` и две фоновые закачки списков.
# ПИД МОГ БЫТЬ ПЕРЕИСПОЛЬЗОВАН — спрашиваем cmdline, как это делает сам heal и как проект гасит
# СВОИ демоны. Не прочли cmdline ⇒ считаем живым: неизвестность трактуем в пользу «не мешать».
# ПОТОЛОК ОБЯЗАТЕЛЕН. У самого heal его нет: он отдаёт лок живому держателю без оглядки на возраст,
# а «три оборванных прогона» срабатывают только на МЁРТВОМ. Зависший навсегда heal (блокирующий
# резолв, TLS в чёрную дыру) сделал бы этот ответ вечно истинным — и сторож перестал бы чинить
# awg-ветку до ребута. HEAL_STALE берём с запасом к самому долгому штатному прогону (замер: heal в
# раскладке `full` с закачкой zapret-cidr — 170+ с).
HEAL_STALE=${HEAL_STALE:-900}
heal_running() {
    _hr=$(cat "$HEAL_LOCK" 2>/dev/null | tr -d '\r'); _hr=${_hr%% *}
    case "$_hr" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$_hr" ] || return 1
    # ПУСТОЙ cmdline — это НЕ heal (ревью 3, 06.09.2026): так выглядят ядерные потоки, и протухший
    # лок с номером, переиспользованным kworker'ом, отвечал бы «heal жив» до самого ребута — то
    # есть выключил бы починку awg-ветки насовсем. У heal.sh та же форма безобидна (там это лишь
    # «не отнимать чужой лок»), здесь цена другая.
    case "$(tr '\000' ' ' 2>/dev/null < "/proc/$_hr/cmdline")" in
        *heal.sh*) ;;
        *) return 1 ;;
    esac
    [ "$(age_since "$(stat -c %Y "$HEAL_LOCK" 2>/dev/null)")" -lt "$HEAL_STALE" ]
}
heal_done() { case "$(cat "$HEAL_LOCK" 2>/dev/null | tr -d '\r')" in done*) return 0 ;; esac; return 1; }
# Счётчик «сколько раз мы будили heal ради awg0» — по образцу carrier_tries.
heal_kick()       { _hkc=$(cat "$HEAL_KICK_CNT" 2>/dev/null | tr -d ' \r\n')
                    case "$_hkc" in ''|*[!0-9]*) _hkc=0 ;; esac; echo "$_hkc"; }
heal_kick_add()   { echo $(( $(heal_kick) + 1 )) > "$HEAL_KICK_CNT" 2>/dev/null || true
                    date +%s > "$HEAL_KICK_STAMP" 2>/dev/null || true; heal_cfg_save; }
heal_kick_reset() { rm -f "$HEAL_KICK_CNT" "$HEAL_KICK_STAMP" "$HEAL_KICK_SAID" "$HEAL_KICK_MAILED" "$HEAL_KICK_CFG" "$HEAL_SKIPPED" 2>/dev/null || true; }
# 0 = будить heal можно. Пока попыток меньше потолка — можно всегда; дальше только по возрасту
# последней попытки, и возраст считает age_since (голая разность после скачка часов объявила бы
# час прошедшим на первом же тике — ровно та грабля, из-за которой заведена clock-lib).
# КОНФИГ ПОМЕНЯЛСЯ ПОСЛЕ ПОСЛЕДНЕЙ ПОПЫТКИ ⇒ повод честно новый: человек починил ключи в панели,
# приехал импорт бэкапа, сменился активный сервер. Бюджет возвращаем целиком — иначе следующий же
# тик уводил бы на другой транспорт, не дав heal ни одной попытки на НОВОМ конфиге (ревью 3).
# СЛЕПОК, А НЕ «mtime НОВЕЕ ОТМЕТКИ» (ревью 3, вторая волна): те же три файла переписывает НАШ ЖЕ
# перебор (`switch-vpn.sh install_config` — на каждого кандидата и ещё раз на возврате исходного),
# и сравнение с отметкой видело в этом «человека»: бюджет раздавался заново после КАЖДОГО
# неудачного свипа, часовая пауза не наступала никогда, а в лог уходило ложное «конфиг изменился».
# Сравнение НА РАВЕНСТВО снимает заодно и вопрос часов: mtime на флеше остался от прошлой сессии с
# верными часами, а `date +%s` до сверки может быть МЕНЬШЕ — с `-gt` это давало «изменился» на
# каждом тике. Слепок обновляем и в момент kick'а, и СРАЗУ ПОСЛЕ лестницы (её правки — не людские).
# САМИ РЕЗЕРВНЫЕ КОНФИГИ — В СЛЕПКЕ ПОИМЁННО, а не одним mtime каталога: каталог меняется на
# появление/удаление файла, а «человек починил ключи в резервном сервере» правит СОДЕРЖИМОЕ уже
# лежащего `configs/<имя>.conf` — та правка бюджета не возвращала (хвост ревью 8). Наш собственный
# перебор их не трогает (`install_config` пишет в awg.conf/amnezia_for_awg.conf/.active), так что
# ложных «человек починил» это не добавляет. ОДИН `stat` на все аргументы разом: цикл форкал по
# процессу на элемент, а зовётся слепок на КАЖДОМ тике этой ветки. Несуществующий путь stat молча
# пропускает (stderr гасим) — исчезновение файла тоже меняет слепок, и это правда «стало иначе».
# ОДНОЙ СТРОКОЙ (`tr`): слепок печатает dump.sh формой «файл: есть -> содержимое», и многострочное
# значение разорвало бы там колонку — разбирающий читает эту секцию глазами.
# ЗАМЕРЕНО 06.09.2026 на ОБОИХ ядрах (BE7000 5.4 и AX3600 4.4, busybox v1.25.1): многоаргументный
# `stat` печатает СТРОКУ НА ФАЙЛ, `%n` поддержан, нераскрывшийся glob не печатает ничего, а
# отсутствующий путь ПРОПУСКАЕТСЯ и обход продолжается — проверено с пропажей и первым, и средним
# аргументом (rc=1, ошибка в stderr). Это и был единственный фатальный вариант: «останавливается
# на первом отсутствующем» схлопнуло бы слепок в пустоту, едва пропал `awg.conf`, и правку резерва
# мы не заметили бы никогда. Первый такой вызов в проекте — прочие одноаргументные.
heal_cfg_fp() { stat -c '%n:%Y' "$ENODIA_STATE/awg.conf" "$ENODIA_STATE/.active" \
                     "$ENODIA_STATE/amnezia_for_awg.conf" "$CONFIGS_DIR" "$CONFIGS_DIR"/*.conf 2>/dev/null \
                | tr '\n' ' '; }
heal_cfg_save() { heal_cfg_fp > "$HEAL_KICK_CFG" 2>/dev/null || true; }
heal_cfg_changed() {
    [ -f "$HEAL_KICK_CFG" ] || return 1        # попыток ещё не было — и сбрасывать нечего
    _hcc=$(heal_cfg_fp)
    # ПУСТО = «не смог прочитать», а НЕ «человек всё удалил»: ветка выше уже убедилась, что
    # `awg.conf` на месте, значит непустым слепок обязан быть. Пустым он станет разве что при
    # отвале накопителя в раскладке `full` — и тогда «изменился» раздавал бы бюджет пробуждений
    # заново на КАЖДОМ тике, то есть неизвестность читалась бы как «человек починил» (ревью 2).
    [ -n "$_hcc" ] || return 1
    [ "$_hcc" != "$(cat "$HEAL_KICK_CFG" 2>/dev/null)" ]
}
heal_kick_ok() {
    if heal_cfg_changed; then
        log "конфиг awg изменился после последней попытки — счёт пробуждений heal обнуляю"
        heal_kick_reset
        return 0
    fi
    [ "$(heal_kick)" -lt "$HEAL_KICK_TRIES" ] && return 0
    # Возраст отметки — через stamp_age, как ВСЕ остальные троттлы этого файла: своя пара
    # «cat + age_since» вела бы себя так же ровно до первой правки семантики возраста (а её
    # уже правили — кламп по аптайму), и разошлась бы молча.
    [ "$(stamp_age "$HEAL_KICK_STAMP")" -ge "$HEAL_KICK_SLOW" ]
}
boot_grace_waived() {
    [ -f "$ENODIA_STATE/.vpn-off" ] && return 1   # выключил человек: поднимать не будем — и обещать нечего
    heal_done || return 1
    _bgw_t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    [ -n "$_bgw_t" ] || return 1
    # …и ЕСТЬ ЧЕМ поднимать. Бинарь ещё не приехал (накопитель определился позже heal) ⇒ грейс
    # держим: снятый грейс открыл бы ветку «компонента нет» — safety_off, письмо с суточным
    # троттлом — ровно на те секунды, что грейс и прикрывал (ревью 05.09.2026). Hotplug-тик придёт
    # вместе с накопителем, cron-тик после грейса — как прежде.
    carrier_installed "$_bgw_t" || return 1
    if [ "$_bgw_t" = awg ]; then
        # У awg «не поднимали» = нет ни отметки, ни САМОГО интерфейса: живой awg0 без маршрута
        # (ensure_carrier не дождался, интерфейс появился позже) ушёл бы в хэндшейк-путь и reup.
        [ ! -f "$AWG0_SEEN" ] && ! ip link show awg0 >/dev/null 2>&1 && [ -z "$(carrier_route_dev)" ]
    else carrier_absent_unraised "$_bgw_t"; fi
}

# Жив ли WAN-аплинк — локально, без интернета. Отличает «лёг провайдер/кабель» от
# «лёг VPS»: при мёртвом WAN перебор серверов/транспортов БЕССМЫСЛЕН (ни один сервер
# физически недостижим) → watchdog просто ждёт, не гоняя failover вхолостую (раньше при
# пропаже WAN он перебирал ВСЕ конфиги + cross на альт каждые FAILOVER_RETRY впустую).
# КОНСЕРВАТИВНО: считаем WAN мёртвым ТОЛЬКО при явном сигнале (нет дефолт-маршрута в
# main-таблице ИЛИ carrier=0 на WAN-iface) — чтобы НЕ подавить ЗАКОННЫЙ failover, если
# шлюз провайдера просто режет ICMP. Дефолт туннеля живёт в table 1000, поэтому дефолт
# из main = реальный WAN-iface (та же логика, что в cgi-bin/ip).
# Владелец — ip-lib.sh (wan_iface нужен и сверке часов); здесь шим на случай старой библиотеки.
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }

# --- Часы: сверка с HTTP-датой мимо туннеля (clock-lib.sh::clock_boot_sync) ---------------------
# ЗАЧЕМ ЗДЕСЬ, если то же делает heal (шаг 0a+) и плагин awg (cmd_up): heal бежит на ~47-й секунде
# аптайма и 1×/boot, а WAN к тому моменту мог не подняться (PPPoE, DHCP провайдера) — тогда отметки
# нет, и повторить сверку больше некому. Обвязка «когда сверять» (отметка, лимит неудач, пауза,
# лок) — в библиотеке, у сторожа только два места, оба «пока отметки нет»: до boot-grace (часы
# обязаны встать раньше первого честного тика) и перед лестницей туннельных транспортов (Reality/
# TLS сверяют время) — уже ЗА WAN-гейтом, чтобы при «интернета нет» не жечь curl впустую.
# Громко — только когда часы реально сдвинуты (в здоровом NORMAL сторож молчит). Нет библиотеки — no-op.
clock_tick_sync() {
    command -v clock_boot_sync >/dev/null 2>&1 || return 0
    if clock_boot_sync; then log "$CLOCK_MSG"; fi
    return 0
}
# «Жив ли аплинк» — у владельца (ip-lib.sh::wan_up, сорсится в шапке; следит C81): вопрос тот же,
# что у режима поддержки, а копий было две — тут и в support.sh с пометкой DRY. Ниже шим на случай
# старой библиотеки: нет дефолта вообще → WAN не настроен/отвалился; carrier=0 → физлинк опущен.
command -v wan_up >/dev/null 2>&1 || wan_up() { _wu=$(wan_iface); [ -n "$_wu" ] || return 1; if [ -r "/sys/class/net/$_wu/carrier" ]; then [ "$(cat "/sys/class/net/$_wu/carrier" 2>/dev/null)" = "1" ] || return 1; fi; return 0; }

# --- Гейт «есть ли интернет ВООБЩЕ», а не «жив ли VPS» ---------------------------------
# ГРАБЛЯ (железо 03.08.2026): при аварии У ПРОВАЙДЕРА линк и дефолт-маршрут на месте, а
# интернета нет. wan_up() такой случай ПРОПУСКАЕТ (он сознательно смотрит только на жёсткие
# локальные признаки) ⇒ сторож каждые FAILOVER_RETRY перебирал ВЕСЬ пул конфигов с
# wait_for_handshake на каждом: за ночь 63 повтора события «резервы недоступны», свип крутился
# впустую до утра. Перебор серверов без аплинка бессмыслен ФИЗИЧЕСКИ — ни один недостижим.
#
# Второй сигнал = РЕАЛЬНАЯ egress-проба, привязанная к WAN-интерфейсу (`--interface` обязателен —
# разбор у владельца, ip-lib.sh::wan_probe_ok; там же вторая проба после промаха — wan_recheck).
# Платим за пробу ТОЛЬКО в момент аварии (перед перебором); в здоровом состоянии сторож её не делает.
# Ниже шимы на случай старой библиотеки: без них сторож потерял бы весь гейт.
command -v wan_probe_ok >/dev/null 2>&1 || wan_probe_ok() { _wpi=$(wan_iface); [ -n "$_wpi" ] || return 1; [ -n "$(probe_ext_ip "--interface $_wpi" 4)" ] && return 0; curl -s -k -o /dev/null --interface "$_wpi" --max-time 4 https://8.8.8.8/ 2>/dev/null; }
command -v wan_recheck >/dev/null 2>&1 || wan_recheck() { sleep "${WAN_RECHECK:-10}"; wan_probe_ok; }

# Событие «нет связи с провайдером» — РОВНО ОДНО на эпизод (throttle notify-event тут вторичен:
# гейтит сам штамп). Прежде этот случай молча оседал строкой в логе, а пользователь видел лишь
# ×63 «VPN упал, резервы недоступны» — письмо про VPN там, где VPN ни при чём.
wan_out_event() {
    date +%s > "$WANOUT_SWEEP"
    [ -f "$WANOUT_EVENT" ] && return 0
    date +%s > "$WANOUT_EVENT"
    log "интернета нет ВООБЩЕ ($1) — перебор серверов подавлен, жду возвращения аплинка"
    [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "wan-down" 1800 \
        "BE7000: нет связи с провайдером" \
"Роутер не видит интернета от провайдера ($1) — недоступен НЕ только VPN, а сеть целиком.
Перебор VPN-серверов на это время приостановлен: без аплинка ни один сервер недостижим,
и перебор лишь греет флеш и засоряет журнал.
Роутер сам заметит возвращение связи и восстановит VPN — делать ничего не нужно." >/dev/null 2>&1
    return 0
}
wan_out_clear() {
    rm_if "$WANOUT_SWEEP" "$WANOUT_VALVE" 2>/dev/null
    [ -f "$WANOUT_EVENT" ] || return 0
    rm -f "$WANOUT_EVENT" 2>/dev/null
    log "аплинк вернулся — перебор серверов снова разрешён"   # wan_out_now ниже судит по $WANOUT_SWEEP
    # Пауза ручного DoH, поставленная в аварии, — про интернет, а не про резолвер: снять, и прокси вернётся этим же или
    # следующим тиком (разбор — doh-lib.sh::doh_bail_forget). Только здесь, ПОСЛЕ гарда эпизода: на каждом здоровом тике
    # снятие обнулило бы паузу вовсе.
    if command -v doh_bail_forget >/dev/null 2>&1; then doh_bail_forget; fi
    [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "wan-up" 1800 \
        "BE7000: связь с провайдером вернулась" \
"Интернет от провайдера снова доступен. Роутер возобновил обычную работу:
если VPN всё ещё не поднят, сторож переберёт серверы на ближайшем тике." >/dev/null 2>&1
    return 0
}

# ИДЁТ ЛИ ЭПИЗОД «интернета нет» ПРЯМО СЕЙЧАС — вопрос ОТДЕЛЬНЫЙ от «когда он начался»: отметку начала
# (`$WANOUT_EVENT`) пишет РОВНО ОДИН раз `wan_out_event`, и через WANOUT_FRESH она протухает ПРИ ЖИВОЙ
# аварии — вердикт на ней говорил «загружаюсь» посреди аварии провайдера (ревью подшага 2, круг 13).
# Подтверждение идёт КАЖДЫМ тиком в `$WANOUT_SWEEP`, и его же снимает `wan_out_clear` вместе с эпизодом.
# Порог — два пропущенных тика (cron раз в 2 мин): старше = либо авария кончилась, либо тик до пробы не
# доходит (занят подъёмом несущей), и тогда это уже не «нет интернета».
WANOUT_NOW=${WANOUT_NOW:-300}
wan_out_now() { [ "$(stamp_age "$WANOUT_SWEEP")" -lt "$WANOUT_NOW" ]; }

# 0 = связь есть ЛИБО судить не берёмся (действуем как раньше); 1 = подтверждённое «интернета нет».
# Гистерезис: единичный промах пробы НЕ подавляет перебор — ровно та причина, по которой в wan_up
# отвергнут ICMP-пинг шлюза: пропустить ЗАКОННЫЙ failover при реально мёртвом VPS дороже, чем
# одна лишняя проба. Жёсткий локальный сигнал (нет дефолта/carrier=0) подтверждения не требует.
# ПОДТВЕРЖДАЕМ В ЭТОМ ЖЕ ВЫЗОВЕ (wan_recheck, пауза WAN_RECHECK), а НЕ СЛЕДУЮЩИМ ТИКОМ. ГРАБЛЯ (BE7000,
# 02.10.2026): счётчик промахов жил между тиками, а «один лишний свип», которым его оправдывали, на
# деле — вся лестница целиком: первый промах в 10:08 пропустил восемь серверов AmneziaWG, cross на
# xray и ~70 его конфигов, и тик держал лок 26 минут — второй промах, подтверждающий аварию
# провайдера, пришёл лишь в 10:36. Ложное подтверждение стоит дёшево: следующий тик проверит заново
# и, если сеть есть, откроет перебор через две минуты. Внутри уже объявленного эпизода промах один —
# авария не новость, и платить ещё одной паузой каждые две минуты незачем.
inet_reachable() {
    if ! wan_up; then
        wan_out_event "нет дефолт-маршрута или линк опущен"
        return 1
    fi
    if wan_probe_ok; then wan_out_clear; return 0; fi
    if [ ! -f "$WANOUT_EVENT" ]; then
        log "egress-проба через WAN не прошла — переспрашиваю через ${WAN_RECHECK}с, не дожидаясь следующего тика"
        if wan_recheck; then
            log "…вторая проба прошла — промах единичный, перебор НЕ подавляю"
            return 0
        fi
    fi
    # Предохранитель: проба тоже может врать (провайдер заворачивает/режет ОБА anycast-адреса) —
    # тогда подавление стало бы ВЕЧНЫМ и живой резерв не подняли бы никогда. Раз в WANOUT_MAX
    # пускаем ОДИН контрольный свип вслепую: цена — дорогой перебор раз в час, зато отказ временный.
    # Гейт `-f`: эпизод объявляет wan_out_event, т.е. с ПЕРВОГО подтверждённого отказа. Без него
    # «нет файла = возраст 999999» открывал бы клапан сразу на подтверждении — то есть первое же
    # подавление пропускало бы свип и не объявляло эпизод.
    # ОТМЕТКА СВОЯ, а не `$WANOUT_SWEEP`: ту обновляет КАЖДЫЙ подтверждённый тик (по ней вердикт судит «авария идёт сейчас»), и
    # её возраст при живой аварии не дорастал до часа НИКОГДА — клапан был мёртв (BE7000 02.10.2026: 2,5 ч аварии провайдера, ни
    # одного контрольного свипа). Час считаем от начала эпизода, дальше — от прошлого свипа.
    _wvs=$WANOUT_VALVE; [ -f "$_wvs" ] || _wvs=$WANOUT_EVENT
    if [ -f "$WANOUT_EVENT" ] && [ "$(stamp_age "$_wvs")" -ge "$WANOUT_MAX" ]; then
        date +%s > "$WANOUT_VALVE"; date +%s > "$WANOUT_SWEEP"   # эпизод не кончился: свип вслепую — не «связь вернулась»
        WAN_BLIND=1
        log "интернета нет по пробе, но подавление идёт ≥$((WANOUT_MAX / 60)) мин — пускаю ОДИН контрольный свип"
        return 0
    fi
    wan_out_event "egress-проба через WAN не отвечает"
    return 1
}

# ladder_wan_gate <ступень> — ГЕЙТ АПЛИНКА ПЕРЕД СЛЕДУЮЩЕЙ СТУПЕНЬЮ ЛЕСТНИЦЫ, а не только перед первой. Перебор пула идёт
# минутами (awg — по ~25 с на сервер, туннель — десятки конфигов подписки), и провайдер ложится ПОСРЕДИ него: без этого
# вопроса тик делал cross и перебирал ещё и пул ДРУГОГО транспорта при мёртвом аплинке (BE7000 02.10.2026). Контрольный свип
# (WAN_BLIND) идёт вслепую ДО КОНЦА — иначе проба, которую режет провайдер, обрывала бы его на первой же ступени.
# Аплинка нет ⇒ тик КОНЧАЕТСЯ — `exit 0`, как у гейтов в начале веток, а не finish(): свипы доп-выходов без интернета
# погасили бы живые выходы и прислали по письму на каждый (разбор — у finish). Состояние оставляем тем, что успела
# поставить пройденная ступень (прямой режим после пула awg; прежний конфиг — у туннеля).
ladder_wan_gate() {
    [ "$WAN_BLIND" = 1 ] && return 0
    inet_reachable && return 0
    log "интернета нет вообще — $1 не делаю, жду аплинка"
    rm -f "$FAILOVER_STAMP"   # the uplink fell under this attempt: it is not charged, the ladder goes on as soon as the link is back
    exit 0
}

# --- Бэкофф перебора пула --------------------------------------------------------------
# Свип пула стоит дорого (по конфигу × wait_for_handshake) и рвёт awg0 на каждом кандидате.
# Пока авария длится, повторять его в одном и том же ритме незачем: удваиваем паузу до кап-а,
# а любое возвращение здоровья (или аплинка) сбрасывает лестницу в исходные FAILOVER_RETRY.
fo_retry() {
    _b=$(cat "$FAILOVER_BACKOFF" 2>/dev/null); case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
    [ "$_b" -lt "$FAILOVER_RETRY" ] && _b=$FAILOVER_RETRY
    [ "$_b" -gt "$FAILOVER_MAX" ] && _b=$FAILOVER_MAX
    printf '%d' "$_b"
}
fo_backoff_bump() {   # $1 — кап (сек) для ЭТОГО вызова; без него общий FAILOVER_MAX. Кап передаёт
                      # tunnel-ветка (TUNNEL_RETRY_MAX), иначе её лог обещал бы паузу, которой нет.
    _cap=${1:-$FAILOVER_MAX}
    # Бэкофф растёт от ПРОВАЛА ПЕРЕБОРА, а не от аварии провайдера. Посреди объявленной аварии сюда приходит только КОНТРОЛЬНЫЙ
    # свип (прочие ступени гасит гейт аплинка), его ритм — WANOUT_MAX; удвоение лишь съедало бы его окна (клапан открылся, а
    # пауза перебора ещё не вышла) и отодвинуло бы первую НАСТОЯЩУЮ попытку после возврата связи.
    if wan_out_now; then log "идёт авария провайдера — паузу перебора не наращиваю (ритм задаёт контрольный свип)"; return 0; fi
    _b=$(( $(fo_retry) * 2 ))
    [ "$_b" -gt "$_cap" ] && _b=$_cap
    echo "$_b" > "$FAILOVER_BACKOFF"
    log "перебор не помог → следующая попытка не раньше чем через $((_b / 60)) мин"
    return 0
}
fo_backoff_reset() {
    rm_if "$STATE.dns-warn" 2>/dev/null
    [ -f "$FAILOVER_BACKOFF" ] || return 0
    rm -f "$FAILOVER_BACKOFF" 2>/dev/null
    log "бэкофф перебора сброшен (здоровье вернулось)"
    return 0
}
# Здоровье вернулось: снять бэкофф и закрыть эпизод «интернета нет» (иначе письмо «связь
# вернулась» не ушло бы никогда — inet_reachable зовётся только в аварии). Здесь же — ТИХОЕ закрытие эпизода «прямой режим»
# (vpn_ok_quiet): health_back стоит в ОБЕИХ ветках здоровья, а несущую после аварии нередко везёт уже AmneziaWG — перебор,
# выбор сервера в панели, удачный cross пишут NORMAL мимо «VPS ОЖИЛ», и эпизод, закрываемый лишь в ветке туннелей, лежал до
# ребута: следующее падение уходило без письма (ревью с.97).
health_back() { fo_backoff_reset; wan_out_clear; vpn_ok_quiet; }

# FAILOPEN — это СОСТОЯНИЕ СЕТИ, а не строка в файле: пока в table 1000 висит default в дохлую
# несущую, «прямой режим» — блэкхол, а не fail-open. ГРАБЛЯ (диаг тестера 08.08.2026, VPS мёртв,
# провайдер жив): ФАЗА 0 плагина (`transport.sh failover` чинит несущую НА МЕСТЕ) поднимает
# демонов и ВОЗВРАЩАЕТ `default dev xtun` ещё до того, как выяснится, что сервер не отвечает, —
# а ветка «уже FAILOPEN — без изменений» несущую не трогала. Итог: весь маркированный трафик
# уезжал в никуда, и вместе с ним DNS (set_xray_dns метит 1.1.1.1/8.8.8.8 В туннель) ⇒ dnsmasq
# переставал резолвить ВООБЩЕ ВСЁ при живом WAN. Тем же путём откатывался и ручной
# `transport.sh down`: следующий тик поднимал несущую обратно.
# safety_off здесь не помощник — он снимает `default dev awg0` и про альт-несущую не знает;
# владелец релинквиша = ПЛАГИН (он же вернёт прямой DNS и снимет свои OUTPUT-марки).
# ПОЧЕМУ ЭТО НЕ ДЕРЁТСЯ С РУЧНЫМ ПОДЪЁМОМ: зовём только из состояния FAILED, а КАЖДЫЙ плагин на
# up/down чистит xstate (grep `enodia-watchdog.xstate` — все пять) ⇒ после ручного switch/heal мы
# видим HEALTHY и даём несущей нормально пройти лестницу. Новый плагин обязан делать так же.
# «ВЫКЛ» WITHOUT AmneziaWG: THE SAME SERVER AGAIN (user 26.10.2026). Mode «Выкл» means «no other server, no other protocol» — not
# «never again»: with AmneziaWG absent the tick downed the tunnel after two empty egress probes and never raised it, and a BE6500
# tester sat 11.5 h direct until an update happened to raise the same server — which carried at once. The direct mode is the WATCHDOG's (FAILOPEN + FAILED, our own
# safety, not the person's toggle: `.vpn-off` is never read or written here — a carrier verb refuses under it, C116, and off_bail
# undoes our raise). Pause — the ladder's (fo_retry, cap TUNNEL_RETRY_MAX: 10 → 20 → 30 min), stamp — FAILOVER_STAMP, the first
# from the fall. Carries ⇒ the carrier stays, and NORMAL + «VPN восстановлен» are written by the healthy branch of the next tick (one
# owner of the transition, as the fallback's rollback above); does not ⇒ down again, the pause grows.
off_retry_same() {
    _ors=$(fo_retry); [ "$_ors" -gt "$TUNNEL_RETRY_MAX" ] && _ors=$TUNNEL_RETRY_MAX
    _orl=$(( _ors - $(stamp_age "$FAILOVER_STAMP") ))
    if [ "${1:-}" != road ] && [ "$_orl" -gt 0 ]; then
        log "$TRANSPORT режим=off: прямой режим (тот же сервер — снова через $(( (_orl + 59) / 60 )) мин)"
        return 0
    fi
    wd_switch_take "повтор того же сервера $TRANSPORT"
    if [ -f "$ENODIA_DIR/selection-journal.sh" ]; then
        sh "$TRANSPORT_SH" select-recover >>"$LOG" 2>&1 || { wd_switch_drop; return 1; }
    fi
    date +%s > "$FAILOVER_STAMP"
    log "$TRANSPORT режим=off: пробую тот же сервер снова"
    sh "$TRANSPORT_SH" up "$TRANSPORT" --defer-replay >>"$LOG" 2>&1
    _orup=$(cat "$CARRIER_UP_STAMP" 2>/dev/null)
    off_bail "повтора того же сервера $TRANSPORT"
    # The switching lock is HELD from the raise to the verdict, the probes judge under it (HEALTH_OWN_LOCK — ByeDPI keeps its hands off
    # under a foreign lock). Dropped for the probe (review s.166 r1), it could not be taken back while «Компоненты» held its empty lock
    # for an apply: the tick left its own dead raise up — the route, the tunnel's DNS, an empty verdict (review s.166 r3).
    if HEALTH_OWN_LOCK=1 ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health "$TRANSPORT" >>"$LOG" 2>&1; then
        wd_switch_drop
        log "$TRANSPORT режим=off: тот же сервер снова везёт — остаюсь на нём"
        return 0
    fi
    # A failed probe of a carrier seconds old is no verdict yet (CARRIER_GRACE — a live xray failed a probe 19 s after its start,
    # measured): asked once more when the grace is over, in this tick, before the carrier goes down and the pause grows (review s.166 r2).
    _org=$(stamp_age "$CARRIER_UP_STAMP")
    if [ "$_org" -lt "$OFF_RETRY_SETTLE" ]; then
        sleep $((OFF_RETRY_SETTLE - _org))   # fixed-wait: the carrier's warm-up grace (the healthy branch waits it out the same way), not a start
        off_bail "повтора того же сервера $TRANSPORT"
        if HEALTH_OWN_LOCK=1 ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health "$TRANSPORT" >>"$LOG" 2>&1; then
            wd_switch_drop
            log "$TRANSPORT режим=off: тот же сервер снова везёт (после прогрева) — остаюсь на нём"
            return 0
        fi
    fi
    # Still under our lock: a carrier raised after ours anyway (its up-mark moved — a raise that takes no switching lock) is not ours
    # to take down (review s.166 r1).
    if [ "$(cat "$CARRIER_UP_STAMP" 2>/dev/null)" != "$_orup" ]; then
        log "$TRANSPORT режим=off: пока шла проверка, несущую поднял кто-то другой — не снимаю"
        wd_switch_drop; return 0
    fi
    ensure_direct_mode "$TRANSPORT" force || { wd_switch_drop; return 1; }
    wd_switch_drop
    echo FAILED > "$XSTATE"
    if main_road_gate probe fresh; then
        main_road_episode
        printf '%s\n' "$_road_episode" > "$ROAD_FO"
        return 0
    fi
    rm -f "$ROAD_FO"
    fo_backoff_bump "$TUNNEL_RETRY_MAX"
    log "$TRANSPORT режим=off: тот же сервер не везёт → прямой режим"
    return 0
}

# Direct DNS verdict of a confirmed direct route (direct_verified rc 0|2): one log line per dead-DNS episode.
direct_dns_note() {
    if [ "$1" = 0 ]; then rm -f "$STATE.dns-warn"
    elif [ ! -f "$STATE.dns-warn" ]; then : > "$STATE.dns-warn"; log "прямой режим: DNS не отвечает"; fi
}
ensure_direct_mode() {
    [ "$1:$TRANSPORT" != masque:masque ] || wd_masque_guard
    _ed_rc=0; _ed_downed=0; _ed_vrc=0
    if command -v xrd_main_absent >/dev/null 2>&1; then
        xrd_main_absent
        case "$?" in
            0) ;;
            1) sh "$TRANSPORT_SH" cold xray >>"$LOG" 2>&1 || _ed_rc=1 ;;
            *) _ed_rc=1 ;;
        esac
    fi
    _ed_read=0; _ed_routes=$(carrier_default_rows) || _ed_read=1
    if [ "$_ed_rc:$_ed_read:${2:-}:$_ed_routes" = 0:0:: ]; then direct_verified 0 || _ed_vrc=$?; fi
    if [ -n "$_ed_routes" ] || [ "${2:-}" = force ] || [ "$_ed_read" != 0 ] || [ "$_ed_vrc" = 1 ]; then
        [ -z "$_ed_routes" ] || log "FAILOPEN: default in table 1000 ($_ed_routes), releasing carrier"
        sh "$TRANSPORT_SH" down "$1" >>"$LOG" 2>&1 || _ed_rc=1
        carrier_dns_refresh
        _ed_downed=1; _ed_vrc=0
        [ "$_ed_rc" != 0 ] || direct_verified 0 || _ed_vrc=$?
    fi
    case "$_ed_rc:$_ed_vrc" in
        0:0|0:2) direct_dns_note "$_ed_vrc" ;;
        *) log "FAILOPEN: снятие несущей или Xray REDIRECT ещё не подтверждено"; return 1 ;;
    esac
    [ "${2:-}" != force ] && [ "$_ed_downed" = 1 ] || return 0
    echo "FAILOPEN" > "$STATE" && echo FAILED > "$XSTATE" || return 1
    # ВЕРДИКТ ВОЗВРАЩАЕМ СВОИМ ИМЕНЕМ. `down` у КАЖДОГО плагина делает `rm -f` по xstate (штатно:
    # так ручной switch не дерётся со сторожем — см. коммент выше), но здесь down зовём МЫ, и
    # вместе с ним теряется ровно то состояние, на котором держится троттл лестницы. Без этой
    # строки следующий тик читал пустой файл как HEALTHY ⇒ провал шёл «первой осечкой» → SUSPECT,
    # ещё через тик ветка `xcur != FAILED` заново крутила ВЕСЬ пул и ПОВТОРНО слала письмо
    # «резервы недоступны» (здешний notify() без throttle): пауза вместо 10→20→30 мин выходила
    # ~4 мин. Файл эпизода тем же rm тоже уходит, но он ПОАТТЕМПТНЫЙ (лестница начинается с
    # episode_reset), поэтому его не восстанавливаем — только вердикт.
}

wd_safety_off() {
    _wdso_rc=1; _wdso_vrc=1
    if [ -f "$SWITCH_VPN" ]; then
        _wdso_rc=0; sh "$SWITCH_VPN" safety-off >>"$LOG" 2>&1 || _wdso_rc=$?
        case "$_wdso_rc" in
            0|2) _wdso_vrc=0; direct_verified 0 || _wdso_vrc=$? ;;
        esac
    fi
    case "$_wdso_vrc" in
        0|2) direct_dns_note "$_wdso_vrc"; return 0 ;;
    esac
    log "FAILOPEN: safety-off did not confirm direct mode"
    finish 1
}

# Эскалация awg→другой транспорт (вариант A). Зовётся, когда awg-пул исчерпан и система
# уже в safety_off (прямой = SAFE-пол). Цель выбирает ОРКЕСТРАТОР (transport.sh next awg —
# первый готовый не-awg по реестру, обычно xray/hy2). Возвращает маркировку (safety_off её
# снял), поднимает цель, при нужде перебирает её пул. 0 — встали; 1 — цель тоже мёртва
# (прямой). Анти-петля: не лезет в транспорт, уже пробованный в этом эпизоде.
cross_awg_to_other() {
    other=
    if [ "$(fo_escalate)" = cross ]; then
        other=$(cross_target_from_awg)
        if [ -n "$other" ] && episode_has "$other"; then other=; fi
    fi
    [ -n "$other" ] || [ "$1" = direct-first ] || return 1
    # A panel switch must not land between our trial's rollback and safety-off.
    wd_switch_take "смену транспорта с AmneziaWG"
    off_bail "смены транспорта с AmneziaWG"
    _wd_rtrim "$ENODIA_STATE/.transport"
    [ "${_wrt_v:-awg}" = awg ] || finish
    if [ "$1" = direct-first ]; then
        wd_safety_off
        off_bail "снятия несущей"
        echo FAILOPEN > "$STATE"
    fi
    [ -n "$other" ] || { wd_switch_drop; return 1; }
    # ДО отметки в эпизоде: цель, до которой из-за аварии провайдера дело не дошло, не «пробована».
    ladder_wan_gate "cross на $other"
    episode_add "$other"
    olbl=$(transport_label "$other")
    # «УПАЛ» — только если awg0 в эту загрузку ХОТЬ РАЗ был живым. Иначе падения не было: несущую
    # не смогли ПОДНЯТЬ (битый конфиг, ключи, бинарь), и письмо «AmneziaWG упал» отправляет
    # человека искать аварию там, где её нет, — тот же класс лжи, ради которого заведён AWG0_SEEN
    # (ревью 3, 06.09.2026).
    if [ -f "$AWG0_SEEN" ]; then
        _xw="упал"; _xwe="went down"
        _xwl="Все awg-серверы недоступны."; _xwle="All awg servers are unreachable."
    else
        _xw="не поднялся"; _xwe="failed to come up"
        _xwl="Интерфейс awg0 не удалось создать вовсе (конфиг, ключи или бинари)."
        _xwle="awg0 could not be created at all (config, keys or binaries)."
    fi
    log "awg-пул исчерпан → cross: пробую $other"
    _xsc=0; tsw "$other" || _xsc=1   # оркестратор: релинквиш awg + mark-core + подъём $other
    # ПЕРЕХОД — ПО ФАКТУ (код `switch` И флаг), как у cross туннеля: неудачный подъём цели `switch` откатывает флаг на awg и
    # поднимает awg0 обратно — с `default` в table 1000 к мёртвому VPS, — а `health <цель>` у НЕАКТИВНОГО транспорта отвечает 0.
    # Судом по одной пробе тик писал NORMAL/HEALTHY, слал письмо «перешли на $olbl» и оставлял блэкхол до следующей осечки awg.
    _xaw=1; _xafl=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    [ "$_xafl" = "$other" ] || _xaw=0
    [ "$_xsc" = 0 ] || _xaw=0
    if [ "$_xaw" = 1 ] &&
        { ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health "$other" >>"$LOG" 2>&1 || wd_alt_failover "$other"; } &&
        { [ "${_wf_rc:-}" != 5 ] || doh_probe 2; }; then
        off_bail "перебора резервов $other"
        carrier_client_routing "$other" || finish 1
        echo NORMAL > "$STATE"; echo HEALTHY > "$XSTATE"
        wd_switch_drop
        ip=$(ext_ip)
        # «be7000 меню -> Протокол» тут стояло с тех пор, когда протокол переключал ПК-скрипт.
        # Он этого давно не умеет (весь выбор — в панели), и письмо отправляло человека в
        # несуществующий пункт меню ровно в тот момент, когда он растерян. Адрес один: :8088.
        if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
            notify_ev "cross-switch" 0 "BE7000: AmneziaWG $_xwe -> switched to $olbl" \
"$_xwle The router switched over to $olbl automatically.
External IP: ${ip:-unknown}.
To go back to AmneziaWG: panel :8088 -> the VPN card."
        else
            notify_ev "cross-switch" 0 "BE7000: AmneziaWG $_xw -> перешли на $olbl" \
"$_xwl Роутер автоматически переключился на $olbl.
Внешний IP: ${ip:-неизвестен}.
Вернуться на AmneziaWG: панель :8088 -> карточка VPN."
        fi
        told_fall_back "$olbl" "$olbl"   # after the move's own word: the journal reads «left», then «back»
        return 0
    fi
    off_bail "перебора резервов $other"
    if [ "$_xaw" = 1 ] && [ "$other" = trusttunnel ]; then wd_tt_escalate; fi
    # Снимаем ТО, что несёт по флагу: цель (встала, но не везёт; или подъём не удался, а откатываться не на что) — её `down`;
    # откат на awg — его маршрут снимает safety-off ниже, а `down` неактивной цели полез бы в чужую несущую.
    if [ "$_xafl" != awg ]; then ensure_direct_mode "$other" force || reserve_path_clear || finish 1; fi   # the DNS: safety-off next
    off_bail "снятия $other"
    wd_safety_off
    off_bail "снятия несущей"
    echo FAILOPEN > "$STATE"; echo FAILED > "$XSTATE"
    wd_switch_drop
    if [ "$_xaw" = 1 ]; then log "cross: $other тоже недоступен → прямой режим"
    else log "cross: $other не поднялся (флаг: ${_xafl:-—}) → прямой режим"; fi
    return 1
}

# Сколько резервных конфигов в configs/ (кроме активного). busybox-safe.
count_backups() {
    a=$(cat "$ACTIVE_NAME" 2>/dev/null)
    c=0
    for f in "$CONFIGS_DIR"/*.conf; do
        [ -f "$f" ] || continue
        [ "$(basename "$f" .conf)" = "$a" ] && continue
        c=$((c+1))
    done
    printf '%d' "$c"
}

# Возраст (сек) с момента записи stamp-файла; нет файла → большое число.
# Возраст отметки-троттла. Штампы лежат в /tmp ⇒ рождаются ПОСЛЕ загрузки: «старше аптайма» —
# это скачок часов, а не давность, и age_since вернёт 0 (троттл НЕ истёк). Иначе один шаг часов
# разом открывал все окна: лестница failover, бэкофф, возврат домой — всё в одном тике.
stamp_age() {
    if [ -f "$1" ]; then      # -f, not -r: a FIFO planted under the stamp's name must not hold the tick
        t=; _st2=
        { IFS= read -r t || :; IFS= read -r _st2 || :; } 2>/dev/null < "$1"
        [ -z "$_st2" ] || t=0
        case "$t" in ''|*[!0-9]*) t=0 ;; esac
        age_since "$t"
    else
        echo 999999
    fi
}

# Запустить перебор резервов через switch-vpn.sh и выставить STATE по коду:
# 0 — встали на резерв (NORMAL); 1 — прямой режим (FAILOPEN). Письма шлёт switch-vpn.
# Status 4 means the switch owner could not confirm teardown; 6 — the walk's ceiling came before the end of the list.
run_failover() {
    _wf_rc=0
    # A switch started after this tick's gate wins, as in tsw: the reserve sweep over it would undo the person's choice — or run beside
    # a background raise of a server's new config (subs-update.sh refresh_awg; review s.136 r2, L3).
    if [ -e "$SWITCH_LOCK" ]; then log "идёт смена транспорта или сервера (лок) — перебор резервов не начинаю, тик дальше не ведёт"; finish; fi
    date +%s > "$FAILOVER_STAMP"
    if sh "$SWITCH_VPN" failover >>"$LOG" 2>&1; then
        off_bail "перебора серверов AmneziaWG"
        carrier_client_routing awg || finish 1
        echo "NORMAL" > "$STATE"
        log "failover: встали на резерв ($(cat "$ACTIVE_NAME" 2>/dev/null))"
        told_fall_back "резервный сервер AmneziaWG $(cat "$ACTIVE_NAME" 2>/dev/null)" "the AmneziaWG backup server $(cat "$ACTIVE_NAME" 2>/dev/null)"
        return 0
    else
        _wf_rc=$?
        off_bail "перебора серверов AmneziaWG"
        if [ "$_wf_rc" = 4 ] || { command -v xrd_main_absent >/dev/null 2>&1 && ! xrd_main_absent; } ||
            ! _wf_routes=$(carrier_default_rows) || [ -n "$_wf_routes" ]; then
            log "FAILOPEN: AWG failover did not confirm direct mode"
            finish 1
        fi
        [ "$_wf_rc" != 5 ] || return 1
        echo "FAILOPEN" > "$STATE"
        log "failover: резервы недоступны → прямой режим"
        return 1
    fi
}
# The AmneziaWG ladder: its reserves, another transport, and only then a longer pause — not for servers nobody has asked yet.
awg_ladder() { run_failover || cross_awg_to_other || [ "$_wf_rc" = 6 ] || fo_backoff_bump; }

# Бинарь для чтения handshake. ПОРЯДОК: сперва НАШ awg, потом системный wg — инвариант проекта
# «handshake читает awg, НЕ wg» (`wg_bin()` в transport-awg.sh). На стоке wg нет, но там, где он
# есть (дев-роутер/чужая сборка), обычный wg не понимает A-параметры AmneziaWG.
WG=""
[ -x "$ENODIA_BIN/awg" ] && WG="$ENODIA_BIN/awg"
[ -z "$WG" ] && command -v wg >/dev/null 2>&1 && WG=wg

# Тест-хук/ручной вызов: только проход health доп-выходов (для железо-проверки Ф2 без ожидания
# 180с+тика; cron зовёт watchdog БЕЗ аргумента и идёт полным циклом ниже).
[ "$1" = slot-sweep ] && { slot_health_sweep; exit 0; }

# ИДЁТ ЛИ ПРЯМО СЕЙЧАС ЧУЖОЕ ПЕРЕКЛЮЧЕНИЕ — вопрос ОДИН на два места, и второе его не задавало.
# Гейт `SWITCH_LOCK` стоит у тика ПЕРВЫМ (ниже по файлу): выше boot-grace, выше WAN-гейта, выше
# любых веток возврата — пока лок жив, тик не делает НИЧЕГО. А вердикт обещал окно попытки, и
# панель писала «попытка на ближайшей проверке» посреди установки компонента (packages.sh держит
# лок на всю закачку с GitHub) или ручной смены сервера (switch-vpn.sh — на весь свип пула).
# Тот же класс, что закрывали круги 3, 8, 9 и 11: гейт, который тик проходит ПЕРЕД действием, у
# вердикта не спрошен (ревью подшага 2, круг 14).
# О ПРОТУХАНИИ СУДИМ ТЕМ ЖЕ СПОСОБОМ, ЧТО И ГЕЙТ, иначе разъедутся: возраст по MTIME файла, а не
# по содержимому (лок заводят через `: > файл`, внутри пусто — `stamp_age` прочитала бы там ноль,
# то есть «протух» СРАЗУ); нет `date -r` в сборке — НЕ ГАДАЕМ и считаем лок живым. Возраст
# считается ОДИН раз и здесь же: строке журнала у гейта хватает порога, число ей не нужно.
SWITCH_STALE=${SWITCH_STALE:-1800}      # дольше этого не длится ни одна наша операция (то же число, что у LOCK_STALE)
# ДЕРЖАТЕЛЬ С ПИДОМ ВНУТРИ (сторож — wd_switch_take, панель — hold_switch, с 02.10.2026) судится ещё и по ЖИЗНИ: CGI, у которого
# закрыли вкладку, uhttpd бьёт SIGKILL, ловушка молчит — и лок мёртвого держателя выключал сторожа на SWITCH_STALE (30 мин) без
# единой починки. Мёртв ⇒ не держит; жив — дальше прежний потолок по возрасту (зависший живой держатель тоже не вечен).
# …НО СМЕНУ CGI ВЕДЁТ ЕГО ПОТОМОК, и SIGKILL от uhttpd его не трогает (ревью с.96, круг 2): пид мёртв, а оркестратор или switch-vpn
# ещё работают — лок держит ИХ смену, и снять его значило бы вести лестницу поверх неё.
switch_lock_held() {
    [ -e "$SWITCH_LOCK" ] || return 1
    _slp=$(cat "$SWITCH_LOCK" 2>/dev/null | tr -cd '0-9')
    case "$_slp" in ''|*[!0-9]*) ;; *) [ -d "/proc/$_slp" ] || switch_work_alive "$_slp" || return 1 ;; esac
    _slm=$(date -r "$SWITCH_LOCK" +%s 2>/dev/null)
    case "$_slm" in ''|*[!0-9]*) return 0 ;; esac
    [ "$(age_since "$_slm")" -lt "$SWITCH_STALE" ]
}

# …И ВТОРОЙ ГЕЙТ ТИКА — СОБСТВЕННЫЙ ЛОК СТОРОЖА, он стоит СТРОКОЙ НИЖЕ первого (круг 15). Прошлый
# прогон, унесённый `kill -9`/OOM, оставляет лок, и тик выходит по нему до `LOCK_STALE` — полчаса
# без единой проверки: ни возврата, ни failover, ни rule-heal. Вердикт же обещал «попытку на
# ближайшей проверке» — то же враньё, что закрыл круг 14 строкой выше.
# ВОПРОС ОДИН — «ДЕРЖАТЕЛЬ ЖИВ ИЛИ ЕГО УНЕСЛО», и отвечает на него ПИД, а не возраст. Перебор
# туннельных резервов идёт БЕЗ switching-лока (его берёт только `transport.sh switch`, а `failover`
# уходит прямо в плагин) и на десятке конфигов подписки занимает минуты — по возрасту живой прогон
# неотличим от убитого (круг 16). Спрашиваем /proc, как проект спрашивает про heal; разбор cmdline
# здесь не нужен — у `heal_running` ложное «жив» выключало починку до ребута, а тут оно лишь
# промолчит, и это безопасная сторона.
# ВОЗРАСТ ОСТАЛСЯ РОВНО ДВУМ ВОПРОСАМ, и оба не про «идёт ли тик»:
#   · старше `LOCK_STALE` — не помеха ВООБЩЕ: такой лок тик перехватывает сам и работает дальше;
#   · пид НЕИЗВЕСТЕН (лок от прежней копии сторожа либо микросекундная щель между записью лока и
#     записью пида) — тогда судим по возрасту: пережил период проверок (`TICK_STUCK`, те же два
#     пропущенных тика, что у `wan_out_now`) ⇒ это уже не щель, а мёртвый держатель. Прежнее
#     «неизвестность ⇒ молчим» не самоисцелялось: запись пида стоит НИЖЕ гейта лока, и пока лок
#     жив, ни один тик до неё не доходит — молчание держалось столько же, сколько беда (круг 17).
# НИЖНЕГО ПОРОГА У ИЗВЕСТНОГО ПИДА НЕТ: он достался от круга 15, когда «идёт ли тик сейчас» отвечал
# ТОЛЬКО возраст, и после круга 16 просто слепил вердикт на первые пять минут после смерти прогона.
LOCK_STALE=${LOCK_STALE:-1800}
TICK_STUCK=${TICK_STUCK:-300}
tick_lock_stuck() {
    [ -e "$LOCK" ] || return 1
    _tla=$(stamp_age "$LOCK")
    [ "$_tla" -lt "$LOCK_STALE" ] || return 1
    _trp=$(cat "$WD_PID" 2>/dev/null | tr -d ' \r\n')
    case "$_trp" in
        ''|*[!0-9]*) [ "$_tla" -ge "$TICK_STUCK" ] ;;
        *) [ ! -d "/proc/$_trp" ] ;;
    esac
}

# ВЕРДИКТ «ГДЕ МЫ СТОИМ» — верб `standing` (его читает шапка панели через cgi-bin/status и дамп).
# ЗАЧЕМ. «На резерве ли роутер и вернётся ли домой» не считал НИКТО: экран «Резервирование» сравнивал
# сам транспорт с домашним и врал в трёх случаях — резерв по СЕРВЕРУ awg называл «дома» (сервер не
# сравнивался), прямой режим — тоже «дома» (туннельная ветка оставляет `.transport` прежним), а
# возврат обещал и для пары туннель→туннель, у которой ветки возврата нет. Правила возврата живут в
# ЭТОМ файле, значит и ответ отсюда — через те же предикаты, что у веток тика.
# БЕЗ СЕТИ И БЕЗ ЛОКА СТОРОЖА: зовут на каждом опросе шапки, и выходим ДО всего, что тик меняет. Кроме
# файлов — только лёгкие вопросы владельцам (`transport.sh configured/list/ready/installed/next`, `ip link`);
# `list` без кэша может разово пробовать NFQUEUE под xtables-локом — status зовёт его и сам, раньше нас.
# Ответ — строки `ключ=значение`, новое поле старого читателя не ломает:
#   standing  none | off | boot | direct | reserve | home | unset
#             (у ТУННЕЛЯ дом и резерв — только по транспорту: домашнего сервера у xray/hy2 нет, и xray на
#             резервном сервере здесь `home` — ограничение модели, выдумывать «дома по серверу» нельзя)
#   back      transport | server | none — есть ли у тика ветка возврата из этого положения
#   back_to   куда вернётся (транспорт или имя сервера awg); пусто при back=none
#   back_in   секунд до окна попытки (-1 — не будет): тик раз в 2 мин и сперва проверяет, жив ли
#             дом, так что это «не раньше», а не обещание
#   mode      off | sticky | home
#   back_why  ЧТО МЕШАЕТ ВОЗВРАТУ. При back=none — почему его не будет вовсе (значения ниже). При
#             back=transport|server — что мешает ПОПЫТКЕ прямо сейчас, В ПОРЯДКЕ ГЕЙТОВ ТИКА:
#             switching (идёт чужое переключение — тик выходит на этом ПЕРВЫМ) · stuck (прошлый тик
#             УНЕСЛО, и его лок держит проверки: судим по живости держателя через /proc, иначе
#             длинный перебор резервов был бы неотличим от смерти) ·
#             дальше СТОРОНЫ РАЗНЫЕ. У awg помеха одна: unhealthy (рукопожатие в зоне гистерезиса).
#             У ТУННЕЛЯ вся лестница лежит ЗА ПРОВАЛОМ ПРОБЫ (свидетели — `.xstate=SUSPECT` либо нет
#             отметки «везла»; проба прошла ⇒ тик уходит домой этим же тиком и помех нет), а внутри —
#             порядок тика: wan (интернета нет вообще) · raising (несущая в эту загрузку ещё не прошла
#             проверку, её поднимают — тик либо бегущий heal) · unwired (проводки нет: правило маркировки
#             снято — тик молча не делает ничего) · unhealthy (несущая не везёт, тик крутит лестницу
#             резервов). Пусто — помех нет.
#             Значения «почему не будет вовсе» (только при back=none):
#             mode (режим не возвращает) · pair (туннель→туннель) · not_ready (дом-туннель не готов) ·
#             blind (сторож не видит awg0: нет интерфейса или бинаря awg) · gone (конфига домашнего
#             сервера нет) · no_orc (не доехал оркестратор transport.sh) · no_switch (нет switch-vpn.sh).
#             РАЗНЫЕ ФАЙЛЫ — РАЗНЫЕ ЗНАЧЕНИЯ: одно на оба заставляло панель называть не тот файл
#             (ревью, круг 6). Пишут САМИ предикаты (`_htb_why`/`_asa_why`),
#             вердикт лишь выбирает: причина уровня ТРАНСПОРТА важнее серверной — при обеих называем её.
#             Экран «Резервирование» говорит ТОЛЬКО по этому полю; новое значение = строка в белом списке
#             cgi-bin/status и текст в панели (стенд сверяет, что верб не печатает неизвестного им)
#             В ПРЯМОМ РЕЖИМЕ (standing=direct) поле отвечает на свой вопрос — «выйдет ли роутер из него САМ»:
#             пусто — выйдет (awg0 подхватит сторож, туннель — лестница по троттлу, при «Выкл» — фолбэк на установленный awg, а
#             без него тот же сервер снова по той же лестнице (off_retry_same, с 26.10.2026), не везшую в эту загрузку несущую тик
#             поднимает первым подъёмом в любом режиме),
#             `noprog` — НЕ выйдет: программы активного протокола нет (ниже). До 26.10.2026 здесь был и `mode` («Выкл» без
#             AmneziaWG тик снимал и больше не поднимал); значение осталось за возвратом СЕРВЕРА выше
#   home_why  ПОЧЕМУ НЕ ВЕРНЁТСЯ ДОМАШНИЙ ПРОТОКОЛ, когда обещан возврат СЕРВЕРА (иначе пусто):
#             значения те же, что у back_why при back=none. Отдельное поле, потому что при обещанном
#             возврате `back_why` отвечает на ДРУГОЙ вопрос — что мешает попытке прямо сейчас
#   back_on_fail  КУДА УВЕДЁТ ПАДЕНИЕ активного транспорта, если это ДОМ (иначе пусто) — второй факт,
#             а не причина: планового возврата может не быть, а роутер всё равно окажется дома, когда
#             текущий транспорт перестанет везти. Считается только при standing=reserve и back=none
#   back_on_fail_at  КОГДА это случится: now (сразу по падению — ветка режима «Выкл») либо pool (после
#             того, как кончатся резервные серверы текущего протокола: перебор идёт ДО эскалации).
#             Без него панель обещала бы переход домой при первом же падении (ревью 7)
# ПОРЯДОК: не настроено и выключено тик гасит раньше всего; прямой режим бьёт резерв (трафик мимо
# любого VPN, где бы ни был дом); `boot` — прямой режим, поставленный НАМИ в ожидании первого подъёма
# awg0, пока сторож ещё будит heal, — это не авария. `unset` — дом-транспорт не задан: его пишет только ручной выбор в панели, а
# авто-cross — нет, и после cross на туннель «дома» было бы той самой ложью, ради которой верб заведён.
fo_standing() {
    _fs_m=$(fo_mode); _fs_s=home; _fs_b=none; _fs_to=""; _fs_in=-1; _fs_why=""; _fs_of=""; _fs_ofa=""; _fs_hw=""
    _fs_t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n'); [ -n "$_fs_t" ] || _fs_t=awg
    _fs_h=$(transport_home)
    _fs_st=$(cat "$STATE" 2>/dev/null)
    _fs_tc=0; [ -f "$TRANSPORT_SH" ] && { sh "$TRANSPORT_SH" configured >/dev/null 2>&1; _fs_tc=$?; }
    if [ "$_fs_tc" = 1 ]; then
        _fs_s=none
    elif [ -f "$ENODIA_STATE/.vpn-off" ]; then
        _fs_s=off
    elif [ "$_fs_st" = FAILOPEN ]; then
        _fs_s=direct
        # `boot` — только у awg и только пока тик НЕ объявил потолок пробуждений heal. Отметка первого
        # подъёма живёт, пока тик не выведет роутер из прямого режима (awg0 может уже появиться, а handshake
        # — быть в гистерезисе или интернет лежать): и после потолка (ушло письмо «сторож перестал пересоздавать»),
        # и после неудачного cross на туннель — по ней одной авария звалась бы «не аварией» до ребута.
        # Граница — метка тика `HEAL_KICK_SAID`, а не счётчик: счётчик доходит до потолка на ПОСЛЕДНЕМ
        # пробуждении, пока heal ещё бежит, а исчерпание тик объявляет лишь следующим тиком (оба случая
        # — независимое ревью). И ТЕ ЖЕ ГЕЙТЫ, что тик проверяет перед пробуждением heal (`have_awg`,
        # `carrier_installed awg`): без конфига или компонента он молча выходит, heal не будит, метки
        # потолка не будет никогда — и `boot` висел бы до ребута (круг 4). Форки — только в этом положении.
        # …И ПЕРВЫЙ ИЗ ЭТИХ ГЕЙТОВ — `wan_up`: тик проверяет аплинк ДО всего остального и при лежащем
        # WAN выходит МОЛЧА — heal не будит, метку потолка не ставит. Без этого вопроса `boot` висел бы
        # до ребута у всякого, у кого пропал провайдер, и панель говорила бы «загружаюсь» вместо «прямой
        # режим» (ревью подшага 2, круг 3; ровно тот же класс, что нашли круги 2 и 4 подшага 1).
        [ "$_fs_t" = awg ] && [ -f "$AWG0_FIRSTUP" ] && [ ! -f "$HEAL_KICK_SAID" ] && wan_up && ! wan_out_now && have_awg && carrier_installed awg && _fs_s=boot
    elif [ "$_fs_t" != awg ] && [ "$(cat "$XSTATE" 2>/dev/null)" = FAILED ]; then
        # Прямой режим туннеля бывает и без строки STATE: ветка «режим off» (AmneziaWG не установлен
        # или не поднялся) снимает несущую и пишет только вердикт FAILED.
        _fs_s=direct
    else
        # Дом — ДВА уровня, и спрашиваем оба, как тик: транспорт и (у awg) сервер. «НЕ на домашнем
        # сервере» — это ПОЛОЖЕНИЕ, а «есть куда вернуться» — ВОЗМОЖНОСТЬ, у которой ещё и файл конфига
        # дома: под одним предикатом удалённый домашний сервер превращал резерв в «дома» (ревью). Дом
        # выбран явно — сравниваем с ним; не выбран — судим как тик (`default`, если такой конфиг есть).
        _fs_away=0
        if [ "$_fs_t" = awg ] && fo_awg_server_off_home; then _fs_away=1; fi
        if [ -n "$_fs_h" ] && [ "$_fs_h" != "$_fs_t" ]; then
            _fs_s=reserve
            if fo_home_transport_back "$_fs_t" standing; then _fs_b=transport; _fs_to=$_fs_h; else _fs_why=$_htb_why; fi
        elif [ "$_fs_away" = 1 ]; then
            _fs_s=reserve
        elif [ -z "$_fs_h" ]; then
            _fs_s=unset
        fi
        # Возврат СЕРВЕРА awg — «сверх», а не «иначе»: у тика это `elif` ПОСЛЕ ветки транспорта, и когда
        # та не сработала (дом-транспорт не готов), тик идёт на домашний сервер — даже при чужом доме-
        # транспорте (найдено независимым ревью: вердикт говорил «не вернёмся», а тик возвращал).
        # …и только если тик вообще входит в awg-ветку (`awg_watchable` — его же вход, см. выше).
        # Гейты — цепочкой, чтобы назвать ПЕРВЫЙ несработавший, И В ПОРЯДКЕ ТИКА: у него это вход в
        # awg-ветку (`awg_watchable || finish`), затем режим, затем «стоим не на доме и есть куда».
        # Порядок «режим раньше awg_watchable» называл бы причиной режим там, где тик не доходит до
        # веток возврата вовсе, — и человек чинил бы не то (ревью подшага 2, круг 2). Причина уровня
        # транспорта (уже в `_fs_why`) важнее серверной.
        if [ "$_fs_b" = none ] && [ "$_fs_away" = 1 ]; then
            _fs_w2=""
            if ! awg_watchable; then _fs_w2=blind
            elif [ "$_fs_m" != home ]; then _fs_w2=mode
            elif ! fo_awg_server_away; then _fs_w2=$_asa_why
            # ПОЛОВИНА ОТВЕТА — ТОЖЕ НЕПРАВДА. Сервер вернётся, а домашний ПРОТОКОЛ — нет, и
            # причина этого уже посчитана выше (`_fs_why` уровня транспорта). Выбрасывая её, экран
            # говорил «сторож вернёт домашний…», а рядом показывал домом протокол, которого не
            # вернёт никогда. Уносим причину в СВОЁ поле: `back_why` при обещанном возврате занят
            # другим вопросом — «что мешает ПОПЫТКЕ» (круг 17).
            else _fs_b=server; _fs_to=$(failover_home_name); _fs_hw=$_fs_why; _fs_why=""
            fi
            [ -n "$_fs_why" ] || _fs_why=$_fs_w2
        fi
    fi
    # ЧТО МЕШАЕТ ПОПЫТКЕ ПРЯМО СЕЙЧАС (при обещанном возврате). Сеть не трогаем: `wan_up` — локальные
    # признаки, свидетелей пробы (`.xstate`, отметку «везла») пишет сам тик, порог рукопожатия — общий
    # предикат с тиком. Отставание — не дольше одного тика (так его и сверяет стенд паритета: два
    # объявленных отставания подряд — провал), а молчание тут стоило бы человеку похода чинить
    # домашний VPS при лежащем провайдере (ревью 9).
    # ГРЕЙС ЗАГРУЗКИ — ОДИН ВОПРОС НА ДВА МЕСТА: им отодвигается окно попытки (ниже) и им же выключается
    # второй свидетель проваленной пробы (в цепочке). Тот же `up_secs` и та же отмена `boot_grace_waived`,
    # что у тика; спрашиваем только при обещанном возврате — отмена форкает оркестратор.
    _fs_grace=0
    if [ "$_fs_b" != none ]; then
        _fs_up=$(up_secs)
        if [ "$_fs_up" -lt "$BOOT_GRACE" ] && ! boot_grace_waived; then _fs_grace=1; fi
    fi
    if [ "$_fs_b" != none ]; then
        # ПОМЕХИ РАЗНЫЕ У РАЗНЫХ СТОРОН, и это не симметрия ради симметрии: у awg-ветки тика гейтов
        # «несущую ещё не поднимали» нет вовсе (отметку `carrier_seen` пишет ТОЛЬКО туннельная ветка),
        # а `wan_up` в путь возврата не входит — при свежем рукопожатии тик идёт пробовать даже с
        # лежащим аплинком. Заимствование туннельных гейтов на сторону awg давало ложную помеху в
        # мире «awg0 жив, маршрут снесён», где тик как раз чинит маршрут и возвращает дом (ревью 12).
        # ПЕРВОЙ — та помеха, на которой тик стоит ПЕРВЫМ, и она общая для обеих сторон: чужое
        # переключение (лок switch-vpn/packages/панели). Тик выходит на ней в самом начале файла,
        # до всего остального, поэтому и у вердикта она возглавляет цепочку (круг 14).
        if switch_lock_held; then _fs_why=switching
        elif tick_lock_stuck; then _fs_why=stuck
        elif [ "$_fs_t" = awg ]; then
            # Единственный гейт awg-пути: свежесть рукопожатия (ветки возврата живут за ней).
            awg_hs_alive "$(awg_hs_age)" || _fs_why=unhealthy
        elif [ "$(cat "$XSTATE" 2>/dev/null)" = SUSPECT ] || { [ "$_fs_grace" = 0 ] && ! carrier_seen "$_fs_t"; }; then
            # ВСЯ ЛЕСТНИЦА ТУННЕЛЯ ЛЕЖИТ ЗА ПРОВАЛОМ ПРОБЫ, и это не деталь, а порядок тика: `health`
            # прошёл ⇒ он тут же идёт веткой возврата и уходит домой ЭТИМ ЖЕ тиком, не заглядывая ни
            # в маршрут, ни в правило, ни в аплинк. У несущей, которая УЖЕ ВЕЗЛА, пустая table 1000
            # (болезнь carrier_route_lost, замерена на AX3600) и мёртвый аплинк при здоровой пробе
            # помехой не бывают (круг 15).
            # Пробу вердикт не делает (он без сети) ⇒ спрашивает СВИДЕТЕЛЕЙ, которых пишет сам тик, и
            # их ДВА:
            #   · `.xstate=SUSPECT` — несущая уже везла и дала осечку;
            #   · НЕТ отметки «везла» (`carrier_seen`) — проба в эту загрузку не проходила НИ РАЗУ.
            #     Одного `.xstate` мало: у такой несущей тик обходит гистерезис и SUSPECT не пишет, а
            #     `up` любого плагина `.xstate` стирает. На нём одном вердикт обещал «попытку на
            #     ближайшей проверке», пока тик молча выходил без правила маркировки ДО РЕБУТА или
            #     трижды подряд поднимал несущую zapret (ревью стенда паритета, 15.09.2026).
            #     Цена второго свидетеля — ложь не дольше тика там, где несущая уже поднята и здорова,
            #     а первой пробы ещё не было: отметку ставит первый же тик, ПРОШЕДШИЙ ГРЕЙС ЗАГРУЗКИ.
            #     ПОЭТОМУ В ГРЕЙСЕ ЭТОТ СВИДЕТЕЛЬ НЕ СПРАШИВАЕМ: /tmp после ребута пуст, отметки нет ни у
            #     кого, а тики грейса выходят ДО пробы. Спрошенный, он весь грейс называл «несущую
            #     поднимают» и прятал окно, хотя первый же тик после грейса уходил домой (ревью 2 стенда
            #     паритета). Окно в грейсе и так отодвинуто (`back_in`), а SUSPECT после ребута не бывает.
            # FAILED сюда не доходит — у туннеля это прямой режим выше по цепочке.
            # ВНУТРИ — порядок гейтов тика после осечки: интернета нет вообще (`inet_reachable`) →
            # несущая ещё не везла (ветка «не поднимали ни разу») → прочее (перебор серверов).
            # ВОПРОС ТОТ ЖЕ, ЧТО У ТИКА, И ЗАДАН ДВАЖДЫ. `wan_up` — жёсткие локальные признаки (нет
            # дефолта, carrier=0), и аварию «линк жив, а транзита нет» он пропускает СОЗНАТЕЛЬНО,
            # чтобы не подавлять законный failover. Тик же в этом месте стоит на `inet_reachable` и
            # выходит со словами «не перебираю, жду аплинка»: ни перебора, ни подъёма несущей не
            # будет. Ответ «идёт ли авария СЕЙЧАС» в стороже уже есть — `wan_out_now` по отметке,
            # которую пишет каждый подтверждающий тик; ею же судит `boot` выше (круги 13 и 16).
            if ! wan_up || wan_out_now; then _fs_why=wan
            elif ! carrier_seen "$_fs_t"; then
                # НЕСУЩАЯ В ЭТУ ЗАГРУЗКУ ЕЩЁ НЕ ВЕЗЛА — у тика дальше ветка «не поднимали ни разу», и её
                # гейты спрашиваем В ЕЁ ПОРЯДКЕ. Не через `carrier_absent_unraised`: тот отвечает на
                # ДРУГОЙ вопрос (снимать ли гистерезис и грейс) и требует пустого маршрута, а ветка тика
                # маршрут не спрашивает вовсе. Через него вердикт говорил «не везёт», пока тик поднимал
                # несущую поверх оставшегося маршрута, молча выходил без правила или ждал бегущий heal
                # (нашёл перебором миров стенд паритета dev/standing-parity-test.sh).
                # heal поднимает её прямо сейчас ⇒ подъём идёт, просто не руками тика.
                if heal_running; then _fs_why=raising
                # …правила `fwmark→1000` нет ⇒ проводки нет (VPN выключили мимо панели ЛИБО её в эту
                # загрузку так и не положили), и тик выходит МОЛЧА, не поднимая ничего. У тика этот гейт
                # стоит ДО счётчика попыток. Вторую половину его условия (`STATE=FAILOPEN` — «прямой
                # режим НАШ») не спрашиваем: с ней вердикт до цепочки не доходит — FAILOPEN выше
                # становится положением `direct`, где веток возврата нет вовсе.
                elif ! carrier_rule_present; then _fs_why=unwired
                # …маршрут стоит, и тик уже видел осечку ⇒ её поднимали, молчит сервер: дальше лестница. Без осечки маршрут ни о чём не
                # говорит: у только что поднятой здоровой несущей он такой же.
                elif { [ "$(cat "$XSTATE" 2>/dev/null)" != SUSPECT ] || ! carrier_route_ready "$_fs_t"; } && [ "$(carrier_tries "$_fs_t")" -lt "$CARRIER_UP_TRIES" ]; then _fs_why=raising
                # …попытки исчерпаны ⇒ тик отдаёт вопрос обычной лестнице.
                else _fs_why=unhealthy
                fi
            else _fs_why=unhealthy
            fi
        elif [ "$_fs_b" = transport ] && [ "$_fs_to" = awg ] && ! awg_watchable; then
            _fs_why=raising
        fi
    fi
    # A missing program is terminal only if the tick has no independent way back.
    # У AmneziaWG тот же тупик — своя ветка тика: `awg.conf` есть, программы нет ⇒ FAILOPEN и выход на КАЖДОМ тике, heal не будят
    # (ревью ветки, круг 1: вердикт отдавал пустую причину, и панель обещала «вернёт сам»). Без `awg.conf` это «не настроен» — не наш вопрос.
    if [ "$_fs_s" = direct ] && ! carrier_installed "$_fs_t" \
       && ! fo_missing_reserve "$_fs_t" "$_fs_m" \
       && { [ "$_fs_t" != awg ] || awg_recoverable "$_fs_t"; }; then
        _fs_why=noprog
    fi
    # «Планового возврата нет» — ещё не «домой не попадём»: падение активного транспорта может увести
    # РОВНО ДОМОЙ, и об этом надо сказать рядом с причиной, в любом режиме (ревью, круг 5).
    # `back=transport` исключён СОЗНАТЕЛЬНО: там домашний протокол вернётся и сам, говорить про
    # падение незачем. А вот при обещанном возврате СЕРВЕРА протокол не вернётся — факт нужен (круг 17).
    if [ "$_fs_s" = reserve ] && [ "$_fs_b" != transport ]; then
        _fs_ofr=$(fo_back_on_fail "$_fs_t")
        [ -n "$_fs_ofr" ] && { _fs_of=${_fs_ofr%% *}; _fs_ofa=${_fs_ofr##* }; }
    fi
    if [ "$_fs_b" != none ]; then
        _fs_cfg=
        case "$_fs_b:$_fs_to" in
            server:*) _fs_cfg=$_fs_to ;;
            transport:awg) _fs_cfg=$(cat "$ACTIVE_NAME" 2>/dev/null | tr -d ' \r\n') ;;
            transport:xray) _fs_cfg=$(head -n1 "$ENODIA_STATE/.xray-active" 2>/dev/null) ;;
        esac
        if wd_home_premium "$_fs_cfg"; then
            wd_home_probe_left "$_fs_cfg"; _fs_in=$_wh_left
        else
            _fs_in=$(( FAILBACK_INTERVAL - $(stamp_age "$FAILBACK_STAMP") )); [ "$_fs_in" -lt 0 ] && _fs_in=0
        fi
        # BOOT-GRACE: первые BOOT_GRACE секунд аптайма тик выходит ДО всего (первичный подъём несущей —
        # забота heal), значит «попытка на ближайшей проверке» в это время обещает раньше срока. Окно
        # меряем тем же up_secs, что и сам грейс, и спрашиваем ТУ ЖЕ отмену (`boot_grace_waived`):
        # с ней тик по грейсу не выходит, и отодвигать окно значило бы обещать ПОЗЖЕ срока (ревью 4–5).
        if [ "$_fs_grace" = 1 ]; then
            _fs_g=$(( BOOT_GRACE - _fs_up )); [ "$_fs_g" -gt "$_fs_in" ] && _fs_in=$_fs_g
        fi
    fi
    printf 'standing=%s\nback=%s\nback_to=%s\nback_in=%s\nmode=%s\nback_why=%s\nhome_why=%s\nback_on_fail=%s\nback_on_fail_at=%s\n' "$_fs_s" "$_fs_b" "$_fs_to" "$_fs_in" "$_fs_m" "$_fs_why" "$_fs_hw" "$_fs_of" "$_fs_ofa"
}
# ЧИТАТЕЛИ НАХОДЯТ ВЕРБ ПО ЭТОЙ СТРОКЕ (cgi-bin/status, dump.sh): старая копия файла аргументов не
# разбирает и на `standing` прогнала бы ПОЛНЫЙ ТИК. Меняешь строку — меняй их гард (сверяет стенд).
[ "$1" = standing ] && { fo_standing; exit 0; }

# Recheck the radio, lease and queue even with all transports off.
if command -v speed_cap_dispatch >/dev/null 2>&1; then
    speed_cap_dispatch
fi

# Не лезем во время ручного переключения страны (switch-vpn.sh держит лок). ВОПРОС «лок жив или
# протух» задаёт общий предикат `switch_lock_held` (объявлен выше, вместе с SWITCH_STALE): его же
# спрашивает вердикт, потому что этот гейт у тика ПЕРВЫЙ — молчать о нём значило бы обещать
# попытку, которой не будет. Две копии суждения о протухании разъехались бы молча.
# …И У ЭТОГО ЛОКА РОВНО ТА ЖЕ БОЛЕЗНЬ, что описана ниже у нашего собственного: держателей
# несколько (панель, switch-vpn, packages/proto-install, а с 03.09.2026 и apply-scripts), любого
# из них может унести `kill -9` или OOM — и тогда пустой файл выключает сторожа НАВСЕГДА, до
# ребута. Это худший отказ живучести: подсистема, которая замечает чужие отказы, молча отказывает
# сама.
# Снимает владелец (daemon-lib.sh::switch_lock_reap) — по УВИДЕННОМУ: вкладка, забравшая тот же мёртвый лок между нашей сверкой и
# снятием, свой не потеряет; и тогда тик не ведём — смена уже идёт (хвост ревью с.96).
if [ -e "$SWITCH_LOCK" ]; then
    _slraw=$(cat "$SWITCH_LOCK" 2>/dev/null | tr -d ' \r\n'); _slm=""
    switch_lock_held && exit 0
    log "switching-лок протух (держатель мёртв или лок старше ${SWITCH_STALE}с) — снимаю"
    switch_lock_reap "$_slraw" "$_slm" || exit 0
    [ -e "$SWITCH_LOCK" ] && switch_lock_held && exit 0
fi

# Один экземпляр за раз. Лок с ОТМЕТКОЙ ВРЕМЕНИ, а не пустой: тик сторожа делает сетевые пробы и
# зовёт плагины (curl, awg setconf, перебор пула) — зависший или убитый -9 экземпляр оставлял бы
# файл НАВСЕГДА, и сторож молча умирал до ребута. Это худший из отказов «живучести»: подсистема,
# которая должна замечать чужие отказы, отказывает сама и никому об этом не говорит. Протухший
# (старше LOCK_STALE) лок перехватываем и пишем об этом в журнал. САМО ЧИСЛО объявлено ВЫШЕ, рядом
# с предикатом `tick_lock_stuck`: его спрашивает и вердикт, а тот считается раньше этой строки.
if [ -e "$LOCK" ]; then
    if [ "$(stamp_age "$LOCK")" -lt "$LOCK_STALE" ]; then exit 0; fi
    log "лок сторожа протух (возраст $(stamp_age "$LOCK")с ≥ ${LOCK_STALE}с) — прошлый тик завис/убит, перехватываю"
fi
date +%s > "$LOCK"
echo $$ > "$WD_PID"        # «держатель жив?» — вопрос вердикта, см. tick_running
# Сигнал — ВЫХОД (C121): ловушка без `exit` снимала лок, а тик шёл дальше — следующий тик входил в середину этого.
wd_exit() {
    rm -f "$LOCK" "$WD_PID"
    wd_switch_drop   # лок смены транспорта — только СВОЙ (wd_switch_take)
    if [ "${up:-0}" -ge "$BOOT_GRACE" ] && [ -f "$ENODIA_STATE/.proto-install.reimage" ] && ! heal_running; then
        sh "$ENODIA_DIR/packages.sh" reimage-recover </dev/null >>"$LOG" 2>&1 &
    fi
}
trap wd_exit EXIT
trap 'exit 1' INT TERM HUP PIPE

# Refresh the warning even when no optional jobs are due. Carrier health
# and recovery must keep running regardless of this sample.
command -v daemon_bg_room >/dev/null 2>&1 && daemon_bg_room || :

# Orphan recovery belongs to the switch owner.
if [ -f "$ENODIA_DIR/selection-journal.sh" ]; then
    sh "$TRANSPORT_SH" select-recover tick "$BOOT_GRACE" >>"$LOG" 2>&1; _sel_rc=$?
    case "$_sel_rc" in 0) ;; 4) exit 0 ;; *) finish ;; esac
fi

# --- Режим поддержки: погасить истёкший туннель (до boot-grace — экспайр важнее) ---
# DRY: watchdog уже бежит cron */2, поэтому reap живёт здесь, а не отдельным демоном. Дёшево
# и идемпотентно (no-op, когда доступ не открыт — гейт [ -s .support-active ] внутри). Ставим
# ДО boot-grace-выхода, но после ребута /tmp сброшен → .support-active нет → сразу no-op.
# With no session, no attempt and no closing it leaves by its first lines, before its libraries (support.sh, «THE TICK'S GATE»);
# so do the updater, WARP and the ECM owner below.
[ -f "$SUPPORT_SH" ] && sh "$SUPPORT_SH" reap >/dev/null 2>&1

# Recover the OUTPUT exemption if the fetching process was killed.
if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
    sh "$ENODIA_DIR/gh-update.sh" fetch-reap >>"$LOG" 2>&1
fi

# --- DoH keepalive: демон https_dns_proxy мог упасть, а dnsmasq форвардит на 127.0.0.1:5053 ---
# Мёртвый прокси при включённом DoH = DNS всего дома лёг (dnsmasq стучит в пустой loopback-порт).
# Несущая при этом жива, DNS-сеттер транспорта не перевызывается ⇒ поднять некому, кроме нас.
# Ставим ДО boot-grace/WAN-гейта: dead-proxy рвёт DNS в ЛЮБОМ состоянии, а старт демона безвреден
# даже при мёртвом WAN (он просто не резолвит, пока WAN не вернётся). Идемпотентно; без .doh-on/
# бинаря doh_enabled=false ⇒ no-op. Независимо от transport-failover ниже. [[doh-direct-modes-backlog]]
# ПАУЗА ПОСЛЕ НЕУДАЧНОЙ ПЕРЕПРОВОДКИ (doh-lib.sh::doh_rearm_due): резолвер не ответил на обоих путях, doh_apply_dns
# откатился, DNS держит прежний путь транспорта — прокси сейчас не нужен никому. Без паузы этот блок и сверка указателя
# ниже гоняли круг «поднять → перепровести → проба → откат» на каждом тике (до минуты под локом и два рестарта dnsmasq).
if doh_want 2>/dev/null && ! doh_running 2>/dev/null && doh_rearm_due; then
    log "DoH: https_dns_proxy не запущен, а DoH нужен (тумблер/авто-режим) → поднимаю"
    doh_start >>"$LOG" 2>&1
fi

# We already own this tick. switch_hold would wait for its own parent.
# No module load or process launch on routers without site rules.
if { [ -e /tmp/.enodia-dns-fwd.active ] || [ -e /tmp/.enodia-dns-fwd.pending ]; } &&
    [ -f "$ENODIA_DIR/dns-fwd.sh" ]; then
    sh "$ENODIA_DIR/dns-fwd.sh" replay held tick >/dev/null 2>&1 || : >> /tmp/.enodia-dns-fwd.pending
fi
# …И ВТОРАЯ ПОЛОВИНА: «ДЕМОН ЖИВ» НЕ ЗНАЧИТ «НА НЕГО СМОТРЯТ». Указатель `00-upstream.conf`
# ставит ТОЛЬКО DNS-сеттер транспорта (первой строкой зовёт doh_apply_dns), а тот срабатывает по
# событию: подъём несущей, switch, тумблер, бут. Если `doh_apply_dns` в это событие не уложился
# (прокси в тот момент лежал, порт не успел), сеттер честно откатывался на прежний путь —
# ТУННЕЛЬНЫЙ или открытый DNS, — а поднявшийся секундой позже демон уже никого не интересовал.
# ЗАМЕРЕНО НА BE7000 02.09.2026 (пересоздание несущей): `.doh-on=on`, прокси слушает 5053 UDP+TCP,
# а весь дом резолвит через 172.29.172.254 при зелёной надписи «Шифрованный DNS: включён» — и так
# до следующего ребута или переключения. Блок выше поднимал демона и на этом останавливался
# («поднять некому, кроме нас») — половина ответа.
# Судим ПО ФАКТУ (строка в конфиге), возвращаем через ВЛАДЕЛЬЦА (`transport.sh dns` → плагин →
# doh_apply_dns), своей записи файла тут нет. Смену транспорта пропускаем: в её окне указатель
# законно чужой, и наш вызов гонялся бы с самим switch'ем.
# Константы адреса прокси берём У БИБЛИОТЕКИ и требуем НЕПУСТЫМИ: без них шаблон вырождался в
# `server=#`, не совпадал НИКОГДА, и тик звал бы сеттер (с рестартом dnsmasq) каждые две минуты —
# ровно это и поймала песочница на старой копии doh-lib.sh. Нечем судить ⇒ не трогаем.
if [ -n "$DOH_ADDR" ] && [ -n "$DOH_PORT" ] && [ ! -e "$SWITCH_LOCK" ] \
   && doh_want 2>/dev/null && doh_running 2>/dev/null && doh_rearm_due \
   && [ -f "$ENODIA_DIR/transport.sh" ] \
   && ! grep -q "server=$DOH_ADDR#$DOH_PORT" /etc/dnsmasq.d/00-upstream.conf 2>/dev/null; then
    log "DoH: резолвер жив, а dnsmasq смотрит мимо него → возвращаю указатель (transport.sh dns)"
    sh "$ENODIA_DIR/transport.sh" dns >>"$LOG" 2>&1
fi
# Ротация лога прокси — ОТДЕЛЬНОЙ строкой, а не внутри doh_start: тот зовётся только когда демон
# УПАЛ, а лог растит как раз ЖИВОЙ (замерено ~3 МБ/сутки в ОЗУ, ротации не было вовсе). Цена тика —
# один `stat`; порог и глубина хвоста заданы в doh-lib.sh, второй копии политики тут нет.
command -v doh_log_rotate >/dev/null 2>&1 && doh_log_rotate
# Якоря СВОЕГО резолвера: адрес чужого сервера может уехать под нами, а на нём висят марка/RETURN
# :443/853 в mangle. Тут — единственное место, где мы это заметим БЕЗ перезапуска демона (doh_start
# зовётся только когда тот упал). Троттл, гейт «резолвер вообще свой?» и сама перестановка правил —
# внутри функции, второй копии политики здесь нет. Каталожные резолверы = мгновенный no-op.
command -v doh_custom_refresh >/dev/null 2>&1 && doh_custom_refresh

# --- Внешний накопитель: вернуть хранилище, если оно пропало из-под ног ---
# Второй (и последний) хук монтирования: первый — heal.sh, но он отрабатывает 1×/boot, а
# флешку могли воткнуть ПОСЛЕ его тика, выдернуть и вставить обратно, или стоковый automount
# отвалился. Без хранилища bin_path отдаёт резидентный путь, транспорт становится «не
# установлен» и ветки ниже честно уводят в fail-open — вот только чинить это по-настоящему
# умеет ровно одно действие: смонтировать обратно. Ставим ДО boot-grace: на буте heal и
# watchdog идут вперемешку, а монтаж безвреден в любом состоянии. Нет маркера .bin-store
# (роутер без накопителя) ⇒ usb-offload выходит первой строкой, no-op.
[ -f "$ENODIA_DIR/usb-offload.sh" ] && sh "$ENODIA_DIR/usb-offload.sh" mount-ensure >>"$LOG" 2>&1

# --- Boot-grace: не мешаем heal.sh поднять несущую на буте ---
# Пойман 07.07.2026: сразу после ребута watchdog (ещё ДО того, как heal поднял xray)
# объявлял транспорт «подтверждённый сбой» → failover → пул исчерпан → safety_off, а
# спустя ~20с heal штатно поднимал xray. Итог — самонаведённый failopen-churn на каждом
# ребуте + залипший FAILOPEN (см. баг сброса STATE ниже). Первые $BOOT_GRACE сек просто
# пропускаем тик: на буте /tmp сброшен → STATE=NORMAL, терять нечего, а здоровый транспорт
# пройдёт health на первом же тике после грейса. Гейт общий — прикрывает и tunnel-, и awg-ветку.
up=$(up_secs)
# Часы — ДО выхода по boot-grace: heal мог сверить их раньше WAN (см. clock_tick_sync), а первый
# честный тик после грейса обязан судить рукопожатие уже с верными часами. Дёшево: после первой
# удачи это один `[ -f ]`, а неудачи библиотека сама ограничивает по числу и паузе.
clock_tick_sync
if [ "$up" -lt "$BOOT_GRACE" ]; then
    # Грейс снимается ТОЛЬКО когда охранять нечего (heal отработал, несущей нет вовсе, ни разу не
    # везла) — см. boot_grace_waived; тик тогда идёт дальше и поднимает несущую веткой «не
    # поднимали ни разу», как сделал бы после грейса.
    if boot_grace_waived; then
        log "boot-grace: uptime ${up}с < ${BOOT_GRACE}с, но heal уже отработал, а несущей нет вовсе — грейс снимаю (бинарь/накопитель приехали после heal, поднять несущую больше некому)"
    else
        log "boot-grace: uptime ${up}с < ${BOOT_GRACE}с — пропускаю тик (первичный подъём несущей за heal.sh)"
        exit 0
    fi
fi

# --- НАБЛЮДЕНИЕ (не решение): видели ли мы awg0 живым в эту загрузку ---
# «Интерфейса нет» — ДВА разных события с одинаковой сигнатурой: несущая УПАЛА (демон умер/OOM —
# про это шлём письмо) и несущую ЕЩЁ НЕ ПОДНИМАЛИ (намерение `.transport=awg` приехало импортом
# бэкапа, а компонент доставили из «Компонентов» — тот ставит, но не активирует). Второе — не
# авария: письмо «awg0 упал — прямой режим» описывает падение того, что не поднималось (замерено
# на AX3600 17.08.2026). Отличить их можно ТОЛЬКО по своей же памяти, поэтому отметку кладём тут,
# ДО всех веток: это наблюдение сторожа, оно не зависит ни от активного транспорта (при xray awg0
# — тёплый резерв, и он тоже считается «был живым»), ни от версии плагинов. Ветка awg0 читает её
# ниже. Мимо boot-grace: там тик выходит раньше, а на буте несущую поднимает heal.
if ip link show awg0 >/dev/null 2>&1; then date +%s > "$AWG0_SEEN" 2>/dev/null || true; fi
# …И ЗДЕСЬ ЖЕ ЗАКРЫВАЕМ ОЖИДАНИЕ ПЕРВОГО ПОДЪЁМА. Отметка `$AWG0_FIRSTUP` значит «прямой режим
# поставили МЫ, ожидая, что heal поднимет awg0 впервые». Снимала её только ветка-потребитель и
# ветка «VPS мёртв», а между ними есть третий путь: STATE успел уйти в NORMAL чужими руками
# (ручная смена сервера в панели пишет его сама) — и отметка доживала до СЛЕДУЮЩЕЙ, настоящей
# аварии, после которой возврат прошёл бы молча и с ложной строкой «поднят ВПЕРВЫЕ» (ревью 3,
# 06.09.2026). Признак «ожидание кончилось» тут ровно один: STATE больше не FAILOPEN — значит из
# прямого режима вышли не через нас. Отметку НЕ снимаем по «awg0 появился»: это как раз тот случай,
# ради которого она и заведена (её читает ветка «VPS жив» ниже, в этом же тике).
if [ -f "$AWG0_FIRSTUP" ] && [ "$(cat "$STATE" 2>/dev/null)" != "FAILOPEN" ]; then
    rm -f "$AWG0_FIRSTUP" 2>/dev/null
fi

# --- Настроен ли транспорт ВООБЩЕ (установка «только панель») ---
# Спрашиваем ОРКЕСТРАТОР (единственный владелец ответа; признак — пустой `.transport` И отсутствие
# awg.conf, см. transport.sh cmd_configured). Код 2 = старая копия скрипта, верб не знаком ⇒ ведём
# себя как раньше: обновление в любом порядке не должно выключать сторожа на рабочем роутере.
# Цена — один fork в два минуты; ответ нужен ДО mipctld-гарда, который иначе создаст маркировку
# с нуля там, где её сознательно не заводили.
TRANSPORT_OK=1
if [ -f "$TRANSPORT_SH" ]; then
    sh "$TRANSPORT_SH" configured >/dev/null 2>&1; _tc=$?
    [ "$_tc" = 1 ] && TRANSPORT_OK=0
fi
# --- …и ВЫКЛЮЧЕН ЛИ VPN ЧЕЛОВЕКОМ (`vpn-toggle.sh off`) -------------------------------------
# Это СОСТОЯНИЕ, а не разовое действие: флаг живёт на /data и переживает ребут (его же читает
# heal). Для сторожа «выключено» и «не настроено» — один и тот же ответ на вопрос «сторожить ли
# несущую»: сторожить нечего, и лезть в ядро нельзя. Поэтому ГАСИМ ТЕМ ЖЕ ФЛАГОМ — иначе пришлось
# бы дублировать оба его следствия (mipctld-гард ниже создал бы маркировку С НУЛЯ там, где её
# сознательно сняли, а лестница failover через две минуты подняла бы несущую обратно — ровно на
# это жаловались: «выключаю zapret, а он воскресает»). Слот-свипы и DoH за finish() остаются:
# «Шифрованный DNS» живёт и без VPN, а слоты свои правила потеряли вместе с `off`.
if [ -f "$ENODIA_STATE/.vpn-off" ]; then TRANSPORT_OK=0; fi
[ ! -f "$ENODIA_STATE/.vpn-off" ] || rm -f "$ROAD_FO"

# --- mipctld-guard: наши MARK+ACCEPT должны стоять ВЫШЕ miwifi/NFQUEUE ---
# ГРАБЛЯ (тестер, 12.07.2026 — [[mipctld-nfqueue-fwmark-split]]): стоковый mipctld инспектирует
# ФОРВАРД через ipt_compiler/NFQUEUE в mangle PREROUTING и реинъектит пакет с mark=0. mark-core
# ставит MARK+ACCEPT ВЫШЕ этих цепочек, но durable-фикс может «сползти»:
#   (1) на буте heal.sh (1×/boot) мог отработать РАНЬШЕ, чем firewall построил ipt_compiler →
#       mark-core сфолбэчил аппендом НИЖЕ miwifi → метка стирается → клиент мимо туннеля;
#   (2) fw3/mipctld пересобирают цепочки и задвигают наши правила вниз.
# Тут (cron */2) дёшево сверяем позиции и, если наш iplist_set-MARK ОТСУТСТВУЕТ ИЛИ стоит НИЖЕ
# первой miwifi-цепочки — переигрываем mark-core (идемпотентно ставит выше). conntrack НЕ трогаем
# (флаш всех соединений раз в 2 мин = дребезг связи; правильный путь берут НОВЫЕ потоки, а гард
# в норме молчит). Где фичи Xiaomi нет (дев-роутер) — miwifi не найден → no-op.
mark_above_miwifi_ok() {
    wd_rows -t mangle -nL PREROUTING --line-numbers
    case "$WD_ROWS" in *miwifi*|*ipt_compiler*|*NFQUEUE*) ;; *) return 0 ;; esac   # фичи Xiaomi нет — сторожить нечего
    # Both positions from the ONE listing: «<ours>:<Xiaomi's>».
    # libxt_MARK prints xset for the masked main mark and set for its pre-upgrade full mask.
    mk=$(printf '%s\n' "$WD_ROWS" | awk -v masked="0x1${PBR_SUFFIX:-/0xf}" '
        /miwifi|ipt_compiler|NFQUEUE/ && mi=="" {mi=$1}
        mk=="" && $2=="MARK" && / match-set iplist_set dst +MARK / && !/ ! / &&
            (($(NF-1)=="xset" && $NF==masked) || ($(NF-1)=="set" && $NF=="0x1")) {mk=$1}
        END {print mk ":" mi}')
    mi=${mk#*:}; mk=${mk%%:*}
    # Маркировки нет ВООБЩЕ и транспорт не настроен («только панель») — сторожить тоже нечего:
    # правил в ядре не заводили, а «починка» их СОЗДАЛА БЫ, вернув маркировку в пустую table 1000
    # на роутере, где человек ещё ничего не выбрал. Различать «нет вовсе» и «сползло вниз»
    # обязательно: второе — настоящий баг, ради которого гард и написан, и он остаётся живым и
    # для слот-режима (доп-выход без основной несущей — правила есть, транспорта нет).
    [ -z "$mk" ] && [ "$TRANSPORT_OK" = 0 ] && return 0
    [ -n "$mk" ] && [ "$mk" -lt "$mi" ]   # MARK есть И выше первой miwifi-цепочки
}
if ! mark_above_miwifi_ok; then
    log "mipctld-guard: маркировка iplist_set ниже/мимо miwifi — переигрываю mark-core"
    restore_marking
fi

# --- Keepalive «доступа домой»: сервер включён, а несущей awgs0 нет ---
# Несущая сервера — такой же демон в userspace, как awg0: умер (OOM, чужой killall, ручной
# kill) — TUN уходит вместе с ним, и поднять его до следующего ребута НЕКОМУ (heal.sh заперт
# boot-локом 1×/boot, а `vpn-toggle repair` зовётся только по rule-heal). Снаружи это выглядит
# как «телефон вчера подключался, а сегодня нет», причём правила фаервола на месте и панель
# показывает «включено». Поймано на железе 30.07: failover звал switch-vpn → awg_setup.sh с
# `killall amneziawg-go` (сам killall вычищен, но страховка нужна и на прочие смерти демона).
# Дёшево (одна `ip link show` в тик) и идемпотентно; флаг server/.on = НАМЕРЕНИЕ человека,
# поэтому решение «поднимать» принимаем по нему, а не по наличию интерфейса.
if [ -f "$VPNSRV_SH" ] && [ -f "$ENODIA_STATE/server/.on" ]; then
    if ip link show awgs0 >/dev/null 2>&1 && [ ! -f "$ENODIA_STATE/server/.reconcile" ]; then
        rm_if "${GO_DEFER:-/tmp/enodia-go-defer}.home"
    elif ip link show awgs0 >/dev/null 2>&1 || ! command -v go_defer_wait >/dev/null 2>&1 || ! go_defer_wait home; then
        _vs_out=$(sh "$VPNSRV_SH" recover 2>&1); _vs_rc=$?
        if [ "$_vs_rc" = 7 ]; then
            [ -f "${GO_DEFER:-/tmp/enodia-go-defer}.home" ] || log "${_vs_out:-доступ домой: запуск awgs0 отложен из-за нехватки памяти}"
            command -v go_defer_next >/dev/null 2>&1 && go_defer_next home
        else
            rm_if "${GO_DEFER:-/tmp/enodia-go-defer}.home"
            log "доступ домой: восстанавливаю включённый сервер awgs0"
            [ -z "$_vs_out" ] || printf '%s\n' "$_vs_out" >>"$LOG"
        fi
    fi
else
    rm_if "${GO_DEFER:-/tmp/enodia-go-defer}.home"
fi

# Транспорт-aware. При активном TUNNEL-транспорте (.transport != awg: xray/hy2/…) awg-логику
# НЕ применяем (иначе watchdog зря гонял бы awg-failover, видя «старый» handshake awg0-резерва).
# ВСЯ работа с tunnel-транспортом идёт через ОРКЕСТРАТОР (transport.sh health/failover/switch/
# down/next) — имя файла плагина знает только он, поэтому ветка generic и hysteria2 станет
# drop-in (без правок watchdog). Лестница на сбой (НЕ цикл — каждый протокол ≤1 раза за эпизод,
# терминал = safety_off):
#   off            → вернуться на AmneziaWG (если установлен), иначе прямой режим.
#   sticky/home    → перебор резервов транспорта (transport.sh failover); исчерпан →
#                    по .failover-escalate: cross → следующий готовый транспорт (transport.sh
#                    next, обычно awg) + его перебор (анти-петля через episode-гард),
#                    direct → прямой режим.
# Анти-дребезг: первая осечка health = SUSPECT (без действий), реакция со 2-го тика.
# После фолбэка на awg .transport=awg → следующий тик идёт обычной awg-веткой.
# Транспорта нет вовсе (установка «только панель»): несущей никто не заводил, чинить нечего.
# Молча — а не строкой в лог каждые две минуты: тик здорового роутера обязан быть тихим, иначе
# лог в ОЗУ растёт ровно там, где ничего не происходит. Выходим ЧЕРЕЗ finish(), а не своим
# `exit 0`: доп-выход (слот) и «Шифрованный DNS» живут БЕЗ основной несущей, и их свипы —
# единственное, что в этом состоянии вообще осмысленно.
# …но ПРАВИЛА НЕ ПРО VPN сторожим и тут: блокировки, запрет IPv6 и «доступ домой» живут без несущей (см. nonvpn_rules_sweep).
if [ "$TRANSPORT_OK" = 0 ]; then nonvpn_rules_sweep; finish; fi

_wd_rtrim "$ENODIA_STATE/.transport"; TRANSPORT=$_wrt_v
if [ -f "$ENODIA_STATE/.carrier-replay" ] && [ -f "$TRANSPORT_SH" ] &&
    ! go_defer_wait replay && [ "$_gd_r" != 3 ] && { [ "$TRANSPORT" = zapret ] || carrier_route_ready "${TRANSPORT:-awg}"; }; then
    case "$_gd_r" in 1|2) _wd_replay_n=$((_gd_r + 1)) ;; *) _wd_replay_n=1 ;; esac
    # Keep the attempt count for this boot even after the debt is paid.
    _wd_replay_rc=0; sh "$TRANSPORT_SH" replay-pending "${TRANSPORT:-awg}" >>"$LOG" 2>&1 || _wd_replay_rc=$?
    if [ "$_wd_replay_rc" != 4 ]; then
        if [ -f "$ENODIA_STATE/.carrier-replay" ]; then go_defer_next replay "$_wd_replay_n"
        else echo "0 0 $_wd_replay_n" > "$GO_DEFER.replay"; fi
    fi
fi
[ ! -f "$ROAD_FO" ] || { road_of main; main_road_episode; }
if [ -n "$TRANSPORT" ] && [ "$TRANSPORT" != "awg" ] && [ -f "$TRANSPORT_SH" ]; then
    TLABEL=$(transport_label "$TRANSPORT")
    xcur=HEALTHY; [ -f "$XSTATE" ] && xcur=$(cat "$XSTATE")
    _wd_tt_profile=; [ "$TRANSPORT" = trusttunnel ] && _wd_tt_profile=$(cat "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null)
    if [ "$TRANSPORT" = masque ]; then _wd_masque_choice=$(wd_masque_choice); fi

    # A mode change or an OOM can change the reserve between switches. A cold raise here
    # only monitors AWG home. The owner selects the replay mode for all callers.
    # An imported choice with no programs must not start a cold reserve.
    if ip link show awg0 >/dev/null 2>&1 ||
       { ! go_defer_wait warm && { carrier_seen "$TRANSPORT" || carrier_installed "$TRANSPORT"; } &&
         { home_cfg=$(cat "$ACTIVE_NAME" 2>/dev/null | tr -d ' \r\n')
           [ "$(transport_home)" != awg ] || [ "$(fo_mode)" != home ] ||
               ! wd_home_premium "$home_cfg" ||
               { wd_home_probe_due "$home_cfg" && _wh_warm_attempt=$home_cfg; }; }; }; then
        wd_switch_take "сверку резерва AmneziaWG"
        _ra_out=$(sh "$TRANSPORT_SH" reserve-awg "$TRANSPORT" 2>&1); _ra_rc=$?
        wd_switch_drop
        if [ "$_ra_rc" = 7 ]; then
            [ -f "$GO_DEFER.warm" ] || log "${_ra_out:-тёплый резерв awg0 отложен из-за нехватки памяти}"
            go_defer_next warm
        else
            rm_if "$GO_DEFER.warm"
            [ -z "$_ra_out" ] || printf '%s\n' "$_ra_out" >>"$LOG"
        fi
    fi

    # HEV_CHECK=1 — путь клиентов через hev судит главный health тика (slot-tun-lib.sh::hev_path_check) и ПРОВЕРКИ ТИКА «встали /
    # вернулись» (cross, возврат домой, откат на прежний): тот же health проверяет кандидатов перебора и прогрев, и залипший путь
    # там стоил бы перезапуска hev и сброса соединений на каждом конфиге. А проверка ПЕРЕХОДА без пути (ревью с.93, круг 3) читала
    # транспорт с мёртвым hev «вернувшимся»: возврат домой → через тик снова «упал» → cross — пара писем каждые 20 минут.
    # HEALTH_REVIVE=1 — a plugin may raise its own dead carrier in place (ByeDPI's ciadpi self-shutdown), but NOT in the direct mode
    # this watchdog took itself (FAILOPEN + FAILED): the carrier is down on purpose, and the revival blinked `default dev xtun` back
    # into table 1000 until ensure_direct_mode took it down — every tick, with a conntrack flush (AX3600, 27.10.2026). The way back
    # from there is the ladder's own retry on its pause (failover / the «Выкл» retry), not this probe. FAILED alone says it: every
    # writer of it in this branch took the carrier down itself, and «Выкл» with AmneziaWG failing to come up keeps STATE NORMAL there
    # — the revival blinked once after the told fall, or brought the carrier back with no «VPN восстановлен» (review s.171 r1).
    _xrv=1; if [ "$xcur" = FAILED ]; then _xrv=; fi
    if HEALTH_REVIVE=$_xrv HEV_CHECK=1 sh "$TRANSPORT_SH" health "$TRANSPORT" >>"$LOG" 2>&1; then
        [ ! -s "$XSTATE.flow.0" ] || printf '' > "$XSTATE.flow.0"
        _xstate_before=$(cat "$STATE" 2>/dev/null)
        if [ "$_xstate_before" != NORMAL ] && uses_marking "$TRANSPORT"; then
            restore_marking && carrier_rule_present || finish 1
            carrier_route_ready "$TRANSPORT"
            case "$?" in
                0) ;;
                1)
                    sh "$TRANSPORT_SH" up "$TRANSPORT" --defer-replay >>"$LOG" 2>&1 || finish 1
                    off_bail "возврата несущей"
                    carrier_route_ready "$TRANSPORT" && carrier_rule_present || finish 1 ;;
                *) finish 1 ;;
            esac
        fi
        # ВИДЕЛИ СВОИМИ ГЛАЗАМИ: несущая этого транспорта в эту загрузку везёт. Дальше провал
        # health читается как ПАДЕНИЕ, а не как «её ещё не поднимали» (см. carrier_seen).
        # Счётчик попыток подъёма сбрасываем тут же: он про НЕЗАВЕРШЁННЫЙ СТАРТ, а старт
        # завершился — иначе первое же падение через неделю аптайма пришло бы с исчерпанным
        # счётчиком и «второй шанс» достался бы не тому случаю.
        # A RETURN, not a first raise: direct mode was ours (FAILOPEN) AND this carrier already carried in this boot — asked BEFORE the
        # mark below. At boot the watchdog writes FAILOPEN while heal raises the carrier; that first raise is no recovery, and «VPN
        # восстановлен» on every boot would describe a failure that never was (the AmneziaWG branch tells the same apart by its
        # first-up mark).
        # …OR a fall was TOLD and its episode is open (failopen_mail → VPN_DOWN_EP; closed by «VPN восстановлен» itself): a server dead
        # since boot never carried, and its return — by the «Выкл» retry, the ladder's failover or a revival by this very probe outside
        # our own direct mode (ByeDPI, AX3600 27.10.2026) — came without the event after the fall's mail (review s.166 r2, walk s.167).
        _xback=0
        if [ "$_xstate_before" = FAILOPEN ] && { carrier_seen "$TRANSPORT" || [ -f "$VPN_DOWN_EP" ]; }; then _xback=1; fi
        carrier_seen_mark "$TRANSPORT"; carrier_tries_reset "$TRANSPORT"
        if [ "$xcur" != "HEALTHY" ]; then echo HEALTHY > "$XSTATE"; episode_reset; log "$TRANSPORT health: ок"; fi
        rm_if "$ROAD_FO"
        doh_follow_carrier ok       # несущая везёт ⇒ резолвер можно вернуть в туннель
        health_back   # бэкофф перебора, эпизоды «интернета нет» и (продержавшись FAILOPEN_STABLE) «прямого режима» закрыты
        # STATE обратно в NORMAL, если несущую подняли МИМО watchdog (типичный boot-race:
        # failopen поставил сам watchdog, а поднял транспорт heal.sh). В NORMAL его писали
        # ТОЛЬКО cross/failover-ветки → без этого STATE залипал в FAILOPEN на здоровом
        # туннеле, и статус/панель/меню врали «прямой режим». health прошёл → трафик идёт
        # через VPN = NORMAL. Идемпотентно: пишем, только если там не NORMAL.
        # ВОЗВРАТ ИЗ FAILOPEN — ЭТО НЕ СТРОКА В ФАЙЛЕ, А ВОССТАНОВЛЕНИЕ ЯДРА. safety_off снял и
        # маршрут, и `ip rule fwmark→1000`; маршрут вернул плагин несущей, а правило кладёт
        # mark-core — и здесь его не звал НИКТО (в awg-ветке это делает restore_awg_carrier, у
        # tunnel-транспортов аналога не было). Итог, ЗАМЕРЕННЫЙ на AX3600 03.09.2026: NORMAL +
        # HEALTHY + полная table 1000 + метки в mangle, а метке некуда вести — весь «VPN-трафик»
        # идёт мимо туннеля при зелёной панели. restore_marking идемпотентен и conntrack не трогает,
        # так что чиним СРАЗУ, а не двумя тиками rule-heal ниже (тот остаётся страховкой на случай,
        # когда правило пропало без смены состояния — fw3-reload, ручное `ip rule del`).
        if [ "$_xstate_before" != NORMAL ]; then
            # ...но ТОЛЬКО тем, кто везёт ПО МАРКЕ. У zapret марок нет вовсе (десинк идёт прямым
            # путём), и mark-core положил бы ему `ip rule` в ПУСТУЮ table 1000 — правила, которых
            # у этого транспорта не бывает по определению. Его проводку (jump ENODIA_ZAPRET)
            # сторожит отдельная ветка split_rules_wiped ниже.
            echo NORMAL > "$STATE" || finish 1
            if [ "$_xback" = 1 ]; then
                if uses_marking "$TRANSPORT"; then
                    vpn_restored_event "$TLABEL снова везёт трафик (проверка здоровья прошла)." "$TLABEL carries traffic again (the health check passed)."
                else
                    vpn_restored_event "$TLABEL снова везёт трафик (проверка здоровья прошла)." "$TLABEL carries traffic again (the health check passed)." \
                        "Обход блокировок снова работает." "Unblocking works again."
                fi
            fi
        fi
        # Rule-heal: health прошёл (несущая xtun жива), но fw3-reload мог снести FORWARD/сплит —
        # переиграть правила, иначе клиент молча идёт мимо туннеля. [[boot-race-fw3-reload-wipes-rules]]
        split_rules_wiped "$TRANSPORT" && heal_split_rules "$TRANSPORT"
        # …и вторая половина того же вопроса: правила на месте, а САМ МАРШРУТ несущей пропал
        # (table 1000 пуста) ⇒ маркированный трафик молча идёт напрямую. См. carrier_route_lost.
        carrier_route_lost "$TRANSPORT" && heal_carrier_route "$TRANSPORT"
        # …и ТРЕТЬЯ половина: маршрут на месте, а `ip rule fwmark→1000` пропал ⇒ метка никуда не
        # ведёт, трафик идёт мимо туннеля при зелёном статусе. См. carrier_rule_lost.
        carrier_rule_lost "$TRANSPORT" && heal_carrier_rule "$TRANSPORT"
        # A: домашний транспорт = awg, а мы на tunnel (после cross) → вернуться на awg,
        # когда awg0 снова жив (он держит handshake тёплым резервом). Только mode=home,
        # троттл FAILBACK_INTERVAL. transport_home пуст → не трогаем (юзер не задавал).
        if fo_home_transport_back "$TRANSPORT"; then
            home_cfg=$(cat "$ACTIVE_NAME" 2>/dev/null | tr -d ' \r\n')
            wd_home_failback_due "$home_cfg" check || finish
            home_road_wait "$(home_road awg "$home_cfg")" home-transport && finish
            _ahs_out=$($WG show awg0 latest-handshakes 2>/dev/null)
            ahs=
            read -r _ ahs _ <<EOF
$_ahs_out
EOF
            case "$ahs" in ''|*[!0-9]*) ahs=0 ;; esac
            if [ "$ahs" -gt 0 ] && awg_hs_alive "$(age_since "$ahs")" \
                && { ! wd_home_premium "$home_cfg" || wd_home_probe_due "$home_cfg"; }; then
                date +%s > "$FAILBACK_STAMP"
                log "home-transport: awg жив → возврат на AmneziaWG"
                # релинквиш tunnel + подъём awg-несущей; неудачный подъём оркестратор откатывает сам и отвечает 1
                if tsw awg '' failback; then
                    failback_event transport "$(transport_label awg)"
                fi
            fi
        fi
        finish
    else
        case "$TRANSPORT:$?" in masque:4) finish ;; esac
    fi

    # A daemon can keep carrying after the drive disappears. Only a failed probe makes
    # installation relevant. A carrier seen this boot falls back independently only if a reserve
    # exists; with nowhere to go, waiting would leave the clients' route and DNS on a dead tunnel.
    _xlost=0
    if ! carrier_installed "$TRANSPORT"; then
        if fo_missing_reserve "$TRANSPORT" "$(fo_mode)"; then _xlost=1
        else
            if [ "$xcur" != FAILED ]; then
                [ "$TRANSPORT" != masque ] || wd_masque_guard
                log "transport=$TRANSPORT, но компонент не установлен — лестницу не кручу (ставить в панели: «Компоненты»)"
                wd_safety_off
                echo "FAILOPEN" > "$STATE"; echo FAILED > "$XSTATE"
                transport_missing_event "$TLABEL"
            fi
            finish
        fi
    fi

    # НЕСУЩУЮ ТОЛЬКО ЧТО ПОДНЯЛИ — не судим её вовсе (ни SUSPECT, ни лестница). Лок смены
    # транспорта к этому моменту уже снят (он держится до старта демонов, а не до рабочего
    # egress), поэтому гард выше сюда не достаёт. Ровно этот зазор красил живой канал в
    # «проверяю…» и мог отменить ручной выбор сервера авто-резервом.
    _cg=$(stamp_age "$CARRIER_UP_STAMP")
    if [ "$_cg" -lt "$CARRIER_GRACE" ]; then
        log "$TRANSPORT health: осечка, но несущую подняли ${_cg}с назад (грейс ${CARRIER_GRACE}с) — жду прогрева"
        finish
    fi

    # Первая осечка → SUSPECT, без действий: ждём подтверждения на след. тике (≈2 мин;
    # зеркало гистерезиса awg-handshake, чтобы не флапать на разовой пробе). Это и
    # начало нового эпизода аварии — сбрасываем episode-гард.
    # КРОМЕ несущей, которой НЕТ ВОВСЕ (carrier_absent_unraised): подтверждать нечего, идём сразу
    # в ветку «не поднимали ни разу» ниже — её собственные гейты (интернет, программа, счётчик)
    # остаются. Сценарий 21 в dev/watchdog-tick-test.sh (+ мутант S).
    if [ "$xcur" = SUSPECT ] && wd_load_defer "$TRANSPORT" 0 1; then finish; fi
    if [ "$xcur" = "HEALTHY" ] && ! carrier_absent_unraised "$TRANSPORT"; then
        wd_load_defer "$TRANSPORT" 0 first
        echo SUSPECT > "$XSTATE"; episode_reset
        log "$TRANSPORT health: осечка (жду подтверждения на следующем тике)"
        # Резолвер уводим УЖЕ на первой осечке, не дожидаясь подтверждения: ждать нечего — если
        # несущая жива, вернём его следующим же тиком, а если мертва, то ровно в эти две минуты
        # человек и лезет менять сервер, и без DNS у него ничего не поднимется.
        doh_follow_carrier suspect
        finish
    fi

    # Интернета нет ВООБЩЕ (линк/дефолт лёг ИЛИ egress-проба через WAN не отвечает дважды
    # подряд) → ни один сервер/транспорт недостижим: перебор бессмыслен. Ждём восстановления
    # аплинка, не трогая транспорт (вернётся health сам).
    if ! inet_reachable; then
        log "$TRANSPORT health: провал, но интернета нет вообще — не перебираю, жду аплинка"
        exit 0
    fi
    # Часы — раньше лестницы, но ЗА WAN-гейтом: Reality/TLS сверяют время, и с отставшими часами
    # перебор резервов хоронил бы живые серверы один за другим (после первой удачи — no-op).
    clock_tick_sync

    # A failed alternate carrier can still have a healthy server. The slot
    # sweep owns recovery of its AWG road, just as for an AWG rider.
    if [ "$_xlost" = 0 ]; then
        if main_road_gate probe; then alt_road_failed || finish 1; finish; fi
        main_road_episode
        if [ "$_wrfo" = 1 ]; then off_retry_same road || finish 1; finish; fi
    fi

    # --- НЕСУЩУЮ В ЭТУ ЗАГРУЗКУ НЕ ПОДНИМАЛИ НИ РАЗУ: это НЕЗАВЕРШЁННЫЙ СТАРТ, а не падение ---
    # ЗАЧЕМ ОТДЕЛЬНАЯ ВЕТКА, если лестница ниже тоже кончается подъёмом. Лестница — это ответ на
    # вопрос «что делать, когда ЭТО СЛОМАЛОСЬ»: она жжёт эпизод, перебирает серверы и в конце
    # эскалации МЕНЯЕТ ТРАНСПОРТ (cross) либо уводит в прямой режим, попутно рассылая письма о
    # падении. Применить её к несущей, которую никто не поднимал, значит отменить выбор человека
    # из-за того, что в момент единственной попытки (heal, 1×/boot) бинарь лежал на ещё не
    # смонтированном накопителе. Правильное действие тут одно и простое: ПОДНЯТЬ.
    # ЗОВЁМ ОРКЕСТРАТОР (`transport.sh up`), а не плагин: имя файла плагина знает только он, и он
    # же переиграет mark-core. Это ровно то, что сделал бы heal, — но heal заперт локом 1×/boot.
    # ГЕЙТЫ, БЕЗ КОТОРЫХ ЭТА ВЕТКА ВРЕДНА, стоят ВЫШЕ и переиспользуются как есть:
    #   · boot-grace  — на буте несущую поднимает heal, мы не мешаем;
    #   · SWITCH_LOCK — идёт ручная смена транспорта, тик вышел ещё в начале файла;
    #   · carrier_installed — программы нет вовсе: поднимать нечем, об этом сказано выше;
    #   · inet_reachable — интернета нет: подъём заведомо не пройдёт health;
    #   · гистерезис SUSPECT — разовая осечка пробы не считается «не поднимали».
    # АНТИ-ПЕТЛЯ — счётчик попыток: несущая может не подниматься и по причинам, которых мы не
    # исправим (битый конфиг, чужая арка бинаря). Отдав вопрос лестнице после N попыток, мы
    # возвращаемся к сегодняшнему поведению — с эскалацией и письмами, — то есть человек всё же
    # получает рабочий туннель, пусть и не на выбранном транспорте.
    if ! carrier_seen "$TRANSPORT"; then
        # HEAL ПОДНИМАЕТ ЕЁ ПРЯМО СЕЙЧАС — не наперегонки (ревью 3, 06.09.2026). Гард обязан стоять
        # ЗДЕСЬ, а не только в гистерезисе выше: тот отсекает лишь ПЕРВЫЙ тик (xcur=HEALTHY), а
        # второй приходит с xcur=SUSPECT, падает сюда и зовёт `up` вторым — `transport.sh up` лока
        # не берёт, так что было куплено ровно две минуты отсрочки, а не защита.
        if heal_running; then log "$TRANSPORT: несущую поднимает heal (лок держит живой прогон) — не мешаю"; finish; fi
        # …И НЕ СПОРИМ С ЧЕЛОВЕКОМ. `vpn-toggle off` снимает `ip rule fwmark 0x1 table 1000`, у
        # немаркирующего транспорта (zapret) ещё и опускает несущую, а НАМЕРЕНИЕ `.transport` не
        # трогает СОЗНАТЕЛЬНО. Снаружи это неотличимо от «несущую не поднимали», и подъём вернул
        # бы выключенный человеком VPN через две минуты — ровно тот симптом «после некоторой
        # магии всё вернулось», который чинили 18.08.2026 со стороны самого тумблера.
        # ОТЛИЧАЕМ ПО СЕТИ ПЛЮС ПО СВОЕМУ ЖЕ ВЕРДИКТУ: то же правило снимает и наш safety_off
        # (ветка «компонента нет»), но он же ставит STATE=FAILOPEN — значит в прямом режиме МЫ,
        # и возвращаться оттуда можно. Правила нет, а FAILOPEN не наш ⇒ выключил человек.
        # МОЛЧА: выключенный VPN — не авария, а состояние, и тик в нём обязан быть тихим. Строка
        # раз в две минуты растила бы лог в ОЗУ ровно там, где ничего не происходит (инвариант
        # этого файла). Ответ «почему не поднимаем» и так виден в дампе — по отсутствию ip rule.
        if ! carrier_rule_present && [ "$(cat "$STATE" 2>/dev/null)" != "FAILOPEN" ]; then
            finish
        fi
        # THE ROUTE STANDS ⇒ somebody HAS raised it in this boot, and the server is silent: a fall, not an unfinished start. Three more
        # raises of the same dead server held the clients' route for minutes (a protocol switched by hand that died before its first healthy
        # tick, AX3600 24.12.2026: the house without internet for 7 min). The mark keeps the later ticks on the ladder and its pauses.
        if carrier_route_ready "$TRANSPORT"; then
            carrier_seen_mark "$TRANSPORT"
            log "$TRANSPORT: несущая поднята, но сервер молчит — это падение, а не незавершённый старт"
        fi
    fi
    if ! carrier_seen "$TRANSPORT"; then
        _cnt=$(carrier_tries "$TRANSPORT")
        if [ "$_cnt" -lt "$CARRIER_UP_TRIES" ]; then
            # Лок — ДО отметки попытки (как у переподъёма awg0): занятый лок кончает тик, и попытка, отмеченная раньше, сгорала бы
            # без подъёма — три занятых тика подряд, и несущую до ребута не поднимет никто (ревью с.93).
            wd_switch_take "подъём $TRANSPORT"
            [ "$TRANSPORT" != masque ] || wd_masque_check
            carrier_tries_add "$TRANSPORT"
            log "$TRANSPORT: несущая в эту загрузку ещё не везла → поднимаю, попытка $((_cnt + 1)) из $CARRIER_UP_TRIES"
            sh "$TRANSPORT_SH" up "$TRANSPORT" --defer-replay >>"$LOG" 2>&1; _startup_rc=$?
            wd_switch_drop
            if [ "$_startup_rc" != 0 ] && main_road_gate probe fresh; then alt_road_failed || finish 1; fi
            finish
        fi
        # СКАЗАТЬ ОДИН РАЗ. Счётчик здесь уже не про попытки, а про «сообщили»: перешагиваем
        # потолок, и следующие тики проходят молча. Без этого строка уходила бы в лог каждые две
        # минуты до самого ребута — на роутере, где несущей взяться неоткуда, это единственное,
        # что в логе и осталось бы.
        if [ "$_cnt" = "$CARRIER_UP_TRIES" ]; then
            carrier_tries_add "$TRANSPORT"
            log "$TRANSPORT: несущая не поднялась за $CARRIER_UP_TRIES попытки — дальше обычная лестница"
        fi
    fi

    mode=$(fo_mode)
    fo_mode_note "$mode"

    # --- МЫ УЖЕ В ПРЯМОМ РЕЖИМЕ (xcur=FAILED): лестницу крутим ПО ТРОТТЛУ, а не каждый тик ---
    # Симметрия с awg-веткой («уже FAILOPEN → повторная попытка по fo_retry»), но кап паузы свой —
    # TUNNEL_RETRY_MAX (там несущая остаётся тёплой, у нас снята; см. коммент к константе).
    # Без троттла тик раз в 2 мин звал failover, тот ФАЗОЙ 0 поднимал несущую под мёртвым VPS,
    # health проваливался — и так по кругу, оставляя блэкхол (см. ensure_direct_mode). Порядок
    # важен: СНАЧАЛА гарантируем прямой режим, и только потом решаем, пора ли пробовать снова —
    # иначе ожидание проходило бы с живым маршрутом в никуда. mode=off сюда не входит: там своя
    # терминальная ветка ниже (она несущую уже сняла и лестницу не крутит).
    if [ "$xcur" = FAILED ] && [ "$mode" != off ]; then
        if [ "$TRANSPORT" = trusttunnel ] && [ -n "$(carrier_route_dev)" ]; then wd_tt_escalate; fi
        ensure_direct_mode "$TRANSPORT" || finish 1
        wd_switch_drop
        _ret=$(fo_retry); [ "$_ret" -gt "$TUNNEL_RETRY_MAX" ] && _ret=$TUNNEL_RETRY_MAX
        _left=$(( _ret - $(stamp_age "$FAILOVER_STAMP") ))
        if [ "$_left" -gt 0 ]; then
            log "$TRANSPORT мёртв, уже FAILOPEN — прямой режим (следующая попытка через $((_left / 60)) мин)"
            finish
        fi
        episode_reset   # свежая попытка ВСЕЙ лестницы: вдруг ожил другой транспорт
        log "$TRANSPORT всё ещё мёртв, FAILOPEN → повторная попытка восстановления"
    fi

    episode_add "$TRANSPORT"
    log "$TRANSPORT health: подтверждённый сбой (режим=$mode)"

    if [ "$mode" = "off" ]; then
        # Фолбэк — только на УСТАНОВЛЕННЫЙ AmneziaWG (`awg_fallback_ok`: конфиг И программа). Конфиг без программы — это «awg не
        # установлен»: ветка ниже уводит в прямой режим ОДИН раз, а не зовёт отказывающий `switch awg` с письмом на каждом тике.
        # …И ЗАСЧИТЫВАЕТСЯ ОН ПО ФАКТУ, как возврат домой (`_fb_ok`): установленный AmneziaWG может и не подняться (awg_setup без
        # конфига страны, демон унёс OOM), и тогда `switch` ОТКАТЫВАЕТ флаг на прежний туннель, поднимает его к мёртвому VPS и
        # отдаёт код 1. Без кода тик писал «вернулись на AmneziaWG» каждые две минуты с мёртвой несущей в table 1000 (ревью
        # dev233, круг 1). Неудача — тот же прямой режим, а повтор — по троттлу лестницы (`fo_retry`, кап TUNNEL_RETRY_MAX):
        # каждый `switch awg` — это down/up несущих и сброс соединений, а вердикт «вернёт сам» держится на этих повторах: каждый
        # поднимает и AmneziaWG, и (откатом) сам туннель — ожившего хватит любого.
        _fb_awg=0; _fb_why=absent
        if awg_fallback_ok; then
            _fb_why=failed
            _ret=$(fo_retry); [ "$_ret" -gt "$TUNNEL_RETRY_MAX" ] && _ret=$TUNNEL_RETRY_MAX
            if [ "$xcur" != FAILED ] || [ "$(stamp_age "$FAILOVER_STAMP")" -ge "$_ret" ]; then
                date +%s > "$FAILOVER_STAMP"
                log "$TRANSPORT режим=off → фолбэк на AmneziaWG"
                _fb_awg=1
                tsw awg || _fb_awg=0   # релинквиш tunnel + подъём awg-несущей + .transport=awg
                [ "$_fb_awg" = 1 ] && [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')" = awg ] || _fb_awg=0
                if [ "$_fb_awg" = 0 ]; then
                    # ОТКАТ ВЕРНУЛ ТУННЕЛЬ — СПРОСИТЬ ЕГО, А НЕ СНИМАТЬ ВСЛЕПУЮ. Неудачный `switch` поднимает прежнюю несущую
                    # обратно, и её VPS за паузу мог ожить; в режиме «Выкл» туннель иначе не проверялся бы НИКОГДА (выход из
                    # прямого — только через AmneziaWG), а панель обещала бы «вернёт сам» (ревью dev233, круг 2). Проба — как у
                    # возврата домой. Везёт ⇒ несущую оставляем, а HEALTHY/NORMAL и починку правил запишет здоровая ветка
                    # следующего тика — у перехода ОДИН владелец (объявленное отставание вердикта — один тик).
                    if [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')" = "$TRANSPORT" ] \
                       && HEV_CHECK=1 sh "$TRANSPORT_SH" health "$TRANSPORT" >>"$LOG" 2>&1; then
                        log "$TRANSPORT режим=off: AmneziaWG не поднялся, но сам $TRANSPORT снова везёт — остаёмся на нём"
                        revived_event "$(transport_label awg)"
                        finish
                    fi
                    # Не везёт ⇒ пауза растёт лестницей (10 → 20 → 30 мин, кап TUNNEL_RETRY_MAX): каждая попытка — это down/up
                    # несущих, сброс соединений и рестарты dnsmasq, а неудача бывает постоянной (ревью dev233, круг 2). Как у
                    # лестницы резервов: ПЕРВЫЙ отказ эпизода паузу не растит — первый повтор через базовые 10 мин (круг 3).
                    log "$TRANSPORT режим=off: AmneziaWG не поднялся → прямой режим"
                    if [ "$xcur" = FAILED ]; then fo_backoff_bump "$TUNNEL_RETRY_MAX"; fi
                fi
            fi
        fi
        if [ "$_fb_awg" = 1 ]; then
            carrier_client_routing awg || finish 1
            echo FAILED > "$XSTATE"
            ip=$(ext_ip)
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                notify_ev "cross-switch" 0 "BE7000: $TLABEL went down -> back to AmneziaWG" \
"$TLABEL failed the health check (daemon/tunnel/egress probe).
Auto-failover is off (mode off) — the router returned to AmneziaWG (awg0).
External IP now: ${ip:-unknown}.
To turn $TLABEL back on: panel :8088 -> the VPN card."
            else
            notify_ev "cross-switch" 0 "BE7000: $TLABEL упал -> вернулись на AmneziaWG" \
"$TLABEL не прошёл проверку здоровья (демон/туннель/проба egress).
Авто-failover выключен (режим off) — роутер вернулся на AmneziaWG (awg0).
Внешний IP сейчас: ${ip:-неизвестен}.
Снова включить $TLABEL: панель :8088 -> карточка VPN."
            fi
            # MOVED — the state says so, as every other move's does: from the next tick AmneziaWG's own branch judges it. A FAILOPEN
            # left by a refused retry (its rollback raised the tunnel, ensure_direct_mode took it down) read «VPS ожил» there — a
            # second «восстановлен», a re-raise and a flush; and in «Выкл» that branch never calls safety-off from FAILOPEN, so a
            # dead AmneziaWG kept the house's DNS on it (review s.171 r2).
            echo NORMAL > "$STATE"
            # The retry out of a TOLD fall («AmneziaWG не поднялся» — direct mode) lands here too: «left», then «back» (r1) — only
            # once AmneziaWG carries (its health: a handshake), as the cross branches ask their target. Its first handshake may come
            # after this check: then the return is OWED (VPN_BACK_PENDING), and AmneziaWG's branch says it on the tick that sees the
            # handshake — before its quiet count would close the told fall in silence (review s.171 r3).
            if HEV_CHECK=1 sh "$TRANSPORT_SH" health awg >>"$LOG" 2>&1; then told_fall_back "AmneziaWG" "AmneziaWG"
            elif [ -f "$VPN_DOWN_EP" ] && [ ! -f "$VPN_OK_SINCE" ]; then : > "$VPN_BACK_PENDING"; fi
        else
            # Возвращаться на awg НЕКУДА (не установлен/не настроен) или он не поднялся → прямой режим. Уведомляем ОДИН
            # раз (на переходе xcur!=FAILED): .transport остаётся прежним, иначе ветка крутила бы down+письмо каждый тик.
            # down в tunnel-only сам уводит в прямой (set_direct_dns); после неудачного switch он же снимает несущую, которую
            # откат оркестратора поднял обратно (и проба выше сказала, что VPS мёртв). Письмо называет ИМЕННО ту причину, что была.
            if [ "$xcur" != FAILED ]; then
                if [ "$_fb_why" = failed ]; then
                    _fb_ru="AmneziaWG не поднялся"; _fb_en="AmneziaWG failed to come up"
                    _fb_tru="Сторож повторит переход сам (не чаще раза в 10–30 мин); вернуть $TLABEL сразу: панель :8088 -> карточка VPN."
                    _fb_ten="The watchdog retries by itself (every 10–30 min); to bring $TLABEL back now: panel :8088 -> the VPN card."
                else
                    _fb_ru="AmneziaWG не установлен или не настроен"; _fb_en="AmneziaWG is not installed or not set up"
                    _fb_tru="Сторож будет пробовать тот же сервер снова (не чаще раза в 10–30 мин); вернуть $TLABEL сразу: панель :8088 -> карточка VPN."
                    _fb_ten="The watchdog retries the same server by itself (every 10–30 min); to bring $TLABEL back now: panel :8088 -> the VPN card."
                    log "$TRANSPORT режим=off, AmneziaWG не установлен (нет конфига или программы) → прямой режим (fail-open)"
                fi
                if [ "$TRANSPORT" = trusttunnel ]; then wd_tt_escalate; fi
                ensure_direct_mode "$TRANSPORT" force || finish 1
                echo FAILED > "$XSTATE"
                # Nowhere to fall back to ⇒ this direct mode lasts until the same-server retry (off_retry_same) carries: its first
                # pause counts from the fall (the base 10 min, as the ladder's), and the state says FAILOPEN as the sticky ladder's
                # does — the healthy branch's return (NORMAL, the marking rule, «VPN восстановлен») keys on it. Without it the
                # return was silent and STATE never left NORMAL (BE6500 tester, 26.10.2026).
                if [ "$_fb_why" = absent ]; then date +%s > "$FAILOVER_STAMP"; echo FAILOPEN > "$STATE"; fi
                wd_switch_drop
                ip=$(ext_ip); ks_emit
                if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                    failopen_mail "BE7000: $TLABEL went down -> ${KS_MODE_EN:-direct mode}" \
"$TLABEL failed the health check (daemon/tunnel/egress probe).
Auto-failover is off (mode off) and $_fb_en — ${KS_EN:-the router is in DIRECT
mode: traffic and DNS bypass the VPN (if the ISP link is up, the internet works),
listed sites are unavailable.}
External IP now: ${ip:-unknown}.
$_fb_ten"
                else
                failopen_mail "BE7000: $TLABEL упал -> ${KS_MODE_RU:-прямой режим}" \
"$TLABEL не прошёл проверку здоровья (демон/туннель/проба egress).
Авто-failover выключен (режим off), $_fb_ru — ${KS_RU:-роутер в ПРЯМОМ
режиме: трафик и DNS идут мимо VPN (если связь с провайдером есть, интернет
работает), сайты из списка недоступны.}
Внешний IP сейчас: ${ip:-неизвестен}.
$_fb_tru"
                fi
            else
                # Повторные тики: письмо и переход не дублируем, но следим, что прямой режим не
                # разъехался — несущую мог поднять heal/установщик/ручной up, а VPS всё ещё мёртв.
                # ВЕРДИКТ — СВОИМ ИМЕНЕМ, и при ПУСТОЙ table 1000 тоже: повтор фолбэка звал `switch`, чей `down` стирает xstate, а
                # откат мог и не поднять несущую (у Hysteria2 при мёртвом VPS — штатно), тогда `ensure_direct_mode` выходит молча.
                # Без FAILED следующий тик читал «здоров» → SUSPECT → повтор без паузы и второе письмо (ревью dev233, круг 3).
                if [ "$TRANSPORT" = trusttunnel ] && [ -n "$(carrier_route_dev)" ]; then wd_tt_escalate; fi
                ensure_direct_mode "$TRANSPORT" || finish 1
                echo FAILED > "$XSTATE"
                wd_switch_drop
                # Nowhere to fall back to — the same server again, on the ladder (with AmneziaWG the retry is the `switch awg` above:
                # its rollback raises this tunnel too and asks it).
                if [ "$_fb_why" = absent ] && [ "$_xlost" = 0 ]; then off_retry_same || finish 1; fi
            fi
        fi
        finish
    fi

    # sticky/home → перебор резервов транспорта (внутри плагина: xray-configs/*.json и т.п.)
    # Charge the start time of a real attempt. A busy panel did not consume a retry.
    _wd_fo_start=$(date +%s)
    if [ "$_xlost" = 1 ]; then
        log "$TRANSPORT: программа недоступна — пропускаю серверы этого транспорта"
        _wd_fo_rc=1
    else
        log "→ перебор резервов $TRANSPORT"
        wd_alt_failover "$TRANSPORT"; _wd_fo_rc=$?
    fi
    echo "$_wd_fo_start" > "$FAILOVER_STAMP"
    if [ "$_wd_fo_rc" = 0 ]; then
        off_bail "перебора резервов $TRANSPORT"
        echo HEALTHY > "$XSTATE"
        carrier_seen_mark "$TRANSPORT"
        if [ "$TRANSPORT" = masque ]; then
            echo NORMAL > "$STATE"
            log "WARP · MASQUE: подключение восстановлено"
        else log "$TRANSPORT-failover: встали на резервный сервер"; fi
        finish
    fi
    off_bail "перебора резервов $TRANSPORT"
    # Аплинк пропал ПОСРЕДИ перебора (плагин его и оборвал) — эскалация ниже бессмысленна, а письмо «резервы недоступны»
    # обвинило бы VPN в аварии провайдера. Уходим, как гейт выше: состояние не трогаем, ждём аплинка.
    ladder_wan_gate "эскалацию после перебора $TRANSPORT"

    # Code 5: the walk's ceiling came before the end of the list. Direct mode all the same, but the servers not asked yet are no reason
    # to wait longer, and the letter must not say that every reserve failed.
    _wd_bump="fo_backoff_bump $TUNNEL_RETRY_MAX" _wd_none_ru="ни один его резерв не поднялся" _wd_none_en="none of its backups came up"
    if [ "$_wd_fo_rc" = 5 ]; then
        _wd_bump=: _wd_none_ru="проверенные резервы не поднялись (остальные сторож проверит дальше)"
        _wd_none_en="the backups tried so far did not come up (the watchdog will go on with the rest)"
    fi
    # Пул транспорта исчерпан → эскалация. cross → следующий готовый транспорт по реестру
    # (transport.sh next, обычно awg — он первый; в tunnel-only его нет → cross_target пуст
    # → прямой режим, без попыток поднять отсутствующий awg0).
    esc=$(fo_escalate)
    other=$(sh "$TRANSPORT_SH" next "$TRANSPORT")
    [ "$TRANSPORT" != trusttunnel ] || wd_tt_escalate
    [ "$TRANSPORT" != masque ] || wd_masque_guard
    if [ "$esc" = "cross" ] && [ -n "$other" ] && ! episode_has "$other"; then
        episode_add "$other"
        log "$TRANSPORT-пул исчерпан → cross: переключаюсь на $other"
        # ПЕРЕХОД ЗАСЧИТЫВАЕТСЯ ПО ФАКТУ — код `switch` И флаг, как фолбэк «Выкл» и возврат домой. Неудачный подъём цели `switch`
        # ОТКАТЫВАЕТ: флаг — на прежний туннель, его несущая — обратно к мёртвому VPS, код 1. А `health <цель>` у НЕАКТИВНОГО
        # транспорта отвечает 0 у ЛЮБОГО плагина («судить не нам»): тик писал «$other жив — остаёмся» при флаге прежнего,
        # HEALTHY/NORMAL на мёртвом туннеле, и через пару тиков лестница заново — switch, у AmneziaWG ещё и awg_setup с firewall
        # reload, каждые ~4 мин и молча (27.09.2026, стенд watchdog-tick-test).
        _xsw=1; _xsvf=0
        _xwait=
        if [ "$other" = awg ]; then
            # Keep selection stable through the first reply and any ensuing server sweep.
            [ "$WD_SWL" = 1 ] || wd_switch_take "переход на AmneziaWG"
            _xwait=young
            ip link show awg0 >/dev/null 2>&1 || _xwait=cold
        fi
        tsw "$other" || _xsw=0   # релинквиш tunnel + подъём несущей $other (switch уже записал .transport)
        _xfl=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
        [ "$_xfl" = "$other" ] || _xsw=0
        if [ "$_xsw" = 0 ] && [ "$_xfl" = "$TRANSPORT" ] && HEV_CHECK=1 sh "$TRANSPORT_SH" health "$TRANSPORT" >>"$LOG" 2>&1; then
            # Откат вернул прежний туннель, и его VPS за это время ожил — остаёмся, как в «Выкл»: HEALTHY/NORMAL и починку правил
            # запишет здоровая ветка следующего тика (у перехода один владелец; отставание вердикта — один тик).
            log "cross: $other не поднялся, но сам $TRANSPORT снова везёт — остаёмся на нём"
            revived_event "$(transport_label "$other")"
        elif [ "$_xsw" = 1 ] && AWG_HEALTH_WAIT_FIRST=$_xwait ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health "$other" >>"$LOG" 2>&1; then
            off_bail "проверки $other"
            # Несущая $other поднята; здоровье — через контракт плагина. Жив → остаёмся.
            carrier_client_routing "$other" || finish 1
            echo "NORMAL" > "$STATE"; echo HEALTHY > "$XSTATE"
            log "cross: $other жив — остаёмся на нём"
            told_fall_back "$(transport_label "$other")" "$(transport_label "$other")"
        elif [ "$_xsw" = 1 ] && [ "$other" = "awg" ] && [ -f "$SWITCH_VPN" ] && { off_bail "проверки $other"; _xsvf=1; sh "$SWITCH_VPN" failover >>"$LOG" 2>&1; _xsfo=$?; [ "$_xsfo" = 0 ]; }; then
            # awg: текущий default-конфиг мёртв → перебор awg-резервов (единый бэкенд switch-vpn;
            # do_failover здесь НЕзачем — он пропустил бы рабочий default по имени).
            off_bail "перебора серверов AmneziaWG"
            carrier_client_routing awg || finish 1
            echo "NORMAL" > "$STATE"; echo HEALTHY > "$XSTATE"
            log "cross: текущий awg мёртв → встали на awg-резерв"
            told_fall_back "резервный сервер AmneziaWG $(cat "$ACTIVE_NAME" 2>/dev/null)" "the AmneziaWG backup server $(cat "$ACTIVE_NAME" 2>/dev/null)"
        elif [ "$_xsw" = 1 ] && [ "$other" != "awg" ] && wd_alt_failover "$other"; then
            # tunnel-цель (hy2/…): перебор её собственных резервов
            off_bail "перебора резервов $other"
            carrier_client_routing "$other" || finish 1
            echo "NORMAL" > "$STATE"; echo HEALTHY > "$XSTATE"
            log "cross: перебор резервов $other — встали"
            told_fall_back "$(transport_label "$other")" "$(transport_label "$other")"
        else
            if [ "$_xsw" = 1 ] && [ "$other" = trusttunnel ]; then wd_tt_escalate; fi
            off_bail "перебора резервов $other"
            # …и прямой режим обязан быть НАСТОЯЩИМ: switch уже поднял несущую $other (или откат —
            # прежнюю), а health она не прошла — без снятия её default в table 1000 остался бы блэкхол.
            # Чью — говорит ФЛАГ, а не цель: после отката несёт прежний туннель.
            # awg — исключение: его владелец safety_off (снимает маршрут, но awg0 СОЗНАТЕЛЬНО
            # держит тёплым резервом ради детекта оживления по handshake), и .transport=awg ⇒
            # следующий тик идёт awg-веткой, а не сюда.
            # Бэкофф растим и ЗДЕСЬ. Ветка «пул исчерпан» ниже до нас не доходит (cross кончается
            # своим finish), поэтому без этой строки конфигурация «два tunnel-транспорта без awg»
            # (xray+hy2) крутила бы полный свип ОБОИХ пулов каждые FAILOVER_RETRY=10 мин всю
            # аварию — с двумя `switch`, conntrack -F и рестартом dnsmasq, видимыми клиентам.
            # Кап: флаг на awg (цель встала, но не везёт) ⇒ следующий тик пойдёт awg-веткой с её
            # собственным капом FAILOVER_MAX, поэтому сужать лестницу до TUNNEL_RETRY_MAX там
            # незачем (у awg несущая остаётся тёплой — см. коммент к константе).
            if [ "$_xfl" = awg ]; then
                wd_safety_off
                [ "${_xsfo:-}" = 6 ] || fo_backoff_bump
            else
                ensure_direct_mode "$_xfl" || finish 1
                $_wd_bump
            fi
            echo "FAILOPEN" > "$STATE"; echo FAILED > "$XSTATE"
            if [ "$_xsw" = 1 ]; then log "cross: $other тоже недоступен → прямой режим"
            else log "cross: $other не поднялся (флаг: ${_xfl:-—}) → прямой режим"; fi
            # ПИСЬМО — И ЗДЕСЬ. Прямой режим без cross (ветка ниже) шлёт его на первом отказе, а неудачный cross кончается своим
            # finish, и до ветки с письмом тик не доходил НИКОГДА: следующие тики видят FAILED и эпизод с целью — и молчат. Роутер
            # уходил в прямой режим без единого слова, ровно на самой тяжёлой аварии (хвост 12 ревью dev233). Ключ — тот же
            # `vpn-failopen`: для журнала и «О чём писать» это то же событие, причина — в тексте; окно 0, как у соседних переходов.
            # ТОЛЬКО НА ПЕРЕХОДЕ (`xcur != FAILED`), как у ветки ниже: повтор лестницы по троттлу сбрасывает эпизод, и cross к той
            # же цели идёт заново на КАЖДОМ повторе — без гарда письмо приходило бы каждые 10–30 мин всю аварию. И не вторым:
            # если прямой режим объявил перебор резервов AmneziaWG (`switch-vpn failover`), письмо о нём уже ушло оттуда.
            wd_switch_drop
            if [ "$xcur" != FAILED ] && [ "$_xsvf" = 0 ]; then
            _xol=$(transport_label "$other")
            ip=$(ext_ip); ks_emit
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                if [ "$_xsw" = 1 ]; then _xwhy="$_xol is unreachable as well"; else _xwhy="$_xol failed to come up"; fi
                failopen_mail "BE7000: $TLABEL and its backups are unreachable -> ${KS_MODE_EN:-direct mode}" \
"$TLABEL went down and $_wd_none_en; switching over to $_xol failed too: $_xwhy.
${KS_EN:-The router is in DIRECT mode (safety_off): traffic and DNS bypass the VPN — if the ISP link is up,
the internet works; listed sites are unavailable.}
External IP now: ${ip:-unknown}.
The watchdog keeps retrying by itself; to bring the VPN back now: panel :8088 -> the VPN card."
            else
                if [ "$_xsw" = 1 ]; then _xwhy="$_xol тоже недоступен"; else _xwhy="$_xol не поднялся"; fi
                failopen_mail "BE7000: $TLABEL и резервы недоступны -> ${KS_MODE_RU:-прямой режим}" \
"$TLABEL упал, и $_wd_none_ru; переход на другой протокол тоже не удался: $_xwhy.
${KS_RU:-Роутер в ПРЯМОМ режиме (safety_off): трафик и DNS идут мимо VPN — если связь с провайдером есть,
интернет работает; сайты из списка недоступны.}
Внешний IP сейчас: ${ip:-неизвестен}.
Сторож повторит попытку сам; вернуть VPN сразу: панель :8088 -> карточка VPN."
            fi
            fi
        fi
        wd_switch_drop
        finish
    fi

    # direct, либо cross но цель уже пробована/отсутствует (анти-петля) → прямой режим.
    # Действуем и уведомляем ТОЛЬКО на переходе (xcur != FAILED): иначе при стойком сбое
    # (tunnel-only / исчерпанный cross) эта ветка крутилась бы каждый тик = спам.
    if [ "$xcur" != FAILED ]; then
        log "$TRANSPORT-пул исчерпан → прямой режим (escalate=$esc)"
        # A DNS setter that failed over an empty table is not the end of the tick: safety-off sets the DNS once more and judges it. Without the
        # state, the letter and the pause a whole walk came again two minutes later (review 24).
        ensure_direct_mode "$TRANSPORT" force || reserve_path_clear || finish 1
        wd_safety_off
        echo "FAILOPEN" > "$STATE"; echo FAILED > "$XSTATE"
        wd_switch_drop
        ip=$(ext_ip); ks_emit
        if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
            failopen_mail "BE7000: $TLABEL and its backups are unreachable -> ${KS_MODE_EN:-direct mode}" \
"$TLABEL went down and $_wd_none_en. ${KS_EN:-The router is in DIRECT mode
(safety_off): traffic and DNS bypass the VPN — if the ISP link is up, the internet
works; listed sites are unavailable.}
External IP now: ${ip:-unknown}.
To bring the VPN back by hand: panel :8088 -> the VPN card."
        else
        failopen_mail "BE7000: $TLABEL и резервы недоступны -> ${KS_MODE_RU:-прямой режим}" \
"$TLABEL упал, и $_wd_none_ru. ${KS_RU:-Роутер в ПРЯМОМ режиме
(safety_off): трафик и DNS идут мимо VPN — если связь с провайдером есть,
интернет работает; сайты из списка недоступны.}
Внешний IP сейчас: ${ip:-неизвестен}.
Вернуть VPN вручную: панель :8088 -> карточка VPN."
        fi
        # Бэкофф тут НЕ растим: это ПЕРВЫЙ отказ эпизода, и первая повторная попытка должна
        # прийтись на базовые 10 мин (растим со второй — см. ветку ниже).
    else
        # Повторная попытка (по троттлу выше) провалилась. Растим паузу И ОБЯЗАТЕЛЬНО возвращаем
        # прямой режим: ФАЗА 0 плагина внутри failover могла поднять несущую под мёртвый VPS, а
        # письмо/переход здесь уже не повторяются — раньше на этом месте оставался блэкхол.
        $_wd_bump
        ensure_direct_mode "$TRANSPORT" || finish 1
        wd_switch_drop
        log "$TRANSPORT-пул исчерпан, остаёмся в прямом режиме (escalate=$esc)"
    fi
    finish
fi

# awg0 ИСЧЕЗ при transport=awg (сюда доходим только с awg/пустым transport — tunnel-ветка
# отработала выше). Раньше тут был безусловный `ip link show awg0 || exit 0`: если демон
# amneziawg-go умер/убит OOM среди дня, TUN-интерфейс awg0 уходит вместе с процессом →
# сторож молча выходил, а heal.sh заперт boot-локом (1×/boot) и НЕ поднимет awg0 до ребута.
# При этом dnsmasq форвардит upstream в дохлый туннель → DNS-SPOF на всю сеть, safety_off
# никто не зовёт. Теперь: если awg установлен и WAN жив — уводим в fail-open (safety_off,
# DNS→публичный: снимаем SPOF немедленно) и СНИМАЕМ heal-лок, чтобы heal на следующем cron-тике
# (*/1) пересоздал awg0 (пересоздание несущей — его зона, не дублируем awg_setup тут). Когда
# handshake вернётся, следующий тик сторожа (ветка «VPS жив», cur=FAILOPEN) вернёт VPN-роутинг.
#
# ТЕКУЩИЙ РЕЖИМ читаем ЗДЕСЬ, а не после блока handshake ниже: ветка «awg0 исчез» сравнивает
# $cur с FAILOPEN, а переменная присваивалась ПОСЛЕ неё ⇒ была пуста ВСЕГДА, «переход» считался
# каждый тик и письмо «awg0 упал» уходило раз в 2 минуты, пока интерфейса нет (тот же класс
# шума, что и повод 03.08.2026; notify() тут прямой, без throttle и без журнала событий).
cur="NORMAL"
[ -f "$STATE" ] && cur=$(cat "$STATE")

if ip link show awg0 >/dev/null 2>&1; then
    # awg0 ЕСТЬ ⇒ будить heal больше не за чем, и счёт попыток обнуляем ЗДЕСЬ — там, где факт
    # наблюдается, а не в хвосте ветки: интерфейс мог вернуть и heal, и человек, и импорт бэкапа
    # (важен ФАКТ, а не автор), а хвост ветки пропускал случай «упал и поднялся между тиками» —
    # три таких флапа съедали бюджет молча (ревью 2, 06.09.2026).
    # `rm` это форк, а строка стоит на быстром пути ⇒ зовём его только когда есть что снимать.
    # МЕТКА В ЭТОМ ЖЕ ГАРДЕ: heal мог уйти по switching-локу и при живом awg0 (человек менял
    # сервер), а счётчика тогда нет вовсе — без второго условия «файл есть» значило бы уже не
    # «после последнего пробуждения», и dump.sh показывал бы её до ребута (ревью 1).
    { [ -e "$HEAL_KICK_CNT" ] || [ -e "$HEAL_SKIPPED" ]; } && heal_kick_reset
else
    if ! wan_up; then exit 0; fi    # WAN опущен: и чинить нечего, и свип выходов дал бы ложные отказы
    # КОМПОНЕНТА НЕТ ВООБЩЕ: `awg.conf` есть (намерение), а бинарей AmneziaWG на роутере не было
    # ни разу — типовой сценарий переезда «свежая установка + импорт бэкапа с другого роутера»
    # (замерено на AX3600 16.08.2026). Пересоздать awg0 нечем, и heal тут бессилен ПО ОПРЕДЕЛЕНИЮ,
    # а прежний код снимал ему лок КАЖДЫЕ две минуты — heal вечно гонял ПОЛНЫЙ бутовый сценарий
    # (cron/мин, до ребута), его вердикт слал письмо «после загрузки VPN НЕ поднялся», и человек
    # искал поломку там, где её нет: ставить надо компонент. Говорим ОДИН раз и называем лечение.
    # Ветку держим ВЫШЕ обычной: ниже awg.conf — единственный гард, и порядок тут и есть смысл.
    _wd_recover=0; awg_recoverable "$TRANSPORT" && _wd_recover=1
    if [ "$_wd_recover" = 1 ] && ! carrier_installed awg; then
        if [ "$cur" != "FAILOPEN" ]; then
            log "transport=awg, но компонент не установлен (бинарей нет) — heal-лок НЕ снимаю, пересоздавать awg0 нечем"
            wd_safety_off
            echo "FAILOPEN" > "$STATE"
            transport_missing_event AmneziaWG
        fi
        finish
    fi
    if [ "$_wd_recover" = 1 ]; then
        # HEAL УЖЕ ЗАНЯТ ЭТИМ — но гасим РОВНО ОДНО действие, снятие его лока. Все три ветки ниже
        # кончаются «снимаю heal-лок, heal пересоздаст awg0», и при БЕГУЩЕМ heal это значит «сними
        # лок у того, кто прямо сейчас поднимает интерфейс»: через минуту стартует ВТОРОЙ heal, и
        # его `ip link del awg0` снесёт то, что первый создал (плюс два `firewall reload`).
        # А ВОТ `safety-off` ЖДАТЬ НЕЛЬЗЯ (ревью 3, 06.09.2026): он снимает DNS-SPOF — указатель
        # dnsmasq в туннель, которого нет, — и с бегущим heal не конфликтует вовсе. Прежняя
        # редакция выходила из ветки целиком, оставляя дом без имён на всё время heal (штатно
        # 100–200 с, а у зависшего — до ребута: у heal нет потолка по возрасту лока).
        HEAL_BUSY=0; heal_running && HEAL_BUSY=1
        # «На ЭТОМ тике будить heal отказались» — по нему ниже решается, отдавать ли вопрос
        # лестнице. Судить по самому счётчику нельзя: третий kick делает его равным потолку ПРЯМО
        # СЕЙЧАС, и эскалация случилась бы в том же тике — то есть последнему разбуженному heal
        # не дали бы ни одной попытки (замер стенда, ревью 2, 06.09.2026).
        HEAL_KICK_CAPPED=0
        # $1 = причина для heal. Причину пишем ТОЛЬКО вместе со снятием лока: иначе в файле лежал
        # бы повод для прогона, которого не будет, и следующий — законный — heal взял бы чужой.
        heal_lock_release() {   # снять лок heal — ТОЛЬКО если он не бежит и попытки не исчерпаны
            [ "$HEAL_BUSY" = 1 ] && { log "heal сейчас работает — лок не трогаю, подъём awg0 за ним"; return 0; }
            if ! heal_kick_ok; then
                HEAL_KICK_CAPPED=1
                # В ЛОГ — ОДИН РАЗ (правило файла, см. ветку «пул исчерпан»): повод не
                # меняется часами, а лог живёт в ОЗУ и не ротируется. ПИСЬМО же уходит НИЖЕ, когда
                # станет известно, чем кончилась лестница: иначе человек получал в одном тике три
                # диагноза подряд — «сторож сдался» → «сервер не отвечает» → «перешли на Xray»
                # (ревью 4, 06.09.2026), причём первый протухал через секунды.
                [ -f "$HEAL_KICK_SAID" ] || { : > "$HEAL_KICK_SAID" 2>/dev/null
                    log "снятий heal-лока было $(heal_kick), awg0 так и не создан — дальше не чаще раза в $((HEAL_KICK_SLOW / 60)) мин; резервов $(count_backups), эскалация $(fo_escalate), режим $(fo_mode) — причина не в том, что heal не добежал (смотрите конфиг awg, ключи и бинари)"; }
                return 0
            fi
            heal_kick_add
            # Метку раннего выхода снимаем ТЕМ ЖЕ `rm`: «файл есть» обязано значить «heal ушёл по
            # switching-локу ПОСЛЕ этого пробуждения», а не «когда-то в эту загрузку».
            rm -f "$HEAL_LOCK" "$HEAL_SKIPPED" 2>/dev/null
            heal_reason "$1"
        }
        if [ "$cur" != "FAILOPEN" ]; then
            # ЧИНИМ ОДИНАКОВО, ГОВОРИМ РАЗНОЕ. Действие тут одно (снять DNS-SPOF + отдать heal'у
            # право пересоздать awg0), а вот повод — два: несущая УПАЛА или её ЕЩЁ НЕ ПОДНИМАЛИ
            # (компонент доехал после импорта бэкапа; `packages.sh` ставит, но не активирует).
            # Письмо «awg0 упал» во втором случае описывает падение того, чего не было, и человек
            # ищет аварию вместо того, чтобы просто дождаться heal (замерено на AX3600 17.08.2026:
            # письмо ушло через минуту после установки компонента, а ещё через минуту туннель
            # встал сам). Ответ даёт СВОЁ наблюдение — отметка $AWG0_SEEN, см. её у boot-grace.
            if [ ! -f "$AWG0_SEEN" ]; then
                log "transport=awg, но awg0 в эту загрузку ещё не поднимался (компонент/конфиг приехали позже) → safety_off + снимаю heal-лок; письма нет — это не падение"
                wd_safety_off
                echo "FAILOPEN" > "$STATE"
                # ПОМЕТКА «ПРЯМОЙ РЕЖИМ ЗДЕСЬ — НАШ И ПЕРВИЧНЫЙ»: heal сейчас поднимет awg0 ВПЕРВЫЕ,
                # и следующий тик увидит свежий handshake при STATE=FAILOPEN — то есть ветку «VPS
                # ОЖИЛ → возврат VPN» с письмом «VPN восстановлен». Восстанавливать нечего: ничего
                # не падало, это штатный бут (в раскладке `bins` — КАЖДЫЙ). Отметка живёт в /tmp и
                # снимается тем же тиком, что её прочитал (ревью 06.09.2026).
                : > "$AWG0_FIRSTUP" 2>/dev/null || true
                heal_lock_release carrier-not-up   # причина СВОЯ: в логе heal видно, что несущую поднимают ВПЕРВЫЕ, а не чинят падение
                finish
            fi
            log "awg0 ИСЧЕЗ при transport=awg → safety_off (снимаю DNS-SPOF)"
            wd_safety_off
            echo "FAILOPEN" > "$STATE"
            # …а про лок говорит САМ heal_lock_release: при исчерпанном потолке он его не трогает,
            # и обещание «heal пересоздаст awg0» в этой строке было бы ложью (ревью 4).
            heal_lock_release carrier-lost
            ip=$(ext_ip); ks_emit
            # ЧЕРЕЗ обёртку событий, а не прямым notify: повод повторяемый (демон может падать по
            # OOM раз за разом), а прямое письмо не троттлится и не попадает в «центр уведомлений»
            # панели — человек видел письма, а в истории роутера пусто.
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                notify_ev "awg0-down" 3600 "BE7000: awg0 went down — ${KS_MODE_EN:-direct mode}" \
"The awg0 interface is gone (the amneziawg-go daemon died or was killed). ${KS_EN:-The router is
temporarily in DIRECT mode: traffic and DNS bypass the VPN (with a live ISP link the
internet works), listed sites are unavailable.}
Auto-recovery of awg0 is running (heal.sh).
External IP now: ${ip:-unknown}."
            else
            notify_ev "awg0-down" 3600 "BE7000: awg0 упал — ${KS_MODE_RU:-прямой режим}" \
"Интерфейс awg0 исчез (демон amneziawg-go умер/убит). ${KS_RU:-Роутер временно в ПРЯМОМ
режиме: трафик и DNS идут мимо VPN (при живой связи с провайдером интернет
работает), сайты из списка недоступны.}
Идёт авто-восстановление awg0 (heal.sh).
Внешний IP сейчас: ${ip:-неизвестен}."
            fi
        else
            heal_lock_release carrier-lost   # уже FAILOPEN — просто дать heal попробовать поднять awg0
            [ "$HEAL_KICK_CAPPED" = 0 ] && log "awg0 всё ещё отсутствует, уже FAILOPEN — жду heal"
        fi
        # ПОТОЛОК ИСЧЕРПАН ⇒ ВОПРОС ОТДАЁМ ЛЕСТНИЦЕ. Зеркало carrier_tries («дальше обычная
        # лестница»): heal трижды прогонял ПОЛНЫЙ бутовый сценарий, а awg0 так и не создался —
        # значит дело не в heal, а в самом awg (конфиг, ключи, бинарь, ядро без модуля), и ждать
        # от него больше нечего. У tunnel-ветки на этом месте начинается перебор резервов и cross,
        # у awg-ветки его не было ВОВСЕ: роутер с исправным установленным xray сидел бы в прямом
        # режиме до ребута — то есть потолок один, без эскалации, менял «долбит вечно» на «молчит
        # вечно» (ревью 2, 06.09.2026). Троттл — ОБЩИЙ с остальной лестницей (fo_retry), эпизод
        # сбрасываем: вдруг за час что-то ожило.
        # `inet_reachable` ОБЯЗАТЕЛЕН перед КАЖДЫМ перебором (инвариант файла, см. шапку): авария у
        # ПРОВАЙДЕРА — типовая причина, по которой awg0 и не создаётся (endpoint не резолвится,
        # рукопожатию не с кем случиться), и без гейта эскалация гоняла бы `do_failover` с его
        # `firewall reload` на каждый резерв ВПУСТУЮ, а потом уводила бы на xray — то есть авария
        # провайдера МОЛЧА переписывала бы выбор транспорта, сделанный человеком (`.transport`
        # переживает ребут). Гейт ещё и шлёт письмо «нет связи с провайдером» вместо ложного
        # «AmneziaWG упал» (ревью 3, 06.09.2026). [[watchdog-wan-gate]]
        # …и «ЕСТЬ ЧТО ПРОБОВАТЬ» — тоже часть гейта: при нулевом пуле резервов и `escalate=direct`
        # ветка не делала НИЧЕГО, но писала в лог «лестница…», а `fo_backoff_bump` следом —
        # «перебор не помог». Два срока рядом (бэкофф и потолок) читались как противоречие, а
        # пробовать было нечего вовсе (ревью 5, 06.09.2026). У cross спрашиваем и ЦЕЛЬ (зеркало
        # ветки «пул исчерпан»): дефолт `escalate=cross` открывал гейт даже там, где переходить
        # НЕ НА ЧТО — свежая установка с одним awg (ревью 6).
        # СЧИТАЕМ ОДИН РАЗ И ТОЛЬКО ПРИ ИСЧЕРПАННОМ ПОТОЛКЕ: `count_backups` форкает `basename` на
        # каждый конфиг, а `cross_target_from_awg` — целый `sh transport.sh next awg`. Оба нужны
        # лишь двум блокам ниже, и оба начинаются с этой же проверки; на прочих тиках (первые три,
        # и всё время, пока heal работает) значения просто выбрасывались бы (ревью 7, 06.09.2026).
        _esc_bk=0; _esc_cr=0; _esc_tgt=
        if [ "$HEAL_KICK_CAPPED" = 1 ]; then
            _esc_bk=$(count_backups)
            [ "$(fo_escalate)" = cross ] && _esc_tgt=$(cross_target_from_awg)
            [ -n "$_esc_tgt" ] && _esc_cr=1
        fi
        if [ "$HEAL_KICK_CAPPED" = 1 ] && [ "$(fo_mode)" != off ] \
           && { [ "$_esc_bk" -ge 1 ] || [ "$_esc_cr" = 1 ]; } \
           && [ "$(stamp_age "$FAILOVER_STAMP")" -ge "$(fo_retry)" ] && inet_reachable; then
            date +%s > "$FAILOVER_STAMP"; episode_reset; episode_add awg
            # Говорим, ЧТО именно есть под рукой (ревью 3): иначе строка читалась в разборе как
            # «лестница отработала и не помогла».
            log "awg0 не создаётся, а heal исчерпан → лестница: резервов $_esc_bk, cross ${_esc_tgt:-нет}"
            if [ "$_esc_bk" -ge 1 ] && [ -f "$SWITCH_VPN" ]; then
                awg_ladder
            else
                cross_awg_to_other || fo_backoff_bump
            fi
            # Слепок ОБНОВЛЯЕМ: перебор переписал конфиги сам (install_config на каждого
            # кандидата), и без этой строки следующий тик принял бы свои же правки за людские.
            heal_cfg_save
            # Ушли на резерв/другой транспорт — бюджет пробуждений больше ни при чём: вернёмся на
            # awg (домашний транспорт, ручной выбор) уже с чистым счётом.
            [ "$(cat "$STATE" 2>/dev/null)" = NORMAL ] && heal_kick_reset
        fi
        # ПИСЬМО «СТОРОЖ ПЕРЕСТАЛ ПЕРЕСОЗДАВАТЬ awg0» — ЗДЕСЬ, В КОНЦЕ, И ТОЛЬКО ЕСЛИ ЛЕСТНИЦА НЕ
        # ПОМОГЛА. Ушли на резерв или другой протокол — человеку уходит своё письмо (failover/cross),
        # и второе, про «сдался», ему только мешает.
        # Говорим РОВНО то, что будет: перебор идёт лишь при включённом failover, cross — только при
        # escalate=cross, и правку конфига сторож заметит СРАЗУ, а бинари/место — на редкой попытке.
        # ОДИН РАЗ ЗА ЭПИЗОД — своим флагом, а не только троттлом notify-event: тик идёт раз в две
        # минуты, и без флага мы бы каждый раз форкали обёртку событий ради заведомого отказа. Флаг
        # снимает `heal_kick_reset`, то есть новый эпизод письмо получит; троттл (NORAISE_THROTTLE,
        # 6 ч) страхует от флапа, при котором эпизод повторяется каждые четверть часа.
        # ГЕЙТ НА ЧУЖУЮ АВАРИЮ: при мёртвом аплинке лестница не идёт (inet_reachable выше), а письмо
        # ушло бы и врало дважды — «проверь конфиг awg» (причина у ПРОВАЙДЕРА) и «интернет есть»
        # (его нет). Спрашиваем УЖЕ ОБЪЯВЛЕННЫЙ эпизод (файл, ноль цены), а не пробу: она платная
        # и сбивала бы гистерезис (ревью 5, 06.09.2026). ПО ВОЗРАСТУ, а не по факту (ревью 6):
        # закрывает эпизод `wan_out_clear` изнутри `inet_reachable`, а в этой ветке она стоит за
        # гейтом лестницы и при `fo_mode=off` не зовётся вовсе — «есть файл» заперло бы письмо до
        # ребута. Свежесть меряем age_since (скачок часов иначе состарил бы эпизод мгновенно).
        if [ "$HEAL_KICK_CAPPED" = 1 ] && [ ! -f "$HEAL_KICK_MAILED" ] \
           && [ "$(stamp_age "$WANOUT_EVENT")" -ge "$WANOUT_FRESH" ] \
           && [ "$(cat "$STATE" 2>/dev/null)" != NORMAL ]; then
            : > "$HEAL_KICK_MAILED" 2>/dev/null || true
            # ЧТО ИМЕННО БУДЕТ — по ФАКТУ, а не по одному тумблеру failover: резервов может не быть
            # вовсе, а cross бывает выключен (`escalate=direct`). Лог это уже говорит честно —
            # письмо обязано говорить то же самое (ревью 5, 06.09.2026).
            # «САМОВОССТАНОВЛЕНИЕ ОТРАБАТЫВАЛО» — ФАКТ, а не вежливая формула, и судим по ДВУМ
            # согласным признакам: лок heal мы сняли, и через две минуты его обязан вернуть сам
            # heal (ЛОК ЕСТЬ ⇒ стартовал), а причину прогона heal СЪЕДАЕТ, дойдя до работы
            # (ПРИЧИНЫ НЕТ ⇒ дошёл). Порознь каждый врёт: лок не появится, если heal вышел по
            # `enodia-switching.lock` (человек меняет сервер), а причину мог снять предыдущий
            # прогон. Оба сразу — это «heal НЕ бежал», типично при снесённой cron-строке
            # (`uninstall.sh deactivate`, потерянный /etc на AX3600). Ревью 5-6, 06.09.2026.
            _nr_heal="и самовосстановление каждый раз отрабатывало."
            _nr_heale="and self-healing did run each time."
            _nr_healok=1
            # …и ТРЕТИЙ признак — «сейчас не идёт переключение»: `heal.sh` смотрит switching-лок
            # РАНЬШЕ, чем берёт свой, и один такой ранний выход даёт оба наших признака разом —
            # совет «проверь cron» ушёл бы при исправном cron (ревью 7). ЧЕТВЁРТЫЙ закрывает ту же
            # дыру ЗАДНИМ ЧИСЛОМ: переключение могло УЖЕ кончиться, и тогда третий признак молчит,
            # а `heal.sh` про свой уход рассказать некому — он и оставляет метку HEAL_SKIPPED.
            if [ ! -e "$HEAL_LOCK" ] && [ -e "$HEAL_REASON" ] && [ ! -e "$SWITCH_LOCK" ] \
               && [ ! -e "$HEAL_SKIPPED" ]; then
                _nr_healok=0
                # ЯРЛЫК — КАК В ПАНЕЛИ. Раздела «Диагностика» в ней нет: cron видно в архиве,
                # который снимает пункт меню «⬇ Скачать диагностику» (ревью 1, 06.09.2026).
                _nr_heal="а самовосстановление после наших попыток так и не запускалось — проверьте строку heal.sh в cron (она есть в архиве «⬇ Скачать диагностику»)."
                _nr_heale="but self-healing never started after our attempts — check the heal.sh cron line (it is in the «Download diagnostics» archive)."
            fi
            # ЧТО СОВЕТОВАТЬ — зависит от того, ЧТО МЫ ВИДЕЛИ. Но ТОЛЬКО когда heal вправду бежал:
            # иначе два вывода подряд противоречат друг другу («до awg дело не дошло» + «значит
            # дело в самом awg»), и человек идёт проверять ключи вместо cron (ревью 6).
            if [ "$_nr_healok" = 0 ]; then
                _nr_why="Про сам AmneziaWG судить рано: до него дело не дошло."
                _nr_whye="It is too early to blame AmneziaWG itself — the recovery never got that far."
            elif [ -f "$AWG0_SEEN" ]; then
                _nr_why="awg0 в эту загрузку уже работал, а теперь не пересоздаётся — чаще всего это нехватка ОЗУ (демона унёс OOM) или занятый флеш; конфиг и ключи тут ни при чём."
                _nr_whye="awg0 was up earlier in this boot and now cannot be recreated — usually that means low RAM (the daemon was OOM-killed) or a full flash; the config and keys are not the cause."
            else
                _nr_why="Значит дело в самом AmneziaWG — проверьте конфиг сервера (ключи, Endpoint), бинари в «Компонентах» и место на флеше."
                _nr_whye="So the problem is AmneziaWG itself — check the server config (keys, Endpoint), the binaries in Components and free flash space."
            fi
            _nr_bk=0; [ "$(fo_mode)" != off ] && [ "$_esc_bk" -ge 1 ] && _nr_bk=1
            _nr_cr=0; [ "$(fo_mode)" != off ] && [ "$_esc_cr" = 1 ] && _nr_cr=1
            _nr_next="Дальше пробую редко — раз в $((HEAL_KICK_SLOW / 60)) мин."
            [ "$_nr_bk" = 1 ] && _nr_next="$_nr_next Параллельно перебираю резервные серверы."
            [ "$_nr_cr" = 1 ] && _nr_next="$_nr_next Если не поможет — перейду на другой протокол."
            _nr_nexte="From now on I retry rarely — once every $((HEAL_KICK_SLOW / 60)) min."
            [ "$_nr_bk" = 1 ] && _nr_nexte="$_nr_nexte Backup servers are tried in parallel."
            [ "$_nr_cr" = 1 ] && _nr_nexte="$_nr_nexte If that does not help, I switch to another protocol."
            ks_emit
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                notify_ev "awg-noraise" "$NORAISE_THROTTLE" "BE7000: AmneziaWG does not come up — the watchdog stopped recreating it" \
"awg0 is not being created (attempts in a row: $(heal_kick)), $_nr_heale
$_nr_whye
${KS_EN:-The router is in DIRECT mode right now: listed sites bypass the VPN, and with a live ISP link
the internet works.}
$_nr_nexte A config change is noticed at once; new binaries or freed space — at the next retry.
Panel: :8088 -> the VPN card."
            else
                notify_ev "awg-noraise" "$NORAISE_THROTTLE" "BE7000: AmneziaWG не поднимается — сторож перестал пересоздавать" \
"Интерфейс awg0 не создаётся (попыток подряд: $(heal_kick)), $_nr_heal
$_nr_why
${KS_RU:-Роутер сейчас в ПРЯМОМ режиме: сайты из списка идут мимо VPN, и при живой связи с провайдером
интернет работает.}
$_nr_next Правку конфига сторож заметит СРАЗУ, а новые бинари или освободившееся место — на
ближайшей редкой попытке. Панель: :8088 -> карточка VPN."
            fi
        fi
    fi
    finish            # доп-выходы несут СВОИ несущие — их здоровье от awg0 не зависит
fi
awg_watchable || finish  # без бинаря awg судить об основном туннеле нечем, а выходы сторожим; тот же гейт — у обещаний возврата вердикта

# Возраст последнего handshake. Считает age_since (clock-lib.sh), а НЕ «now - hs»: часы на роутере
# без RTC прыгают вперёд через ~13 мин после загрузки, и голая разность объявляла живой VPS мёртвым
# (замерено 10.08.2026: «77282с назад» при рукопожатии минуту назад ⇒ лестница failover на ровном
# месте). [[watchdog-clock-step-false-death]]
_hs_out=$($WG show awg0 latest-handshakes 2>/dev/null)
hs=
read -r _ hs _ <<EOF
$_hs_out
EOF
case "$hs" in ''|*[!0-9]*) hs=0 ;; esac
age=$(age_since "$hs")

if [ "$age" -ge "$HS_DEAD" ]; then
    # ===== VPS не отвечает =====
    # Резолвер — из туннеля вон, по той же причине, что и у tunnel-транспортов: при DoH он заперт
    # маркой в awg0, и молчащий VPS означает дом без DNS. Ветку «интернета нет вообще» это не
    # портит: там DNS всё равно не работает, а правило снимется само на первом здоровом тике.
    doh_follow_carrier suspect
    # Интернета нет ВООБЩЕ → handshake устарел НЕ из-за VPS, а из-за отсутствия аплинка:
    # перебирать awg-резервы и cross-транспорты бессмысленно (все серверы недостижимы), да и
    # reup ниже рвал бы awg0 впустую. Просто ждём аплинк, состояние/маршруты не трогаем (трафика
    # всё равно нет; когда связь и VPS вернутся, handshake оживёт → ветка «VPS жив»).
    if ! inet_reachable; then
        log "VPS handshake устарел (${age}с), но интернета нет вообще — не перебираю, жду аплинка"
        exit 0
    fi
    # ДАЛЬШЕ — НАСТОЯЩАЯ АВАРИЯ (reup, перебор, cross, прямой режим), и её восстановление обязано
    # прийти письмом. Отметка «прямой режим — наше ожидание первого подъёма» с этой секунды лжёт:
    # awg0 подняли, а сервер молчит — это уже не бут, а отказ. Снимаем, иначе возврат из ЭТОГО
    # эпизода прошёл бы молча (ревью 06.09.2026).
    rm -f "$AWG0_FIRSTUP" 2>/dev/null
    # ДОРОГА К СЕРВЕРУ ЛЕЖИТ (road.sh: пакеты к серверу едут через выход №N, а его несущей нет или она молчит). Сервер, скорее
    # всего, исправен — молчит дорога: reup awg0 её не вылечит, а перебор резервов увёл бы с исправного сервера (и резерв на той
    # же дороге не поедет тоже). Делаем только fail-open — прямой режим, иначе сайты из списков стояли бы в мёртвом туннеле, — и
    # ждём дорогу: это выход, его чинит свип в finish (там же письмо о нём, с перечнем тех, кто по нему едет). Дорога ожила —
    # рукопожатие вернётся, и ветка «VPS жив» вернёт туннель штатно.
    if main_road_gate probe; then
        _wroad=$_rof; main_road_episode
        if [ "$cur" != "FAILOPEN" ]; then
            ks_emit
            log "handshake ${age}с, но сервер едет по дороге (выход №$_wroad), а она лежит → ${KS_MODE_RU:-прямой режим}; сервер не переключаю — сперва дорога"
            wd_safety_off
            echo "FAILOPEN" > "$STATE"
            active=$(cat "$ACTIVE_NAME" 2>/dev/null)
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                failopen_mail "BE7000: the road to the VPN server is down, ${KS_MODE_EN:-direct mode}" \
"Server ${active:-?} rides the road through extra exit #$_wroad, and that exit does not answer.
The server itself is most likely fine — it is the road that is down, so the router does not
switch servers.

${KS_EN:-The router switched to DIRECT mode: traffic and DNS bypass the VPN — if the ISP link is up,
the internet works; listed sites are temporarily unavailable.} The router brings the road
back up; once it answers, the VPN returns by itself and a second email arrives."
            else
                failopen_mail "BE7000: дорога к серверу VPN не отвечает, ${KS_MODE_RU:-прямой режим}" \
"Сервер ${active:-?} едет по дороге — через дополнительный выход №$_wroad, — а этот выход не отвечает.
Сам сервер, скорее всего, исправен: лежит дорога, поэтому роутер сервер не переключает.

${KS_RU:-Роутер перешёл в ПРЯМОЙ режим: трафик и DNS идут мимо VPN — если связь с провайдером есть,
интернет работает; сайты из списка временно недоступны.} Роутер поднимает дорогу заново;
когда она ответит, VPN вернётся сам и придёт второе письмо."
            fi
        else
            log "handshake ${age}с, уже FAILOPEN: дорога (выход №$_wroad) всё ещё лежит — жду её, сервер не трогаю"
        fi
        printf '%s\n' "$_road_episode" > "$ROAD_FO"
        finish
    fi
    # --- Reup: ОДИН переподъём ТЕКУЩЕЙ несущей ПЕРЕД перебором резервов ---
    # ГРАБЛЯ (железо 30.07.2026): «handshake устарел» ≠ «VPS умер». На буте heal поднимает awg0
    # на 39-й секунде аптайма — одновременно с fw3 reload и до того, как сеть устоялась; если
    # первый handshake не прошёл, несущая ЗАЛИПАЕТ (данных через туннель нет ⇒ инициировать
    # рукопожатие нечему), и живой сервер выглядит мёртвым. Сторож честно отрабатывал failover и
    # уводил на резерв, хотя исходный VPS отвечал за секунду — проверено тест-инстансом.
    # Симметрично byedpi (там смерть демона чинится НА МЕСТЕ через reup_carrier, а cross — только
    # если не вышло): сперва пересоздаём awg0 из ТЕКУЩЕГО конфига (конфиг НЕ меняем — это не
    # failover), и лишь если handshake так и не пришёл, идём по лестнице резервов.
    # Троттл обязателен: reup рвёт awg0 на несколько секунд, крутить его каждый тик нельзя.
    # Гейт [ -f awg.conf ]: без конфига пересоздавать нечего (hy2/xray-only установка).
    # ПРЯМОЙ РЕЖИМ ИЗ-ЗА ДОРОГИ (`ROAD_FO`), а дорога уже жива: сервер не судили — его молчание лишь след safety-off (маршрута в awg0
    # нет, а без keepalive несущая сама рукопожатия не начнёт). Один переподъём — тот же, что у NORMAL; без него вместо возврата шла
    # бы лестница перебора с исправного сервера (ревью с.118, круг 2). Отметку снимаем, ВЗЯВ лок (занят — попытка не потрачена, как и
    # штамп ниже): удался — вернёт ветка «VPS жив», нет — это уже честная авария сервера, и прямой режим возвращаем сами (ниже).
    # Вне FAILOPEN отметка — след прежнего эпизода (ушли иначе: другой транспорт, ручная смена): снимаем, чтобы не подарила переподъём
    # чужому прямому режиму.
    main_road_episode
    [ "$cur" = FAILOPEN ] || _wrfo=0
    if { [ "$cur" != "FAILOPEN" ] || [ "$_wrfo" = 1 ]; } && [ -s "$ENODIA_STATE/awg.conf" ] && [ -f "$TRANSPORT_SH" ] \
       && { [ "$_wrfo" = 1 ] || [ "$(stamp_age "$REUP_STAMP")" -ge "$REUP_RETRY" ]; }; then
        wd_switch_take "переподъём awg0"   # ДО отметки: при ручной смене попытка не потрачена
        rm_if "$ROAD_FO" 2>/dev/null
        date +%s > "$REUP_STAMP"
        # Часы сверит сам плагин в `up` (transport-awg cmd_up → clock_boot_sync): с отставшими
        # часами сервер отбрасывает рукопожатие как повтор, и reup повторял бы тот же отказ (замер
        # 05.09.2026 — 42 с впустую, потом failover). Сдвиг переносит и REUP_STAMP (clock_rebase_stamps).
        log "handshake ${age}с → сперва ОДИН переподъём awg0 (резервы — только если не поможет)"
        ip link del awg0 2>/dev/null
        sh "$TRANSPORT_SH" up awg --defer-replay >>"$LOG" 2>&1
        wd_switch_drop
        off_bail "переподъёма awg0"
        i=0
        while [ "$i" -lt "$REUP_WAIT" ]; do
            sleep 1
            _hs2_out=$($WG show awg0 latest-handshakes 2>/dev/null)
            hs2=
            read -r _ hs2 _ <<EOF
$_hs2_out
EOF
            case "$hs2" in
                ''|0) ;;
                *)  if [ "$(age_since "$hs2")" -lt "$HS_DEAD" ]; then
                        log "reup помог: handshake вернулся на текущем конфиге — резервы не трогаю"
                        finish
                    fi ;;
            esac
            i=$((i + 1))
        done
        if main_road_gate probe fresh; then
            main_road_episode
            wd_safety_off
            printf '%s\n' "$_road_episode" > "$ROAD_FO"
            echo FAILOPEN > "$STATE"
            finish
        fi
        log "reup не помог (handshake так и не пришёл) — иду по лестнице failover"
        # ПРЯМОЙ РЕЖИМ БЫЛ — ВЕРНУТЬ ЕГО: `up awg` вернул маршрут в awg0, ip rule метки и туннельный DNS, а ветка «уже FAILOPEN» ниже
        # прямой режим считает настоящим и safety-off не зовёт — дом ехал бы в мёртвый туннель (без DoH — и без имён вовсе), пока
        # состояние, письмо и панель говорят «прямой режим» (ревью с.118, круг 3).
        if [ "$_wrfo" = 1 ]; then
            log "переподъём после ожившей дороги не помог — возвращаю прямой режим (safety-off)"
            wd_safety_off
        fi
    fi
    mode=$(fo_mode)
    nbk=$(count_backups)
    if [ "$cur" != "FAILOPEN" ]; then
        # --- переход: VPS только что умер --- (новый эпизод аварии)
        # …and after a «Выкл» move that never carried (VPN_BACK_PENDING) it IS a new fall: the move already mailed «вернулись на
        # AmneziaWG», so the told episode closes here and this fall's mail goes out whole, not as a journal-only reminder (r3).
        if [ -f "$VPN_BACK_PENDING" ]; then rm -f "$VPN_BACK_PENDING" "$VPN_DOWN_EP"; fi
        episode_reset; episode_add awg; date +%s > "$FAILOVER_STAMP"
        if [ "$mode" != "off" ] && [ "$nbk" -ge 1 ] && [ -f "$SWITCH_VPN" ]; then
            # есть awg-резервы → перебор (письма шлёт switch-vpn); awg-пул исчерпан →
            # cross на другой транспорт (вариант A), иначе остаёмся в прямом режиме.
            log "VPS МЁРТВ (handshake ${age}с) → failover (режим=$mode, резервов=$nbk)"
            awg_ladder
        elif [ "$mode" != "off" ] && [ "$(fo_escalate)" = "cross" ] && [ -n "$(cross_target_from_awg)" ]; then
            # failover включён, awg-резервов нет → сразу cross на другой транспорт (A)
            log "VPS МЁРТВ (handshake ${age}с), awg-резервов нет → cross на другой транспорт"
            cross_awg_to_other direct-first || fo_backoff_bump
        else
            # режим off, либо нет ни awg-резервов, ни другого транспорта — классический fail-open
            ks_emit
            log "VPS МЁРТВ (handshake ${age}с) → ${KS_MODE_RU:-прямой режим} (режим=$mode, резервов=$nbk)"
            wd_safety_off
            echo "FAILOPEN" > "$STATE"
            active=$(cat "$ACTIVE_NAME" 2>/dev/null)
            ip=$(ext_ip)
            # «vpn-toggle меню → 9» — пункт из времён, когда сервером управляли по SSH. Сейчас
            # сервер меняют в панели, и совет вёл в никуда именно тогда, когда он нужен.
            if [ "${NF_LANG:=$(nf_lang)}" = en ]; then
                failopen_mail "BE7000: the VPN went down, ${KS_MODE_EN:-direct mode}" \
"The VPS does not answer (last handshake ${age} s ago).
Config: ${active:-?}.

${KS_EN:-The router switched to DIRECT mode: traffic and DNS bypass the VPN — if the ISP
link is up, the internet works; listed sites are temporarily unavailable.}
External IP now: ${ip:-unknown}.

When the VPS comes back, the VPN returns automatically and a second email
arrives. If the VPS stays down for long — check it, or switch the server:
panel :8088 -> the VPN card."
            else
            failopen_mail "BE7000: VPN упал, ${KS_MODE_RU:-прямой режим}" \
"VPS не отвечает (последний handshake ${age} сек назад).
Конфиг: ${active:-?}.

${KS_RU:-Роутер перешёл в ПРЯМОЙ режим: трафик и DNS идут мимо VPN — если связь
с провайдером есть, интернет работает; сайты из списка временно недоступны.}
Внешний IP сейчас: ${ip:-неизвестен}.

Когда VPS снова заработает, VPN вернётся автоматически и придёт
второе письмо. Если VPS долго не оживает — проверьте его или смените
сервер: панель :8088 -> карточка VPN."
            fi
        fi
    else
        # --- уже FAILOPEN: периодически (троттл) пробуем восстановиться заново ---
        # Каждый ретрай = свежая попытка ВСЕЙ лестницы (awg-пул + cross на другой транспорт):
        # сбрасываем эпизод-гард, вдруг что-то ожило. Без флаппинга — раз в FAILOVER_RETRY.
        # Пауза между свипами РАСТЁТ (fo_retry: 10→20→40→80→120 мин), пока попытки безуспешны —
        # иначе исчерпанный пул перебирается всю ночь в одном ритме (повод 03.08.2026).
        if [ "$mode" != "off" ] && [ "$(stamp_age "$FAILOVER_STAMP")" -ge "$(fo_retry)" ]; then
            date +%s > "$FAILOVER_STAMP"; episode_reset; episode_add awg
            log "VPS всё ещё мёртв (${age}с), FAILOPEN → повторная попытка восстановления"
            if [ "$nbk" -ge 1 ] && [ -f "$SWITCH_VPN" ]; then
                awg_ladder
            else
                cross_awg_to_other || fo_backoff_bump
            fi
        else
            log "VPS всё ещё мёртв (${age}с), уже FAILOPEN — без изменений (следующая попытка через $(( ($(fo_retry) - $(stamp_age "$FAILOVER_STAMP")) / 60 )) мин)"
        fi
    fi
elif awg_hs_alive "$age"; then
    # ===== VPS жив =====
    # Туннель здоров ⇒ прошлый reup-троттл своё отработал: снимаем штамп, чтобы СЛЕДУЮЩАЯ авария
    # снова получила попытку «починить на месте», а не упёрлась в остаток получасового окна.
    rm_if "$REUP_STAMP" "$ROAD_FO" 2>/dev/null
    doh_follow_carrier ok       # awg0 везёт ⇒ резолвер можно вернуть в туннель
    if [ "$cur" = "FAILOPEN" ] && [ -f "$AWG0_FIRSTUP" ]; then
        # ПЕРВЫЙ ПОДЪЁМ, А НЕ ВОЗВРАТ. FAILOPEN сюда поставили МЫ же — веткой «awg0 в эту загрузку
        # не поднимался» (отметку кладёт она), а heal тем временем несущую поднял. Маршрут и DNS
        # поставил его `transport.sh up`, значит чинить нечего: снимаем отметку, пишем NORMAL и
        # молчим. Письмо «VPN восстановлен» тут описывало бы аварию, которой не было, — и приходило
        # бы на КАЖДОМ буте раскладки `bins` (ревью 06.09.2026).
        # НО «NORMAL» — ЭТО СОСТОЯНИЕ ЯДРА, А НЕ СТРОКА В ФАЙЛЕ (тот же инвариант, что у возврата из
        # fail-open). Отметку ставила ветка, которая перед этим позвала `safety-off` — а он снял И
        # маршрут, И `ip rule fwmark→1000`. Что heal их вернул, ничем не гарантировано: он не
        # проверяет код `transport.sh up`, а awg0 создаёт ОТДЕЛЬНОЙ секцией, которая живёт и без
        # 5.6. Напиши мы NORMAL вслепую — трафик идёт мимо туннеля, и это не починит НИКТО: все три
        # rule-heal'а ниже требуют либо маршрут, либо правило (ревью 3, 06.09.2026). Проверяем и
        # чиним идемпотентным restore_awg_carrier.
        if ! carrier_route_ready awg || ! carrier_rule_present; then
            log "awg0 поднят ВПЕРВЫЕ, но ядро не восстановлено (маршрут/ip rule) — возвращаю несущую"
            restore_awg_carrier || finish 1
        fi
        carrier_route_ready awg && carrier_rule_present || finish 1
        rm -f "$AWG0_FIRSTUP" 2>/dev/null
        echo "NORMAL" > "$STATE" || finish 1
        episode_reset
        health_back
        log "awg0 поднят ВПЕРВЫЕ в эту загрузку (handshake ${age}с назад) — прямой режим был нашим ожиданием, а не аварией: NORMAL, письма нет"
    elif [ "$cur" = "FAILOPEN" ]; then
        log "VPS ОЖИЛ (handshake ${age}с назад) → возврат VPN"
        # 1) awg-несущая обратно: mark-core + transport-awg.sh up (default dev awg0 +
        #    FORWARD + MASQUERADE + туннельный DNS). Замена ретайрнутого split-route.sh.
        restore_awg_carrier && carrier_route_ready awg && carrier_rule_present || finish 1
        # 2) DNS-upstream. ВЛАДЕЛЕЦ ОДИН — плагин: `restore_awg_carrier` выше уже позвал
        #    `transport-awg.sh up` → `restore_vpn_dns`, а тот ПЕРВОЙ строкой спрашивает
        #    `doh_apply_dns tunnel`. Здесь жил дубль мимо этого вопроса (ровно тот, что вырезали из
        #    switch-vpn.sh на ревью батча 4): он переписывал 00-upstream.conf туннельным адресом
        #    поверх 127.0.0.1#5053 и МОЛЧА выключал шифрованный DNS на каждом возврате из FAILOPEN.
        #    Починить это было некому — `doh_start` бежит, только когда демон УПАЛ, а он жив;
        #    панель при этом продолжала показывать «Шифрованный DNS: включён».
        #    Маршрут к резолверу и рестарт dnsmasq делает тот же `restore_vpn_dns` — второй раз не надо.
        if [ ! -f "$XT_AWG" ]; then
            # Старый layout без плагина: владельца DNS нет, пишем сами — как было.
            # dns-raw: the branch of an install WITHOUT the carrier plugin; a first value that is not an address is dropped (dnsmasq would refuse `server=<word>`)
            VPN_DNS=$(grep -E '^DNS\s*=' "$ENODIA_STATE/awg.conf" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | awk -F',' '{print $1}' | tr -d ' ')
            case "$VPN_DNS" in *[!0-9.]*) VPN_DNS="" ;; esac
            [ -z "$VPN_DNS" ] && VPN_DNS=172.29.172.254
            ip route replace "$VPN_DNS/32" dev awg0 2>/dev/null
            # doh-skip: the old layout without the carrier plugin predates «Шифрованный DNS» — nothing there to ask (C146)
            dns_upstream_put "$VPN_DNS"
        fi
        echo "NORMAL" > "$STATE" || finish 1
        episode_reset
        vpn_restored_event "VPS снова отвечает (последний handshake ${age} сек назад)." "The VPS answers again (last handshake ${age} s ago)."
        health_back
    else
        # Rule-heal: awg жив (handshake свежий) + NORMAL, но fw3-reload мог снести FORWARD/сплит
        # (mipctld-guard вернул бы лишь маркировку, не FORWARD несущей) → переиграть правила.
        # [[boot-race-fw3-reload-wipes-rules]]
        split_rules_wiped awg && heal_split_rules awg
        # …и вторая половина того же вопроса: правила на месте, а САМ МАРШРУТ несущей пропал
        # (table 1000 пуста) ⇒ маркированный трафик молча идёт напрямую. См. carrier_route_lost.
        carrier_route_lost awg && heal_carrier_route awg
        # …и ТРЕТЬЯ половина того же вопроса: маршрут на месте, а `ip rule fwmark→1000` пропал ⇒
        # метка никуда не ведёт, трафик идёт мимо туннеля при зелёном статусе. См. carrier_rule_lost.
        carrier_rule_lost awg && heal_carrier_rule awg
        if carrier_client_routing awg; then
            # Deliver an owed recovery before starting the quiet timer.
            if [ -f "$VPN_BACK_PENDING" ] && [ "$cur" = NORMAL ]; then
                rm -f "$VPN_BACK_PENDING"
                told_fall_back "AmneziaWG" "AmneziaWG"
            fi
            health_back
        fi
        # ===== уже NORMAL: в режиме home пробуем вернуться на основной =====
        # После прошлого failover мы можем работать на РЕЗЕРВНОМ конфиге. Если
        # режим home и активный != основного — раз в FAILBACK_INTERVAL проверяем,
        # ожил ли основной: ping его Endpoint (НЕ срывая рабочий резерв), и при
        # успехе зовём switch-vpn <home> (он сам проверит handshake и при неудаче
        # откатится на текущий резерв). ICMP-проба — чтобы не дёргать рабочий
        # туннель впустую; если VPS блокирует ICMP, авто-возврат не сработает —
        # вернуться можно вручную (меню 9).
        home_t=$(transport_home)
        if fo_home_transport_back awg; then
            _hf_switch=''; home_cfg=''
            case "$home_t" in xray|hy2|trusttunnel) home_cfg=$(head -n1 "$ENODIA_STATE/.$home_t-active" 2>/dev/null) ;; esac
            wd_home_failback_due "$home_cfg" check || finish
            case "$home_t" in
                xray|hy2|trusttunnel)
                    home_via=$(home_road "$home_t" "$home_cfg")
                    if ! home_road_cold "$home_via"; then home_road_wait "$home_via" home-transport && finish; fi
                    [ -z "$home_via" ] || _hf_switch=--failback ;;
            esac
            # ===== home-транспорт = tunnel (xray/hy2), а мы на awg (после cross) → вернуться на него =====
            # Reality/маскирующиеся туннели НЕ отвечают на ICMP и неотличимы по TCP (под HTTPS)
            # → «ожил ли сервер» надёжно проверяется ТОЛЬКО подъёмом транспорта + egress-пробой.
            # Делаем редко (FAILBACK_INTERVAL) и откатываемся на awg, если не встал. Это
            # opt-in (mode=home): краткая просадка раз в интервал, пока домашний транспорт мёртв.
            if wd_home_premium "$home_cfg"; then wd_home_probe_due "$home_cfg" || finish; fi
            home_lbl=$(transport_label "$home_t")
            date +%s > "$FAILBACK_STAMP"
            log "home-transport: проба возврата на домашний $home_lbl (подъём + egress-проба)"
            # ВЕРНУЛИСЬ ЛИ — ПО ФАКТУ, И В ТРИ ШАГА. `health` у альтов отвечает 0, когда транспорт НЕ АКТИВЕН (xray-
            # transport.sh: «здоров ИЛИ не xray»), а неудачный подъём оркестратор откатывает сам: флаг снова awg, код 1.
            # Судили бы одним health — не поднявшийся дом читался бы «вернулись»: HEALTHY, а с 16.09.2026 ещё и
            # письмо с событием о возврате раз в FAILBACK_INTERVAL, пока дом мёртв (ревью шага 3c-2, круг 1).
            _fb_ok=1
            _fb_rc=0
            tsw "$home_t" "$_hf_switch" || { _fb_rc=$?; _fb_ok=0; }
            [ "$_fb_ok" = 1 ] && [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')" = "$home_t" ] || _fb_ok=0
            if [ "$_fb_ok" = 1 ] && { [ "$_hf_switch" = --failback ] ||
                ENODIA_CLIENT_CHECK=1 sh "$TRANSPORT_SH" health "$home_t" >>"$LOG" 2>&1; }; then
                echo HEALTHY > "$XSTATE"; log "home-transport: вернулись на $home_lbl"
                failback_event transport "$home_lbl"
            else
                # Назад на AmneziaWG — только если флаг не там: неудачный подъём оркестратор УЖЕ откатил сам, и второй
                # `switch awg` лишь переигрывал бы маркировку, рестарт dnsmasq и сброс соединений раз в FAILBACK_INTERVAL
                # (ревью шага 3c-2, круг 2). Подъём удался, а проверка — нет: флаг на доме, и возвращаем честно.
                [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')" = awg ] || tsw awg
                if [ "$_fb_rc" = 7 ]; then
                    log "home-transport: возврат на $home_lbl отложен — дорога или память пока недоступна"
                else
                    log "home-transport: $home_lbl ещё мёртв — остаёмся на awg"
                fi
            fi
        elif [ "$(fo_mode)" = "home" ]; then
            home=$(failover_home_name)
            active=$(cat "$ACTIVE_NAME" 2>/dev/null)
            if fo_awg_server_away \
               && wd_home_failback_due "$home" check; then
                home_via=$(home_road awg "$home")
                _hf_cold=0
                if home_road_cold "$home_via"; then _hf_cold=1
                else home_road_wait "$home_via" home-failback && finish; fi
                ep=$(grep -E '^Endpoint' "$CONFIGS_DIR/$home.conf" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | sed 's/:[0-9]*$//' | tr -d ' ')
                _hf_probe=1
                if [ -n "$ep" ]; then
                    home_alive "$home" "$ep" "$home_via" "$_hf_cold"; _hf_probe=$?
                elif wd_home_premium "$home"; then
                    wd_home_probe_due "$home" || finish
                fi
                case "$_hf_probe" in 5|6) finish ;; esac
                if [ "$_hf_probe" = 0 ]; then
                    log "home-failback: основной '$home' (endpoint $ep) ожил → возврат"
                    # Вернулись ли — по ФАКТУ `.active`, а не по попытке: пинг домашний принял, а рукопожатия
                    # не дал — switch-vpn откатывается на резерв сам (и пишет своё событие об откате).
                    if sh "$SWITCH_VPN" --live-only "$home" >>"$LOG" 2>&1 && [ "$(cat "$ACTIVE_NAME" 2>/dev/null)" = "$home" ]; then
                        failback_event server "$home"
                    fi
                elif [ "$_hf_probe" = 7 ]; then
                    # The normal probe left the reserve intact. Try again in its
                    # place under the same rollback journal as a server selection.
                    sh "$SWITCH_VPN" --live-only-probe "$home" >>"$LOG" 2>&1
                    case "$?" in
                        0) [ "$(cat "$ACTIVE_NAME" 2>/dev/null)" != "$home" ] || failback_event server "$home" ;;
                        7) log "home-failback: проба основного '$home' отложена — идёт другая проба"; finish ;;
                    esac
                else
                    log "home-failback: основной '$home' ещё недоступен — остаёмся на '$active'"
                fi
                date +%s > "$FAILBACK_STAMP"
            fi
        fi
    fi
fi
# Зона ${HS_ALIVE}..${HS_DEAD} — гистерезис, режим не трогаем.

# --- ХВОСТ ТИКА: сюда доходят awg-ветки (NORMAL/FAILOPEN/гистерезис), которые НЕ вышли раньше ---
# Выход ТОЛЬКО через finish(), как и у всех прочих путей. ГРАБЛЯ (ревью 09.08.2026): раньше здесь
# стоял голый `slot_health_sweep; exit 0` — свипы перечислялись ВТОРОЙ копией, и всё, что дописали
# в finish() позже, на awg просто не бежало. Цена: на каноничном роутере (.transport=awg) тик
# живости авто-DoH не выполнялся НИ РАЗУ — в том числе в fail-open, где авто-DoH как раз и
# взводится (safety_off → doh_apply_dns direct), то есть ровно в сценарии, ради которого он
# написан; тем же путём терялся периодический прогрев доменных правил. Новый свип дописывают
# в finish() и НИКОГДА сюда.
finish
