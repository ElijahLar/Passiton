/* Patch 03 — paid order items, final review and private case threads. */
(() => {
  const el=id=>document.getElementById(id);
  const rpc=async(name,args={})=>{const {data,error}=await authClient.rpc(name,args);if(error)throw error;return data;};
  const node=(tag,text)=>{const n=document.createElement(tag);if(text!=null)n.textContent=text;return n;};
  const labels={awaiting_final_balance_check:'Väntar på slutlig saldokontroll',delivered:'Levererat · kontrollperiod',disputed:'Dispyt pågår',completed:'Slutfört',refund_required:'Återbetalning inväntas',refunded:'Återbetalat',open:'Öppen',escalated:'Eskalerad',resolved:'Avslutad',on_hold:'Pausad',simulated_released:'Simulerad utbetalning',not_enabled:'Ej aktiverad',cancelled:'Avbruten'};
  const roles={buyer:'Köpare',seller:'Säljare',admin:'PassItOn',system:'System'};
  const reasons={invalid_code:'Koden fungerar inte',wrong_balance:'Fel saldo',expired:'Utgånget kort',not_received:'Presentkort saknas',other:'Annat problem'};
  const status=v=>labels[v]||v;
  let generation=0;
  function clear(){generation++;document.querySelectorAll('.p03-panel').forEach(n=>n.replaceChildren());}
  function mount(host,admin=false,filter='all'){
    if(!host)return;
    const uid=state.user?.id, version=++generation;
    host.replaceChildren();
    if(!uid)return;
    const current=()=>version===generation&&state.user?.id===uid&&host.isConnected;
    const section=node('section');section.className='listing-management p03-orders';
    const title=node('h2',admin?(filter==='cases'?'PayPal-dispyter':'Slutkontroll och leverans'):'Dina presentkort');
    const header=node('div');header.className='lm-header';
    const intro=node('div');intro.append(title,node('p',admin?'Granska kort och hantera ärenden från PayPal Sandbox.':'Följ dina köp och försäljningar samt eventuella dispyter.'));
    header.append(intro);
    const tools=node('div');tools.className='dispute-actions';
    const result=node('div');result.className='delivery-grid';
    const feedback=node('p');feedback.setAttribute('role','status');
    let page=0,search='',busy=false,request=0;
    const button=(label,fn)=>{const b=node('button',label);b.type='button';b.className='secondary-cta inline-cta';b.onclick=async()=>{if(busy||!current())return;busy=true;b.disabled=true;feedback.textContent='';try{await fn();}catch(e){if(current())feedback.textContent=e.message||'Åtgärden misslyckades';}finally{busy=false;b.disabled=false;}};return b;};
    const promptText=(label)=>{const v=window.prompt(label);return v===null?null:v.trim();};
    const refresh=async()=>{if(current())await load();};
    tools.append(button('Uppdatera',refresh));
    if(admin){const field=node('input');field.type='search';field.placeholder='Ordernummer eller företag';field.setAttribute('aria-label','Sök order');tools.append(field,button('Sök',async()=>{search=field.value;page=0;await load();}));}
    section.append(header,tools,feedback,result);
    host.append(section);
    const action=async(name,args)=>{await rpc(name,args);await refresh();};
    const secret=async(row,box,asAdmin)=>{
      const uidAtClick=state.user?.id;
      const existing=box.querySelector('.p03-secret');
      if(existing){existing.remove();box.querySelector('[data-secret-toggle]').textContent=asAdmin?'Visa kod för slutkontroll':'Visa presentkortskod och PIN';return;}
      const data=await rpc('order_delivery_credentials',{p_item:row.id,p_admin:asAdmin});
      if(!current()||state.user?.id!==uidAtClick||!box.isConnected)return;
      const p=node('div');p.className='p03-secret';
      const copy=(label,value)=>{const line=node('div');line.className='p03-secret-line';line.append(node('span',label),node('strong',value));const copied=node('span');copied.setAttribute('role','status');line.append(button('Kopiera '+label,async()=>{await navigator.clipboard.writeText(value);copied.textContent='Kopierad';setTimeout(()=>{if(copied.isConnected)copied.textContent='';},2500);}),copied);p.append(line);};
      copy('Kod',data.code);if(data.pin)copy('PIN',data.pin);
      box.querySelector('[data-secret-toggle]').textContent='Dölj kod';box.append(p);
    };
    async function thread(row,hostThread,offset=0){
      const c=row.case;
      const data=await rpc('order_case_thread',{p_case:c.id,p_offset:offset});
      if(!current()||!hostThread.isConnected)return;
      hostThread.replaceChildren();
      const messages=node('div');messages.className='dispute-messages';messages.setAttribute('role','log');
      for(const m of data||[]){
        const b=node('div');b.className='dispute-bubble '+(m.role==='system'?'system':m.own?'own':'other');
        b.append(node('small',roles[m.role]+' · '+new Date(m.created_at).toLocaleString('sv-SE')),node('p',m.body));
        if(m.evidence_path)b.append(button('Visa privat bildbevis',async()=>{
          const {data,error}=await authClient.storage.from('passiton-order-evidence').createSignedUrl(m.evidence_path,60);
          if(error)throw error;if(current())window.open(data.signedUrl,'_blank','noopener,noreferrer');
        }));
        messages.append(b);
      }
      hostThread.append(messages);
      if(offset>0)hostThread.append(button('Nyare meddelanden',()=>thread(row,hostThread,Math.max(0,offset-100))));
      if(data?.length===100)hostThread.append(button('Äldre meddelanden',()=>thread(row,hostThread,offset+100)));
      hostThread.append(button('Uppdatera konversation',()=>thread(row,hostThread,0)));
      if(c.can_post){
        const body=node('textarea');body.maxLength=2000;body.rows=3;body.placeholder='Skriv ett meddelande (inga koder eller PIN)';
        const file=node('input');file.type='file';file.accept='image/jpeg,image/png,image/webp';file.setAttribute('aria-label','Privat bildbevis, max 3 MB');
        const composer=node('div');composer.className='p03-composer';composer.append(body,file,node('small','Dölj personuppgifter och presentkortskoder i bilder. Max 3 MB.'));hostThread.append(composer);
        composer.append(button('Skicka meddelande',async()=>{
          let path=null;const f=file.files?.[0];
          if(f){
            const ext={'image/jpeg':'jpg','image/png':'png','image/webp':'webp'}[f.type];
            if(!ext||!f.size||f.size>3145728)throw Error('Tillåtna bilder: JPG, PNG, WebP, max 3 MB');
            path=c.id+'/'+crypto.randomUUID()+'.'+ext;
            const {error}=await authClient.storage.from('passiton-order-evidence').upload(path,f,{contentType:f.type,cacheControl:'0',upsert:false});
            if(error)throw error;
          }
          if(!current())return;
          await rpc('order_post_case_message',{p_case:c.id,p_body:body.value.trim(),p_evidence_path:path});
          await thread(row,hostThread);
        }));
      }
    }
    function render(row){
      const box=node('details');box.className='lm-item delivery-card';
      const summary=node('summary');summary.className='delivery-card-summary';
      const top=node('div');top.className='lm-row';
      const lead=node('div');lead.append(node('strong',row.brand+' presentkort'),node('p',(row.role==='buyer'?'Köp':row.role==='seller'?'Försäljning':'Order')+' · '+money(row.price)));
      const badge=node('span',status(row.delivery));badge.className='lm-tag';top.append(lead,badge);
      const facts=node('div');facts.className='lm-row lm-controls delivery-card-facts';
      const fact=(label,value)=>{const item=node('span');item.append(node('small',label+' '),node('strong',value));facts.append(item);};
      fact('Värde',money(row.value));
      const date=row.delivered_at||row.created_at;
      if(date)fact(row.delivered_at?'Levererat':'Beställt',new Date(date).toLocaleDateString('sv-SE'));
      if(row.case){const tag=node('span','Dispyt · '+status(row.case.status));tag.className='delivery-case-tag';facts.append(tag);}
      if(row.review_deadline&&row.delivery==='delivered'){const clock=node('span');clock.dataset.p03Deadline=row.review_deadline;facts.append(clock);}
      summary.append(top,facts);
      box.append(summary);
      const content=node('div');content.className='delivery-card-content';box.append(content);
      const meta=node('p','Giltigt till '+(row.expires_on||'okänt')+' · Order '+row.number);meta.className='delivery-card-meta';content.append(meta);
      const secretHost=node('section');secretHost.className='p03-secret-host';
      if(row.can_review||row.can_reveal)content.append(secretHost);
      if(row.balance_url&&/^https:\/\//i.test(row.balance_url)){
        const link=node('a','Öppna företagets saldokontroll');link.href=row.balance_url;link.target='_blank';link.rel='noopener noreferrer';content.append(link);
      }
      if(row.review_deadline){
        if(row.delivery==='delivered')content.append(node('p','Du kan kontrollera presentkortet och öppna en dispyt under kontrollperioden.'));
      }
      if(row.can_review){
        const reveal=button('Visa kod för slutkontroll',()=>secret(row,secretHost,true));reveal.dataset.secretToggle='';secretHost.append(reveal);
        const reviewForm=node('div');reviewForm.className='delivery-review-form';reviewForm.append(node('h3','Slutkontroll'));
        const amount=node('input');amount.type='number';amount.min='0';amount.step='0.01';amount.placeholder='Kontrollerat saldo';amount.setAttribute('aria-label','Kontrollerat saldo');
        const expiry=node('input');expiry.type='date';expiry.setAttribute('aria-label','Kontrollerad giltighetstid');
        const note=node('textarea');note.maxLength=500;note.placeholder='Motivering utan kortuppgifter';note.setAttribute('aria-label','Motivering');
        reviewForm.append(amount,expiry,note);content.append(reviewForm);
        for(const [decision,label] of [['approve','Godkänn och leverera'],['reject','Neka slutkontroll'],['retry','Kontroll ej möjlig – försök senare']]){
          reviewForm.append(button(label,async()=>{
            if(decision==='approve'&&(!amount.value||!expiry.value))throw Error('Ange faktiskt kontrollerat saldo och giltighetstid');
            if(note.value.trim().length<3)throw Error('Ange motivering');
            if(decision==='approve'&&!confirm('Bekräfta att företagets saldokontroll är genomförd. Koden lämnas ut direkt.'))return;
            await action('order_review_delivery',{p_item:row.id,p_decision:decision,p_amount:amount.value===''?null:Number(amount.value),p_expiry:expiry.value||null,p_reason:note.value.trim()});
          }));
        }
      }
      if(row.can_reveal){const reveal=button('Visa presentkortskod och PIN',()=>secret(row,secretHost,false));reveal.dataset.secretToggle='';secretHost.append(reveal);}
      if(row.can_confirm)content.append(button('Godkänn presentkort',async()=>{if(confirm('Har du kontrollerat saldo och giltighet? Detta avslutar kontrollperioden.'))await action('order_confirm_delivery',{p_item:row.id});}));
      if(row.can_dispute){
        const form=node('details');form.append(node('summary','Öppna en dispyt'));
        const select=node('select');select.setAttribute('aria-label','Anledning');for(const [v,l] of Object.entries(reasons))select.add(new Option(l,v));
        const body=node('textarea');body.minLength=15;body.maxLength=2000;body.placeholder='Beskriv problemet utan kortuppgifter';
        form.append(select,body,button('Starta dispyt',async()=>{if(body.value.trim().length<15)throw Error('Beskriv problemet med minst 15 tecken');await action('order_open_dispute',{p_item:row.id,p_reason:select.value,p_details:body.value.trim()});}));
        content.append(form);
      }
      const c=row.case;
      if(c){
        const caseArea=node('section');caseArea.className='p03-case';caseArea.append(node('h3','Dispyt · '+status(c.status)),node('p',reasons[c.reason]||c.reason));content.append(caseArea);
        const threadHost=node('div');threadHost.className='p03-thread';caseArea.append(threadHost);
        if(c.can_read)caseArea.append(button('Visa konversation',()=>thread(row,threadHost)));
        if(c.can_escalate)content.append(button('Eskalera till PassItOn',()=>action('order_case_action',{p_case:c.id,p_action:'escalate'})));
        else if(c.status==='open'&&!admin)content.append(node('p','Eskalering är möjlig efter säljarens svar eller 24 timmar.'));
        if(c.can_withdraw)content.append(button('Dra tillbaka dispyt',async()=>{if(confirm('Detta godkänner kortet och frigör en simulerad utbetalning.'))await action('order_case_action',{p_case:c.id,p_action:'withdraw'});}));
        if(c.can_resolve)for(const [a,label] of [['release','Beslut till säljarens fördel'],['refund','Beslut till köparens fördel']]){
          content.append(button(label,async()=>{const reason=promptText('Motivera beslutet utan kortuppgifter');if(reason!==null)await action('order_case_action',{p_case:c.id,p_action:a,p_reason:reason});}));
        }
      }
      if(row.can_refund_order)content.append(button('Återbetala hela ordern via PayPal Sandbox',async()=>{
        if(!confirm('Hela ordern återbetalas, inte bara detta kort. Fortsätta?'))return;
        const reason=promptText('Intern motivering');if(reason===null)return;
        const {data,error}=await authClient.functions.invoke('paypal-orders',{body:{action:'refund',order:row.order_id,reason}});
        if(error)throw error;await refresh();if(current())feedback.textContent=status(data.status);
      }));
      if(row.delivery==='refund_required'&&!row.can_refund_order&&admin)content.append(node('p','Delåterbetalning kräver manuell hantering och ingår inte i denna patch.'));
      box.addEventListener('toggle',()=>{if(!box.open){box.querySelector('.p03-secret')?.remove();const toggle=box.querySelector('[data-secret-toggle]');if(toggle)toggle.textContent=row.can_review?'Visa kod för slutkontroll':'Visa presentkortskod och PIN';}});
      return box;
    }
    async function load(){
      const seq=++request;
      result.replaceChildren(node('p','Hämtar presentkort…'));
      try{
        const rows=await rpc('order_delivery_page',{p_admin:admin,p_filter:filter,p_offset:page*25,p_search:search});
        if(!current()||seq!==request)return;
        result.replaceChildren(...(rows||[]).map(render));
        if(!rows?.length)result.append(node('p','Inga presentkort att visa.'));
        if(page>0)result.append(button('Föregående',async()=>{page--;await load();}));
        if(rows?.length===25)result.append(button('Nästa',async()=>{page++;await load();}));
      }catch(e){if(current()&&seq===request)result.textContent='Kunde inte hämta leveranser. '+e.message;}
    }
    load();
  }
  setInterval(()=>{
    document.querySelectorAll('[data-p03-deadline]').forEach(n=>{
      const ms=Math.max(0,Date.parse(n.dataset.p03Deadline)-Date.now());
      const minutes=Math.ceil(ms/60000);
      n.textContent=minutes?'Kontrollperiod kvar: '+Math.floor(minutes/60)+' h '+(minutes%60)+' min':'Kontrollperiod slut – uppdatera ordern';
    });
  },1000);
  window.passitonDelivery={mount,clear};
})();
