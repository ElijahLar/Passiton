begin;
-- Only synthetic listings explicitly provisioned by administrators participate.
alter table public.gift_card_listings add column test_listing boolean not null default false;
alter table private.verification_settings add column reservation_minutes integer not null default 15 check(reservation_minutes between 1 and 120);
create sequence private.order_numbers;
create table private.orders (
 id uuid primary key default gen_random_uuid(), number text unique not null default ('PI-'||extract(year from now())::int||'-'||nextval('private.order_numbers')),
 buyer uuid not null references auth.users, request_id uuid not null, listing_ids uuid[] not null, offer uuid references public.price_offers,
 status text not null default 'pending_payment' check(status in ('pending_payment','processing','cancelled','failed')),
 total numeric(12,2) not null default 0, currency text not null default 'SEK', created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(), expires_at timestamptz not null, unique(buyer,request_id)
);
create table private.order_items (
 id uuid primary key default gen_random_uuid(), order_id uuid not null references private.orders, listing uuid not null references public.gift_card_listings,
 seller uuid not null references auth.users, brand text not null, face_value numeric not null, price numeric not null, fee numeric not null default 0,
 seller_amount numeric generated always as (price-fee) stored, payout_status text not null default 'not_enabled',
 offer_id uuid references public.price_offers, delivery text not null default 'not_ready', unique(order_id,listing)
);
alter table private.gift_card_balance_checks add column order_item_id uuid references private.order_items;
create table private.order_reservations (
 order_id uuid not null references private.orders, listing uuid not null references public.gift_card_listings, expires_at timestamptz not null,
 created_at timestamptz not null default now(), released_at timestamptz, primary key(order_id,listing)
);
create unique index one_checkout_per_listing on private.order_reservations(listing) where released_at is null;
create table private.payment_transactions (
 id uuid primary key default gen_random_uuid(), order_id uuid not null unique references private.orders,provider text not null default 'mock' check(provider='mock'),
 test_mode boolean not null default true check(test_mode), amount numeric not null,status text not null default 'pending' check(status in ('pending','succeeded','cancelled','failed','refunded')),external_reference text unique,updated_at timestamptz not null default now()
);
create table private.payment_operations(id uuid primary key default gen_random_uuid(),order_id uuid not null references private.orders,operation text not null,created_at timestamptz not null default now(),unique(order_id,operation));
create table private.order_events(id bigint generated always as identity primary key,order_id uuid not null references private.orders,event text not null,actor uuid default auth.uid(),created_at timestamptz not null default now());
create table private.admin_audit_log(id bigint generated always as identity primary key,actor uuid default auth.uid(),subject uuid,action text not null,reason text,created_at timestamptz not null default now());
create table private.trade_restrictions(account uuid references auth.users, activity text check(activity in ('buy','sell','offer')),primary key(account,activity));
create table private.trade_risks(id uuid primary key default gen_random_uuid(), account uuid not null references auth.users, category text not null default 'Användare',priority text not null default 'normal', resource uuid, assignee uuid default auth.uid(), description text not null,status text not null default 'open',created_at timestamptz not null default now());
do $$ declare name text; begin
 foreach name in array array['orders','order_items','order_reservations','payment_transactions','payment_operations','order_events','admin_audit_log','trade_restrictions','trade_risks'] loop
 execute format('alter table private.%I enable row level security',name);
 execute format('revoke all on private.%I from public,anon,authenticated',name);
 end loop;
end $$;
create index order_item_seller on private.order_items(seller,order_id);
create index order_expiry on private.orders(expires_at) where status='pending_payment';
create function private.identity_state(p_account uuid) returns text language sql stable set search_path='' as $$select 'Verifiering ej ansluten'::text$$;
create function private.trade_allowed(p_account uuid,p_activity text) returns boolean language sql stable set search_path='' as $$
 select p_account is not null and not exists(select 1 from private.trade_restrictions where account=p_account and activity=p_activity)
