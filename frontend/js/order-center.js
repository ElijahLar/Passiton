/* Participant order reads and the administration dialog share the server's order projection. */
(() => {
  const el=id=>document.getElementById(id);
  const sectionNames={overview:'Översikt',delivery:'Slutkontroll',orders:'Order',payments:'Betalningar',disputes:'Dispyter',listings:'Annonsgranskning',users:'Användare',risk:'Riskärenden',audit:'Händelselogg'};
  const labels={capturing:'Betalningar som behandlas',awaiting_final_balance_check:'Väntar på slutlig saldokontroll',reservation_minutes:'Reservationstid i minuter',number:'Ordernummer',status:'Status',order_status:'Orderstatus',payment:'Betalning',amount:'Belopp',price:'Pris',fee:'Avgift',brand:'Företag',face_value:'Värde',value:'Värde',created:'Skapad',created_at:'Skapad',updated_at:'Uppdaterad',date:'Datum',time:'Tid',total:'Summa',currency:'Valuta',delivery:'Leverans',role:'Roll',alias:'Motpart',items:'Orderrader',events:'Händelser',event:'Händelse',mode:'Läge',transaction:'Betalning',provider:'Leverantör',buyer:'Köpare',seller:'Säljare',listing:'Annons',checks:'Saldokontroller',reservations:'Reservationer',expires_at:'Reservation till',released_at:'Reservation avslutad',operations:'Betalningsåtgärder',payout_status:'Utbetalning',seller_contact:'Säljarens kontakt',buyer_contact:'Köparens kontakt',seller_amount:'Beräknat säljarbelopp',assignee:'Ansvarig',priority:'Prioritet',category:'Kategori',turnover:'Testomsättning',declined:'Nekade betalningar',escalated:'Eskalerade dispyter',notes:'Interna anteckningar',identity:'Identitet',restrictions:'Begränsningar',purchases:'Köp',sales:'Försäljningar',cases:'Ärenden',listings:'Annonser',risks:'Riskärenden',errors:'Tekniska fel',pending:'Väntar på betalning',paid:'Godkända betalningar',action:'Åtgärd',reason:'Motivering',account:'Konto',actor:'Utförd av',photo:'Fotogranskning',balance:'Saldokontroll',title:'Beskrivning'};
  const statuses={completed:'Slutförd',delivered:'Levererad',disputed:'Dispyt pågår',refund_required:'Återbetalning inväntas',simulated_released:'Simulerad utbetalning',on_hold:'Pausad',not_enabled:'Ej aktiverad',pending_payment:'Väntar på betalning',processing:'Väntar på slutlig saldokontroll',capturing:'Betalning behandlas',cancelled:'Avbruten',failed:'Misslyckad',succeeded:'Godkänd i testläge',escalated:'Eskalerad',resolved:'Avslutad',refunded:'Återbetald i testläge',awaiting_final_balance_check:'Väntar på slutlig saldokontroll',not_ready:'Leverans ej påbörjad',pending:'Väntar',technical_error:'Tekniskt fel',reserved:'Reserverad',paid:'Betald i testläge',expired:'Utgången',passed:'Godkänd',approved:'Godkänd',rejected:'Avslagen',supplement:'Komplettering krävs',risk:'Riskmarkerad',open:'Öppet',closed:'Avslutat',active:'Aktiv',sold:'Såld',paused:'Pausad'};
  const actions={risk_listing:'Öppna riskärende för annons',risk_order:'Öppna riskärende för order',risk_urgent:'Öppna högprioriterat riskärende',reverse_miss:'Återkalla betalningsmiss',cancel:'Avbryt order',reconcile:'Stäm av med PayPal',refund:'Återbetala i testläge',note:'Intern anteckning',block_buy:'Stoppa köp',allow_buy:'Tillåt köp',block_sell:'Stoppa annonser',allow_sell:'Tillåt annonser',block_offer:'Stoppa prisförslag',allow_offer:'Tillåt prisförslag',risk_open:'Öppna riskärende',risk_close:'Avsluta riskärende',pause_listing:'Pausa annons',user_note:'Anteckning om kontot'};
  let historyPage=0,historyVersion=0,adminVersion=0,section='overview',page=0;
  const review=el('lm-admin-panel'),disputes=el('disputes');
  const disputeHome=disputes.parentNode,disputeAnchor=disputes.nextSibling,reviewHome=review.parentNode;
  const rpc=async(name,args={})=>{const {data,error}=await authClient.rpc(name,args);if(error)throw error;return data;};
  function node(tag,content){const n=document.createElement(tag);if(content!=null)n.textContent=content;return n;}
  function button(label,callback){
    const b=node('button',label);b.type='button';b.className='secondary-cta lm-small';
    b.onclick=async()=>{b.disabled=true;try{await callback();}catch(e){toast(e.message||'Åtgärden misslyckades.');}finally{b.disabled=false;}};
    return b;
  }
  function display(v){
    if(v==null)return node('span','—');
    if(typeof v!=='object')return node('span',statuses[v]||(/^\d{4}-\d\d-\d\dT/.test(String(v))?new Date(v).toLocaleString('sv-SE'):String(v)));
    if(Array.isArray(v)){const list=node('ul');for(const item of v){const li=node('li');if(item?.brand&&item.delivery)li.append(entry(item.brand+' · '+money(item.price),item));else li.append(display(item));list.append(li);}return list;}
    const dl=node('dl');dl.className='order-facts';
    for(const [key,value] of Object.entries(v)){if(value==null||key==='title'||key==='id')continue;dl.append(node('dt',labels[key]||key));const dd=node('dd');dd.append(display(value));dl.append(dd);}
    return dl;
  }
  function entry(title,row){
    const box=node('details');box.className='lm-item';box.append(node('summary',title),display(row));return box;
  }
  function orderCard(o){
    const items=Array.isArray(o.items)?o.items:[];
    const first=items[0]||{};
    const role=first.role==='Köp'?'Köp':'Försäljning';
    const brands=[...new Set(items.map(i=>i.brand).filter(Boolean))];
    const name=brands.length===1?brands[0]+(brands[0].toLowerCase().endsWith('testkort')?'':'-presentkort'):brands.length>1?brands.slice(0,2).join(' och ')+(brands.length>2?' med flera':'')+'-presentkort':'presentkort';
    const box=node('article');box.className='lm-item order-history-card';
    const top=node('div');top.className='lm-row';
    const heading=node('div');heading.append(node('strong',role+' av '+name),node('p',role+' · '+money(o.total)));
    const badge=node('span',statuses[o.status]||o.status);badge.className='lm-tag';
    top.append(heading,badge);box.append(top);
    const detail=node('div');detail.className='lm-row lm-controls order-history-controls';
    const facts=node('div');facts.className='order-history-facts';
    const fact=(label,value)=>{if(value==null)return;const item=node('span');item.append(node('small',label+' '),node('strong',value));facts.append(item);};
    const value=items.reduce((sum,i)=>sum+Number(i.value??i.face_value??0),0);
    if(value)fact('Värde',money(value));
    if(role==='Försäljning'){
      const payout=items.reduce((sum,i)=>sum+Number(i.seller_amount??0),0);
      if(payout)fact('Din ersättning',money(payout));
    }
    const date=o.created_at||o.created||o.date;
    if(date)fact(o.status==='cancelled'||o.status==='pending_payment'?'Beställd':'Datum',new Date(date).toLocaleDateString('sv-SE'));
    const ref=node('small','Order '+o.number);ref.className='order-history-reference';
    detail.append(facts,ref);box.append(detail);
    const actions=node('div');actions.className='lm-buttons order-history-actions';box.append(actions);
    return box;
  }
  function pager(host,current,count,change){
    const prev=button('Föregående',()=>change(current-1));prev.disabled=current===0;
    const next=button('Nästa',()=>change(current+1));next.disabled=count<25;
    host.append(prev,node('span',' Sida '+(current+1)+' '),next);
  }
  async function payment(action,order,reason){
    const {data,error}=await authClient.functions.invoke('paypal-orders',{body:{action,order,reason}});
    if(error)throw Error('PayPal kunde inte bekräfta åtgärden. Försök igen via orderhistoriken.');
    return data;
  }
  let sdk;
  async function paypalButtons(host,id,finished){
    if(!sdk)sdk=payment('config',id).then(({clientId})=>new Promise((resolve,reject)=>{
      const script=document.createElement('script');
      script.src='https://www.paypal.com/sdk/js?'+new URLSearchParams({'client-id':clientId,currency:'SEK',intent:'capture',components:'buttons'});
      script.onload=resolve;script.onerror=()=>reject(Error('PayPal kunde inte laddas'));document.head.append(script);
    })).catch(e=>{sdk=null;throw e;});
    await sdk;
    if(!host.isConnected)return;
    host.replaceChildren();
    await window.paypal.Buttons({
      createOrder:async()=>{const result=await payment('create',id);if(!result.paypal)throw Error('Reservationen är inte aktiv');return result.paypal;},
      onApprove:async()=>finished((await payment('capture',id)).status),
      onCancel:async()=>finished((await payment('cancel',id)).status),
      onError:()=>toast('Betalningen kunde inte bekräftas. Öppna din order för att försöka igen.')
    }).render(host);
  }
  async function checkout(){
    if(state.checkoutBusy)return;
    if(!state.user){state.pendingNavigation='checkout';navTo('dashboard');return;}
    const uid=state.user.id,ids=state.checkoutItems.map(i=>i.listingId).sort();
    const key='passiton-checkout:'+uid+':'+ids.join(',')+':'+(state.offerCheckoutId||'');
    const token=sessionStorage.getItem(key)||crypto.randomUUID();
    sessionStorage.setItem(key,token);
    const submit=el('checkout-form').querySelector('[type=submit]'),feedback=el('checkout-feedback');
    state.checkoutBusy=true;submit.disabled=true;
    try{
      const id=await rpc('start_checkout',{p_listings:ids,p_request:token,p_offer:state.offerCheckoutId||null});
      const order=await rpc('order_detail',{p_order:id});
      if(state.user?.id!==uid)return;
      const finish=async status=>{
        if(state.user?.id!==uid)return;
        feedback.textContent=order.number+' · '+(statuses[status]||status);
        if(status==='capturing')return;
        sessionStorage.removeItem(key);el('order-paypal-buttons').replaceChildren();submit.hidden=false;
        if(status!=='processing')return;
        state.lastOrder={orderNumber:order.number,summary:money(order.total)+' · Betald i PayPal Sandbox · Väntar på slutlig saldokontroll'};
        if(state.checkoutFromCart){state.cart=state.cart.filter(i=>!ids.includes(i.listingId));localStorage.setItem('passiton-cart',JSON.stringify(state.cart));}
        state.checkoutItems=[];state.offerCheckoutId=null;updateBag();navTo('order-complete');await refreshMarketplaceListings();
      };
      if(order.status!=='pending_payment'){await finish(order.status);return;}
      feedback.textContent=order.number+' · '+money(order.total)+' · Reserverad till '+new Date(order.expires_at).toLocaleTimeString('sv-SE');
      el('checkout-total').textContent=money(order.total);submit.hidden=true;
      await paypalButtons(el('order-paypal-buttons'),id,finish);
    }catch(e){if(state.user?.id===uid){feedback.textContent=e.message;submit.hidden=false;}}
    finally{state.checkoutBusy=false;submit.disabled=false;}
  }
  async function history(){
    const host=el('purchase-list'),uid=state.user?.id,version=++historyVersion;
    host.replaceChildren();if(!uid)return;
    host.textContent='Hämtar order…';
    try{
      const rows=await rpc('my_orders',{p_offset:historyPage*25});
      if(version!==historyVersion||uid!==state.user?.id)return;
      host.replaceChildren();
      for(const o of rows){
        const box=orderCard(o),actions=box.querySelector('.order-history-actions');
        if(o.items[0].role==='Köp'&&['pending_payment','capturing'].includes(o.status)){
          actions.append(button('Kontrollera betalningen',async()=>{const result=await payment('capture',o.id);toast(statuses[result.status]);await history();}));
          if(o.status==='pending_payment'){
            const target=node('div');
            actions.append(button('Fortsätt till PayPal',()=>paypalButtons(target,o.id,()=>history())),target,
              button('Avbryt reservation',async()=>{await payment('cancel',o.id);await history();}));
          }
        }
        if(!actions.childElementCount)actions.remove();
        host.append(box);
      }
      if(!rows.length)host.append(node('p','Inga beställningar på denna sida.'));
      pager(host,historyPage,rows.length,async n=>{historyPage=n;await history();});
      const stats=await rpc('my_order_totals');
      if(version===historyVersion&&uid===state.user?.id){el('stat-bought').textContent=money(stats.value);el('stat-saved').textContent=money(stats.saved);}
    }catch(e){if(version===historyVersion)host.textContent='Orderhistoriken kunde inte hämtas.';}
  }
  function leaveAdmin(){
    ++adminVersion;
    window.passitonDelivery?.clear();
    if(review.parentNode===el('trade-tools'))reviewHome.append(review);
    if(disputes.parentNode===el('trade-tools')){disputeHome.insertBefore(disputes,disputeAnchor);disputes.classList.remove('active');}
    el('trade-results').replaceChildren();
  }
  function admin(initial='overview'){
    leaveAdmin();section=initial;page=0;
    const tabs=el('trade-tabs'),controls=el('trade-controls'),tools=el('trade-tools');
    tabs.replaceChildren(...Object.entries(sectionNames).map(([k,v])=>{const b=button(v,()=>admin(k));b.setAttribute('aria-pressed',String(section===k));return b;}));
    controls.replaceChildren();tools.replaceChildren();
    if(section==='delivery'){el('trade-results').replaceChildren();const host=node('div');host.className='p03-panel';tools.append(host);window.passitonDelivery.mount(host,true,'review');return;}
    if(section==='disputes'){const host=node('div');host.className='p03-panel';tools.append(host);window.passitonDelivery.mount(host,true,'cases');}
    if(section==='disputes'){tools.append(disputes);disputes.classList.add('active');window.passitonLoadDisputes();}
    if(section==='listings'){tools.append(review);window.passitonListingManagement.refresh();}
    const search=node('input');search.type='search';search.placeholder='Sök';search.setAttribute('aria-label','Sök i '+sectionNames[section]);
    const filter=node('select');filter.setAttribute('aria-label','Statusfilter');
    const filters=section==='disputes'?['open','escalated','resolved','risk']:section==='orders'?['pending_payment','capturing','processing','completed','succeeded','failed','cancelled','refunded','risk','legacy','dispute']:section==='listings'?['pending','passed','supplement','approved','rejected','expired','risk']:['pending_payment','capturing','processing','succeeded','failed','cancelled','refunded','risk'];
    filter.add(new Option('Alla statusar',''));for(const value of filters)filter.add(new Option(statuses[value]||({legacy:'Äldre demoorder',dispute:'Aktiv dispyt'})[value],value));
    const from=node('input'),to=node('input');from.type=to.type='date';from.setAttribute('aria-label','Från datum');to.setAttribute('aria-label','Till datum');
    if(section!=='overview'){
      controls.append(search);
      if(['orders','payments','listings','disputes'].includes(section))controls.append(filter);
      if(['orders','payments'].includes(section))controls.append(from,to);
      controls.append(button('Sök',()=>{page=0;return load();}));
      search.onkeydown=e=>{if(e.key==='Enter'){page=0;load();}};
    }
    async function load(){
      const version=++adminVersion,uid=state.user?.id,host=el('trade-results');host.textContent='Hämtar…';
      try{
        const rows=await rpc('admin_trade_page',{p_section:['legacy','dispute'].includes(filter.value)?'legacy':section,p_search:search.value,p_filter:filter.value,p_from:from.value||null,p_to:to.value||null,p_offset:page*25});
        if(version!==adminVersion||uid!==state.user?.id)return;
        host.replaceChildren();
        let listTarget=host;
        host.classList.toggle('trade-card-grid',['orders','disputes'].includes(section));
        if(section==='disputes'){
          const heading=node('div');heading.className='trade-list-heading';
          heading.append(node('h2','Äldre demoärenden'),node('p','Tidigare demoorder och dispyter visas här.'));
          host.append(heading);
        }
        if(section==='listings'){
          const all=node('details');all.className='admin-all-listings';all.append(node('summary','Alla annonser och administrativa åtgärder'));
          host.append(all);listTarget=all;
        }
        let recent=null;
        for(const row of rows){
          if(section==='overview'&&!row.section){
            const overview=node('div');overview.className='admin-overview';
            const tasks=[['Annonsgranskning',row.listings,'listings'],['Betalda ordrar under behandling',row.awaiting_final_balance_check,'orders'],['Eskalerade demoärenden',row.escalated,'disputes'],['Betalningar att följa upp',Number(row.capturing||0)+Number(row.errors||0),'payments'],['Riskärenden',row.risks,'risk']];
            for(const [label,count,target] of tasks){const link=button(label+' · '+count,()=>admin(target));link.classList.add('admin-task');overview.append(link);}
            const settings=node('details');settings.className='admin-settings';settings.append(node('summary','Inställningar'));
            settings.append(node('p','Reservationstid: '+row.reservation_minutes+' minuter'),button('Ändra reservationstid',async()=>{
              const minutes=window.prompt('Reservationstid för nya beställningar (1–120 minuter)',String(row.reservation_minutes));
              if(minutes===null)return;const reason=window.prompt('Motivering till ändringen');if(!reason)return;
              await rpc('admin_trade_action',{p_subject:null,p_action:'reservation_minutes',p_reason:minutes+': '+reason});await load();
            }));host.append(overview,settings);continue;
          }
          if(section==='overview'&&row.section){
            if(!recent){recent=node('details');recent.className='admin-recent';recent.append(node('summary','Senaste händelser'));host.append(recent);}
            const line=node('div');line.className='admin-recent-line';line.append(node('span',row.title||'Händelse'),button('Öppna '+sectionNames[row.section],()=>admin(row.section)));recent.append(line);continue;
          }
          const title=row.title||row.action||row.event||'Granskning';
          const box=node('details');box.className='lm-item admin-result';
          const cardStyle=['orders','disputes'].includes(section);
          if(cardStyle)box.classList.add('trade-result-card');
          const summary=node('summary');
          const stateLabel=row.order_status||row.status||row.payment;
          if(cardStyle){
            const top=node('div');top.className='lm-row';
            const lead=node('div');lead.append(node('strong',title),node('p',section==='orders'?'Beställning':'Demoärende'));
            top.append(lead);
            if(stateLabel){const tag=node('span',statuses[stateLabel]||stateLabel);tag.className='lm-tag';top.append(tag);}
            summary.append(top);
            const facts=node('div');facts.className='lm-row lm-controls delivery-card-facts';
            if(row.amount!=null){const amount=node('span');amount.append(node('small','Belopp '),node('strong',money(row.amount)));facts.append(amount);}
            if(row.date){const date=node('span');date.append(node('small',section==='orders'?'Beställd ':'Öppnad '),node('strong',new Date(row.date).toLocaleDateString('sv-SE')));facts.append(date);}
            if(row.priority){const priority=node('span',row.priority);priority.className='delivery-case-tag';facts.append(priority);}
            summary.append(facts);
          }else{
            summary.append(node('strong',title));
            if(stateLabel)summary.append(node('span',statuses[stateLabel]||stateLabel));
          }
          box.append(summary);
          const actionHost=cardStyle?node('div'):box;
          if(cardStyle){actionHost.className='trade-result-detail';box.append(actionHost);}
          else{const brief=node('p');brief.className='admin-result-brief';brief.textContent=[row.brand,row.amount!=null?money(row.amount):null,row.date?new Date(row.date).toLocaleDateString('sv-SE'):null].filter(Boolean).join(' · ');box.append(brief);}
          const more=node('details');more.className='admin-technical';more.append(node('summary','Tekniska detaljer'),display(row));actionHost.append(more);
          if(section==='overview'){
            if(row.section)actionHost.append(button('Öppna '+sectionNames[row.section],()=>admin(row.section)));}
          if(section==='disputes'){actionHost.append(button('Öppna ärendet',()=>window.passitonOpenLegacyOrder(row.id)));}
          else if(['legacy','dispute'].includes(filter.value)){
            actionHost.append(button('Visa äldre order och ärende',async()=>{admin('disputes');await window.passitonOpenLegacyOrder(row.id);}));
          }else if(['orders','payments'].includes(section)){
            actionHost.append(button('Visa orderdetaljer',async()=>{const data=await rpc('admin_order_detail',{p_order:row.id});if(version===adminVersion)actionHost.append(display(data));}));
          }
          const options=['legacy','dispute'].includes(filter.value)?[]:section==='users'?['block_buy','allow_buy','block_sell','allow_sell','block_offer','allow_offer','risk_open','risk_urgent','user_note']:
            section==='risk'&&row.type==='miss'?['reverse_miss']:section==='risk'&&row.type==='case'&&row.status==='open'?['risk_close']:section==='listings'&&row.status==='active'?['pause_listing','risk_listing']:
            ['orders','payments'].includes(section)?['note','risk_order',...(row.order_status==='pending_payment'?['cancel']:row.order_status==='capturing'?['reconcile']:row.provider==='paypal_sandbox'&&row.payment==='succeeded'?['refund']:[])]:[];
          for(const action of options)actionHost.append(button(actions[action],async()=>{
            const reason=window.prompt(actions[action]+' – ange en intern motivering');if(!reason)return;
            if(['refund','reconcile'].includes(action)){const result=await payment(action,row.id,reason);toast(statuses[result.status]||result.status);}else await rpc('admin_trade_action',{p_subject:row.id,p_action:action,p_reason:reason});await load();
          }));
          listTarget.append(box);
        }
        if(!rows.length)listTarget.append(node('p','Inga träffar.'));
        if(section!=='overview'){
          const pagination=node('div');pagination.className='trade-pagination';listTarget.append(pagination);
          pager(pagination,page,rows.length,async n=>{page=n;await load();});
        }
      }catch(e){if(version===adminVersion)host.textContent='Kunde inte läsa vyn. '+e.message;}
    }
    load();
  }
  function reset(){
    window.passitonDelivery?.clear();++historyVersion;historyPage=0;el('order-paypal-buttons').replaceChildren();leaveAdmin();window.passitonResetDisputes?.();state.lastOrder=null;state.checkoutItems=[];state.offerCheckoutId=null;
    el('purchase-list').replaceChildren();el('confirmation-copy').textContent='';el('confirmation-order-number').textContent='';el('stat-bought').textContent=el('stat-saved').textContent='0 kr';
  }
  window.passitonOrders={begin(){el('order-paypal-buttons').replaceChildren();el('checkout-form').querySelector('[type=submit]').hidden=false;},checkout,history,admin,leaveAdmin,reset};
})();
