#!/bin/sh
#
# ram-usage.sh — ЕДИНСТВЕННАЯ истина «кто ест оперативную память»: сколько её всего, сколько
# занимает НАШ проект и что за процессы держат остальное.
#
# ЗАЧЕМ ОТДЕЛЬНЫМ ФАЙЛОМ, а не строкой в sysinfo. `cgi-bin/sysinfo` панель опрашивает КАЖДЫЕ 5
# секунд ради температуры и загрузки ЦП; обход всего `/proc` там означал бы полсотни лишних
# forks в этом же ритме. Здесь ответ считается ЛЕНИВО — по клику, как разбивка флеша.
# С `clean.sh` их роднит форма ответа («кто сколько занял»), но не предмет: тот меряет
# ФАЙЛЫ на флеше через `du` и умеет чистить, этот — ЖИВЫЕ процессы и не трогает ничего.
#
# ЧЕСТНАЯ ГРАНИЦА, которую обязана повторить панель: считаем RSS (resident set size) — сколько
# страниц процесса реально в памяти. Разделяемые страницы (libc, которую держат все) RSS
# засчитывает КАЖДОМУ, поэтому сумма по процессам — ОЦЕНКА СВЕРХУ, а не «столько освободится».
# Честнее было бы PSS из `/proc/<pid>/smaps`, но на ядре 5.4 стока его чтение по всем процессам
# стоит секунды и требует прохода по сотням строк на процесс — цена не стоит точности.
#
# КТО «НАШ» — определяем по ФАКТУ, а не по списку имён (тот же приём, что у бинарей в
# clean.sh): процесс наш, если его командная строка ведёт в наш каталог ($ENODIA_DIR) или в
# каталог-хранилище на внешнем накопителе. Список имён остаётся ВТОРЫМ ситом — nfqws и ciadpi
# запускаются с аргументами, в которых наших путей нет вовсе. Новый демон проекта попадёт в
# счёт сам, пока его зовут полным путём (а зовут его так всегда — короткие команды на роутере
# не работают).
#
# ВЕРБЫ:
#   json            — машинный срез ОЗУ для панели. Ничего не меняет.
#   procs-json      — единый срез ЦП, ОЗУ и всех процессов (включая потоки ядра) для экрана «Память и процессы».
#   program-ram     — executable, live form and RssAnon (KiB) for Components.
#   cpu             — текстовый отчёт по ЦП (SSH/мессенджер, на базе procs_run).
#   (без аргумента) — текстовый отчёт по ОЗУ (SSH/мессенджер).

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
RAM_SNAP=${RAM_SNAP:-/tmp/enodia-ram-snap}

# Где лежат бинари (может быть внешний накопитель) — ответ даёт store-lib, своей копии разбора
# маркера тут нет. ГРАБЛЯ: сорсить ТОЛЬКО под `[ -f ]` — провалившийся `.` в busybox ash убивает
# шелл на месте, и `2>/dev/null` от этого не спасает.
BIN_DIR="$ENODIA_BIN"
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
# System-wide /proc/stat sampling lives in router-lib.sh (cpu_stat_sample / cpu_busy_delta).
if [ -f "$ENODIA_DIR/router-lib.sh" ]; then . "$ENODIA_DIR/router-lib.sh"; fi
# JSON string escaping + control-byte stripping lives in json-lib.sh (jtxt / jesc); fallback shims for older installs.
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi
command -v jtxt >/dev/null 2>&1 || jtxt() { tr -d '\000-\010\013-\037' | tr '\n\t' '  ' | cut -c1-"$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
command -v jesc >/dev/null 2>&1 || jesc() { tr -d '\033\r' | sed 's/\[[0-9;]*m//g' | jtxt "$1" | sed 's/ *$//'; }
# Clock sanity gate and uptime_s live in clock-lib.sh (C82/C83); canonical shim for older installs.
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=$(awk '{print int($1)}' /proc/uptime 2>/dev/null); case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

# Второе сито: имена НАШИХ демонов, чья командная строка может не содержать наших путей.
OUR_BINS="amneziawg-go awg xray hysteria trusttunnel-client hev byedpi ciadpi nfqws panel-tls https-dns-proxy dot-proxy quic-dns-proxy dnsq dns-filter stun-probe"

TOPN=8            # столько чужих процессов показываем поимённо, остальные — одной строкой

meminfo_kb() {    # meminfo_kb <ключ> → КБ (0, если поля нет)
    _v=$(awk -v k="$1:" '$1==k{print $2; exit}' /proc/meminfo 2>/dev/null)
    case "$_v" in ''|*[!0-9]*) _v=0 ;; esac
    echo "$_v"
}

# Argument delimiter for /proc/<pid>/cmdline: NUL cannot live in shell variables, so callers map
# literal 0x1f -> space and NUL -> 0x1f (`tr '\037\000' ' \037'`) to preserve real argv boundaries.
_PC_US=$(printf '\037')

