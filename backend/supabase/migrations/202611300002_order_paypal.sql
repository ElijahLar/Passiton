begin;
alter table private.payment_transactions drop constraint payment_transactions_provider_check,
 add check(provider in ('mock','paypal_sandbox')), alter provider set default 'paypal_sandbox',
 add column capture_id text unique, add column refund_id text unique;
alter table private.orders drop constraint orders_status_check,
 add check(status in ('pending_payment','capturing','processing','cancelled','failed','refunded'));
revoke all on function public.mock_checkout(uuid,text) from public,anon,authenticated;
create or replace function public.start_checkout(p_listings uuid[],p_request uuid,p_offer uuid default null) returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); ids uuid[]; o private.orders; l public.gift_card_listings; bid public.price_offers; price numeric; until_at timestamptz:=now()+make_interval(mins=>(select reservation_minutes from private.verification_settings));
begin
 if not private.trade_allowed(u,'buy') or p_request is null or coalesce(cardinality(p_listings),0) not between 1 and 30 then raise exception 'Ogiltig beställning eller begränsat konto';end if;
 select array_agg(distinct x order by x) into ids from unnest(p_listings) x;
 if cardinality(ids)<>cardinality(p_listings) or array_position(ids,null) is not null then raise exception 'Ogiltiga orderrader';end if;
 perform pg_advisory_xact_lock(hashtextextended(u::text,731));
 select * into o from private.orders where buyer=u and request_id=p_request;
 if found then
 if o.listing_ids<>ids or o.offer is distinct from p_offer then raise exception 'Beställningsnyckeln används redan';end if;return o.id;end if;
 if (select count(*) from private.orders where buyer=u and created_at>now()-interval '1 hour')>=20 then raise exception 'För många beställningar';end if;
 perform 1 from public.gift_card_listings where id=any(ids) order by id for update;
 if (select count(*) from public.gift_card_listings where id=any(ids))<>cardinality(ids) then raise exception 'Annons saknas';end if;
 if p_offer is not null then
 select * into bid from public.price_offers where id=p_offer and buyer_id=u and listing_id=ids[1] and status='accepted_awaiting_payment' and payment_due_at>now() for update;
 if not found or cardinality(ids)<>1 then raise exception 'Prisförslaget är inte tillgängligt';end if;
 until_at:=least(until_at,bid.payment_due_at);end if;
 insert into private.orders(buyer,request_id,listing_ids,offer,expires_at) values(u,p_request,ids,p_offer,until_at) returning * into o;
 for l in select * from public.gift_card_listings where id=any(ids) order by id loop
 if l.test_listing or not public.sale_verified(l) or l.seller_id=u or not private.trade_allowed(l.seller_id,'sell') then raise exception 'Endast tillgängliga granskade annonser från en annan säljare kan köpas';end if;
 if exists(select 1 from public.price_offers where listing_id=l.id and status='accepted_awaiting_payment' and payment_due_at>now() and id is distinct from p_offer) then raise exception 'Annonsen har ett accepterat prisförslag';end if;
 update private.order_reservations set released_at=now() where listing=l.id and released_at is null and expires_at<=now();
 insert into private.order_reservations(order_id,listing,expires_at) values(o.id,l.id,until_at);
 price:=coalesce(bid.accepted_price,l.price);
 insert into private.order_items(order_id,listing,seller,brand,face_value,price,fee,offer_id) values(o.id,l.id,l.seller_id,l.brand,l.value,price,round(price*0.05,2),p_offer);
 end loop;
 update private.orders set total=(select sum(i.price) from private.order_items i where i.order_id=o.id) where id=o.id returning * into o;
 insert into private.payment_transactions(order_id,amount) values(o.id,o.total);
 perform private.record_order_event(o,'reserved');return o.id;