$$;
create function private.trade_guard() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_table_name='gift_card_listings' then
  if new.brand='PassItOn Testkort' and not new.test_listing then raise exception 'Syntetiska kort skapas av admin';end if;
  if not private.trade_allowed(new.seller_id,'sell') then raise exception 'Kontot är begränsat för annonser'; end if;
 else
  if new.status='payment_expired' and (not exists(select 1 from public.gift_card_listings where id=new.listing_id and test_listing)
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
create trigger trade_guard_listing before insert on public.gift_card_listings for each row execute function private.trade_guard();
create trigger trade_guard_offer before insert or update on public.price_offers for each row execute function private.trade_guard();
-- Legacy dispute functions stay available. New purchases always use grouped orders.
revoke execute on function public.demo_create_order(uuid),public.demo_create_orders(uuid[]),public.demo_buy_accepted_offer(uuid) from public,anon,authenticated;
create function private.record_order_event(o private.orders,kind text) returns void language plpgsql set search_path='' as $$
declare s uuid; msg text;
begin
 insert into private.order_events(order_id,event) values(o.id,kind);
 msg:=case kind when 'reserved' then 'Reservation skapad' when 'paid' then 'Testbetalningen är genomförd' when 'failed' then 'Testbetalningen nekades'
 when 'cancelled' then 'Testordern avbröts' when 'expired' then 'Reservationen löpte ut' when 'refunded' then 'Testbetalningen återbetalades' else 'Tekniskt fel i testbetalningen' end;
 perform private.emit_passiton_notification(o.buyer,'demo_purchase',msg,o.number||' · '||msg,'order',o.id,o.id||':'||kind);
 if kind in ('technical_error','failed') then
 for s in select user_id from private.passiton_admins loop
 perform private.emit_passiton_notification(s,'trade_admin_payments','Testbetalning kräver granskning',o.number||' · '||msg,'order',o.id,'admin:'||o.id||':'||kind);
 end loop;end if;
 if kind in ('paid','refunded') then
 for s in select distinct seller from private.order_items where order_id=o.id loop
 perform private.emit_passiton_notification(s,'demo_sale',msg,o.number||' · '||msg,'order',o.id,o.id||':'||kind);
 end loop; end if;
end $$;
create function private.close_checkout(o private.orders,kind text) returns void language plpgsql set search_path='' as $$
begin
 update private.order_reservations set released_at=now() where order_id=o.id and released_at is null;
 update private.orders set status=case when kind='failed' then 'failed' else 'cancelled' end,updated_at=now() where id=o.id;
 update private.payment_transactions set status=case when kind='failed' then 'failed' else 'cancelled' end,updated_at=now() where order_id=o.id;
 perform private.record_order_event(o,kind);
end $$;
create function private.checkout_maintenance() returns void language plpgsql security definer set search_path='' as $$
declare o private.orders; u uuid;
begin
 for o in select * from private.orders where status='pending_payment' and expires_at<=now() order by id for update skip locked loop
 perform private.close_checkout(o,'expired');end loop;
 for u in select distinct buyer_id from public.price_offers where (status='accepted_awaiting_payment' and payment_due_at<=now()) or (status in ('pending_seller','countered') and offer_expires_at<=now()) loop
 perform private.expire_buyer_price_offers(u);end loop;
end $$;
select cron.schedule('passiton-order-expiry','* * * * *','select private.checkout_maintenance()');
create function public.start_checkout(p_listings uuid[],p_request uuid,p_offer uuid default null) returns uuid language plpgsql security definer set search_path='' as $$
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
 if not l.test_listing or not public.sale_verified(l) or l.seller_id=u or not private.trade_allowed(l.seller_id,'sell') then raise exception 'Endast tillgängliga testannonser från en annan säljare kan köpas';end if;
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
-- Mock provider settlement. The locked order makes a retried result idempotent.
create function public.mock_checkout(p_order uuid,p_result text) returns text language plpgsql security definer set search_path='' as $$
declare o private.orders; n integer;
begin
 if auth.uid() is null or p_result is null or p_result not in ('paid','failed','cancelled','technical_error') then raise exception 'Ogiltig testbetalning';end if;
 select * into strict o from private.orders where id=p_order and buyer=auth.uid() for update;
 if o.status<>'pending_payment' then return o.status;end if;
 if o.expires_at<=now() then perform private.close_checkout(o,'expired');return 'cancelled';end if;
 if p_result in ('failed','cancelled') then perform private.close_checkout(o,p_result);return case when p_result='failed' then 'failed' else 'cancelled' end;end if;
 if p_result='technical_error' then
 insert into private.payment_operations(order_id,operation) values(o.id,'technical_error') on conflict do nothing;
 if found then perform private.record_order_event(o,'technical_error');end if;return 'technical_error';end if;
 perform 1 from public.gift_card_listings where id=any(o.listing_ids) order by id for update;
 if not private.trade_allowed(o.buyer,'buy') or exists(select 1 from public.gift_card_listings l where id=any(o.listing_ids) and
 (not l.test_listing or not public.sale_verified(l) or not private.trade_allowed(l.seller_id,'sell'))) or
 (select count(*) from private.order_reservations where order_id=o.id and released_at is null and expires_at>now())<>cardinality(o.listing_ids)
 or (o.offer is not null and not exists(select 1 from public.price_offers where id=o.offer and status='accepted_awaiting_payment' and payment_due_at>now())) then
 perform private.close_checkout(o,'cancelled');return 'cancelled';end if;
 update private.order_reservations set released_at=now() where order_id=o.id;
 update public.price_offers set status='purchased',updated_at=now() where id=o.offer;
 update public.gift_card_listings set status='sold' where id=any(o.listing_ids);
 update private.orders set status='processing',updated_at=now() where id=o.id;
 update private.payment_transactions set status='succeeded',updated_at=now() where order_id=o.id;
 update private.order_items set delivery='awaiting_final_balance_check' where order_id=o.id;
 perform private.record_order_event(o,'paid');return 'processing';
end $$;
create function private.trade_detail(p_order uuid,p_admin boolean) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare o private.orders; a boolean:=p_admin and public.is_passiton_admin(); u uuid:=auth.uid(); full_view boolean;
begin
 select * into strict o from private.orders where id=p_order and (a or buyer=u or exists(select 1 from private.order_items where order_id=p_order and seller=u));
 full_view:=a or u=o.buyer;
 return jsonb_build_object('id',o.id,'number',o.number,'created_at',o.created_at,'expires_at',o.expires_at,'status',o.status,
 'total',(select sum(price) from private.order_items where order_id=o.id and (full_view or seller=u)),'currency',o.currency,
 'payment',(select status from private.payment_transactions where order_id=o.id),'mode','test',
 'items',(select jsonb_agg(jsonb_build_object('brand',i.brand,'price',i.price,'value',i.face_value,'fee',i.fee,'delivery',i.delivery,
 'seller_amount',i.seller_amount,'payout_status',i.payout_status,'role',case when o.buyer=u then 'Köp' else 'Försäljning' end,'alias',case when o.buyer=u then 'Säljare '||left(md5(o.id::text||i.seller::text),6) else 'Köpare '||left(o.id::text,6) end)
 ||case when a then jsonb_build_object('seller',i.seller,'seller_contact',(select email from auth.users where id=i.seller),'identity',private.identity_state(i.seller),'listing',i.listing,'checks',(select jsonb_agg(jsonb_build_object('time',checked_at,'result',result,'amount',amount)) from private.gift_card_balance_checks where listing_id=i.listing)) else '{}'::jsonb end order by i.id)
 from private.order_items i where i.order_id=o.id and (full_view or i.seller=u)),
 'events',(select jsonb_agg(jsonb_build_object('event',event,'time',created_at) order by id) from private.order_events where order_id=o.id))
 ||case when a then jsonb_build_object('buyer',o.buyer,'buyer_contact',(select email from auth.users where id=o.buyer),'identity',private.identity_state(o.buyer),'transaction',(select to_jsonb(t) from private.payment_transactions t where order_id=o.id),
 'reservations',(select jsonb_agg(to_jsonb(r)) from private.order_reservations r where order_id=o.id),'operations',(select jsonb_agg(to_jsonb(op)) from private.payment_operations op where order_id=o.id),
 'notes',(select jsonb_agg(jsonb_build_object('action',action,'reason',reason,'actor',actor,'time',created_at)) from private.admin_audit_log where subject=o.id)) else '{}'::jsonb end;
end $$;
create function public.order_detail(p_order uuid) returns jsonb language sql stable security definer set search_path='' as $$
 select private.trade_detail(p_order,false)
$$;
create function public.admin_order_detail(p_order uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not public.is_passiton_admin() then raise exception 'Admin krävs';end if;
 return private.trade_detail(p_order,true);
end $$;
create function public.my_orders(p_offset integer default 0) returns setof jsonb language sql stable security definer set search_path='' as $$
 select public.order_detail(o.id) from private.orders o where o.buyer=auth.uid() or exists(select 1 from private.order_items i where i.order_id=o.id and i.seller=auth.uid())
 order by o.created_at desc,o.id limit 25 offset greatest(0,p_offset)
$$;
create function public.admin_trade_action(p_subject uuid,p_action text,p_reason text) returns void language plpgsql security definer set search_path='' as $$
declare o private.orders; act text; b public.gift_card_brands; l public.gift_card_listings;
begin
 if not public.is_passiton_admin() or length(trim(coalesce(p_reason,''))) not between 3 and 500 then raise exception 'Admin och motivering krävs';end if;
 if p_action='reservation_minutes' then
 if p_reason !~ '^[0-9]{1,3}: .{3,}' then raise exception 'Ange minuter och motivering';end if;
 update private.verification_settings set reservation_minutes=split_part(p_reason,':',1)::int where singleton;
 elsif p_action in ('cancel','refund','note') then
 select * into strict o from private.orders where id=p_subject for update;
 if p_action='refund' then
 if exists(select 1 from private.payment_operations where order_id=o.id and operation='refund') then return;end if;
 if o.status<>'processing' then raise exception 'Betalningen kan inte återbetalas';end if;
 insert into private.payment_operations(order_id,operation) values(o.id,'refund');
 update private.payment_transactions set status='refunded',updated_at=now() where order_id=o.id;
 update private.orders set status='cancelled',updated_at=now() where id=o.id;
 update private.order_items set delivery='not_ready' where order_id=o.id;
 perform private.record_order_event(o,'refunded');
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
 elsif p_action='create_fixture' then
 -- Synthetic cards have no secret or photo and cannot deliver monetary value.
 insert into public.gift_card_brands(name,category,status,digital,method,balance_url,reviewed_at) values('PassItOn Testkort','Test','active',true,'Syntetiskt testkort','https://example.invalid',now()) on conflict(name) do nothing;
 insert into public.gift_card_listings(seller_id,seller_name,brand,category,value,price,expires_on,test_listing,photo_review_status,balance_status,balance_checked_at)
 values(p_subject,'Testsäljare','PassItOn Testkort','Test',100,85,current_date+90,true,'approved','passed',now());
 else raise exception 'Okänd åtgärd';end if;
 insert into private.admin_audit_log(subject,action,reason) values(p_subject,p_action,trim(p_reason));
end $$;
-- All sections are paginated on the server; sensitive notes never enter participant history.
create function public.admin_trade_page(p_section text,p_search text default '',p_filter text default '',p_from date default null,p_to date default null,p_offset integer default 0)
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
create function public.my_order_totals() returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('value',coalesce(sum(i.face_value),0),'saved',coalesce(sum(i.face_value-i.price),0))
 from private.order_items i join private.orders o on o.id=i.order_id where o.buyer=auth.uid() and o.status='processing'
$$;
create function public.legacy_case_center(p_admin boolean default false) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=auth.uid();
begin
 if u is null or (p_admin and not public.is_passiton_admin()) then raise exception 'Behörighet saknas';end if;
 return jsonb_build_object('orders',coalesce((select jsonb_agg((to_jsonb(o)-'buyer_id'-'seller_id')||jsonb_build_object(
 'buyer_id',case when u=o.buyer_id then u::text else 'buyer' end,'seller_id',case when u=o.seller_id then u::text else 'seller' end) order by o.created_at desc)
 from public.demo_orders o where (p_admin or u in(o.buyer_id,o.seller_id))), '[]'::jsonb),
 'cases',coalesce((select jsonb_agg((to_jsonb(d)-'buyer_id'-'seller_id')||jsonb_build_object('buyer_id',case when u=d.buyer_id then u::text else 'buyer' end,
 'seller_id',case when u=d.seller_id then u::text else 'seller' end) order by opened_at desc) from public.demo_disputes d where p_admin or u in(d.buyer_id,d.seller_id)), '[]'::jsonb));
end $$;
create function public.legacy_case_thread(p_case uuid) returns setof jsonb language sql stable security definer set search_path='' as $$
 select (to_jsonb(m)-'author_id')||jsonb_build_object('author_id',case when m.author_id=auth.uid() then auth.uid()::text when m.author_id=d.buyer_id then 'buyer' when m.author_id=d.seller_id then 'seller' else 'support' end)
 from public.demo_dispute_messages m join public.demo_disputes d on d.id=m.dispute_id where d.id=p_case and (auth.uid() in(d.buyer_id,d.seller_id) or public.is_passiton_admin()) order by m.created_at,m.id
$$;
revoke select on public.demo_orders,public.demo_disputes,public.demo_dispute_messages from authenticated,anon;
create or replace function public.price_offer_is_reserved(p_listing_id uuid)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.price_offers where listing_id=p_listing_id and status='accepted_awaiting_payment' and payment_due_at>now())
 or exists(select 1 from private.order_reservations where listing=p_listing_id and released_at is null and expires_at>now())
$$;
create function private.notify_trade_admins() returns trigger language plpgsql security definer set search_path='' as $$
declare recipient uuid; section text; subject uuid; entity text; title text;
begin
 if tg_table_name='trade_risks' then section:='risk'; subject:=new.id; entity:=null; title:='Nytt internt riskärende';
 elsif tg_table_name='demo_disputes' then section:='disputes'; subject:=new.id; entity:='dispute'; title:='Dispyt har eskalerats';
 else section:='listings'; subject:=new.id; entity:='listing'; title:='Annons väntar på granskning';end if;
 for recipient in select user_id from private.passiton_admins loop
 perform private.emit_passiton_notification(recipient,'trade_admin_'||section,title,'Öppna administrationen för att granska ärendet.',entity,subject,'admin:'||section||':'||subject||':'||txid_current());
 end loop;return new;
end $$;
create trigger admin_risk_notice after insert on private.trade_risks for each row execute function private.notify_trade_admins();
create trigger admin_dispute_notice after update of status on public.demo_disputes for each row when(new.status='escalated' and old.status<>new.status) execute function private.notify_trade_admins();
create trigger admin_listing_notice after insert on public.gift_card_listings for each row when(new.photo_review_status='pending') execute function private.notify_trade_admins();
create function private.guard_reserved_listing() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from private.order_reservations where listing=new.id and released_at is null and expires_at>now())
 and (new.status,new.price) is distinct from (old.status,old.price) then raise exception 'Annonsen har en pågående beställning';end if;return new;
end $$;
create trigger protect_reserved_listing before update of status,price on public.gift_card_listings for each row execute function private.guard_reserved_listing();

do $$ declare sig text;begin
 foreach sig in array array['my_order_totals()','legacy_case_center(boolean)','legacy_case_thread(uuid)','start_checkout(uuid[],uuid,uuid)','mock_checkout(uuid,text)','order_detail(uuid)','admin_order_detail(uuid)','my_orders(integer)','admin_trade_action(uuid,text,text)','admin_trade_page(text,text,text,date,date,integer)'] loop
 execute 'revoke all on function public.'||sig||' from public,anon';
 execute 'grant execute on function public.'||sig||' to authenticated';end loop;
end $$;
commit;
