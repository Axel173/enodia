/* ui-free.js — screen «Бесплатные серверы» (`cn-free-servers`). Owned by mod-subs.
   Loaded by uiLoad() of panel.js; the bridge `E`, `code` and the rule about live values — see the header of ui-tasks.js.
   The router is the only truth: every tab shows the job of `free_status`. The screen keeps what is not the router's yet — the ticks and
   the source of the next search and speed queue. The list itself is foundList() of panel.js. Names pass through fsName() and esc(). */
document.currentScript.ui={code:'100243', open:function(E){
  var b64toUtf8=E.b64toUtf8, esc=E.esc, loading=E.loading, logLine=E.logLine, moduleMissing=E.moduleMissing, noteBox=E.noteBox,
      nwDraftGet=E.nwDraftGet, nwDraftSet=E.nwDraftSet, openModal=E.openModal, showToast=E.showToast, subPost=E.subPost, tkL=E.tkL;
  var FS_PROTO={ss:'Shadowsocks', shadowsocks:'Shadowsocks', vless:'VLESS', trojan:'Trojan', http:'HTTP', hy2:'Hysteria2', hysteria2:'Hysteria2'};
  // Why a search brought nothing or ended early: [heading, explanation, icon].
  var FS_END={
    none:['Ни один сервер не ответил', 'Список меняется. Попробуйте позже или укажите другой.', 'i-globe'],
    unchecked:['Ни одна проверка не завершена', 'Попробуйте другой список.', 'i-list'],
    stopped:['Поиск остановлен', 'До остановки никто не успел ответить.', 'i-clock'],
    source:['Список не загрузился', 'Источник не отвечает или прислал не список серверов. Попробуйте позже или укажите другой адрес.', 'i-dl'],
    memory:['Роутеру не хватило памяти', 'Проверка остановилась, чтобы не мешать домашней сети. Повторите позже, когда роутер будет меньше занят.', 'i-cpu'],
    direct:['Нет связи через провайдера', 'Серверы проверяются в обход VPN, но напрямую роутер в интернет не вышел. Проверьте подключение к провайдеру.', 'i-globe'],
    busy:['Роутер занят другой проверкой', 'Дождитесь её окончания и запустите поиск ещё раз.', 'i-clock'],
    interrupted:['Поиск прервался', 'Роутер не довёл проверку до конца. Запустите поиск ещё раз.', 'i-clock'],
    failed:['Поиск не удался', 'Роутер не смог проверить серверы. Запустите поиск ещё раз.', 'i-ban']
  };
  // Refusals of a single action (the `code` of the router's answer).
  var FS_NO={
    busy:'На роутере уже идёт другая проверка. Дождитесь её окончания',
    source:'Адрес не подходит. Нужна ссылка, которая начинается с https://',
    space:'Не хватает места для всех выбранных серверов. Отметьте меньше',
    memory:'Роутеру не хватает памяти. Повторите позже',
    stale:'Список на роутере изменился, экран обновлён',
    failed:'Роутер не смог выполнить действие'
  };
  // Control and direction-changing characters of a stranger's name would repaint the text around it.
  function fsName(r){
    var s=E.srvFlag(r.name_b64 ? b64toUtf8(r.name_b64) : r.name).rest;
    s=s.replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/g,' ').replace(/\s+/g,' ').trim();
    return Array.from(s).slice(0,80).join('');
  }
  function fsLive(d){ return d.state==='download' || d.state==='running'; }
  // What the router could try: the rest of the list is unsupported, broken or repeated.
  function fsSum(d){
    var out=(+d.unsupported||0)+(+d.skipped||0)+(+d.duplicate||0)+(+d.not_direct||0), total=+d.total||0;
    return {total:total, out:out, fit:Math.max(0,total-out), checked:+d.checked||0};
  }
  // The heading and the words of an end that is worth explaining: nothing found, or not the whole list.
  function fsEnd(d){
    if(d.state==='idle') return null;
    return d.state==='done' ? (+d.checked ? FS_END.none : FS_END.unchecked) : FS_END[d.state] || FS_END.failed;
  }

  function openFree(){
    openModal(null, {route:'cn-free-servers', deck:true});
    var body=document.getElementById('modal-body'), tm=E.screenTimer(body);
    var last=null, view='', job='', saved=new Set(), sending='', done='', attempt='';
    var statusRequest=0, statusApplied=0;
    loading(body);
    function q(s){ return body.querySelector(s); }
    function each(s, fn){ Array.prototype.forEach.call(body.querySelectorAll(s), fn); }
    function on(s, type, fn){ q(s).addEventListener(type, fn); }
    function rowsOf(d){ return d.rows||[]; }
    function kept(r){ return !!r.saved || saved.has(String(r.id)); }
    function bulkIds(d){ return rowsOf(d).filter(function(r){ return !kept(r) && !r.insecure; }).map(function(r){ return String(r.id); }); }
    function allPicked(ids){ return ids.every(function(id){ return L.picked.has(id); }); }
    function noDirect(d){ return tkL('прямая проверка недоступна: ','direct check unavailable: ')+(+d.not_direct); }
    var L=E.foundList(body, tm, {
      title:'Выберите серверы', kept:kept, row:rowOf, paint:function(){ paint(last); }, pick:function(){ paintSave(last); },
      busy:function(){ return !!sending || !!last.speed_running; },
      speed:function(id){ attempt=E.wpJobId(); act('speed', {job:job, id:id, attempt:attempt}); },
      speedConsent:E.confirmSpeedTraffic,
      speedRunning:function(id){ return last.speed_running && id===String(last.speed_id); },
      facts:E.factHtml('i-star','После сохранения','Серверы появятся на экране «Серверы». Любой из них можно сделать основным или отдать под выход.')
        + E.factHtml('i-refresh','Могут стать резервом','Если основной сервер перестанет отвечать, роутер может перейти на сохранённый.')
        + E.factHtml('i-eye','Это чужие серверы','Их владельцы видят ваш IP-адрес, адреса сайтов и всё, что передаётся без шифрования.')
    });

    /* ---- the source of the next search ---- */
    function srcRow(){   // null — the person's own list
      var list=last.sources||[], id=nwDraftGet('fs-src', last.source||'');
      return id==='own' ? null : list.filter(function(s){ return s.id===id; })[0] || list[0] || null;
    }
    function srcTitle(s){ return esc(String(s.publisher||s.id).split(' · ')[0]); }
    function srcHtml(){
      var now=srcRow(), own=!now;
      return '<details class="fs-src" data-more="fs-src"><summary><span>Источник:</span> '+(own ? '<b>свой список</b>' : '<b translate="no">'+srcTitle(now)+'</b>')+' · <span class="ilink">изменить</span></summary>'
        + '<div class="segbar sm" id="fs-seg">'+(last.sources||[]).map(function(s){
            return '<span class="seg'+(s===now?' on':'')+'" data-fs-src="'+esc(s.id)+'" translate="no">'+srcTitle(s)+'</span>';
          }).join('')+'<span class="seg'+(own?' on':'')+'" data-fs-src="own">Свой список</span></div>'
        + (own ? '<label class="dsfld"><span>Адрес списка</span><input class="inp" id="fs-url" type="url" autocomplete="off" spellcheck="false" placeholder="https://" value="'+esc(nwDraftGet('fs-url',''))+'"></label>'
            + '<div class="cline">Подойдёт список в формате Nova или обычный, где на каждой строке одна ссылка на сервер.</div>'
          : '<div class="cline"><span>Открытый список, автор</span> <span translate="no">'+esc(now.publisher)+'</span>. <span>Роутер загрузит его с сайта</span> <span translate="no">'+esc(now.host)+'</span>.</div>')+'</details>';
    }
    function srcPaint(){
      var box=q('#fs-source'), open=!!box.querySelector('details[open]');
      box.innerHTML=srcHtml(); box.firstChild.open=open;
      E.wireSeg('fs-seg','data-fs-src',function(v){
        nwDraftSet('fs-src',v); srcPaint();
        q(v==='own' ? '#fs-url' : '#fs-seg .seg.on').focus();
      });
      if(srcRow()) return;
      on('#fs-url','input',function(ev){ nwDraftSet('fs-url',ev.target.value); });
      on('#fs-url','keydown',function(ev){ if(ev.key==='Enter' && !ev.isComposing){ ev.preventDefault(); find(); } });
    }

    /* ---- requests ---- */
    // Every action ends with a fresh status: the screen redraws from the router's answer, not from a guess.
    function act(name, params, ok){
      if(sending) return;
      L.hold({start:'#fs-stop,#fs-go', stop:'#fs-go', save:'#fs-save .btn.pri'}[name]);
      sending=name; statusApplied=++statusRequest; tm.stop();
      var delay=0;
      each('#fs-go,#fs-stop,[data-fs="save"]', function(b){ b.disabled=true; });
      subPost(Object.assign({action:'free_'+name}, params)).then(function(r){
        if(r && r.ok){ if(ok) ok(); return; }
        if(name==='speed' && r && r.code==='waiting'){
          L.queue.unshift(L.measuring); L.measuring=''; attempt=''; delay=1200; return;
        }
        if(name==='stop' && params.attempt && r && r.code==='stale') return;
        L.queue=[]; L.measuring=''; if(name==='speed') attempt='';
        showToast(r && r.code ? FS_NO[r.code]||FS_NO.failed : (r && r.msg)||FS_NO.failed, false);
      }, function(){ L.queue=[]; L.measuring=''; showToast('роутер не ответил', false); }).then(function(){
        sending='';
        if(tm.here()){ if(delay){ tm.after(delay, poll); paint(last); } else poll(); }
      });
    }
    function find(){
      var s=srcRow(), url=s ? '' : nwDraftGet('fs-url','').trim();
      if(!s && !/^https:\/\/[^\s\/]+/i.test(url)){
        q('.fs-src').open=true; q('#fs-url').focus();
        showToast(FS_NO.source, false); return;
      }
      act('start', {source:s ? s.id : 'own', url:url, consent:1}, function(){ logLine(tkL('→ поиск бесплатных серверов','→ searching for free servers'), null); });
    }
    function save(){
      var ids=Array.from(L.picked);
      act('save', {job:job, ids:ids.join(',')}, function(){
        ids.forEach(function(id){ saved.add(id); }); L.picked.clear();
        done=tkL('Сохранено: ','Saved: ')+ids.length; logLine(done, true);
      });
    }
    function poll(){
      if(!tm.ready(poll)) return;
      var key=attempt, turn=++statusRequest, fast=key || L.queue.length || last && (fsLive(last) || last.speed_running);
      if(fast) tm.after(1200, poll);
      E.vpnRequest(function(signal){ return subPost({action:'free_status', job:job, attempt:key}, signal); }, 2500).then(function(d){
        if(!tm.here() || sending || key!==attempt || turn<=statusApplied) return;
        if(!d || (!d.ok && d.code!=='components')){ if(!fast) unread(); return; }
        statusApplied=turn;
        if(attempt && !d.speed_owned){
          if(rowsOf(d).some(function(r){ return String(r.id)===L.measuring && r.speed_paused; })) L.queue.unshift(L.measuring);
          L.measuring=''; attempt='';
        }
        while(L.queue.length && !rowsOf(d).some(function(r){ return String(r.id)===L.queue[0] && !(r.speed>0); })) L.queue.shift();
        if(!(fsLive(d) || d.speed_running || L.queue.length)) tm.stop();
        else if(!fast) tm.after(1200, poll);
        paint(d); L.next();
      }, function(){ if(!fast && tm.here() && !sending && turn>statusApplied) unread(); });
    }
    function unread(){
      if(last){ tm.after(3000, poll); return; }
      body.innerHTML='<div class="vwrap"><div class="card w2" role="alert"><div class="wt">Найти сервер</div><div class="cline wr">Роутер не ответил.</div>'
        + '<div class="acts"><button type="button" class="btn pri">Повторить</button></div></div></div>';
      on('button','click',function(){ loading(body); poll(); });
    }

    /* ---- first visit, a search that brought nothing, no engine ---- */
    function startHtml(d, plan){
      var end=plan ? ['Сначала нужен компонент Xray', 'Через него роутер подключается к бесплатным серверам. План покажет, сколько места он займёт.', 'i-plus'] : fsEnd(d), n=fsSum(d);
      var counts='', seen=+d.seen||0;
      if(!plan && (d.state==='done' || n.checked || n.out || +d.cut)){
        counts=' <span translate="no">'+tkL('Проверено: ','Checked: ')+n.checked+'. '+tkL('Исключено: ','Excluded: ')+n.out+'.';
        if(+d.not_direct) counts+=' '+noDirect(d)+'.';
        if(+d.cut) counts+=' '+tkL('Просмотрено до лимита: ','Reviewed before the limit: ')+seen
          +(n.total>seen ? tkL(' из ',' of ')+n.total : '')+'.';
        counts+='</span>';
      }
      return '<div class="vwrap c3 fs-deck"><div class="card w2 eq" id="fs-find"><div class="wt">Найти сервер</div>'
        + (end ? '<div class="fs-end" role="status">'+E.factHtml(end[2], end[0], '<span>'+end[1]+'</span>'+counts)+'</div>'
          : '<p class="fs-lead">Если своего VPN-сервера нет, можно подобрать бесплатный. Роутер загрузит открытый список, проверит каждый сервер через вашего провайдера и покажет те, что ответили.</p>')
        + (plan ? '<div class="acts"><button type="button" class="btn pri" id="fs-plan">Открыть план установки</button></div>'
          : noteBox('<b>Эти серверы держат незнакомые люди.</b> <span>Владелец сервера видит, какие сайты вы открываете, и всё, что передаётся без шифрования. Уже при проверке каждый сервер узнает ваш IP-адрес. Банк и госуслуги через них лучше не открывать.</span>','warn')
            + '<div class="acts"><button type="button" class="btn pri" id="fs-go">'+(end ? 'Попробовать ещё раз' : 'Найти серверы')+'</button><span class="tiny">Обычно занимает около минуты</span></div>'
            + '<div id="fs-source"></div>')
        + '</div><div class="card eq"><div class="wt">Как это работает</div><div class="wp-how">'
        + E.factHtml('i-router','Проверка из вашей сети','Сервер, который работает у других, может не открываться у вас. Поэтому роутер проверяет каждый сам, в обход VPN.')
        + E.factHtml('i-list','Выбираете вы','Отметьте любое число серверов. На роутер запишутся только они.')
        + E.factHtml('i-shield','Подключение не меняется','Основной сервер и выходы останутся прежними, пока вы сами их не смените.')
        + '</div></div></div>';
    }

    /* ---- the search and its results ---- */
    function wireResult(){
      on('#fs-stop','click',function(){
        var key=attempt; L.queue=[]; L.measuring=''; attempt='';
        if(fsLive(last) || last.speed_owned) act('stop', {job:job, attempt:key}); else paint(last);
      });
      L.wire();
      on('#fs-all','click',function(){
        var ids=bulkIds(last), all=allPicked(ids);
        ids.forEach(function(id){ if(all) L.picked.delete(id); else L.picked.add(id); });
        paintRows(last); paintSave(last);
      });
      on('#fs-save','click',function(ev){
        var b=ev.target.closest('[data-fs]'), what=b && b.getAttribute('data-fs');
        if(what==='save') save();
        else if(what==='speed') L.measure(unmeasured(last));
        else if(what==='servers'){
          E._srvTabWant=rowsOf(last).some(function(r){ return kept(r) && !/^hy/i.test(r.proto); }) ? 'xray' : 'hy2';
          E.openServers();
        }
      });
    }
    function unmeasured(d){
      return rowsOf(d).map(function(r){ return r.speed>0 ? '' : String(r.id); }).filter(function(id){ return L.picked.has(id) && id!==L.measuring && L.queue.indexOf(id)<0; });
    }
    function rowOf(r){
      var land=r.country ? E.srvCountryLabel(r.country) : '', nm=fsName(r);
      return {cc:land ? r.country : '', name:esc(land || nm || tkL('Без имени','No name')),
        mark:r.insecure ? '<span class="chip sm wr" translate="no">'+tkL('без проверки сертификата','certificate not verified')+'</span>' : '',
        ds:'<span>'+esc(FS_PROTO[String(r.proto).toLowerCase()] || r.proto || '—')+'</span>'
          + (land && nm ? '<span class="fs-from sens" title="'+esc(nm)+'">'+esc(nm)+'</span>' : '')};
    }
    function paintRows(d){
      var n=fsSum(d);
      L.paint(rowsOf(d), fsLive(d), n.total ? n.fit-n.checked : 6);
    }
    function paintSum(d){
      var n=fsSum(d), live=fsLive(d), end=!live && d.state!=='done' ? fsEnd(d) : null, more='', out=[];
      L.sum(live ? 'Идёт поиск' : end ? end[0] : 'Поиск завершён', d.state==='download' ? '<div class="cline lead">Загружаем список…</div>' : L.checked(n.checked, n.fit),
        live ? (n.total ? 100*(n.checked+n.out)/n.total : 0) : null);
      if(end && d.state!=='stopped') more+='<div class="cline wr">'+end[1]+'</div>';
      if(+d.cut) more+='<div class="cline wr" translate="no">'+tkL('Список длиннее, чем помещается в память роутера. Проверены первые '+(+d.seen||n.fit)+'.', 'The list is longer than the router can hold. The first '+(+d.seen||n.fit)+' were checked.')+'</div>';
      if(+d.unsupported) out.push(tkL('роутер не поддерживает ','unsupported ')+(+d.unsupported));
      if(+d.duplicate) out.push(tkL('повторы ','duplicates ')+(+d.duplicate));
      if(+d.skipped) out.push(tkL('с ошибками ','broken ')+(+d.skipped));
      if(+d.not_direct) out.push(noDirect(d));
      if(!live && out.length) more+='<div class="cline" translate="no">'+tkL('Не проверялись: ','Not checked: ')+out.join(', ')+'.</div>';
      var at=E.impFmtTime(Date.parse(d.updated)/1000);
      if(!live && at) more+='<div class="cline"><span>Список обновлён</span> '+at+'</div>';
      L.put(q('#fs-more'), more);
    }
    function paintSave(d){
      var n=L.picked.size, live=fsLive(d), rows=rowsOf(d), h='';
      if(n){
        done='';
        h='<div class="rp-bar"><span class="grow"><span translate="no">'+tkL('Выбрано: ','Selected: ')+n+'</span>'+(live ? '. <span>Сохранить можно, когда поиск закончится.</span>' : L.measuring || d.speed_running ? '. <span>Сохранить можно, когда замер закончится.</span>' : '')+'</span>'
          + (!live && unmeasured(d).length ? '<button type="button" class="btn gh" data-fs="speed">Измерить скорость</button>' : '')
          + '<button type="button" class="btn pri" data-fs="save"><span>Сохранить выбранные</span> · '+n+'</button></div>';
      } else if(done) h='<div class="rp-bar" role="status"><span class="grow"><b translate="no">'+done+'.</b> <span>Теперь выберите основной сервер или добавьте выход.</span></span>'
          + '<button type="button" class="btn pri" data-fs="servers">Открыть «Серверы»</button></div>';
      // act() locks the button too: the bar is redrawn by what it says, the lock is set apart.
      if(rows.some(function(r){ return r.insecure; })) h='<div class="cline wr" translate="no">'
        +tkL('Серверы с пометкой не подтверждают, что они настоящие: на пути к ним могут подставить чужой сервер.',
          'Marked servers do not prove who they are: someone on the way could put another server in their place.')+'</div>'+h;
      var box=q('#fs-save'); L.put(box, h);
      var b=box.querySelector('[data-fs="save"]'); if(b) b.disabled=live || !!sending || !!L.measuring || !!d.speed_running;
      var ids=bulkIds(d), all=q('#fs-all');
      all.hidden=ids.length<2;
      L.put(all, allPicked(ids) ? 'Снять выбор' : 'Выбрать все');
    }
    function paint(d){
      var plan=d.code==='components' || moduleMissing('proto-xray'), live=fsLive(d);
      var newJob=d.job && d.job!==job;
      if(newJob){ job=d.job; L.reset(); saved.clear(); attempt=''; done=''; }
      last=d;
      var next=plan ? 'plan' : live || rowsOf(d).length ? 'result' : d.state;
      if(next!==view || newJob && next!=='result'){
        view=next;
        body.innerHTML=next==='result' ? L.html() : startHtml(d, plan);
        if(plan) on('#fs-plan','click',function(){ E.openPackages(false, 'xray'); });
        else { srcPaint(); on('#fs-go','click',find); }
        if(next==='result') wireResult();
      }
      var go=q('#fs-go'); if(go) go.disabled=!!sending || !!L.measuring || !!d.speed_running;
      if(next!=='result'){ if(!sending) L.refocus(); return; }
      var stop=q('#fs-stop');
      var canStop=live || !!L.queue.length || !!d.speed_owned;
      if(!canStop && document.activeElement===stop) L.hold('#fs-go');
      stop.hidden=!canStop; stop.disabled=!!sending;
      go.hidden=live; q('#fs-source').hidden=live;
      paintRows(d); paintSum(d); paintSave(d);
      if(!sending) L.refocus();
    }
    if(moduleMissing('proto-xray')) paint({code:'components'}); else poll();
  }
  return {openFree:openFree};
}};
