const sandbox = 'https://api-m.sandbox.paypal.com';

export async function handleOrder(request, env, http = fetch) {
  const origin = request.headers.get('Origin');
  const allowed = new Set((env.PAYPAL_SANDBOX_ALLOWED_ORIGINS || 'http://localhost:8000,http://127.0.0.1:8000').split(',').map(s => s.trim()));
  // The local review server uses 8765 even when the shared sandbox secret only lists 8000.
  allowed.add('http://localhost:8765');
  allowed.add('http://127.0.0.1:8765');
  const headers = {'Content-Type':'application/json', 'Vary':'Origin',
    'Access-Control-Allow-Headers':'authorization, apikey, content-type, x-client-info',
    'Access-Control-Allow-Methods':'POST, OPTIONS'};
  const reply = (body, status = 200) => Response.json(body, {status, headers});
  if (origin && !allowed.has(origin)) return reply({error:'Otillåtet ursprung'},403);
  if (origin) headers['Access-Control-Allow-Origin'] = origin;
  if (request.method === 'OPTIONS') return new Response(null,{status:204,headers});
  if (request.method !== 'POST') return reply({},405);
  if (env.PAYPAL_SANDBOX_ENABLED !== 'true') return reply({error:'Sandbox är avstängd'},503);
  const auth = request.headers.get('Authorization');
  if (!auth?.startsWith('Bearer ')) return reply({},401);
  let recordError;
  try {
    const key = env.SUPABASE_SERVICE_ROLE_KEY;
    const userResponse = await http(env.SUPABASE_URL+'/auth/v1/user',{headers:{apikey:key,Authorization:auth}});
    if (!userResponse.ok) return reply({},401);
    const {id:user} = await userResponse.json();
    const {action,order,reason} = await request.json();
    if (action === 'config') return reply({clientId:env.PAYPAL_SANDBOX_CLIENT_ID});
    if (!['create','capture','cancel','refund','reconcile'].includes(action) || !/^[0-9a-f-]{36}$/i.test(order)) return reply({},400);
    const step = async (operation, ref = null) => {
      const res = await http(env.SUPABASE_URL+'/rest/v1/rpc/paypal_order_step',{method:'POST',
        headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},
        body:JSON.stringify({p_actor:user,p_order:order,p_step:action==='reconcile'?'admin_'+operation:operation,p_ref:ref,p_reason:reason||null})});
      if (!res.ok) throw Error('Orderåtgärden nekades');
      return res.json();
    };
    let row = await step(action === 'refund' ? 'refund_read' : action === 'cancel' ? 'cancel' : 'read');
    if (action === 'cancel' || ['refunded','cancelled','failed'].includes(row.status) || (['processing','completed'].includes(row.status) && action!=='refund')) return reply({status:row.status});
    recordError = () => step('error');
    const oauth = await http(sandbox+'/v1/oauth2/token',{method:'POST',headers:{Authorization:'Basic '+btoa(env.PAYPAL_SANDBOX_CLIENT_ID+':'+env.PAYPAL_SANDBOX_CLIENT_SECRET),'Content-Type':'application/x-www-form-urlencoded'},body:'grant_type=client_credentials'});
    if (!oauth.ok) throw Error('PayPal-inloggningen misslyckades');
    const {access_token} = await oauth.json();
    const api = async (path, body, operation) => {
      const response = await http(sandbox+path,{method:body?'POST':'GET',headers:{Authorization:'Bearer '+access_token,'Content-Type':'application/json',Prefer:'return=representation',
        ...(body?{'PayPal-Request-Id':order+operation}:{})},body:body?JSON.stringify(body):undefined});
      const data = await response.json();
      if (!response.ok) {
        if (operation==='c' && response.status===422 && data.details?.some(d=>d.issue==='INSTRUMENT_DECLINED')) return {declined:true};
        throw Error('PayPal kunde inte bekräfta åtgärden');
      }
      return data;
    };
    const amount = {currency_code:'SEK',value:Number(row.total).toFixed(2)};
    if (action==='create') {
      if (!row.paypal && row.status==='pending_payment') {
        const created = await api('/v2/checkout/orders',{intent:'CAPTURE',purchase_units:[{custom_id:order,invoice_id:row.number,amount}]},'o');
        row = await step('bind',created.id);
      }
      return reply({paypal:row.paypal,status:row.status});
    }
    if (action==='refund') {
      const refund = row.refund ? await api('/v2/payments/refunds/'+encodeURIComponent(row.refund)) :
        await api('/v2/payments/captures/'+encodeURIComponent(row.capture)+'/refund',{amount},'r');
      if (!refund.id || refund.amount?.currency_code!=='SEK' || Number(refund.amount.value)!==Number(row.total)) throw Error('Avvikande återbetalning');
      row=await step(refund.status==='COMPLETED'?'refunded':'refund_reference',refund.id);
      return reply({status:row.status==='refunded'?'refunded':'refund_'+refund.status});
    }
    if (!row.paypal && row.status==='pending_payment') return reply({status:row.status});
    if (!row.paypal) throw Error('PayPal-order saknas');
    const path='/v2/checkout/orders/'+encodeURIComponent(row.paypal);
    let remote=await api(path);
    function unit(data) {
      const u=data.purchase_units?.[0];
      if(data.id!==row.paypal || data.purchase_units?.length!==1 || u.custom_id!==order ||
        u.amount?.currency_code!=='SEK' || Number(u.amount.value)!==Number(row.total)) throw Error('Avvikande betalningsuppgifter');
      return u;
    }
    unit(remote);
    if (remote.status==='APPROVED') {
      row=await step('capture');
      if (row.status!=='capturing') return reply({status:row.status});
      remote=await api(path+'/capture',{},'c');
      if (remote.declined) return reply({status:(await step('failed')).status});
      remote=await api(path);
    }
    const captures=unit(remote).payments?.captures||[];
    const capture=captures[0];
    if (captures.length===1 && capture.id && capture.amount?.currency_code==='SEK' && Number(capture.amount.value)===Number(row.total)) {
      if (remote.status==='COMPLETED' && capture.status==='COMPLETED') row=await step('paid',capture.id);
      if (['DECLINED','DENIED','FAILED'].includes(capture.status)) row=await step('failed');
    }
    if(remote.status==='VOIDED') row=await step(row.status==='capturing'?'failed':'cancel');
    return reply({status:row.status});
  } catch {
    if (recordError) await recordError().catch(()=>{});
    return reply({error:'Åtgärden kunde inte bekräftas. Kontrollera ordern och försök igen.'},409);
  }
}
