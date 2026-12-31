/* ui-warp.js — screen «WARP от Cloudflare» (`cn-warp`). Owned by mod-warp.
   Loaded by uiLoad() of panel.js; the bridge `E`, `code` and the rule about live values — see the header of ui-tasks.js.
   Leaving the screen forgets the one-time device config: the shell reaches `wpDevForget` through uiCall(). */
document.currentScript.ui={code:'100243', open:function(E){
  var askConfirm=E.askConfirm, b64toUtf8=E.b64toUtf8, b64utf8=E.b64utf8, cfgDisp=E.cfgDisp, cfgRev=E.cfgRev, cfgRevisionMissing=E.cfgRevisionMissing,
      cfgRiders=E.cfgRiders, checkRev=E.checkRev, chkGet=E.chkGet, coloHtml=E.coloHtml, copyToClip=E.copyToClip, downloadText=E.downloadText,
      esc=E.esc, fetchJson=E.fetchJson, fmtAge=E.fmtAge, focusMark=E.focusMark, focusOwn=E.focusOwn, isWarp=E.isWarp, load=E.load, loading=E.loading,
      logLine=E.logLine, moduleScreen=E.moduleScreen, navIfShown=E.navIfShown, navShows=E.navShows, navSplit=E.navSplit, noteBox=E.noteBox,
      nwDraftDrop=E.nwDraftDrop, nwDraftGet=E.nwDraftGet, nwDraftSet=E.nwDraftSet, nwDraftWire=E.nwDraftWire, nwFocusBack=E.nwFocusBack, oops=E.oops,
      openModal=E.openModal, ovcInvalidate=E.ovcInvalidate, postAction=E.postAction, RE_CFG_NAME=E.RE_CFG_NAME,
      refreshEnabledSlots=E.refreshEnabledSlots, ridersHtml=E.ridersHtml, riOpened=E.riOpened, riReopen=E.riReopen, rpBadResp=E.rpBadResp,
      screenAlive=E.screenAlive, selVal=E.selVal, showToast=E.showToast, slotNmHtml=E.slotNmHtml, srvCheck=E.srvCheck, srvListTake=E.srvListTake,
      srvRoadOk=E.srvRoadOk, subPost=E.subPost, vsConfHtml=E.vsConfHtml, wireCacts=E.wireCacts, wpJobId=E.wpJobId;
  // ==== «WARP ОТ CLOUDFLARE» (warp.sh) ======================================================================================
  // Роутер регистрируется у Cloudflare САМ: ключ создаётся на роутере и не уходит с него, аккаунт — свой у каждого роутера (конфиг из
  // бота или от знакомого — общий ключ: сервер держит одну сессию на ключ и мечется между устройствами, связь рвётся у всех). Получение
  // идёт фоном у владельца (регистрация, порт по пробе, конфиг, выход, дорога) — экран опрашивает `warp_status` и говорит его словами,
  // отказ — словами роутера. Аргумент адреса — конфиг, который сразу поедет через WARP (дверь с экрана заблокированного сервера).
  // Опрос получения принадлежит УЗЛУ своего экрана (`_wpBody`): новый показ забирает его себе, прежняя цепочка видит чужой узел и
  // кончается сама. Глобальный флаг «опрос идёт» оставлял быстро вернувшийся экран с запертой кнопкой и без опроса (ревью с.118).
  var _wpBody=null;
  // SEVERAL WARPs AND WHAT IS KNOWN ABOUT EACH (user's decisions 10.10.2026). The screen is «Получить» + a card per WARP config +
  // «WARP для другого устройства». A card's lines are the router's record of that config's registration (`warp_info`: where it came
  // from, when, the server and the port, which ports did not pass at the pick, Cloudflare's point, the masking). Nothing is
  // guessed — a config WITHOUT a record is not called «uploaded» (one obtained before the record existed has none either) — and
  // nothing is computed but an age from two clock readings the router gave. Its actions — pick the port again, get anew, the masking —
  // run at the owner in the background like the getting itself; ONE job at a time (the router's rule), so one status line and one
  // poll for all of them. A config that is the main channel's server now is not worked on (the router refuses) — said before the click.
  var WP_MASK={gen:'собрана роутером', old:'собрана роутером прежней версии — её заменит «Подобрать порт заново»', custom:'ваша', other:'есть в конфиге'};
  // `known` — the router answered about the records at all (`warp_info`): with no answer a card says so instead of «no record» —
  // «router didn't answer» is not a fact about the config, and «Вернуть собранную роутером» was offered on it (review s.121).
  // Every button carries `data-wpk` (action:config) — the redraw returns the focus by it (FOCUS_ATTRS): the cards repeat each
  // other's actions, and the action's name alone would send the focus to the first card.
  // `bin` — the AmneziaWG program is there: without it every work of the card is a refusal of the router («нужен AmneziaWG» is
  // said by the «Получить» card), so its buttons are locked like «Получить» itself (review s.123, round 3).
  // `slk===false` — the exits' registry did not arrive with THIS showing (the request failed): «no exit on it», «a road for
  // nobody» and the offer to create an exit would be the silence of the router told as a fact (review s.123, round 4).
  function warpSubnetField(key, pools, job, pool){
    var selected=nwDraftGet(key+(job||''),pool||'');
    pools=Array.isArray(pools) ? pools : [];
    if(!pools.length && !selected) return '';
    return '<label class="dsfld"><span>Подсеть WARP</span><select class="inp" id="'+esc(key)+'" data-nwd="'+esc(key+(job||''))+'"><option value="">Авто</option>'
      +(selected && pools.indexOf(selected)<0 ? '<option selected value="'+esc(selected)+'">'+esc(selected)+'.0/24</option>' : '')
      +pools.map(function(p){ return '<option value="'+esc(p)+'"'+(selected===p?' selected':'')+'>'+esc(p)+'.0/24</option>'; }).join('')+'</select></label>';
  }
  function wpAddress(it){
    var epa=String(it.ep||''), eps=(it.port ? ((epa.indexOf(':')>=0 ? '['+epa+']' : epa)+':'+it.port) : epa);
    return '<span class="mono sens">'+esc(eps)+'</span>';
  }
  function wpList(names, items, selected, run){
    var peak=0;
    names.forEach(function(n){ peak=Math.max(peak, +(items[n]||{}).rate||0); });
    return '<div class="card '+(names.length<7?'wfull':'w2 r2 eq')+'" id="wp-list"><div class="whead"><div class="wt"><span>Ваши серверы WARP</span> · '+names.length+'</div>'
      + '<span class="sub-cnt">Выберите сервер для повторной проверки</span></div>'
      + '<div class="tbl"><table><thead><tr><th>Сервер</th><th class="wp-wide">Адрес</th><th>Скорость</th><th class="wp-wide">Дата замера</th><th></th></tr></thead><tbody>'
      + names.map(function(n){
        var it=items[n], on=n===selected, rate=it && it.rate, nq=esc(n);
        return '<tr'+(on?' class="on"':'')+'><td><button class="ilink sens" translate="no" data-cact="srv:awg/'+nq+'">'+esc(cfgDisp('awg',n))+'</button>'
          + (it && it.colo?'<div class="tiny">'+coloHtml(it.colo)+'</div>':'')+'</td><td class="wp-wide">'+(it?wpAddress(it):'—')+'</td>'
          + '<td>'+(rate?'<b>'+E.warpMbps(rate)+' <span>Мбит/с</span></b>'+E.updBar(100*rate/peak)+'<span class="tiny wp-narrow">'+E.impFmtTime(it.pat)+'</span>':'—')+'</td>'
          + '<td class="wp-wide">'+(rate?E.impFmtTime(it.pat):'—')+'</td><td><button class="act" data-wp="choose" data-wpk="choose:'+nq+'" data-name="'+nq+'"'
          + (run || on?' disabled':'')+'>'+(on?'Выбран':'Подобрать')+'</button></td></tr>';
      }).join('')+'</tbody></table></div></div>';
  }
  var wpMoscow='В Москве (DME) WARP может не пропускать трафик к вашему серверу, даже если проверка скорости прошла.';
  function wpMessage(st){
    return String(st.msg||'').replace(/\(([0-9.]+) против ([0-9.]+) Мбит\/с\)/, function(_, a, b){
      return '('+E.warpMbps(a)+' против '+E.warpMbps(b)+' Мбит/с)';
    });
  }
  function wpResults(st, inf){
    var saving=st.phase==='saving', unknown=st.phase==='unknown';
    // Older routers appended the exit failure to the success message.
    var message=wpMessage(st).split(/; (?=выход №(?:[2-9]|1[0-3]) не поднялся)/).map(function(s){ return '<span>'+esc(s)+'</span>'; }).join(' · ');
    var rows=st.rows, checked=st.checked==null?rows.length:st.checked, run=st.state==='running', err=st.state==='error';
    var speed=st.speed && !st.unconfirmed;
    function reading(r){ return +r.rate||+r.first||+r.second||0; }
    var winner=err?null:rows[st.winner], best=0;
    rows.forEach(function(r){ if(r.passed || r.rate) best=Math.max(best, reading(r)); });
    var progress=st.round==='repeat'?70+30*(st.finished||0)/Math.max(1,st.repeats||0)
      :(st.round==='measure'?70:100)*checked/st.total;
    if(!run && speed) rows=rows.slice().sort(function(a,b){
      return (b===winner)-(a===winner) || (+b.rate||0)-(+a.rate||0) || reading(b)-reading(a);
    });
    var head='<div class="whead"><div class="wt"><span>Проверка адресов</span> · <span class="sens" translate="no">'+esc(st.name)+'</span></div>'
      + (run?'<span class="chip acc">'+(saving?'Сохранение результата':'Идёт проверка')+'</span>'+(st.job && !saving && !st.saved?'<button class="act" data-wp="cancel" data-job="'+esc(st.job)+'">Остановить</button>':''):'<button class="act" data-wp="list" data-wpk="list:">К списку серверов</button>')+'</div>'
      + (run && st.total?E.updBar(progress):'')
      + '<div class="cline '+(err?'wr':'lead')+'" role="status"><b>'+message+'</b>'+(!err && (st.colo||st.city)?' · '+coloHtml(st.colo||st.city):'')+(run && !saving && st.next?' · <span class="mono sens">'+esc(st.next)+'</span>':'')+'</div>'
      + (!run && st.speed && st.total?'<div class="cline"><span>Проверено</span> '+checked+' / '+st.total+'</div>':'')
      + (st.note?'<div class="cline">'+esc(st.note)+'</div>':'')
      + (st.single?'<div class="cline">'+(st.city?'Подошёл только один адрес':'Ответил только один адрес')+'</div>':'')
      + (run?'<div class="stats"><div class="s"><div class="l">Проверено</div><div class="v">'+checked+' / '+st.total+'</div></div>'
        + '<div class="s"><div class="l">Подходят</div><div class="v">'+rows.filter(function(r){ return r.rate || r.passed; }).length+'</div></div>'
        + (speed?'<div class="s"><div class="l">Пока быстрее всех</div><div class="v">'+(best?E.warpMbps(best)+' <span>Мбит/с</span>':'—')+'</div></div>':'')+'</div>':'')
      + (unknown?'<div class="cline wr">Результат сохранения неизвестен. Проверьте адрес в списке серверов.</div>':'')
      + (st.rider && st.colo==='DME'?'<div class="cline wr">'+wpMoscow+'</div>':'')
      + (err && !unknown && !st.saved?'<div class="cline wr"><span>'+(st.op==='get'?'Сервер не создан.':'Прежний адрес сохранён.')+'</span>'+(rows.length?' <span>Попробуйте ещё раз или выберите другой город.</span>':'')+'</div>':'');
    if(!rows.length && !(run && st.plan && st.plan.length)) return head;
    return head+'<div class="tbl"><table><thead><tr><th>Адрес</th><th class="wp-wide">Город</th>'
      + (speed?'<th class="wp-wide">Скорость</th>':'')+'<th>Результат</th></tr></thead><tbody>'
      + rows.map(function(r){
        var chosen=r===winner, city=r.colo?coloHtml(r.colo):'—', mbps=speed?reading(r):0, rate=speed?+r.rate:0;
        var val=mbps?E.speedSourceView(r.speed_source,E.warpMbps(mbps)+' <span style="white-space:nowrap">Мбит/с</span>'):'—';
        return '<tr'+(chosen?' class="on"':'')+'><td>'+wpAddress(r)+(chosen?' <span class="chip acc">Выбран</span>':r.current?' <span class="chip">Исходный</span>':'')
          + '<div class="tiny wp-narrow">'+city+'</div></td><td class="wp-wide">'+city+'</td>'
          + (speed?'<td class="wp-wide">'+(rate?E.warpMbps(r.first)+' / '+E.warpMbps(r.second)+' <span>Мбит/с</span>'
            :val)+'</td>':'')
          + '<td>'+(rate?E.speedSourceView(r.speed_source,'<b>'+E.warpMbps(rate)+' <span>Мбит/с</span></b>')+E.updBar(100*rate/best)
            :(mbps?'<div class="wp-narrow">'+val+'</div>':'')+'<span class="tiny">'+esc(r.reason || (mbps?'Один замер':r.passed?'Отвечает':'—'))+'</span>')
          + '</td></tr>';
      }).join('')
      // The addresses still to come are listed from the start, so the table keeps its height and shows how far the check is.
      + (run || st.speed ? (st.plan||[]).slice(rows.length).map(function(r,i){
          return '<tr class="wp-wait"><td>'+wpAddress(r)+'</td><td class="wp-wide">—</td>'+(speed?'<td class="wp-wide">—</td>':'')
            + '<td><span class="tiny">'+(!run?'Не успели':st.round?r.ep===st.next?'Проверяем…':'Ждёт':i?'Ждёт':'Проверяем…')+'</span></td></tr>';
        }).join('') : '')
      + '</tbody></table></div>'
      + E.speedSourceView(rows.map(function(r){ return r.speed_source; }).join(','))
      + (!run && speed && best?wpScore(inf):'');
  }
  function wpScore(inf){
    return '<div class="cline"><span>Если замер повторили, для сравнения берём меньшую скорость.</span>'
      +(inf.streams?' <span>Потоков в каждом замере: '+esc(inf.streams)+'</span>':'')+'</div>';
  }
  function wpCost(inf, pool){
    var limits=inf.speed, latest=null;
    if(!limits) return 'Роутер измерит скорость каждого ответившего адреса.';
    (inf.items||[]).forEach(function(it){
      if(it && +it.rate>0 && (!latest || (+it.pat||0)>(+latest.pat||0))) latest=it;
    });
    var rate=latest ? Math.ceil(+latest.rate) : 0;
    var perTry=rate ? Math.min(limits.maxMB, rate*limits.seconds/8) : limits.maxMB;
    var attempts=pool && limits.subnetAttempts ? limits.subnetAttempts : limits.attempts;
    var gb=String(Math.ceil(perTry*attempts/100)/10).replace('.', ',');
    return 'Оценка пробного трафика: '+gb+' ГБ '+(rate ? 'при '+rate+' Мбит/с по последнему замеру.' : 'на быстром канале.')
      +' Фактический расход может быть выше.';
  }
  function wpOptions(inf, key, speed, city, job, pool){
    return '<div class="fauto wp-fields"><label class="dsfld"><span>Как подобрать адрес</span><select class="inp" id="wp-mode" data-nwd="wp-mode'+esc(job)+'">'
      + '<option value="speed">Самый быстрый</option><option value="quick"'+(speed?'':' selected')+'>Первый рабочий</option></select></label>'
      + '<label class="dsfld"><span>Желаемый город</span><select class="inp" id="wp-city" data-nwd="wp-city'+esc(job)+'"><option value="">Любой город</option>'
      + (inf.cities||[]).map(function(c){ return '<option value="'+esc(c)+'"'+(city===c?' selected':'')+'>'+esc(E.COLO_CITY[c]||c)+'</option>'; }).join('')
      + '</select></label></div>'
      + '<div class="cline"><span>Город выбирает Cloudflare по маршруту вашего провайдера. Обычно доступны один-два ближайших.</span> <span>Страна адреса останется той, из которой вы подключаетесь.</span></div>'
      + '<div class="cline" id="wp-cost"'+(speed?'':' hidden')+'>'+esc(wpCost(inf,nwDraftGet(key+job,pool)))+'</div>'
      + '<details data-more="wp-range-'+esc(key)+'"><summary class="act mut">Ограничить подсеть</summary>'+warpSubnetField(key,inf.pools,job,pool)+'</details>';
  }
  function warpCardHtml(name, it, x, st, main, now, known, bin, slk, options, wide, legacy){
    var rd=cfgRiders(name), run=(st.state==='running'), own=!!(it && it.own), dis=(run || main || bin===false) ? ' disabled' : '', nq=esc(name);
    var noSl='роутер не ответил о выходах — обновите экран';
    function kv(k, v, btn){ return '<div class="kv"><div class="grow"><div class="k">'+k+'</div><div class="v">'+v+'</div></div>'+(btn||'')+'</div>'; }
    function ago(t){ return (now>0 && t>0 && now>=t) ? esc(fmtAge(now-t)) : ''; }
    function wb(cls, act, label, off){ return '<button type="button" class="'+cls+'" data-wp="'+act+'" data-name="'+nq+'" data-wpk="'+act+':'+nq+'"'+(off||'')+'>'+label+'</button>'; }
    // `.wt-long`: the name is the person's text — a long unbroken one ran past the card's edge at 320 px (the same shape as the
    // schedule's title, measured there).
    var h=legacy ? '<div class="card r2 wp-cfg" data-wpn="'+nq+'"><div class="wt"><span class="wt-long"><span>Конфиг</span>&nbsp;«<span class="sens" translate="no">'+esc(cfgDisp('awg', name))+'</span>»</span></div>'
      : '<div class="card wp-cfg'+(wide?' w2 eq':'')+'" data-wpn="'+nq+'"><div class="wt"><span>Подобрать заново</span> · <span class="wt-long sens" translate="no">'+esc(cfgDisp('awg',name))+'</span></div>'
      + (it?'<div class="ct">'+coloHtml(it.colo)+'<span class="grow"></span><span class="sub">'+wpAddress(it)+'</span></div>'
        + '<div class="cline lead">'+(it.rate?E.warpRate(it):'Скорость ещё не измеряли')+'</div>':'')
      + options
      + (x?'<div class="cline"><span>Если адрес изменится, выход ненадолго отключится.</span> <button class="ilink" data-cact="exit:'+x.id+'"><span>Выход</span> №'+x.id+'</button></div>':'')
      + '<div class="acts">'+wb('btn pri','repick','Подобрать адрес',dis)+wb('btn gh','new','Новый WARP',run?' disabled':'')+'</div>'
      + '<div class="cline lead" id="wp-st" aria-live="polite"></div>'
      + '<details data-more="wp-info-'+nq+'"><summary class="act">Настройки сервера</summary>';
    h+=kv('Откуда', !known ? '<span>роутер не ответил о записях — обновите экран</span>'
                   : (own ? '<span>получен этим роутером</span>'+(ago(it.at) ? ' · <span>'+ago(it.at)+'</span>' : '') : '<span>записи о получении нет: загружен вами или получен до этой версии панели</span>'),
           '<button type="button" class="act" data-cact="srv:awg/'+nq+'">Открыть</button>')
      + (x ? kv('Выход', '№'+x.id+' «'+slotNmHtml(x)+'»'+(x.enabled ? '' : ' — <span>выключен</span>'), '<button type="button" class="act" data-cact="exit:'+x.id+'">Открыть</button>')
           : slk===false ? kv('Выход', noSl)
           : kv('Выход', 'выхода на нём нет', wb('act', 'mkexit', 'Создать выход', dis)))
      + kv('Дорога для', rd.length ? ridersHtml(rd) : (slk===false ? noSl : 'никого'));
    if(it){
      h+=kv('Сервер Cloudflare', wpAddress(it)+(ago(it.pat) ? ' · <span>порт подобран</span> <span>'+ago(it.pat)+'</span>' : ''));
      // What the pick saw: the ports that did NOT pass before the one that did. Ports after it were not asked — no claim about them.
      if(legacy){
        if(it.pat>0) h+=kv('Провайдер режет', it.cut ? '<span>на выбранном сервере с этой маскировкой при подборе не прошли порты</span> <span class="mono">'+esc(String(it.cut).split(',').join(', '))+'</span>' : 'на выбранном сервере с этой маскировкой первый же проверенный порт прошёл');
        if(it.colo) h+=kv('Точка Cloudflare при подборе', coloHtml(it.colo));
      } else if(it.cut) h+=kv('Порты без ответа', '<span class="mono">'+esc(String(it.cut).split(',').join(', '))+'</span>');
      h+=kv('Маскировка первого пакета', (it.i1==='none') ? '<span class="wr">нет — провайдер может оборвать поток после рукопожатия</span>' : (WP_MASK[it.i1]||WP_MASK.other));
    }
    var plusState={free:'Бесплатный WARP',plus:'WARP+ без лимита',limited:'WARP+ с лимитом'};
    h+=kv('Лицензия WARP+', '<span>'+(plusState[it && it.plus] || 'Статус лицензии неизвестен')+'</span>'
      +(own?'<form data-wp-plus="'+nq+'"><input class="inp mono" type="password" autocomplete="off" autocapitalize="off" spellcheck="false" aria-label="Лицензия WARP+"'
        +(run || bin===false?' disabled':'')+'><div class="acts"><button class="act" type="submit" data-wp="plus" data-wpk="plus:'+nq+'"'
        +(run || bin===false?' disabled':'')+'>Применить</button><button class="act" type="button" data-plus-cancel style="display:none">Остановить</button></div></form>'
        :'<div class="cline">Для лицензии нужна регистрация, полученная этим роутером.</div>')
      +'<div class="cline">Лицензия снимает ограничения бесплатного аккаунта. Скорость в вашей сети может остаться прежней.</div>');
    // The masking of a config whose record is unknown is unknown too: no «вернуть собранную роутером» on a guess.
    var gen=!!(it && it.i1==='gen');
    if(legacy){
      h+='<details style="margin-top:13px" data-more="wp-repick-'+nq+'"><summary class="btn gh" data-wpk="repick-open:'+nq+'">Подобрать порт заново</summary>'
        +warpSubnetField('wp-pool-'+name,options)+'<div class="acts">'+wb('btn pri', 'repick', 'Проверить адреса', dis)+'</div></details>' + '<div class="cline lead" data-wpst="'+nq+'"></div>';
    }
    h+='<div class="acts">'+wb('btn gh', 'reget', 'Получить заново', dis)+'</div>'
      // `data-more` — the open state survives the redraw (riOpened/riReopen): a refusal redraws the screen, and the field the
      // person was typing in used to fold away.
      // The title carries a focus mark of its own (`data-wpk`): an unmarked node loses the focus to BODY at every redraw.
      + '<details class="wp-mask" data-more="wpm-'+nq+'"><summary class="act mut" data-wpk="sum:'+nq+'">Своя маскировка</summary>'
      +   '<textarea class="inp mono" rows="3" spellcheck="false" autocomplete="off" autocapitalize="off" aria-label="Своя маскировка первого пакета" placeholder="&lt;b 0x…&gt;&lt;r 16&gt;" data-wpm="'+nq+'" data-nwd="wpm-'+nq+'">'+esc(nwDraftGet('wpm-'+name, ''))+'</textarea>'
      +   '<div class="acts">'+wb('btn gh', 'mask', 'Проверить и сохранить', dis)
      +   ((gen || !known) ? '' : wb('btn gh', 'maskgen', (it && it.i1==='none') ? 'Добавить собранную роутером' : (it && it.i1==='old') ? 'Обновить маскировку роутера' : 'Вернуть собранную роутером', dis))+'</div>'
      +   '<div class="cline"><span>Только теги AmneziaWG:</span> <span class="mono kw" translate="no">&lt;b 0x…&gt; &lt;r N&gt; &lt;rc N&gt; &lt;rd N&gt; &lt;c&gt; &lt;t&gt;</span> <span>— байты, случайные байты, буквы, цифры, счётчик и время. Переносы строк и пробелы между тегами роутер уберёт сам. Сначала он спросит WARP с этой маскировкой и запишет её, только если он ответил.</span></div></details>'
      + (legacy?'':'</details>')
      + (main ? '<div class="cline">Этот конфиг выбран сервером AmneziaWG для основного канала: порт, ключ и маскировку меняют, а выход на нём создают, когда там выбран другой сервер.</div>' : '');
    return h+'</div>';
  }
  // The other device's config — in THIS tab's memory only, for ONE VISIT of the screen: the redraw after an action keeps it,
  // leaving the screen (a door, a link, Back/Forward, a section) does not — the card says «уйдёте с экрана — понадобится получить
  // новый». The router has forgotten it by then (`warp_dev_take` hands it out once).
  var _wpDev=null;
  // …and the address of Cloudflare's server in that config AS THE ROUTER READ IT (`ep` of warp_dev_take; '' — it named none): at
  // home such a device's tunnel is marked into the router's own tunnel like any packet to that address (the phone's live flow,
  // 13.10.2026: its WARP left through awg0 — WARP inside the main channel, MTU too small for it), so the card offers the ordinary
  // «мимо VPN» rule for THIS address. The panel reads nothing out of the config's text itself. Lives and dies with `_wpDev`.
  var _wpDevEp='';
  // THE VISIT'S END FORGETS IT AT ONCE (`screenStop` — nav's own «the screen is left»): the tab's copy and what the left screen
  // still holds. It used to wait for the next opening of this screen: a move to a section only hid `#modal-body`, with the QR and
  // the text of the private key still in it (review s.122).
  function wpDevForget(){
    _wpDev=null; _wpDevEp='';
    var dc=document.getElementById('wp-devconf'); if(dc && dc.parentNode) dc.parentNode.removeChild(dc);
  }
  // …and WHOSE the job is that this tab polls — by the job's IDENTITY: the tab makes an id, sends it with the start, and the router
  // writes it into every status line of that job (`job` of warp_status). Only the tab whose id a finished «для устройства» job
  // carries takes the config by itself. A bare «this tab started a job» mark outlived its job: the tab left the screen, its job
  // ended, it came back while ANOTHER tab's device job ran — and took that tab's config; the starter got «уже забран» (review
  // s.122). Everybody else gets the button below, by the router's word that a config waits (`dev` of warp_status).
  var _wpOwn='';
  // The text of «Своя маскировка» as this tab SENT it with its job (the field's text at the click; null — the job sent none; set
  // with `_wpOwn` at every accepted start): the draft is dropped only when this tab's job saved it and the field still holds it.
  // Text typed while the check ran, and a text typed before «Вернуть собранную роутером», are saved by nobody — the draft of any
  // finished masking job used to take them along (review s.122).
  var _wpSent=null;
  // What a redraw gives back — which «Своя маскировка» were open — read from the DRAWN screen before the show replaces it and kept
  // for the visit that screen was drawn in (`_wpOpnG`; the draw stamps nav's _navGen on its node — the address may have moved by
  // the time the next show reads it): a second redraw that finds the first still loading used to fold the field.
  var _wpOpn={}, _wpOpnG=-1;
  // THE BUTTON A WORK WAS STARTED FROM GETS THE FOCUS BACK WHEN THE WORK ENDS. The buttons are locked before the request, and a
  // browser takes the focus off a button the moment it is locked — the mark read at the redraw found BODY, and after every WARP
  // work the keyboard started from the top of the page (review s.123, round 3; the same rake as `busyFocusSave`). The mark is
  // the CLICKED BUTTON's own (`wpFocKeep`, with the nodes to try when that button is no longer there), not «where the focus is
  // at the click»: a browser that does not focus a clicked button left no mark or erased the running work's one, and a mark read
  // after the lock named whatever the person had moved to (round 4). Every click that starts something overwrites it — the last
  // one is where the person was; a start that did not happen gives the previous mark back. It is handed to the shared «where the
  // focus goes after an action» (`_nwFocus` / nwFocusBack) by the first redraw that finds NO work running — a redraw in the middle
  // of a work has every button locked and would spend the mark on nothing — and ONLY when the person's focus is nowhere (BODY, a
  // locked node) or still on that very button: a focus that stands elsewhere (the header, a field, a «Своя маскировка» title) is
  // theirs, and the mark is dropped (round 4: the focus was pulled back onto «Получить», and the next Space registered once more).
  var _wpFoc=null;
  function wpFocKeep(b, alts){
    var k=b && b.getAttribute && b.getAttribute('data-wpk');
    _wpFoc=b ? {s:[b.id ? '#'+b.id : '[data-wpk="'+selVal(k||'')+'"]'].concat(alts||[], ['#wp-get']), g:E._navGen} : null;
  }
  // THE END OF A WORK THIS TAB STARTED IS HANDLED ONCE, BY WHOEVER SEES IT FIRST (`_wpEnd` — the id of the job whose end was
  // handled): the poll, or a redraw that came at the very moment the job ended — its status is already «done», no poll starts,
  // and the end used to pass in silence: no word, no fresh data, no check of the rider, the saved masking still a draft, an own
  // device config left «ждёт на роутере» (review s.123, round 3).
  var _wpEnd='';
  // The visit (`_navGen`) this tab's job was started in: what its end does to the SCREEN (the pick of «Сразу подключить») is done
  // only there — replayed in a later visit, it emptied the pick that visit's own address had just made (review s.123, round 4).
  var _wpOwnG=-1;
  // The focus as read by a redraw that ended in a replayed end — for the redraw that follows it (openWarp).
  var _wpHeld=null;
  // `home` — what the router said about the «мимо VPN» rule for the shown config's server (openWarp asks at every show):
  // 'tun' — no rule, 'direct' — the rule is there, 'unk' — the router did not answer, '' — no address to ask about.
  function warpDevHtml(st, bin, txtOpen, home){
    var run=(st.state==='running');
    var h='<div class="card'+(_wpDev ? ' r2' : ' eq')+'" id="wp-dev"><div class="wt">WARP для другого устройства</div>'
      + '<div class="cline" style="margin-top:0">Роутер получит отдельный ключ для телефона или ноутбука. Сохраните файл или отсканируйте QR-код сразу. Роутер покажет их только один раз.</div>'
      // THE TRUTH ABOUT HOME, before the click: the port is picked «из вашей сети», but in this network the tunnel of such a
      // device does not go out by that path at all unless a rule sends it there.
      + '<div class="cline">Дома WARP может работать медленнее из-за VPN на роутере. После получения ключа вы сможете настроить прямое подключение.</div>';
    if(_wpDev){
      var epH='<span class="mono sens" translate="no">'+esc(_wpDevEp)+'</span>';
      var wdo={};
      h+='<div class="sens" id="wp-devconf">'+vsConfHtml(_wpDev, txtOpen===true, wdo)+'</div>'
        + '<div style="margin-top:11px">'+noteBox('<b>Конфиг показан один раз.</b> Сохраните его сейчас: уйдёте с экрана или скроете — понадобится получить новый. Один конфиг — одно устройство: на двух связь рвётся у обоих.', 'warn')+'</div>'
        + '<div class="cline">'+(wdo.drew==='ser' ? 'На устройстве — приложение AmneziaVPN: «+» → «QR-код» (код идёт серией кадров) или импорт файла; приложению AmneziaWG — файл. Обычный WireGuard строк маскировки не понимает.'
                                               : 'На устройстве — приложение AmneziaWG или AmneziaVPN: «+» → «Сканировать QR-код» или импорт файла. Обычный WireGuard строк маскировки не понимает.')+'</div>'
        // HOME: an ordinary rule, made by the same action as on «Маршрутизация», seen and removed there. Locked while a WARP
        // work runs: the rule flushes every established connection, and a pick's probe would read its lost handshake as «cut».
        // THE LINE LEADS WITH WHAT THE ROUTER SAID — the store has a line for this address or has none. Where the packets go
        // without one is the lists' to decide («обычно» — the router's own exit on the same address, a wider subnet of the
        // person's, the VPN switched off already send it straight; review s.130): told as what usually follows, not as a fact.
        + (home==='tun' ? '<div class="cline" id="wp-devhome"><span>Правила «мимо VPN» для адреса его сервера</span> '+epH+' <span>нет: дома этот WARP пойдёт так, как решают списки роутера, — обычно через его туннель. Кнопка создаст правило: оно появится в «Маршрутизации», снять его можно там же. Когда правило создаётся, все соединения в сети один раз переподключаются.</span></div>'
          : home==='direct' ? '<div class="cline" id="wp-devhome"><span>Правило «мимо VPN» для адреса его сервера</span> '+epH+' <span>есть — из дома этот WARP идёт напрямую; сильнее этого правила только правила по портам и правила устройств. Снять его можно в</span> <span class="nbr"><button type="button" class="ilink" data-cact="routes">«Маршрутизации»</button><span>.</span></span></div>'
          // The router's silence gets a question asked again FROM THIS SCREEN: «обновите экран» was an advice to end the visit
          // — a reload or a walk away and back forgets the one-time config, and the button could never appear for it (review s.130).
          : home==='unk' ? '<div class="cline" id="wp-devhome"><span>Роутер не ответил, есть ли правило «мимо VPN» для адреса</span> '+epH+'<span>.</span></div>' : '')
        + '<div class="acts">'+(home==='tun' ? '<button type="button" class="btn" data-wp="devdirect" data-wpk="devdirect:"'+(run ? ' disabled' : '')+'>Пускать из дома напрямую</button>'
                              : home==='unk' ? '<button type="button" class="btn" data-wp="devask" data-wpk="devask:">Проверить ещё раз</button>' : '')
        + '<button type="button" class="btn gh" data-wp="devhide" data-wpk="devhide:">Скрыть</button></div>';
    }
    // A config WAITS at the router (the job ended while this screen was closed, or another tab started it): the router keeps it
    // ten minutes, shows it once — a button, not an automatic take: two tabs would race for the one copy.
    else if(st.dev===true && !run){
      h+=noteBox('<b>Конфиг для устройства готов и ждёт на роутере.</b> Роутер держит его 10 минут и отдаёт один раз — тому, кто нажмёт первым.', 'info')
        + '<div class="acts"><button type="button" class="btn pri" data-wp="devtake" data-wpk="devtake:">Показать конфиг</button>'
        + '<button type="button" class="btn gh" data-wp="device" data-wpk="device:"'+(!bin ? ' disabled' : '')+'>Получить другой</button></div>';
    }
    else h+='<div class="acts"><button type="button" class="btn" data-wp="device" data-wpk="device:"'+((run || !bin) ? ' disabled' : '')+'>Получить для устройства</button></div>'
          + '<div class="cline lead" data-wpst="@device"></div>';
    return h+'</div>';
  }
  // THE JOB'S LINE. One job at a time ⇒ one text, drawn where the job works: the «Получить» card (`#wp-st` — always, the screen's
  // own live region) and the card of the config or of the device it is about. `running` — the router's step; `error` — its last
  // word, kept until the next job. Written only when the text changed: the poll comes every 1.5 s, and a live region rewritten
  // with the same words is read out again each time.
  function wpStHtml(st){
    if(st.state==='done' && st.ep && st.port) return '<span class="sens">'+esc(wpMessage(st))+'</span> · <span class="mono sens">'+esc(st.ep)+':'+esc(st.port)+'</span>'+(st.colo ? ' · '+coloHtml(st.colo) : '');
    if(st.state!=='running' && st.state!=='error') return '';
    return (st.name ? '«<span class="sens" translate="no">'+esc(cfgDisp('awg', st.name))+'</span>»: ' : '')+'<span>'+esc(wpMessage(st)||(st.state==='running' ? 'работаю…' : ''))+'</span>';
  }
  function wpStLine(body, st){
    var h=wpStHtml(st), key=(st.op==='device') ? '@device' : String(st.name||'');
    function put(el, s){ if(el && el._h!==s){ el._h=s; el.innerHTML=s; } }
    var results=body.querySelector('#wp-results');
    put(body.querySelector('#wp-st'), st.rows && results?'':h);
    if(st.rows && results) put(results,wpResults(st,body._wpInfo));
    Array.prototype.forEach.call(body.querySelectorAll('[data-wpst]'), function(el){ put(el, (key && el.getAttribute('data-wpst')===key) ? h : ''); });
  }
  // One choice per visit. A failed AWG probe can advise but never select MASQUE.
  function wpPurpose(use,mq){
    var attr=mq?'data-mq-use':'data-use';
    return '<div class="wp-purpose"><div class="segbar" id="wp-use">'
      +'<span class="seg'+(use==='main'?' on':'')+'" '+attr+'="main">Для основного канала</span>'
      +'<span class="seg'+(use==='exit'?' on':'')+'" '+attr+'="exit">Как доп. выход</span></div>'
      +'<div class="cline" id="wp-main"'+(use==='main'?'':' hidden')+'>Сервер сохранится без выхода. Вы сможете включить его на «Серверах». Основной канал не изменится.</div>'
      +'<div class="cline" id="wp-exit"'+(use==='exit'?'':' hidden')+'>Выход появится после проверки. Основной канал не изменится.</div></div>';
  }
  function wpMethods(mq, st, wide, extra){
    var advice=st.state==='error' && /^(get|repick)$/.test(st.op) && !st.saved && st.phase!=='unknown' &&
      st.rows && st.rows.length && !st.rows.some(function(x){ return x.passed || x.rate || x.colo; });
    return '<div class="card eq wp-methods'+(wide?' wfull':'')+'"><div class="wt">Способ подключения</div><div class="opt c2">'
      +E.optTile('data-wpm','awg',!mq,'i-zap','AmneziaWG','Быстрее')
      +E.optTile('data-wpm','masque',mq,'i-route','MASQUE','Если AmneziaWG не проходит')+'</div>'
      +(advice?'<div class="cline wr">WARP через AmneziaWG не ответил. Попробуйте MASQUE: он медленнее, но может сработать в вашей сети.</div>'
        :'<div class="cline">Начните с AmneziaWG: он быстрее. Если провайдер его не пропускает, попробуйте MASQUE. Он похож на обычный HTTPS и может пройти там, где AmneziaWG блокируют.</div>')+(extra||'')+'</div>';
  }
  function mqRead(){
    if(E.moduleMissing('proto-masque')) return mqPackage();
    return subPost({action:'masque_info'}).then(function(x){
      if(!x || !x.ok || typeof x.installed!=='boolean') return null;
      return x.installed ? x : mqPackage();
    });
  }
  function mqPackage(){
    return fetchJson('/cgi-bin/data?section=packages').then(function(d){
      var p=d && Array.isArray(d.pkgs) && d.pkgs.filter(function(x){return x.id==='masque';})[0];
      return p ? {pkg:p,gen:d.mods_gen} : null;
    });
  }
  function mqBtn(action,text,cls){
    return '<button type="button" class="btn '+(cls||'')+'" data-mq="'+action+'">'+text+'</button>';
  }
  function mqCard(title,html){
    return '<div class="card eq">'+(title?'<div class="wt">'+title+'</div>':'')+html+'</div>';
  }
  function mqStat(k,v){
    return '<div class="s"><div class="l">'+k+'</div><div class="v">'+v+'</div></div>';
  }
  function mqDetails(x){
    var mode=nwDraftGet('mq-mode',x.mode);
    return '<details data-more="mq"><summary class="act">Подробнее</summary>'
      +'<label class="dsfld"><span>Протокол</span><select class="inp" id="mq-mode" data-nwd="mq-mode">'
      +'<option value="auto">Автоматически</option><option value="h3"'+(mode==='h3'?' selected':'')+'>HTTP/3</option>'
      +'<option value="h2"'+(mode==='h2'?' selected':'')+'>HTTP/2</option></select></label>'
      +'<label class="dsfld"><span>Имя сервера (SNI)</span><input class="inp sens" autocapitalize="off" spellcheck="false" maxlength="253" id="mq-host" data-nwd="mq-host" value="'+esc(nwDraftGet('mq-host',x.sni))+'"></label>'
      +'<div class="cline">В режиме «Автоматически» роутер пробует HTTP/3 и HTTP/2 и запоминает рабочий протокол на короткое время.</div></details>';
  }
  function mqMainState(x){
    var c=E.cur;
    if(c.statusUnavailable || c.live==null || !c.transport || x.installed===false) return 'unavailable';
    if(c.vpnOff) return 'off';
    if(c.transport!=='masque' || !c.configured || !x.running || c.dead) return 'down';
    return c.live ? 'up' : 'repair';
  }
  var MQ_UP='<span>WARP работает</span><span class="sp"></span><span class="chip acc">MASQUE</span>';
  var MQ_SPEED='<div class="cline">Проверка скорости загрузит до 2 МБ через WARP.</div>';
  function mqFacts(x){
    return '<div class="stats">'+mqStat('Город',x.colo?coloHtml(x.colo):'—')
      +mqStat('Скорость',x.rate>0?E.speedSourceView(x.speed_source,E.warpMbps(x.rate)+' <span>Мбит/с</span>'):'—')
      +mqStat('Последняя проверка',x.check_age!=null?esc(fmtAge(x.check_age)):'—')+'</div>'
      +'<div class="cline mono">MASQUE · '+(x.switched?'HTTP/3 → ':'')+(x.protocol==='h2'?'HTTP/2':x.protocol==='h3'?'HTTP/3':'—')+'</div>';
  }
  function mqNotice(x,slot){
    var main=mqMainState(x), c=E.cur, id=slot && +slot.id;
    var paused=main!=='unavailable' && (c.exitsPaused||[]).indexOf(id)>=0 ? '<div class="cline">Чтобы вернуть дополнительный выход, выберите другой основной канал.</div>' : '';
    if(main==='up') return '<div class="wt">'+MQ_UP+'</div>'+mqFacts(x)+'<div class="acts">'+mqBtn('speed','Измерить скорость','sm')+'</div>'+MQ_SPEED+paused;
    return '<div class="wt">WARP · MASQUE</div>'
      +noteBox(main==='off'?'VPN выключен.':main==='unavailable'?'Не удалось узнать, подключён ли WARP.':'WARP не подключён.','warn')
      +(main==='off' && (c.exitsKeptLive||[]).indexOf(id)>=0 ? '<div class="cline"><span>Работает дополнительный выход</span> «'+slotNmHtml(slot)+'».</div>' : paused)
      +(main==='repair'?'<div class="acts"><button type="button" class="btn sm" data-repair="1">Починить правила</button></div>':'');
  }
  function mqView(x, slot, riders, sel, confirm, removed, st){
    var choose=x && !x.pkg && !slot && !x.main && !mqWorking(x) && !x.pending && x.job!=='delete_unconfirmed';
    var saveOnly=nwDraftGet('mq-use',x && x.registered && x.job==='ready'?'main':'exit')==='main';
    var purpose=choose ? wpPurpose(saveOnly?'main':'exit',true) : '';
    if(x && x.main) purpose='<div class="wp-purpose"><div class="wt">Для основного канала</div>'
      +'<div class="cline">Одна регистрация работает только в одном подключении.</div>'
      +'<div class="acts"><button class="btn sm" data-cact="servers">Серверы</button></div></div>';
    var methods=wpMethods(true,st,false,purpose);
    var retry=mqBtn('refresh','Проверить ещё раз'), del=mqBtn('remove','Удалить компонент…','bad sm');
    if(!x || (!mqWorking(x) && !x.pkg && (x.slot || null)!==(slot?Number(slot.id):null))) return methods+mqCard('MASQUE',noteBox('Роутер не ответил. Обновите экран.','warn')+'<div class="acts">'+retry+'</div>');
    if(x.pkg){
      var p=x.pkg;
      if(removed && p.state==='absent') return methods+mqCard('Компонент удалён','<div class="cline">Cloudflare подтвердил удаление устройства.</div><div class="acts">'+mqBtn('done','Готово')+'</div>');
      return methods+mqCard('Компонент не установлен','<div class="stats">'+mqStat('Размер',p.bin_b>0 ? E.humanBytes(p.bin_b) : '—')+mqStat('Память при работе','11–17 МБ')+'</div>'
        +'<div class="cline">Регистрация в Cloudflare начнётся только после нажатия «Получить WARP».</div>'
        +(p.available===false || x.gen==null ? '<div class="cline wr">'+esc(p.warn||'Компонент недоступен')+'</div><div class="acts"><button class="btn" data-cact="rr-pkg">Компоненты</button></div>'
          :'<div class="acts">'+mqBtn('install','Установить компонент','pri')+'</div>'));
    }
    if(removed && !x.registered && !x.pending && x.job==='deleted') return methods+mqCard('Регистрация в Cloudflare','<div class="cline">Cloudflare подтвердил удаление устройства.</div><div class="cline">Повторите удаление компонента.</div><div class="acts">'+mqBtn('uninstall','Удалить компонент…','bad')+'</div>');
    if(confirm) return mqCard('Удалить MASQUE?', '<div class="cline">Роутер удалит компонент и регистрацию WARP · MASQUE. WARP через AmneziaWG останется без изменений.</div>'
      +(slot?'<div class="cline"><span>Будет удалён выход</span> «<span>'+slotNmHtml(slot)+'</span>».</div>':'')
      +(riders.length?'<div class="cline wr"><span>Эти серверы будут подключаться напрямую</span> '+ridersHtml(riders)+'. <span>Если провайдер не пропускает соединение, сервер станет недоступен.</span></div>':'')
      )+mqCard('Регистрация в Cloudflare','<div class="cline">Если Cloudflare не подтвердит удаление, повторите запрос. До подтверждения компонент останется на роутере.</div>'
      +'<div class="acts">'+mqBtn('confirm','Удалить','bad')+mqBtn('cancel','Отмена')+'</div>');
    if(mqWorking(x)) return methods+mqCard('Проверка WARP','<div id="mq-progress" role="status">'+mqProgress(x)+'</div>'
      +'<div class="cline">Можно закрыть панель. Роутер закончит проверку сам.</div>');
    if(x.job==='delete_unconfirmed' || x.pending) return methods+mqCard('Регистрация в Cloudflare',noteBox(x.job==='delete_unconfirmed' ?
      'Cloudflare не подтвердил удаление устройства. Регистрация могла сохраниться.' : 'Регистрация не завершена. Удалите устройство в Cloudflare перед новой попыткой.','warn')
      +'<div class="acts">'+(x.job==='delete_unconfirmed' && !slot ? mqBtn('retry','Повторить запрос') : del)+'</div>');
    var live=!x.main && slot && slot.enabled && !slot.unapplied && slot.state==='up' && x.running && String(x.slot)===String(slot.id);
    var h='', title=x.registered?'WARP · MASQUE':'Получить WARP';
    if(x.main){ title=''; h='<div id="mq-notice">'+mqNotice(x,slot)+'</div>'; }
    else if(live){
      title=MQ_UP; h=mqFacts(x);
      if(x.job==='road_failed') h+=noteBox('Не удалось подключить сервер через WARP. Выберите дорогу на экране сервера.','warn');
    } else if(x.registered){
      if(saveOnly && !slot) h='<div class="cline">Сервер сохранён. Выберите его на экране «Серверы».</div>';
      else if(slot && !slot.enabled) h=noteBox('Выход выключен. Включите его в разделе «Дополнительные выходы».','warn');
      else h=noteBox(x.job==='failed' ? 'Проверка WARP не прошла. Можно повторить её с той же регистрацией.' : x.job==='no_memory' ? 'Не хватает свободной памяти для ещё одного выхода. Выключите ненужный выход или выберите MASQUE основным каналом.' : 'Регистрация сохранена. Проверьте подключение через MASQUE.','warn');
    } else if(x.job==='registration_unconfirmed') h=noteBox('Cloudflare не подтвердил регистрацию. Устройство могло сохраниться в Cloudflare.','warn');
    if(choose) h+='<label id="mq-road" class="dsfld"'+(saveOnly?' hidden':'')+'><span>Подключить сервер через WARP</span><select id="mq-rider" class="inp" data-nwd="mq-rider">'+sel+'</select></label>';
    if(!x.registered) h+='<div class="cline">Роутер зарегистрирует в Cloudflare отдельное устройство. WARP через AmneziaWG останется без изменений.</div><div class="cline">Нажимая «Получить WARP», вы принимаете условия Cloudflare.</div>';
    var saved=choose && saveOnly && x.registered;
    if(saved || x.main){
      h+='<div id="mq-plan"><div class="stats">'
        +mqStat('Протокол',x.mode==='auto'?'Автоматически':x.mode==='h2'?'HTTP/2':'HTTP/3')
        +mqStat('Имя сервера (SNI)','<span class="sens">'+esc(x.sni)+'</span>')+'</div></div>';
    }
    if(saved && x.mode==='auto') h+='<div class="cline">В режиме «Автоматически» роутер пробует HTTP/3 и HTTP/2 и запоминает рабочий протокол на короткое время.</div>';
    if(choose && !x.registered) h+='<div class="cline" id="mq-main-note"'+(saveOnly?'':' hidden')+'>В режиме «Автоматически» роутер пробует HTTP/3 и HTTP/2 и запоминает рабочий протокол на короткое время.</div>';
    if(x.main || !slot || slot.enabled) h+=(saved?'':mqDetails(x))+'<div class="acts">'+(!x.registered?mqBtn('get','Получить WARP','pri')
      :x.main?mqBtn('set','Применить настройки','sm')
      :saved?'<button type="button" class="btn pri" data-cact="servers">Серверы</button>':mqBtn('connect','Проверить ещё раз','sm'))
      +(live?mqBtn('speed','Измерить скорость','sm'):'')+'</div>'+(live?MQ_SPEED:'');
    if(slot && !x.main){
      var facts=mqCard(title,h);
      h=E.lrowGo('exits','Дополнительные выходы')+'<div class="grow"><div class="nm">Дополнительные выходы</div><div class="ds">'+slotNmHtml(slot)+'</div></div>'+E.CHEV+'</div>';
      riders.forEach(function(n){
        h+=E.lrowGo('srv:'+esc(E.riderKey(n)),'Дорога к серверу')+'<div class="grow"><div class="nm">Дорога к серверу</div><div class="ds">'+E.riderLabel(n)+'</div></div>'+E.CHEV+'</div>';
      });
      if(!riders.length) h+='<div class="acts"><button class="btn sm" data-cact="servers">Серверы</button></div>';
      return facts+mqCard('Подключения',h+'<div class="acts">'+del+'<button type="button" class="btn sm" data-wpm="awg">AmneziaWG</button></div>');
    }
    if(x.registered && (!x.main || E.cur.vpnOff)) h+='<div class="acts">'+del+'</div>';
    return methods+mqCard(title,h);
  }
  function mqWorking(x){ return x && (x.job==='registering' || x.job==='connecting' || x.trying); }
  function mqProgress(x){
    return '<div class="cline">'+(x.job==='registering'?'Регистрация в Cloudflare':'Роутер проверяет подключение…')+'</div>'
      +(x.trying?'<div class="cline mono">MASQUE · '+(x.trying==='h3'?'HTTP/3':x.switched?'HTTP/3 → HTTP/2':'HTTP/2')+'</div>':'');
  }
  function mqPoll(body,rep,miss){
    setTimeout(function(){
      if(!screenAlive(body)) return;
      if(document.hidden){ mqPoll(body,rep,miss); return; }
      subPost({action:'masque_info'}).then(function(x){
        if(!screenAlive(body)) return;
        if(!mqWorking(x)){ load(true); ovcInvalidate(); rep(); return; }
        var progress=body.querySelector('#mq-progress'), html=mqProgress(x);
        if(!progress){ rep(); return; }
        if(progress._mq!==html){ progress._mq=html; progress.innerHTML=html; }
        mqPoll(body,rep,0);
      },function(){
        if(!screenAlive(body)) return;
        if(miss<2) mqPoll(body,rep,miss+1);
        else rep();
      });
    },1500);
  }
  var _wpRiderConfig=null;
  function openWarp(rider, observedRev){
    // Без аргумента на показанном экране — перерисовка (аргумент — из адреса); свежий заход из другого экрана — без конфига.
    var redraw=rider==null && navShows('cn-warp');
    if(rider==null) rider=navShows('cn-warp') ? navSplit(E._navKey).a : '';
    rider=String(rider||'');
    var byMasque=rider==='~masque';
    if(rider && !RE_CFG_NAME.test(rider)) rider='';
    var fsig=focusMark(), fown=focusOwn();
    // A redraw that ended in a replayed end (below) drew nothing and returned no focus, and its show has already taken the
    // focused node away: the redraw that follows works from ITS reading — unless the person has put the focus somewhere since.
    if(_wpHeld){ if(_wpHeld.g===E._navGen && !fown){ fsig=_wpHeld.sig; fown=_wpHeld.own; focusMark.sel=_wpHeld.sel; } _wpHeld=null; }
    // What the redraw must give back is read BEFORE the show replaces the node — and only from a screen that is DRAWN.
    var ob=navShows('cn-warp') ? document.getElementById('modal-body') : null;
    if(ob && (ob.querySelector('#wp-st') || ob.querySelector('#mq-box'))){ _wpOpn=riOpened(ob); _wpOpnG=ob._wpG; if(ob.querySelector('#wp-devconf details.vs-txt[open]')) _wpOpn['@devtxt']=1; }
    // Until the data comes the redraw shows what stood here, dead (its text without ids: no poller may take it for the live
    // screen). An empty «Загрузка…» for 1.5-3 s beside the toast of a failed search read as a hung screen (owner, 28.12.2026).
    // Not with a device config on it: «Скрыть» hides at once.
    var ghost=ob && !_wpDev && !ob.querySelector('#wp-devconf') && ob._wpG===E._navGen && (ob.querySelector('#wp-st') || ob.querySelector('#mq-box')) ? ob.innerHTML : '';
    openModal(null, {route:'cn-warp', arg:byMasque?'~masque':rider, deck:true});
    if(moduleScreen('mod-warp')) return;
    if(!redraw || !_wpRiderConfig || _wpRiderConfig.nav!==E._navGen)
      _wpRiderConfig={nav:E._navGen, name:rider, rev:checkRev(observedRev)};
    var fromCard=_wpRiderConfig;
    // Another visit of the screen (the show moved the address): nothing of the previous one comes back — neither the open fields
    // nor the pick of «Сразу подключить через него» (a fresh visit preselects the config its address names).
    if(_wpOpnG!==E._navGen) nwDraftDrop(['wp-selected','wp-dismiss','wp-use','wp-focus','wp-method','mq-use','mq-mode','mq-host','mq-rider','mq-removed','mq-check']);
    if(_wpOpnG!==E._navGen){ _wpOpn={}; _wpOpnG=E._navGen; nwDraftDrop(['wp-rider']); }
    var opn=_wpOpn;
    var body=document.getElementById('modal-body'), rep=navIfShown('cn-warp', openWarp); loading(body);
    if(ghost && _wpOpnG===E._navGen){
      body.innerHTML='<div data-loading="1" inert aria-hidden="true" style="opacity:.6">'+ghost.replace(/ id="[^"]*"/g,'')+'</div>';
    }
    // THE SCREEN'S DATA DID NOT ARRIVE. With no device config held — the error line, as on every screen. WITH ONE HELD the bare
    // line would end it: nothing on that line draws the visit again, and leaving the screen forgets the one-time config.
    // «Проверить ещё раз» and the rule button's failed requests end in a redraw, and a router silent altogether fails that
    // redraw's own list too — the config vanished behind the line for good (review s.130, round 3; the class is older: any
    // redraw with a config held). So the config's card is drawn alone under the error's words with the same «Проверить ещё
    // раз»: nothing else of the screen is known, and nothing else is offered.
    function failed(){
      if(!_wpDev){ oops(body, 'не удалось получить список серверов'); return; }
      body.innerHTML='<div class="vwrap"><div class="card w2"><div class="wt">Получить</div>'
        + '<div class="cline lead" id="wp-fail" aria-live="polite" style="margin-top:0">не удалось получить список серверов</div>'
        + '<div class="acts"><button type="button" class="btn" data-wp="devask" data-wpk="devask:">Проверить ещё раз</button></div></div>'
        + warpDevHtml({}, true, !!opn['@devtxt'], '')+'</div>';
      body._wpG=E._navGen;
      body.addEventListener('click', function(ev){
        var b=ev.target; while(b && b!==body && !(b.getAttribute && b.getAttribute('data-wp'))) b=b.parentNode;
        if(!b || b===body) return;
        var v=b.getAttribute('data-wp');
        if(v==='devhide'){ _wpDev=null; _wpDevEp=''; rep(); }
        else if(v==='devask') rep();
      });
      wpDevConfWire();
      // The mark of the click that led here is handed over as after a work (the button it names may be gone — its list goes on).
      var fm=_wpFoc; _wpFoc=null;
      if(fm && fm.g===E._navGen && (!fown || fsig===fm.s[0])) E._nwFocus={s:fm.s, g:E._navGen};
      nwFocusBack(body, fsig);
    }
    var mq=nwDraftGet('wp-method',byMasque?'masque':'awg')==='masque', modsGen=E.cur.modsGen;
    // While components change, the exits' reader refuses and `masque_info` may carry the previous generation: drawn from that, the
    // screen said «Роутер не ответил» and nothing drew it again (hardware, 27.12.2026). It waits for the fresh inventory instead.
    function swapped(){
      if(!E.modulesBusy() && modsGen===E.cur.modsGen) return false;
      _wpHeld={sig:fsig, own:fown, sel:focusMark.sel, g:E._navGen};
      if(E.modulesBusy()) E.cur.exitSlotsRetry=function(){ if(screenAlive(body)) rep(); };
      else rep();
      return true;
    }
    if(swapped()) return;
    Promise.all([fetchJson('/cgi-bin/list'), refreshEnabledSlots(), subPost({action:'warp_status'}).then(null, function(){ return null; }),
                 subPost({action:'warp_info'}).then(null, function(){ return null; }),
                 // The shown device config's server: is its «мимо VPN» rule there — the router's stores, asked at EVERY show
                 // (the rule is made by this card and removed on «Маршрутизация»). No config or no address — nothing is asked.
                 (_wpDev && _wpDevEp) ? fetchJson('/cgi-bin/data?section=sites').then(null, function(){ return null; }) : Promise.resolve(null),
                 mq ? mqRead().catch(function(){ return null; }) : null]).then(function(r){
      if(!screenAlive(body)) return;
      if(swapped()) return;
      var d=r[0], st=r[2]||{}, inf=r[3]||{}, known=!!(r[3] && typeof r[3]==='object' && r[3].items), slk=(r[1]!==false);
      if(!d || typeof d!=='object' || d.error || d.need_login){ failed(); return; }
      srvListTake(d);
      var awg=(d.awg && d.awg.servers)||[], bin=!(d.awg && d.awg.bin===false), run=(st.state==='running');
      // This tab's own job ended and nobody has handled its end yet (the poll's body was replaced by a redraw at that moment).
      if(!run && st.job && String(st.job)===_wpOwn && _wpEnd!==_wpOwn && (st.state==='done' || st.state==='error')){
        _wpHeld={sig:fsig, own:fown, sel:focusMark.sel, g:E._navGen};
        wpJobEnd(st); return;
      }
      // The WARP configs — as the router names them (`warp` of the list); what it knows about each — by name from `warp_info`
      // (no answer about the records — a refusal, a router older than the verb: the cards say «роутер не ответил о записях»).
      var wl=awg.filter(function(n){ return isWarp(n); }), byName={}, now=+inf.now||0;
      ((inf && inf.items)||[]).forEach(function(it){ if(it && it.name) byName[it.name]=it; });
      // The AmneziaWG server of the main channel — whatever carries NOW: with another transport in front the config is still
      // that server (its working copies keep the old text), and the router refuses to rework it (warp.sh target).
      var mainNow=d.awg ? String(d.awg.active||'') : '';
      // Кого сразу везти: сперва заблокированные (ради них WARP и нужен), потом прочие AmneziaWG, которые могут ехать по дороге.
      var opts=awg.filter(function(n){ return srvRoadOk('awg', n); }), blk=[], oth=[];
      opts.forEach(function(n){ var c=chkGet('awg', n); ((c && c.st==='blk') ? blk : oth).push(n); });
      // The person's pick survives a redraw of this visit (a draft, written by the choice — nwDraftWire): a refusal redraws the
      // screen, and the select used to fall back to the address's config — the next click sent THAT one (review s.122).
      // An old router always creates an exit. Never promise a main-only save to it.
      var legacy=!Array.isArray(inf.cities);
      var initial=wl.indexOf(rider)>=0 ? rider : '';
      if(initial) rider='';
      var currentVisit=st.job===_wpOwn && _wpOwnG===E._navGen;
      var result=!legacy && st.rows && (run || ((currentVisit || (!rider && (!initial || initial===st.name))) && nwDraftGet('wp-dismiss','')!==st.job));
      var selected=legacy?'':nwDraftGet('wp-selected',initial);
      if(result) selected=(st.op==='repick' || st.state==='done') ? st.name : '';
      if(wl.indexOf(selected)<0) selected='';
      var jobKey=result && st.job ? ':'+st.job : '';
      // Only a job shown here can replace the server that opened this screen.
      if(st.op==='get' && (result || run)) rider=st.state==='done' ? '' : st.rider||'';
      if(opts.indexOf(rider)<0) rider='';
      var pk=nwDraftGet('wp-rider'+jobKey, null), pick=(pk!==null && (pk==='' || opts.indexOf(pk)>=0)) ? pk : rider;
      // A blocked one — its name in «…» with our words after it: an option is ONE text node, and a Cyrillic name outside the
      // quotes kept the whole line Russian under English (the translation's guard takes a person's data only inside «…»).
      if(mq) pick=nwDraftGet('mq-rider',pick);
      var sel=blk.concat(oth).map(function(n){
        var b=blk.indexOf(n)>=0, dnm=esc(cfgDisp('awg', n));
        return '<option value="'+esc(n)+'"'+(n===pick ? ' selected' : '')+(b ? '' : ' translate="no"')+'>'+(b ? '«'+dnm+'» — адрес заблокирован' : dnm)+'</option>'; }).join('')
        + '<option value=""'+(pick ? '' : ' selected')+'>никого, только получить</option>';
      var use=legacy?'exit':nwDraftGet('wp-use',pick?'exit':'main');
      var mode=nwDraftGet('wp-mode','speed'), city=nwDraftGet('wp-city','');
      if(result){
        mode=nwDraftGet('wp-mode'+jobKey,st.speed?'speed':'quick');
        city=nwDraftGet('wp-city'+jobKey,st.city||'');
        use=nwDraftGet('wp-use'+jobKey,st.create?'exit':'main');
      }
      var poolKey=selected?'wp-pool-'+selected:'wp-get-pool';
      var options=mq?'':legacy?warpSubnetField('wp-get-pool',inf.pools):wpOptions(inf,poolKey,mode==='speed',city,jobKey,result?st.pool:'');
      if(!mq && run && result) options+=(st.round==='repeat'?wpScore(inf):'')+'<div style="margin-top:11px">'+noteBox('Можно закрыть панель. Роутер закончит проверку сам.', 'info')+'</div>';
      var short=result ? st.total<7 : wl.length<7;
      var empty=!result && !wl.length;
      var mx=slk?r[5]:null, ms=mq && slk && E.slotAll.filter(function(s){return s.transport==='masque';})[0];
      var mr=ms?E.slotRiders(ms):[];
      var check=nwDraftGet('mq-check',null);
      if(check && mx && !mqWorking(mx)){
        nwDraftDrop(['mq-check']);
        if(mx.job==='ready' && mx.running && ms && mr.map(E.riderKey).indexOf('awg/'+check.name)>=0 &&
           cfgRev(d,'awg',check.name)===check.rev && !E.moduleMissing('mod-checks')) srvCheck('awg',check.name);
      }
      var h='<div class="vwrap '+(mq || empty?'c2':'c3')+' wp-deck'+(!mq && result && run?' wp-running':'')+'">';
      if(mq){
        h+='<div class="tpane" id="mq-box">'+mqView(mx,ms,mr,sel,false,nwDraftGet('mq-removed',false),st)+'</div>';
      } else {
        var purpose=legacy?'':wpPurpose(use,false);
        h+=wpMethods(false,st,!empty,empty?purpose:'');
        if(result) h+='<div class="card '+(short?'wfull':'w2 r2 eq')+'" id="wp-results" aria-live="polite"></div>';
        else if(!legacy && wl.length) h+=wpList(wl,byName,selected,run);
        if(selected){
          var x=E.slotAll.filter(function(z){ return z.transport==='awg' && z.config===selected; })[0]||null;
          h+=warpCardHtml(selected,byName[selected]||null,x,st,selected===mainNow,now,known,bin,slk,options,short);
        } else {
          h+='<div class="card wp-add'+(empty?' eq':short?' w2 eq':'')+'"><div class="wt">Получить WARP</div>'
            + (empty?'':purpose)
            + '<label class="dsfld" id="wp-road"><span>Сразу подключить через него</span><select id="wp-rider" class="inp" data-nwd="wp-rider'+esc(jobKey)+'">'+sel+'</select></label>'
            + (legacy?'':'<div class="cline wr" id="wp-moscow" hidden>'+wpMoscow+'</div>')
            + options
            + (legacy?'<div class="cline">Роутер зарегистрируется у Cloudflare, найдёт адрес и порт, которые провайдер не режет, сохранит конфиг «WARP» (следующий — «WARP-2») и создаст выход без групп; выбранный сервер поедет через него. Обычно до 30 секунд, если провайдер мешает — до трёх минут.</div>':'')
            + '<div class="acts"><button type="button" class="btn pri" id="wp-get"'+((run || !bin) ? ' disabled' : '')+'>'+(wl.length ? 'Получить ещё один' : 'Получить WARP')+'</button></div>'
            + '<div class="cline lead" id="wp-st" aria-live="polite">'+(!bin ? 'нужен AmneziaWG — поставьте его в «Компонентах»' : '')+'</div></div>';
        }
        if(legacy) wl.forEach(function(n){
          var slot=E.slotAll.filter(function(z){ return z.transport==='awg' && z.config===n; })[0]||null;
          h+=warpCardHtml(n,byName[n]||null,slot,st,n===mainNow,now,known,bin,slk,inf.pools,false,true);
        });
      }
      // Beside a tall list the import card stands under the editor, otherwise it closes the last row.
      var own='<div class="card wp-import eq'+(!mq && !short?' fill2':'')+'"><div class="wt">Уже есть свой конфиг WARP</div>'
        + '<div class="cline"><span>Загрузите его как обычный конфиг AmneziaWG на</span> <button type="button" class="ilink" data-cact="servers">«Серверах»</button>. <span>Выход из него — в</span> <button type="button" class="ilink" data-cact="exits">«Дополнительных выходах»</button>.</div>'
        + '<div style="margin-top:11px">'+noteBox('У каждого устройства должен быть свой ключ. Если один ключ используют два устройства, связь может прерываться у обоих.', 'warn')+'</div></div>';
      if(!mq && !short) h+=own;
      var dr=r[4], home='';
      if(_wpDev && _wpDevEp) home=(rpBadResp(dr) || !Array.isArray(dr.dst)) ? 'unk' : ((dr.dst.indexOf(_wpDevEp)>=0 || dr.dst.indexOf(_wpDevEp+'/32')>=0) ? 'direct' : 'tun');
      h+=warpDevHtml(st, bin, !!opn['@devtxt'], home);
      // No servers yet: the form is tall, so the two short cards stack beside it and the facts take a row of their own.
      if(mq || empty) h+=own;
      if(!mq) h+='<div class="card wp-about '+(empty?'wfull':'w2 eq')+'"><div class="wt">Как работает WARP</div><div class="wp-how'+(empty?' cols':'')+'">'
        + '<div class="wp-fact"><span class="wp-ic">'+E.icUse('i-shield','','',true)+'</span><div><div class="k">Бесплатный VPN Cloudflare</div><div class="v">Роутер сам получит ключ. WARP поможет подключиться к серверу, если его адрес заблокирован.</div></div></div>'
        + '<div class="wp-fact"><span class="wp-ic">'+E.icUse('i-globe','','',true)+'</span><div><div class="k">Желаемый город</div><div class="v">Проверяем, куда подключился WARP. Если вы выбрали город, адреса из других городов пропускаем.</div></div></div>'
        + '<div class="wp-fact"><span class="wp-ic">'+E.icUse('i-zap','','',true)+'</span><div><div class="k">Скорость загрузки</div><div class="v">Роутер скачивает файл с Cloudflare или другого крупного сайта. На остальных сайтах скорость может отличаться.</div></div></div></div></div>';
      if(!mq && short && !empty) h+=own;
      body.innerHTML=h+'</div>'; body._wpG=E._navGen;
      body._wpInfo=inf; body._wpJob=st.job;
      wireCacts(body);
      // The masking's draft is written by the EDIT (nwDraftWire: `input`): the field was drawn from the draft, but nothing wrote
      // one — a refusal, or another card's job ending, redrew the screen and wiped the typed text (review s.121).
      nwDraftWire(body);
      riReopen(body, opn);
      function setUse(v){
        use=v;
        body.querySelector('#wp-main').hidden=v!=='main';
        body.querySelector('#wp-exit').hidden=v!=='exit';
        body.querySelector('#wp-road').hidden=v!=='exit';
        body.querySelector('#wp-moscow').hidden=v!=='exit' || !E.nwVal('wp-rider');
      }
      if(!mq && !selected && !legacy){
        setUse(use);
        body.querySelector('#wp-rider').onchange=function(){ setUse(use); };
        E.wireSeg('wp-use','data-use',function(v){ nwDraftSet('wp-use'+jobKey,v); setUse(v); });
      }
      var method=body.querySelector('#wp-mode');
      if(method){
        var cost=body.querySelector('#wp-cost'), poolInput=body.querySelector('[id="'+selVal(poolKey)+'"]');
        method.onchange=function(){ cost.hidden=method.value!=='speed'; };
        if(poolInput) poolInput.onchange=function(){ cost.textContent=wpCost(inf,poolInput.value); };
      }
      if(run && !legacy){
        Array.prototype.forEach.call(body.querySelectorAll('.wp-add select,.wp-cfg select'),function(el){ el.disabled=true; });
        Array.prototype.forEach.call(body.querySelectorAll('#wp-use .seg'),function(el){ E.segMark(el,el.classList.contains('on'),true); });
      }
      if(!mq && nwDraftGet('wp-focus',false)){
        nwDraftDrop(['wp-focus']);
        var target=body.querySelector('#wp-results,.wp-cfg,.wp-add');
        target.tabIndex=-1; target.focus({preventScroll:true}); target.scrollIntoView({block:'start'});
      }
      if(bin) wpStLine(body, st);
      if(_wpFoc && _wpFoc.g!==E._navGen) _wpFoc=null;                             // another visit: its mark is nobody's
      // The work is over — the shared block takes the mark from here; a focus the person holds elsewhere is theirs (see `_wpFoc`).
      if(_wpFoc && !run){ if(!fown || fsig===_wpFoc.s[0]) E._nwFocus={s:_wpFoc.s, g:E._navGen}; _wpFoc=null; }
      nwFocusBack(body, fsig);
      // Start a job at the owner and take the poll: the buttons are locked BEFORE the request (a second click before the answer
      // would start a second poll chain); a late answer to a screen that is gone takes no poll (review s.118, round 3). A refusal
      // — «another WARP job runs» included: the router answers it as a refusal, so this tab does not take that job for its own —
      // is said and the screen is drawn again: it then shows the job that runs.
      // `raw` — the masking's text as the field held it at the click (the job that saves it drops that draft, see `_wpSent`).
      // Every button that starts a work — locked («Скрыть» is not one: it only folds what this tab holds).
      function wpLock(b0){ Array.prototype.forEach.call(b0.querySelectorAll('#wp-get,[data-wp]'), function(b){ if(b.getAttribute('data-wp')!=='devhide') b.disabled=true; }); }
      // The panel's common «an action is in flight»: nothing of this screen starts under it — and that is said (its buttons are
      // not among the ones the common lock closes).
      function busyNo(){ if(!E.busy) return false; showToast('панель ещё выполняет прошлое действие — повторите через секунду', false); return true; }
      Array.prototype.forEach.call(body.querySelectorAll('[data-wp-plus]'), function(form){
        var input=form.querySelector('input'), apply=form.querySelector('[type=submit]'), stop=form.querySelector('[data-plus-cancel]');
        var name=form.getAttribute('data-wp-plus'), rev=cfgRev(d,'awg',name);
        form.onsubmit=function(ev){
          ev.preventDefault();
          if(apply.disabled || busyNo()) return;
          if(!rev){ cfgRevisionMissing(); return; }
          if(!/^[A-Za-z0-9]{8}(?:-[A-Za-z0-9]{8}){2}$/.test(input.value)){
            showToast('Неверный формат ключа WARP+: три группы по восемь букв или цифр.',false);
            input.focus();
            return;
          }
          var jobId=wpJobId();
          wpFocKeep(apply);
          wpLock(body);
          var request=subPost({action:'warp_plus',name:name,rev:rev,job:jobId,license:input.value});
          input.value=''; input.disabled=true; stop.style.display='';
          stop.onclick=function(){
            stop.disabled=true;
            subPost({action:'warp_cancel',job:jobId}).then(function(a){
              if(!a || !a.ok) stop.disabled=false;
            },function(){ stop.disabled=false; });
          };
          request.then(function(a){
            if(!screenAlive(body)) return;
            var msg=a && a.msg || 'Роутер не подтвердил действие. Проверьте состояние WARP.';
            if(a && a.ok && /^[0-9]+$/.test(a.bytes_left)) msg+=' Остаток: '+a.bytes_left+' байт.';
            showToast(msg,!!(a && a.ok));
            rep();
          },function(){
            if(!screenAlive(body)) return;
            showToast('Роутер не подтвердил действие. Проверьте состояние WARP.',false);
            rep();
          });
        };
      });
      // `false` — nothing was started (the panel is busy): a caller that has locked the screen already draws it again.
      var fBtn=null, fAlts=null;
      function job(params, line, raw){
        if(busyNo()) return false;
        wpFocKeep(fBtn, fAlts);
        wpLock(body);
        var jid=wpJobId(), g0=E._navGen; params.job=jid;
        subPost(params).then(function(a){
          if(!a || !a.ok){ showToast((a && a.msg)||'роутер отказал', false); if(screenAlive(body)) rep(); return; }
          logLine('→ '+line, null);
          _wpOwn=jid; _wpOwnG=g0; _wpSent=(raw!=null) ? raw : null;
          // The body the click came from is gone while the screen is shown («Скрыть» in the middle of the start drew it again,
          // and that draw's status came before the job): the shown one is drawn once more — it finds the job and takes its poll.
          // It used to stay unlocked with no poll while this tab's job ran (review s.123, round 4). A shown screen that already
          // polls (it found the job running) is left alone.
          if(!screenAlive(body)){ if(!(_wpBody && screenAlive(_wpBody))) rep(); return; }
          if(params.mode){ nwDraftSet('wp-focus',true); rep(); return; }
          _wpBody=body; warpPoll(body, 0);
        }, function(){ showToast('роутер не ответил', false); if(screenAlive(body)) rep(); });
        return true;
      }
      function poolAvailable(pool){
        if(Array.isArray(inf.pools) && inf.pools.indexOf(pool)>=0) return true;
        showToast('Выбранная подсеть недоступна. Обновите экран или выберите «Авто».',false);
        return false;
      }
      var mqBusy=false;
      function wireMethods(){ Array.prototype.forEach.call(body.querySelectorAll('[data-wpm]'),function(tile){
        function choose(){
          if(mqBusy || busyNo()) return;
          var next=tile.getAttribute('data-wpm');
          if((next==='masque')===mq) return;
          nwDraftSet('wp-method',next);
          E._nwFocus={s:['[data-wpm="'+next+'"]'],g:E._navGen};
          rep();
        }
        tile.addEventListener('click',choose);
        tile.addEventListener('keydown',function(ev){ if(ev.key==='Enter'||ev.key===' '){ ev.preventDefault(); choose(); } });
      }); }
      wireMethods();
      if(mq){
        var box=body.querySelector('#mq-box');
        if(mx && mx.main && !mqWorking(mx)){
          function connectionKey(){
            var c=E.cur;
            return c.statusUnavailable ? '' : [c.transport,c.configured,c.live,c.backend,c.vpnOff,c.dead,c.exitsKeptLive,c.exitsPaused].join(':');
          }
          var key=connectionKey(), refresh=0;
          body._mqRefresh=function(){
            if(mqBusy || E.busy || body._wpG!==E._navGen) return;
            var notice=box.querySelector('#mq-notice'), next=connectionKey(); if(!notice || next===key) return;
            key=next;
            var asked=++refresh;
            if(!next){ notice.innerHTML=mqNotice(mx,ms); return; }
            mqRead().catch(function(){ return null; }).then(function(x){
              if(asked!==refresh || !screenAlive(notice) || mqBusy) return;
              if(!x || !x.installed){ key=null; x={installed:false}; }
              notice.innerHTML=mqNotice(x,ms);
            });
          };
        }
        function wirePurpose(){
          E.wireSeg('wp-use','data-mq-use',function(v){
            if(mqBusy) return;
            nwDraftSet('mq-use',v);
            if(mx.registered){ rep(); return; }
            box.querySelector('#mq-road').hidden=v==='main';
            box.querySelector('#mq-main-note').hidden=v!=='main';
            box.querySelector('#wp-main').hidden=v!=='main';
            box.querySelector('#wp-exit').hidden=v!=='exit';
          });
        }
        wirePurpose();
        function changePackage(add){
          var mark=E.navMark();
          E.setBusy(true,'меняю компоненты…');
          subPost({action:'pkg_apply',ins:add?'masque':'-',del:add?'-':'masque',mods_gen:add?mx.gen:E.cur.modsGen}).then(function(a){
            if(!a || !a.ok){ E.setBusy(false); rejected(a); return; }
            E.startProtoPoll(rep,mark);
          },function(){ E.startProtoPoll(rep,mark,{reconcile:true,grace:2}); });
        }
        function rejected(a){
          showToast(a && a.msg || 'Роутер не подтвердил действие. Проверьте состояние WARP.',false);
          if(screenAlive(body)) rep();
        }
        box.addEventListener('click',function(ev){
          var b=ev.target, op=b.getAttribute('data-mq');
          if(!op || mqBusy || busyNo() || !screenAlive(body)) return;
          if(op==='remove' || op==='cancel'){
            box.innerHTML=mqView(mx,ms,mr,sel,op==='remove',false,st);
            wireMethods(); wirePurpose();
            nwDraftWire(box);
            return;
          }
          if(op==='done') nwDraftDrop(['mq-removed']);
          if(op==='refresh' || op==='done'){ rep(); return; }
          var params, remove=op==='confirm' || op==='retry';
          if(remove){
            // The warning names the registry's riders. The digest in masque_info may be from a later read.
            params={action:'masque_delete',confirm:'1',id:ms?ms.id:'',riders:mr.map(E.riderKey).join(','),revision:mx.revision||''};
          } else if(op==='speed' && (ms || mx.main)){
            params={action:'masque_speed',id:mx.main?'0':ms.id};
          } else if(op==='connect' || op==='get' || op==='set'){
            var saveOnly=op==='get' && nwDraftGet('mq-use','exit')==='main';
            var name=(saveOnly || op==='set')?'':E.nwVal('mq-rider')||'', host=(E.nwVal('mq-host')||'').trim();
            if(!/^[a-z0-9.-]{1,253}$/i.test(host) || /(^[.]|[.]$|[.][.])/.test(host)){ showToast('Проверьте имя сервера (SNI).',false); return; }
            params={action:'masque_'+op,create:saveOnly?'0':'1',mode:E.nwVal('mq-mode'),sni:host,id:ms?ms.id:'',rider:name};
            if(op==='get') params.consent='1';
            if(name){
              params.rev=(name===fromCard.name && fromCard.rev) || cfgRev(d,'awg',name);
              if(!params.rev){ cfgRevisionMissing(); return; }
            }
          } else if(op!=='install' && op!=='uninstall') return;
          mqBusy=true; b.disabled=true; wpLock(body);
          b.textContent=op==='install'?'Установка компонента…':op==='speed'?'Измерение скорости…':(remove||op==='uninstall')?'Удаление устройства…':'Подождите, роутер проверяет WARP…';
          if(op==='install' || op==='uninstall'){ changePackage(op==='install'); return; }
          subPost(params).then(function(a){
            if(!a || !a.ok){ rejected(a); return; }
            if(!screenAlive(body)) return;
            if(remove){
              nwDraftDrop(['mq-host','mq-mode','mq-rider','mq-use']);
              nwDraftSet('mq-removed',true); changePackage(false);
            } else {
              if(params.rider) nwDraftSet('mq-check',{name:params.rider,rev:params.rev});
              rep();
            }
          },function(){ rejected(); });
        });
        if(mqWorking(mx)) mqPoll(body,rep,0);
      }
      var gb=document.getElementById('wp-get');
      if(gb) gb.addEventListener('click', function(){
        if(gb.disabled) return;
        fBtn=gb; fAlts=null;
        var rs=document.getElementById('wp-rider'), name=use==='exit' && rs ? rs.value : '';
        var args={action:'warp_get', rider:name}, pool=body.querySelector('#wp-get-pool');
        if(method){ args.use=use; args.mode=method.value; args.city=E.nwVal('wp-city'); }
        if(pool && pool.value){
          if(!poolAvailable(pool.value)) return;
          args.action='warp_get_subnet'; args.pool=pool.value;
        }
        if(name){
          args.rev=(name===fromCard.name && fromCard.rev) || cfgRev(d,'awg',name);
          if(!args.rev){ cfgRevisionMissing(); return; }
        }
        job(args, 'получаю WARP');
      });
      body.addEventListener('click', function(ev){
        var b=ev.target; while(b && b!==body && !(b.getAttribute && b.getAttribute('data-wp'))) b=b.parentNode;
        if(!b || b===body || b.disabled) return;
        var v=b.getAttribute('data-wp'), n=b.getAttribute('data-name')||'', dn='«'+cfgDisp('awg', n)+'»';
        // Where the focus goes when this button is gone after its work: the card's first work, the device card's next button.
        // The mark itself is taken by whoever really starts something (job, or the branch that locks or redraws) — a click that
        // ends in «Нет» or in a refusal of the form leaves none behind.
        // A config that has just appeared takes the focus onto «Скопировать конфиг», not «Скрыть»: the next Space of a keyboard
        // threw the one-time config away (review s.130).
        fBtn=b; fAlts=n ? ['[data-wpk="repick:'+selVal(n)+'"]'] : ['#wp-devconf [data-pa="copy"]', '[data-wpk="devhide:"]', '[data-wpk="devtake:"]', '[data-wpk="device:"]'];
        if(v==='cancel'){
          b.disabled=true;
          subPost({action:'warp_cancel',job:b.getAttribute('data-job')}).then(function(a){
            if(!a || !a.ok){ showToast('Проверку уже нельзя остановить. Обновляем результат.',false); rep(); }
          },function(){ showToast('Роутер не подтвердил остановку. Проверьте результат.',false); rep(); });
          return;
        }
        if(v==='choose' || v==='list' || v==='new'){
          nwDraftSet('wp-selected',v==='list' ? selected : (v==='new'?'':n));
          nwDraftSet('wp-dismiss',st.job||'');
          nwDraftSet('wp-focus',true);
          rep();
        }
        else if(v==='mkexit'){
          // The panel's common action: a start that did not happen leaves no mark behind (the previous one comes back), and a
          // request that did not reach the router draws the screen again as an answer does — an unspent mark sent the focus of
          // the NEXT work onto this button, where Space created an exit unasked (review s.123, round 4).
          if(busyNo()) return;
          var exitRev=cfgRev(d,'awg',n);
          if(!exitRev){ cfgRevisionMissing(); return; }
          var was=_wpFoc; wpFocKeep(b, fAlts);
          if(!postAction('slot_add', null, 'создаю выход '+dn, {name:n, rev:exitRev, transport:'awg', config:n, fallback:'main'}, rep, rep)) _wpFoc=was;
        }
        else if(v==='repick'){
          var ps=document.getElementById('wp-pool-'+n), pool=ps && ps.value;
          var params={action:'warp_repick', name:n};
          if(method){ params.mode=method.value; params.city=E.nwVal('wp-city'); }
          if(pool){
            if(!poolAvailable(pool)) return;
            params.action='warp_repick_subnet'; params.pool=pool;
          }
          if(!legacy) job(params, 'подбираю порт WARP');
          else if(pool){
            if(askConfirm('Проверить адреса в подсети '+pool+'.0/24? Если найдётся подходящий адрес, роутер применит его к конфигу '+dn+' и при изменении перезапустит выход.')) job(params, 'подбираю порт WARP');
          } else if(askConfirm('Подобрать порт для '+dn+' заново? Роутер проверит порты, а если нужно — другие адреса и маскировки, пробным ключом — до трёх минут, работающий выход это не трогает. Конфиг изменится, только если его порт больше не проходит, идёт через московский узел Cloudflare, в конфиге прежняя маскировка роутера или низкий Jc (< 8): тогда выход перезапустится.')) job(params, 'подбираю порт WARP');
        }
        else if(v==='reget'){
          // «…и в бэкапе, снятом раньше»: the old registration is given back to Cloudflare — a config restored from an earlier
          // backup comes with a key Cloudflare no longer knows (review s.123, round 3).
          if(askConfirm('Получить '+dn+' заново? Ключ станет новым, прежний перестанет работать — у всех, кто пользовался этим конфигом, и в бэкапе, снятом раньше. Выход перезапустится, дороги через него останутся.')) job({action:'warp_reget', name:n}, 'получаю WARP заново');
        }
        else if(v==='mask'){
          // The text AS TYPED: line breaks and the blanks between tags are the router's to remove (warp.sh mask_norm, one
          // owner). The panel used to turn a line break into a space — and the router refused its text (review s.121).
          var ta=body.querySelector('textarea[data-wpm="'+selVal(n)+'"]'), raw=ta ? String(ta.value||'') : '', tx=raw.trim();
          if(!tx){ showToast('вставьте текст маскировки', false); return; }
          job({action:'warp_mask', name:n, text:b64utf8(tx)}, 'проверяю маскировку WARP', raw);
        }
        else if(v==='maskgen') job({action:'warp_mask', name:n}, 'проверяю маскировку WARP');
        else if(v==='device'){
          // A config that waits would be thrown away by the new job (the router keeps one) — asked first, and by the router's word
          // AT THE CLICK: a screen drawn before another tab's job left its config waiting started the new job without a question
          // (review s.122). «No» on a screen that did not know of it draws the screen again — with the config that waits.
          // EVERY work button is locked while the router is asked (a second work started in that window raced this one), and the
          // work starts only on an ANSWER: a status that did not arrive is «не знаю, ждёт ли конфиг» — starting then threw the
          // waiting config away without the question (review s.123, round 3). «Нет» — the screen is drawn again, unlocked.
          // …and so is a start that did not happen: the panel turned busy while the router was asked, the job said «повторите» —
          // and every work button stayed locked until the screen was left (round 4).
          if(busyNo()) return;
          var mb=b, ma=fAlts;
          wpFocKeep(mb, ma);
          wpLock(body);
          subPost({action:'warp_status'}).then(null, function(){ return null; }).then(function(s){
            if(!screenAlive(body)) return;
            if(!s){ showToast('роутер не ответил — конфиг для устройства не запрошен', false); rep(); return; }
            if(s.state==='running'){ rep(); return; }      // another work started meanwhile — the redraw shows it
            if(s.dev===true && !askConfirm('Получить другой конфиг? Тот, что ждёт на роутере, пропадёт: его никто не забрал.')){ rep(); return; }
            fBtn=mb; fAlts=ma;
            if(!job({action:'warp_device'}, 'получаю WARP для устройства')) rep();
          });
        }
        else if(v==='devtake'){ wpFocKeep(b, fAlts); b.disabled=true; wpDevTake(); }
        else if(v==='devhide'){ wpFocKeep(b, fAlts); _wpDev=null; _wpDevEp=''; rep(); }
        else if(v==='devdirect'){
          // The rule «Маршрутизация» itself makes for an address (the panel's common action) — for the one the ROUTER named. Its
          // answer redraws the screen, and the redraw asks the stores again: the line under the config says what is there now.
          // THE ROUTER IS ASKED FIRST WHETHER A WARP WORK RUNS NOW (as «для устройства» asks whether a config waits): the
          // screen polls only a work it was drawn under, and the watchdog starts picks of its own — the rule's flush of every
          // connection lands on a pick's probe, and the probe reads its lost handshake as «the port is cut». Every work button
          // is locked FROM THE CLICK TO THE REDRAW: the action's answer comes before its redraw, and a second click in that
          // window flushed the whole network a second time (review s.130). Whatever does not start draws the screen again —
          // unlocked, the mark taken here spent by that redraw.
          if(busyNo() || !_wpDevEp) return;
          var de=_wpDevEp;
          wpFocKeep(b, fAlts);
          wpLock(body);
          subPost({action:'warp_status'}).then(null, function(){ return null; }).then(function(s){
            if(!screenAlive(body)) return;
            if(!s){ showToast('роутер не ответил — правило не создано', false); rep(); return; }
            if(s.state==='running'){ rep(); return; }      // a work started meanwhile — the redraw shows it, the button locked
            // The panel turned busy while the router was asked — said, as every other start of this screen says it.
            if(busyNo()){ rep(); return; }
            if(!postAction('dst_bypass', null, 'пускаю WARP устройства из дома напрямую', {cidr:de}, rep, rep)) rep();
          });
        }
        // «Проверить ещё раз» of the line «роутер не ответил»: the same visit's redraw — the config stays, the stores are asked again.
        // Its own button gone with the answer, the focus goes to «Скопировать конфиг», not onto the rule button that has just
        // appeared: a held Enter repeats the click on whatever takes the focus, and that one reconnects the whole network.
        else if(v==='devask'){ wpFocKeep(b, fAlts); rep(); }
      });
      wpDevConfWire();
      // Работа уже идёт (с другой вкладки или до перезагрузки) — экран сразу её подхватывает.
      if(run){ _wpBody=body; warpPoll(body, 0); }
    }, function(){ if(screenAlive(body)) failed(); });
  }
  // «Скопировать конфиг» and «Скачать файлом» of the shown device config — wired by both layouts of the screen (the whole one and
  // the one drawn when the screen's data did not arrive, `failed` of openWarp).
  function wpDevConfWire(){
    var dc=document.getElementById('wp-devconf');
    if(dc) dc.addEventListener('click', function(ev){
      for(var el=ev.target; el && el!==dc; el=el.parentNode){
        var a=el.getAttribute && el.getAttribute('data-pa');
        if(a==='copy'){ copyToClip(_wpDev||'', 'конфиг скопирован'); return; }
        if(a==='dl'){ downloadText('warp-device.conf', _wpDev||''); return; }
      }
    });
  }
  // Take the other device's config from the router (once) and show it in THIS visit of the screen. The router hands its one copy
  // out with the answer: to a visit that is over it is not shown (the card's own promise) — and that is SAID; it used to be taken
  // and lost without a word (review s.122).
  function wpDevTake(){
    var g=E._navGen;
    subPost({action:'warp_dev_take'}).then(function(r){
      var got=!!(r && r.ok && r.conf_b64);
      if(got && g===E._navGen && navShows('cn-warp')){ _wpDev=b64toUtf8(r.conf_b64); _wpDevEp=WP_EP4.test(String(r.ep||'')) ? String(r.ep) : ''; }
      else if(got) showToast('конфиг устройства забран с роутера, но вы ушли с экрана — он не показан: получите новый', false);
      else showToast((r && r.msg)||'конфиг устройства не получен', false);
      navIfShown('cn-warp', openWarp)();
    }, function(){ showToast('роутер не ответил — конфиг устройства не получен', false); navIfShown('cn-warp', openWarp)(); });
  }
  // Опрос работы: шаг роутера — строкой, итог — тостом и перерисовкой (экран показывает, что получилось). Уход с экрана опрос не
  // держит, но и не роняет работу: она идёт на роутере.
  // THE JOB'S END IS THE ROUTER'S WORD: «running» with no live job it turns into an error itself (warp.sh status), so the number of
  // «running» answers has no ceiling — the old one (120) declared a job that still ran a failure, in the words of its own step,
  // and the redraw adopted it again. The ceiling is on answers that did NOT ARRIVE in a row (`miss`, WP_NET_TRIES ≈ a minute): the
  // chain then ends with words and a redraw — it used to end in silence, every button locked (review s.122).
  var WP_NET_TRIES=20;
  // The form of the address the router names with a device config (`ep` of warp_dev_take): an IPv4 literal, nothing else goes
  // into a rule's request.
  var WP_EP4=/^([0-9]{1,3}[.]){3}[0-9]{1,3}$/;
  // The end of a work (`st` — its last status): the words, fresh data, what the tab's OWN job leaves behind, and the redraw.
  function wpJobEnd(st){
    // This tab's own job — by the id it sent with the start (a job started elsewhere, or by hand on the router, carries another or none).
    var mine=!!(st.job && String(st.job)===_wpOwn);
    if(mine) _wpEnd=_wpOwn;
    var ok=(st.state==='done'), dflt=ok ? 'готово' : 'не удалось';
    // An own «для устройства» job whose config NO LONGER WAITS (`dev:false` — the ten minutes passed, or it was taken elsewhere;
    // seen by a tab that returns late): «получен» followed by «уже забран» and a take that can only be refused — one honest
    // line instead (review s.123, round 4). A status without the field (an older router) is taken as before.
    var gone=(ok && mine && st.op==='device' && st.dev===false);
    if(gone){ var gm='конфиг для устройства на роутере уже не ждёт: его забрали или вышли 10 минут — получите новый'; logLine(gm, false); showToast(gm, false); }
    else { var msg=wpMessage(st)||dflt; logLine(msg, ok); showToast(msg, ok); }
    load(true); ovcInvalidate();
    // Сервер поехал через WARP — проверить его сразу: число через дорогу появится без второго нажатия.
    if(ok && st.op!=='device' && st.rider) srvCheck('awg', st.rider);
    // The pick of «Сразу подключить через него» has done its work, and its rider now RIDES the new WARP: the select goes to
    // «никого». Falling back to the address's config, one more «Получить ещё один» registered another WARP and moved that
    // server's road onto it (review s.123, round 3). Only in the visit the job was started in (`_wpOwnG`): a later visit has
    // dropped the pick already and starts from ITS address.
    if(ok && mine && st.op==='get' && _wpOwnG===E._navGen) nwDraftSet('wp-rider', '');
    // A saved masking is no longer a draft — the text THIS tab sent with THIS job, while the field still holds it (`_wpSent`).
    if(ok && mine && st.name && _wpSent!==null && nwDraftGet('wpm-'+st.name, null)===_wpSent) nwDraftDrop(['wpm-'+st.name]);
    // The other device's config: taken from the router ONCE, kept by this tab for this visit; then the screen is drawn with it.
    // Only by the tab whose job it is (`mine`): everybody else is shown «ждёт на роутере» with a button (warpDevHtml).
    if(ok && st.op==='device' && mine && !gone){ wpDevTake(); return; }
    navIfShown('cn-warp', openWarp)();
  }
  function warpPoll(body, miss){
    // Экран ушёл или его опрос забрал новый показ — цепочка кончается (работа идёт на роутере, заход на экран подхватит её).
    if(body!==_wpBody || !screenAlive(body)) return;
    if(document.hidden){ setTimeout(function(){ warpPoll(body, miss); },1500); return; }
    subPost({action:'warp_status'}).then(function(st){
      st=st||{};
      if(body!==_wpBody || !screenAlive(body)) return;
      if(st.state==='running' && body.querySelector('#wp-mode') &&
         (st.job!==body._wpJob || (st.rows && !body.querySelector('#wp-results')))){
        _wpBody=null; navIfShown('cn-warp', openWarp)(); return;
      }
      if(st.state==='running'){ wpStLine(body, st); setTimeout(function(){ warpPoll(body, 0); }, 1500); return; }
      _wpBody=null;
      wpJobEnd(st);
    }, function(){
      if(body!==_wpBody || !screenAlive(body)) return;
      if(miss+1<WP_NET_TRIES){ setTimeout(function(){ warpPoll(body, miss+1); }, 3000); return; }
      _wpBody=null;
      showToast('роутер не отвечает — работа с WARP идёт на нём сама: обновите экран позже', false);
      navIfShown('cn-warp', openWarp)();
    });
  }
  return {openWarp:openWarp, wpDevForget:wpDevForget};
}};