# Single classifier for RAM, CPU and unified procs views: sets _pc_kind (our|other), _pc_full, _pc_lbl, _pc_cl.
proc_classify() {
    _pc_nm="$1"; _pc_raw="$2"
    _pc_a0=""; _pc_a1=""; _pc_a2=""; _pc_cl=""
    if [ -n "$_pc_raw" ]; then
        if [ "${IFS+x}" = x ]; then _pc_oifs="$IFS"; _pc_hifs=1; else _pc_hifs=0; fi
        case "$-" in *f*) _pc_og=1 ;; *) _pc_og=0; set -f ;; esac
        IFS="$_PC_US"
        set -- $_pc_raw
        _pc_a0="${1:-}"; _pc_a1="${2:-}"; _pc_a2="${3:-}"
        IFS=' '
        _pc_cl="$*"
        if [ "$_pc_hifs" = 1 ]; then IFS="$_pc_oifs"; else unset IFS; fi
        [ "$_pc_og" = 1 ] || set +f
    fi
    # Kernel /proc/<pid>/stat comm truncates to 15 bytes (e.g. "statisticsservi", "trusttunnel-cli").
    # Expand only when comm hit the 15-byte cap AND a basename EXTENDS it: argv[0] for a binary, or
    # the script path ONLY when argv[0]'s basename is a recognized interpreter in script-file mode
    # (sh, ash, bash, lua -> argv[1]; busybox sh/ash -> argv[2]; never an option starting with '-').
    # Preserving NUL boundaries keeps paths with spaces intact and prevents data operands (e.g.
    # a non-interpreter worker passed a path ending in trusttunnel-client) from spoofing a project daemon.
    _pc_full="$_pc_nm"
    if [ -n "$_pc_a0" ] && [ "${#_pc_nm}" -ge 15 ]; then
        _pc_b0=${_pc_a0##*/}
        _pc_b0=${_pc_b0#-}
        _pc_b0=${_pc_b0%:}
        case "$_pc_b0" in
            "$_pc_nm"*) _pc_full="$_pc_b0" ;;
            *)
                _pc_scr=""
                case "$_pc_b0" in
                    sh|ash|bash|lua) _pc_scr="$_pc_a1" ;;
                    busybox)
                        case "$_pc_a1" in sh|ash) _pc_scr="$_pc_a2" ;; esac ;;
                esac
                case "$_pc_scr" in ''|-*) _pc_scr="" ;; esac
                if [ -n "$_pc_scr" ]; then
                    _pc_bs=${_pc_scr##*/}
                    _pc_bs=${_pc_bs%:}
                    case "$_pc_bs" in "$_pc_nm"*) _pc_full="$_pc_bs" ;; esac
                fi
                ;;
        esac
    fi
    _pc_kind=other
    case "$_pc_cl" in
        *"$ENODIA_DIR/"*|*"$ENODIA_BIN/"*|*"${IMG_ROOT:-/tmp/enodia-img}/"*) _pc_kind=our ;;
    esac
    if [ "$_pc_kind" = other ] && [ "$BIN_DIR" != "$ENODIA_BIN" ]; then
        case "$_pc_cl" in *"$BIN_DIR/"*) _pc_kind=our ;; esac
    fi
    if [ "$_pc_kind" = other ]; then
        case " $OUR_BINS " in *" $_pc_full "*|*" $_pc_nm "*) _pc_kind=our ;; esac
    fi
    _pc_lbl="$_pc_full"
    if [ "$_pc_kind" = our ]; then
        # amneziawg-go РАЗЛИЧАЕМ ПО ИНТЕРФЕЙСУ, и это не косметика: инстансов трое разных по
        # смыслу — awg0 (основной туннель), awgN (дополнительный выход), awgs0 («доступ
        # домой»). Свалив их в «amneziawg-go ×3», экран перестал бы отвечать на вопрос, ради
        # которого его открывают. Остальные демоны различать нечем (у второго инстанса xray
        # отличается лишь порт socks в конфиге) — их считаем количеством.
        case "$_pc_full" in
            amneziawg-go)
                _pc_if="$_pc_a1"
                case "$_pc_if" in awg*) _pc_lbl="amneziawg-go $_pc_if" ;; esac ;;
            # Наши sh-скрипты (heal/watchdog из cron, фоновые задачи панели) приходят как
            # «sh» — так их и подписываем одной строкой, иначе в списке демонов появлялся бы
            # безымянный «sh», непонятно чей.
            sh|ash|busybox) _pc_lbl="скрипты проекта" ;;
            uhttpd) _pc_lbl="uhttpd (панель)" ;;
        esac
        # CGI панели сворачиваем в ОДНУ строку — по ФАКТУ пути, а не по списку имён. Иначе в
        # разбивке появлялся загадочный «data» на мегабайт: это сам обработчик, отвечающий на
        # ЭТОТ запрос (экран мерил в том числе себя), а рядом при живой панели мелькают
        # `status`, `sysinfo`, `list`. Человек читает такую строку как чужой процесс.
        case "$_pc_cl" in
            *"$ENODIA_DIR/web/cgi-bin/"*) _pc_lbl="запросы панели" ;;
        esac
    fi
    # Labels travel into JSON and come from kernel comm (can carry quotes, backslashes, control bytes
    # 0x01..0x1f, or truncated UTF-8). Fast-path safe ASCII and our three Russian labels to avoid per-proc forks.
    case "$_pc_lbl" in
        *[!a-zA-Z0-9_./:+@\ \(\)-]*)
            case "$_pc_lbl" in
                "скрипты проекта"|"uhttpd (панель)"|"запросы панели") ;;
                *) _pc_lbl=$(printf '%s' "$_pc_lbl" | jtxt 128) ;;
            esac ;;
    esac
}

# A replaced executable can still be running. Tag the live file, not the
# current installation. Do not mount an image just to display a process.
proc_program() {   # /proc/pid
    command -v bin_proc_form >/dev/null 2>&1 || return 1
    _pp_exe=$(readlink "$1/exe" 2>/dev/null) || return 1
    bin_proc_form "$1" "$_pp_exe"
}

# No CPU sample or sleep on the packages path. Filter by comm (15 bytes)
# before forking, then verify the executable. Older kernels may lack RssAnon.
program_ram() {
    command -v img_capable >/dev/null 2>&1 || return 0
    for _pa_dir in /proc/[0-9]*; do
        read -r _pa_key _pa_comm 2>/dev/null < "$_pa_dir/status" || continue
        case " $IMG_BINS " in *" $_pa_comm"*) ;; *) continue ;; esac
        proc_program "$_pa_dir" || continue
        awk -v b="$BIN_PROC_NAME" -v f="$BIN_PROC_FORM" '
            /^RssAnon:/ && $2 ~ /^[0-9]+$/ {print b, f, $2; exit}
        ' "$_pa_dir/status" 2>/dev/null
    done
}

# --- ОБХОД ПРОЦЕССОВ ------------------------------------------------------------------------
# Печатает по строке на процесс: <RSS_КБ>⇥<our|other>⇥<подпись>.
#
# Стоимость намеренно ужата: `Name` и `VmRSS` берём ОДНИМ awk на процесс (два прохода по
# /proc/<pid>/status — это два fork'а на каждый из полусотни), а разбор строки делаем средствами
# самого shell. Процессы БЕЗ VmRSS — потоки ядра ([kworker] и прочие): у них нет адресного
# пространства, и в «занято» они не входят.
scan_procs() {
    for _d in /proc/[0-9]*; do
        [ -r "$_d/status" ] || continue
        _pl=$(awk '/^Name:/{n=$2} /^VmRSS:/{r=$2+0} END{if(r>0) print r" "n}' "$_d/status" 2>/dev/null)
        [ -n "$_pl" ] || continue
        _rss=${_pl%% *}; _nm=${_pl#* }
        case "$_rss" in ''|*[!0-9]*) continue ;; esac
        _raw=$(tr '\037\000' ' \037' 2>/dev/null < "$_d/cmdline")

        proc_classify "$_nm" "$_raw"
        _kind="$_pc_kind"; _lbl="$_pc_lbl"; _cl="$_pc_cl"

        if [ "${1:-}" = stock ]; then
            [ "$_kind" = other ] || continue
            case "$_nm" in ''|*[!a-zA-Z0-9_.-]*) continue ;; esac
            _exe=$(readlink "$_d/exe" 2>/dev/null) || continue
            case "$_exe" in *[!a-zA-Z0-9_./+-]*) continue ;; esac
            _stat=$(awk '{sub(/^.*\) /,""); if ($1!="Z" && NF>=20) print $2 "|" $20}' "$_d/stat" 2>/dev/null)
            [ -n "$_stat" ] || continue
            # The system-wide supplicant is the instance the stock boot hook can restore.
            if [ "$_exe" = /usr/sbin/wpa_supplicant ]; then
                case " $_cl " in *' -g /var/run/wpa_supplicantglobal '*) ;; *) _exe= ;; esac
            fi
            _arg0="$_pc_a0"; _arg1=
            case "$_exe" in */busybox|*/sh|*/ash)
                _arg1="$_pc_a1" ;;
            esac
            case "$_arg0$_arg1" in *[!a-zA-Z0-9_./+-]*) _arg0=; _arg1= ;; esac
            printf 'P|%s|%s|%s|%s|%s|%s|%s\n' "${_d##*/}" "${_stat%|*}" "$_rss" "$_exe" "${_stat#*|}" "$_arg0" "$_arg1"
            continue
        fi

        printf '%s\t%s\t%s\n' "$_rss" "$_kind" "$_lbl"
    done
    return 0
}