exception when unique_violation then raise exception 'Presentkortet är redan reserverat';
end $$;
create or replace function private.trade_guard() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_table_name='gift_card_listings' then
  if new.brand='PassItOn Testkort' and not new.test_listing then raise exception 'Syntetiska kort skapas av admin';end if;
  if not private.trade_allowed(new.seller_id,'sell') then raise exception 'Kontot är begränsat för annonser'; end if;
 else
  if new.status='payment_expired' and exists(select 1 from private.orders where offer=new.id and status='capturing') then return null;end if;
  if new.status='payment_expired' and (exists(select 1 from public.gift_card_listings where id=new.listing_id and test_listing)
   or not private.trade_allowed(new.buyer_id,'buy') or not private.trade_allowed(new.seller_id,'sell')
   or exists(select 1 from private.orders o join private.payment_operations op on op.order_id=o.id where o.offer=new.id and op.operation='technical_error'))
   then new.status:='cancelled'; end if;
  if new.status in ('pending_seller','countered','accepted_awaiting_payment') then
   if not private.trade_allowed(new.buyer_id,'offer') then raise exception 'Kontot är begränsat för bud'; end if;
   if exists(select 1 from private.order_reservations where listing=new.listing_id and released_at is null and expires_at>now()) then raise exception 'Annonsen är reserverad'; end if;
  end if;
 end if;
 return new;
end $$;
create or replace function public.admin_trade_action(p_subject uuid,p_action text,p_reason text) returns void language plpgsql security definer set search_path='' as $$
declare o private.orders; act text; b public.gift_card_brands; l public.gift_card_listings;
begin
 if not public.is_passiton_admin() or length(trim(coalesce(p_reason,''))) not between 3 and 500 then raise exception 'Admin och motivering krävs';end if;
 if p_action='reservation_minutes' then
 if p_reason !~ '^[0-9]{1,3}: .{3,}' then raise exception 'Ange minuter och motivering';end if;
 update private.verification_settings set reservation_minutes=split_part(p_reason,':',1)::int where singleton;
 elsif p_action in ('cancel','refund','note') then
 select * into strict o from private.orders where id=p_subject for update;
 if p_action='refund' then raise exception 'Använd PayPal Sandbox för återbetalningen';
 elsif p_action='cancel' then
 if o.status<>'pending_payment' then raise exception 'Ordern kan inte avbrytas';end if;
 perform private.close_checkout(o,'cancelled');end if;
 elsif p_action in ('block_buy','block_sell','block_offer','allow_buy','allow_sell','allow_offer') then
 act:=split_part(p_action,'_',2);
 if left(p_action,5)='block' then insert into private.trade_restrictions values(p_subject,act) on conflict do nothing;
 else delete from private.trade_restrictions where account=p_subject and activity=act;end if;
 elsif p_action='reverse_miss' then
 update private.offer_payment_misses set reversed_at=now() where offer_id=p_subject and reversed_at is null;
 if not found then raise exception 'Ingen aktiv betalningsmiss';end if;
 delete from private.offer_bid_blocks where buyer_id=(select buyer_id from private.offer_payment_misses where offer_id=p_subject)
 and (select count(*) from private.offer_payment_misses m where m.buyer_id=offer_bid_blocks.buyer_id and reversed_at is null and missed_at>now()-interval '30 days')<5;
 elsif p_action in ('risk_open','risk_order','risk_listing','risk_urgent') then
 insert into private.trade_risks(account,resource,category,priority,description) values(
 case when p_action='risk_order' then (select buyer from private.orders where id=p_subject)
 when p_action='risk_listing' then (select seller_id from public.gift_card_listings where id=p_subject) else p_subject end,p_subject,
 case p_action when 'risk_order' then 'Order' when 'risk_listing' then 'Annons' else 'Användare' end,
 case when p_action='risk_urgent' then 'hög' else 'normal' end,p_reason);
 elsif p_action='risk_close' then update private.trade_risks set status='closed' where id=p_subject and status='open';if not found then raise exception 'Öppet ärende saknas';end if;
 elsif p_action='pause_listing' then
 select * into strict l from public.gift_card_listings where id=p_subject and status='active' for update;
 update public.price_offers set status='cancelled',updated_at=now() where listing_id=l.id and status in ('pending_seller','countered','accepted_awaiting_payment');
 update public.gift_card_listings set status='paused',photo_review_status='pending',balance_status='expired',review_started_at=now() where id=l.id;
 perform private.emit_passiton_notification(l.seller_id,'verification_expired','Annonsen har pausats','En ny kontroll krävs.','listing',l.id,'pause:'||gen_random_uuid());
 elsif p_action='user_note' then perform 1 from auth.users where id=p_subject; if not found then raise exception 'Okänt konto';end if;
 else raise exception 'Okänd åtgärd';end if;
 insert into private.admin_audit_log(subject,action,reason) values(p_subject,p_action,trim(p_reason));
