/* ui-tasks.js — screens «Задачи» (`rr-tasks`, `rr-task/<id>`, `rr-task-new`, a foreign cron line) and «Уведомления» (`pn-notify`).
   Owned by mod-tasks: a router without the module has no such file, and the panel does not ask for it.
   Loaded by uiLoad() of panel.js. `E` is the shell's bridge: names taken into the list below never change there; what does change
   (`E.LANG`, `E._navGen` …) is read through `E` each time — a copy would freeze the moment of loading.
   `code` = CODE of VERSION (C10): the shell refuses a chunk of another release. What the home card «Задачи» also uses stays in panel.js. */
document.currentScript.ui={code:'100243', open:function(E){
  var askConfirm=E.askConfirm, b64toUtf8=E.b64toUtf8, b64utf8=E.b64utf8, CHEV=E.CHEV, copyToClip=E.copyToClip, cronSay=E.cronSay, dvSeg=E.dvSeg,
      esc=E.esc, fetchJson=E.fetchJson, focusMark=E.focusMark, icUse=E.icUse, loading=E.loading, lrowGo=E.lrowGo, moduleMissing=E.moduleMissing,
      moduleScreen=E.moduleScreen, navIfShown=E.navIfShown, navReplace=E.navReplace, navShows=E.navShows, navSplit=E.navSplit, navUp=E.navUp,
      noteBox=E.noteBox, qHelp=E.qHelp, nwDirtyShow=E.nwDirtyShow, nwDraftDrop=E.nwDraftDrop, nwDraftGet=E.nwDraftGet, nwDraftWire=E.nwDraftWire,
      nwFocusBack=E.nwFocusBack, nwVal=E.nwVal, openModal=E.openModal, pnErrHtml=E.pnErrHtml, pnErrText=E.pnErrText, pnKv=E.pnKv, pnSw=E.pnSw,
      postAction=E.postAction, screenAlive=E.screenAlive, segMark=E.segMark, showToast=E.showToast, svcLastText=E.svcLastText, swPost=E.swPost,
      TK_LIST_URL=E.TK_LIST_URL, tkDows=E.tkDows, tkEnd=E.tkEnd, tkInt=E.tkInt, tkL=E.tkL, tkPost=E.tkPost, tkSec=E.tkSec, tkTaskRow=E.tkTaskRow,
      tkTime=E.tkTime, tkWhen=E.tkWhen, tkWhenText=E.tkWhenText, trNow=E.trNow, wireCacts=E.wireCacts, wireSeg=E.wireSeg;
  // Enodia's own lines: name, what it does, the door (cardGo action) where its schedule IS changed.
  var TK_OURS={'heal.sh':['Самовосстановление','после перезагрузки поднимает всё обратно, дальше молчит'],
    'watchdog.sh':['Сторож','следит за туннелем и уводит на резерв'], 'traffic-acct.sh':['Учёт трафика',''],
    'web-ui.sh':['Панель','поднимает панель, если она упала'],
    'iplist-update.sh':['Обновление списков','меняется в «Источниках списков»','sources'],
    'server-ranking.sh':['Рейтинг по расписанию','меняется в «Проверке серверов»','checks','mod-checks'],
    'subs-update.sh':['Обновление подписок','меняется в «Подписках»','subs','mod-subs']};
  // Foreign lines the panel recognises: their badge and the warning that also goes into the delete question.
  var TK_KNOWN=[{re:/\/etc\/crontabs\/patches\/ssh_patch\.sh/, badge:'держит SSH', ds:'без неё SSH закроется после перезагрузки'}];
  function tkKnown(line){ for(var i=0;i<TK_KNOWN.length;i++) if(TK_KNOWN[i].re.test(line)) return TK_KNOWN[i]; return null; }
  var _tkTab=0, _tkFor=[], _tkRaw=null, _tkRawRev='';
  var TK_TRIG={sched:['по расписанию','on schedule'], boot:['при загрузке','at boot'], manual:['вручную','manually']};
  function tkTrig(t){ var w=TK_TRIG[t]||TK_TRIG.manual; return tkL(w[0], w[1]); }
  function tkParse(line){   // a crontab line → {off, f:[5], cmd} or null
    var l=String(line||''), off=false;
    if(/^\s*#/.test(l)){ off=true; l=l.replace(/^\s*#\s*/, ''); }
    var m=/^\s*(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.+)$/.exec(l);
    return m ? {off:off, f:[m[1],m[2],m[3],m[4],m[5]], cmd:m[6]} : null;
  }
  function tkLabel(cmd){   // «led_ctl led_on ethled» out of «/usr/sbin/led_ctl led_on ethled> /dev/null 2>&1»
    var c=String(cmd||'').replace(/^.*&&\s*/, ''), w=c.split(/\s+/), out=[];
    if(!w.length || !w[0]) return c.slice(0, 40);
    out.push(w[0].replace(/^.*\//, '').replace(/[>|<`].*$/, ''));
    for(var i=1;i<w.length && out.length<3;i++){
      var x=w[i];
      if(/^-/.test(x)) continue;
      if(/^[\/>|<`$&]/.test(x) || /^\d*>/.test(x)) break;
      x=x.replace(/[>|<`].*$/, '');
      if(!/^[A-Za-z0-9_.-]+$/.test(x)) break;
      out.push(x);
      if(w[i].indexOf('>')>=0) break;
    }
    return out.join(' ') || c.slice(0, 40);
  }
  function openTasks(background){
    background=background===true;
    var fsig=focusMark();
    if(!background) openModal(null, {route:'rr-tasks', deck:true});
    if(moduleScreen('mod-tasks')) return;
    var body=document.getElementById('modal-body'), rep=navIfShown('rr-tasks', openTasks);
    if(!background) loading(body);
    function current(){ return screenAlive(body) && (!background || _tkTab===0); }
    function failed(message){
      if(!current()) return;
      if(background && body._tkListPoll){
        var status=body.querySelector('#tk-list-note');
        if(status){
          status.innerHTML=message+' <button type="button" class="btn sm gh">Повторить</button>';
          status.hidden=false;
          status.querySelector('button').onclick=function(){ this.disabled=true; openTasks(true); };
        }
      }else body.innerHTML=pnErrHtml('tk-list', 'Задачи', message);
    }
    fetchJson(TK_LIST_URL).then(function(d){
      if(!current()) return;
      if(!d || d.ok!==true || !Array.isArray(d.tasks)){ failed((d && d.msg) ? esc(trNow(String(d.msg))) : pnErrText(null)); return; }
      var scroll=background ? window.pageYOffset : null;
      if(background) fsig=focusMark();
      _tkFor=Array.isArray(d.foreign) ? d.foreign : [];
      body.innerHTML=tkListHtml(d);
      body._paintLang=function(){ tkListPaintLang(body, d); };
      nwFocusBack(body, fsig);
      tkListWire(body, d, rep);
      if(scroll!==null) window.scrollTo(0,scroll);
    }, function(e){ failed(pnErrText(e)); });
  }
  function tkListPaintLang(body, d){
    if(!body.querySelector('#tk-mine')) return; // the crontab tab owns an editable draft
    var sel='.ds[translate="no"], .nm span[translate="no"]';
    var next=document.createElement('div'); next.innerHTML=tkListHtml(d);
    var labels=next.querySelectorAll(sel);
    Array.prototype.forEach.call(body.querySelectorAll(sel), function(el, i){
      // Only the leading text is localized. A foreign crontab row also holds its literal command.
      var from=labels[i] && labels[i].firstChild, to=el.firstChild;
      if(from && to && from.nodeType===3 && to.nodeType===3 && from.nodeValue!==to.nodeValue) to.nodeValue=from.nodeValue;
    });
  }
  function tkListHtml(d){
    var h='<div class="vwrap c3">'
      + noteBox('<b>Задачи выполняются с правами root и без проверок:</b> ошибочный скрипт или правка чужой строки могут нарушить работу роутера, VPN или интернета. Отвечаете за них вы.', 'bad')
      + '<div class="row wfull" style="gap:9px;flex-wrap:wrap;justify-content:flex-start"><div class="tabs2" id="tk-tabs" role="group" aria-label="Вид">'
      + dvSeg('data-tkt', '0', 'Задачи', String(_tkTab)) + dvSeg('data-tkt', '1', 'Файл crontab', String(_tkTab)) + '</div></div>';
    if(_tkTab===1) return h + tkRawHtml() + '</div>';
    var ts=d.tasks, off=(d.form==='off');
    if(off) h+=noteBox('<b>Enodia снята с расписания:</b> в crontab нет её строки самовосстановления — задачи не запускаются, а строки, взятые под управление, работают в нём как обычные. После деактивации расписание возвращает «Включить VPN».', 'warn');
    h+='<div class="card w2 eq" id="tk-mine"><div class="whead"><div class="wt"><span>Ваши задачи</span><span class="sub dotb">'+ts.length+'</span></div>'
      + '<button type="button" class="btn pri sm" data-cact="tasknew">'+icUse('i-plus','s')+'Создать задачу</button></div>'
      + '<div class="cline wr" id="tk-list-note" role="status" hidden></div>'
      + (ts.length ? ts.map(function(t){ return tkTaskRow(t, d.now, off); }).join('')
                   : '<div class="cline">Задач пока нет. Задача — свой скрипт, файл на роутере или команда; запускается по расписанию, при загрузке или кнопкой.</div>')
      + '</div>';
    var ours=Array.isArray(d.ours) ? d.ours : [];
    h+='<div class="card eq" id="tk-ours"><div class="wt"><span>Enodia</span><span class="help-slot" data-tip="Эти строки подсистемы переписывают сами — при установке, обновлении и включении VPN: правка здесь продержалась бы до первого такого события. Менять можно то расписание, у которого есть дорога; в текстовой вкладке «Файл crontab» правятся и они."></span><span class="sp"></span><span class="chip">'+ours.length+'</span></div>'
      + ours.map(function(o){
          var sc=String(o.cmd||'').split(/\s+/)[0], w=TK_OURS[sc], link=w && w[2] && (!w[3] || !moduleMissing(w[3])), say=cronSay(o.sched) || o.sched,
              ds=say+(link && w[1] ? ' · '+trNow(w[1]) : '')+(!link ? ' · '+sc : '');
          return (link ? lrowGo(w[2], '') : '<div class="lrow">')
            + '<div class="grow"><div class="nm">'+esc(w ? w[0] : sc)+'</div><div class="ds" translate="no">'+esc(ds)+'</div></div>'+(link ? CHEV : '')+'</div>';
        }).join('')
      + (ours.length ? '' : '<div class="cline">Строк Enodia в crontab нет — переустановите систему или нажмите «Починить правила».</div>')+'</div>';
    var fl=_tkFor, cut=Math.ceil(fl.length/3)||1, cols=[fl.slice(0,cut), fl.slice(cut,2*cut), fl.slice(2*cut)];
    h+='<div class="card wfull" id="tk-for"><div class="wt"><span>Чужие строки</span><span class="help-slot" data-tip="Прошивка Xiaomi и всё, что добавлено не через панель. Вывод и ошибки этих строк cron выбрасывает; «Взять под управление» на экране строки сделает из неё задачу — с историей запусков и письмом при ошибке. Часть строк прошивки она может вернуть при своём обновлении."></span><span class="sp"></span><span class="chip">'+fl.length+'</span></div>'
      + (fl.length ? '<div class="fauto">'+cols.map(function(c, ci){
          return '<div>'+c.map(function(x, i){ return tkForRow(x, ci*cut+i); }).join('')+'</div>';
        }).join('')+'</div>' : '<div class="cline">Чужих строк нет.</div>')+'</div>';
    return h+'</div>';
  }
  function tkForRow(x, idx){
    var line=b64toUtf8(x.line), p=tkParse(line), kn=tkKnown(line), badge='', nm, ds;
    if(x.bad || !p){ nm=tkL('непонятная строка','unreadable line'); ds=line; badge=' <span class="badge bd">'+esc(tkL('cron её пропускает','cron skips it'))+'</span>'; }
    else {
      nm=tkLabel(p.cmd); ds=(cronSay(p.f.join(' ')) || p.f.join(' '))+(kn ? ' · '+trNow(kn.ds) : '');
      if(kn) badge=' <span class="badge">'+esc(trNow(kn.badge))+'</span>';
      if(!x.on) badge+=' <span class="badge">'+esc(tkL('выключена','disabled'))+'</span>';
    }
    return '<div class="lrow cl lr-fit" role="button" tabindex="0" data-tkl="'+idx+'">'
      + '<div class="grow"><div class="nm"><span translate="no">'+esc(nm)+'</span>'+badge+'</div>'
      + '<div class="ds" translate="no">'+esc(ds)+(p && !x.bad ? ' · <span class="mono">'+esc(line)+'</span>' : '')+'</div></div>'+CHEV+'</div>';
  }
  function tkRawHtml(){
    return '<div class="card wfull" id="tk-raw"><div class="wt"><span translate="no">/etc/crontabs/root</span></div>'
      + noteBox('Весь файл как есть — правьте что угодно. Строки Enodia подсистемы перепишут при установке, обновлении и включении VPN, а строки ваших задач панель выводит из их настроек: поправленные здесь, они вернутся при следующем сохранении задачи — меняйте их на вкладке «Задачи».', 'warn')
      + '<div class="f"><textarea id="tk-rawtx" class="code" wrap="off" spellcheck="false" translate="no" style="min-height:420px" aria-label="crontab"></textarea></div>'
      + '<div class="cline wr" id="tk-rawerr" role="alert"></div>'
      + '<div class="cline">Перед записью роутер проверяет каждую строку: пять полей расписания и команда. Ошибка хотя бы в одной — файл не записывается, а номер строки и причина появляются здесь. Сохранение действует сразу, перезапускать ничего не нужно.</div>'
      + '<div class="acts" style="justify-content:flex-start"><button type="button" class="btn pri" id="tk-rawsave" disabled>Сохранить файл</button>'
      + '<button type="button" class="btn gh" id="tk-rawre">Вернуть как было</button><button type="button" class="btn sm gh" id="tk-rawcp">Копировать</button></div></div>';
  }
  function tkListWire(body, d, rep){
    wireCacts(body);
    var poll=body._tkListPoll||(body._tkListPoll=E.screenTimer(body));
    poll.stop();
    wireSeg('tk-tabs', 'data-tkt', function(v){
      if(_tkTab===+v) return;
      var fsig=focusMark();
      _tkTab=+v; body.innerHTML=tkListHtml(d); tkListWire(body, d, rep); nwFocusBack(body,fsig);
    });
    Array.prototype.forEach.call(body.querySelectorAll('.tk-sw'), function(l){
      l.addEventListener('click', function(e){ e.stopPropagation(); });   // the switch must not open the task
      var inp=l.querySelector('input');
      inp.addEventListener('change', function(){
        swPost(inp, 'task_toggle', null, inp.checked ? 'включаю задачу…' : 'выключаю задачу…', {id:inp.getAttribute('data-tkid'), on:inp.checked ? 1 : 0}, rep);
      });
    });
    function openFor(el){ var x=_tkFor[+el.getAttribute('data-tkl')]; if(x) openCronLine(x); }
    Array.prototype.forEach.call(body.querySelectorAll('[data-tkl]'), function(el){
      el.addEventListener('click', function(){ openFor(el); });
      el.addEventListener('keydown', function(e){ if(e.key==='Enter' || e.key===' '){ e.preventDefault(); openFor(el); } });
    });
    if(_tkTab===1) tkRawWire(body, d, rep);
    // a task is running — the list follows it (only while THIS screen is shown, and not on the file tab: a redraw there wiped what
    // the human was typing every 3 s — review s.106; the file tab shows no run state anyway)
    if(_tkTab===0 && d.tasks.some(function(t){ return !!t.running; })) poll.after(3000, function(){ openTasks(true); });
  }
  function tkRawWire(body, d, rep){
    var tx=document.getElementById('tk-rawtx'), er=document.getElementById('tk-rawerr'), sv=document.getElementById('tk-rawsave');
    // Saving is possible only from a text the router GAVE: the editor is empty while reading, and an empty text saved against
    // the previous version wiped every line of the file but the task lines (review s.106, round 2).
    function rawLoad(){
      tx.value=''; tx.placeholder=trNow('читаю crontab…'); _tkRawRev=''; sv.disabled=true;
      tkPost('cron_raw_get', {}).then(function(r){
        if(!screenAlive(tx)) return;
        if(!r || r.ok!==true || !r.rev){ er.textContent=trNow((r && r.msg) || 'роутер ответил не то'); return; }
        _tkRaw=b64toUtf8(r.text||''); _tkRawRev=String(r.rev); tx.value=_tkRaw; tx.placeholder=''; sv.disabled=false;
      }, function(){ if(screenAlive(tx)) er.textContent=trNow('роутер не ответил — откройте вкладку ещё раз'); });
    }
    // Read from the router on EVERY showing: a text kept from an earlier visit was older than the file, and saving it wiped what
    // changed since (a task saved, a line toggled — review s.106). The save goes against the version read (`rev`): the router
    // refuses it when the file has changed meanwhile.
    rawLoad();
    document.getElementById('tk-rawre').addEventListener('click', function(){ er.textContent=''; rawLoad(); });
    document.getElementById('tk-rawcp').addEventListener('click', function(){ copyToClip(tx.value, 'crontab скопирован'); });
    sv.addEventListener('click', function(){
      er.textContent='';
      if(!_tkRawRev) return;
      postAction('cron_raw_save', tx.value.trim() ? null : 'Сохранить пустой crontab?\n\nИз файла уйдут все строки — прошивки, Enodia и ваши. Без строки самовосстановления Enodia задачи перестанут запускаться, а взятые под управление вернутся в файл обычными строками.',
        'сохраняю crontab…', {text:b64utf8(tx.value), rev:_tkRawRev}, function(r){
        if(r && r.ok){ _tkRaw=null; rep(); }
        else if(r && r.msg && screenAlive(er)){ er.textContent=trNow(r.msg); }
      });
    });
  }

  // ---- a task: resolver, form, runs ----
  function taskScrOpen(id, refresh){
    var rep=(id==null || refresh===true);
    if(id==null) id=navSplit(E._navKey).a;
    id=String(id==null?'':id);
    if(id!=='stock-svc' && !/^t[0-9]{1,6}$/.test(id)){ if(!rep) openTasks(); return; }
    if(moduleMissing('mod-tasks')){
      openTask({task:{id:id}}); return;
    }
    var g=++E._navGen;
    E._navPend=true;
    function back(msg){
      if(rep){ showToast(msg || 'не удалось обновить экран задачи', false); return; }
      showToast(msg || 'роутер не ответил — открываю список задач', false); if(navSplit(location.hash).r==='rr-task') navReplace('rr-tasks'); openTasks();
    }
    tkPost('task_get', {id:id}).then(function(d){
      if(g!==E._navGen) return;   // the human left while the router answered — their choice wins
      E._navPend=false;
      if(rep && !navShows('rr-task')) return;
      if(!d || d.ok!==true || !d.task){ back(d && d.msg ? String(d.msg) : null); return; }
      openTask(d);
    }, function(){ if(g!==E._navGen) return; E._navPend=false; back(); });
  }
  function openTaskNew(){
    openModal(null, {route:'rr-task-new', deck:true});
    if(moduleScreen('mod-tasks')) return;
    var body=document.getElementById('modal-body'); loading(body);
    // languages are the router's: the list endpoint answers them without a task
    fetchJson(TK_LIST_URL).then(function(d){
      if(!screenAlive(body)) return;
      tkFormShow(body, {langs:(d && d.langs) || ['sh'], now:(d && d.now) || '', task:null});
    }, function(){ if(screenAlive(body)) tkFormShow(body, {langs:['sh'], now:'', task:null}); });
  }
  function openTask(d){
    var t=d.task, stock=t.id==='stock-svc';
    openModal(stock ? tkL('Службы Xiaomi','Xiaomi services') : String(t.name||t.id), {route:'rr-task', arg:String(t.id), deck:true, sens:true});
    if(moduleScreen('mod-tasks')) return;
    if(stock) openStockTask(d);
    else tkFormShow(document.getElementById('modal-body'), d);
  }
  function openStockTask(d){
    var body=document.getElementById('modal-body'), poll=E.screenTimer(body);
    function rep(){ if(poll.here()) taskScrOpen('stock-svc', true); }
    body.innerHTML='<div class="vwrap"><div class="card wfull"><div class="wt">Расписание</div>'
      + '<div class="lrow" translate="no"><div class="grow"><div class="nm" id="svc-task-when"></div><div class="ds" id="svc-task-last"></div></div>'
      + '<button id="svc-task-run" class="btn" type="button" translate="no"></button></div>'
      +lrowGo('rr-svc')+'<div class="grow nm">Службы прошивки</div>'+CHEV+'</div></div>'
      + '<div class="card wfull"><div class="wt" id="svc-task-runs-title" translate="no"></div><div id="svc-task-runs">'+tkRunsHtml(d)+'</div></div></div>';
    var run=document.getElementById('svc-task-run');
    body._paintLang=function(){
      body.querySelector('#svc-task-when').textContent=tkWhenText(d.task);
      body.querySelector('#svc-task-last').textContent=svcLastText(d);
      body.querySelector('#svc-task-runs-title').textContent=tkL('Запуски','Runs');
      run.textContent=d.running ? tkL('Остановить','Stop') : tkL('Запустить','Run');
    };
    body._paintLang();
    function bindRuns(){
      Array.prototype.forEach.call(body.querySelectorAll('[data-tkr]'), function(r){
        function pick(){ _tkSel=Number(r.getAttribute('data-tkr')); document.getElementById('svc-task-runs').innerHTML=tkRunsHtml(d); bindRuns(); }
        r.onclick=pick; r.onkeydown=function(e){ if(e.key==='Enter'||e.key===' '){ e.preventDefault(); pick(); } };
      });
      var cp=document.getElementById('tk-cp');
      if(cp) cp.onclick=function(){ copyToClip(document.getElementById('tk-term').textContent, 'вывод скопирован'); };
    }
    run.onclick=function(){
      if(postAction(d.running?'task_stop':'task_run', null, d.running?'останавливаю задачу…':'запускаю задачу…',
          {id:'stock-svc'}, rep, rep)){
        this.disabled=true; _tkSel=0;
      }
    };
    wireCacts(body); bindRuns();
    if(d.running) poll.after(2000, rep);
  }
  var TK_EX=[
    {ru:'Пустой скрипт', lang:'sh', code:{ru:'#!/bin/sh\n# Что делает задача — одной строкой.\necho "задача запущена: $(date +%H:%M)"\n', en:'#!/bin/sh\n# What the task does — in one line.\necho "task started: $(date +%H:%M)"\n'}},
    {ru:'sh · Остановить облачные сервисы Xiaomi', lang:'sh', code:{
      ru:'#!/bin/sh\n# Останавливает облачные сервисы Xiaomi: загрузка роутера падает.\n# Mi Home и mesh перестанут видеть роутер — VPN и интернет это не трогает.\nfor s in mosquitto miwifi-roam smartcontroller xq_info_sync_mqtt cab_meshd miio_client; do\n  if [ -x /etc/init.d/$s ]; then\n    /etc/init.d/$s stop && echo "остановлен: $s"\n  fi\ndone\n',
      en:'#!/bin/sh\n# Stops Xiaomi cloud services: the router load drops.\n# Mi Home and mesh stop seeing the router — VPN and internet are not affected.\nfor s in mosquitto miwifi-roam smartcontroller xq_info_sync_mqtt cab_meshd miio_client; do\n  if [ -x /etc/init.d/$s ]; then\n    /etc/init.d/$s stop && echo "stopped: $s"\n  fi\ndone\n'}},
    {ru:'sh · Перезапустить Wi-Fi', lang:'sh', code:{ru:'#!/bin/sh\n# Перезапускает Wi-Fi: клиенты переподключатся за полминуты.\nwifi down\nsleep 5\nwifi up\n', en:'#!/bin/sh\n# Restarts Wi-Fi: clients reconnect within half a minute.\nwifi down\nsleep 5\nwifi up\n'}},
    {ru:'sh · Перезагрузить роутер', lang:'sh', code:{ru:'#!/bin/sh\n# Плановая перезагрузка роутера.\nlogger -t enodia-task "плановая перезагрузка"\nsleep 5\nreboot\n', en:'#!/bin/sh\n# Planned router reboot.\nlogger -t enodia-task "planned reboot"\nsleep 5\nreboot\n'}},
    {ru:'Lua · Записать строку в системный журнал', lang:'lua', code:{ru:'-- Lua 5.1: пишет строку в системный журнал (logread)\nos.execute([[logger -t enodia-task "задача отработала"]])\nprint(os.date("%H:%M:%S") .. " готово")\n', en:'-- Lua 5.1: writes a line to the system log (logread)\nos.execute([[logger -t enodia-task "task done"]])\nprint(os.date("%H:%M:%S") .. " done")\n'}}
  ];
  // CRON BUILDER — ONE for the task and the foreign line (mockup `CronB`): a preset writes the five fields, editing a field
  // makes it «own expression»; the verdict and the next runs are asked from the router (debounced), the phrase is read here.
  var TK_MODES=[['min','Каждые N минут'],['hour','Каждые N часов'],['day','Ежедневно'],['week','По дням недели'],['month','Ежемесячно'],['own','Своё выражение']];
  function tkModeOf(f){
    var M=f[0], H=f[1], D=f[2], Mo=f[3], W=f[4], mi=tkInt(M), hi=tkInt(H);
    if(Mo!=='*') return {m:'own'};
    if(/^\*\/\d+$/.test(M) && H==='*' && D==='*' && W==='*') return {m:'min', n:M.slice(2)};
    if(mi!=null && /^\*\/\d+$/.test(H) && D==='*' && W==='*') return {m:'hour', n:H.slice(2), mm:mi};
    if(mi!=null && hi!=null && D==='*' && W==='*') return {m:'day', h:hi, mm:mi};
    if(mi!=null && hi!=null && D==='*' && tkDows(W)) return {m:'week', h:hi, mm:mi, w:tkDows(W)};
    if(mi!=null && hi!=null && tkInt(D)!=null && W==='*') return {m:'month', h:hi, mm:mi, d:+D};
    return {m:'own'};
  }
  function cronBHtml(p, sched){
    var f=(sched||'0 */3 * * *').trim().split(/\s+/); if(f.length!==5) f=['0','*/3','*','*','*'];
    var st=tkModeOf(f);
    var h='<div class="segbar sm" id="'+p+'-mode" role="group" aria-label="Расписание">'
      + TK_MODES.map(function(x){ return dvSeg('data-'+p+'m', x[0], x[1], st.m); }).join('')+'</div>'
      + '<div class="f2" style="align-items:end"><div id="'+p+'-sub">'+cronSubHtml(p, st)+'</div><div class="cron5">'
      + [['минута',0],['час',1],['день месяца',2],['месяц',3],['день недели',4]].map(function(x){
          return '<div class="f"><label for="'+p+'-f'+x[1]+'">'+x[0]+'</label><input id="'+p+'-f'+x[1]+'" class="mono" value="'+esc(f[x[1]])+'" spellcheck="false" autocapitalize="off" autocomplete="off"></div>';
        }).join('')+'</div></div>'
      + '<div class="cline" id="'+p+'-say" role="status" translate="no"></div>';
    return h;
  }
  function cronSubHtml(p, st){
    function fld(id, l, v, ty){ return '<div class="f"><label for="'+p+'-'+id+'">'+l+'</label><input id="'+p+'-'+id+'"'+(ty?' type="'+ty+'"':' inputmode="numeric"')+' value="'+esc(v)+'" autocomplete="off"></div>'; }
    var t=tkTime(st.h==null?4:st.h, st.mm==null?0:st.mm);
    switch(st.m){
      case 'min':   return fld('n', 'Каждые, минут', st.n||'15');
      case 'hour':  return '<div class="f2">'+fld('n', 'Каждые, часов', st.n||'3')+fld('mm', 'В минуту', st.mm==null?0:st.mm)+'</div>';
      case 'day':   return fld('t', 'Время', t, 'time');
      case 'week':  return '<div class="segbar sm" id="'+p+'-days" role="group" aria-label="Дни недели">'+[1,2,3,4,5,6,0].map(function(d){
                      return '<div class="seg'+((st.w||[1]).indexOf(d)>=0?' on':'')+'" data-'+p+'d="'+d+'">'+['Вс','Пн','Вт','Ср','Чт','Пт','Сб'][d]+'</div>'; }).join('')+'</div>'+fld('t', 'Время', t, 'time');
      case 'month': return '<div class="f2">'+fld('d', 'День месяца', st.d||1)+fld('t', 'Время', t, 'time')+'</div>';
      default:      return '<div class="cline" style="margin-top:0">Пять полей справа — как в crontab: списки через запятую, диапазоны через дефис, шаг — «*/N» или «a-b/N». День недели 0–6, воскресенье — 0.</div>';
    }
  }
  // wire the builder; get() → the five fields as one string. Router verdict lands in `<p>-say`.
  function cronBWire(p, onChange){
    var mode=null, gen=0, tm=E.screenTimer(document.getElementById('modal-body'), '_cronTimer');
    function v(id){ var e=document.getElementById(p+'-'+id); return e ? String(e.value||'').trim() : ''; }
    function fields(){ return [0,1,2,3,4].map(function(i){ return v('f'+i); }); }
    function setF(a){ for(var i=0;i<5;i++){ var e=document.getElementById(p+'-f'+i); if(e) e.value=a[i]; } }
    function fromSub(){
      var tt=/^(\d{1,2}):(\d{2})$/.exec(v('t')||''), h=tt ? +tt[1] : 4, m=tt ? +tt[2] : 0;
      switch(mode){
        case 'min':   setF(['*/'+(v('n')||'15'),'*','*','*','*']); break;
        case 'hour':  setF([v('mm')||'0','*/'+(v('n')||'3'),'*','*','*']); break;
        case 'day':   setF([String(m),String(h),'*','*','*']); break;
        case 'week':  var ds=Array.prototype.map.call(document.querySelectorAll('#'+p+'-days .seg.on'), function(s){ return s.getAttribute('data-'+p+'d'); }).sort();
                      setF([String(m),String(h),'*','*',ds.length ? ds.join(',') : '1']); break;
        case 'month': setF([String(m),String(h),v('d')||'1','*','*']); break;
      }
    }
    function ask(){
      tm.stop();
      var expr=fields().join(' '), say=document.getElementById(p+'-say'), g=++gen;
      if(!say) return;
      var ph=cronSay(expr);
      say.textContent=(ph ? ph+' · ' : '')+tkL('проверяю…','checking…');
      tm.after(350, function(){
        if(!screenAlive(say)) return;
        if(fields().join(' ')!==expr){ ask(); return; }
        var s=b64utf8(expr).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
        fetchJson('/cgi-bin/data?section=tasks_explain&s='+s).then(function(r){
          if(g!==gen || !screenAlive(say)) return;
          if(!r || r.ok!==true){ say.innerHTML='<span class="wr">'+esc(trNow((r && r.msg) || 'роутер ответил не то'))+'</span>'; return; }
          var nx=(r.next||[]).map(function(x){ return tkWhen(x, r.now); });
          say.innerHTML=(ph ? '<b>'+esc(ph)+'</b> · ' : '')+esc(nx.length ? tkL('ближайшие запуски: ','next runs: ')+nx.join(', ') : tkL('в ближайшие четыре года не сработает','will not fire within four years'));
        }, function(){ if(g===gen && screenAlive(say)) say.textContent=(ph ? ph+' · ' : '')+tkL('роутер не ответил — проверка при сохранении','the router did not respond — checked on save'); });
      });
      if(onChange) onChange();
    }
    function wireSub(){
      var sub=document.getElementById(p+'-sub'); if(!sub) return;
      Array.prototype.forEach.call(sub.querySelectorAll('input'), function(e){ e.addEventListener('input', function(){ fromSub(); ask(); }); });
      var days=document.getElementById(p+'-days');
      if(days) days.addEventListener('click', function(e){
        var s=e.target.closest ? e.target.closest('.seg') : null; if(!s) return;
        s.classList.toggle('on'); segMark(s, s.classList.contains('on')); fromSub(); ask();
      });
      if(days) Array.prototype.forEach.call(days.querySelectorAll('.seg'), function(s){ s.setAttribute('role','button'); s.setAttribute('tabindex','0'); segMark(s, s.classList.contains('on')); });
    }
    var bar=document.getElementById(p+'-mode');
    var cur=bar && bar.querySelector('.seg.on'); mode=cur ? cur.getAttribute('data-'+p+'m') : 'own';
    wireSeg(bar, 'data-'+p+'m', function(m){
      mode=m;
      var f=fields(), st=tkModeOf(f); if(st.m!==m) st={m:m, h:tkInt(f[1]), mm:tkInt(f[0]), n:'', d:tkInt(f[2])};
      document.getElementById(p+'-sub').innerHTML=cronSubHtml(p, st); wireSub();
      if(m!=='own') fromSub();
      ask();
    });
    [0,1,2,3,4].forEach(function(i){
      var e=document.getElementById(p+'-f'+i); if(!e) return;
      e.addEventListener('input', function(){
        if(mode!=='own'){ mode='own'; Array.prototype.forEach.call(bar.querySelectorAll('.seg'), function(s){ segMark(s, s.getAttribute('data-'+p+'m')==='own'); });
          document.getElementById(p+'-sub').innerHTML=cronSubHtml(p, {m:'own'}); }
        ask();
      });
    });
    wireSub(); ask();
    return {get:function(){ return fields().join(' '); }};
  }
  function tkSegRow(id, label, help, opts, cur){
    return '<div class="f"><label>'+label+(help ? '<span class="help-slot" data-tip="'+help+'"></span>' : '')+'</label></div>'
      + '<div class="segbar sm" id="'+id+'" role="group" aria-label="'+label+'">'+opts.map(function(o){ return dvSeg('data-v', String(o[0]), o[1], String(cur)); }).join('')+'</div>';
  }
  function tkSegVal(id){ var s=document.querySelector('#'+id+' .seg.on'); return s ? s.getAttribute('data-v') : ''; }
  function tkFormHtml(d){
    var t=d.task, isNew=!t, kind=t ? t.kind : 'script', lang=t ? t.lang : 'sh', langs=d.langs||['sh'],
        body=t ? b64toUtf8(t.body||'') : TK_EX[0].code[E.LANG==='en' ? 'en' : 'ru'],
        to=t ? (t.timeout|0) : 300, tos=[[60,'1 мин'],[300,'5 мин'],[1800,'30 мин'],[0,'нет']];
    if(!tos.some(function(o){ return o[0]===to; })) tos.push([to, tkSec(to)]);
    var h='<div class="vwrap c3">'
      // name strip (mockup TaskHead): one row, no title — a short card beside the editor was a column of air
      + '<div class="card wfull" id="tk-head"><div class="row" style="gap:18px;flex-wrap:wrap;align-items:flex-end">'
      + '<div class="f grow" style="margin-top:0;min-width:210px;max-width:560px"><label for="tk-name">Название задачи</label><input id="tk-name" maxlength="80" value="'+esc(t ? t.name : '')+'" spellcheck="false" autocomplete="off" translate="no"></div>'
      + '<div class="row" style="gap:10px;padding-bottom:5px"><span style="font-size:14px;font-weight:500">Включена</span><span class="help-slot" data-tip="Выключенная задача остаётся в списке, а её строки в cron нет."></span>'+pnSw('tk-on', 'Включена', t ? !!t.enabled : true, false)+'</div></div>'
      + (t ? '<div class="cline" id="tk-state" role="status" translate="no">'+esc(tkStateText(d))+'</div>' : '')+'</div>';
    // what to run
    h+='<div class="card wfull" id="tk-what"><div class="wt">Что запускать</div>'
      + '<div class="tabs2" id="tk-src" role="group" aria-label="Что запускать">'+dvSeg('data-tks','script','Свой скрипт',kind)+dvSeg('data-tks','file','Файл на роутере',kind)+dvSeg('data-tks','cmd','Команда',kind)+'</div>'
      + '<div id="tk-p-script"'+(kind==='script'?'':' hidden')+'><div class="f2" style="align-items:end"><div>'
      +   tkSegRow('tk-lang', 'Язык', langs.indexOf('lua')>=0 ? 'Список — от роутера: на этом есть sh (busybox ash) и Lua 5.1. «По первой строке #!» — интерпретатор из неё.'
                                                             : 'Список — от роутера: на этом есть только sh (busybox ash). «По первой строке #!» — интерпретатор из неё.',
              [['sh','sh · busybox']].concat(langs.indexOf('lua')>=0 ? [['lua','Lua 5.1']] : []).concat([['auto','по первой строке #!']]), lang)+'</div>'
      +   '<div class="f"><label for="tk-ex">Начать с примера</label><div class="inrow"><select id="tk-ex" style="flex:1;min-width:0">'
      +   TK_EX.map(function(x, i){ return (x.lang==='lua' && langs.indexOf('lua')<0) ? '' : '<option value="'+i+'">'+esc(trNow(x.ru))+'</option>'; }).join('')
      +   '</select><button type="button" class="btn gh" id="tk-exins">Вставить</button></div></div></div>'
      +   '<div class="f"><label for="tk-body">Скрипт</label><textarea id="tk-body" class="code" wrap="off" spellcheck="false" autocapitalize="off" translate="no">'+esc(body)+'</textarea></div>'
      +   '<div class="cline" id="tk-chk">'+(t ? esc(tkL('Синтаксис проверен роутером при сохранении · ', 'Syntax checked by the router on save · ')+body.split('\n').filter(function(x){ return x!==''; }).length+tkL(' строк',' lines'))
                                                : 'Синтаксис роутер проверит при сохранении. Переводы строк Windows — если вставили из Блокнота — уберутся сами.')+'</div></div>'
      + '<div id="tk-p-file"'+(kind==='file'?'':' hidden')+'><div class="f2" style="align-items:end">'
      +   '<div class="f"><label for="tk-path">Путь к файлу</label><div class="inrow"><input id="tk-path" class="mono" value="'+esc(t && kind==='file' ? b64toUtf8(t.target) : '')+'" placeholder="/data/overlay/script.sh" spellcheck="false" autocomplete="off" translate="no"><button type="button" class="btn gh" id="tk-pathchk">Проверить</button></div></div>'
      +   '<div class="f2"><div class="f"><label for="tk-args">Аргументы</label><input id="tk-args" class="mono" value="'+esc(t ? b64toUtf8(t.args) : '')+'" spellcheck="false" autocomplete="off" translate="no"></div>'
      +   '<div class="f"><label for="tk-flang">Запускать как</label><select id="tk-flang">'
      +   [['auto','по первой строке #!'],['sh','sh · busybox']].concat(langs.indexOf('lua')>=0 ? [['lua','Lua 5.1']] : []).map(function(o){ return '<option value="'+o[0]+'"'+((kind==='file' && lang===o[0]) || (kind!=='file' && o[0]==='auto') ? ' selected' : '')+'>'+esc(trNow(o[1]))+'</option>'; }).join('')
      +   '</select></div></div></div><div class="cline" id="tk-pathst" translate="no"></div>'
      +   '<details id="tk-fdet" style="margin-top:9px"><summary class="act mut">Открыть и изменить сам файл</summary>'
      +   '<div class="f"><textarea id="tk-ftext" class="code" wrap="off" spellcheck="false" translate="no"></textarea></div>'
      +   '<div class="acts" style="justify-content:flex-start"><button type="button" class="btn" id="tk-fsave">Сохранить файл</button><span class="cline" style="margin:0">пишется прямо в файл на роутере; прежняя версия остаётся рядом с суффиксом .bak</span></div></details></div>'
      + '<div id="tk-p-cmd"'+(kind==='cmd'?'':' hidden')+'><div class="f"><label for="tk-cmd">Команда — одной строкой, как в crontab</label><input id="tk-cmd" class="mono" value="'+esc(t && kind==='cmd' ? b64toUtf8(t.target) : '')+'" placeholder="/etc/init.d/mosquitto stop" spellcheck="false" autocomplete="off" translate="no" style="max-width:none"></div>'
      +   '<div class="cline">Выполняется через sh: работают и &&, и перенаправления. Длинную команду удобнее сделать скриптом.</div></div></div>';
    // when (2) + how (1): one row of near height
    h+='<div class="card w2" id="tk-when"><div class="wt"><span>Когда</span><span class="sp"></span><span class="cline" style="margin:0">по расписанию</span>'+pnSw('tk-son', 'По расписанию', t ? !!t.sched : true, false)+'</div>'
      + '<div id="tk-sbody"'+((t && !t.sched) ? ' hidden' : '')+'>'+cronBHtml('tkc', t && t.sched ? t.sched : (isNew ? '30 4 * * *' : '0 */3 * * *'))+'</div>'
      + '<div style="margin-top:6px">'+pnKv('При загрузке роутера', 'один раз после перезагрузки — когда поднимутся сеть и VPN', pnSw('tk-boot', 'При загрузке роутера', t ? !!t.boot : false, false), 'swrow')+'</div>'
      + '<div class="f2" style="align-items:end"><div class="f" id="tk-delayf"'+((t && t.boot) ? '' : ' hidden')+'><label for="tk-delay">Задержка после загрузки, секунд</label><input id="tk-delay" inputmode="numeric" value="'+(t ? (t.delay|0) : 60)+'" autocomplete="off"></div>'
      + '<div class="cline" style="padding-bottom:10px">Выключите и расписание, и загрузку — задача будет запускаться только кнопкой.</div></div></div>';
    h+='<div class="card" id="tk-how"><div class="wt">Как запускать</div>'
      + tkSegRow('tk-to', 'Ограничение по времени', 'Не уложилась — роутер обрывает задачу вместе со всем, что она запустила.', tos, to)
      + tkSegRow('tk-ov', 'Если прошлый запуск ещё идёт', '', [['skip','пропустить'],['wait','дождаться'],['par','рядом']], t ? t.overlap : 'skip')
      + tkSegRow('tk-pr', 'Приоритет', 'Низкий не отнимает процессор у VPN и панели.', [['normal','обычный'],['low','низкий']], t ? t.prio : 'low')
      + '<div style="margin-top:8px">'+pnKv('Ждать сверки часов<span class="help-slot" data-tip="После перезагрузки часы роутера стоят на прошлом, пока не сверятся с интернетом."></span>', 'до сверки запуск по расписанию пропускается', pnSw('tk-clock', 'Ждать сверки часов', t ? !!t.clockwait : true, false), 'swrow')+'</div>'
      + '<details style="margin-top:4px"><summary class="act mut">Рабочий каталог и переменные окружения</summary>'
      + '<div class="f"><label for="tk-wd">Рабочий каталог</label><input id="tk-wd" class="mono" value="'+esc(t ? b64toUtf8(t.workdir) : '')+'" placeholder="/tmp" spellcheck="false" autocomplete="off" translate="no"></div>'
      + '<div class="f"><label for="tk-env">Переменные — по одной в строке<span class="help-slot" data-tip="Пароли и токены держите здесь, а не в тексте скрипта: в бэкап без ключей переменные не попадают."></span></label><textarea id="tk-env" spellcheck="false" placeholder="NAME=value" translate="no">'+esc(t ? b64toUtf8(t.env) : '')+'</textarea></div></details></div>';
    h+='<div class="card wfull" id="tk-out"><div class="wt">Вывод и письма</div><div class="fauto">'
      + '<div>'+tkSegRow('tk-keep', 'Хранить вывод', 'До 32 КБ на запуск, в оперативной памяти: флеш роутера на запуски не тратится, после перезагрузки история начинается заново.', [[1,'последний'],[5,'5 запусков'],[0,'не хранить']], t ? t.keep : 5)+'</div>'
      + '<div>'+tkSegRow('tk-mail', 'Письмо', 'Ошибка — ненулевой код выхода или обрыв по времени. О задаче — не чаще письма в час: повторы приходят числом в следующем.', [['never','никогда'],['fail','при ошибке'],['always','каждый раз']], t ? t.mail : 'fail')
      +   '<div class="cline">Почта настраивается в «Уведомлениях».</div><div class="acts" style="justify-content:flex-start;margin-top:6px">'+'<button type="button" class="btn sm gh" data-cact="notify">Уведомления</button></div></div>'
      + '<div style="padding-top:6px">'+pnKv('Успешные — в журнал событий', 'ошибки и обрывы попадают туда всегда; о задаче — не чаще раза в час', pnSw('tk-journal', 'Успешные — в журнал событий', t ? !!t.journal : false, false), 'swrow')+'</div></div></div>';
    if(t) h+='<div class="card wfull" id="tk-runs"><div class="wt">Последние запуски</div><div id="tk-runsb">'+tkRunsHtml(d)+'</div></div>';
    h+='<div class="cline wr wfull" id="tk-err" role="alert"></div>';
    h+= t ? '<div class="acts wfull" style="justify-content:flex-start;flex-wrap:wrap">'
            + '<button type="button" class="btn pri" id="tk-save">Сохранить</button>'
            + '<button type="button" class="btn" id="tk-run">'+icUse('i-zap','s')+(d.running ? 'Остановить' : 'Запустить сейчас')+'</button>'
            + '<button type="button" class="btn gh" id="tk-dup">Дублировать</button><button type="button" class="btn gh" id="tk-del">'+icUse('i-trash','s')+'Удалить задачу</button></div>'
          : '<div class="acts wfull" style="justify-content:flex-start;flex-wrap:wrap"><button type="button" class="btn pri" id="tk-save">Создать задачу</button>'
            + '<button type="button" class="btn" id="tk-saverun">'+icUse('i-zap','s')+'Создать и запустить</button><button type="button" class="btn gh" id="tk-cancel">Отмена</button></div>';
    return h+'</div>';
  }
  function tkStateText(d){
    var t=d.task, r=(d.runs||[])[0], s=[];
    if(d.running) s.push(tkL('выполняется с ','running since ')+tkWhen(d.running.since, d.now));
    else if(r){ var e=tkEnd(r); s.push(tkL('последний запуск — ','last run — ')+tkWhen(r.ts, d.now)+', '+e[1]+(r.flag==='ok' || r.flag==='err' ? ', '+tkSec(r.dur) : '')); }
    else s.push(tkL('запусков с загрузки роутера не было','no runs since the router booted'));
    if(t.enabled && d.next && d.next[0]) s.push(tkL('следующий — ','next — ')+tkWhen(d.next[0], d.now));
    return s.join(' · ');
  }
  var _tkSel=0;
  function tkRunsHtml(d){
    var rs=(d.runs||[]).slice();
    // the run going on NOW leads the list with its output so far (follow() refreshes it): without it the block said «no runs»
    // under «running since» for the whole run (BE7000 07.10.2026). Indices of finished runs stay put when it ends — it becomes row 0
    if(d.running) rs.unshift({ts:d.running.since, trig:d.running.trig, dur:d.running.dur, flag:'running', kept:true, out:d.running.out||''});
    if(!rs.length) return '<div class="cline" style="margin-top:0">Запусков с загрузки роутера не было. История и вывод живут в оперативной памяти: после перезагрузки начинаются заново.</div>';
    if(_tkSel>=rs.length) _tkSel=0;
    var sel=rs[_tkSel], out=(sel && (sel.kept===true || sel.out)) ? b64toUtf8(sel.out||'') : null;   // kept: an empty output is still kept
    var none=(sel && sel.flag==='running') ? tkL('(вывода пока нет)','(no output yet)') : tkL('(нет вывода)','(no output)');
    return '<div class="f2" style="align-items:start;gap:4px 20px"><div>'
      + rs.map(function(r, i){
          var e=tkEnd(r), dot=(r.flag==='ok') ? '' : ((r.flag||'').indexOf('skip')===0 || r.flag==='stopped' || r.flag==='running') ? ' off' : ' bad';
          return '<div class="lrow cl'+(i===_tkSel?' on':'')+'" role="button" tabindex="0" data-tkr="'+i+'"'+(i===_tkSel?' aria-current="true"':'')+'><span class="dot'+dot+'"></span><div class="grow"><div class="nm" translate="no">'+esc(tkWhen(r.ts, d.now))+'</div>'
            + '<div class="ds" translate="no">'+esc(tkTrig(r.trig)+(r.flag==='ok' || r.flag==='err' ? ' · '+tkSec(r.dur)+' · '+tkL('код ','code ')+r.code : '')+(r.flag==='ok' || r.flag==='err' ? '' : ' · '+e[1]))+'</div></div>'
            + (i===_tkSel ? '<span class="chip acc">'+esc(tkL('вывод справа','output on the right'))+'</span>' : '')+'</div>';
        }).join('')+'</div><div>'
      + '<pre class="term" id="tk-term" tabindex="0" role="log" translate="no" aria-label="Вывод запуска">'+esc(out==null ? tkL('(вывод этого запуска не сохранён)','(this run\'s output was not kept)') : (out.replace(/\n$/,'') || none))+'</pre>'
      + '<div class="acts" style="justify-content:flex-start"><button type="button" class="btn sm gh" id="tk-cp">Копировать вывод</button></div></div></div>';
  }
  function tkFormShow(body, d){
    body.innerHTML=tkFormHtml(d);
    var t=d.task, cb=cronBWire('tkc');
    wireCacts(body);
    function el(id){ return document.getElementById(id); }
    function err(x, id){ el('tk-err').textContent=x ? trNow(x) : ''; if(id && el(id)) try{ el(id).focus(); }catch(e){} }
    var kind=t ? t.kind : 'script';
    wireSeg('tk-src', 'data-tks', function(v){ kind=v; ['script','file','cmd'].forEach(function(k){ el('tk-p-'+k).hidden=(k!==v); }); });
    ['tk-lang','tk-to','tk-ov','tk-pr','tk-keep','tk-mail'].forEach(function(id){ wireSeg(id, 'data-v', function(){}); });
    el('tk-son').addEventListener('change', function(){ el('tk-sbody').hidden=!el('tk-son').checked; });
    el('tk-boot').addEventListener('change', function(){ el('tk-delayf').hidden=!el('tk-boot').checked; });
    el('tk-exins').addEventListener('click', function(){
      var x=TK_EX[+el('tk-ex').value]; if(!x) return;
      var cur=el('tk-body').value, code=x.code[E.LANG==='en' ? 'en' : 'ru'];
      if(cur.trim() && cur!==code && !askConfirm('Заменить текст скрипта примером?')) return;
      el('tk-body').value=code;
      var ls=document.querySelector('#tk-lang .seg[data-v="'+x.lang+'"]'); if(ls) ls.click();
    });
    // file: «check» asks the router about the path; «open» loads the text lazily (a file can be big or secret)
    function fileInfo(){
      var p=el('tk-path').value.trim(), st=el('tk-pathst'); if(!p){ st.textContent=''; return; }
      st.textContent=tkL('проверяю…','checking…');
      tkPost('task_file_get', {path:b64utf8(p)}).then(function(r){
        if(!screenAlive(st)) return;
        if(!r || r.ok!==true){ st.innerHTML='<span class="wr">'+esc(trNow((r && r.msg) || 'роутер ответил не то'))+'</span>'; return; }
        var txt=b64toUtf8(r.text||''), first=txt.split('\n')[0];
        st.textContent=tkL('файл есть · ','the file exists · ')+r.size+tkL(' Б',' B')+(/^#!/.test(first) ? ' · '+first : '')
          +(/^\/tmp\//.test(p) ? tkL(' · лежит в /tmp — исчезнет при перезагрузке',' · in /tmp — gone after a reboot') : '');
        el('tk-ftext').value=txt; el('tk-ftext').setAttribute('data-p', p);
      }, function(){ if(screenAlive(st)) st.textContent=tkL('роутер не ответил','the router did not respond'); });
    }
    el('tk-pathchk').addEventListener('click', fileInfo);
    el('tk-fdet').addEventListener('toggle', function(){ if(el('tk-fdet').open && el('tk-ftext').getAttribute('data-p')!==el('tk-path').value.trim()) fileInfo(); });
    el('tk-fsave').addEventListener('click', function(){
      var p=el('tk-ftext').getAttribute('data-p'); if(!p){ err('сначала откройте файл кнопкой «Проверить»', 'tk-path'); return; }
      postAction('task_file_put', 'Записать файл на роутере?\n\nПрежняя версия останется рядом с суффиксом .bak.', 'сохраняю файл…', {path:b64utf8(p), text:b64utf8(el('tk-ftext').value)});
    });
    if(t && t.kind==='file') fileInfo();
    // runs: a click shows that run's output; a running task is followed while THIS screen is shown
    function wireRuns(dd){
      var rb=el('tk-runsb'); if(!rb) return;
      Array.prototype.forEach.call(rb.querySelectorAll('[data-tkr]'), function(r){
        function pick(){ _tkSel=+r.getAttribute('data-tkr'); rb.innerHTML=tkRunsHtml(dd); wireRuns(dd); }
        r.addEventListener('click', pick);
        r.addEventListener('keydown', function(e){ if(e.key==='Enter' || e.key===' '){ e.preventDefault(); pick(); } });
      });
      var cp=el('tk-cp'); if(cp) cp.addEventListener('click', function(){ copyToClip(el('tk-term').textContent, 'вывод скопирован'); });
    }
    var poll=E.screenTimer(body);
    function follow(dd){
      wireRuns(dd);
      if(dd.running) poll.after(2000, runsNow);
    }
    if(t) follow(d);
    // after «run» / «stop»: only the runs, the state and the button — the form keeps what the human is typing (a full redraw
    // dropped unsaved edits — review s.106); the run is registered before the router answers, so the first read already sees it
    function runsNow(){
      if(!poll.here()) return;
      poll.stop();
      if(document.hidden){ poll.after(0, runsNow); return; }
      tkPost('task_get', {id:t.id}).then(function(n){
        if(!poll.here() || !n || n.ok!==true) return;
        el('tk-runsb').innerHTML=tkRunsHtml(n); el('tk-state').textContent=tkStateText(n);
        var rb=el('tk-run'); if(rb) rb.innerHTML=icUse('i-zap','s')+trNow(n.running ? 'Остановить' : 'Запустить сейчас');
        d.running=n.running; follow(n);
      }, function(){});
    }
    function collect(){
      var name=el('tk-name').value.trim(), p={};
      if(!name) return err('введите название задачи', 'tk-name');
      p.name_b64=b64utf8(name); p.enabled=el('tk-on').checked ? 1 : 0; p.kind=kind;
      if(kind==='script'){
        var b=el('tk-body').value;
        if(!b.trim()) return err('скрипт пустой', 'tk-body');
        if(b64utf8(b).length>21800) return err('скрипт больше 16 КБ — положите его файлом на роутер', 'tk-body');
        p.lang=tkSegVal('tk-lang')||'sh'; p.body_b64=b64utf8(b);
      } else if(kind==='file'){
        var fp=el('tk-path').value.trim(); if(!/^\//.test(fp)) return err('путь к файлу — полный, от /', 'tk-path');
        p.lang=el('tk-flang').value; p.target_b64=b64utf8(fp); p.args_b64=b64utf8(el('tk-args').value.trim());
      } else {
        var c=el('tk-cmd').value.trim(); if(!c) return err('введите команду', 'tk-cmd');
        p.lang='sh'; p.target_b64=b64utf8(c);
      }
      p.sched_b64=el('tk-son').checked ? b64utf8(cb.get()) : '';
      p.boot=el('tk-boot').checked ? 1 : 0;
      var dl=el('tk-delay').value.trim(); if(!/^\d{1,4}$/.test(dl) || +dl>3600) return err('задержка — число секунд, не больше 3600', 'tk-delay');
      p.delay=dl; p.timeout=tkSegVal('tk-to')||'300'; p.overlap=tkSegVal('tk-ov')||'skip'; p.prio=tkSegVal('tk-pr')||'low';
      p.clockwait=el('tk-clock').checked ? 1 : 0; p.keep=tkSegVal('tk-keep')||'5'; p.mail=tkSegVal('tk-mail')||'fail';
      p.journal=el('tk-journal').checked ? 1 : 0; p.workdir_b64=b64utf8(el('tk-wd').value.trim()); p.env_b64=b64utf8(el('tk-env').value);
      if(t) p.id=t.id;
      err(''); return p;
    }
    function save(run){
      var p=collect(); if(!p) return;
      if(run) p.run=1;
      postAction('task_save', null, t ? 'сохраняю задачу…' : 'создаю задачу…', p, function(r){
        if(!r || !r.ok){ if(r && r.msg && screenAlive(body)) err(String(r.msg)); return; }
        if(!t || run) _tkSel=0;
        taskScrOpen(r.id);
      });
    }
    el('tk-save').addEventListener('click', function(){ save(false); });
    if(el('tk-saverun')) el('tk-saverun').addEventListener('click', function(){ save(true); });
    if(el('tk-cancel')) el('tk-cancel').addEventListener('click', function(){ navUp(); });
    if(t){
      el('tk-run').addEventListener('click', function(){
        if(d.running) postAction('task_stop', null, 'останавливаю задачу…', {id:t.id}, function(){ runsNow(); });
        else postAction('task_run', null, 'запускаю задачу…', {id:t.id}, function(r){ if(r && r.ok) _tkSel=0; runsNow(); });
      });
      el('tk-dup').addEventListener('click', function(){ postAction('task_dup', null, 'копирую задачу…', {id:t.id}, function(r){ if(r && r.ok && r.id) taskScrOpen(r.id); }); });
      el('tk-del').addEventListener('click', function(){
        postAction('task_del', 'Удалить задачу «'+t.name+'»?\n\nСкрипт и настройки удалятся с роутера, строка уйдёт из crontab.', 'удаляю задачу…', {id:t.id},
          function(r){ if(r && r.ok){ navReplace('rr-tasks'); openTasks(); } });
      });
    }
  }

  // ---- a foreign crontab line: a step without an address (the line is identified by its content, not by a URL) ----
  function openCronLine(x){
    var line=b64toUtf8(x.line), p=tkParse(line), kn=tkKnown(line);
    openModal(p ? tkLabel(p.cmd) : tkL('Строка crontab','Crontab line'), {transient:'чужую строку узнают по содержимому — адреса у неё нет', deck:true});
    var body=document.getElementById('modal-body');
    var h='<div class="vwrap c3"><div class="card w2" id="tl-line"><div class="ct"><span translate="no">'+esc(p ? tkLabel(p.cmd) : tkL('непонятная строка','unreadable line'))+'</span>'+(kn ? ' <span class="badge">'+esc(trNow(kn.badge))+'</span>' : '')+'</div>'
      + '<pre class="term" translate="no">'+esc(line)+'</pre>'
      + (p && !x.bad ? '<div style="margin-top:6px">'+pnKv('Включена', 'выключенная остаётся в файле строкой с «#» в начале', pnSw('tl-on', 'Включена', !p.off, false), 'swrow')+'</div>' : '')
      + '<div class="cline">'+(x.bad || !p ? 'cron эту строку пропускает: в ней нет пяти полей расписания и команды. Исправьте её в поле ниже или удалите.'
                                           : 'Чужая строка — не задача панели: её вывод и ошибки cron выбрасывает, и что она делает и удаётся ли, отсюда не видно.')+'</div>'
      + (kn ? '<div class="cline wr">'+esc(trNow(kn.ds))+'</div>' : '')+'</div>';
    if(p && !x.bad){
      h+='<div class="card" id="tl-cmd"><div class="wt">Что запускать</div><div class="f" style="margin-top:0"><label for="tl-c">Команда</label><input id="tl-c" class="mono" value="'+esc(p.cmd)+'" spellcheck="false" autocomplete="off" translate="no" style="max-width:none"></div>'
        + '<div class="cline" id="tl-out" translate="no"></div></div>'
        + '<div class="card w2" id="tl-when"><div class="wt">Когда</div>'+cronBHtml('tlc', p.f.join(' '))+'</div>'
        + '<div class="card" id="tl-adopt"><div class="wt">Взять под управление</div>'
        + noteBox('Строка станет задачей: история запусков с выводом, ограничение по времени, письмо при ошибке, запуск при загрузке и место в бэкапе. Файл останется где лежит, строка в crontab заменится строкой задачи, а при удалении или отключении Enodia вернётся обычной строкой — закомментированной, если задача выключена или без Enodia работать не может.', 'info')
        + '<div class="acts" style="justify-content:flex-start"><button type="button" class="btn" id="tl-adoptb">Взять под управление</button></div></div>';
    } else {
      h+='<div class="card" id="tl-fix"><div class="wt">Исправить строку</div><div class="f" style="margin-top:0"><input id="tl-raw" class="mono" value="'+esc(line)+'" spellcheck="false" autocomplete="off" translate="no" style="max-width:none"></div></div>';
    }
    h+='<div class="cline wr wfull" id="tl-err" role="alert"></div><div class="acts wfull" style="justify-content:flex-start;flex-wrap:wrap">'
      + '<button type="button" class="btn pri" id="tl-save">Сохранить строку</button>'
      + (p && !x.bad ? '<button type="button" class="btn" id="tl-run">'+icUse('i-zap','s')+'Запустить сейчас</button>' : '')
      + '<button type="button" class="btn gh" id="tl-del">'+icUse('i-trash','s')+'Удалить строку</button></div></div>';
    body.innerHTML=h;
    function el(id){ return document.getElementById(id); }
    function err(m){ el('tl-err').textContent=m ? trNow(m) : ''; }
    function done(r){ if(r && r.ok){ navUp(); } else if(r && r.msg && screenAlive(body)) err(String(r.msg)); }
    var cb=(p && !x.bad) ? cronBWire('tlc') : null;
    if(el('tl-on')) el('tl-on').addEventListener('change', function(){
      var on=el('tl-on');
      swPost(on, 'cron_line_toggle', null, on.checked ? 'включаю строку…' : 'выключаю строку…', {old:x.line}, done);
    });
    el('tl-save').addEventListener('click', function(){
      var nl;
      if(cb){ var c=el('tl-c').value.trim(); if(!c){ err('введите команду'); return; } nl=(p.off ? '# ' : '')+cb.get()+' '+c; }
      else nl=el('tl-raw').value.trim();
      if(!nl){ err('строка пустая — для удаления есть своя кнопка'); return; }
      if(nl===line){ navUp(); return; }
      err(''); postAction('cron_line_set', null, 'сохраняю строку…', {old:x.line, new:b64utf8(nl)}, done);
    });
    el('tl-del').addEventListener('click', function(){
      postAction('cron_line_set', 'Удалить строку из crontab?\n\n'+line+(kn ? '\n\n'+kn.ds : ''), 'удаляю строку…', {old:x.line, new:''}, done);
    });
    if(el('tl-adoptb')) el('tl-adoptb').addEventListener('click', function(){
      postAction('cron_adopt', null, 'делаю задачу из строки…', {old:x.line}, function(r){ if(r && r.ok && r.id) taskScrOpen(r.id); else done(r); });
    });
    // «run now» — the console's verb: the same root command line, its output shown here (one copy of «run and capture»)
    if(el('tl-run')) el('tl-run').addEventListener('click', function(){
      var c=el('tl-c').value.trim(), out=el('tl-out'); if(!c) return;
      out.textContent=tkL('выполняю…','running…');
      tkPost('console', {cmd:c}).then(function(r){
        if(!screenAlive(out)) return;
        var o=(r && typeof r.out==='string') ? r.out.replace(/\n$/,'') : '';
        out.innerHTML='<pre class="term" translate="no" style="margin-top:6px">'+esc((o || tkL('(нет вывода)','(no output)'))+'\n'+tkL('(код выхода: ','(exit code: ')+((r && r.code!=null) ? r.code : '?')+')')+'</pre>';
      }, function(){ if(screenAlive(out)) out.textContent=tkL('роутер не ответил','the router did not respond'); });
    });
  }

  // ==== ЭКРАН «УВЕДОМЛЕНИЯ» (`pn-notify`, шаг 7b) — КОЛОДОЙ ====
  // Две карточки — два вопроса: КАК письма уходят (почта) и О ЧЁМ писать (поводы). Поводы называет роутер (`classes` — от events.sh,
  // владельца классов и файла выбора), панель лишь подписывает их словами; незнакомый повод (роутер новее панели) — строкой со своим
  // именем, а не пропуском. Выбор поводов живёт и при ненастроенной почте, и при выключенных письмах — экран говорит, что письма
  // тогда не уйдут. Журнал «Событий» выбор не трогает: письмо и история — разные вопросы (разбор у notify-event.sh).
  // Форма почты — черновиком (`data-nwd`): тумблер соседней карточки перерисовывает экран, и набранное не стирается; сохранили —
  // черновик снят. Отдельной `<form>` нет: пароль почты — не пароль панели, и менеджер паролей записал бы его вторым входом на
  // адрес роутера; по той же причине `new-password` — иначе браузер подставил бы сюда сохранённый пароль ПАНЕЛИ.
  var NF_CLS={
    down:   ['Сбой VPN и его возврат', 'VPN упал или не поднялся после загрузки, резервы кончились и трафик ушёл напрямую, дополнительный выход недоступен — и письмо, когда VPN вернулся'],
    'switch':['Переход на резерв и возврат домой', 'сторож сменил сервер или протокол, вернулся на основной, откатил неудачную ручную смену'],
    wan:    ['Пропал интернет провайдера', 'VPN тут ни при чём; пока связи нет, письму уйти не на чем — обычно приходит одно, когда она вернулась'],
    boot:   ['Роутер загрузился', 'после включения или перезагрузки, если VPN поднялся; не поднялся — это «Сбой VPN»'],
    addr:   ['Сменился внешний адрес', 'только при открытом входе снаружи: в письме — новая ссылка на панель'],
    subs:   ['Подписки', 'активный сервер сменился или пропал из подписки, обновление не прошло, не хватило места'],
    lists:  ['Списки адресов', 'утренняя сводка, сбой обновления, блокировка по адресам снята автоматически'],
    tasks:  ['Задачи', 'ваша задача не удалась или оборвана по времени; успешные — если так выбрано у самой задачи'],
    system: ['Служебное', 'роутер сам вернул снесённые правила, шифрованный DNS не включился или перестал отвечать, раскладка накопителя не сменилась']
  };
  var NF_KEYS=['nt-host', 'nt-port', 'nt-tls', 'nt-user', 'nt-to', 'nt-pass'];
  var RE_MAIL=/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$/;
  var NF_PORTS=['25', '465', '587'];   // порты, которые notify-guard (mark-core.sh) выводит мимо туннеля
  // Порт набран и он не из почтовых — предупреждение сразу, по набранному (а не после сохранения).
  function nfPortWarn(v){
    v=String(v||'').trim();
    return (/^[1-9][0-9]{0,4}$/.test(v) && NF_PORTS.indexOf(v)<0)
      ? noteBox('Порт '+esc(v)+' — не из почтовых (25, 465, 587): мимо туннеля роутер выводит только их. С этим портом письмо идёт по общим правилам и при мёртвом сервере VPN может не дойти.', 'warn') : '';
  }
  function nfFine(d){ return !!d && typeof d==='object' && !d.error && !d.need_login && d.enabled!=null; }
  function openNotify(){
    var fsig=focusMark();
    openModal(null, {route:'pn-notify', deck:true});
    if(moduleScreen('mod-tasks')) return;
    var body=document.getElementById('modal-body'), rep=navIfShown('pn-notify', openNotify); loading(body);
    fetchJson('/cgi-bin/data?section=notify').then(function(d){
      if(!screenAlive(body)) return;
      if(!nfFine(d)){ body.innerHTML=pnErrHtml('nt-mail', 'Почта', pnErrText(null)); return; }
      body.innerHTML=nfHtml(d);
      nwFocusBack(body, fsig);
      nfWire(body, d, rep);
    }, function(e){ if(screenAlive(body)) body.innerHTML=pnErrHtml('nt-mail', 'Почта', pnErrText(e)); });
  }
  function nfFld(id, label, v, attrs){
    return '<label class="dsfld">'+label+'<input id="'+id+'" class="inp" value="'+esc(nwDraftGet(id, v))+'" data-nwd="'+id+'" data-nwgo="nfa=save" spellcheck="false" autocapitalize="off"'+(attrs||'')+'></label>';
  }
  function nfHtml(d){
    var cf=!!d.configured, tls=nwDraftGet('nt-tls', d.smtp_tls||'auto');
    // The form is two lines of fields: it stays open, the two actions stand in the header.
    var h='<div class="vwrap"><div class="card wfull" id="nt-mail"><div class="ct">Почта'
      + (cf ? ' <span class="sub dotb">'+tkL('настроена','configured')+(d.mail_to ? ' · <span class="sens" translate="no">'+esc(d.mail_to)+'</span>' : '')+'</span>' : '')+'<span class="sp"></span>'
      + '<button type="button" class="btn sm" data-nfa="test"'+(cf ? '' : ' disabled title="Сначала сохраните почту"')+'>Отправить тест</button>'
      + '<button type="button" class="btn sm pri" data-nfa="save">Сохранить</button>'
      + qHelp('<p>Заводите пароль приложения, а не основной пароль почты: его можно отозвать у провайдера, не трогая почту. Яндекс — smtp.yandex.ru:465, Gmail — smtp.gmail.com:465, Outlook — smtp.office365.com:587 (STARTTLS).</p>')+'</div>'
      + (cf ? '' : '<div class="cline wr">Почта не настроена — заполните поля и сохраните.</div>')
      + '<div id="nt-portw">'+nfPortWarn(nwDraftGet('nt-port', String(d.smtp_port||'465')))+'</div>'
      + '<div class="nt-form">'+nfFld('nt-host', 'Сервер SMTP', d.smtp_host||'smtp.yandex.ru', ' autocomplete="off"')
      +   nfFld('nt-port', 'Порт', d.smtp_port||'465', ' inputmode="numeric" autocomplete="off"')
      + '<label class="dsfld">Шифрование<select id="nt-tls" class="inp" data-nwd="nt-tls">'
      +   '<option value="auto"'+(tls==='auto'?' selected':'')+'>Авто (по порту: 465 → SSL, 587 → STARTTLS)</option>'
      +   '<option value="implicit"'+(tls==='implicit'?' selected':'')+'>SSL/TLS (обычно порт 465)</option>'
      +   '<option value="starttls"'+(tls==='starttls'?' selected':'')+'>STARTTLS (обычно порт 587)</option></select></label>'
      // Адреса — `type="text"` с `inputmode="email"`: у поля email браузер не даёт поставить каретку в конец (`setSelectionRange`
      // бросает), и после перерисовки набор шёл в НАЧАЛО адреса (замер в Chromium, ревью шага 7b). Клавиатура телефона — та же.
      + nfFld('nt-user', 'Логин (адрес почты)', d.smtp_user||'', ' inputmode="email" autocomplete="off"')
      +   '<label class="dsfld">'+(cf ? 'Пароль приложения — пусто: не менять' : 'Пароль приложения')
      +   '<input id="nt-pass" class="inp" type="password" autocomplete="new-password" value="'+esc(nwDraftGet('nt-pass', ''))+'" data-nwd="nt-pass" data-nwgo="nfa=save" spellcheck="false"></label>'
      + nfFld('nt-to', 'Кому слать', d.mail_to||'', ' inputmode="email" autocomplete="off"')+'</div>'
      // Защита «письма мимо туннеля» (mark-core.sh, notify-guard) стоит на портах 25/465/587: с другим портом письмо идёт по общим
      // правилам и при адресе сервера в списках VPN уедет в туннель — ровно в тот момент, когда он мёртв (ревью шага 7b).
      + '<div class="cline wr" id="nt-err" role="alert"></div>'
      + '<div class="cline" id="nt-dirty" style="display:none">Изменения не сохранены — тест-письмо уйдёт по сохранённым настройкам.</div>'
      + (cf ? '' : '<div class="cline">Тест-письмо — после сохранения почты.</div>')
      // Фразы — цельными узлами, без <b>/<span> внутри: перевод берёт текстовый узел целиком, и склейку из кусков не переведёт.
      + (location.protocol==='https:' ? '' : '<div class="cline wr">Пароль уйдёт по локальной сети открытым: панель открыта по HTTP.</div>')+'</div>';
    h+='<div class="card wfull" id="nt-what"><div class="ct">О чём писать<span class="sp"></span><button type="button" class="btn sm" data-cact="events" title="что происходило с роутером — всё, о чём могло прийти письмо">События</button>'
      + qHelp('<p>Журнал «Событий» ведётся всегда — выбор здесь касается только писем. Письма на портах 25, 465 и 587 уходят мимо туннеля по построению: иначе при мёртвом сервере не дошло бы именно то письмо, ради которого почту и заводят.</p>')+'</div><div class="sw2">'
      + pnKv('Письма о событиях', d.enabled ? (cf ? 'уходят на почту по поводам ниже' : '<span class="wr">включены, но почта не настроена — письма не уходят</span>')
                                         : 'выключены все разом — выбор поводов ниже сохранится', pnSw('nt-on', 'Письма о событиях', !!d.enabled, false), 'swrow');
    var cls=Array.isArray(d.classes) ? d.classes.filter(function(c){ return c && /^[a-z]+$/.test(c.id||''); }) : null;
    if(!cls) h+='<div class="cline wr">Роутер не сообщил поводы писем — обновите скрипты роутера, чтобы выбирать, о чём писать.</div>';
    else if(!cls.length) h+='<div class="cline">Нет событий, для которых можно настроить письма.</div>';
    else {
      cls.forEach(function(c){
        var w=NF_CLS[c.id] || [c.id, ''];
        h+=pnKv(w[0], w[1], pnSw('nt-c-'+c.id, w[0], c.mail!==false, false), 'swrow');
      });
    }
    h+='</div></div>';
    return h+'</div>';
  }
  function nfWire(body, d, rep){
    wireCacts(body);
    // «Не сохранено» — по сравнению с тем, что ответил роутер; пароль непустой — всегда правка.
    function dirty(){
      var cur={'nt-host':d.smtp_host||'smtp.yandex.ru', 'nt-port':String(d.smtp_port||'465'), 'nt-tls':d.smtp_tls||'auto', 'nt-user':d.smtp_user||'', 'nt-to':d.mail_to||'', 'nt-pass':''};
      return NF_KEYS.some(function(k){ var v=nwVal(k); return v!=null && v!==cur[k]; });
    }
    function showDirty(){
      nwDirtyShow('nt-dirty', !!d.configured && dirty());
      var pw=document.getElementById('nt-portw'), h=nfPortWarn(nwVal('nt-port'));
      if(pw && pw._h!==h){ pw.innerHTML=h; pw._h=h; }
    }
    nwDraftWire(body, showDirty);
    showDirty();
    function err(t, id){ var e=document.getElementById('nt-err'); if(e) e.textContent=t; if(id){ var f=document.getElementById(id); if(f) try{ f.focus(); }catch(x){} } }
    function save(){
      var host=(nwVal('nt-host')||'').trim(), port=(nwVal('nt-port')||'').trim(), tls=nwVal('nt-tls')||'auto',
          user=(nwVal('nt-user')||'').trim(), to=(nwVal('nt-to')||'').trim(), pass=nwVal('nt-pass')||'';
      // Проверки — те же, что у роутера (cgi-bin/action write_notify_conf): тут — чтобы сказать причину у поля, там — потому что
      // фронту верить нельзя. Прежде отказ уходил строкой в журнал действий, и кнопка «ничего не делала».
      if(host && !/^[A-Za-z0-9.-]+$/.test(host)) return err('сервер: только латиница, цифры, точки и дефис', 'nt-host');
      if(!/^[1-9][0-9]{0,4}$/.test(port) || +port>65535) return err('порт — число от 1 до 65535', 'nt-port');
      if(!RE_MAIL.test(user)) return err('логин: нужен адрес почты', 'nt-user');
      if(!RE_MAIL.test(to)) return err('«кому»: нужен адрес почты', 'nt-to');
      if(pass && !/^[A-Za-z0-9._@!#%^*+=:~-]+$/.test(pass)) return err('пароль: только латиница, цифры и знаки ._@!#%^*+=:~- — без пробелов и кавычек', 'nt-pass');
      if(!pass && !d.configured) return err('введите пароль приложения', 'nt-pass');
      err('');
      postAction('write_notify_conf', null, 'сохраняю почту…', {host:host, port:port, tls:tls, user:user, to:to, pass:pass},
                 function(r){ if(r && r.ok) nwDraftDrop(NF_KEYS); rep(); });
    }
    body.addEventListener('click', function(ev){
      for(var x=ev.target; x && x!==body; x=x.parentNode){
        var a=x.getAttribute && x.getAttribute('data-nfa'); if(!a) continue;
        if(a==='save') save();
        else if(a==='test') postAction('notify_test', null, 'отправляю тест-письмо…');
        return;
      }
    });
    var on=document.getElementById('nt-on');
    if(on) on.addEventListener('change', function(){
      // Выключить ВСЕ письма — с вопросом, как и один «Сбой VPN»: это больше, чем он (ревью шага 7b).
      swPost(on, on.checked ? 'notify_on' : 'notify_off', on.checked ? null : 'Выключить все письма?\n\nО сбое VPN вы тогда узнаете только из панели. Журнал «Событий» ведётся по-прежнему.',
             on.checked ? 'включаю письма…' : 'выключаю письма…', null, rep);
    });
    (d.classes||[]).forEach(function(c){
      var sw=c && document.getElementById('nt-c-'+c.id); if(!sw) return;
      sw.addEventListener('change', function(){
        // Сбой VPN — ровно то письмо, ради которого почту заводят: выключить его — с вопросом.
        var q=(!sw.checked && c.id==='down') ? 'Не присылать письма о сбое VPN?\n\nИменно ради них почту и заводят: при мёртвом сервере вы узнаете о нём только из панели.' : null;
        swPost(sw, 'notify_mail', q, 'сохраняю выбор писем…', {cls:c.id, on:sw.checked ? 1 : 0}, rep);
      });
    });
  }
  return {openTasks:openTasks, openTaskNew:openTaskNew, taskScrOpen:taskScrOpen, openNotify:openNotify};
}};