# The catalog matches exact executables and argv[0]. procd also ties a live
# child to its launcher even where the daemon forks or runs under a shell.
stock_scan() {
    [ -f "$ENODIA_DIR/stock-svc-lib.sh" ] || return 1
    if [ -f "$ENODIA_DIR/stock-svc-lib.sh" ]; then . "$ENODIA_DIR/stock-svc-lib.sh"; fi
    _stock_instances=$(stock_instances) || return 1
    _stock_avail=$(meminfo_kb MemAvailable)
    if [ "$_stock_avail" = 0 ]; then
        _stock_avail=$(($(meminfo_kb MemFree) + $(meminfo_kb Buffers) + $(meminfo_kb Cached)))
    fi
    printf 'M|%s|%s\n' "$(meminfo_kb MemTotal)" "$_stock_avail"
    {
        stock_catalog | while IFS='|' read -r _sc_id _sc_class _sc_init _sc_exe _sc_stop _sc_gate _sc_impact _sc_required; do
            _sc_present=0
            [ ! -x "/etc/init.d/$_sc_init" ] || _sc_present=1
            printf 'C|%s|%s|%s|%s|%s|%s|%s\n' "$_sc_id" "$_sc_class" "$_sc_init" "$_sc_exe" "$_sc_impact" "$_sc_present" "$_sc_required"
        done
        printf '%s\n' "$_stock_instances" | while IFS='|' read -r _sc_init _sc_pid; do
            [ -x "/etc/init.d/$_sc_init" ] || continue
            printf 'I|%s|%s\n' "$_sc_init" "$_sc_pid"
        done
        if [ -z "${1:-}" ]; then stock_legacy; fi
        scan_procs stock
    } | awk -F'|' -v selected="${1:-}" '
        $1=="C" {
            id=$2; known[++n]=id; classes[id]=$3; init[id]=$4; mapped[$4]=id
            impact[id]=$6; present[id]=$7
            split($5, paths, " "); for (i in paths) exact[paths[i]]=id
            required[id]=split($8 ? $8 : $5, groups, /[+]/)
            for (g=1; g<=required[id]; g++) {
                split(groups[g], paths, /[, ]/)
                for (i in paths) component[id,paths[i]]=g
            }
        }
        $1=="I" { registered[$2]=1; if ($3) supervised[$3]=$2 }
        $1=="L" && $2~/^[a-zA-Z0-9_.-]+$/ {
            # Aliases shared by multiple launchers do not establish ownership.
            if ($3 in owner && owner[$3]!=$2) owner[$3]=""; else owner[$3]=$2
        }
        $1=="P" {
            rss[$2]=$4; parent[$2]=$3; exe[$2]=$5; started[$2]=$6; direct[$2]=exact[$5]
            alias[$2]=$7; script[$2]=$8
        }
        END {
            for (p in rss) {
                svc=supervised[p]
                id=svc ? mapped[svc] : direct[p]
                for (q=parent[p]; !id && q>1 && q in parent && !svc; q=parent[q]) {
                    if (q==parent[q]) break
                    if (supervised[q]) svc=supervised[q]
                    else if (direct[q]) id=direct[q]
                }
                if (!id && svc) id=mapped[svc]
                if (id) {
                    sum[id]+=rss[p]; count[id]++
                    g=component[id,exe[p]]; if (g) alive[id,g]=1
                    if (!first[id] || started[p]<first[id]) first[id]=started[p]
                    if (selected==id && direct[p]==id) print "P|" p "|" started[p] "|" exe[p]
                } else {
                    for (q=p; !svc && q>1 && q in parent; q=parent[q]) {
                        svc=owner[exe[q]]; if (!svc) svc=owner[alias[q]]; if (!svc) svc=owner[script[q]]
                        if (q==parent[q]) break
                    }
                    if (svc) other[svc]+=rss[p]
                }
            }
            for (i=1; i<=n; i++) {
                id=known[i]
                if (selected!="" && selected!=id) continue
                if (classes[id]=="never") {
                    if (count[id]) print "O|" id "|" sum[id]
                    continue
                }
                ready=1; for (g=1; g<=required[id]; g++) if (!alive[id,g]) ready=0
                printf "S|%s|%s|%s|%s|%d|%d|%d|%d|%s|%d\n",id,classes[id],init[id],impact[id],present[id],registered[init[id]],sum[id],count[id],first[id]+0,ready
            }
            if (selected=="") for (svc in other) print "O|" svc "|" other[svc]
        }'
}