end $$;
create or replace function private.record_order_event(o private.orders,kind text) returns void language plpgsql set search_path='' as $$
declare s uuid; msg text;
begin
 insert into private.order_events(order_id,event) values(o.id,kind);
 msg:=case kind when 'reserved' then 'Reservation skapad' when 'paid' then 'Betald i PayPal Sandbox · Väntar på slutlig saldokontroll' when 'failed' then 'Testbetalningen nekades'
 when 'cancelled' then 'Testordern avbröts' when 'expired' then 'Reservationen löpte ut' when 'refunded' then 'Testbetalningen återbetalades' else 'Tekniskt fel i testbetalningen' end;
 perform private.emit_passiton_notification(o.buyer,'demo_purchase',msg,o.number||' · '||msg,'order',o.id,o.id||':'||kind);
 if kind in ('technical_error','failed','paid') then
 for s in select user_id from private.passiton_admins loop
 perform private.emit_passiton_notification(s,'trade_admin_payments','Testbetalning kräver granskning',o.number||' · '||msg,'order',o.id,'admin:'||o.id||':'||kind);
 end loop;end if;
 if kind in ('paid','refunded') then
 for s in select distinct seller from private.order_items where order_id=o.id loop
 perform private.emit_passiton_notification(s,'demo_sale',msg,o.number||' · '||msg,'order',o.id,o.id||':'||kind);
 end loop; end if;
