/* ui-proton.js — screen «Proton VPN бесплатно» (`cn-proton`). Owned by mod-proton.
   Loaded by uiLoad() of panel.js; the bridge `E`, `code` and the rule about live values — see the header of ui-tasks.js.
   The router keeps the private source. The panel only keeps a new upload in memory until the router has accepted it.
   The search belongs to the router (proton.sh, one at a time): first the way, then the other servers of the list by that way, in turns. While the
   screen is open the next turn starts by itself; `found` of all turns is one list (foundList() of panel.js), its rows are joined by id.
   An engine without `found` (the router is half-way through an update) gives one server: a list of one row that cannot be measured. */
document.currentScript.ui={code:'100243', open:function(E){
  var esc=E.esc, factHtml=E.factHtml, logLine=E.logLine, moduleMissing=E.moduleMissing, showToast=E.showToast, subPost=E.subPost, tkL=E.tkL, trNow=E.trNow;
  // This tab's memory between two visits: its last search with the servers saved from it (row → name), and the search the person has thrown away.
  var mine={job:'', names:{}}, dropped='';
  var PT_ONE='Ключ Proton работает только с одним сервером одновременно';
  var PT_WRONG='Это не файл WireGuard для роутера. Скачайте его на сайте Proton ещё раз и выберите Router.';
  var PT_CANCEL='Роутер не подтвердил остановку. Проверьте результат.';
  // The trace shows whether data passed, without attributing a failed attempt to the ISP.
  var PT_END={
    noexit:['Напрямую не получилось. Нет доступного выхода для проверки', 'Подключите WARP или выберите свежий файл Proton.', 'i-route', 'warp'],
    noanswer:['Через проверенные серверы данные не прошли', 'Выберите свежий файл Proton.', 'i-globe', 'pick'],
    timeout:['Рабочий путь пока не найден', '', 'i-clock', 'find'],
    busy:['Уже идёт другая проверка. Повторите позже', '', 'i-clock', 'find'],
    memory:['Для проверки не хватает памяти. Подключения оставлены как есть', '', 'i-clock', 'find'],
    stopped:['Поиск остановлен. Ничего не сохранено', '', 'i-clock', 'find'],
    inuse:['Этот ключ уже используется', PT_ONE+'.', 'i-shield', 'servers'],
    expired:['Результат устарел. Повторите поиск', '', 'i-clock', 'find'],
    error:['Поиск не удался', 'Проверка прервалась. Повторите попытку.', 'i-ban', 'find']
  };
  var PT_BTN={warp:'Получить WARP', pick:'Выбрать другой файл', find:'Повторить поиск', servers:'Открыть серверы', 'rr-pkg':'Компоненты'};

  // The next turn waits for the router: [heading, explanation].
  var PT_WAIT={busy:['Роутер занят', 'Поиск продолжится сам, когда роутер освободится.'], memory:['Роутеру не хватает памяти', 'Поиск продолжится сам, когда память освободится.']};
  var PT_RETRY=10000;
  var PT_CHANGED='Список обновился. Выберите сервер снова.';

  function openProton(){
    E.openModal(null, {route:'cn-proton', deck:true});
    var body=document.getElementById('modal-body'), tm=E.screenTimer(body), view='', back='';
    // file — {name, uploadName, ep, text}; end — the router's last word on the search; saved — the name of a server saved without a check.
    var file=null, reader=null, note='', uniq=1, saved='', saving=false, noAwg=E.srvBin.awg===false, catalogue=null;
    // job, run — the turn that goes on; wait — the next one starts by itself; rows, names, path, done — what this search has given.
    var job='', run=null, end=null, endExpiry=0, wait=false, starting=false, stopping=false, halted=false, missed=0, again=false;
    var ownSpeed=false, pickedJob='', shownJob='', speedWait=false;
    var rows=[], names={}, path=null, done='', retained=false, sourceName='', sourceRev='', fileBusy=false;
    var pathMode='fallback';
    var countries=new Set(), filter='', picked=false, linking=false, sort='', dir=1, limit=30, ordered=[];
    var filters={linked:['На связи','Connected'], answered:['Ответили','Responded'], measured:['С замером','Measured'], saved:['Сохранённые','Saved'], silent:['Молчат','Silent']};
    var cols={country:['Страна','pt-col-country'], pair:['Сервер','pt-col-pair'], ip:['IP','pt-col-ip'],
      measuredAt:['Проверен','pt-col-measuredAt'], ms:['Отклик','pt-col-ms'], speed:['Скорость','pt-col-speed']};
    var locale=tkL('ru-RU','en-GB'), clockFmt=new Intl.DateTimeFormat(locale,{hour:'2-digit',minute:'2-digit'});
    var dateFmt=new Intl.DateTimeFormat(locale,{day:'numeric',month:'short',hour:'2-digit',minute:'2-digit'});
    var collator=new Intl.Collator(locale,{numeric:true});
    var FACTS=E.factHtml('i-home','Одно подключение на весь дом','Не включайте этот же файл на телефоне или компьютере, иначе связь будет прерываться у обоих.')
      + E.factHtml('i-lock','В файле ваш ключ','Выбирайте его из домашней сети или открыв панель по HTTPS. На экране ключ не показывается.')
      + E.factHtml('i-refresh','Может стать резервом','Если основной сервер перестанет отвечать, роутер может перейти на сохранённый.');
    var L=E.foundList(body, tm, {
      title:'Выберите сервер', one:true, facts:FACTS, kept:kept, row:rowOf, paint:paint, speed:speed,
      speedConsent:function(n,force){ return !stopping && !fileBusy && !saving && E.confirmSpeedTraffic(n,force); },
      lead:'<div class="cline">'+PT_ONE+', поэтому выбрать можно один.</div><div class="cline" id="pt-path"></div><input type="file" accept=".conf" id="pt-again" hidden>',
      pick:function(){ uniq=1; note=''; done=''; paint(); }, busy:function(){ return starting || saving; },
      canSpeed:function(r){ return (retained || !!file) && !fileBusy && !wait && !starting && !stopping &&
        (!run || !run.speed_running && (!retained || run.job===job && (run.found||[]).some(function(hit){ return hit.id===r.id; }))); },
      speedRunning:function(id){ return run && run.speed_running && run.speed_id===id; },
      speedWaiting:function(id){ var s=run||end; return speedWait || s && s.speed_waiting && s.speed_id===id; },
      speedOld:oldRate,
      speedDate:function(r){ return +r.speedAt>0 ? dateFmt.format(new Date(r.speedAt*1000)) : ''; },
      liveSpeed:function(id){ prioritize(id, E.wpJobId()); },
      custom:function(){ return retained; }, controls:controlsHtml(),
      actions:btn('answered','', 'pri')+btn('silent','')+btn('all','Проверить все','gh'),
      tail:'<div class="cline" id="pt-empty" hidden><span>По этим фильтрам серверов нет.</span> <button type="button" class="ilink" data-pt="clear">Сбросить фильтры</button></div>'
        +'<button type="button" class="btn sm gh pt-more" data-pt="more" hidden translate="no"></button>',
      rowAction:function(id){ return '<button type="button" class="act mut pt-re" data-pt-row="'+esc(id)+'" title="Проверить этот сервер ещё раз" aria-label="Проверить ещё раз">'+E.icUse('i-refresh','s','',true)+'</button>'; }
    });
    E.wireCacts(body);

    function q(s){ return body.querySelector(s); }
    function live(){ return !!job || wait; }
    function kept(r){ return !!r.saved || Object.prototype.hasOwnProperty.call(names,r.id); }
    function put(s, h){ var el=q(s), was=el._fs; L.put(el, h); return was!==h; }
    function btn(act, label, cls){ return '<button type="button" class="btn'+(cls?' '+cls:'')+'" data-pt="'+act+'">'+label+'</button>'; }
    function acts(h, tail){ return '<div class="acts">'+h+(tail?'<span class="tiny">'+tail+'</span>':'')+'</div>'; }

    function age(ts){
      if(!(+ts>0)) return ['—',''];
      var d=new Date(+ts*1000), now=new Date(), min=Math.max(0,Math.floor((now-d)/60000));
      if(min<60) return [min<1 ? tkL('сейчас','now') : min+tkL(' мин',' min'), min<1?'':tkL(' назад',' ago')];
      var prev=new Date(now);
      prev.setDate(prev.getDate()-1);
      if(d.toDateString()===prev.toDateString()) return [tkL('вчера','yesterday'),', '+clockFmt.format(d)];
      if(d.toDateString()===now.toDateString()) return [clockFmt.format(d),''];
      return dateFmt.format(d).split(/,?\s(?=\d{2}:\d{2})/).map(function(v,i){ return i?', '+v:v; });
    }
    function isOld(ts){ return !(+ts>0) || Date.now()-ts*1000>600000; }
    function oldRate(r){ return retained && (r.stale || isOld(r.speedAt) || !!r.speed_error || r.speed_busy); }
    function ipHtml(r){ return '<span class="pt-ip mono sens" translate="no">'+esc(r.ip||'—')+'</span>'; }
    function country(r){ return r.country || (r.pair && r.pair!=='file' ? String(r.pair).slice(0,2) : sourceName ? E.srvCountryCode(sourceName) : ''); }
    function controlsHtml(){
      return '<div class="pt-tools"><div class="segbar sm" role="group" aria-label="Фильтры">'+Object.keys(filters).map(function(key){
        return '<button type="button" class="seg" data-pt-filter="'+key+'" translate="no"></button>';
      }).join('')+'</div><div class="srv-country-bar" id="pt-countries"></div>'+btn('batch','Измерить скорость первых 5','gh sm')+'</div>'
        +'<div role="table" aria-label="Сортировка"><div class="pt-head" role="row">'+Object.keys(cols).map(function(key){
          var col=cols[key];
          return (key==='pair'?'<span class="pt-mid" role="presentation">':'')+'<span class="'+col[1]+'" role="columnheader"><button type="button" class="thb" data-pt-sort="'+key+'">'+col[0]+'</button></span>'+(key==='measuredAt'?'</span>':'');
        }).join('')+'</div></div>';
    }
    function sortValue(r, key){
      if(key==='country') return country(r) ? E.srvCountryLabel(country(r)) : null;
      if(key==='pair') return pairText(r.pair) || null;
      if(key==='ip') return r.ip ? E.ipKey(r.ip) : null;
      if(key==='ms') return !r.rank && r.ms!=null ? +r.ms : null;
      return +r[key]>0 ? +r[key] : null;
    }
    function visibleRows(){
      var counts={}, all={linked:0,answered:0,measured:0,saved:0,silent:0}, matches=new Map(), best=0, fastest='', delay=Infinity, quickest='';
      function flagsOf(r){ return {linked:isLinked(r), answered:!r.rank, measured:!r.rank && r.speed>0, saved:kept(r), silent:r.probe==='S'}; }
      var near={linked:0,answered:0};
      rows.forEach(function(r){
        var flags=flagsOf(r); Object.keys(flags).forEach(function(k){ if(flags[k]) all[k]++; });
        if(!countries.size || countries.has(country(r))) Object.keys(near).forEach(function(k){ if(flags[k]) near[k]++; });
      });
      // Until the person picks a filter: all connected servers of the chosen countries in the first stage and until data has passed
      // there, then those that carry data. The server the way was found through has passed data before the first stage begins.
      if(!picked){
        var auto=near.linked && (linking || !near.answered) ? 'linked' : 'answered';
        if(auto!==filter){ filter=auto; ordered=[]; }
      }
      rows.forEach(function(r){
        var cc=country(r), flags=flagsOf(r), id=String(r.id);
        counts[cc]=(counts[cc]||0)+1;
        if((!filter || flags[filter]) && (!countries.size || countries.has(cc))){
          matches.set(id,r);
          if(!r.rank && r.speed>best){ best=r.speed; fastest=id; }
          if(!r.rank && r.ms!=null && r.ms<delay){ delay=r.ms; quickest=id; }
        }
      });
      return {counts:counts, all:all, matches:matches, best:best, fastest:fastest, quickest:quickest};
    }
    function orderRows(matches){
      if(!sort && Array.from(matches.values()).some(function(r){ return !r.rank; })){
        sort=Array.from(matches.values()).some(function(r){ return r.speed>0; }) ? 'speed' : 'ms';
      }
      var tail=Array.from(matches.keys()), known=new Set(ordered);
      // Polling updates cells in place. Only a deliberate change can move existing rows.
      if(ordered.length) tail=ordered.filter(function(id){ return matches.has(id); }).concat(tail.filter(function(id){ return !known.has(id); }));
      else if(sort){
        var cells=new Map(tail.map(function(id){ return [id,sortValue(matches.get(id),sort)]; }));
        tail.sort(function(a,b){
          var x=cells.get(a), y=cells.get(b);
          var cmp=x==null || y==null ? Number(x==null)-Number(y==null) :
            (typeof x==='string' ? collator.compare(x,y) : x-y)*dir*(sort==='speed'?-1:1);
          if(cmp || sort!=='speed') return cmp;
          var m=sortValue(matches.get(a),'ms'), n=sortValue(matches.get(b),'ms');
          return m==null || n==null ? Number(m==null)-Number(n==null) : m-n;
        });
      }
      ordered=tail;
      return tail.map(function(id){ return matches.get(id); });
    }
    // Whatever the second stage says of it, a server that was connected stays under «На связи».
    function isLinked(r){ return !r.rank || !r.stale && (r.probe==='Q' || r.probe==='D'); }
    function speedBatch(list){
      return list.slice(0,limit).filter(function(r){ return !r.rank && (!(r.speed>0) || oldRate(r)); }).slice(0,5).map(function(r){ return String(r.id); });
    }
    function paintControls(on, left){
      var data=visibleRows(), list=orderRows(data.matches), disabled=on || saving || fileBusy || !!L.measuring;
      L.order=sort==='speed' ? 'speed' : 'ms';
      L.paint(list,on,left,{limit:limit,best:data.best,highlight:L.order==='speed'?data.fastest:data.quickest});
      E.sortMark(q('.pt-head'),sort||'ms',dir,'data-pt-sort');
      each('[data-pt-filter]',function(b){
        var key=b.getAttribute('data-pt-filter');
        E.segMark(b,key===filter);
        if(key==='linked') b.hidden=data.all.linked<=data.all.answered && filter!=='linked';
        var text=tkL.apply(null,filters[key])+' · '+data.all[key]; if(b.textContent!==text) b.textContent=text;
      });
      var flags=Object.keys(data.counts).map(function(code){ return {code:code,count:data.counts[code]}; })
        .sort(function(a,b){ return b.count-a.count || a.code.localeCompare(b.code); });
      var box=q('#pt-countries'), menu=box.querySelector('details'), key=JSON.stringify(flags);
      if(box._pt!==key){
        var open=menu && menu.open;
        L.put(box,E.srvCountryBar(null,null,null,countries,flags)); box._pt=key;
        menu=box.querySelector('details'); if(menu) menu.open=!!open;
      }
      each('[data-srv-country]',function(b){
        var yes=countries.has(b.getAttribute('data-srv-country'));
        b.classList.toggle('acc',yes); b.setAttribute('aria-pressed',String(yes));
      });
      if(menu){
        var label=menu.querySelector('summary'); label.classList.toggle('acc',!!countries.size);
        label.textContent=tkL('Страны','Countries')+(countries.size?' · '+countries.size:'')+' ▾';
      }
      q('#pt-empty').hidden=!!list.length;
      var more=q('[data-pt=more]'), n=Math.min(list.length-limit,30);
      more.hidden=n<=0;
      if(n>0) more.textContent=tkL('Показать ещё '+n,'Show '+n+' more');
      q('[data-pt=batch]').disabled=disabled || !speedBatch(list).length;
      [['answered','Перепроверить ответившие','Recheck responding'],['silent','Проверить молчащие','Check silent']].forEach(function(act){
        var b=q('[data-pt='+act[0]+']'); b.setAttribute('translate','no');
        var text=tkL(act[1],act[2])+' · '+data.all[act[0]]; if(b.textContent!==text) b.textContent=text;
        b.disabled=disabled || !data.all[act[0]];
      });
      q('[data-pt=all]').disabled=disabled;
      each('[data-pt-row]',function(b){ b.setAttribute('aria-disabled',String(disabled)); });
    }

    /* ---- what the screen says ---- */
    function pickHtml(){
      return '<p class="fs-lead">У Proton есть бесплатный VPN. Скачайте файл подключения из своего аккаунта, а роутер проверит бесплатные серверы Proton и покажет те, что отвечают.</p>'
        + '<div class="steps"><div class="st"><div class="grow"><b>Войдите в аккаунт Proton</b><div class="ds"><span>Подойдёт бесплатный.</span> <a class="ilink" href="https://account.protonvpn.com/downloads" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">Открыть сайт Proton</a></div></div></div>'
        + '<div class="st"><div class="grow"><b>Скачайте файл WireGuard</b><div class="ds"><span>Раздел Downloads, блок WireGuard configuration, платформа Router.</span> <a class="ilink" href="https://protonvpn.com/support/wireguard-configurations" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">Инструкция Proton</a></div></div></div>'
        + '<div class="st"><div class="grow"><b>Выберите его здесь</b></div></div></div>';
    }
    function dzHtml(){
      return '<div class="dz" id="pt-dz">'+E.DZ_ICON+'<div><span class="btn pri">Выбрать файл .conf</span><div class="dz-hint">или перетащите его на эту карточку</div></div><input type="file" accept=".conf"></div>'
        + (moduleMissing('mod-warp') ? '' : '<div class="cline"><span>Сайт Proton не открывается? Сначала подключите</span> <span class="nbr"><button type="button" class="ilink" data-cact="warp">WARP</button>.</span></div>');
    }
    function fileHtml(){
      var cc=E.srvCountryCode(file.name);
      return '<div class="lrow pt-file"><span class="av" aria-hidden="true" translate="no">'+E.srvCountryFlag(cc)+'</span>'
        + '<div class="grow"><div class="nm sens" translate="no">'+esc(saved ? file.uploadName : file.name)+'</div><div class="ds">'
        + (saved ? '<span>Загруженный файл</span>' : (cc ? '<span translate="no">'+esc(E.srvCountryLabel(cc))+'</span> · ' : '<span>Адрес сервера</span> ')+'<span class="mono sens" translate="no">'+esc(file.ep)+'</span>')
        +'</div></div>'+(saved ? '' : '<button type="button" class="act mut" data-pt="pick">Другой файл</button>')+'</div>';
    }
    function pathHint(){
      put('#pt-path-hint', pathMode==='direct' ? 'Проверим серверы через вашего провайдера.' : 'Если напрямую не получится, проверим доступные выходы.');
    }
    function pathPicker(){
      return '<div class="cline" id="pt-path-label">Путь к Proton</div>'
        + '<div class="segbar sm" id="pt-path-mode" role="group" aria-labelledby="pt-path-label">'
        + '<span class="seg'+(pathMode==='fallback'?' on':'')+'" data-pt-path="fallback">Напрямую, потом через выходы</span>'
        + '<span class="seg'+(pathMode==='direct'?' on':'')+'" data-pt-path="direct">Только напрямую</span></div>'
        + '<div class="cline" id="pt-path-hint"></div>';
    }
    // The router counts attempts within the current turn. Another turn can switch back to direct.
    function stage(now, name, ds, bar){
      return '<div class="st'+(now?' now':'')+'"><div class="grow"><b>'+name+'</b><div class="ds">'+ds+'</div>'+(bar||'')+'</div></div>';
    }
    // The name of a server in the list of Proton: US115 → US‑115. The person's own file has none.
    function pairText(p){ return p && p!=='file' ? String(p).replace(/^([A-Z]{2})(\d+)$/, '$1‑$2') : ''; }
    function pairName(s){ return esc(pairText(s.pair)) || tkL('сервер из файла', 'the server from the file'); }
    function rowOf(r){
      var cc=country(r) || (file ? E.srvCountryCode(file.name) : '');
      var land=cc ? E.srvCountryLabel(cc) : '', nm=pairText(r.pair);
      if(retained){
        var when=age(r.measuredAt);
        return {cc:land ? cc : '', name:esc(land || tkL('Без страны','No country')),
          ds:'<span class="pt-pair">'+esc(nm||tkL('из файла','from the file'))+'</span>'+ipHtml(r)
            +'<span class="pt-age">'+esc(when[0])+'<span>'+esc(when[1]||'')+'</span></span>'};
      }
      return {cc:land ? cc : '', name:esc(land || nm || tkL('Сервер из файла', 'The server from the file')),
        ds:nm ? '<span>'+esc(nm)+'</span>' : '<span>'+tkL('из файла', 'from the file')+'</span>'+(file ? '<span class="fs-from sens">'+esc(file.name)+'</span>' : '')};
    }
    function catalogueHtml(s, cls){
      if(!s || !s.catalogue || s.catalogue==='ready') return '';
      var copy={
        clock:'Ждём синхронизации часов. Пока доступен сервер из файла',
        stale:'Список устарел. Проверим только сервер из файла',
        psk:'В файле есть отдельный ключ для этого сервера. Проверим только его.',
        missing:'Список недоступен. Проверим только сервер из файла',
        invalid:'Список недоступен. Проверим только сервер из файла',
        ledger:'Не удалось записать ход проверки. Проверим только сервер из файла',
        future:'Список недоступен. Проверим только сервер из файла'
      }[s.catalogue];
      if(s.catalogue==='old' && +s.date>0){
        var date=new Date(+s.date*1000).toLocaleDateString(tkL('ru-RU','en-GB'), {day:'numeric', month:'long', timeZone:'UTC'});
        return '<div class="cline" translate="no">'+tkL('Список от '+date+'. Часть адресов могла измениться', 'List from '+date+'. Some addresses may have changed.')+'</div>';
      }
      if(!copy) return '';
      return '<div class="'+(cls||'note2 warn')+'"><span>'+copy+'</span>'+(s.catalogue==='clock' || s.catalogue==='psk' || s.catalogue==='ledger' ? '' :
        ' <button type="button" class="ilink" data-cact="update">Открыть обновление</button>')+'</div>';
    }
    function runHtml(s){
      var via=+s.exit>0, going='<span translate="no">'+(s.step ? tkL('Вариант '+s.step+' из '+s.total+', порт '+s.port, 'Variant '+s.step+' of '+s.total+', port '+s.port) : tkL('Готовимся к проверке…','Getting ready…'))+'</span>';
      if(s.pair){
        var path=via ? tkL(' через выход „'+esc(s.name)+'“', ' through exit “'+esc(s.name)+'”') : tkL(' напрямую', ' directly');
        going='<span translate="no">'+tkL('Проверяем '+pairName(s)+path, 'Testing '+pairName(s)+path)+'</span>';
      }
      // A search over the list has its own bar above: servers asked, not attempts.
      var bar=s.round ? '' : '<div class="fs-run">'+E.updBar(s.step ? 100*s.step/s.total : 3)+'</div>';
      return '<div class="steps">'+stage(!via, 'Напрямую через провайдера', via ? 'Не прошло, пробуем дальше' : going, via ? '' : bar)
        + (pathMode==='direct' || moduleMissing('mod-exits') ? '' : stage(via, via ? '<span>Через выход</span> <span class="sens" translate="no">«'+esc(s.name)+'»</span>' : 'Через ваши выходы', via ? going : 'Понадобится, если напрямую не получится', via ? bar : ''))+'</div>';
    }
    // Until a path is found the router counts the servers asked in this round; the next round asks them all again another way.
    function askedHtml(s, of){
      var n=Math.min(+s.asked||0, of), pc=' · '+Math.floor(100*n/of)+'%';
      return '<div class="cline lead" translate="no">'+(+s.round>1
        ? tkL('Круг '+(+s.round)+', другие порты и маскировка: '+n+' из '+of+pc, 'Round '+(+s.round)+', other ports and masking: '+n+' of '+of+pc)
        : tkL('Проверено серверов: '+n+' из '+of+pc, 'Servers checked: '+n+' of '+of+pc))+'</div>';
    }
    // A search over the list: every server is first asked for a connection, then the connected ones are asked for data.
    function stagesHtml(n, of, links){
      var first=n<of, all=links.length, tested=links.filter(function(r){ return r.probe!=='Q'; }).length, passed=links.filter(function(r){ return !r.probe; }).length;
      function ds(ru, en){ return '<span translate="no">'+tkL(ru,en)+'</span>'; }
      function bar(a, b){ return '<div class="fs-run">'+E.updBar(Math.max(3, 100*a/b))+'</div>'; }
      return '<div class="steps">'
        + stage(first, ds('Связь с сервером', 'Connection'), first ? ds('Проверено '+n+' из '+of+' · на связи '+all, 'Checked '+n+' of '+of+' · connected '+all)
          : ds('На связи '+all+' из '+of, 'Connected '+all+' of '+of), first ? bar(n, of) : '')
        + stage(!first, ds('Передача данных', 'Data transfer'), first && !tested ? ds('Проверим серверы, которые на связи', 'Connected servers come next')
          : ds('Проверено '+tested+' из '+all+' · передают данные '+passed, 'Checked '+tested+' of '+all+' · data passes '+passed), first || !all ? '' : bar(tested, all))
        + '</div>';
    }
    function directMiss(s){ return s.offerExits===true || !retained && !s.more && pathMode==='direct' && /^(noanswer|noexit|timeout)$/.test(s.state); }
    function endHtml(){
      var e=PT_END[end.state==='done' ? 'noanswer' : end.state]||PT_END.error, title=e[0], info=end.msg ? esc(trNow(end.msg)) : e[1];
      if(end.state==='timeout' && +end.servers>0){
        var n=+end.round>1 ? +end.servers : Math.max(+end.checked||0, +end.asked||0);
        title='<span translate="no">'+tkL('Проверили '+n+' из '+(+end.servers)+' серверов. Рабочий путь пока не найден',
          'Checked '+n+' of '+(+end.servers)+' servers. No working path yet')+'</span>';
      }
      if(end.state==='inuse' && end.holder==='main') title='Этот ключ уже используется на основном канале';
      if(end.state==='inuse' && end.holder==='exit'){
        var holder=esc(end.name||'№'+(+end.exit));
        title='<span translate="no">'+tkL('Ключ занят выходом „'+holder+'“. Для поиска сначала отключите этот выход',
          'Exit “'+holder+'” is using this key. Disable the exit before searching')+'</span>';
      }
      if(end.more && !file) info='Чтобы продолжить поиск, выберите тот же файл ещё раз.';
      if(directMiss(end)){
        title='Напрямую пока нет ответа';
        info=E.slotAll.length ? 'Вы можете повторить поиск через доступные выходы.' : '';
      }
      return '<div class="fs-end">'+factHtml(e[2], title, info)+'</div>';
    }
    function endActs(){
      var go=(PT_END[end.state==='done' ? 'noanswer' : end.state]||PT_END.error)[3];
      if(directMiss(end) && E.slotAll.length) return acts(btn('via','Искать и через выходы','pri')+btn('restart','Искать заново','gh'))+(file ? plainHtml() : '');
      if(!file) return acts(btn('pick','Выбрать файл .conf','pri'));
      if(go==='warp' && moduleMissing('mod-warp')) go='rr-pkg';
      return acts((go!=='pick' && go!=='find' ? '<button type="button" class="btn pri" data-cact="'+go+'">'+PT_BTN[go]+'</button>' : btn(go, PT_BTN[go], 'pri'))
          + (go==='find' || go==='servers' ? '' : btn('find', PT_BTN.find, 'gh')))
        + (end.state==='inuse' ? '' : plainHtml());
    }
    function plainHtml(){
      return '<div class="cline">'+(uniq===2 ? btn('plain','Сохранить рядом без проверки','gh sm') : '<button type="button" class="ilink" data-pt="plain">Сохранить без проверки</button>')+'</div>';
    }
    function savedHtml(){
      return '<div class="fs-end ok">'+factHtml('i-shield','Сервер сохранён. Основной канал не изменён',
        '<span class="sens" translate="no">'+esc(E.cfgDisp('awg',saved))+'</span> · <span>Подключение не проверялось.</span> <span>Выберите, для чего он нужен.</span>')+'</div>';
    }
    function nextHtml(){
      function row(ic, k, v, act, label, pri){
        return '<div class="kv"><span class="wp-ic">'+E.icUse(ic,'','',true)+'</span><div class="grow"><div class="k">'+k+'</div><div class="v">'+v+'</div></div>'+btn(act, label, pri?'pri':'')+'</div>';
      }
      return row('i-globe','Основной сервер','весь трафик VPN пойдёт через Proton','main','Сделать основным',true)
        + (moduleMissing('mod-exits') ? '' : row('i-route','Отдельный выход','через Proton пойдут только выбранные сайты или устройства','exit','Создать выход'))
        + '<div class="cline"><button type="button" class="ilink" data-pt="open">Открыть экран сервера</button></div>';
    }
    function paint(){
      var next=!noAwg && !saved && (retained || live() || rows.some(visible)) ? (retained?'kept':'list') : 'start', had=body.contains(document.activeElement);
      if(next!==view){
        if(had && next!=='start') L.hold('#fs-stop,#fs-go,[data-pt=all]'); else if(had) back=1;
        view=next;
        body.innerHTML=next!=='start' ? L.html() : '<div class="vwrap c3"><div class="card w2 eq dz-area" id="pt-main"><div class="wt">Подключить Proton VPN</div>'
          + '<div id="pt-head"></div><div id="pt-say" role="status"></div><div id="pt-do"></div></div>'
          + '<div class="card eq"><div class="wt">Что важно знать</div><div class="wp-how">'+FACTS+'</div></div></div>';
        body.firstChild.addEventListener('click', click);
        if(next!=='start'){
          L.wire();
          q('#pt-again').addEventListener('change', function(ev){ take(ev.target.files); ev.target.value=''; });
        }
      }
      if(next!=='start') paintList(); else paintStart(had);
    }
    function paintStart(had){
      var head, say='', todo;
      if(noAwg){
        head='<div class="fs-end">'+factHtml('i-plus','Сначала нужен компонент AmneziaWG','Через него роутер подключается к серверам WireGuard. План покажет, сколько места он займёт.')+'</div>';
        todo=acts(btn('plan','Открыть план установки','pri'));
      } else if(saved){ head=fileHtml(); say=savedHtml(); todo=nextHtml(); }
      else if(end){ head=file ? fileHtml() : ''; say=endHtml(); todo=endActs(); }
      else if(file){
        head=fileHtml()+'<p class="fs-lead">Сначала роутер проверит связь с серверами Proton, затем передачу данных. Поиск может занять больше получаса. На это время отключите Proton на других устройствах.</p>';
        todo=(E.mayHaveExits() ? pathPicker() : '')+acts(btn('find','Найти серверы','pri'))+plainHtml();
      } else { head=pickHtml(); todo=dzHtml(); }
      put('#pt-head', head);
      put('#pt-say', say+catalogueHtml(end ? (end.catalogue ? end : null) : file && !saved ? catalogue : null)+(note ? '<div class="note2 warn">'+note+'</div>' : ''));
      if(put('#pt-do', todo)){
        if(q('#pt-dz')) E.wireDz(q('#pt-dz'), take, q('#pt-main'));
        if(q('#pt-path-mode')){
          E.wireSeg('pt-path-mode', 'data-pt-path', function(v){ pathMode=v; pathHint(); });
          pathHint();
        }
      }
      if((had || back) && !E.focusOwn()){ var to=q('#pt-do [role=button], #pt-do .btn.pri') || q('#pt-do button:not(:disabled)'); if(to) to.focus({preventScroll:true}); }
      back='';
    }

    /* ---- the search and its list ---- */
    function prioritize(id, attempt){
      var my=job;
      request('speed', {id:id, attempt:attempt}).then(function(r){
        if(job===my && (!r || !r.ok)){ note=esc(trNow(r && r.msg || 'Роутер занят другой проверкой')); paint(); }
      }, function(){ if(job===my){ note=trNow('роутер не ответил'); paint(); } });
    }
    function paintList(){
      var on=live(), s=run||end, seek=on && !wait && s.phase!=='list' && (s.phase==='path' || !rows.length), stop=q('#fs-stop'), go=q('#fs-go');
      var hold=on ? PT_WAIT[wait ? end.state : s.was] : null, of=+s.servers||0, n=Math.min(+s.checked||0, of), title, more='';
      if(!on && document.activeElement===stop && stop.hidden===false && !ownSpeed) L.hold(retained?'[data-pt=all]':'#fs-go');
      stop.hidden=!on && !ownSpeed; stop.disabled=stopping; go.hidden=retained || on; go.disabled=saving || !!L.measuring;
      linking=on && of>1 && n<of;
      if(retained) paintControls(on,of ? of-n : 6); else L.paint(rows.filter(visible), on, of ? of-n : 6);
      if(hold){ title=hold[0]; if(!halted) more='<div class="cline">'+hold[1]+'</div>'; }
      else if(on){ title=seek ? 'Ищем рабочий путь' : 'Идёт поиск'; if(seek) more=runHtml(s); }
      else {
        title=s.state==='done' ? 'Поиск завершён' : s.state==='stopped' ? 'Поиск остановлен' : s.state==='timeout' ? 'Проверены не все серверы' : (PT_END[s.state]||PT_END.error)[0];
        if(s.more && !file) more='<div class="cline">Чтобы продолжить поиск, выберите тот же файл ещё раз.</div>';
        else if(s.msg) more='<div class="cline wr">'+esc(trNow(s.msg))+'</div>';
      }
      var bare=!rows.length && (seek || !!hold), asking=seek && !hold && of>1 && +s.round>0;
      var links=(retained ? s.found||[] : L.rows).filter(function(r){ return r.probe!=='S' && r.probe!=='N' && !r.stale; });
      var counts=of && !bare ? L.checked(n, of) : '', pct=of ? 100*n/of : 0, staged=on && !hold && !asking && of>1 && (n>0 || links.length>0);
      if(staged){ counts=stagesHtml(n, of, links); pct=null; }
      var progress=asking ? askedHtml(s, of) : counts, percent=asking ? 100*(+s.asked||0)/of : on && !seek && !hold ? pct : null;
      if(retained){
        function blocked(act,label){ return '<button type="button" class="ilink" data-pt="'+act+'">'+label+'</button>'; }
        var checked=rows.filter(function(r){ return +r.measuredAt>0; }), last=checked.reduce(function(a,b){ return !a || +b.measuredAt>+a.measuredAt ? b : a; },null);
        var when=last ? age(last.measuredAt).join('') : '', through=(last && last.port>0 ? last : path);
        var way=through && (+through.exit>0 ? '<span>'+tkL('через выход','through exit')+'</span> <span class="sens">«'+esc(through.name||'№'+through.exit)+'»</span>'
          : tkL('напрямую через провайдера','directly through your provider'));
        L.sum('Серверы Proton','<div class="cline lead" translate="no">'+(staged ? way||'' : tkL('Проверено '+checked.length+' из '+rows.length,'Checked '+checked.length+' of '+rows.length)
          +(when?' · '+esc(when):'')+(way?' · '+way:''))+'</div>',percent,staged && !rows.some(function(r){ return !r.rank; }),rows);
        L.put(q('#fs-source'),'<div class="pt-file-line"><span>'+(sourceName ? '<span>Файл</span> <b class="sens" translate="no">'+esc(sourceName)+'</b> <span>хранится только на роутере</span>'
          : 'Файл Proton хранится только на роутере')+'</span>'+blocked('again','Заменить')+blocked('remove','Удалить файл и результаты')+'</div>');
        each('#fs-source button',function(b){ b.setAttribute('aria-disabled',String(on || fileBusy || saving || !!L.measuring)); });
        if(on) more='<div class="wt">'+title+'</div>'+progress+more;
        else if(s.state!=='done' && s.state!=='idle' && !s.msg){
          more=s.offerExits ? '' : '<div class="cline">'+title+'</div>';
        }
        if(s.offerExits && (on || s.msg!=='Напрямую пока нет ответа' || s.more && !file)){
          more+='<div class="cline">Напрямую пока нет ответа</div>';
        }
        if(!on && E.slotAll.length && directMiss(s)) more+=acts(btn('via','Искать и через выходы','pri'));
      } else {
        L.sum(title,progress,percent,bare);
        L.put(q('#fs-source'), file && !on ? '<div class="fs-src"><span>Файл:</span> <b class="sens" translate="no">'+esc(file.name)+'</b>'
          +(L.measuring ? '' : ' · <button type="button" class="ilink" data-pt="pick">изменить</button>')+'</div>' : '');
      }
      if(s.persistError) more+='<div class="cline wr" role="alert">Результаты не записаны на роутер и пропадут после перезагрузки</div>';
      L.put(q('#fs-more'), more+catalogueHtml(s, 'cline')+(note && (retained || on) ? '<div class="cline wr" role="alert">'+note+'</div>' : ''));
      var selected=chosen(), shownPath=selected && selected.exit!==undefined ? selected : path;
      if(job && !starting && !stopping && selected && selected.link && pickedJob!==job+selected.id){
        pickedJob=job+selected.id; prioritize('p'+selected.id, E.wpJobId());
      }
      var road=shownPath && (+shownPath.exit>0
        ? '<span>Путь: через выход</span> <span class="sens" translate="no">«'+esc(shownPath.name||'№'+shownPath.exit)+'»</span>.' : 'Путь: напрямую через провайдера.');
      var settings=selected && +selected.port>0 && (selected.mask==='mask' || selected.mask==='own')
        ? ' <span translate="no">'+tkL('Порт '+(+selected.port)+' · '+(selected.mask==='mask' ? 'маскировка роутера' : 'параметры файла'),
          'Port '+(+selected.port)+' · '+(selected.mask==='mask' ? 'router masking' : 'file settings'))+'</span>' : '';
      L.put(q('#pt-path'), !retained && road && rows.some(visible) ? road+settings : '');
      L.put(q('#fs-save'), barHtml(on));
      each('[data-pt="save"]', function(b){ b.disabled=on || saving || !!L.measuring; });
      L.refocus();
    }
    function visible(r){ return !r.stale || r.probe==='Q' || kept(r); }
    function chosen(){ return rows.find(function(r){ return (retained ? !r.rank && !kept(r) : !r.stale) && L.picked.has(String(r.id)); }); }
    function full(r){ var land=rowOf(r).name, nm=esc(pairText(r.pair)); return land+(nm && nm!==land ? ', '+nm : ''); }
    function barHtml(on){
      var r=chosen(), both='';
      if(!retained && Object.keys(names).length) both='<span class="tiny pt-both">Сохранить можно и другой сервер, но включить одновременно два не получится: ключ у них общий.</span>';
      function bar(text, b, say){ return '<div class="rp-bar"'+(say ? ' role="status"' : '')+'><span class="grow">'+text+both+'</span>'+b+'</div>'; }
      if(r && r.link && (file || on)) return bar(tkL('Перед сохранением нужно проверить передачу данных.', 'Check data transfer before saving.'), '');
      if(r && retained){
        var detail=(r.ip?' · '+ipHtml(r):'')+(r.ms!=null?' · '+r.ms+' '+tkL('мс','ms'):'')+(r.speed>0?' · '+r.speed+' '+tkL('Мбит/с','Mbps'):'');
        return bar('<span translate="no">'+full(r)+detail+'</span>'+(isOld(r.measuredAt) || r.stale ? '<span class="tiny pt-both">Перед сохранением роутер проверит сервер ещё раз.</span>' : ''),
          btn('save',uniq===2?'Сохранить рядом':'Сохранить сервер','pri'));
      }
      if(r && (file || on)) return bar(!on && note ? '<span role="alert">'+note+'</span>' : '<span translate="no">'+tkL('Выбран: ','Selected: ')+full(r)+'</span>'
          + (on ? '. <span>Сохранить можно, когда поиск закончится.</span>' : L.measuring ? '. <span>Сохранить можно, когда замер закончится.</span>' : ''),
        btn('save', uniq===2 ? 'Сохранить рядом' : 'Сохранить сервер', 'pri'));
      if(done) return bar('<b translate="no">'+tkL('Сохранён: ','Saved: ')+full(rows.filter(function(x){ return names[x.id]===done; })[0])+'.</b> <span>Основной канал не изменён.</span>',
        btn('main','Сделать основным','pri')+(moduleMissing('mod-exits') ? '' : btn('exit','Создать выход','gh'))+btn('open','Открыть экран сервера','gh'), true);
      if(retained || on || file || L.measuring) return '';
      return bar(note || 'Чтобы сохранить сервер или измерить скорость, выберите тот же файл ещё раз.', btn('again','Выбрать файл .conf','pri'));
    }

    /* ---- the file ---- */
    function take(files){
      var f=files && files[0]; if(!f || live() || noAwg || saved || fileBusy || saving || L.measuring) return;
      function wrong(){ file=null; note=PT_WRONG; back=1; if(!retained && !rows.length){ end=null; drop(); } else if(!retained) arm(); paint(); }
      reader=null; uniq=1; note='';
      if(!/\.conf$/i.test(f.name) || f.size>8192){ wrong(); return; }
      var rd=reader=new window.FileReader(), was;
      rd.onload=function loaded(){
        if(reader!==rd || !tm.here() || live() || (was && end!==was)) return;
        var resume=!file && end && end.more && end.state!=='stopped';
        if(resume){
          was=end;
          if(!tm.ready(loaded)) return;
          if(Date.now()>=endExpiry){ expire(); return; }
        }
        // The preview can contain only a numeric address, even for an arbitrary file.
        var m=rd.result.match(/^[ \t]*Endpoint[ \t]*=[ \t]*((?:\d{1,3}\.){3}\d{1,3}):(\d{1,5})[ \t]*(?:#[^\r\n]*)?\r?$/im);
        if(!m || !+m[2] || +m[2]>65535 || !m[1].split('.').every(function(o){ return +o<=255; })){ wrong(); return; }
        if(retained){
          var data=E.b64utf8(rd.result); reader=null;
          changeSource('keep',{content:data,name:f.name},f.name); return;
        }
        // A search seen without its file (the screen was opened again) waits for that very file: the router compares them.
        again=!file && !!end && (rows.length>0 || !!end.more);
        if(!again){ end=null; drop(); }
        file={name:f.name.replace(/\.conf$/i,''), uploadName:f.name, ep:m[1]+':'+m[2], text:rd.result}; back=1;
        if(resume) find(was.job); else paint();
      };
      rd.onerror=function(){ if(reader===rd && tm.here()) wrong(); };
      rd.readAsText(f);
    }
    function drop(){ dropped=end && end.job || mine.job || dropped; rows=[]; names={}; path=null; done=''; shownJob=''; ordered=[]; picked=false; L.reset(); mine={job:'', names:names}; }
    function changeSource(verb, fields, name){
      fields=Object.assign({source_rev:sourceRev},fields);
      fileBusy=true; note=''; paint();
      E.vpnRequest(function(signal){ return request(verb,fields,signal); },8000).then(function(r){
        if(!tm.here()) return;
        if(!r || !r.ok){ failed(r); return; }
        drop(); dropped=''; file=null; reader=null; endExpiry=0;
        sourceName=name||'';
        if(verb==='remove'){
          retained=false; end=null; fileBusy=false; back=1; paint(); return;
        }
        refresh();
        function refresh(){
          readStatus(refresh,function(s){ fileBusy=false; finish(s); },function(){return fileBusy;});
        }
      },failed);
      function failed(r){
        if(!tm.here()) return;
        fileBusy=false; note=esc(trNow(r && r.msg || 'Роутер не смог выполнить действие')); paint();
      }
    }
    function pick(){
      var keep=!file && !rows.length ? end : null;
      if(!keep) drop();
      file=reader=null; end=null; note=''; uniq=1; back=1; tm.stop(); paint();
      end=keep;
      q('#pt-dz').click();
    }

    /* ---- the search ---- */
    function request(verb, more, signal){ return subPost(Object.assign({action:'proton_'+verb, job:job}, more), signal); }
    function readStatus(next, use, current){
      if(!current() || !tm.ready(next)) return;
      function retry(){
        if(tm.here() && current()) tm.after(Math.min(10000, 1000*Math.pow(2, ++missed)), next);
      }
      E.vpnRequest(function(signal){ return request('status', ownSpeed ? {job:end.job, attempt:ownSpeed} : null, signal); }, 8000).then(function(s){
        if(!tm.here() || !current()) return;
        if(!s || typeof s.state!=='string'){ retry(); return; }
        // A closing worker or another tab can hold the file's mark back, and Remove / Replace need it.
        if(s.hasSource && !s.sourceRev && s.state!=='running' && !s.speed_running && missed<4){ retry(); return; }
        missed=0; use(s);
      }, retry);
    }
    // What an answer adds: rows are joined by id, so a turn that has not found anything yet takes nothing away.
    function learn(s){
      pathMode=s.pathMode==='direct' ? 'direct' : 'fallback';
      if(s.hasSource || Array.isArray(s.rows)){
        sourceRev=s.sourceRev||'';
        if(file){ sourceName=file.uploadName; file=null; reader=null; }
        if(s.hasSource) sourceName=s.sourceName||'';
        retained=true;
        if(Array.isArray(s.rows) && shownJob!==(s.job||'')){
          if(shownJob && s.continued!==shownJob){
            // The launch snapshot copies the last turn's rows before the worker checks the catalogue.
            if(s.state==='running' && s.job===job && mine.previous===shownJob) return;
            L.picked.clear(); names={}; done='';
          }
          shownJob=s.job||'';
        }
        if(Array.isArray(s.rows)) rows=s.rows.map(function(r){
          if(r.https===true && r.answered===true) return r;
          r.rank=1;
          r.still=true;
          if(r.probe==='Q') r.link=r.stale ? tkL('связь была','previous handshake') : tkL('есть связь','connected');
          else r.blocked=r.https===false ? tkL('не пропускает данные','no data passes') : r.answered===false ? tkL('не отвечает','not responding') : tkL('не проверен','unchecked');
          return r;
        });
        if(s.exit!==undefined && s.phase!=='path') path=s;
        return;
      }
      if(Array.isArray(s.found)) s.found.forEach(function(r){
        if(r.probe){
          r.rank=r.probe==='Q' ? 1 : r.probe==='D' ? 2 : 3;
          if(r.rank===1) r.link=r.stale ? tkL('связь была','previous handshake') : tkL('есть связь','connected');
          else { r.ms=null; r.blocked=r.rank===2 ? tkL('не пропускает данные','no data passes') : tkL('нет связи','no connection'); }
        }
        var i=rows.findIndex(function(x){ return x.id===r.id; });
        if(i<0) rows.push(r); else rows[i]=r;
      });
      else if(s.state==='done' && !rows.length) rows=[{id:'1', pair:s.pair, still:true, old:true}];
      if(s.exit!==undefined && s.phase!=='path' && rows.length) path=s;
    }
    function finish(s){
      job=''; run=null; end=s; note=''; back=1; starting=false; stopping=false; tm.stop();
      if(s.msg==='Установите AmneziaWG') noAwg=true;
      learn(s);
      endExpiry=!retained && (+s.expiresIn>0 ? Date.now()+s.expiresIn*1000 : s.more ? Date.now()+600000 : 0);
      if(!retained && s.state==='expired') rows=rows.filter(kept);
      if(s.more && (retained || file) && !halted && !L.measuring && s.state!=='stopped' && s.state!=='expired'){
        wait=true;
        if(s.state==='timeout'){ if(tm.ready(resume)) { resume(); return; } }
        else tm.after(PT_RETRY, resume);
      } else {
        if(rows.length===1 && !kept(rows[0]) && (!retained || !rows[0].rank)) L.picked.add(String(rows[0].id));
        arm();
      }
      paint();
      function resume(){
        if(end!==s || !wait || stopping || halted || !retained && !file) return;
        if(retained || Date.now()<endExpiry) find(s.job); else expire();
      }
    }
    // The file given again after a return to the screen is not the one of this search: the list stays, the file is asked for once more.
    function other(){ file=null; again=false; note='Это другой файл. Нужен тот, с которым шёл поиск.'; arm(); paint(); }
    // The router keeps a result for a limited time; what is saved stays on the screen.
    function arm(){
      if(retained || !endExpiry) return;
      var left=endExpiry-Date.now();
      if(left>0) tm.after(Math.min(left,2147483647), arm); else expire();
    }
    function expire(){
      endExpiry=0; rows=rows.filter(kept); L.queue=[]; L.measuring=''; wait=false; ownSpeed=false; stopping=false;
      if(end.more && !rows.length && end.state!=='stopped') end.more=false; else end={state:'expired', job:end.job};
      paint();
    }
    function find(previous, scope){
      if(!retained && !file || job || fileBusy || saving || L.measuring) return;
      var was=previous && end, prior=end, till=endExpiry, same=again;
      if(!was && !retained){ rows=[]; names={}; path=null; L.reset(); }
      if(!was && !retained) L.hold('#fs-stop');
      job=E.wpJobId()+E.wpJobId(); mine={job:job, names:names, previous:previous};
      run=was ? Object.assign({}, was, {was:was.state, phase:rows.length ? 'list' : ''}) : {};
      end=null; endExpiry=0; note=''; uniq=1; missed=0; done=''; wait=false; starting=true; halted=false; again=false; back=1; paint();
      var my=job;
      if(!was) logLine(tkL('→ поиск серверов Proton','→ looking for Proton servers'), null);
      var fields={path_mode:pathMode};
      if(scope){ fields.scope=scope; fields.previous=shownJob; }
      else { fields.sweep='1'; fields.previous=previous||''; if(file){ fields.content=E.b64utf8(file.text); if(!previous) fields.name=file.uploadName; } }
      request(scope?'rewalk':'start',fields).then(function(r){
        if(!tm.here() || job!==my) return;
        if(r && r.ok){ starting=false; if(halted) stop(); else paint(); poll(); return; }
        if(r && r.code===14){ listChanged(); return; }
        var code=r && r.code, left=till-Date.now(), state=code===5 ? 'busy' : code===12 ? 'expired' : 'error';
        if(retained){ finish(Object.assign({},prior,{state:state,more:false,msg:r && r.msg,pathMode:pathMode})); return; }
        if(!was || left<=0){ finish({state:state, msg:r && r.msg, pathMode:pathMode}); return; }
        mine.job=was.job;
        if(code===12 && same){ file=null; finish(Object.assign({}, was, {expiresIn:left/1000})); other(); return; }
        finish(Object.assign({}, was, {state:state, expiresIn:left/1000, msg:r && r.msg, more:code===5}));
        if(halted && code===5){ wait=true; stopWaiting(); }
      }, function(){ if(tm.here() && job===my) finish(Object.assign({},retained && prior,{state:'error', more:false, job:retained && prior ? prior.job : was ? was.job : my, pathMode:pathMode})); });
    }
    function poll(){
      var my=job;
      readStatus(poll, function(s){
        if(s.job!==my){
          if(s.interruptedJob===my && s.state==='error'){ mine.job=s.job; finish(s); return; }
          if(retained && s.hasSource && s.state!=='running'){ finish(s); return; }
          if(!retained) rows=rows.filter(kept);
          finish({state:s.state==='running' ? 'busy' : 'error', pathMode:pathMode});
          return;
        }
        if(s.state!=='running'){ finish(s); return; }
        learn(s); run=s; paint(); tm.after(1000, poll);
      }, function(){ return job===my; });
    }
    // The worker decides whether the stop won the race with a result: the next status says it.
    function stop(){
      if(ownSpeed){
        L.queue=[]; stopping=true; paint();
        if(!starting) cancelSpeed(end.job);
        return;
      }
      halted=true;
      if(wait){ stopWaiting(); return; }
      stopping=true; paint();
      if(starting) return;
      var my=job;
      function refused(r){
        if(!tm.here() || job!==my) return;
        stopping=false; note=r && r.msg ? esc(trNow(r.msg)) : ''; paint();
      }
      request('cancel').then(function(r){ if(!r || !r.ok) refused(r); }, refused);
    }
    function stopWaiting(){
      var my=end.job;
      stopping=true; tm.stop(); paint();
      E.vpnRequest(function(signal){ return request('cancel', {job:my}, signal); }, 8000).then(refresh, refresh);
      function refresh(r){
        if(!tm.here() || !wait || end.job!==my) return;
        readStatus(function(){ refresh(r); }, function(s){
          if(s.job===my && !s.more){ wait=false; finish(s); return; }
          if(!retained && s.job===my && +s.expiresIn>0) endExpiry=Date.now()+s.expiresIn*1000;
          stopping=false; note=esc(trNow(r && r.msg || PT_CANCEL)); arm(); paint();
        }, function(){ return wait && end.job===my; });
      }
    }

    /* ---- speed: a turn of its own, the rows and the search stay as they are ---- */
    function speed(id){
      if(endExpiry && Date.now()>=endExpiry){ expire(); return; }
      var my=retained ? shownJob : end.job, until=Date.now()+90000;
      function refused(r){
        if(!tm.here() || !end || end.job!==my) return;
        starting=false; stopping=false; ownSpeed=false; speedWait=false; L.queue=[]; L.measuring='';
        if(r && r.code===14){ listChanged(); return; }
        if(!retained && r && r.code===12){ if(again) other(); else expire(); return; }
        showToast(r ? (r.code===5 ? 'Роутер занят другой проверкой' : r.msg||'Роутер не смог выполнить действие') : 'роутер не ответил', false);
        arm(); paint();
      }
      starting=true; ownSpeed=E.wpJobId(); missed=0; tm.stop();
      var turn={job:my, id:id, attempt:ownSpeed};
      function current(){ return tm.here() && end && end.job===my && ownSpeed===turn.attempt && L.measuring===id; }
      function send(verb, fields){
        return E.vpnRequest(function(signal){ return request(verb, fields, signal); }, 8000);
      }
      function uncertain(){ started(); }
      function admit(){
        if(!current() || !tm.ready(admit)) return;
        if(stopping){ starting=false; stopping=false; ownSpeed=false; speedWait=false; L.measuring=''; arm(); paint(); return; }
        send('speed', turn).then(function(r){
          if(!current()) return;
          if(r && r.code===5 && (stopping || Date.now()<until)){ speedWait=true; tm.after(1000, admit); paint(); return; }
          if(r && r.needsSource && !retained) resumeUpload(); else started(r);
        }, uncertain);
      }
      paint(); admit();
      function resumeUpload(){
        if(!current() || !tm.ready(resumeUpload)) return;
        if(stopping || !file || endExpiry && Date.now()>=endExpiry){
          starting=false; ownSpeed=false; stopping=false; L.queue=[]; L.measuring='';
          arm(); paint(); return;
        }
        send('start', Object.assign({content:E.b64utf8(file.text)}, turn)).then(started, uncertain);
      }
      function started(r){
        if(!current()) return;
        if(r && r.ok===false){ refused(r); return; }
        if(stopping && !tm.ready(function(){ started(r); })) return;
        starting=false; again=false; speedWait=false;
        if(stopping) cancelSpeed(my);
        trackSpeed(!r || r.ok!==true);
      }
    }
    function cancelSpeed(my){
      var attempt=ownSpeed;
      function refused(r){
        if(!tm.here() || !end || end.job!==my || ownSpeed!==attempt) return;
        stopping=false; showToast(r && r.msg || PT_CANCEL, false); paint();
      }
      E.vpnRequest(function(signal){ return request('cancel', {job:my, attempt:attempt}, signal); }, 8000).then(function(r){
        if(!r || !r.ok) refused(r);
      }, refused);
    }
    function trackSpeed(uncertain){
      var my=end.job;
      function measured(){
        readStatus(measured, function(s){
          if(s.job!==my || s.state==='expired'){
            if(!retained){ expire(); return; }
            ownSpeed=false; stopping=false; L.queue=[]; L.measuring=''; finish(s); note=esc(trNow(PT_CHANGED)); paint(); return;
          }
          learn(s);
          end=s;
          if(!retained && +s.expiresIn>0) endExpiry=Date.now()+s.expiresIn*1000;
          if(uncertain){
            uncertain=false;
            if(!s.speed_running){ tm.after(1200, measured); paint(); return; }
          }
          if(s.speed_running && !s.speed_owned && (ownSpeed || String(s.speed_id)!==L.measuring)){
            ownSpeed=false; stopping=false; L.queue=[];
          }
          L.measuring=s.speed_running ? String(s.speed_id||L.measuring) : '';
            while(L.queue.length && rows.some(function(r){ return String(r.id)===L.queue[0] && r.speed>0 && !oldRate(r); })) L.queue.shift();
          if(s.speed_running) tm.after(1200, measured);
          else { ownSpeed=false; stopping=false; arm(); }
          paint(); L.next();
        }, function(){ return end && end.job===my && !!L.measuring; });
      }
      paint(); measured();
    }

    /* ---- saving and after it ---- */
    function save(tested){
      if(saving || fileBusy) return;
      if(E.busy){ note='Роутер занят. Повторите сохранение через минуту.'; paint(); return; }
      var r=tested ? chosen() : null, m=r && /^([A-Z]{2})(\d+)$/.exec(r.pair||''), changed=false;
      if(tested && (!r || r.probe || !retained && r.stale)) return;
      note=''; back=1; saving=true;
      L.hold('#fs-save .btn.pri');
      E.setBusy(true, 'Сохраняю сервер…');
      each('[data-pt],#fs-go', function(b){ b.disabled=true; });
      // A server of the list is saved under its own name: several of them stand side by side on «Серверы».
      E.sendConfig('awg', m ? 'Proton-'+m[1]+'-'+m[2] : 'Proton-Free', file ? E.b64utf8(file.text) : '', '', uniq, 'proton', r ? (retained ? shownJob : end.job) : '', r && !r.old ? r.id : '').then(function(d){
        if(d && d.code===14){ changed=true; return; }
        if(d && d.code===409){ uniq=2; note='Сервер с таким именем уже есть. Новый можно сохранить рядом, прежний останется.'; return; }
        if(d && d.ok && E.RE_CFG_NAME.test(d.name||'')){
          uniq=1; again=false; logLine(tkL('сервер сохранён: ','server saved: ')+d.name, true); E.ovcInvalidate();
          if(!r){ saved=d.name; file.text=''; end=null; dropped=mine.job; return; }
          names[r.id]=done=d.name; L.picked.clear();
          if(r.old) dropped=end.job;
          return;
        }
        note=esc(trNow((d && d.msg) || 'Не удалось сохранить сервер'));
        if(!retained && d && d.msg==='Результат проверки устарел. Найдите рабочий путь снова.'){ note=''; if(again) other(); else if(r) expire(); }
      }, function(){ note='Не удалось сохранить сервер'; }).then(function(){
        saving=false; E.setBusy(false);
        if(!tm.here()) return;
        if(changed){ listChanged(); return; }
        each('[data-pt],#fs-go', function(b){ b.disabled=false; });
        paint();
      });
    }
    function listChanged(){
      job=''; run=null; wait=false; starting=false; stopping=false; speedWait=false; ownSpeed=false; L.reset();
      if(!end) end={state:'idle', job:shownJob};
      note=esc(trNow(PT_CHANGED)); paint();
      reopen(true);
    }
    function each(s, fn){ Array.prototype.forEach.call(body.querySelectorAll(s), fn); }
    function makeMain(){
      E.fetchJson('/cgi-bin/list').then(function(d){
        if(!tm.here()) return;
        var name=saved||done; E.srvListTake(d); E.activateServer('awg', name, true, d.subs, E.cfgRev(d,'awg',name));
      }, function(){ showToast('роутер не ответил', false); });
    }
    function click(ev){
      var c=ev.target.closest('[data-pt-filter],[data-pt-sort],[data-srv-country]');
      if(c && retained){
        var f=c.getAttribute('data-pt-filter'), k=c.getAttribute('data-pt-sort'), cc=c.getAttribute('data-srv-country');
        if(f){ filter=filter===f?'':f; picked=true; }
        if(k){ dir=sort===k ? -dir : 1; sort=k; }
        if(cc!==null){ if(countries.has(cc)) countries.delete(cc); else countries.add(cc); }
        limit=30; ordered=[]; paint(); return;
      }
      var row=ev.target.closest('[data-pt-row]');
      if(row){ if(row.getAttribute('aria-disabled')!=='true') find('',row.getAttribute('data-pt-row')); return; }
      var b=ev.target.closest('[data-pt],#fs-stop,#fs-go'), a=b && !b.disabled && (b.getAttribute('data-pt')||b.id);
      if(b && b.getAttribute('aria-disabled')==='true') return;
      if(a==='answered' || a==='silent' || a==='all') find('',a);
      else if(a==='more'){
        var from=limit; limit+=30; paint();
        var next=q('#fs-rows').children[from]; if(next) (next.querySelector('.fs-ck:not([hidden]):not(:disabled)')||next.lastElementChild).focus({preventScroll:true});
      }
      else if(a==='clear'){ filter=''; picked=true; countries.clear(); limit=30; ordered=[]; paint(); q('[data-pt-filter]').focus(); }
      else if(a==='batch') L.measure(speedBatch(L.rows),true);
      else if(a==='remove'){
        if(E.askConfirm(tkL('Удалить файл Proton и результаты с роутера?','Delete the Proton file and its results from the router?'))) changeSource('remove');
      }
      else if(a==='find' && !end) find();
      else if(a==='via'){ pathMode='fallback'; if(retained) find('','all'); else if(file) find(); else pick(); }
      else if(a==='find' || a==='restart' || a==='fs-go'){
        if(!file) pick();
        else if(E.mayHaveExits()){ drop(); end=null; note=''; back=1; tm.stop(); paint(); }
        else find();
      }
      else if(a==='fs-stop') stop();
      else if(a==='pick') pick();
      else if(a==='again') q('#pt-again').click();
      else if(a==='save') save(true);
      else if(a==='plain') save(false);
      else if(a==='plan') E.openPackages(false, 'awg');
      else if(a==='main') makeMain();
      else if(a==='exit') E.openExits(saved||done);
      else if(a==='open') E.srvScrGo('awg', saved||done);
    }
    paint();
    if(!noAwg) request('catalogue').then(function(s){
      if(tm.here() && s && s.catalogue){ catalogue=s; if(file && !live() && !end) paint(); }
    }, function(){});
    if(!noAwg) E.refreshEnabledSlots(tm.here).then(function(){
      if(tm.here() && !live() && (file || end)) paint();
    });
    function reopen(changed){
      readStatus(function(){ reopen(changed); }, function(s){
        if(s.hasSource || Array.isArray(s.rows)){
          if(s.state==='running'){ job=s.job; run=s; learn(s); paint(); poll(); }
          else {
            if(s.speed_running) L.measuring=String(s.speed_id||'');
            finish(s);
            if(changed){ note=esc(trNow(PT_CHANGED)); paint(); }
            if(L.measuring) trackSpeed();
          }
          return;
        }
        if(!s.job || s.job===dropped) return;
        if(s.state!=='running' && !(s.found||[]).length && !(s.state==='done' && !Array.isArray(s.found)) && !s.more){
          pathMode=s.pathMode==='direct' ? 'direct' : 'fallback';
          if(directMiss(s)) finish(s);
          return;
        }
        if(s.job===mine.job) names=mine.names; else mine={job:s.job, names:names};
        if(s.state!=='running'){
          if(s.speed_running) L.measuring=String(s.speed_id||'');
          finish(s);
          if(L.measuring) trackSpeed();
          return;
        }
        job=s.job; run=s; learn(s); paint(); poll();
      }, function(){ return !live() && !file; });
    }
    if(!noAwg) reopen();
  }
  return {openProton:openProton};
}};