# Сворачивает одинаковые подписи в одну строку: <сумма КБ>⇥<число процессов>⇥<подпись>.
# Через sort + смену ключа, БЕЗ ассоциативных массивов awk: busybox-awk урезан (нет index(),
# split() и своих функций), и опираться на него лишний раз незачем. На вход — вывод scan_procs,
# уже отфильтрованный по виду.
#
# ГРАБЛЯ (замерено на BE7000, busybox v1.25.1): у здешнего `sort` НЕТ ни `-k`, ни `-t` —
# applet собран в урезанном виде, `sort --help` печатает ровно `sort [-nru]`. Неизвестные
# ключи он не отвергает, а МОЛЧА игнорирует, поэтому `sort -t<TAB> -k3,3` сортировал по ВСЕЙ
# строке, где первым полем идёт RSS: одинаковые подписи расходились по списку, между ними
# вставали чужие, и группировка не срабатывала НИКОГДА (в панели «скрипты проекта» приезжали
# двумя строками, «×N» не появлялось ни разу, а «топ-8 чужих» был топом ПРОЦЕССОВ, а не групп).
# Поэтому ключ ставим ПЕРВЫМ полем и сортируем обычным `sort` — он тут единственный, что есть.
group_by_label() {
    awk -F'\t' '{ print $3 "\t" $1 }' |
    sort |
    awk -F'\t' '
        { if($1!=k){ if(k!=""){ printf "%d\t%d\t%s\n", s, c, k } k=$1; s=0; c=0 } s+=$2; c++ }
        END{ if(k!=""){ printf "%d\t%d\t%s\n", s, c, k } }' |
    sort -rn
}

# --- PER-PID /proc/<pid>/stat SNAPSHOT (SHARED BY procs-json / cpu) --------------------------
# Why /proc/<pid>/stat delta instead of busybox `top -b -n 1`:
# On Xiaomi busybox v1.25.1, `top -b -n 1` prints a single snapshot where every process reports
# 0.0% CPU (no sample interval), merges wide VSZ/%VSZ columns, truncates argv, and lacks our
# project classification (`amneziawg-go <iface>`, CGI grouping). Reading /proc/[0-9]*/stat with
# shell builtins takes zero forks (~130 ms for ~160 processes) and shares the /proc/stat window
# with router-lib.sh::cpu_stat_sample. Continuation reads join any embedded newline in `comm`.
cpu_snap() {
    for _cs_d in /proc/[0-9]*; do
        _cs_s=""
        {
            IFS= read -r _cs_s || _cs_s=""
            if [ -n "$_cs_s" ]; then
                while IFS= read -r _cs_m || [ -n "$_cs_m" ]; do
                    _cs_s="$_cs_s $_cs_m"
                done
            fi
        } 2>/dev/null < "$_cs_d/stat" || continue
        [ -n "$_cs_s" ] && printf '%s\n' "$_cs_s"
    done
}