end $$;
-- Only the Edge Function can bind provider references and settle a payment.
create function public.paypal_order_step(p_order uuid,p_actor uuid,p_step text,p_ref text default null,p_reason text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare o private.orders; t private.payment_transactions;
begin
 select * into strict o from private.orders where id=p_order for update;
 select * into strict t from private.payment_transactions where order_id=o.id and provider='paypal_sandbox' for update;
 if p_step like 'admin\_%' then
  if o.status <> 'capturing' or not exists(select 1 from private.passiton_admins where user_id=p_actor) then raise exception 'Ordern kan inte stämmas av';end if;
  p_step:=substr(p_step,7);
  if p_step not in ('read','capture','paid','failed','error') then raise exception 'Ogiltig avstämning';end if;
  if p_step in ('paid','failed') then insert into private.admin_audit_log(actor,subject,action,reason) values(p_actor,o.id,'reconcile',p_step);end if;
 elsif p_step in ('refund_read','refund_reference','refunded') then
  if not exists(select 1 from private.passiton_admins where user_id=p_actor) or length(trim(coalesce(p_reason,''))) not between 3 and 500
   or t.status not in ('succeeded','refunded') then raise exception 'Ogiltig återbetalning';end if;
 elsif o.buyer is distinct from p_actor then raise exception 'Ogiltig order';end if;
 if o.status='pending_payment' and o.expires_at<=now() then
  perform private.close_checkout(o,'expired');
 elsif p_step='bind' and o.status='pending_payment' then
  update private.payment_transactions set external_reference=p_ref where order_id=o.id and external_reference is null;
 elsif p_step='cancel' and o.status='pending_payment' then perform private.close_checkout(o,'cancelled');
 elsif p_step='capture' and o.status='pending_payment' then
  perform 1 from public.gift_card_listings where id=any(o.listing_ids) order by id for update;
  if t.external_reference is null or not private.trade_allowed(o.buyer,'buy') or
   exists(select 1 from public.gift_card_listings l where id=any(o.listing_ids) and
    (not public.sale_verified(l) or not private.trade_allowed(l.seller_id,'sell'))) or
   (select count(*) from private.order_reservations where order_id=o.id and released_at is null and expires_at>now())<>cardinality(o.listing_ids)
   or (o.offer is not null and not exists(select 1 from public.price_offers where id=o.offer and status='accepted_awaiting_payment' and payment_due_at>now() for update))
  then perform private.close_checkout(o,'cancelled');
  else
   update private.order_reservations set expires_at='infinity' where order_id=o.id;
   update private.orders set status='capturing',updated_at=now() where id=o.id;
   insert into private.order_events(order_id,event,actor) values(o.id,'capturing',p_actor);
  end if;
 elsif p_step='failed' and o.status='capturing' then perform private.close_checkout(o,'failed');
 elsif p_step='error' then
  insert into private.payment_operations(order_id,operation) values(o.id,'technical_error') on conflict do nothing;
  if found then perform private.record_order_event(o,'technical_error');end if;
 elsif p_step='paid' and o.status='capturing' and p_ref is not null then
  update private.order_reservations set released_at=now() where order_id=o.id;
  update public.price_offers set status='purchased',updated_at=now() where id=o.offer;
  update public.gift_card_listings set status='sold' where id=any(o.listing_ids);
  update private.order_items set delivery='awaiting_final_balance_check' where order_id=o.id;
  update private.payment_transactions set status='succeeded',capture_id=p_ref,updated_at=now() where order_id=o.id;
  update private.orders set status='processing',updated_at=now() where id=o.id;
  perform private.record_order_event(o,'paid');
 elsif p_step='refund_reference' and t.status='succeeded' then
  update private.payment_transactions set refund_id=p_ref where order_id=o.id and refund_id is null;
 elsif p_step='refunded' and t.status='succeeded' and p_ref is not null then
  update private.payment_transactions set status='refunded',refund_id=p_ref,updated_at=now() where order_id=o.id;
  update private.orders set status='refunded',updated_at=now() where id=o.id;
  update private.order_items set delivery='not_ready' where order_id=o.id;
  insert into private.admin_audit_log(actor,subject,action,reason) values(p_actor,o.id,'refund',p_reason);
  perform private.record_order_event(o,'refunded');
 end if;
 return (select jsonb_build_object('number',x.number,'status',x.status,'total',x.total,'paypal',p.external_reference,'capture',p.capture_id,'refund',p.refund_id)
 from private.orders x join private.payment_transactions p on p.order_id=x.id where x.id=o.id);
end $$;
revoke all on function public.paypal_order_step(uuid,uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.paypal_order_step(uuid,uuid,text,text,text) to service_role;

create or replace function private.identity_state(p_account uuid) returns text language plpgsql stable set search_path='' as $$
declare verification text;
begin
 if to_regclass('public.identity_verifications') is null then return 'Verifiering ej ansluten';end if;
 execute 'select status from public.identity_verifications where user_id=$1' into verification using p_account;
 return coalesce(verification,'Ej verifierad');
end $$;
create or replace function public.admin_trade_page(p_section text,p_search text default '',p_filter text default '',p_from date default null,p_to date default null,p_offset integer default 0)
returns setof jsonb language plpgsql stable security definer set search_path='' as $$
declare q text:='%'||left(coalesce(p_search,''),120)||'%'; skip_rows integer:=greatest(0,p_offset);
begin
 if not public.is_passiton_admin() then raise exception 'Admin krävs';end if;
 if p_section in ('orders','payments') then
 return query select jsonb_build_object('id',o.id,'title',o.number,'date',o.created_at,'order_status',o.status,'payment',t.status,'amount',o.total,'provider',t.provider)
 from private.orders o join private.payment_transactions t on t.order_id=o.id
 where (p_from is null or o.created_at>=p_from) and (p_to is null or o.created_at<p_to+1)
 and (p_filter='' or p_filter in(o.status,t.status) or (p_filter='risk' and exists(select 1 from private.trade_risks r where r.status='open' and (r.account=o.buyer or exists(select 1 from private.order_items where order_id=o.id and seller=r.account)))))
 and (o.number ilike q or o.id::text ilike q or o.buyer::text ilike q or exists(select 1 from auth.users u where u.id=o.buyer and u.email ilike q)
 or exists(select 1 from private.order_items i where i.order_id=o.id and (i.brand ilike q or i.seller::text ilike q)))
 order by o.created_at desc,o.id limit 25 offset skip_rows;
 elsif p_section='disputes' then
 return query select jsonb_build_object('id',d.order_id,'title',o.brand||' · '||d.reason,'status',d.status,'date',d.opened_at,
 'priority',case when d.status='escalated' then 'Beslut krävs' when d.status='open' then 'Följ ärendet' else 'Avslutat' end)
 from public.demo_disputes d join public.demo_orders o on o.id=d.order_id where (p_filter='' or d.status=p_filter
 or (p_filter='risk' and exists(select 1 from private.demo_fraud_reviews f where f.dispute_id=d.id)))
 and (d.id::text ilike q or d.order_id::text ilike q or o.brand ilike q or d.reason ilike q)
 order by d.opened_at desc,d.id limit 25 offset skip_rows;
 elsif p_section='legacy' then
 return query select jsonb_build_object('id',o.id,'title','Äldre demo · '||o.brand,'amount',o.price,'date',o.created_at,'status',o.status,'case',d.status)
 from public.demo_orders o left join public.demo_disputes d on d.order_id=o.id
 where (p_filter<>'dispute' or d.status in ('open','escalated')) and (p_from is null or o.created_at>=p_from) and (p_to is null or o.created_at<p_to+1)
 and (o.id::text ilike q or o.brand ilike q or o.buyer_id::text ilike q or o.seller_id::text ilike q) order by o.created_at desc,o.id limit 25 offset skip_rows;
 elsif p_section='users' then
 return query select jsonb_build_object('id',u.id,'title',u.email,'name',u.raw_user_meta_data->>'full_name','created',u.created_at,'identity',private.identity_state(u.id),
 'listings',(select count(*) from public.gift_card_listings where seller_id=u.id),'purchases',(select count(*) from private.orders where buyer=u.id),
 'sales',(select count(*) from private.order_items i join private.orders o on o.id=i.order_id where i.seller=u.id and o.status='processing'),
 'notes',(select jsonb_agg(jsonb_build_object('reason',reason,'actor',actor,'date',created_at) order by created_at desc) from private.admin_audit_log where subject=u.id),
 'cases',(select count(*) from public.demo_disputes where u.id in (buyer_id,seller_id) and status<>'resolved'),
 'restrictions',(select array_agg(activity) from private.trade_restrictions where account=u.id),'risks',(select count(*) from private.trade_risks where account=u.id and status='open'))
 from auth.users u where u.email ilike q or u.raw_user_meta_data->>'full_name' ilike q or u.id::text ilike q order by u.created_at desc,u.id limit 25 offset skip_rows;
 elsif p_section='risk' then
 return query select row_data from (
 select jsonb_build_object('id',id,'title',description,'account',account,'status',status,'category',category,'priority',priority,'resource',resource,'assignee',assignee,'type','case') row_data,created_at ts from private.trade_risks
 union all select jsonb_build_object('title',event,'account',actor,'listing',listing_id,'type','signal'),happened_at from private.card_events where event in ('duplicate_attempt','blocked','previous_rejection')
 union all select jsonb_build_object('title','Flera avslag','account',seller_id,'count',count(*),'type','signal'),max(created_at) from public.gift_card_listings where photo_review_status='rejected' group by seller_id having count(*)>=3
 union all select jsonb_build_object('title','Flera nekade testbetalningar','account',buyer,'count',count(*),'type','signal'),max(updated_at) from private.orders where status='failed' group by buyer having count(*)>=3
 union all select jsonb_build_object('title','Flaggad dispyt','case',dispute_id,'type','signal'),flagged_at from private.demo_fraud_reviews
 union all select jsonb_build_object('id',offer_id,'title','Missad betalning','account',buyer_id,'type','miss'),missed_at from private.offer_payment_misses where reversed_at is null
 ) r where row_data::text ilike q order by ts desc limit 25 offset skip_rows;
 elsif p_section='listings' then
 return query select jsonb_build_object('id',l.id,'title',l.brand,'status',l.status,'photo',l.photo_review_status,'balance',l.balance_status,'value',l.value,
 'checks',(select jsonb_agg(jsonb_build_object('result',result,'amount',amount,'date',checked_at)) from private.gift_card_balance_checks where listing_id=l.id))
 from public.gift_card_listings l where (brand ilike q or id::text ilike q) and (p_filter='' or p_filter in (l.balance_status,l.photo_review_status) or
 (p_filter='risk' and exists(select 1 from private.card_events e where e.listing_id=l.id and e.event in ('blocked','duplicate_attempt','previous_rejection'))))
 order by l.created_at desc,l.id limit 25 offset skip_rows;
 elsif p_section='audit' then
 return query select j from (
 select to_jsonb(a) j,a.created_at ts from private.admin_audit_log a union all
 select to_jsonb(e),e.created_at from private.order_events e union all
 select to_jsonb(c),c.happened_at from private.card_events c union all
 select to_jsonb(m),m.created_at from private.listing_management_audit m union all
 select jsonb_build_object('action','Dispyt · '||d.status,'subject',d.id),coalesce(d.resolved_at,d.escalated_at,d.opened_at) from public.demo_disputes d union all
 select to_jsonb(ch),ch.checked_at from private.gift_card_balance_checks ch) x where j::text ilike q order by ts desc limit 25 offset skip_rows;
 elsif p_section='overview' then
 return next jsonb_build_object('title','Översikt','reservation_minutes',(select reservation_minutes from private.verification_settings),'pending',(select count(*) from private.orders where status='pending_payment'),
 'capturing',(select count(*) from private.orders where status='capturing'),'awaiting_final_balance_check',(select count(*) from private.orders where status='processing'),
 'paid',(select count(*) from private.payment_transactions where status='succeeded'),'errors',(select count(*) from private.payment_operations where operation='technical_error'),
 'listings',(select count(*) from public.gift_card_listings where photo_review_status='pending' and status='active'),
 'cases',(select count(*) from public.demo_disputes where status<>'resolved'),'escalated',(select count(*) from public.demo_disputes where status='escalated'),
 'turnover',(select coalesce(sum(amount),0) from private.payment_transactions where status='succeeded'),
 'declined',(select count(*) from private.payment_transactions where status='failed'),'risks',(select count(*) from private.trade_risks where status='open'));
 return query select jsonb_build_object('title',msg,'date',ts,'section',tab) from (
 select number::text msg,created_at ts,'orders' tab from private.orders union all
 select 'Dispyt · '||status,opened_at,'disputes' from public.demo_disputes union all
 select brand,created_at,'listings' from public.gift_card_listings where photo_review_status='pending' and status='active' union all
 select description,created_at,'risk' from private.trade_risks where status='open' union all
 select operation,created_at,'payments' from private.payment_operations where operation='technical_error') recent order by ts desc limit 10;
 else raise exception 'Okänd vy';end if;
end $$;
commit;
