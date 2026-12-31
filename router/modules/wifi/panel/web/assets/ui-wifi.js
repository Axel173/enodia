/* Read-only inventory of the router's access points. */
document.currentScript.ui={code:'100243', open:function(E){
  var L=E.tkL, esc=E.esc;
  function text(s){ return '<span class="sens" translate="no">'+esc(s)+'</span>'; }
  function band(b){ return /^(2\.4|5|6)$/.test(b) ? L(b.replace('.',',')+' ГГц',b+' GHz') : ''; }
  function mount(box,d,sta){
    var handoff='<div class="acts"><a class="btn" href="http://miwifi.com/" target="_blank" rel="noopener noreferrer">'
      +L('Изменить в настройках Xiaomi','Change in Xiaomi settings')+'</a></div>';
    var title='<div class="wt">'+L('Сети Wi-Fi','Wi-Fi networks')+'</div>';
    var config=new Map((d.configured||[]).map(function(ap){ return [ap.ifc,ap]; }));
    var live=d.ifaces.map(function(row){
      var cfg=config.get(row.ifc);
      config.delete(row.ifc);
      return Object.assign({},cfg,row,{on:1,band:row.band||(cfg&&cfg.band)});
    }).filter(function(ap){ return ap.ssid && !ap.mesh && ap.ap!==false; });
    var groups=new Map();
    live.concat(Array.from(config.values())).forEach(function(ap){
      if(!ap.ssid || ap.ap===false) return;
      if(!ap.on && !ap.disabled && !ap.network && !ap.band && live.some(function(row){
        return row.ssid===ap.ssid && (!ap.auth || row.auth===ap.auth);
      })) return;
      var key=JSON.stringify([ap.ssid,ap.br||ap.network,ap.auth,ap.on]);
      if(!groups.has(key)) groups.set(key,[]);
      groups.get(key).push(ap);
    });
    function paint(sta){
      if(!E.screenAlive(box)) return;
      var h=title;
      var stations=sta && sta.ok && Array.isArray(sta.sta) ? sta.sta.filter(function(s){ return !E.wsStale(s); }) : null;
      var failed=new Set(sta && sta.failed);
      groups.forEach(function(aps,key){
        var n=aps[0], ifaces=aps.map(function(ap){ return ap.ifc; });
        var clients=stations && !ifaces.some(function(ifc){ return failed.has(ifc); }) && stations.filter(function(s){
          return ifaces.indexOf(s.ifc)!==-1 || (s.links||[]).some(function(l){ return ifaces.indexOf(l.ifc)!==-1; });
        });
        var bands=Array.from(new Set(aps.map(function(ap){ return band(ap.band); }).filter(Boolean)));
        var subnet=E.subnetName(n.br,n.br,false,n.br ? null : n.network,d.net_names);
        var here=clients && d.peer && clients.some(function(s){ return s.mac===d.peer; });
        var on=aps.some(function(ap){ return ap.on; });
        var facts=[bands.join(' + ') || (on ? L('Диапазон неизвестен','Band unknown') : ''),subnet];
        if(aps.some(function(ap){ return ap.hidden; })) facts.push(L('скрытая','hidden'));
        if(!on) facts.push(L('выключена','switched off'));
        if(clients && !(failed.size && clients.some(function(s){ return s.links && s.links.length===1; })))
          facts.push(L('Устройства: ','Devices: ')+clients.length);
        h+='<details class="evd" data-wifi-ap="'+esc(key)+'"><summary class="lrow"><span class="av">'+E.icUse('i-wifi','s','',true)+'</span>'
          +'<span class="grow"><span class="nm">'+text(n.ssid)+'</span><span class="ds" style="display:block">'+facts.filter(Boolean).join(' · ')+'</span></span>'
          +(here?'<span class="chip acc">'+L('Вы здесь','You’re here')+'</span>':'')+E.CHEV+'</summary>'
          +(n.auth?'<div class="cline">'+L('Защита: ','Security: ')+text(n.auth==='none'?L('открытая сеть','open network'):n.auth)+'</div>':'')
          +'<div class="cline">'+(!clients?L('Список устройств недоступен.','Device list unavailable.')
            : clients.length?clients.map(function(s){ return text(s.alias||s.host||s.ip||s.mac); }).join(' · ')
            : L('Подключённых устройств нет.','No connected devices.'))+'</div></details>';
      });
      if(!groups.size) h+='<div class="lempty">'+L('Сети Wi-Fi не найдены.','No Wi-Fi networks found.')+'</div>';
      h+=handoff;
      if(box._h===h) return;
      var open=new Set(Array.from(box.querySelectorAll('details[open]'),function(el){ return el.getAttribute('data-wifi-ap'); }));
      box.innerHTML=h; box._h=h;
      box.querySelectorAll('details').forEach(function(el){ el.open=open.has(el.getAttribute('data-wifi-ap')); });
    }
    paint(sta);
    return paint;
  }
  return {mount:mount};
}};