# --- НАШИ ФАЙЛЫ В /tmp И НАБОРЫ ipset — ЕДИНЫЙ СЧЁТ ДЛЯ json / text / procs-json -------------
# Замерено на AX3600 17.08.2026 и это главная дыра прежнего экрана: он показывал «проект — 3.4 МБ»
# в момент, когда проект держал в памяти на порядок больше. `/tmp` — tmpfs, то есть каждый
# положенный туда байт занимает ОЗУ, но ни в чей RSS не входит (в `free` он виден как Shmem).
# После включения крупной гео-категории там лежало 10.4 МБ одних только dnsmasq-конфигов.
#
# ЧТО НАШЕ — спрашиваем ВЛАДЕЛЬЦЕВ, своих масок не заводим: список логов в ОЗУ знает clean.sh
# (верб `ramlogs-list`), а маска `/tmp/*.log` запрещена — рядом лежат стоковые логи Xiaomi. Для
# dnsmasq-сниппетов берём ровно те ТРИ глоба, которыми снимает их uninstall.sh (нумерованные,
# `enodia-*` и легаси `awg-*`): стоковый `filter_main_opt.conf` не подходит ни под один, то есть
# чужое не засчитаем. НАБОР ГЛОБОВ — ЧАСТЬ ИНВАРИАНТА: ребрендинг (29.08.2026) добавил `enodia-*`
# в снятие и забыл здесь — наш же `enodia-custom.conf` выпал из учёта ОЗУ, а комментарий рядом
# продолжал обещать «ровно те же глобы». Меняешь маски там — меняй тут (следит C55).
du_k_of() {
    # Split the list first: a list of blanks (nothing of ours in /tmp) is EMPTY — `du -xsk` without a path would measure the
    # current dir (the code dir under the panel's CGI) and the screen would show it as «files in /tmp».
    set -- $1
    [ $# -gt 0 ] || { echo 0; return 0; }
    du -xsk "$@" 2>/dev/null | awk '{s+=$1} END{printf "%d", s+0}'
}

SET_PREFIXES="enodia_ iplist_ grp_ geo_ zapret_ blocklist_ xiaomi_"
if [ -f "$ENODIA_DIR/uninstall.sh" ]; then
    _sp=$(sed -n 's/^SET_PREFIXES="\(.*\)"$/\1/p' "$ENODIA_DIR/uninstall.sh" 2>/dev/null | head -1)
    [ -n "$_sp" ] && SET_PREFIXES="$_sp"
fi
ipset_mem_b() {
    ipset list -terse 2>/dev/null | awk -v pfx="$SET_PREFIXES" '
        BEGIN { np = split(pfx, P, " ") }
        $1 == "Name:" {
            ours = 0
            for (i = 1; i <= np; i++) {
                if (P[i] != "" && index($2, P[i]) == 1) { ours = 1; break }
            }
            next
        }
        ours && /^Size in memory:/ {
            sub(/^Size in memory:[ \t]*/, "")
            s += $0 + 0
            ours = 0
        }
        END { printf "%.0f", s + 0 }
    '
}

mem_extras() {
    TMP_DNSQ=""            # наши конфиги dnsmasq в ОЗУ (их же отдельно приписываем dnsmasq ниже)
    for _f in /tmp/dnsmasq.d/[0-9][0-9]-*.conf /tmp/dnsmasq.d/enodia-*.conf /tmp/dnsmasq.d/awg-*.conf; do   # legacy-name: awg-* — сниппеты прежних установок
        [ -f "$_f" ] && TMP_DNSQ="$TMP_DNSQ $_f"
    done
    TMP_OURS="$TMP_DNSQ"
    # …и бинари, загруженные с компьютера, — до установки они лежат в ОЗУ (до ~17 МБ) вместе с времянками приёма (gh-update.sh bin-stage,
    # cgi-bin/binup), — и скачанные движком заранее (gh-update.sh bin-prefetch: на время операции, до ~17 МБ).
    for _d in /tmp/enodia-geo /tmp/enodia-lists /tmp/enodia-bin-stage /tmp/enodia-bin-prefetch /tmp/enodia-binup-*; do
        [ -d "$_d" ] && TMP_OURS="$TMP_OURS $_d"
    done
    if [ -f "$ENODIA_DIR/clean.sh" ]; then
        TMP_OURS="$TMP_OURS $(sh "$ENODIA_DIR/clean.sh" ramlogs-list 2>/dev/null | tr '\n' ' ')"
    fi
    TMPFS_K=$(du_k_of "$TMP_OURS")
    DNSQ_CONF_K=$(du_k_of "$TMP_DNSQ")
    IPSET_B=$(ipset_mem_b)
    set -- $(awk '
        /^MemTotal:/     { t=$2+0 }
        /^MemFree:/      { f=$2+0 }
        /^MemAvailable:/ { a=$2+0 }
        /^Buffers:/      { b=$2+0 }
        /^Cached:/       { c=$2+0 }
        END { if (a <= 0) a = f + b + c; printf "%.0f %.0f %.0f %.0f %.0f\n", t+0, f+0, a+0, b+0, c+0 }
    ' /proc/meminfo 2>/dev/null)
    TOT_K="${1:-0}"; FREE_K="${2:-0}"; AVAIL_K="${3:-0}"; BUF_K="${4:-0}"; CACHE_K="${5:-0}"
}

# --- UNIFIED PAGE SLICE (`procs-json` / `cpu`) -----------------------------------------------
# One JSON answer for the unified «Память и процессы» screen: CPU load breakdown by kind
# (user+nice, system, irq+softirq, iowait) + per-core %, RAM summary + /tmp + ipset, and ALL
# live processes including kernel threads (pid+starttime identity, CPU delta, VmRSS, VmHWM,
# threads, nice, age, cmdline via jesc, GOMEMLIMIT for our Go daemons, owner class).
# Reuses previous RAM_SNAP when 2..60 s old (single-read into memory -> immune to concurrent
# mv; d>=2 guarantees >=1 s real wall elapsed with integer uptime_s).
procs_stat_ticks() {   # procs_stat_ticks [prefix] < stat_lines
    awk -v pfx="${1:-}" '
        {
            pid = $1
            if (pid !~ /^[0-9]+$/) next
            rest = $0
            sub(/^.*\) /, "", rest)
            n = split(rest, f, " ")
            if (n < 20) next
            printf "%s%s %s %.0f\n", pfx, pid, f[20], f[12] + f[13]
        }'
}

procs_snap_build() {   # procs_snap_build <up_s> <cpu_all_lines> <proc_stat_lines>
    printf 'T %s\n' "$1"
    if [ -n "$2" ]; then
        printf '%s\n' "$2" | sed 's/^/C /'
    fi
    if [ -n "$3" ]; then
        printf '%s\n' "$3" | procs_stat_ticks "P "
    fi
}

procs_run() {   # procs_run [json|text]
    _pr_mode="${1:-json}"
    _pr_tmp="${RAM_SNAP}.$$"
    trap 'rm -f "$_pr_tmp"' EXIT
    trap 'exit 1' INT TERM HUP PIPE

    _pr_root=""
    for _pr_d in /proc/[0-9]*; do
        [ -d "$_pr_d" ] || continue
        _pr_root="${_pr_d%/*}"
        break
    done
    [ -n "$_pr_root" ] || _pr_root="/proc"

    _pr_up1_s=$(uptime_s)
    case "$_pr_up1_s" in ''|999999999|*[!0-9]*) _pr_up1_s=0 ;; esac
    _pr_c1=$(command -v cpu_stat_sample >/dev/null 2>&1 && cpu_stat_sample all)
    _pr_s1=$(cpu_snap)

    _pr_reuse=0
    _pr_up0_s=0
    _pr_c0=""
    _pr_p0=""
    _pr_win=1
    if [ -r "$RAM_SNAP" ] && [ "$_pr_up1_s" -gt 0 ] 2>/dev/null; then
        _pr_old=$(cat "$RAM_SNAP" 2>/dev/null)
        _pr_up0_s=$(printf '%s\n' "$_pr_old" | sed -n 's/^T //p' | head -1)
        case "$_pr_up0_s" in
            ''|999999999|*[!0-9]*) _pr_up0_s=0 ;;
            *)
                _pr_el=$(awk -v a="$_pr_up0_s" -v b="$_pr_up1_s" 'BEGIN{ d=b-a; if(d>=2 && d<=60) printf "%d", d; else print 0 }')
                if [ "${_pr_el:-0}" -ge 2 ]; then
                    _pr_c0=$(printf '%s\n' "$_pr_old" | sed -n 's/^C //p')
                    _pr_p0=$(printf '%s\n' "$_pr_old" | sed -n 's/^P //p')
                    if [ -n "$_pr_c0" ]; then
                        _pr_reuse=1
                        _pr_win="$_pr_el"
                    fi
                fi ;;
        esac
    fi

    if [ "$_pr_reuse" = 0 ]; then
        _pr_up0_s="$_pr_up1_s"
        _pr_c0="$_pr_c1"
        _pr_p0=$(printf '%s\n' "$_pr_s1" | procs_stat_ticks)
        sleep 1
        _pr_up1_s=$(uptime_s)
        case "$_pr_up1_s" in ''|999999999|*[!0-9]*) _pr_up1_s=0 ;; esac
        _pr_c1=$(command -v cpu_stat_sample >/dev/null 2>&1 && cpu_stat_sample all)
        _pr_s1=$(cpu_snap)
        _pr_win=$(awk -v a="$_pr_up0_s" -v b="$_pr_up1_s" 'BEGIN{ d=b-a; if(d<1)d=1; printf "%d", d }')
    fi

    _pr_snap=$(procs_snap_build "$_pr_up1_s" "$_pr_c1" "$_pr_s1")
    if printf '%s\n' "$_pr_snap" > "$_pr_tmp" 2>/dev/null; then
        mv -f "$_pr_tmp" "$RAM_SNAP" 2>/dev/null || rm -f "$_pr_tmp"
    else
        rm -f "$_pr_tmp"
    fi

    _pr_cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)
    case "$_pr_cores" in ''|0|*[!0-9]*) _pr_cores=1 ;; esac
    _pr_mhz=0
    for _pr_cf in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
        { IFS= read -r _pr_cv < "$_pr_cf"; } 2>/dev/null || continue
        case "$_pr_cv" in ''|*[!0-9]*) continue ;; esac
        _pr_cv=$((_pr_cv / 1000))
        [ "$_pr_cv" -gt "$_pr_mhz" ] && _pr_mhz=$_pr_cv
    done
    if [ "$_pr_mhz" = 0 ]; then
        for _pr_cf in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq; do
            { IFS= read -r _pr_cv < "$_pr_cf"; } 2>/dev/null || continue
            case "$_pr_cv" in ''|*[!0-9]*) continue ;; esac
            _pr_cv=$((_pr_cv / 1000))
            [ "$_pr_cv" -gt "$_pr_mhz" ] && _pr_mhz=$_pr_cv
        done
    fi

    _pr_dt=0; _pr_busy="null"; _pr_up=0; _pr_sp=0; _pr_qp=0; _pr_wp=0; _pr_pc=""
    if [ -n "$_pr_c0" ] && [ -n "$_pr_c1" ] && command -v cpu_busy_delta >/dev/null 2>&1; then
        _pr_cd=$({
            printf '%s\n' "$_pr_c0" | sed 's/^/0 /'
            printf '%s\n' "$_pr_c1" | sed 's/^/1 /'
        } | cpu_busy_delta all)
        _pr_sum=$(printf '%s\n' "$_pr_cd" | sed -n 's/^sum //p' | head -1)
        _pr_pc=$(printf '%s\n' "$_pr_cd" | sed -n 's/^cores //p' | head -1)
        set -- $_pr_sum
        if [ -n "${2:-}" ] && [ "${1:-0}" != 0 ]; then
            _pr_dt="$1"; _pr_busy="$2"; _pr_up="${3:-0}"; _pr_sp="${4:-0}"; _pr_qp="${5:-0}"; _pr_wp="${6:-0}"
        fi
    fi

    _pr_now=0
    if command -v clock_sane >/dev/null 2>&1 && clock_sane; then
        _pr_now=$(date +%s 2>/dev/null)
        case "$_pr_now" in ''|*[!0-9]*) _pr_now=0 ;; esac
    fi

    TOT_K=0; FREE_K=0; AVAIL_K=0; BUF_K=0; CACHE_K=0; TMPFS_K=0; DNSQ_CONF_K=0; IPSET_B=0
    [ "$_pr_mode" = json ] && mem_extras

    # Single awk pass joins snap0 (pid:starttime -> ticks) with live stat + status (VmRSS/VmHWM)
    # via getline so vanished PIDs never abort awk and >2^31 ticks stay exact.
    _pr_raw=$({
        if [ -n "$_pr_p0" ]; then printf '%s\n' "$_pr_p0" | sed 's/^/0 /'; fi
        if [ -n "$_pr_s1" ]; then printf '%s\n' "$_pr_s1" | sed 's/^/1 /'; fi
    } | awk -v self_pid="$$" -v root="$_pr_root" -v up_s="$_pr_up1_s" '
        $1 == 0 && NF >= 4 {
            t0[$2 ":" $3] = $4 + 0
            next
        }
        $1 == 1 {
            sub(/^1 /, "")
            pid = $1
            if (pid == self_pid || pid !~ /^[0-9]+$/) next
            p_open = index($0, "(")
            rest = $0
            sub(/^.*\) /, "", rest)
            comm_len = length($0) - length(rest) - p_open - 2
            comm = (p_open > 0 && comm_len > 0) ? substr($0, p_open + 1, comm_len) : ""
            gsub(/[\t\r\n]/, "", comm)
            if (comm == "") next
            n = split(rest, f, " ")
            if (n < 22) next
            if (f[1] == "Z") next
            ppid = f[2] + 0
            ticks = f[12] + f[13]
            nice = f[17] + 0
            thr = f[18] + 0; if (thr < 1) thr = 1
            st = f[20]
            vsz = f[21] + 0
            key = pid ":" st
            dtp = (key in t0) ? (ticks - t0[key]) : 0
            if (dtp < 0) dtp = 0
            age = (up_s > 0) ? int(up_s - (st + 0) / 100) : -1
            if (up_s > 0 && age < 0) age = 0
            rss = 0; hwm = 0
            if (vsz > 0) {
                sf = root "/" pid "/status"
                while ((getline sl < sf) > 0) {
                    if (sl ~ /^VmHWM:/) { split(sl, a, /[ \t]+/); hwm = a[2] + 0 }
                    else if (sl ~ /^VmRSS:/) { split(sl, a, /[ \t]+/); rss = a[2] + 0 }
                    else if (sl ~ /^VmData:/) break
                }
                close(sf)
            }
            is_k = (pid == 2 || ppid == 2 || (vsz == 0 && rss == 0)) ? 1 : 0
            # A user process whose status vanished between reads has exited: drop it only when it
            # had no CPU activity in this window; positive CPU ticks stay in CPU accounting (0 RSS).
            if (!is_k && rss == 0 && dtp <= 0) next
            printf "%s\t%d\t%.0f\t%d\t%d\t%d\t%d\t%d\t%s\n", pid, is_k, dtp, rss, hwm, thr, nice, age, comm
        }')

    _pr_rows=""
    if [ -n "$_pr_raw" ]; then
        _pr_rows=$(while IFS="$(printf '\t')" read -r _pr_pid _pr_isk _pr_dtp _pr_rss _pr_hwm _pr_thr _pr_nice _pr_age _pr_nm; do
            [ -n "$_pr_pid" ] || continue
            _pr_cl=""
            _pr_go=""
            _pr_form=""
            if [ "$_pr_isk" = 1 ]; then
                _pr_own=kern
                _pr_lbl="$_pr_nm"
                case "$_pr_lbl" in
                    *[!a-zA-Z0-9_./:+@\ \(\)-]*) _pr_lbl=$(printf '%s' "$_pr_lbl" | jtxt 128) ;;
                esac
            else
                _pr_raw_cl=""
                if [ -r "$_pr_root/$_pr_pid/cmdline" ]; then
                    _pr_raw_cl=$(tr '\037\000' ' \037' 2>/dev/null < "$_pr_root/$_pr_pid/cmdline")
                fi
                proc_classify "$_pr_nm" "$_pr_raw_cl"
                _pr_cl="$_pc_cl"
                _pr_lbl="$_pc_lbl"
                if [ "$_pc_kind" = our ]; then
                    _pr_own=our
                    if command -v img_capable >/dev/null 2>&1 && img_capable "$_pc_full" &&
                       proc_program "$_pr_root/$_pr_pid" && [ "$BIN_PROC_NAME" = "$_pc_full" ]; then
                        _pr_form=$BIN_PROC_FORM
                    fi
                    case "$_pc_full" in
                        amneziawg-go|xray|hysteria|trusttunnel-client)
                            if [ -r "$_pr_root/$_pr_pid/environ" ]; then
                                _pr_go=$(tr '\0' '\n' 2>/dev/null < "$_pr_root/$_pr_pid/environ" | sed -n 's/^GOMEMLIMIT=//p' | head -1 | tr -cd '0-9A-Za-z.')
                            fi ;;
                    esac
                else
                    _pr_own=fw
                fi
                # Escape full command line via jesc (fast-path pure safe ASCII <=256 bytes without trailing space).
                while :; do
                    case "$_pr_cl" in *' ') _pr_cl=${_pr_cl% } ;; *) break ;; esac
                done
                if [ -n "$_pr_cl" ]; then
                    if [ "${#_pr_cl}" -gt 256 ]; then
                        _pr_cl=$(printf '%s' "$_pr_cl" | jesc 256)
                    else
                        case "$_pr_cl" in
                            *[!a-zA-Z0-9_./:+@=,\ -]*) _pr_cl=$(printf '%s' "$_pr_cl" | jesc 256) ;;
                        esac
                    fi
                fi
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$_pr_pid" "$_pr_lbl" "$_pr_own" "$_pr_dtp" "$_pr_rss" "$_pr_hwm" "$_pr_thr" "$_pr_nice" "$_pr_age" "$_pr_go" "$_pr_cl" "$_pr_form"
        done <<EOF
