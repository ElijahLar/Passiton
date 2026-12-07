import test from 'node:test';
import assert from 'node:assert/strict';
import {handleOrder} from '../backend/supabase/functions/paypal-orders/handler.mjs';

const order='12345678-1234-1234-1234-123456789abc';
const env={SUPABASE_URL:'https://db.example',PAYPAL_SANDBOX_ENABLED:'true',PAYPAL_SANDBOX_CLIENT_ID:'client',PAYPAL_SANDBOX_CLIENT_SECRET:'secret'};
test('allows the local review server to complete CORS preflight',async()=>{
  const configured={...env,PAYPAL_SANDBOX_ALLOWED_ORIGINS:'http://localhost:8000'};
  for(const origin of ['http://localhost:8765','http://127.0.0.1:8765']){
    const response=await handleOrder(new Request('https://fn.example',{method:'OPTIONS',headers:{Origin:origin}}),configured);
    assert.equal(response.status,204);
    assert.equal(response.headers.get('Access-Control-Allow-Origin'),origin);
  }
  const blocked=await handleOrder(new Request('https://fn.example',{method:'OPTIONS',headers:{Origin:'https://untrusted.example'}}),configured);
  assert.equal(blocked.status,403);
  assert.equal(blocked.headers.get('Access-Control-Allow-Origin'),null);
});
function flow({remoteStatus='APPROVED',captureStatus='COMPLETED',value='85.00',action='capture',status='pending_payment',badUser=false}={}){
  const steps=[],calls=[];
  const amount={currency_code:'SEK',value};
  const row={number:'PI-2026-1',status,total:85,paypal:action==='create'?null:'ORDER',capture:'CAP'};
  let captured=false;
  const http=async(url,opts={})=>{
    calls.push([url,opts]);
    if(url.endsWith('/auth/v1/user'))return Response.json({id:'buyer'},{status:badUser?401:200});
    if(url.includes('/rpc/')){
      const {p_step,p_actor,p_ref}=JSON.parse(opts.body);assert.equal(p_actor,'buyer');steps.push(p_step);
      if(p_step==='capture')row.status='capturing';
      if(p_step==='paid')row.status='processing';
      if(p_step==='refunded')row.status='refunded';
      if(p_step==='bind')row.paypal=p_ref;
      return Response.json(row);
    }
    if(url.endsWith('/token'))return Response.json({access_token:'token'});
    if(url.endsWith('/orders'))return Response.json({id:'ORDER'});
    if(url.endsWith('/refund'))return Response.json({id:'REF',status:'COMPLETED',amount});
    if(url.endsWith('/capture')){captured=true;return Response.json({});}
    return Response.json({id:'ORDER',status:captured?'COMPLETED':remoteStatus,
      purchase_units:[{custom_id:order,amount,payments:{captures:captured?[{id:'CAP',amount,status:captureStatus}]:[]}}]});
  };
  const request=new Request('https://fn.example',{method:'POST',headers:{Authorization:'Bearer jwt'},body:JSON.stringify({action,order,amount:'0.01',reason:'Test'})});
  return handleOrder(request,env,http).then(async response=>({code:response.status,result:await response.json(),steps,calls}));
}
test('creates provider order using stored amount and reference',async()=>{
  const {calls,steps}=await flow({action:'create'});
  const payload=JSON.parse(calls.find(([url])=>url.endsWith('/orders'))[1].body);
  assert.deepEqual(payload.purchase_units,[{custom_id:order,invoice_id:'PI-2026-1',amount:{currency_code:'SEK',value:'85.00'}}]);
  assert.deepEqual(steps,['read','bind']);
});
test('requires verified completed capture',async()=>{
  assert.deepEqual((await flow()).steps,['read','capture','paid']);
  assert.deepEqual((await flow({captureStatus:'PENDING'})).steps,['read','capture']);
  assert.deepEqual((await flow({remoteStatus:'CREATED'})).steps,['read']);
  assert.deepEqual((await flow({value:'1.00'})).steps,['read','error']);
});
test('authenticated admin refund is recorded after provider response',async()=>{
  assert.deepEqual((await flow({action:'refund',status:'processing'})).steps,['refund_read','refunded']);
});
test('unauthenticated request cannot reach an order or PayPal',async()=>{
  const {code,calls}=await flow({badUser:true});assert.equal(code,401);assert.equal(calls.length,1);
});
