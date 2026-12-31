/* ui-home.js — screens «Доступ домой» (`cn-home`) and its device (`cn-peer/<id>`). Owned by mod-home-vpn.
   Loaded by uiLoad() of panel.js; the bridge `E`, `code` and the rule about live values — see the header of ui-tasks.js.
   The config block with its QR code (`vsConfHtml`) stays in panel.js: the server and WARP screens draw it too. */
document.currentScript.ui={code:'100243', open:function(E){
  var askPrompt=E.askPrompt, b64toUtf8=E.b64toUtf8, CHEV=E.CHEV, copyToClip=E.copyToClip, downloadText=E.downloadText, esc=E.esc,
      fetchJson=E.fetchJson, focusBack=E.focusBack, focusMark=E.focusMark, humanBytes=E.humanBytes, loading=E.loading, logLine=E.logLine,
      lrowGo=E.lrowGo, moduleMissing=E.moduleMissing, moduleScreen=E.moduleScreen, navHere=E.navHere, navIfShown=E.navIfShown, navMark=E.navMark,
      navReplace=E.navReplace, navShows=E.navShows, navSplit=E.navSplit, navUp=E.navUp, noteBox=E.noteBox, qHelp=E.qHelp, xtHead=E.xtHead, oops=E.oops, openModal=E.openModal,
      nwDraftGet=E.nwDraftGet, nwDraftSet=E.nwDraftSet, nwDraftDrop=E.nwDraftDrop, nwDraftWire=E.nwDraftWire, pnErrHtml=E.pnErrHtml,
      optTile=E.optTile, postAction=E.postAction, screenAlive=E.screenAlive, setBusy=E.setBusy, showToast=E.showToast, swPost=E.swPost,
      subnetName=E.subnetName, tokPost=E.tokPost, val=E.val, vsBad=E.vsBad, vsConfHtml=E.vsConfHtml, vsPeerId=E.vsPeerId, wireCacts=E.wireCacts, wireSeg=E.wireSeg;
  // ==== «ДОСТУП ДОМОЙ» И ЭКРАН УСТРОЙСТВА — КОЛОДОЙ (шаг 3c-3 переноса; роутер — vpn-server.sh) ============
  // Направление обратное всей остальной панели: не роутер идёт к VPS, а телефон снаружи приходит
  // К РОУТЕРУ и дальше едет по ДОМАШНИМ правилам сплита. Поэтому «режим устройства» — это РОВНО
  // те три состояния, которые панель уже показывает для домашних клиентов, а не своя сущность:
  // бэкенд раскладывает их в apply-bypass по адресу пира. Новых слов человеку не даём намеренно.
  // ЭКРАНОВ ДВА. «Доступ домой» — сервер, что мешает подключиться, список устройств и адрес для конфигов. ВСЁ управление ОДНИМ
  // устройством (QR, режим, домашняя сеть, включено, имя, удаление) — на его экране: в строке списка тумблер, три сегмента,
  // второй тумблер и две кнопки на телефоне не помещались и прятали главное действие — открыть устройство и показать QR (тот же
  // довод, что у выходов в шаге 3c-1). Строка списка — одна кнопка-переход.
  var VS_MODES=[
    {k:'split',  l:'как дома',  ic:'i-route',  d:'те же правила, что у домашних устройств'},
    {k:'vpn',    l:'через VPN', ic:'i-shield', d:'весь трафик в туннель роутера'},
    {k:'direct', l:'напрямую',  ic:'i-globe',  d:'мимо VPN, с домашнего адреса'}
  ];
  function vsModeOf(k){ return VS_MODES.filter(function(x){ return x.k===k; })[0]||null; }
  // Возраст рукопожатия считает РОУТЕР (в json), а не браузер: RTC на роутере нет, часы устройств
  // расходятся — разность из одних часов честна даже при сбитой дате.
  function vsAgo(s){
    s=(s==null)?-1:(s|0);
    if(s<0) return 'связи ещё не было';
    if(s<VS_FRESH) return 'на связи';
    if(s<3600) return Math.round(s/60)+' мин назад';
    if(s<86400) return Math.round(s/3600)+' ч назад';
    return Math.round(s/86400)+' сут назад';
  }
  // «На связи» — рукопожатие свежее трёх минут (keepalive пира 25 с): одно правило на счётчик подключений и точку строки.
  var VS_FRESH=180;
  function vsFresh(p){ return p.age>=0 && p.age<VS_FRESH; }
  // ИМЯ УСТРОЙСТВА ПИШЕТ ЧЕЛОВЕК ⇒ режим стримера прячет его — в строке списка, в заголовке экрана, а с ним во вкладке и в крошке.
  // Безымянному панель отвечает СВОИМ словом («устройство 3»), и размывать его незачем — ответ «имя человечье?» один, как у
  // выходов (`slotNamed`).
  function vsPeerName(p){ return b64toUtf8(p.name_b64)||('устройство '+p.id); }
  function vsPeerNamed(p){ return !!b64toUtf8(p.name_b64); }
  function vsPeerNmHtml(p){ var n=esc(vsPeerName(p)); return vsPeerNamed(p) ? '<span class="sens">'+n+'</span>' : n; }
  // Расклад «достучатся ли до нас снаружи» из того же ответа роутера (`section=vpnsrv`). Отдельной копией в памяти панели его
  // больше нет: экран устройства получает ответ целиком от разрешителя, а не от списка, с которого на него перешли.
  function vsNetOf(d){ return {wan:d.wan||'', priv:!!d.wan_private, ext:d.ext||'', endpoint:d.endpoint||'', manual:d.endpoint_manual||'', port:d.port||0}; }
  function openVpnSrv(){
    var fsig=focusMark();   // фокус вернётся на тот же узел после перерисовки (разбор у focusMark)
    openModal(null, {route:'cn-home', deck:true});
    if(moduleScreen('mod-home-vpn')) return;
    var body=document.getElementById('modal-body'), rep=navIfShown('cn-home', openVpnSrv); loading(body);
    fetchJson('/cgi-bin/data?section=vpnsrv').then(function(d){
      if(!screenAlive(body)) return;   // ответ доехал, когда человек уже на другом экране
      if(vsBad(d)){ body.innerHTML=pnErrHtml('vs-status', 'Сервер', 'не удалось получить состояние доступа домой'); return; }
      if(d.engine===false){
        body.innerHTML='<div class="vwrap"><div class="card w2">'+noteBox('Компонент «Доступ домой» на роутере не установлен — обновите скрипты роутера в разделе обновлений.','warn')+'</div></div>';
        return;
      }
      var peers=d.peers, on=!!d.on, run=!!d.running, ready=!!d.ready, max=Number(d.max)||0;
      // Вступление обещало доступ к домашним устройствам БЕЗУСЛОВНО, а он у каждого устройства
      // свой и по умолчанию ВЫКЛЮЧЕН — отсюда «подключился, интернет идёт, а локалки нет» при
      // исправном сервере. Обещаем то, что есть: выход в интернет по домашним правилам, а доступ
      // к самой сети — отдельным выключателем на экране устройства.
      var h='<div class="vwrap">';
      // Подпись под тумблером — ЧЕСТНОЕ состояние: «включён» в реестре и «несущая поднялась» — разные вопросы (тот же принцип,
      // что у доп-выходов). Выключить можно и без компонентов: иначе выдернутый накопитель запирал бы включённый сервер.
      var nConn=peers.filter(function(p){ return p.on && vsFresh(p); }).length;
      var msub = !on ? 'выключен' : (run ? ('порт UDP '+(d.port||'?')+', подключений: '+nConn) : 'включён, но несущая не поднялась');
      h+='<div class="card eq"><div class="wt">Сервер'
        + qHelp('<p>Телефон или ноутбук из любой сети подключается к ЭТОМУ роутеру и дальше выходит в интернет по домашним правилам: заблокированные сайты — через ваш VPN, остальное — напрямую. Это же даёт выход с домашнего адреса — там, где зарубежный IP мешает. Доступ к домашним устройствам включается отдельно, для каждого устройства.</p>'
        + '<p>Что устройство может на самом роутере — решает его собственный выключатель «Доступ к домашней сети» на экране устройства; по умолчанию он выключен. SSH роутера закрыт в любом случае.</p>')+'</div>'
        + '<div class="lrow"><span class="dot'+(!on?' off':(run?'':' warn'))+'"></span>'
        +   '<div class="grow"><div class="nm">Доступ домой</div><div class="ds">'+esc(msub)+'</div></div>'
        +   '<label class="sw" title="включить/выключить"><input type="checkbox" id="vs-main" aria-label="Доступ домой"'+(on?' checked':'')+((ready||on)?'':' disabled')+'><i></i></label></div>';
      var profiles={
        '1.0':'Базовый профиль для старых клиентов.',
        '1.5':'Маскировка I1. Нужен клиент AmneziaWG 1.5 или новее.',
        '2.0':'Расширенная маскировка (S3/S4, диапазоны H1–H4, I1). Нужен AmneziaWG 2.0 или новее.',
        '3.1':'Защита заголовков и случайные хвосты. Нужен клиент с поддержкой AWG 3.1.'
      };
      var proto=Object.prototype.hasOwnProperty.call(profiles,d.proto) ? d.proto : '', pick=proto;
      var selected=nwDraftGet('vs-proto', proto);
      if(ready && Object.prototype.hasOwnProperty.call(profiles, selected)) pick=selected;
      if(on && run) h+='<div class="kvgrid two"><div class="kv"><div class="grow"><div class="k">Адрес для устройств</div><div class="v"><span class="mono">'+esc((d.endpoint||'—')+(d.port?(':'+d.port):''))+'</span></div></div></div>'
          + '<div class="kv"><div class="grow"><div class="k">Устройств</div><div class="v"><b>'+peers.length+'</b>'+(max?' <span>из</span> <b>'+max+'</b>':'')+'</div></div></div></div>';
      h+='</div>';
      if(proto && ready){
        h+='<div class="card eq"><div class="wt">Протокол</div>'
          + '<div class="segbar brk" id="vs-proto">';
        Object.keys(profiles).forEach(function(v){
          h+='<span class="seg'+(v===pick?' on':'')+'" data-vproto="'+v+'">AWG '+v+'</span>';
        });
        h+='</div><div class="cline" id="vs-proto-info">'+esc(profiles[pick])+'</div>'
          +'<div class="acts"><button type="button" class="btn sm" data-va="proto">'+(pick===proto?'Обновить параметры':'Применить версию')+'</button><span class="tiny"><span>Сейчас</span> AmneziaWG '+proto+'</span></div></div>';
      } else if(proto) h+='<div class="card eq"><div class="wt">Протокол</div><div class="kv"><div class="grow"><div class="k">AmneziaWG '+proto+'</div></div></div></div>';
      // Адрес в конфигах: голый IP протухает при смене WAN-адреса (об этом уже приходит письмо),
      // DDNS-имя — нет. Правим ЗДЕСЬ, а не в конфиге каждого устройства: конфиги собираются на лету.
      // ОТКУДА ВЗЯЛСЯ ЭТОТ АДРЕС — строками ниже. Без разбивки вопрос «откуда роутер взял такой IP» остаётся без ответа: в конфиг
      // уезжает один адрес, а 2ip показывает другой, и это читается как баг выдачи конфига, хотя оба адреса верные — просто разные.
      h+='<div class="card eq fill2"><div class="wt">Адрес для подключения'
        + qHelp('<p>Провайдер меняет внешний адрес — и выданные конфиги перестают подключаться. Если в стоковой прошивке роутера включён DDNS, впишите его имя: тогда конфиг переживёт смену адреса.</p>')+'</div>'
        + '<div class="lnkrow" style="margin:0"><input id="vs-ep" class="inp" spellcheck="false" aria-label="Адрес для подключения" aria-describedby="vs-ep-d" placeholder="myhome.ddns.net" data-nwd="vs-ep" data-nwgo="va=ep" value="'+esc(nwDraftGet('vs-ep', d.endpoint_manual||''))+'"><button type="button" class="btn" data-va="ep">Сохранить</button></div>'
        // Правило пустого поля — СТРОКОЙ, а не хвостом подсказки в поле: в карточке трети ширины подсказка резалась на полуслове
        // («…пусто = по внешнем», приёмка 24.09.2026), а пропадает она вообще, стоит начать ввод.
        + '<div class="cline" id="vs-ep-d">Пустое поле — в конфиг уходит внешний адрес роутера.</div>'
        + '<div class="kvgrid two">'+(on && run ? '' : '<div class="kv"><div class="grow"><div class="k">Сейчас устройствам выдаётся</div><div class="v"><span class="mono">'+esc(d.endpoint||'—')+'</span></div></div></div>')
        + (d.wan ? '<div class="kv"><div class="grow"><div class="k">Адрес WAN-интерфейса роутера</div><div class="v"><span class="mono">'+esc(d.wan)+'</span></div>'
                   + (d.wan_private ? '<div class="v">Он приватный: такой адрес существует только внутри сети провайдера, из интернета его не видно.</div>' : '')+'</div></div>' : '')
        + (d.ext ? '<div class="kv"><div class="grow"><div class="k">Реальный внешний адрес</div><div class="v"><span class="mono">'+esc(d.ext)+'</span></div></div></div>' : '')
        + '</div></div>';
      // ЧТО МЕШАЕТ ПОДКЛЮЧИТЬСЯ — только то, что верно СЕЙЧАС: перечень всех бед подряд читался бы как «у вас три поломки».
      // Серый WAN судим по САМОМУ адресу WAN — сетевая проба при живом туннеле меряет выход через VPS и врала бы (грабля из
      // web-ui.sh). Формулировка платная: прежняя («провайдер не пропустит») не объясняла ГЛАВНОГО — почему с домашнего Wi-Fi
      // всё работает. Человек проверял оттуда, видел успех и шёл искать баг в конфиге, а не в сером адресе (тестер, 12.08.2026).
      var warns=[];
      if(!ready) warns.push(noteBox('Нет компонентов AmneziaWG (amneziawg-go и awg) — поставьте протокол AmneziaWG в карточке «Компоненты». Сервер использует те же бинари, что и обычное подключение к VPS, места на флеше это не занимает.','warn'));
      if(d.wan_private) warns.push(noteBox('<div>Провайдер выдал роутеру приватный адрес — снаружи по нему не подключиться. Проверка из дома этого не покажет: с домашнего Wi-Fi конфиг работает в любом случае, потому что адрес свой же, локальный.</div>'
        + '<div style="margin-top:7px">Если роутер стоит за вашим же вторым роутером или за модемом провайдера — пробросьте на нём UDP-порт на этот роутер, тогда сработает внешний адрес. Если приватный адрес выдал сам провайдер (CGNAT), поможет только «белый» IP: обычно это платная услуга. DDNS тут не спасёт — он решает смену адреса, а не его приватность.</div>','warn'));
      if(on && run && !d.port_open) warns.push(noteBox('Порт наружу закрыт — правила фаервола могли смыться (перезагрузка роутера или изменение настроек в стоковой вебморде). Выключите и включите доступ домой, чтобы поставить их заново.','warn'));
      if(warns.length) h+='<div class="card wfull"><div class="wt">Что мешает подключиться</div>'+warns.join('')+'</div>';
      h+='<div class="card wfull tbl flow vs-peers"><div class="ct">Устройства <span class="sub dotb">'+peers.length+(max?' из '+max:'')+'</span><span class="sp"></span>'
        +'<button type="button" class="btn sm pri" data-va="add"'+((d.full||!ready)?' disabled':'')+'>＋ Добавить устройство</button></div>';
      if(!peers.length) h+='<div class="lempty">пока ни одного — добавьте телефон и отсканируйте QR-код</div>';
      else h+=xtHead([[1,'Имя'],[2,'Адрес'],[3,'Состояние'],[4,'Домашняя сеть'],[5,'Трафик'],[6,'Режим']]);
      peers.forEach(function(p){
        // Рукопожатие — только у включённого устройства на работающем сервере: у выключенного и при неподнятом сервере роутер отдаёт
      // age=-1, и «связи ещё не было» было бы неправдой об устройстве, подключавшемся вчера (ревью шага 3c-3, круг 2).
        var m=vsModeOf(p.mode), seen=p.on && run ? vsAgo(p.age) : '', net=p.lan ? subnetName('','',false,'lan') : '';
        h+=lrowGo('peer:'+p.id+':'+p.pub,'открыть устройство',{fit:false}).replace('class="lrow cl','class="lrow xrow cl')
          + '<span class="dot'+((p.on && run && vsFresh(p))?'':' off')+'"></span>'
          + '<div class="grow x-1"'+(p.on?'':' style="opacity:.55"')+'><div class="nm">'+vsPeerNmHtml(p)+'</div></div>'
          + '<span class="x-2 mono">'+esc(p.ip)+'</span><span class="x-3">'+esc(seen)+'</span>'
          + '<span class="x-4">'+(p.lan ? (net||'есть доступ') : '')+'</span>'
          + '<span class="x-5" data-v="'+((Number(p.rx)||0)+(Number(p.tx)||0))+'">'+(p.rx||p.tx ? '↓'+humanBytes(p.rx)+' ↑'+humanBytes(p.tx) : '')+'</span>'
          + '<span class="x-6">'+(!p.on ? '<span class="chip">выключено</span>' : (m ? '<span class="chip'+(m.k==='vpn'?' acc':'')+'">'+m.l+'</span>' : ''))+'</span>'
          + CHEV + '</div>';
      });
      if(d.full && max) h+='<div class="cline">Достигнут лимит профилей устройств: '+max+'. Чтобы добавить новый профиль, удалите ненужный.</div>';
      else if(!ready) h+='<div class="cline">Добавить устройство можно, когда стоят компоненты AmneziaWG.</div>';
      h+='</div>';
      body.innerHTML=h+'</div>';
      nwDraftWire(body);
      wireSeg('vs-proto','data-vproto',function(v){
        pick=v;
        nwDraftSet('vs-proto', v);
        document.getElementById('vs-proto-info').textContent=profiles[v];
        body.querySelector('[data-va="proto"]').textContent=v===proto?'Обновить параметры':'Применить версию';
      });
      wireCacts(body);
      focusBack(body, fsig);
      var mainTog=document.getElementById('vs-main');
      if(mainTog) mainTog.addEventListener('change', function(){
        if(mainTog.checked) swPost(mainTog, 'vpnsrv_on', null, 'включаю доступ домой…', null, rep);
        else swPost(mainTog, 'vpnsrv_off','Выключить доступ домой? Подключённые устройства отвалятся, настройки и ключи сохранятся.','выключаю доступ домой…', null, rep);
      });
      body.addEventListener('click', function(ev){
        for(var el=ev.target; el && el!==body; el=el.parentNode){
          var a=el.getAttribute && el.getAttribute('data-va'); if(!a) continue;
          if(a==='add') vsAddPeer();
          else if(a==='proto'){
            var devices=peers.length ? 'На всех устройствах ('+peers.length+')' : 'На всех ранее добавленных устройствах';
            var chosen=pick;
            postAction('vpnsrv_proto','Обновить параметры AmneziaWG '+chosen+'? Старые конфиги перестанут работать. '+devices+' нужно заново отсканировать QR или импортировать файл .conf.','обновляю параметры AmneziaWG',{proto:chosen},function(r){
              if(r && r.ok && nwDraftGet('vs-proto', chosen)===chosen) nwDraftDrop(['vs-proto']);
              rep();
            });
          }
          else if(a==='ep'){
            var host=val('vs-ep');
            postAction('vpnsrv_endpoint', null, 'сохраняю адрес подключения', {host:host}, function(r){
              if(r && r.ok && nwDraftGet('vs-ep', host).trim()===host) nwDraftDrop(['vs-ep']);
              rep();
            });
          }
          return;
        }
      });
    }, function(){ if(screenAlive(body)) body.innerHTML=pnErrHtml('vs-status', 'Сервер', 'не удалось получить состояние доступа домой'); });
  }
  // Добавление идёт НЕ через postAction: нам нужен id из ответа, чтобы сразу показать QR — это тот
  // самый момент, ради которого устройство и заводят (иначе человек ищет, куда нажать дальше).
  // ЭКРАН НОВОГО УСТРОЙСТВА ОТКРЫВАЕТ РАЗРЕШИТЕЛЬ, и только если человек всё ещё там, где нажал. `navLate` тут не годится: он
  // обрывает СИНХРОННЫЙ показ, а разрешитель показывает экран через секунды после своего запроса — из устаревшего колбэка он
  // выдернул бы ушедшего (класс, пойманный ревью шага 3c-1, круг 2). Ушёл — ничего не открываем: тост уже сказал, что добавлено.
  function vsAddPeer(){
    var nm=askPrompt('Название устройства (телефон, ноутбук, планшет):',''); if(nm===null) return;
    nm=(nm||'').trim();
    if(!nm){ logLine('нужно имя устройства', false); showToast('нужно имя устройства', false); return; }
    if(E.busy) return;
    var np=navMark();
    setBusy(true,'добавляю устройство…'); logLine('→ добавляю устройство…', null);
    tokPost('/cgi-bin/action', function(tok){
      return 'action=vpnsrv_peer_add&token='+encodeURIComponent(tok)+'&name='+encodeURIComponent(nm);
    }).then(function(r){
      logLine((r&&r.msg)||'готово', !!(r&&r.ok)); showToast((r&&r.msg)||'готово', !!(r&&r.ok));
      if(!navHere(np)) return;
      if(r && r.ok && r.id && r.pub) vsPeerOpen(r.id,r.pub); else openVpnSrv();
    }).catch(function(e){
      var m=(e&&e.message)?('сбой: '+e.message):'сбой запроса — нет связи с роутером';
      logLine(m,false); showToast(m,false);
    }).then(function(){ setBusy(false); });
  }
  // РАЗРЕШИТЕЛЬ ЭКРАНА УСТРОЙСТВА (#cn-peer/<номер>) — тот же приём, что у подписки и выхода (разбор у subScrOpen). Из адреса
  // приходит только номер, а имя, режим, домашняя сеть и расклад адресов (от него зависит предупреждение о сером WAN) знает
  // роутер: своей арифметики и «угаданного» имени у панели нет. Без аргумента — перерисовка ПОКАЗАННОГО экрана по номеру из
  // адреса (колбэк действий на экране устройства). Устройства нет — список, и адрес говорит то же самое.
  function vsPeerOpen(id, expected){
    var rep=(id==null);
    if(rep){
      id=navSplit(E._navKey).a;
      var shown=document.getElementById('vs-conf');
      expected=shown && shown._pub;
    }
    id=String(id==null?'':id);
    if(!vsPeerId(id)){ if(!rep) openVpnSrv(); return; }
    if(moduleMissing('mod-home-vpn')){
      openVpnSrvPeer({id:id}, {}); return;
    }
    var g=++E._navGen;
    // Пока ждём роутер, на странице ещё прежнее место, а адрес уже новый: клик по подсвеченному разделу —
    // выбор человека, и goSec не вправе счесть его промахом (ревью шага 3a, круг 2).
    E._navPend=true;
    function fail(){
      if(rep){ showToast('не удалось обновить экран устройства', false); return; }
      showToast('роутер не ответил — открываю список устройств', false); if(navSplit(location.hash).r==='cn-peer') navReplace('cn-home'); openVpnSrv();
    }
    fetchJson('/cgi-bin/data?section=vpnsrv').then(function(d){
      if(g!==E._navGen) return;      // пока ждали роутер, человек ушёл — его выбор важнее старого адреса
      E._navPend=false;
      if(rep && !navShows('cn-peer')) return;   // за время ответа поверх экрана встал шаг без адреса — не сносим его
      if(vsBad(d)){ fail(); return; }
      // Движка у роутера нет — это «не умеет», а не «твоего устройства нет»: список скажет об этом сам.
      if(d.engine===false){ if(navSplit(location.hash).r==='cn-peer') navReplace('cn-home'); openVpnSrv(); return; }
      // Only a direct link starts with just a slot. A row, addition or repaint already knows its owner.
      var p=d.peers.filter(function(x){ return String(x.id)===id && x.pub && (!expected || expected===x.pub); })[0];
      if(!p){ if(!rep) showToast('устройство не найдено на роутере', false); if(navSplit(location.hash).r==='cn-peer') navReplace('cn-home'); openVpnSrv(); return; }
      openVpnSrvPeer(p, d, rep);
    }, function(){ if(g!==E._navGen) return; E._navPend=false; fail(); });
  }
  // ЭКРАН УСТРОЙСТВА = ЭКРАН QR-КОДА, и он же открывается сразу после «Добавить устройство». Конфиг НЕСЁТ ПРИВАТНЫЙ КЛЮЧ —
  // показываем его здесь (за паролем панели и вторым фактором), а не пересылаем: QR читается прямо с экрана и никуда не уезжает.
  // `p` — строка устройства из ответа роутера, `d` — ответ целиком (сервер поднят ли, расклад адресов).
  // ПОСЛЕДНИЙ ПОКАЗАННЫЙ КОНФИГ {id, pub, conf}. Перерисовка экрана (после тумблера, режима, имени) рисует его СРАЗУ: код приходит
  // отдельным запросом, и пустая «Загрузка» на месте QR сдвигала всё под ним на ~300 px — тумблер уезжал из-под пальца (ревью шага
  // 3c-3, круг 2). Только для перерисовки ТОГО ЖЕ экрана (`keep`): номер освобождается при удалении и достаётся новому устройству,
  // и чужой, уже мёртвый ключ на экране нового — даже на секунду — недопустим.
  var _vsConf=null;
  // The peer screen's scanning words by what its code is (vsConfHtml's `drew`): a series is read by AmneziaVPN only.
  var VS_SCAN_ONE='Установите на устройство приложение AmneziaWG (или AmneziaVPN), нажмите «+» → «Сканировать QR-код» и наведите камеру на этот код.';
  var VS_SCAN_SER='Код идёт серией кадров — её читает приложение AmneziaVPN («+» → «QR-код»); приложению AmneziaWG — файл.';
  function openVpnSrvPeer(p, d, keep){
    var id=String(p.id), nm=vsPeerName(p), on=!!p.on, lan=!!p.lan, run=!!d.running, net=vsNetOf(d), fsig=focusMark();
    // Раскрытый «текст конфига» перерисовка не сворачивает: иначе всё ниже него уезжало вверх.
    var txtOpen=(keep===true) && !!document.querySelector('#modal-body .vs-txt[open]');
    // Не перерисовка — прежний код забываем сразу: номер мог перейти к другому устройству, и ответ, который так и не придёт, не должен
    // оставить запомненным чужой ключ до следующей перерисовки (подтверждающий круг ревью шага 3c-3).
    if(keep!==true) _vsConf=null;
    var rep=navIfShown('cn-peer', vsPeerOpen);
    // Заголовок — ИМЯ устройства как есть: накладной перевод гасит узел, где остался кириллический хвост (имя пишет человек), и
    // «Устройство: Телефон» осталось бы ru целиком. Метка стримера — только у человечьего имени (разбор у vsPeerNamed).
    openModal(nm, {route:'cn-peer', arg:id, deck:true, sens:vsPeerNamed(p)});
    if(moduleScreen('mod-home-vpn')) return;
    var body=document.getElementById('modal-body');
    var h='<div class="vwrap"><div class="card w2"><div class="wt">QR-код и конфиг</div>'
      + '<div class="cline" id="vs-scan">'+VS_SCAN_ONE+'</div>';
    // ПРЕДУПРЕЖДЕНИЕ О СЕРОМ АДРЕСЕ — ЗДЕСЬ, а не только на экране списка: это экран, который человек видит после «Добавить
    // устройство», — он сканирует код и уходит пробовать, а баннер остался страницей выше. Ровно так тестер и дошёл до «с мобильной
    // сети даже не подключается» (12.08.2026). СУДИМ ПО ТОМУ, ЧТО РЕАЛЬНО УШЛО В КОНФИГ, а не по приватности WAN: адрес выбирает
    // endpoint_auto, и при сером WAN в Endpoint уезжает ВНЕШНИЙ адрес (или ручной DDNS). Категоричное «не подключится» на этих
    // раскладах было бы ложной тревогой ровно там, ради чего правка и делалась (двойной NAT с пробросом порта — рабочий).
    if(net.priv && !net.manual){
      h+='<div style="margin-top:11px">'+(net.ext
        ? noteBox('Роутер стоит за NAT провайдера, и в конфиг ушёл внешний адрес. Он сработает, только если на вышестоящем роутере или модеме проброшен UDP-порт на этот роутер. Если приватный адрес выдал сам провайдер (CGNAT), подключения из мобильной сети не будет — подробности на экране «Доступ домой».','warn')
        : noteBox('Этот конфиг не подключится из мобильной сети: в него ушёл приватный адрес роутера, а снаружи такого адреса не существует. С домашнего Wi-Fi он работать будет. Что с этим делать — написано на экране «Доступ домой».','warn'))+'</div>';
    }
    // Конфиг — ОТДЕЛЬНЫМ запросом и в свой узел: остальной экран уже знает всё из ответа списка, и ждать его ключей незачем.
    // «← К списку устройств» — «готово» после сканирования: крошка наверху, а человек к этому моменту смотрит на код.
    // Ключ — в той же карточке, что и код: предупреждение отдельной плашкой во всю ширину колоды уезжало от кода на телефоне.
    h+='<div id="vs-conf"><div class="cline" data-loading="1">Загрузка…</div></div>'
      + '<div style="margin-top:12px">'+noteBox('Этот конфиг — ключ от вашей домашней сети. Не пересылайте его в мессенджерах и почтой: покажите QR-код прямо с экрана. Потеряли устройство — удалите его в списке, ключ сразу перестанет работать.','warn')+'</div>'
      + '<div class="acts"><span class="grow"></span><button type="button" class="btn sm" data-pa="back">← К списку устройств</button></div></div>';
    // ДОСТУП К ДОМАШНЕЙ СЕТИ — здесь, рядом с QR: свежий пир рождается с lan=off, и это НАМЕРЕННЫЙ дефолт (расширять права молча
    // нельзя), а тумблер под экраном, куда не возвращаются, давал «подключение есть, интернет идёт, домашней сети нет» при
    // исправном сервере. Адрес панели — из location.host: браузер СЕЙЧАС открыт по нему, значит панель по нему отвечает; пиру он
    // неочевиден — в конфиг уходит только адрес туннеля, а на туннельный адрес панель не отвечает.
    h+='<div class="card"><div class="wt">Домашняя сеть</div>'
      + '<div class="kv swrow"><div class="grow"><div class="k">Доступ к домашней сети'+(subnetName('','',false,'lan')?' · '+subnetName('','',false,'lan'):'')+'</div>'
      +   (lan ? '<div class="v">Устройству видны домашние ресурсы и управление роутером. Эта панель открывается по адресу <b class="mono">'+esc(location.host)+'</b> — по адресу из туннеля она не ответит.</div>'
               : '<div class="v">Сейчас выключено: устройство будет ходить только в интернет. Домашние ресурсы — NAS, камеры, принтер — и панель роутера ему не видны.</div>')
      +   '</div><label class="sw"><input type="checkbox" id="vs-lan" aria-label="Доступ к домашней сети"'+(lan?' checked':'')+'><i></i></label></div>'
      + '<div style="margin-top:11px">'+noteBox('Включите, если нужны домашние ресурсы (NAS, камеры, принтер) и управление роутером — штатная вебморда и эта панель. SSH роутера закрыт в любом случае.','info')+'</div></div>';
    // ПОДПИСИ РЕЖИМА — те же слова, что в списке. «Раздельно» человек читает как настройку роутера, а тут вопрос про ЕГО телефон.
    // Режим выключенного устройства роутер только ЗАПОМИНАЕТ и применит при включении (vpn-server.sh peer-mode) — так и говорим.
    var m=vsModeOf(p.mode);
    // Карточка режима — в две колонки: три плитки в одной колонке десктопа ложились «две и одна» (замер на BE7000, 1689 px).
    h+='<div class="card w2"><div class="wt">Трафик устройства</div><div class="opt c3">'
      + VS_MODES.map(function(x){ return optTile('data-pm', x.k, x.k===p.mode, x.ic, x.l, x.d); }).join('')+'</div>'
      + (m ? '' : '<div class="cline">роутер не сообщил режим</div>')
      + (on ? '' : '<div class="cline">Устройство выключено — режим применится, когда его включат.</div>')
      + '<div style="margin-top:11px">'+noteBox('«Как дома» — то, чего обычно и хочется. «Через VPN» медленнее, зато наружу видно только адрес VPN-сервера. «Напрямую» — для банков и госуслуг, которым мешает зарубежный IP.','info')+'</div></div>';
    h+='<div class="card"><div class="wt">Состояние</div>'
      + '<div class="kv"><div class="grow"><div class="k">Адрес в туннеле</div><div class="v">'+esc(p.ip||'—')+'</div></div></div>'
      + '<div class="kv"><div class="grow"><div class="k">Последнее рукопожатие</div><div class="v">'+esc(!on ? 'выключено' : (!run ? 'сервер не работает' : vsAgo(p.age)))+'</div></div></div>'
      + ((p.rx||p.tx) ? '<div class="kv"><div class="grow"><div class="k">Трафик</div><div class="v">'+esc('↓'+humanBytes(p.rx)+' ↑'+humanBytes(p.tx))+'</div></div></div>' : '')
      + '<div class="kv swrow"><div class="grow"><div class="k">Устройство включено</div><div class="v">выключенное остаётся в списке, но не подключается</div></div>'
      +   '<label class="sw"><input type="checkbox" id="vs-on" aria-label="Устройство включено"'+(on?' checked':'')+'><i></i></label></div>'
      // Сервер выключен или не поднялся — устройство не подключится при любом своём тумблере, и молчать об этом здесь нельзя:
      // человек смотрит на «включено» и зелёный QR, а причина — экраном выше.
      + (run ? '' : '<div class="cline wr">Доступ домой выключен или не поднялся — устройство не подключится, пока сервер не заработает.</div>')
      + '<div class="acts"><button type="button" class="btn sm" data-pa="rename">Переименовать</button><span class="grow"></span>'
      +   '<button type="button" class="btn sm bad" data-pa="del">Удалить устройство</button></div></div>';
    body.innerHTML=h+'</div>';
    focusBack(body, fsig);
    var qn=document.getElementById('vs-conf'), cached=(keep===true && _vsConf && _vsConf.id===id && _vsConf.pub===p.pub) ? _vsConf.conf : null;
    qn._pub=p.pub;
    function scan(drew){ var sc=document.getElementById('vs-scan'); if(sc) sc.textContent=(drew==='ser') ? VS_SCAN_SER : VS_SCAN_ONE; }
    function fill(c){ var o={}; qn._conf=c; qn.innerHTML=vsConfHtml(c, txtOpen, o); scan(o.drew); }
    if(cached!==null) fill(cached);
    tokPost('/cgi-bin/action', function(tok){
      return 'action=vpnsrv_peer_conf&token='+encodeURIComponent(tok)+'&id='+encodeURIComponent(id)+'&pub='+encodeURIComponent(p.pub);
    }).then(function(r){
      // Ответ запоминаем ДО проверки «экран жив»: ушли, пока роутер собирал, — и прежний код этого номера не переживёт новый ответ.
      var okr=!!(r && r.ok && r.conf_b64), conf=okr ? b64toUtf8(r.conf_b64) : null;
      if(okr) _vsConf={id:id, pub:p.pub, conf:conf}; else if(_vsConf && _vsConf.id===id && _vsConf.pub===p.pub) _vsConf=null;
      if(!screenAlive(qn)) return;
      // Роутер ответил «не собрать» — это ответ и на прежний код: показываем причину, а не старый QR.
      if(!okr){ qn._conf=null; scan(''); qn.innerHTML='<div style="margin-top:11px">'+noteBox(esc((r&&r.msg)||'не удалось собрать конфиг устройства'),'warn')+'</div>'; return; }
      if(conf!==cached) fill(conf);
    // Сеть моргнула при перерисовке — прежний код остаётся: минуту назад роутер его и выдал.
    }, function(){ if(screenAlive(qn) && cached===null) qn.innerHTML='<div style="margin-top:11px">'+noteBox('не удалось получить конфиг устройства','warn')+'</div>'; });
    function pickMode(v){
      var x=vsModeOf(v);
      if(!x || E.busy || v===p.mode) return;
      postAction('vpnsrv_peer_mode', null, 'меняю режим на «'+x.l+'»', {id:id, pub:p.pub, mode:v}, rep);
    }
    body.addEventListener('click', function(ev){
      for(var el=ev.target; el && el!==body; el=el.parentNode){
        if(!el.getAttribute) continue;
        var pm=el.getAttribute('data-pm'), a=el.getAttribute('data-pa');
        if(pm){ pickMode(pm); return; }
        if(!a) continue;
        if(a==='copy'){ if(qn._conf) copyToClip(qn._conf,'конфиг скопирован'); }
        // Имя файла латиницей: кириллица в именах ломается у части мобильных браузеров, а сам файл
        // импортируется по содержимому — имя роли не играет.
        else if(a==='dl'){ if(qn._conf) downloadText('home-access-'+id+'.conf', qn._conf); }
        else if(a==='back') navUp();
        else if(a==='rename'){
          var v=askPrompt('Название устройства:', vsPeerNamed(p)?nm:''); if(v===null) return;
          v=(v||'').trim(); if(!v){ logLine('нужно имя устройства', false); showToast('нужно имя устройства', false); return; }
          postAction('vpnsrv_peer_rename', null, 'переименовываю устройство', {id:id, pub:p.pub, name:v}, rep);
        }
        // После удаления — перерисовка показанного, а не `navUp`: колбэк приходит через секунду и зовётся и при отказе роутера.
        // Устройства больше нет — разрешитель сам откроет список (разбор у vsPeerOpen), осталось — экран честно покажет его.
        else if(a==='del') postAction('vpnsrv_peer_del','Удалить «'+nm+'»? Его конфиг и QR перестанут работать — восстановить ключ будет нельзя, устройство придётся добавить заново.','удаляю устройство',{id:id, pub:p.pub}, rep);
        return;
      }
    });
    // Плитка — <div role="button">: Enter и пробел ей даём сами (кнопки — <button>, им не нужно).
    body.addEventListener('keydown', function(ev){
      if(ev.key!=='Enter' && ev.key!==' ') return;
      var pm=ev.target && ev.target.getAttribute && ev.target.getAttribute('data-pm');
      if(!pm) return;
      ev.preventDefault(); pickMode(pm);
    });
    // Тумблеры идут через swPost — ЕДИНСТВЕННЫЙ путь чекбокса (он держит своё состояние, и при отказе роутера остался бы в
    // положении, которого на роутере нет). Перерисовываем ЭТОТ же экран: человек пришёл сюда за QR-кодом.
    var lt=document.getElementById('vs-lan');
    if(lt) lt.addEventListener('change', function(){
      swPost(lt, 'vpnsrv_peer_lan', null, (lt.checked?'открываю домашнюю сеть':'закрываю домашнюю сеть'), {id:id, pub:p.pub, enabled:lt.checked?1:0}, rep);
    });
    var ot=document.getElementById('vs-on');
    if(ot) ot.addEventListener('change', function(){
      swPost(ot, 'vpnsrv_peer_toggle', null, (ot.checked?'включаю устройство':'выключаю устройство'), {id:id, pub:p.pub, enabled:ot.checked?1:0}, rep);
    });
  }
  return {openVpnSrv:openVpnSrv, vsPeerOpen:vsPeerOpen};
}};