$_pr_raw
EOF
)
    fi

    printf '%s\n' "$_pr_rows" | awk -F'\t' \
        -v mode="$_pr_mode" -v now="$_pr_now" -v up_s="$_pr_up1_s" \
        -v busy="$_pr_busy" -v up="$_pr_up" -v sp="$_pr_sp" -v qp="$_pr_qp" -v wp="$_pr_wp" \
        -v dt="$_pr_dt" -v win="$_pr_win" -v cores="$_pr_cores" -v mhz="$_pr_mhz" -v pcore="$_pr_pc" \
        -v tot_k="$TOT_K" -v free_k="$FREE_K" -v avail_k="$AVAIL_K" -v buf_k="$BUF_K" -v cache_k="$CACHE_K" \
        -v tmp_k="$TMPFS_K" -v dns_k="$DNSQ_CONF_K" -v ipset_b="$IPSET_B" '
        NF >= 10 && $1 ~ /^[0-9]+$/ {
            n++
            pid[n]=$1; nm[n]=$2; own[n]=$3; cp[n]=$4+0; rk[n]=$5+0; hk[n]=$6+0
            th[n]=$7+0; ni[n]=$8+0; ag[n]=$9+0; gm[n]=$10; cm[n]=$11; form[n]=$12
            if ($3 == "our") ours_k += ($5 + 0)
            else if ($3 == "fw") fw_k += ($5 + 0)
        }
        END {
            if (mode == "text") {
                wlbl = (win + 0 <= 1) ? "за последнюю секунду" : ("за " (win + 0) " с")
                printf "=== Загрузка ЦП (%s) ===\n", wlbl
                if (busy == "null" || dt + 0 <= 0) { print "не удалось прочитать статистику ЦП"; exit }
                for (i = 1; i <= n; i++) {
                    if (cp[i] <= 0) continue
                    l = nm[i]
                    if (own[i] == "our") {
                        ours_t += cp[i]; ours_n++
                        if (!(l in our_t)) our_k[++on] = l
                        our_t[l] += cp[i]; our_c[l]++
                    } else {
                        oth_t += cp[i]; oth_n++
                        if (!(l in oth_m)) oth_k[++mn] = l
                        oth_m[l] += cp[i]; oth_c[l]++
                    }
                }
                for (i = 1; i <= on; i++) {
                    best = i
                    for (j = i + 1; j <= on; j++)
                        if (our_t[our_k[j]] > our_t[our_k[best]] || (our_t[our_k[j]] == our_t[our_k[best]] && our_k[j] < our_k[best])) best = j
                    if (best != i) { tmp = our_k[i]; our_k[i] = our_k[best]; our_k[best] = tmp }
                }
                for (i = 1; i <= mn; i++) {
                    best = i
                    for (j = i + 1; j <= mn; j++)
                        if (oth_m[oth_k[j]] > oth_m[oth_k[best]] || (oth_m[oth_k[j]] == oth_m[oth_k[best]] && oth_k[j] < oth_k[best])) best = j
                    if (best != i) { tmp = oth_k[i]; oth_k[i] = oth_k[best]; oth_k[best] = tmp }
                }
                op = (ours_t > 0) ? int(ours_t * 100 / dt + 0.5) : 0; if (op > 100) op = 100
                mp = (oth_t > 0)  ? int(oth_t * 100 / dt + 0.5)  : 0; if (mp > 100) mp = 100
                printf "всего %s%% · ядер: %d · проект: %d%% (%d) · остальное: %d%% (%d)\n\n=== Наши процессы (ЦП) ===\n", \
                    busy, cores + 0, op, ours_n + 0, mp, oth_n + 0
                for (i = 1; i <= on; i++) {
                    l = our_k[i]; p = int(our_t[l] * 100 / dt + 0.5); if (p > 100) p = 100
                    printf "%5s  %s%s\n", (p > 0 ? p "%" : "<1%"), l, (our_c[l] > 1 ? "  ×" our_c[l] : "")
                }
                print "\n=== Остальное на роутере (топ по ЦП) ==="
                lim = (mn < 15 ? mn : 15)
                for (i = 1; i <= lim; i++) {
                    l = oth_k[i]; p = int(oth_m[l] * 100 / dt + 0.5); if (p > 100) p = 100
                    printf "%5s  %s%s\n", (p > 0 ? p "%" : "<1%"), l, (oth_c[l] > 1 ? "  ×" oth_c[l] : "")
                }
                exit
            }
            printf "{\"now\":%.0f,\"up_s\":%.0f,\"cpu\":{\"busy_pct\":%s,\"user_pct\":%d,\"sys_pct\":%d,\"irq_pct\":%d,\"iowait_pct\":%d,\"dt\":%.0f,\"window_s\":%d,\"cores\":%d,\"mhz\":%d,\"per_core\":[%s]},", \
                now+0, up_s+0, busy, up+0, sp+0, qp+0, wp+0, dt+0, win+0, cores+0, mhz+0, pcore
            printf "\"mem\":{\"total_b\":%.0f,\"free_b\":%.0f,\"avail_b\":%.0f,\"buffers_b\":%.0f,\"cached_b\":%.0f,\"ours_b\":%.0f,\"fw_b\":%.0f,\"tmpfs_b\":%.0f,\"dnsmasq_conf_b\":%.0f,\"ipset_b\":%.0f},\"list\":[", \
                tot_k*1024, free_k*1024, avail_k*1024, buf_k*1024, cache_k*1024, \
                ours_k*1024, fw_k*1024, tmp_k*1024, dns_k*1024, ipset_b+0
            for (i = 1; i <= n; i++) {
                printf "%s{\"pid\":%s,\"name\":\"%s\",\"owner\":\"%s\",\"cpu_t\":%.0f,\"rss_b\":%.0f,\"hwm_b\":%.0f,\"thr\":%d,\"nice\":%d,\"age_s\":%d,\"cmd\":\"%s\"%s}", \
                    (i > 1 ? "," : ""), pid[i], nm[i], own[i], cp[i], rk[i]*1024, hk[i]*1024, th[i], ni[i], ag[i], cm[i], \
                    (gm[i] != "" ? ",\"gomem\":\"" gm[i] "\"" : "") (form[i] != "" ? ",\"form\":\"" form[i] "\"" : "")
            }
            printf "]}\n"
        }'
    return 0
}

