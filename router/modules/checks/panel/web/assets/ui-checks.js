/* ui-checks.js — screen «Проверка серверов» (`cn-checks`) with the ranking settings. Owned by mod-checks.
   Loaded by uiLoad() of panel.js; the bridge `E`, `code` and the rule about live values — see the header of ui-tasks.js.
   The sweeps themselves and the ranking table stay in panel.js: «Серверы» runs and draws them too. */
document.currentScript.ui={code:'100243', open:function(E){
  var cfgRev=E.cfgRev, chkGet=E.chkGet, cur=E.cur, endpointInapplicable=E.endpointInapplicable, engineMissing=E.engineMissing, esc=E.esc,
      fetchJson=E.fetchJson, fmtAge=E.fmtAge, focusBack=E.focusBack, focusMark=E.focusMark, loadChecks=E.loadChecks, loading=E.loading,
      loadPrefs=E.loadPrefs, logLine=E.logLine, moduleMissing=E.moduleMissing, modulesBusy=E.modulesBusy, moduleScreen=E.moduleScreen,
      nwDraftGet=E.nwDraftGet, nwDraftDrop=E.nwDraftDrop, nwDraftWire=E.nwDraftWire,
      navIfShown=E.navIfShown, noteBox=E.noteBox, qHelp=E.qHelp, openModal=E.openModal, openServers=E.openServers, optTile=E.optTile, postAction=E.postAction,
      PREFS=E.PREFS, rankTable=E.rankTable, REC_FAST=E.REC_FAST, REC_SLOW=E.REC_SLOW, recView=E.recView, screenAlive=E.screenAlive,
      segMark=E.segMark, setPref=E.setPref, showToast=E.showToast, speedAllRun=E.speedAllRun, srvCheckMode=E.srvCheckMode, srvListTake=E.srvListTake,
      srvRunRefuse=E.srvRunRefuse, srvSweepHtml=E.srvSweepHtml, sweepChecks=E.sweepChecks, sweepDelDead=E.sweepDelDead,
      sweepInapplicable=E.sweepInapplicable, sweepSummary=E.sweepSummary, swPost=E.swPost, tkL=E.tkL, tkPost=E.tkPost, TPT_LABEL=E.TPT_LABEL,
      trNow=E.trNow, val=E.val, wireSeg=E.wireSeg;
  // ==== ЭКРАН «ПРОВЕРКА СЕРВЕРОВ» (шаг 3c-3 переноса) ==========================================================
  // Три пробы отвечают на РАЗНЫЕ вопросы и стоят по-разному, а жили в трёх местах: кнопки — на вкладках «Серверов», автопроверка,
  // балансер и «что делать после проверки» — группой «Настроек», а «что значат ✓ и CDN» — только во всплывающей подсказке. Здесь
  // всё это рядом. ПРОВЕРКА ВСЕХ ПРОТОКОЛОВ РАЗОМ живёт только здесь: вкладка «Серверов» проверяет свою вкладку и показывает число
  // у каждого сервера, а отсюда — тот же прогон (`sweepChecks`, тот же кэш на роутере) по всем трём, итог — числами на экране.
  // Сортировки здесь нет: переставлять нечего, списки — на «Серверах».
  // Прогон, запущенный С ЭТОГО экрана: 'all' | 'speed' | ''. Флаги `testSweepRun`/`speedSweepRun` общие на панель и не говорят,
  // ЧЕЙ прогон идёт: доживающий хвост проверки с вкладки «Серверов» (уход её прерывает, но идущие пробы дорисовываются) запер бы
  // кнопки этого экрана без единого слова. Своё — по своему флагу, чужое — тостом при нажатии.
  var _ckRun='', _ckProg='', _ckLast='';
  var CK_PORTS=[10812,10813,10814,10815,10816,10817];
  var CK_AP=[['0','Выкл'],['5','5 мин'],['10','10 мин'],['15','15 мин']];
  // Что известно о серверах СЕЙЧАС — по кэшу проверок (он на роутере, `.srv-checks`) и списку роутера. Числа раздельно: «не
  // отвечает» и «не проверялся» — разные ответы, и отсутствие замера не результат.
  function ckSumHtml(l){
    var h='', now=Math.floor(Date.now()/1000);
    ['awg','xray','hy2','trusttunnel'].forEach(function(t){
      var names=(l[t]&&l[t].servers)||[]; if(!names.length) return;
      var okN=0, dead=0, none=0, nop=0, blk=0, inapplicable=0, endpoint=0, ts=0;
      names.forEach(function(n){
        var c=chkGet(t,n);
        // ✓ без пинга и без скорости — не «рабочий»: выход у Xray на UDP-сети не проверялся (разбор у recView). Заблокированный
        // адрес — не «не отвечает»: сервер жив, не пускает провайдер.
        if(endpointInapplicable(c)) inapplicable++;
        else if(t==='xray' && c && c.scope!=='egress' && c.st!=='blk') endpoint++;
        else if(c && c.st==='ok' && (c.ms!=null || c.mbps!=null)) okN++; else if(c && c.st==='ok') nop++; else if(c && c.st==='blk') blk++; else if(c && c.st==='dead') dead++; else none++;
        if(c && c.ts>ts) ts=c.ts;
      });
      h+='<div class="lrow"><span class="dot'+(okN?'':((dead||blk)?' warn':' off'))+'"></span>'
        + '<div class="grow"><div class="nm">'+TPT_LABEL[t]+'</div>'
        + '<div class="ds"><span>рабочих</span> '+okN+(endpoint?(' · '+tkL('только пинг адреса','endpoint only')+' '+endpoint):'')+(blk?(' · <span>адрес заблокирован</span> '+blk):'')+' · <span>не отвечают</span> '+dead+(nop?(' · <span>без пинга</span> '+nop):'')+(none?(' · <span>не проверялись</span> '+none):'')+(inapplicable?(' · '+esc(trNow(sweepInapplicable(inapplicable)))):'')+'</div></div>'
        + '<span class="chip">'+(ts ? esc(fmtAge(Math.max(0, now-ts))) : 'не проверялись')+'</span></div>';
    });
    return h || '<div class="lempty">серверов пока нет — добавьте их на экране «Серверы и конфиги»</div>';
  }
  // Как ЧИТАЕТСЯ число у сервера — образцы рисует ТОТ ЖЕ `paintRec`, что и у настоящих серверов: легенда, нарисованная своей
  // разметкой, разошлась бы с живой на первой правке цвета или порога.
  function ckLegendHtml(){
    function smp(rec){ var v=recView(rec); return '<span class="srv-ping" title="'+esc(v.tip)+'">'+v.html+'</span>'; }
    return [
      [smp({st:'ok', ms:57, method:'net:443'}), 'зелёное — быстрее '+REC_FAST+' мс, жёлтое — от '+REC_SLOW+'; в скобках то, чем ответил сервер: icmp или порт'],
      [smp({st:'ok', ms:null}), 'Xray на UDP или QUIC: пинга нет, а выход на такой сети не проверяется — в мёртвые не записан, но и не подтверждён'],
      [smp({st:'dead', ms:null}), 'не отвечает или не даёт интернета — пинг мог и врать'],
      [smp({st:'blk', ms:null}), 'напрямую молчит, а через работающий туннель отвечает — сервер жив, не пускает ваш провайдер'],
      [smp({st:'ok', ms:39, via:'4', viaNm:'WARP'}), 'сервер едет по дороге — число меряно через неё'],
      // Amnezia Premium — only when such a subscription is on the router (its servers' number and silence are read differently).
      [smp({st:'ok', ms:64, method:'tun'}), 'сервер Amnezia Premium: его узел на пинг не отвечает, и число — задержка через сам туннель', 'prem'],
      [smp({st:'dead', ms:null, method:'tun'}), 'сервер Amnezia Premium молчит через свой туннель: ключ не везёт — новый берут на экране сервера', 'prem'],
      [smp({mbps:480}), 'мегабиты последнего теста скорости; стоит рядом с пингом через точку'],
      [smp({st:'ok', ms:40, cdn:1}), 'ответил не ваш сервер, а сеть доставки — число к вашему VPS отношения не имеет'],
      ['<span class="lempty">пусто</span>', 'сервер не проверялся: пустое место честнее подписи']
    ].filter(function(x){ return x[2]!=='prem' || E._subPremKnown.length>0; }).map(function(x){ return '<div class="lrow"><div class="grow"><div class="nm">'+x[0]+'</div><div class="ds">'+x[1]+'</div></div></div>'; }).join('');   // образец — именем строки над пояснением (макет)
  }
  function ckBtns(l){
    var all=0, xr=((l.xray&&l.xray.servers)||[]).length;
    ['awg','xray','hy2','trusttunnel'].forEach(function(t){ all+=((l[t]&&l[t].servers)||[]).length; });
    return '<button type="button" class="btn pri" id="ck-all" data-ck="all"'+((_ckRun||!all)?' disabled':'')+'>'+(_ckRun==='all'?esc(_ckProg||'проверяю…'):'Проверить все')+'</button>'
      + (moduleMissing('proto-xray') ? '' : '<button type="button" class="btn" id="ck-speed" data-ck="speed"'+((_ckRun||!xr)?' disabled':'')+'>'+(_ckRun==='speed'?esc(_ckProg||'скорость…'):'Скорость всех')+'</button>');
  }
  function ckProgress(txt){
    _ckProg=txt;
    var rank=document.getElementById('rk-run'); if(rank) rank.disabled=true;
    // Кнопку ищем В ДОКУМЕНТЕ на каждом шаге: перерисовка экрана во время прогона подменяет узел.
    var b=document.getElementById(_ckRun==='speed'?'ck-speed':'ck-all');
    if(b) b.textContent=txt;
  }
  // ПЕРЕРИСОВКА ПОСЛЕ НАСТРОЙКИ ИЛИ ПРОГОНА — с тем списком серверов, что уже в руках: ни настройка, ни прогон его не меняют, а
  // `/cgi-bin/list` на роутере со сотней серверов отвечает ~2,5 с (замер BE7000, 122 сервера) — экран мигал «Загрузкой» на каждом
  // тумблере. Удаление мёртвых список меняет — там полная перерисовка (`openChecks`).
  var _ckList=null;
  function rankMount(body,list){
    var card=body.querySelector('#ck-sched'), table=body.querySelector('#ck-rank'), saving=false, poll=E.screenTimer(body);
    function sw(id,title,ds,on){
      return '<div class="kv swrow"><div class="grow"><div class="k">'+title+'</div><div class="v">'+ds+'</div></div>'
        +'<label class="sw"><input type="checkbox" id="rk-'+id+'" aria-label="'+title+'"'+(on?' checked':'')+'><i></i></label></div>';
    }
    function seg(id,title,opts,v){
      return '<div class="f" style="margin:0;max-width:100%"><label>'+title+'</label><div class="segbar sched" id="rk-'+id+'">'+opts.map(function(x){
        return '<div class="seg'+(String(v)===x[0]?' on':'')+'" data-rk="'+x[0]+'">'+x[1]+'</div>';
      }).join('')+'</div></div>';
    }
    function form(d){
      card.innerHTML=sw('enabled','Проверять ночью','роутер сам, без открытой панели: полная проверка всех серверов, затем тест скорости у лучших',d.enabled)
        +'<div style="display:flex;align-items:end;gap:9px;flex-wrap:wrap;margin:4px 0 10px">'
        +'<div class="f" style="margin:0"><label for="rk-time">Когда</label><div class="inrow"><input id="rk-time" value="'+esc(d.time)+'" style="width:86px" maxlength="5" spellcheck="false"></div></div>'
        +seg('days','Дни',[['daily','Каждый день'],['weekdays','По будням'],['weekly','Раз в неделю']],d.days)
        +seg('top','Скорость — у первых',[['0','0'],['10','10'],['30','30']],d.top)+'</div>'
        +'<div class="wt">После проверки</div><div class="opt optl c3">'
        +optTile('data-mode','rank',d.mode==='rank','i-list','Только рейтинг','ничего не переключать — посмотрю сам')
        +optTile('data-mode','active',d.mode==='active','i-zap','Лучший — активным','внутри текущего протокола, не чаще раза за ночь, если выигрыш подтверждён двумя пробами')
        +optTile('data-mode','reserve',d.mode==='reserve','i-route','Лучший — первым в резерве','при падении сторож перейдёт сначала на него, активный не трогается')+'</div>'
        +sw('home','Делать его домашним','только для «Лучший — активным» у AmneziaWG. Выкл — домашний остаётся вашим выбором',d.home);
      var home=card.querySelector('#rk-home'), time=card.querySelector('#rk-time'), enabled=card.querySelector('#rk-enabled');
      home.disabled=d.mode!=='active';
      function save(field,v){
        if(saving || String(d[field])===String(v)) return;
        var p={}; p[field]=v;
        saving=true; card.inert=true;
        function done(ok){
          saving=false; if(!screenAlive(card)) return;
          card.inert=false;
          if(ok){ d[field]=v; form(d); return; }
          showToast('расписание не записано',false);
          loadRank(true);
        }
        tkPost('ranking_save',p).then(function(r){done(r && r.ok);},function(){done(false);});
      }
      time.onchange=function(){ save('time',time.value.trim()); };
      time.onkeydown=function(e){ if(e.key==='Enter') time.blur(); };
      enabled.onchange=function(){save('enabled',+enabled.checked);};
      home.onchange=function(){save('home',+home.checked);};
      ['days','top'].forEach(function(k){wireSeg('rk-'+k,'data-rk',function(v){save(k,v);});});
      Array.prototype.forEach.call(card.querySelectorAll('[data-mode]'),function(el){
        el.onclick=function(){ save('mode',el.getAttribute('data-mode')); };
        el.onkeydown=function(e){ if(e.key==='Enter'||e.key===' '){e.preventDefault();el.click();} };
      });
    }
    function loadRank(first){
      if(!poll.here() || moduleMissing('mod-checks')) return;
      poll.stop();
      if(document.hidden || !cur.moduleStatus || modulesBusy()){
        if(!document.hidden) E.pkgRecheckWorker();
        poll.after(5000, function(){loadRank(first);}); return;
      }
      fetchJson('/cgi-bin/data?section=ranking').then(function(data){
        if(!poll.here()) return;
        if(document.hidden){ poll.after(0, function(){loadRank(first);}); return; }
        if(!data || data.ok===false || !Array.isArray(data.rows)) throw Error();
        if(!first && !data.running && (data.result==='active' || data.result==='home')){
          return fetchJson('/cgi-bin/list').then(function(l){
            if(poll.here() && l && !l.error && !l.need_login){ srvListTake(l); list=_ckList=l; }
          },function(){}).then(function(){ return data; });
        }
        return data;
      }).then(function(data){
        if(!data || !poll.here()) return;
        if(document.hidden){ poll.after(0, function(){loadRank(first);}); return; }
        if(first) form(data);
        ['ck-all','ck-speed'].forEach(function(id){
          var button=body.querySelector('#'+id);
          if(!button) return;
          if(data.running && !button.disabled){ button.disabled=true; button._rankHeld=true; }
          if(!data.running && button._rankHeld && !_ckRun){ button.disabled=false; button._rankHeld=false; }
        });
        var result=table.querySelector('#rk-result');
        if(!result){
          table.innerHTML='<div id="rk-result"></div><div class="acts" style="justify-content:flex-start;gap:9px;margin-top:11px">'
            +'<button class="btn gh" id="rk-all">Весь рейтинг на «Серверах»</button>'
            +'<button class="btn gh" id="rk-run">Проверить сейчас по тем же правилам</button></div>';
          table.querySelector('#rk-all').onclick=function(){E._srvTabWant='ranking';openServers();};
          table.querySelector('#rk-run').onclick=function(){
            if(!saving && !this.disabled) postAction('ranking_run','Запустить проверку с выбранными настройками? Тест скорости расходует трафик. В режиме «Лучший — активным» роутер может переключить сервер.','Рейтинг',{},function(){loadRank(false);});
          };
          result=table.querySelector('#rk-result');
        }
        result.innerHTML=rankTable(data,list,false);
        table.querySelector('#rk-run').disabled=!!(data.running||data.probing||_ckRun||E.testSweepRun||E.speedSweepRun);
        if(data.running || data.probing || E.testSweepRun || E.speedSweepRun) poll.after(5000, function(){loadRank(false);});
      }).catch(function(){
        if(!poll.here()) return;
        var result=table.querySelector('#rk-result') || table;
        result.innerHTML='<div class="wt">Рейтинг</div><div class="cline" role="status">Не удалось получить рейтинг '
          +'<button type="button" class="btn sm gh">Повторить</button></div>';
        result.querySelector('button').onclick=function(){ this.disabled=true; loadRank(first); };
      });
    }
    loadRank(true);
  }
  function ckRepaint(){ openChecks(true); }
  // `keep` — строго `true`: экран открывают и обработчики событий, и событие вторым смыслом не подменит «взять прежний список».
  function openChecks(keep){
    var fsig=focusMark();   // фокус вернётся на тот же узел после перерисовки (разбор у focusMark)
    var mode=keep===true ? srvCheckMode() : 'full';
    openModal(null, {route:'cn-checks', deck:true});
    if(moduleScreen('mod-checks', 'Установите компонент «Автопроверка, балансер и рейтинг»')) return;
    var body=document.getElementById('modal-body'), t0=Date.now(), rep=navIfShown('cn-checks', ckRepaint); loading(body);
    // ДВА ОТВЕТА: настройки (автопроверка, балансер, «после проверки», адрес пробы) и список серверов (сводка и прогоны). Отказ
    // одного не прячет другое: без настроек — «роутер не сообщил», без списка — «список не получен», а не «серверов нет».
    var lp=(keep===true && _ckList) ? Promise.resolve(_ckList) : fetchJson('/cgi-bin/list').then(null, function(){ return null; });
    // Read the router's records when opening the screen. A sweep updates its own view.
    var cp=(keep!==true && !E.testSweepRun && !E.speedSweepRun && !E.bgSweepRun) ? loadChecks() : Promise.resolve(null);
    Promise.all([loadPrefs(), lp, cp]).then(function(r){
      if(!screenAlive(body)) return;
      var fresh=(E._prefsAt>=t0), l=r[1], lok=!!(l && typeof l==='object' && !l.error && !l.need_login);
      // Список не пришёл — прежний не воскрешаем: перерисовка после тумблера нарисовала бы утренний список как текущий.
      if(lok){ srvListTake(l); _ckList=l; } else if(keep!==true) _ckList=null;
      var h='<div class="vwrap c6 ck45">';
      // Reading only — how the three probes differ and what the numbers mean: under the «?» of the first card, one place for both.
      var guide='<p><b>Чем отличаются три пробы</b></p>'
        + '<div class="tbl ck-guide"><table><thead><tr><th>Проба</th><th>Что отвечает</th><th>Цена</th><th>Кому доступна</th></tr></thead><tbody>'
        + '<tr><td><b>Пинг</b></td><td>сервер вообще отзывается</td><td>доли секунды, трафика нет</td><td>всем протоколам</td></tr>'
        + '<tr><td><b>Реальный выход</b></td><td>через сервер действительно выходит трафик</td><td>2–8 с на сервер</td><td>только Xray</td></tr>'
        + '<tr><td><b>Тест скорости</b></td><td>сколько тянет канал роутер ↔ VPS</td><td>до сотен МБ на сервер, ~12 с</td><td>только Xray</td></tr>'
        + '</tbody></table></div>'
        + '<p>Пинг идёт мимо VPN, чтобы число было честным: сначала TCP-рукопожатие к порту сервера, иначе ICMP или соседний порт 443, 80, 22. Реальный выход поднимает конфиг на временном socks и не трогает активный транспорт — сервер с живым адресом, но мёртвым выходом так не спрячется. Тест скорости качает пробный файл в четыре потока через сервер: это потолок канала роутер ↔ VPS, поэтому число обычно выше, чем покажет телефон.</p>'
        + '<p>Быстрая проверка (TCP) смотрит только доступность адреса. Выход через Xray не проверяется, удаление не предлагается.</p>'
        + '<p>«Полная проверка» проверяет выход через Xray партиями, у остальных протоколов — доступность адреса. «Скорость всех» — только Xray и по одному: каждый сервер качает пробный файл через VPS, это реальный трафик. Уход с экрана прерывает прогон, уже измеренное остаётся. Число у каждого сервера — на экране «Серверы и конфиги».</p>'
        + '<p><b>Как читается результат</b></p><div class="ck-leg">'+ckLegendHtml()+'</div>';
      var sum = !lok ? '<div class="cline">список серверов не получен: роутер не ответил</div>'
              : !E._chkOk ? '<div class="cline">кэш проверок не получен: роутер не ответил</div>'
              : ckSumHtml(l) + (r[2]===false ? '<div class="cline">кэш проверок не обновился: роутер не ответил — числа по прошлому ответу</div>' : '');
      h+='<div class="card wfull"><div class="ct">Проверить сейчас<span class="sp"></span>'
        + (lok ? srvSweepHtml(true)+ckBtns(l) : '')+qHelp(guide,true)+'</div>'
        + (lok ? '' : '<div class="cline">без списка серверов проверять нечего</div>')
        + (_ckLast ? '<div class="cline lead">'+esc(_ckLast)+'</div>' : '')
        + '<div id="ck-sum" aria-label="Что известно сейчас">'+sum+'</div></div>'
        + '<div class="card eq half" id="ck-rank"></div>'
        + '<div class="card eq half" id="ck-sched-card"><div class="wt">Рейтинг по расписанию'
        +   qHelp('<p>Тест скорости качает до сотен МБ через каждый VPS — у провайдера с лимитом трафика ставьте 0. Скорость измеряется только у Xray. Раз в неделю — по понедельникам.</p>'
        +   '<p>«Лучший — активным» перезапускает туннель на пару секунд ночью. Не переключит, если VPN выключен, идёт переключение или выигрыш меньше 20 % скорости (без скорости — 60 мс пинга).</p>')+'</div><div id="ck-sched"></div></div>';
      h+='<div class="card eq third" id="ck-auto"><div class="wt">Автоматически'
        + qHelp('<p>Результаты проверок хранятся на роутере, а не в браузере: открыв панель с телефона, вы видите те же числа. Упавший сервер переключает сторож на роутере — балансер лишь выбирает быстрый из живых и только внутри текущего протокола.</p>')+'</div>';
      if(!fresh) h+='<div class="cline">роутер не сообщил настройки</div>';
      else {
        var ap=PREFS.autoping_min||0, bl=!!PREFS.balancer;
        // Автопроверка — ping-only обход ВСЕХ серверов в фоне, пока открыта вкладка панели (разбор у apTick): реальный выход у
        // 130+ серверов каждые 5 минут — это трафик через VPS, поэтому его делает только кнопка.
        h+='<div class="kv"><div class="grow"><div class="k">Автопроверка серверов</div><div class="v">пинг всех серверов в фоне, пока открыта вкладка панели: при заходе числа уже свежие</div></div></div>'
          + '<div class="segbar sched" id="ck-ap">'+CK_AP.map(function(x){ return '<div class="seg'+(String(ap)===x[0]?' on':'')+'" data-ap="'+x[0]+'">'+x[1]+'</div>'; }).join('')+'</div>'
          // Балансер — надстройка над автопроверкой (без свежих замеров решать не по чему). Упавший сервер чинит не он, а сторож на
          // роутере: он работает всегда, даже когда панель закрыта.
          + '<div class="kv swrow sep"><div class="grow"><div class="k">Сам выбирать лучший сервер</div>'
          +   '<div class="v'+((bl && !ap)?' wr':'')+'">'+((bl && !ap) ? 'не работает: нужна включённая автопроверка' : 'выигрыш от 60 мс, подтверждённый двумя проверками подряд, и не чаще раза в 30 минут — переключение перезапускает туннель')+'</div></div>'
          +   '<label class="sw"><input type="checkbox" id="ck-bal" aria-label="Сам выбирать лучший сервер"'+(bl?' checked':'')+'><i></i></label></div>';
      }
      h+='</div>';
      h+='<div class="card eq third" id="ck-after"><div class="wt">После «Проверить все»</div>';
      if(!fresh) h+='<div class="cline">роутер не сообщил настройки</div>';
      else {
        h+='<div class="kv swrow"><div class="grow"><div class="k">Сортировать по пингу</div><div class="v">после «Проверить все» на вкладке Xray экрана «Серверы и конфиги» рабочие поднимаются наверх внутри своей группы; прогон с этого экрана порядок не меняет</div></div>'
          +   '<label class="sw"><input type="checkbox" id="ck-sort" aria-label="Сортировать по пингу"'+(PREFS.sort_after_test?' checked':'')+'><i></i></label></div>'
          + '<div class="kv swrow"><div class="grow"><div class="k">Удалять мёртвые</div><div class="v">и здесь, и на вкладке Xray «Серверов»: спросит подтверждение со списком · активный сервер (по свежему ответу роутера) не трогается · только Xray</div></div>'
          +   '<label class="sw"><input type="checkbox" id="ck-dead" aria-label="Удалять мёртвые"'+(PREFS.del_dead_after_test?' checked':'')+'><i></i></label></div>';
      }
      h+='</div>';
      // Адрес пробы ВНЕШНЕГО IP через VPN — клетка «IP» в шапке «Обзора» (cgi-bin/ip). Проверкой сервера он не является,
      // и прежняя подпись «URL для теста выхода» обещала обратное; но это проба ТОГО ЖЕ вопроса — «выходим ли мы через сервер».
      h+='<div class="card eq third fill2"><div class="wt">Проба внешнего адреса</div>';
      if(!fresh) h+='<div class="cline">роутер не сообщил настройки</div>';
      else h+='<div class="cline">По этому адресу роутер узнаёт, с какого IP вы выходите через VPN, — клетка «IP» в шапке «Обзора». По умолчанию — IP-литерал Cloudflare: он отвечает и без DNS. Нужен https-адрес, отдающий IP словом или строкой ip=…</div>'
        + '<div class="lnkrow" style="margin:11px 0 0"><input id="ck-egress" class="inp" spellcheck="false" aria-label="Проба внешнего адреса" data-nwd="ck-egress" data-nwgo="ck=egress" value="'+esc(nwDraftGet('ck-egress', PREFS.egress_url))+'"><button type="button" class="btn" data-ck="egress">Сохранить</button></div>';
      h+='</div>';
      body.innerHTML=h+'</div>';
      var checkMode=body.querySelector('#srv-check-mode');
      if(checkMode && mode==='tcp'){
        checkMode.value=mode;
        Array.prototype.forEach.call(body.querySelectorAll('.srv-ckseg .seg'), function(el){ segMark(el, el.getAttribute('data-ck')===mode); });
      }
      nwDraftWire(body);
      rankMount(body,lok?l:null);
      // Сегмент отмечает выбранным сам `wireSeg`; возвращаем отметку на значение РОУТЕРА при любом исходе (разбор у openSubs).
      wireSeg('ck-ap', 'data-ap', function(v){
        if(v===String(PREFS.autoping_min||0)) return;
        // Интервал применяет `loadPrefs` (он зовёт apStart): перерисовка случится, только если экран показан, а таймер обязан
        // смениться и у ушедшего (ревью шага 3c-3, круг 1).
        setPref('autoping_min', v, function(){ loadPrefs(); rep(); });
        Array.prototype.forEach.call(body.querySelectorAll('#ck-ap .seg'), function(e){ segMark(e, e.getAttribute('data-ap')===String(PREFS.autoping_min||0)); });
      });
      // Фокус — ПОСЛЕ wireSeg: `tabindex` сегментам ставит он, а на div без tabindex браузер фокус не ставит — перерисовка теряла
      // фокус на сегменте интервала (поймано ужесточённой моделью DOM стендов, ревью шага 6b).
      focusBack(body, fsig);
      [['ck-bal','balancer'],['ck-sort','sort_after_test'],['ck-dead','del_dead_after_test']].forEach(function(x){
        var el=document.getElementById(x[0]); if(!el) return;
        // Настройки перечитываются и у ушедшего: выключенный балансер иначе продолжал бы переключать серверы из памяти вкладки.
        el.addEventListener('change', function(){ swPost(el, 'set_pref', null, 'сохраняю настройку…', {key:x[1], val:el.checked?'1':'0'}, function(){ loadPrefs(); rep(); }); });
      });
      body.addEventListener('click', function(ev){
        for(var el=ev.target; el && el!==body; el=el.parentNode){
          var a=el.getAttribute && el.getAttribute('data-ck'); if(!a) continue;
          if(a==='all') ckCheckAll(_ckList);
          else if(a==='speed') ckSpeedAll(_ckList);
          else if(a==='egress'){
            var u=val('ck-egress'); if(!u){ showToast('введите URL', false); return; }
            setPref('egress_url', u, function(d){
              if(d && d.ok && nwDraftGet('ck-egress', u).trim()===u) nwDraftDrop(['ck-egress']);
              rep();
            });
          }
          return;
        }
      });
    });
  }
  // Прогон кончился — экран показывает свежую сводку и отпущенные кнопки, но только если он ещё показан.
  function ckDone(msg){ _ckRun=''; _ckProg=''; _ckLast=msg; navIfShown('cn-checks', ckRepaint)(); }
  // ПРОВЕРИТЬ ВСЕ ПРОТОКОЛЫ — по очереди протоколов, внутри протокола — общим пулом `sweepChecks`. По очереди, а не одним списком:
  // имя сервера уникально только внутри протокола (AmneziaWG «de1» и Xray «de1» — разные серверы), а итог пула ключуется именем.
  // Xray без бинаря не проверяем (выход без движка врал бы «недоступен»), но остальное проверяем — и говорим, что пропустили.
  function ckCheckAll(l){
    if(E.busy || _ckRun) return;
    if(E.testSweepRun || E.speedSweepRun){ showToast('идёт групповая проверка — дождитесь окончания',false); return; }
    if(srvRunRefuse()) return;
    var skipX=(moduleMissing('proto-xray') || E.srvBin.xray===false) && srvCheckMode()!=='tcp', groups=[], tot=0, mode=srvCheckMode();
    var recheckNegatives=mode==='full' && !!PREFS.del_dead_after_test;
    ['awg','xray','hy2','trusttunnel'].forEach(function(t){
      var names=((l[t]&&l[t].servers)||[]).filter(function(n){ return !E.isPremSrv(n); });
      if(t==='xray' && l[t] && l[t].meta) names=names.filter(function(n){ return !(l[t].meta[n]||{}).unsupported; });
      if(!names.length || (t==='xray' && skipX)) return;
      groups.push({t:t, items:names.map(function(n){ return {tpt:t, name:n, rev:cfgRev(l,t,n)}; })}); tot+=names.length;
    });
    if(!tot){ showToast(skipX?'движок Xray не установлен на роутере — поставьте в «Компонентах»':'нет серверов для проверки', false); return; }
    var res={}, done=0, gi=0;
    _ckRun='all'; E.testSweepRun=true; E.testSweepAbort=false;
    var picker=document.getElementById('srv-check-mode'); if(picker) picker.disabled=true;
    ckProgress('проверка 0/'+tot);
    var b=document.getElementById('ck-all'); if(b && screenAlive(b)) b.disabled=true;
    var sb=document.getElementById('ck-speed'); if(sb && screenAlive(sb)) sb.disabled=true;
    logLine('→ проверка всех серверов ('+tot+')', null);
    (function next(){
      if(E.testSweepAbort || gi>=groups.length){ finish(); return; }
      var g=groups[gi++], base=done;
      sweepChecks(g.items, CK_PORTS,
        function(dn){ done=base+dn; ckProgress('проверка '+done+'/'+tot); },
        function(okN, msOf, unk, mem, told, inapplicable, dead, unsaved, unanswered){ var nU=0, nM=0, nT=0, u; for(u in unk){ if(mem[u]) nM++; else if(told && told[u]) nT++; else nU++; } res[g.t]={ok:okN, n:g.items.length, unk:nU, mem:nM, told:nT, inapplicable:inapplicable, dead:dead, unsaved:unsaved, unanswered:unanswered}; next(); },mode,recheckNegatives);
    })();
    function finish(){
      E.testSweepRun=false;
      var okAll=0, parts=[];
      groups.forEach(function(g){ var x=res[g.t]; if(!x) return; okAll+=x.ok; parts.push(TPT_LABEL[g.t]+' '+x.ok+'/'+x.n+(x.inapplicable?(' ('+sweepInapplicable(x.inapplicable)+')'):'')+(x.unk?(' (без ответа роутера: '+x.unk+')'):'')+(x.told?(' (не проверено: '+x.told+')'):'')+(x.mem?(' (не проверено, роутеру мало памяти: '+x.mem+')'):'')+(x.unsaved?(' (не сохранено на роутере: '+x.unsaved+')'):'')+(x.unanswered?(' (не ответили при проверке: '+x.unanswered+')'):'')); });
      var m=(mode==='tcp'?'пинг: ответили ':'проверка: рабочих ')+okAll+' из '+tot+(E.testSweepAbort?' (прервано)':'')+(parts.length?(' · '+parts.join(' · ')):'')+(skipX?' · Xray не проверялся: движок не установлен':'');
      m=sweepSummary(m,okAll>0);
      var aborted=E.testSweepAbort;
      ckDone(m);
      // «Удалять мёртвые» — только Xray (у него есть реальный тест выхода) и не после прерванного прогона.
      if(recheckNegatives && PREFS.del_dead_after_test && !aborted && res.xray) sweepDelDead(res.xray.dead, navIfShown('cn-checks', openChecks));
    }
  }
  function ckSpeedAll(l){
    if(E.busy || _ckRun) return;
    if(E.testSweepRun || E.speedSweepRun){ showToast('идёт групповая проверка — дождитесь окончания',false); return; }
    if(srvRunRefuse()) return;   // единственный групповой прогон без этого стража стартовал поверх одиночного (ревью пачки 2, круг 2)
    if(engineMissing('xray')) return;   // скорость — только xray-socks; без бинаря не гоняем
    var names=((l.xray&&l.xray.servers)||[]).filter(function(n){ return !E.isPremSrv(n); });
    if(!names.length){ showToast('нет xray-серверов', false); return; }
    _ckRun='speed';
    if(!speedAllRun(names, ckProgress, ckDone)){ _ckRun=''; return; }
    var b=document.getElementById('ck-all'); if(b && screenAlive(b)) b.disabled=true;
    var sb=document.getElementById('ck-speed'); if(sb && screenAlive(sb)) sb.disabled=true;
  }
  return {openChecks:openChecks};
}};
