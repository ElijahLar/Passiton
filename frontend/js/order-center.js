/* Participant order reads and the administration dialog share the server's order projection. */
(() => {
  const el=id=>document.getElementById(id);
  const sectionNames={overview:'Översikt',orders:'Order',payments:'Betalningar',disputes:'Dispyter',listings:'Annonsgranskning',users:'Användare',risk:'Riskärenden',audit:'Händelselogg'};
  const labels={reservation_minutes:'Reservationstid i minuter',number:'Ordernummer',status:'Status',order_status:'Orderstatus',payment:'Betalning',amount:'Belopp',price:'Pris',fee:'Avgift',brand:'Företag',face_value:'Värde',value:'Värde',created:'Skapad',created_at:'Skapad',updated_at:'Uppdaterad',date:'Datum',time:'Tid',total:'Summa',currency:'Valuta',delivery:'Leverans',role:'Roll',alias:'Motpart',items:'Orderrader',events:'Händelser',event:'Händelse',mode:'Läge',transaction:'Betalning',provider:'Leverantör',buyer:'Köpare',seller:'Säljare',listing:'Annons',checks:'Saldokontroller',reservations:'Reservationer',expires_at:'Reservation till',released_at:'Reservation avslutad',operations:'Betalningsåtgärder',payout_status:'Utbetalning',seller_contact:'Säljarens kontakt',buyer_contact:'Köparens kontakt',seller_amount:'Beräknat säljarbelopp',assignee:'Ansvarig',priority:'Prioritet',category:'Kategori',turnover:'Testomsättning',declined:'Nekade betalningar',escalated:'Eskalerade dispyter',notes:'Interna anteckningar',identity:'Identitet',restrictions:'Begränsningar',purchases:'Köp',sales:'Försäljningar',cases:'Ärenden',listings:'Annonser',risks:'Riskärenden',errors:'Tekniska fel',pending:'Väntar på betalning',paid:'Godkända betalningar',action:'Åtgärd',reason:'Motivering',account:'Konto',actor:'Utförd av',photo:'Fotogranskning',balance:'Saldokontroll',title:'Beskrivning'};
  const statuses={not_enabled:'Ej aktiverad',pending_payment:'Väntar på betalning',processing:'Behandlas',cancelled:'Avbruten',failed:'Misslyckad',succeeded:'Godkänd i testläge',escalated:'Eskalerad',resolved:'Avslutad',refunded:'Återbetald i testläge',awaiting_final_balance_check:'Leverans ej aktiverad i testläge',not_ready:'Leverans ej påbörjad',pending:'Väntar',technical_error:'Tekniskt fel',reserved:'Reserverad',paid:'Betald i testläge',expired:'Utgången',passed:'Godkänd',approved:'Godkänd',rejected:'Avslagen',supplement:'Komplettering krävs',risk:'Riskmarkerad',open:'Öppet',closed:'Avslutat'};
  const actions={risk_listing:'Öppna riskärende för annons',risk_order:'Öppna riskärende för order',risk_urgent:'Öppna högprioriterat riskärende',reverse_miss:'Återkalla betalningsmiss',cancel:'Avbryt order',refund:'Återbetala i testläge',note:'Intern anteckning',block_buy:'Stoppa köp',allow_buy:'Tillåt köp',block_sell:'Stoppa annonser',allow_sell:'Tillåt annonser',block_offer:'Stoppa prisförslag',allow_offer:'Tillåt prisförslag',risk_open:'Öppna riskärende',risk_close:'Avsluta riskärende',pause_listing:'Pausa annons',create_fixture:'Skapa syntetiskt testkort åt kontot'};
  let reservedId=null;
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
  function pager(host,current,count,change){
    const prev=button('Föregående',()=>change(current-1));prev.disabled=current===0;
    const next=button('Nästa',()=>change(current+1));next.disabled=count<25;
    host.append(prev,node('span',' Sida '+(current+1)+' '),next);
  }
  const provider={reserve:(ids,key,offer)=>rpc('start_checkout',{p_listings:ids,p_request:key,p_offer:offer}),confirm:(id,result)=>rpc('mock_checkout',{p_order:id,p_result:result}),detail:id=>rpc('order_detail',{p_order:id})};
  async function checkout(){
    if(state.checkoutBusy)return;
    if(!state.user){state.pendingNavigation='checkout';navTo('dashboard');return;}
    const user=state.user.id,items=state.checkoutItems.slice();
    const ids=items.map(i=>i.listingId).sort();
    const key='passiton-checkout:'+user+':'+ids.join(',')+':'+(state.offerCheckoutId||'');
    const token=sessionStorage.getItem(key)||crypto.randomUUID();sessionStorage.setItem(key,token);
    const submit=el('checkout-form').querySelector('[type=submit]');
    state.checkoutBusy=true;submit.disabled=true;
    try{
      const id=await provider.reserve(ids,token,state.offerCheckoutId);
      if(state.user?.id!==user)return;
      if(reservedId!==id){
        const preview=await provider.detail(id);
        if(state.user?.id!==user)return;
        if(preview.status==='pending_payment'){
          reservedId=id;submit.textContent='Bekräfta testbetalning';
          el('checkout-total').textContent=money(preview.total);
          el('checkout-feedback').textContent='Reserverad till '+new Date(preview.expires_at).toLocaleTimeString('sv-SE')+'. Kontrollera summan och bekräfta testbetalningen.';
          return;
        }
      }
      const result=await provider.confirm(id,el('mock-result').value);
      if(state.user?.id!==user)return;
      if(result==='technical_error'){el('checkout-feedback').textContent='Tekniskt fel. Reservationen finns kvar. Välj ett resultat och försök igen.';return;}
      if(result!=='processing'){reservedId=null;submit.textContent='Reservera testkort';sessionStorage.removeItem(key);el('checkout-feedback').textContent=statuses[result]+'. Testbetalningen har inte genomförts.';return;}
      const order=await provider.detail(id);
      if(state.user?.id!==user)return;
      sessionStorage.removeItem(key);
      reservedId=null;submit.textContent='Reservera testkort';
      state.lastOrder={orderNumber:order.number,summary:order.items.map(i=>i.brand+' '+money(i.price)).join(', ')+' · Totalt '+money(order.total)+' · Betald i testläge.'};
      if(state.checkoutFromCart){state.cart=state.cart.filter(i=>!ids.includes(i.listingId));localStorage.setItem('passiton-cart',JSON.stringify(state.cart));}
      state.checkoutItems=[];state.offerCheckoutId=null;updateBag();navTo('order-complete');
      await refreshMarketplaceListings();
    }catch(e){if(state.user?.id===user)el('checkout-feedback').textContent=e.message||'Beställningen kunde inte genomföras.';}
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
        const box=entry(o.number+' · '+o.items[0].role+' · '+money(o.total)+' · '+statuses[o.status],o);
        if(o.status==='pending_payment'&&o.items[0].role==='Köp'){
          const result=node('select');result.setAttribute('aria-label','Testbetalningsresultat');
          for(const option of el('mock-result').options)result.add(new Option(option.textContent,option.value));
          box.append(result,button('Slutför testbetalningen',async()=>{
            const status=await provider.confirm(o.id,result.value);
            toast(statuses[status]||status);await history();await refreshMarketplaceListings();
          }));
        }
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
    if(review.parentNode===el('trade-tools'))reviewHome.append(review);
    if(disputes.parentNode===el('trade-tools')){disputeHome.insertBefore(disputes,disputeAnchor);disputes.classList.remove('active');}
    el('trade-results').replaceChildren();
  }
  function admin(initial='overview'){
    leaveAdmin();section=initial;page=0;
    const tabs=el('trade-tabs'),controls=el('trade-controls'),tools=el('trade-tools');
    tabs.replaceChildren(...Object.entries(sectionNames).map(([k,v])=>{const b=button(v,()=>admin(k));b.setAttribute('aria-pressed',String(section===k));return b;}));
    controls.replaceChildren();tools.replaceChildren();
    if(section==='disputes'){tools.append(disputes);disputes.classList.add('active');window.passitonLoadDisputes();}
    if(section==='listings'){tools.append(review);window.passitonListingManagement.refresh();}
    const search=node('input');search.type='search';search.placeholder='Sök';search.setAttribute('aria-label','Sök i '+sectionNames[section]);
    const filter=node('select');filter.setAttribute('aria-label','Statusfilter');
    const filters=section==='disputes'?['open','escalated','resolved','risk']:section==='orders'?['pending_payment','processing','succeeded','failed','cancelled','refunded','risk','legacy','dispute']:section==='listings'?['pending','passed','supplement','approved','rejected','expired','risk']:['pending_payment','processing','succeeded','failed','cancelled','refunded','risk'];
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
        for(const row of rows){
          const box=entry(row.title||row.action||row.event||'Granskning',row);
          if(section==='overview'){
            box.open=!row.section;
            if(!row.section)box.append(button('Ändra reservationstid',async()=>{
              const minutes=window.prompt('Reservationstid för nya beställningar (1–120 minuter)',String(row.reservation_minutes));
              if(minutes===null)return;
              const reason=window.prompt('Motivering till ändringen');if(!reason)return;
              await rpc('admin_trade_action',{p_subject:null,p_action:'reservation_minutes',p_reason:minutes+': '+reason});await load();
            }));if(row.section)box.append(button('Öppna '+sectionNames[row.section],()=>admin(row.section)));}
          if(section==='disputes'){box.append(button('Öppna ärendet',()=>window.passitonOpenLegacyOrder(row.id)));}
          else if(['legacy','dispute'].includes(filter.value)){
            box.append(button('Visa äldre order och ärende',async()=>{admin('disputes');await window.passitonOpenLegacyOrder(row.id);}));
          }else if(['orders','payments'].includes(section)){
            box.append(button('Visa orderdetaljer',async()=>{const data=await rpc('admin_order_detail',{p_order:row.id});if(version===adminVersion)box.append(display(data));}));
          }
          const options=['legacy','dispute'].includes(filter.value)?[]:section==='users'?['block_buy','allow_buy','block_sell','allow_sell','block_offer','allow_offer','risk_open','risk_urgent','create_fixture']:
            section==='risk'&&row.type==='miss'?['reverse_miss']:section==='risk'&&row.type==='case'&&row.status==='open'?['risk_close']:section==='listings'&&row.status==='active'?['pause_listing','risk_listing']:
            ['orders','payments'].includes(section)?['note','risk_order',...(row.order_status==='pending_payment'?['cancel']:row.payment==='succeeded'?['refund']:[])]:[];
          for(const action of options)box.append(button(actions[action],async()=>{
            const reason=window.prompt(actions[action]+' – ange en intern motivering');if(!reason)return;
            await rpc('admin_trade_action',{p_subject:row.id,p_action:action,p_reason:reason});await load();
          }));
          host.append(box);
        }
        if(!rows.length)host.append(node('p','Inga träffar.'));
        if(section!=='overview')pager(host,page,rows.length,async n=>{page=n;await load();});
      }catch(e){if(version===adminVersion)host.textContent='Kunde inte läsa vyn. '+e.message;}
    }
    load();
  }
  function reset(){
    ++historyVersion;historyPage=0;reservedId=null;leaveAdmin();window.passitonResetDisputes?.();state.lastOrder=null;state.checkoutItems=[];state.offerCheckoutId=null;
    el('purchase-list').replaceChildren();el('confirmation-copy').textContent='';el('confirmation-order-number').textContent='';el('stat-bought').textContent=el('stat-saved').textContent='0 kr';
  }
  window.passitonOrders={begin(){reservedId=null;el('checkout-form').querySelector('[type=submit]').textContent='Reservera testkort';},checkout,history,admin,leaveAdmin,reset};
})();