case "${1:-}" in
    program-ram) program_ram; exit $? ;;
    procs-json) procs_run json; exit $? ;;
    cpu)        procs_run text; exit $? ;;
    stock)      stock_scan "${2:-}"; exit $? ;;
esac

mem_extras
SCAN=$(scan_procs)
OURS=$(printf '%s\n' "$SCAN" | awk -F'\t' '$2=="our"')
OTHERS=$(printf '%s\n' "$SCAN" | awk -F'\t' '$2=="other"')
sum_kb()  { awk -F'\t' '{s+=$1} END{printf "%d", s+0}'; }
count_n() { awk -F'\t' 'NF{c++} END{printf "%d", c+0}'; }

OURS_K=$(printf '%s\n' "$OURS"   | sum_kb)
OURS_N=$(printf '%s\n' "$OURS"   | count_n)
OTH_K=$(printf '%s\n' "$OTHERS"  | sum_kb)
OTH_N=$(printf '%s\n' "$OTHERS"  | count_n)

# =====================================================================================
# РЕЖИМ json — срез для панели.
# =====================================================================================
if [ "${1:-}" = json ]; then
    kb() { echo $(( ${1:-0} * 1024 )); }
    printf '{"total_b":%s,"free_b":%s,"avail_b":%s,"buffers_b":%s,"cached_b":%s,' \
        "$(kb "$TOT_K")" "$(kb "$FREE_K")" "$(kb "$AVAIL_K")" "$(kb "$BUF_K")" "$(kb "$CACHE_K")"
    printf '"ours_b":%s,"ours_n":%s,"others_b":%s,"others_n":%s,' \
        "$(kb "$OURS_K")" "$OURS_N" "$(kb "$OTH_K")" "$OTH_N"
    # tmpfs_b — наши файлы в /tmp (ОЗУ, но не RSS); dnsmasq_conf_b — та их часть, что мы скормили
    # СТОКОВОМУ dnsmasq. Он не наш процесс и остаётся в «остальном», но растёт от наших списков,
    # и без этой цифры экран сваливал бы главного едока памяти на «прошивку, не трогаем».
    printf '"tmpfs_b":%s,"dnsmasq_conf_b":%s,"ipset_b":%s,"procs":[' \
        "$(kb "$TMPFS_K")" "$(kb "$DNSQ_CONF_K")" "$IPSET_B"
    _first=1
    # Пайп сюда НЕ годился бы (цикл ушёл бы в подоболочку и `_first` не пережил бы итерацию —
    # запятые в JSON поехали бы), поэтому кормим цикл здесь-строкой.
    while IFS="$(printf '\t')" read -r _b _n _l; do
        [ -n "$_l" ] || continue
        [ "$_first" = 1 ] || printf ','
        _first=0
        printf '{"name":"%s","n":%s,"rss_b":%s}' "$_l" "$_n" "$(kb "$_b")"
    done <<EOF
