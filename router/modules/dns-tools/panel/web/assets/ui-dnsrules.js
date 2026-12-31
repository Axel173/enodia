/* DNS rules (mod-dns-tools). A rule owns a snapshot, never a subscription to a source. */
document.currentScript.ui={code:'100243', open:function(E){
  var CHEV=E.CHEV, DZ_ICON=E.DZ_ICON, RE_IP4=E.RE_IP4, askConfirm=E.askConfirm, dohCatLabel=E.dohCatLabel, dohCatRow=E.dohCatRow, esc=E.esc,
     fetchJson=E.fetchJson, geoNumFmt=E.geoNumFmt, geoQMatch=E.geoQMatch, geoQNorm=E.geoQNorm, geoSrcL=E.geoSrcL, loadTech=E.loadTech,
     idnShow=E.idnShow, idnText=E.idnText, idnEdit=E.idnEdit, loading=E.loading, lrowGo=E.lrowGo, moduleScreen=E.moduleScreen, navUp=E.navUp, noteBox=E.noteBox, qHelp=E.qHelp, nwDraftDrop=E.nwDraftDrop,
     nwDraftGet=E.nwDraftGet, nwDraftSet=E.nwDraftSet, nwDraftWire=E.nwDraftWire, oops=E.oops, openDns=E.openDns, openModal=E.openModal,
     openPackages=E.openPackages, optTile=E.optTile, riBlkDomOk=E.riBlkDomOk, rnVals=E.rnVals, rpBadge=E.rpBadge, screenAlive=E.screenAlive,
     showToast=E.showToast, tkL=E.tkL, tokPost=E.tokPost, trNow=E.trNow, vpnRequest=E.vpnRequest, wireCacts=E.wireCacts, wireDz=E.wireDz,
     wireSeg=E.wireSeg;
  function fwdHost(raw){
    // Unlike normDom, preserve www: dropping it would also redirect all its siblings.
    var s=String(raw).trim().toLowerCase().replace(/^https?:\/\//,'').split(/[/?#]/)[0].replace(/^\*\./,'').replace(/:\d+$/,'').replace(/\.$/,'');
    if(/[^\x00-\x7f]/.test(s)){
      if(!/^[a-zа-яё0-9.-]+$/.test(s)) return '';
      s=idnText(s);
    }
    return s.length<=253 && riBlkDomOk(s) && !/\.\d+$/.test(s) ? s : '';
  }
  function fwdBatch(raw, sites){
    var seen=new Set(sites), result={added:[], dup:[], bad:[]};
    var tokens=rnVals(raw.replace(/(^|[\s,;])(?:#|\/\/|!).*$/gm,'$1').replace(/[|<>()\[\]{}"'«»，；•·]+/g,' '));
    tokens.forEach(function(token){
      var s=fwdHost(token);
      if(!s) result.bad.push(token);
      else if(seen.has(s)) result.dup.push(s);
      else { seen.add(s); result.added.push(s); }
    });
    return result;
  }
  function fwdActive(d, r){ return r.enabled && (r.dns!=='isp' || d.ips.isp.length>0); }
  function fwdIndex(d, draft){
    var by=Object.create(null), overlaps=[];
    function add(r){
      r.sites.forEach(function(s){ (by[s]||(by[s]=[])).push(r); });
    }
    d.rules.forEach(function(r){ add(draft && r.id===draft.id ? draft : r); });
    if(draft && !draft.id) add(draft);
    function match(s){
      var hits=[];
      for(; s.indexOf('.')>=0; s=s.slice(s.indexOf('.')+1)){
        if(by[s]) hits=hits.concat(by[s]);
      }
      return {hits:hits, win:hits.find(function(r){ return fwdActive(d,r); })};
    }
    var keys=Object.keys(by), lines=0;
    keys.forEach(function(s){
      // Only a winner at this exact name emits lines. An inherited suffix has its own entry.
      var m=match(s), win=by[s].find(function(r){ return fwdActive(d,r); });
      if(win) lines+=win.proto==='plain' && win.dns!=='own' ? (d.ips[win.dns]||[]).length : 1;
      if(new Set(m.hits).size>1) overlaps.push(s);
    });
    return {match:match, total:keys.length, lines:lines, overlaps:overlaps};
  }
  // WHO answers comes from the resolver catalogue; HOW it is asked is the protocol. `plain` = ordinary DNS.
  var FWD_CAT=[], FWD_TOP=['ya','cloudflare','google','quad9'];
  var FWD_PP={doh:'DoH', dot:'DoT', doh3:'DoH3', doq:'DoQ', odoh:'ODoH', plain:''};
  function fwdRes(k){
    if(k==='ya') return tkL('Яндекс','Yandex');
    if(k==='isp') return tkL('Провайдер','Provider');
    if(k==='own') return tkL('Свой','Custom');
    var c=dohCatRow(FWD_CAT,k);
    return c ? c.n.replace(/\s*\(.*\)$/,'') : k;
  }
  function fwdOwn(ip){
    var m=/^(https|tls):\/\/([a-z0-9.-]+)(:\d+)?(\/\S*)?$/i.exec(ip);
    if(m) return {proto:m[1].toLowerCase()==='https'?'doh':'dot', host:m[2]};
    return RE_IP4.test(ip) ? {proto:'plain', host:ip} : null;
  }
  function fwdDns(r){
    var own=r.dns==='own' && r.proto!=='plain' && fwdOwn(r.ip), n=own ? own.host : fwdRes(r.dns);
    return n+(r.proto==='plain' ? '' : ' · '+FWD_PP[r.proto]);
  }
  // Only site rules with the same endpoint and protocol share a listener.
  function fwdKey(r){ return r.dns==='own' ? 'own|'+r.ip : r.dns+'|'+r.proto; }
  function fwdEnc(rules){
    var by=Object.create(null);
    rules.forEach(function(r){ if(r.enabled && r.port && r.proto!=='plain') by[fwdKey(r)]=fwdDns(r); });
    return Object.keys(by).map(function(k){ return {k:k, n:by[k]}; });
  }
  function fwdSmall(){ return tkL('На роутере со 128 МБ памяти для всех сайтов можно выбрать только один шифрованный DNS.','Routers with 128 MB of memory support only one encrypted DNS service across all site rules.'); }
  function fwdEncLine(d, used){
    return tkL('Шифрованные DNS для сайтов · ','Encrypted DNS for sites · ')+used+tkL(' из ',' of ')+d.encLimit;
  }
  function fwdIps(d, r){
    if(r.dns==='own') return r.ip;
    return (Array.isArray(d.ips[r.dns])?d.ips[r.dns]:[]).join(' · ');
  }
  function fwdName(r){ return '<span class="sens" translate="no">'+esc(r.name||tkL('Новое правило','New rule'))+'</span>'; }
  function fwdCount(n){ return tkL('Сайтов','Sites')+' · '+geoNumFmt(n); }
  function fwdOver(d,idx){ return idx.total>d.limit || idx.lines>d.limit; }
  function fwdCap(d, total, lines){
    var slow=lines>d.warn ? '<div class="cline wr">'+tkL('Строк DNS','DNS entries')+' · '+geoNumFmt(lines)+' / '+geoNumFmt(d.limit)
      +'. '+tkL('Роутер может отвечать медленнее.','The router may respond more slowly.')+'</div>' : '';
    return '<div class="cline'+(total>d.limit?' wr':'')+'">'+tkL('Уникальных сайтов','Unique sites')+' · '+geoNumFmt(total)+' / '+geoNumFmt(d.limit)+'</div>'+slow;
  }
  function fwdSwitch(r){
    return '<label class="sw"><input data-fsw="'+esc(r.id)+'" type="checkbox" aria-label="'+esc(tkL('Включить правило','Enable rule')+' '+r.name)+'"'+(r.enabled?' checked':'')+'><i></i></label>';
  }
  function fwdResult(d, idx, s){
    var m=idx.match(s), r=m.win, status=r && fwdStatus(d,r);
    var h=r ? fwdName(r)+' → '+esc(fwdDns(r))+'<div class="ds'+(r.proto==='plain'?' mono sens':'')+'">'+esc(r.proto==='plain' ? fwdIps(d,r) : tkL('зашифрованный запрос','encrypted query'))+'</div>'
      : d.split && /\.(ru|su|xn--p1ai)$/.test(s) ? tkL('Российские сайты напрямую → Яндекс','Russian sites directly → Yandex')
      : tkL('Общий DNS роутера','Default router DNS')+' · '+esc(d.general);
    if(r && (d.paused || d.pending || r.state!=='ok')) h=fwdName(r);
    if(status) h+='<div class="ds wr">'+esc(status)+'</div>';
    var others=Array.from(new Set(m.hits)).filter(function(x){ return x!==r; });
    return '<div class="nm">'+h+'</div>'+(others.length ? '<div class="ds">'+tkL('Также в правилах','Also in')+' · '+others.map(fwdName).join(', ')+'</div>' : '');
  }
  var FWD_PLAIN='Без шифрования: провайдер видит имена этих сайтов и может изменить ответ.';
  var FWD_URL='/cgi-bin/dns-rules', FWD_PAGE=50;
  function openDnsFwd(snapshot){
    openModal(null, {route:'nw-fwd', deck:true});
    fwdLoad('',snapshot);
  }
  function openFwdRule(id){
    openModal(id==='new' ? trNow('Новое правило') : null, {route:'nw-rule', arg:id, deck:true});
    fwdLoad(id);
  }
  function fwdGet(path){
    return vpnRequest(function(signal){ return fetchJson(path || FWD_URL,signal); },20000);
  }
  function fwdSites(v){
    return Array.isArray(v.sites) && v.count===v.sites.length && v.sites.every(function(s){ return typeof s==='string' && riBlkDomOk(s); });
  }
  function fwdBad(d){
    function count(n){ return Number.isInteger(n) && n>=0; }
    return !d || d.ok!==true || !count(d.rev) || !count(d.limit) || !count(d.used) || !count(d.encUsed) || !count(d.encLimit)
      || !Array.isArray(d.rules) || !d.ips || !Array.isArray(d.ips.isp) || !Array.isArray(d.ips.ya)
      || !Array.isArray(d.catalog) || d.catalog.some(function(c){ return !c || !c.k || typeof c.n!=='string' || !Array.isArray(c.protos); })
      || ['busy','pending','doh','quic','split'].some(function(k){ return typeof d[k]!=='boolean'; })
      || d.rules.some(function(r){
        return !r || typeof r.id!=='string' || !/^\d+$/.test(r.id) || !r.name || typeof r.enabled!=='boolean' || typeof r.dns!=='string'
          || !Object.prototype.hasOwnProperty.call(FWD_PP,r.proto) || !/^(ok|down|starting|off|isp|capacity|conflict|strict|refused)$/.test(r.state)
          || typeof r.ip!=='string' || !fwdSites(r) || !r.count;
      });
  }
  function fwdAbsent(d){
    return d && (d.error==='module_absent' || d.err==='module_absent' || d.module_absent) && moduleScreen('mod-dns-tools','',true);
  }
  function fwdWhy(reason){
    switch(reason){
      case 'road': return tkL('адрес DNS совпадает с адресом сервера на дороге','DNS shares an address with a server using a road');
      case 'reserved': return tkL('зарезервировано роутером','reserved by the router');
      case 'own': return tkL('своё имя','custom name');
      case 'block': return tkL('блокировка','blocked');
      case 'allow': return tkL('исключение из блокировки','blocklist exception');
      default: return tkL('другое правило DNS','another DNS rule');
    }
  }
  function fwdSummary(r,issues){
    if(!issues) return '';
    var names=r.sites.filter(function(s){ return issues[s]; });
    if(!names.length) return '';
    return '<div>'+names.slice(0,3).map(function(s){
      return '<div class="ds wr"><span class="sens mono" translate="no">'+esc(idnShow(s))+'</span> — '+fwdWhy(issues[s])+'</div>';
    }).join('')+(names.length>3 ? '<div class="ds">'+tkL('и ещё '+(names.length-3),'and '+(names.length-3)+' more')+'</div>' : '')+'</div>';
  }
  function fwdStatus(d,r){
    if(d.paused && r.enabled) return tkL('На паузе','Paused');
    if(r.state==='strict') return fwdError('strict');
    if(r.state==='refused') return tkL('Не применено','Not applied');
    if(r.state==='capacity') return tkL('Достигнут лимит DNS','DNS limit reached');
    if(r.state==='conflict') return tkL('Конфликт DNS','DNS conflict');
    return r.state==='down' ? tkL('не отвечает','not responding') : r.state==='starting' ? tkL('Запускается…','Starting…') : '';
  }
  // The node owns both the timer and the answer. A tab hidden across a tick resumes on visibilitychange.
  document.addEventListener('visibilitychange',function(){
    var body=document.getElementById('modal-body');
    if(!document.hidden && body && body._fwPoll) body._fwPoll();
  });
  function fwdLoad(id,snapshot){
    if(moduleScreen('mod-dns-tools')) return;
    var body=document.getElementById('modal-body'), timer, running=false, last='';
    loading(body);
    function failed(v){
      if(!screenAlive(body) || fwdAbsent(v)) return;
      last='';
      var code=v && v.error;
      oops(body,code ? fwdError(code) : tkL('Не удалось получить правила DNS.','Could not load DNS rules.'));
      var retry=document.createElement('button'); retry.className='btn'; retry.textContent=trNow('Повторить');
      retry.onclick=function(){ if(id) openFwdRule(id); else openDnsFwd(); }; body.appendChild(retry);
      if(code==='busy') timer=setTimeout(read,3000);
    }
    function read(){
      clearTimeout(timer);
      if(running || !screenAlive(body) || body._saving || document.hidden) return;
      running=true;
      var response=snapshot ? Promise.resolve(snapshot) : fwdGet();
      snapshot=null;
      response.then(function(d){
        running=false;
        if(!screenAlive(body) || body._saving) return;
        if(fwdBad(d)){ failed(d); return; }
        // The revision covers intent only. Health, capacity and WAN DNS can change independently.
        var sig=JSON.stringify([d.rev,d.busy,d.pending,d.paused,d.general,d.ips,d.split,d.encUsed,d.limit,d.encLimit,d.warn,d.lines,d.desync,d.desyncDevice,
          d.rules.map(function(r){ return [r.state,r.conflicts]; })]);
        if(last!==sig){
          FWD_CAT=d.catalog;
          if(id && d.busy) body.innerHTML=fwdMessage(d);
          else if(id) fwdEdit(body,d,id);
          else fwdList(body,d);
          last=sig;
        }
        if(id && !d.busy && !d.pending){ body._fwPoll=null; return; }
        var soon=!d.paused && (d.busy || d.pending || d.rules.some(function(r){ return r.state==='starting'; }));
        timer=setTimeout(read,soon ? 3000 : 15000);
      },function(){ running=false; if(screenAlive(body) && !body._saving) failed(); });
    }
    body._fwResume=function(){ last=''; clearTimeout(timer); timer=setTimeout(read,15000); };
    body._fwPoll=read;
    read();
  }
  function fwdError(code){
    if(code==='road') return tkL('Этот адрес уже использует сервер с настроенной дорогой. Выберите другой DNS или снимите дорогу в настройках сервера.','A VPN server uses this address through another exit. Choose another DNS resolver or remove the road in the server settings.');
    return trNow(({
      ip:'Укажите адрес https://…, tls://… или общедоступный IPv4.',
      enc:'Отдельные шифрованные DNS заняты. Выберите DNS, который уже используется, или выключите правило с другим.',
      doh:'Нужен компонент «Шифрованный DNS».',
      isp:'Провайдер не сообщил адрес DNS. Выберите другой резолвер.',
      stale:'Правила изменились. Откройте список заново и проверьте изменения.',
      limit:'Слишком много сайтов. Сократите список.',
      invalid:'Укажите название правила и добавьте хотя бы один сайт.',
      apply:'Не удалось применить правило. Прежние настройки сохранены. Попробуйте ещё раз.',
      busy:'Роутер занят. Повторите через несколько секунд.',
      strict:'Нельзя включить правила DNS, пока в dnsmasq действует strict-order.',
      port:'Порт DNS занят. Выберите другой DNS.',
      token:'Не удалось подтвердить сеанс. Обновите страницу.',
      conflict:'Сайт или его поддомен занят другим правилом DNS, заблокирован или зарезервирован.',
      source:'Не удалось получить сайты из списка. Проверьте источник на роутере.',
      storage:'Не удалось прочитать или сохранить правила DNS.',
      file:'Не удалось прочитать файл. Выберите текстовый файл.'
    })[code] || 'Не удалось подтвердить изменения. Проверьте список правил.');
  }
  function fwdMessage(d){
    var msg=d.busy ? fwdError('busy') : d.paused ? tkL('Правила DNS на паузе до активации Enodia.','DNS rules are paused until Enodia is reactivated.')
      : d.pending ? tkL('Правила сохранены, но ещё не применены. Обычно это занимает до 2 минут, после перезагрузки — до 4 минут.',
        'Rules saved, awaiting application. This usually takes up to 2 minutes, or up to 4 minutes after a reboot.') : '';
    return '<div id="fw-msg" role="status">'+(msg ? noteBox(esc(msg),'warn') : '')+'</div>';
  }
  function fwdConfirmed(d,next,r,action){
    if(fwdBad(next) || next.busy || next.rev===d.rev) return false;
    var oldIds=new Set(d.rules.map(function(x){ return x.id; }));
    function same(x){
      return ['name','enabled','dns','proto','ip'].every(function(k){ return x[k]===r[k]; })
        && x.count===r.sites.length && x.sites.join('\n')===r.sites.join('\n');
    }
    if(action==='add') return next.rules.some(function(x){ return !oldIds.has(x.id) && same(x); });
    var found=next.rules.find(function(x){ return x.id===r.id; });
    return action==='del' ? !found : !!found && same(found);
  }
  function fwdWrite(body,d,r,action,done,mark){
    if(body._saving || d.busy || d.stale || !screenAlive(body)) return;
    var bar=body.querySelector('#fw-msg'), deck=body.querySelector('.vwrap');
    body._saving=true; deck.inert=true;
    bar.innerHTML=noteBox('<span class="dot"></span> <b>Применяем правила DNS…</b> <span>Проверяем настройки и ждём ответа роутера.</span>','info');
    bar.scrollIntoView({block:'nearest'});
    function fail(code,issues){
      if(!screenAlive(body)) return;
      body._saving=false; deck.inert=false;
      if(fwdAbsent({error:code})) return;
      if(body._fwPoll) body._fwResume();
      if(code==='stale'){
        Array.prototype.forEach.call(body.querySelectorAll('#fw-save,#fw-del,[data-fsw]'),function(el){ el.disabled=true; });
        d.stale=true;
      }
      var msg=fwdError(code);
      if(code==='enc') msg+=' '+fwdEnc(d.rules).map(function(x){ return x.n; }).join(', ');
      var info=code==='conflict' ? fwdSummary(r,issues) : '';
      if(mark && (info || code==='strict')) mark(info ? issues : {});
      bar.innerHTML=noteBox((info ? tkL('Не удалось применить правило','Could not apply the rule') : esc(msg))+info,'warn');
      var b=document.createElement('button'); b.className='btn sm'; b.textContent=trNow('К списку правил');
      b.onclick=function(){ openDnsFwd(); }; bar.firstChild.appendChild(b);
    }
    function saved(snapshot){
      if(!screenAlive(body)) return;
      if(done) done();
      openDnsFwd(snapshot); loadTech(true);
    }
    // A dropped connection or an unreadable acknowledgement is ambiguous. Never replay a mutation.
    function lost(){
      if(!screenAlive(body)) return;
      fwdGet().then(function(next){
        if(fwdConfirmed(d,next,r,action)) saved(next);
        else fail(next && next.busy?'busy':'');
      },function(){ fail(); });
    }
    var data={action:action, rev:d.rev};
    if(r.id) data.id=r.id;
    if(action==='edit' || action==='add') Object.assign(data,{name:r.name, dns:r.dns, proto:r.proto, ip:r.ip,
      enabled:r.enabled?1:0, sites:r.sites.join('\n')});
    var form;
    try { form=Object.keys(data).map(function(k){ return k+'='+encodeURIComponent(data[k]); }).join('&'); }
    catch(e){ fail('invalid'); return; }
    if(form.length>512*1024){ fail('limit'); return; }
    vpnRequest(function(signal,deadline){
      return tokPost(FWD_URL,function(tok){ return form+'&token='+encodeURIComponent(tok); },signal,deadline);
    },45000).then(function(v){
      if(v && v.ok===true && Number.isInteger(v.rev) && v.rev!==d.rev) saved();
      else if(v && v.ok===false && (v.error || v.err)) fail(v.error || v.err,v.conflicts);
      else lost();
    },lost);
  }
  function fwdPager(n,page,attr){
    if(n<=FWD_PAGE) return '';
    var start=page*FWD_PAGE;
    return '<div class="acts"><button type="button" class="btn sm" aria-label="Предыдущая страница" '+attr+'="-1"'+(!page?' disabled':'')+'>←</button><span class="tiny">'
      +(start+1)+'–'+Math.min(start+FWD_PAGE,n)+' / '+n+'</span><button type="button" class="btn sm" aria-label="Следующая страница" '+attr+'="1"'+(start+FWD_PAGE>=n?' disabled':'')+'>→</button></div>';
  }
  var FWD_PRIORITY_NOTE='<div class="cline">Сначала действует самое точное имя сайта. При совпадении имён — первое включённое правило в списке.</div>';
  var FWD_PRIORITY='<div class="wt">Если подходят несколько правил</div>'+FWD_PRIORITY_NOTE;
  function fwdList(body,d,page,over){
    page=page||0; over=over||0;
    var idx=fwdIndex(d), empty=!d.rules.length;
    var h=fwdMessage(d)+'<div class="vwrap fw"><div class="card wfull">'
      +'<div class="ct"><span>Правила DNS</span> <span class="sub dotb">'+d.rules.length+'</span><span class="sp"></span>'
      +'<form id="fw-check" class="fw-lookup-bar"><label for="fw-lookup-site">Какой DNS ответит за этот сайт?</label>'
      +'<input id="fw-lookup-site" class="inp sens" type="search" aria-label="Сайт для проверки" placeholder="video.ivi.ru" data-nwd="fw-check" value="'+esc(nwDraftGet('fw-check',''))+'"><button class="btn sm">Проверить</button></form>'
      +'<button class="btn sm pri" data-cact="fwd:new">＋ Добавить правило</button>'
      +qHelp('<p>Сайт и все его поддомены. Маршрут через VPN не меняется.</p><p>Проверка по правилам роутера. Запрос на сайт не отправляется.</p>'
        +'<p>Каждый отдельный шифрованный DNS — ещё одна небольшая программа в памяти роутера. Правила с одним DNS делят её.</p>')+'</div>'
      +'<div id="fw-answer" class="lrow" aria-live="polite"></div>';
    if(d.rules.some(function(r){ return r.state==='refused'; })) h+=noteBox(tkL('Роутер не применил изменения DNS. Чтобы повторить попытку, отредактируйте правило или перезагрузите роутер.','The router could not apply the DNS changes. Edit the rule or reboot the router to try again.'),'warn');
    if(d.rules.some(function(r){ return r.state==='capacity'; })) h+=noteBox(tkL('Для этих сайтов запросы остановлены. Выберите уже используемый DNS или отключите другое правило.','Queries for affected sites are paused. Choose a DNS already in use or disable another rule.'),'warn');
    var reasons=new Set();
    d.rules.forEach(function(r){
      if(r.state!=='conflict') return;
      if(!r.conflicts) reasons.add('rule');
      else Object.keys(r.conflicts).forEach(function(s){ reasons.add(r.conflicts[s]); });
    });
    if(reasons.delete('road')) h+=noteBox(tkL('Дорога к серверу остаётся включённой. Запросы DNS для отмеченных сайтов приостановлены и возобновятся автоматически, когда адреса перестанут совпадать.','The server road stays active. DNS queries for the marked sites are paused and will resume automatically when the addresses no longer match.'),'warn');
    if(reasons.size) h+=noteBox(tkL('При применении правил роутер блокирует конфликтующие имена локально. Проверьте блокировки, исключения и локальные адреса сайта и его поддоменов.','When applying rules, the router blocks conflicting names locally. Check blocks, exceptions and local addresses for the site and its subdomains.'),'warn');
    if(d.encLimit===1) h+=noteBox(fwdSmall());
    if(d.desync==='plain:53') h+=noteBox(tkL('Для десинка сохраняются общие настройки DNS. Провайдер может сам ответить на незашифрованный запрос через порт 53.','Desync uses the current DNS settings. Your provider may answer unencrypted queries on port 53 itself.'),'warn');
    if(d.desync==='limit') h+=noteBox(tkL('Список для десинка слишком большой. Для этих сайтов сохранены общие настройки DNS.','The desync list is too large. These sites keep the default DNS settings.'),'warn');
    if(d.desync==='down') h+=noteBox(tkL('Шифрованный DNS не отвечает напрямую. Для сайтов с десинком роутер временно использует общий DNS.','Encrypted DNS is unreachable directly. Desync sites temporarily use household DNS.'),'warn');
    if(d.desync==='direct') h+=noteBox(tkL('Для сайтов с десинком роутер запрашивает адреса напрямую у выбранного шифрованного DNS. Ваши правила DNS имеют приоритет.','For desync sites, the router queries your chosen encrypted DNS service directly. Your DNS rules take priority.'));
    if(d.desyncDevice) h+=noteBox(tkL('Правило десинка по устройству меняет маршрут трафика. DNS роутера общий для всех устройств.','A device desync rule changes its traffic route. All devices share the router’s DNS settings.'));
    if(empty){
      if(!d.desync) h+='<div class="nm">Пока все сайты используют обычные настройки DNS.</div>';
      h+='<div class="cline">Соберите сайты в одно правило и выберите для них DNS. Можно вставить список, взять геокатегорию, группу правил или файл.</div>';
    }
    d.rules.slice(page*FWD_PAGE,(page+1)*FWD_PAGE).forEach(function(r){
      var on=fwdActive(d,r), paused=r.enabled && !on && !d.paused, status=fwdStatus(d,r);
      h+='<div class="fw-line">'+lrowGo('fwd:'+r.id,'Открыть правило')+'<span class="dot'+(on && !status && !d.pending?'':' off')+'"></span><div class="grow">'
        +'<div class="nm">'+fwdName(r)+' <span class="badge">'+fwdCount(r.sites.length)+'</span></div>'
        +(fwdSummary(r,r.conflicts) || '<div class="ds sens">'+esc(r.sites.slice(0,3).map(idnShow).join(' · '))+(r.sites.length>3?' …':'')+'</div>')+'</div>'
        +'<div class="fw-dns"><span class="chip'+(status || paused?' wr':on && !d.pending?' acc':'')+'">'+(paused?tkL('На паузе','Paused'):esc(fwdDns(r)))+'</span>'
        +'<div class="ds">'+(status || (paused?tkL('Нет DNS провайдера','No provider DNS'):!on?tkL('Выключено','Off'):r.proto==='plain'?tkL('без шифрования','unencrypted'):''))+'</div>'
        +(!d.paused && r.state==='down'?'<div class="ds wr">Выбрать другой DNS</div>':'')+'</div>'+CHEV+'</div>'+fwdSwitch(r)+'</div>';
    });
    h+=fwdPager(d.rules.length,page,'data-frules');
    var enc=fwdEnc(d.rules);
    h+='</div>';
    if(!empty){
      h+='<div class="card eq fw-overlaps"><div class="wt">Если подходят несколько правил <span class="chip">'+idx.overlaps.length+'</span></div>'
        +FWD_PRIORITY_NOTE+'<div class="fw-scroll">'+idx.overlaps.slice(over*FWD_PAGE,(over+1)*FWD_PAGE).map(function(s){
        return '<div class="lrow"><div class="grow"><div class="ds mono sens">'+esc(idnShow(s))+'</div>'+fwdResult(d,idx,s)+'</div></div>';
      }).join('')+'</div>'+fwdPager(idx.overlaps.length,over,'data-fover')+(idx.overlaps.length?'':'<div class="cline">Совпадений нет.</div>')+'</div>';
    }
    h+='<div class="card eq"><div class="wt">Устройства</div><div class="cline">Правила действуют, если устройство спрашивает DNS у роутера.</div>'
      +'<div class="acts"><button class="btn sm" id="fw-lan">Проверить устройства</button></div></div>'
      +'<div class="card eq fill2"><div class="wt">Память роутера</div>'
      +(empty?'':'<div class="fw-mem"><div class="nm">'+esc(fwdEncLine(d,d.encUsed))+'</div>'
        +(enc.length?'<div class="cline"><span class="sens" translate="no">'+esc(enc.map(function(x){ return x.n; }).join(', '))+'</span>.</div>':'')+'</div>')
      +fwdCap(d,d.used,d.lines)+'</div></div>';
    body.innerHTML=h; wireCacts(body); nwDraftWire(body);
    body.onclick=function(e){
      var a=e.target.dataset;
      if(a.frules || a.fover) fwdList(body,d,page+Number(a.frules||0),over+Number(a.fover||0));
    };
    if(d.busy) Array.prototype.forEach.call(body.querySelectorAll('[data-fsw]'),function(el){ el.disabled=true; });
    body.querySelector('#fw-lan').onclick=function(){ openDns(true); };
    var form=body.querySelector('#fw-check'), answer=body.querySelector('#fw-answer');
    function check(submit){
      var input=form.querySelector('input'), raw=input.value.trim(), s=fwdHost(raw), valid=s && !/\s/.test(raw);
      if(valid && submit){
        var shown=idnEdit(s, fwdHost);
        if(shown!==s) nwDraftSet('fw-check',input.value=shown);
      }
      answer.innerHTML=valid ? '<div class="grow">'+fwdResult(d,idx,s)+'</div>' : '<div class="cline wr">Введите имя одного сайта.</div>';
    }
    form.onsubmit=function(e){ e.preventDefault(); check(true); };
    form.oninput=function(){ answer.innerHTML=''; };
    if(form.querySelector('input').value) check();
    body.onchange=function(e){
      if(!e.target.hasAttribute('data-fsw')) return;
      var r=d.rules.find(function(x){ return x.id===e.target.dataset.fsw; });
      e.target.checked=r.enabled;
      fwdWrite(body,d,Object.assign({},r,{enabled:!r.enabled}),r.enabled?'off':'on');
    };
  }
  function fwdEdit(body,d,id){
    var old=d.rules.find(function(x){ return x.id===id; });
    if(!old && id!=='new' && !nwDraftGet('fw-'+id,null)){ openDnsFwd(d); return; }
    var key='fw-'+id, state=nwDraftGet(key,null);
    if(!state){
      state={rev:d.rev, tab:'text', raw:'', sources:[], rule:old ? Object.assign({},old,{sites:old.sites.slice()}) : {id:'',name:'',enabled:true,dns:'ya',proto:pickProto('ya'),ip:'',sites:[]}};
      nwDraftSet(key,state);
    }
    var r=state.rule, idx, page=0, size=FWD_PAGE, query='', reading=false, requests={}, sources={};
    var issues=(old && old.conflicts) || {};
    var tabs=[['text','Список'],['geo','Геокатегории'],['groups','Группы'],['file','Файл']];
    function el(name){ return body.querySelector('#fw-'+name); }
    function clear(){ nwDraftDrop([key]); }
    function warn(code){ el('msg').innerHTML=noteBox(esc(fwdError(code)),'warn'); el('msg').scrollIntoView({block:'nearest'}); }
    function protos(k){
      if(k==='isp') return ['plain'];
      if(k==='ya') return ['dot','plain'];
      var row=dohCatRow(d.catalog,k);
      return row ? row.protos.filter(function(p){
        return Object.prototype.hasOwnProperty.call(FWD_PP,p) && (d.quic || (p!=='doq' && p!=='doh3'));
      }) : [];
    }
    function pickProto(k){
      var ways=protos(k), live=d.rules.find(function(x){
        return x!==old && x.enabled && x.dns===k && x.proto!=='plain' && ways.indexOf(x.proto)>=0;
      });
      if(!d.doh && ways.indexOf('plain')>=0) return 'plain';
      if(live) return live.proto;
      return ways.find(function(p){ return p!=='plain'; }) || 'plain';
    }
    function who(){
      var sub={ya:'Россия', cloudflare:'США', google:'США', quad9:'Швейцария', isp:'только обычный', own:'адрес или ссылка'};
      var tiles=FWD_TOP.filter(function(k){ return protos(k).length; }).concat(['isp','own']).map(function(k){
        return optTile('data-fdns', k, k===r.dns, '', esc(fwdRes(k)), sub[k]);
      }).join('');
      var rest=d.catalog.filter(function(c){ return FWD_TOP.indexOf(c.k)<0 && protos(c.k).length; });
      var inRest=rest.some(function(c){ return c.k===r.dns; });
      return '<div class="opt c3 fw-tiles">'+tiles+'</div>'
        +'<select class="inp fw-more'+(inRest?' on':'')+'" id="fw-more" aria-label="Другие резолверы"><option value="">'+tkL('Другие резолверы…','More resolvers…')+'</option>'
        +rest.map(function(c){ return '<option value="'+esc(c.k)+'"'+(c.k===r.dns?' selected':'')+'>'+esc(dohCatLabel(d.catalog,c.k))+'</option>'; }).join('')+'</select>';
    }
    function how(){
      if(r.dns==='own'){
        return '<input class="inp mono sens" aria-label="Адрес DNS" id="fw-ip" spellcheck="false" autocapitalize="off" placeholder="https://dns.example.com/dns-query" value="'+esc(r.ip)+'">'
          +'<div class="cline">Ссылка https:// или tls:// — запросы шифруются. Адрес из цифр (9.9.9.9) — обычный DNS.</div>'
          +'<div class="cline"><b id="fw-encryption"></b></div>';
      }
      if(r.dns==='isp') return '<div class="opt c2 fw-tiles">'+optTile('data-fproto','plain',true,'','Обычный DNS','провайдер умеет только так')+'</div>';
      var na=!d.doh, ways=protos(r.dns), list=['doh','dot','odoh','plain'].filter(function(p){ return ways.indexOf(p)>=0; });
      var tp={doh:'doh', doh3:'doh', dot:'dot', doq:'dot', odoh:'odoh'}[r.proto]||'plain';
      if(na && list.length===1 && list[0]==='plain') list=['doh','dot'].concat(r.dns==='cloudflare'?['odoh']:[],list);
      var words={doh:'поверх HTTPS', dot:'поверх TLS', odoh:'через посредника', plain:'без шифрования'};
      var quic=(tp==='doh' || tp==='dot') && ways.indexOf(tp==='dot'?'doq':'doh3')>=0, col=list.indexOf(tp)+1, seg='';
      if(quic){
        var qp=tp==='dot'?'doq':'doh3';
        seg='<div class="segbar sm fw-quic" style="grid-column:'+col+'">'+[[tp, tp==='dot'?'TLS':'HTTP/2'],[qp, tp==='dot'?'QUIC':'HTTP/3']].map(function(q){
          return '<div class="seg'+(r.proto===q[0]?' on':'')+'" role="button" tabindex="0" data-fq="'+q[0]+'" title="'+FWD_PP[q[0]]+'">'+q[1]+'</div>';
        }).join('')+'</div>';
      }
      var cols=list.length===4?2:list.length;
      var tiles=list.map(function(p){
        var no=na && p!=='plain';
        return optTile('data-fproto', p, p===tp, '', p==='plain'?'Обычный':FWD_PP[p], no ? 'нужен компонент' : words[p], no);
      });
      // The switch is a grid item of its own, in the row right under the two QUIC-capable tiles.
      if(seg) tiles.splice(2, 0, seg);
      var h='<div class="opt fw-tiles fw-ways c'+cols+(seg?' has-q':'')+'">'+tiles.join('')+'</div>';
      if(na) h+='<div class="cline wr"><span>Шифрованный DNS требует компонента.</span> <button type="button" class="ilink" data-cact="rr-pkg">Открыть «Компоненты»</button></div>';
      return h;
    }
    var others=fwdEnc(d.rules.filter(function(x){ return x!==old; }));
    function extraCount(){
      var extra=r.enabled && r.proto!=='plain' && !others.some(function(x){ return x.k===fwdKey(r); });
      return others.length+(extra?1:0);
    }
    // What the choice costs: the line under it, the warning when the router has no room for one more.
    function cost(){
      if(r.proto==='plain') return noteBox(FWD_PLAIN,'warn');
      var n=extraCount();
      if(n>d.encLimit){
        return noteBox((d.encLimit===1?fwdSmall()+' ':'')+tkL('Лимит исчерпан. Сейчас в правилах · ','Limit reached. In use · ')+'<span class="sens" translate="no">'+esc(others.map(function(x){ return x.n; }).join(', '))+'</span>. '
          +tkL('Выберите уже используемый DNS или отключите другое правило.','Choose a DNS already in use or disable another rule.'),'warn');
      }
      return '<div class="cline">'+esc(fwdEncLine(d,n))+(d.encLimit===1?'<br>'+fwdSmall():'')+'</div>';
    }
    function full(){ return r.enabled && r.proto!=='plain' && extraCount()>d.encLimit; }
    body.innerHTML=fwdMessage(d)+'<div class="vwrap c3 fw fw-edit">'
      +'<div class="card eq"><div class="whead"><div class="wt">Название правила</div>'+fwdSwitch(r)+'</div>'
      +'<input class="inp sens" id="fw-name" aria-label="Название правила" maxlength="64" placeholder="Например, покупки" value="'+esc(r.name)+'">'
      +'<div class="wt" style="margin-top:14px">Кто ответит</div><div id="fw-dns"></div>'
      +'<div class="wt" style="margin-top:14px">Как спрашивать</div><div id="fw-how"></div>'
      +'<div id="fw-reason" class="cline wr"></div><div id="fw-cost"></div>'
      +'<div class="cline">Правило действует и для поддоменов. Путь через VPN не меняется.</div><div id="fw-cap"></div></div>'
      +'<div class="card eq fw-src-card"><div class="wt">Добавить сайты</div><div class="segbar sm" id="fw-tabs">'
      +tabs.map(function(t){ return '<div class="seg'+(state.tab===t[0]?' on':'')+'" data-fsrc="'+t[0]+'">'+t[1]+'</div>'; }).join('')
      +'</div><div id="fw-source"></div><div id="fw-report" aria-live="polite"></div><div id="fw-origins"></div></div>'
      +'<div class="card eq fw-site-card"><div class="whead"><div class="wt">Сайты в правиле</div><span class="chip acc" id="fw-count"></span></div>'
      +'<div id="fw-issues"></div>'
      +'<input type="search" class="inp" id="fw-search" aria-label="Поиск по сайтам" placeholder="Поиск по сайтам">'
      +'<div id="fw-sites"></div><div class="acts"><button class="btn pri" id="fw-save">'+(old?'Сохранить':'Добавить правило')+'</button><button class="btn gh" id="fw-cancel">Отмена</button>'
      +(old?'<span class="grow"></span><button class="btn bad" id="fw-del">Удалить правило</button>':'')+'</div></div></div>';
    function destination(){
      el('dns').innerHTML=who(); el('how').innerHTML=how(); el('cost').innerHTML=cost();
      wireCacts(el('how'));
      var ip=el('ip');
      if(ip){
        ip.oninput=function(){
          var wasPlain=r.proto==='plain';
          r.ip=this.value.trim();
          var o=fwdOwn(r.ip);
          r.proto=o ? o.proto : 'doh';
          el('encryption').textContent=!o ? '' : o.proto==='plain' ? tkL('Обычный DNS','Ordinary DNS') : tkL('Шифрование: ','Encryption: ')+FWD_PP[o.proto];
          el('cost').innerHTML=o ? cost() : '';
          if(wasPlain!==(r.proto==='plain')) refresh(); else saveState();
        };
        ip.oninput();
      }
      el('reason').textContent=!r.enabled ? tkL('Правило выключено. Список сайтов сохранится.','Rule off. The site list will be saved.') :
        r.dns==='isp' && !d.ips.isp.length ? fwdError('isp') : old && r.dns===old.dns && r.proto===old.proto && r.ip===old.ip ? fwdStatus(d,old) : '';
    }
    function saveState(){
      var locked=d.busy || d.stale || state.rev!==d.rev || reading;
      el('save').disabled=locked || fwdOver(d,idx) || full();
      if(old) el('del').disabled=locked;
      el('tabs').inert=reading;
    }
    function paintList(){
      var sites=query ? r.sites.filter(function(s){ return s.indexOf(query)>=0 || idnShow(s).indexOf(query)>=0; }) : r.sites;
      page=Math.max(0,Math.min(page,Math.ceil(sites.length/size)-1));
      var start=page*size;
      el('count').textContent=String(r.sites.length);
      var count=r.sites.filter(function(s){ return issues[s] && issues[s]!=='road'; }).length;
      el('issues').innerHTML=count ? '<button class="btn sm" id="fw-clean">'+tkL('Убрать конфликты','Remove conflicts')+' · '+count+'</button>' : '';
      if(count) el('clean').onclick=function(){
        r.sites=r.sites.filter(function(s){ return !issues[s] || issues[s]==='road'; });
        query=el('search').value=''; page=0;
        if(!d.pending && !d.stale && state.rev===d.rev) el('msg').innerHTML='';
        refresh(); if(el('picks')) el('find').oninput();
      };
      el('sites').innerHTML=sites.slice(start,start+size).map(function(s){
        var m=idx.match(s), conflict=m.hits.some(function(x){ return x!==r; }), name=idnShow(s);
        return '<div class="lrow"><div class="grow"><div class="nm mono sens">'+esc(name)+'</div>'
          +(issues[s] ? '<div class="ds wr">'+fwdWhy(issues[s])+'</div>' : '')
          +(conflict ? '<div class="ds wr">'+tkL('Совпадение','Overlap')+' · '+(m.win ? tkL('действует правило «','winner “')+fwdName(m.win)+tkL('»','”') : tkL('нет активных правил','no active rules'))+'</div>' : '')
          +'</div><button class="btn gh sm" data-fremove="'+esc(s)+'" aria-label="'+esc(tkL('Убрать ','Remove ')+name)+'">Убрать</button></div>';
      }).join('')+(sites.length?'':'<div class="lempty">'+(query?'Сайт не найден.':'Здесь появятся сайты из всех выбранных списков.')+'</div>')
        +(sites.length<3?'<div style="margin-top:16px">'+FWD_PRIORITY+'</div>':'')
        +fwdPager(sites.length,page,'data-fpage');
    }
    function refresh(){
      idx=fwdIndex(d,r);
      el('origins').innerHTML=state.sources.length?'<div class="wt">Источники сайтов</div>'+state.sources.map(function(x){
        return '<span class="chip sens" translate="no">'+esc(x)+'</span>';
      }).join(' '):'';
      el('cap').innerHTML=fwdCap(d,idx.total,idx.lines)+(fwdOver(d,idx)?'<div class="cline wr">'+esc(fwdError('limit'))+'</div>':'');
      saveState();
      paintList();
    }
    function receipt(){
      var b=state.last;
      if(!b){ el('report').innerHTML=''; return; }
      el('report').innerHTML='<div class="cline sens">'+esc(b.source)+'</div>'+['added','dup','bad'].map(function(k,i){
        var list=b[k], title=[tkL('Принято','Accepted'),tkL('Повторы','Duplicates'),tkL('Не сайты','Not sites')][i]+' · '+list.length;
        return !list.length ? '<div class="cline">'+title+'</div>' : '<details'+(i && list.length<6?' open':'')+'><summary>'+title+'</summary><div class="ds mono sens fw-scroll">'+esc(list.map(idnShow).join(' · '))+'</div></details>';
      }).join('')+(b.added.length?'<button class="btn gh sm" id="fw-undo">Отменить добавление</button>':'');
      if(el('undo')) el('undo').onclick=function(){
        var undo=new Set(b.added); r.sites=r.sites.filter(function(s){ return !undo.has(s); }); state.sources.pop(); state.last=null; receipt(); refresh(); source();
      };
    }
    function take(raw,label){
      state.last=fwdBatch(raw,r.sites); state.last.source=label;
      if(state.last.added.length) state.sources.push(label+' +'+state.last.added.length);
      r.sites=r.sites.concat(state.last.added);
      page=0; query=''; el('search').value='';
      if(!d.pending && !d.stale && state.rev===d.rev) el('msg').innerHTML='';
      receipt(); refresh();
    }
    function source(){
      var box=el('source'), geo=state.tab==='geo';
      if(state.tab==='text'){
        box.innerHTML='<textarea class="inp mono sens" rows="4" spellcheck="false" id="fw-text" aria-label="Список сайтов" placeholder="'+(state.last?'':'avito.ru, *.ozon.ru&#10;https://market.yandex.ru/')+'">'+esc(state.raw)+'</textarea>'
          +'<div class="cline">Вставьте сайты или ссылки через пробел, запятую или с новой строки. Строки с # и // пропускаются.</div>'
          +'<div class="acts"><button class="btn" id="fw-add">Добавить из списка</button></div>';
        el('text').oninput=function(){ state.raw=this.value; };
        el('add').onclick=function(){ take(state.raw,tkL('Вставленный список','Pasted list')); state.raw=el('text').value=el('text').placeholder=''; };
      } else if(state.tab==='file'){
        box.innerHTML='<div class="dz">'+DZ_ICON+'<div>Перетащите файл со списком<div class="dz-hint">или нажмите, чтобы выбрать</div></div><input type="file" accept=".txt,.csv,text/plain,text/csv"></div>'
          +'<div class="cline">'+tkL('Текстовый файл или CSV. Можно смешивать ссылки и имена сайтов. Повторы пропускаются.','Text or CSV. Mix links and site names. Duplicates are skipped.')+'</div>';
        wireDz(box.firstChild,function(files){
          if(reading || !files.length) return;
          var file=files[0], reader=new window.FileReader();
          reading=true; saveState();
          reader.onload=function(){
            reading=false;
            if(screenAlive(body)){ take(reader.result,file.name); if(state.tab!=='file') source(); }
          };
          reader.onerror=function(){ reading=false; if(screenAlive(body)){ refresh(); warn('file'); } };
          reader.readAsText(file);
        });
      } else {
        var tab=state.tab;
        if(!sources[tab]){
          loading(box);
          if(requests[tab]) return;
          requests[tab]=fwdGet('/cgi-bin/data?section='+tab);
          requests[tab].then(function(v){
            var rows=v && (geo?v.items:v.groups);
            if(!Array.isArray(rows) || v.error || v.module_absent) throw new Error('source');
            sources[tab]=geo ? rows.filter(function(it){ return it.kind==='domain' && it.key && it.label; })
              : rows.filter(function(g){ return !g.src && Array.isArray(g.members); }).map(function(g){
                return {label:g.name,key:g.id,sites:g.members.filter(riBlkDomOk)};
              });
            if(screenAlive(body) && state.tab===tab) source();
          }).catch(function(){
            requests[tab]=null;
            if(screenAlive(body) && state.tab===tab) oops(box,fwdError('source'));
          });
          return;
        }
        var items=sources[tab], p=0, ph=geo ? 'Поиск по каталогу' : 'Поиск по группам';
        box.innerHTML='<input class="inp geo-search" id="fw-find" type="search" spellcheck="false" autocomplete="off" aria-label="'+ph+'" placeholder="'+ph+'">'
          +'<div class="cline">Копируются только сайты. Изменения в исходном списке не повлияют на правило.</div><div class="geo-list fw-scroll" id="fw-picks"></div>';
        function picks(){
          var q=geoQNorm(el('find').value), have=new Set(r.sites), shown=items.filter(function(it){ return geoQMatch(it,q); });
          el('picks').innerHTML=shown.slice(p*FWD_PAGE,(p+1)*FWD_PAGE).map(function(it,i){
            var full=it.sites && it.sites.every(function(s){ return have.has(s); });
            var n=it.sites ? it.sites.length : it.count;
            return '<div class="geo-i"><div class="lrow"><div class="grow"><div class="nm"><span class="sens mono" translate="no">'+esc(it.label)+'</span>'+rpBadge('domain')+'</div>'
              +'<div class="ds">'+[geo?esc(trNow(geoSrcL(it))):'', n>0?fwdCount(n):''].filter(function(v){ return v; }).join(' · ')+'</div></div>'
              +'<button class="btn sm" data-fpick="'+i+'"'+(full || reading?' disabled':'')+'>'+(full?'Добавлено':'Добавить')+'</button></div></div>';
          }).join('')+fwdPager(shown.length,p,'data-fpickpage') || '<div class="lempty">Ничего не найдено</div>';
          el('picks').onclick=function(e){
            if(e.target.dataset.fpickpage){ p+=Number(e.target.dataset.fpickpage); picks(); el('picks').scrollTop=0; return; }
            var i=e.target.dataset.fpick;
            if(i==null || reading) return;
            var it=shown[p*FWD_PAGE+Number(i)];
            if(!geo){ take(it.sites.join('\n'),it.label); picks(); return; }
            reading=true; saveState(); picks();
            el('report').textContent=tkL('Загрузка…','Loading…');
            fwdGet(FWD_URL+'?geo='+encodeURIComponent(it.key)).then(function(v){
              if(!v || !v.ok || !fwdSites(v) || !v.count) throw new Error(v && v.error || 'source');
              if(!screenAlive(body)) return;
              reading=false; it.sites=v.sites;
              take(v.sites.join('\n'),it.label);
              if(state.tab===tab) picks();
            }).catch(function(err){
              if(!screenAlive(body)) return;
              reading=false; saveState(); receipt(); warn(err.message==='limit'?'limit':'source');
              if(state.tab===tab) picks();
            });
          };
        }
        el('find').oninput=function(){ p=0; picks(); };
        picks();
      }
    }
    wireSeg('fw-tabs','data-fsrc',function(tab){ if(!reading){ state.tab=tab; source(); } });
    el('name').oninput=function(){ r.name=this.value; paintList(); };
    function choose(k){
      r.dns=k; r.ip=k==='own' ? r.ip : '';
      if(k==='own'){ var o=fwdOwn(r.ip); r.proto=o?o.proto:'doh'; } else r.proto=pickProto(k);
      destination(); refresh();
      var on=el('dns').querySelector('.o.on'); if(on) on.focus();
    }
    el('dns').onclick=function(e){
      var tile=e.target.closest('[data-fdns]'); if(tile) choose(tile.dataset.fdns);
    };
    el('dns').onchange=function(e){ if(e.target.id==='fw-more' && e.target.value) choose(e.target.value); };
    el('how').onclick=function(e){
      var t=e.target.closest('[data-fproto]'), q=e.target.closest('[data-fq]');
      if(t){
        if(t.classList.contains('na')){ openPackages(); return; }
        r.proto=t.dataset.fproto;
      } else if(q) r.proto=q.dataset.fq;
      else return;
      destination(); refresh();
    };
    el('dns').onkeydown=el('how').onkeydown=function(e){ if((e.key==='Enter'||e.key===' ') && e.target.getAttribute('role')==='button'){ e.preventDefault(); e.target.click(); } };
    body.querySelector('[data-fsw]').onchange=function(){ r.enabled=this.checked; destination(); refresh(); };
    el('search').oninput=function(){ query=this.value.trim().toLowerCase(); page=0; paintList(); };
    el('sites').onclick=function(e){
      var s=e.target.dataset.fremove, n=e.target.dataset.fpage;
      if(s){ r.sites=r.sites.filter(function(v){ return v!==s; }); refresh(); if(el('picks')) el('find').oninput(); }
      if(n){ page+=Number(n); paintList(); el('sites').scrollTop=0; }
    };
    el('cancel').onclick=function(){ clear(); navUp(); };
    if(old) el('del').onclick=function(){
      if(askConfirm(tkL('Удалить правило «','Delete rule “')+old.name+tkL('» вместе со списком сайтов?','” and its sites?'))) fwdWrite(body,d,old,'del',clear);
    };
    el('save').onclick=function(){
      if(d.stale || state.rev!==d.rev){ warn('stale'); return; }
      if(state.raw.trim()){
        state.tab='text'; el('tabs').querySelector('[data-fsrc="text"]').click();
        el('text').focus(); showToast(tkL('Сначала добавьте сайты из списка.','Add the pasted sites first.'),false); return;
      }
      if(!r.name.trim() || !r.sites.length){ warn('invalid'); return; }
      if(r.dns!=='own' && protos(r.dns).indexOf(r.proto)<0){ warn('doh'); return; }
      if(r.dns==='own' && !fwdOwn(r.ip)){ warn('ip'); return; }
      if(full()){ warn('enc'); return; }
      if(r.proto!=='plain' && !d.doh){ warn('doh'); return; }
      if(r.dns==='isp' && r.enabled && !d.ips.isp.length){ warn('isp'); return; }
      fwdWrite(body,d,Object.assign({},r,{name:r.name.trim(),ip:r.dns==='own'?r.ip:''}),old?'edit':'add',clear,function(found){
        issues=found; paintList();
      });
    };
    refresh(); destination(); saveState(); source(); receipt();
    if(state.rev!==d.rev){
      warn('stale'); el('save').disabled=true;
      if(old) el('del').disabled=true;
    }
  }
  return {openDnsFwd:openDnsFwd, openFwdRule:openFwdRule};
}};