$(printf '%s\n' "$OURS" | group_by_label)
EOF
    printf '],"others":['
    # Чужое — ТОП по памяти, хвост одной строкой: список из полусотни системных процессов не
    # отвечает ни на один вопрос, а «сколько там ещё» — отвечает.
    _first=1; _rest_b=0; _rest_n=0; _i=0
    while IFS="$(printf '\t')" read -r _b _n _l; do
        [ -n "$_l" ] || continue
        _i=$((_i + 1))
        if [ "$_i" -le "$TOPN" ]; then
            [ "$_first" = 1 ] || printf ','
            _first=0
            printf '{"name":"%s","n":%s,"rss_b":%s}' "$_l" "$_n" "$(kb "$_b")"
        else
            _rest_b=$((_rest_b + _b)); _rest_n=$((_rest_n + _n))
        fi
    done <<EOF
$(printf '%s\n' "$OTHERS" | group_by_label)
EOF
    printf '],"rest_b":%s,"rest_n":%s}\n' "$(kb "$_rest_b")" "$_rest_n"
    exit 0
fi

# =====================================================================================
# РЕЖИМ text — отчёт для SSH/мессенджера.
# =====================================================================================
hum() { awk -v k="${1:-0}" 'BEGIN{ if(k<1024) printf "%d КБ", k; else printf "%.1f МБ", k/1024 }'; }

echo "=== Оперативная память ==="
printf 'всего %s · доступно %s · кэш и буферы %s\n' \
    "$(hum "$TOT_K")" "$(hum "$AVAIL_K")" "$(hum $((BUF_K + CACHE_K)))"
printf 'проект: %s в %s процессах + %s файлами в /tmp + %s наборами ipset · остальное: %s в %s\n' \
    "$(hum "$OURS_K")" "$OURS_N" "$(hum "$TMPFS_K")" "$(hum $((IPSET_B / 1024)))" "$(hum "$OTH_K")" "$OTH_N"
[ "$DNSQ_CONF_K" -gt 0 ] 2>/dev/null && printf 'из них %s — конфиги, которые мы отдали dnsmasq (он в «остальном», но растёт от них)\n' \
    "$(hum "$DNSQ_CONF_K")"
echo ""
echo "=== Наши процессы (RSS) ==="
printf '%s\n' "$OURS" | group_by_label |
    awk -F'\t' '{ printf "%9.1f МБ  %s%s\n", $1/1024, $3, ($2>1 ? "  ×"$2 : "") }'
echo ""
echo "=== Остальное на роутере (топ по памяти) ==="
printf '%s\n' "$OTHERS" | group_by_label | head -15 |
    awk -F'\t' '{ printf "%9.1f МБ  %s%s\n", $1/1024, $3, ($2>1 ? "  ×"$2 : "") }'
echo ""
# Не «оценка сверху»: на BE7000 сумма строк втрое МЕНЬШЕ «занято» (замер 22.09.2026) — память ядра и драйверов ничья.
echo "NB: сумма RSS с системным «занято» не сходится в обе стороны: общие страницы засчитаны КАЖДОМУ процессу, а память ядра и драйверов не принадлежит ни одному."
