-- Patch 03: per-card delivery, private disputes and simulated settlement.
-- Apply after 202611300002_order_paypal.sql. No real seller payouts.
begin;

alter table private.orders drop constraint orders_status_check,
  add constraint orders_status_check check(status in ('pending_payment','capturing','processing','completed','cancelled','failed','refunded')),
  add column refund_pending boolean not null default false;
alter table private.order_items
  add column delivered_at timestamptz,
  add column review_deadline timestamptz,
  add column settled_at timestamptz,
  add constraint delivery_state_check check(delivery in ('not_ready','awaiting_final_balance_check','delivered','disputed','completed','refund_required','refunded')),
  add constraint delivery_deadline_check check(
    (delivered_at is null and review_deadline is null) or
    (delivered_at is not null and review_deadline=delivered_at+interval '48 hours'));
alter table private.order_events add column order_item_id uuid references private.order_items;
create index order_delivery_deadlines on private.order_items(review_deadline,order_id) where delivery='delivered';

create table private.order_item_disputes (
  id uuid primary key default gen_random_uuid(),
  order_item_id uuid unique not null references private.order_items,
  reason text not null check(reason in ('invalid_code','wrong_balance','expired','not_received','other')),
  status text not null default 'open' check(status in ('open','escalated','refund_required','resolved')),
  opened_at timestamptz not null default now(), escalated_at timestamptz,
  resolved_at timestamptz, resolution text check(resolution in ('withdrawn','release_simulated','refund_required','refunded'))
);
create table private.order_item_messages (
  id uuid primary key default gen_random_uuid(),
  dispute_id uuid not null references private.order_item_disputes,
  author uuid references auth.users,
  role text not null check(role in ('buyer','seller','admin','system')),
  body text not null check(char_length(body) between 1 and 2000),
  evidence_path text unique,
  created_at timestamptz not null default now()
);
create index order_item_message_thread on private.order_item_messages(dispute_id,created_at,id);
alter table private.order_item_disputes enable row level security;
alter table private.order_item_messages enable row level security;
revoke all on private.order_item_disputes,private.order_item_messages from public,anon,authenticated;

-- All mutations lock the parent order before its items/cases. This serializes
-- confirmations, timeouts, disputes and the existing whole-order refund.
create function private.lock_paid_item(p_item uuid) returns private.order_items
language plpgsql security definer set search_path='' as $$
declare i private.order_items; o private.orders; oid uuid;
begin
  select order_id into strict oid from private.order_items where id=p_item;
  select * into strict o from private.orders where id=oid for update;
  select * into strict i from private.order_items where id=p_item for update;
  if o.status not in ('processing','completed') or o.refund_pending or not exists(
    select 1 from private.payment_transactions t where t.order_id=o.id and t.provider='paypal_sandbox' and t.status='succeeded' and t.capture_id is not null
  ) then raise exception 'Orderraden har ingen tillgänglig bekräftad PayPal-betalning'; end if;
  return i;
end $$;

create function private.order_item_event(i private.order_items,p_event text) returns void
language sql security definer set search_path='' as $$
  insert into private.order_events(order_id,order_item_id,event) values(i.order_id,i.id,p_event)
$$;

-- Reuse the purchase/case categories of the existing Resend outbox.
-- No code, PIN, free text, contact details or evidence URLs enter notifications.
create function private.order_item_notice(i private.order_items,p_event text,p_title text,
  p_case uuid default null,p_kind text default null,p_skip uuid default null,p_admin_section text default null)
returns void language plpgsql security definer set search_path='' as $$
declare o private.orders; a uuid; msg text; k text;
begin
  select * into strict o from private.orders where id=i.order_id;
  msg:=left(o.number||' · '||i.brand||' · '||p_title,800);
  k:='item:'||i.id||':'||p_event;
  if o.buyer is distinct from p_skip then
    perform private.emit_passiton_notification(o.buyer,coalesce(p_kind,'demo_purchase'),p_title,msg,
      case when p_case is null then 'order' else 'dispute' end,coalesce(p_case,o.id),k);
  end if;
  if i.seller is distinct from p_skip then
    perform private.emit_passiton_notification(i.seller,coalesce(p_kind,'demo_sale'),p_title,msg,
      case when p_case is null then 'order' else 'dispute' end,coalesce(p_case,o.id),k);
  end if;
  if p_admin_section is not null then
    for a in select user_id from private.passiton_admins where user_id<>o.buyer and user_id<>i.seller
      and user_id is distinct from p_skip loop
      perform private.emit_passiton_notification(a,'trade_admin_'||p_admin_section,p_title,msg,
        case when p_case is null then 'order' else 'dispute' end,coalesce(p_case,o.id),'admin:'||k);
    end loop;
  end if;
end $$;

create function private.assert_no_card_secret(p_item uuid,p_text text) returns void
language plpgsql security definer set search_path='' as $$
begin
  if exists(select 1 from private.order_items i join private.gift_card_secrets s on s.listing_id=i.listing
    where i.id=p_item and (
      (coalesce(s.gift_card_code,'')<>'' and strpos(lower(coalesce(p_text,'')),lower(s.gift_card_code))>0)
      or (coalesce(s.pin,'')<>'' and strpos(lower(coalesce(p_text,'')),lower(s.pin))>0)
    )) then raise exception 'Ta bort presentkortskod och PIN från texten'; end if;
end $$;

create function private.complete_order_item(i private.order_items,p_event text) returns void
language plpgsql security definer set search_path='' as $$
begin
  update private.order_items set delivery='completed',payout_status='simulated_released',settled_at=now()
    where id=i.id and delivery in ('delivered','disputed');
  if not found then raise exception 'Presentkortet kan inte slutföras'; end if;
  perform private.order_item_event(i,p_event);
  perform private.order_item_notice(i,'completed','Presentkortet är godkänt · säljarutbetalningen är simulerad');
  update private.orders o set status='completed',updated_at=now()
    where o.id=i.order_id and o.status='processing' and not o.refund_pending
    and not exists(select 1 from private.order_items x where x.order_id=o.id and x.delivery<>'completed');
  if found then
    insert into private.order_events(order_id,event) values(i.order_id,'order_completed');
    perform private.emit_passiton_notification((select buyer from private.orders where id=i.order_id),
      'demo_purchase','Ordern är slutförd','Alla presentkort i beställningen har godkänts. Utbetalningarna är simulerade.',
      'order',i.order_id,'item:order-completed:'||i.order_id);
  end if;
end $$;

-- Admin and buyer retrieve credentials through a separate RPC; never in a
-- list, history projection, notification, payment response or storage path.
create function public.order_delivery_credentials(p_item uuid,p_admin boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
declare i private.order_items; o private.orders; u uuid:=auth.uid(); secret jsonb;
begin
  if u is null then raise exception 'Logga in'; end if;
  i:=private.lock_paid_item(p_item);
  select * into strict o from private.orders where id=i.order_id;
  if coalesce(p_admin,false) then
    if not public.is_passiton_admin() or u in (o.buyer,i.seller) or i.delivery<>'awaiting_final_balance_check'
      then raise exception 'Ingen behörighet till slutkontrollen'; end if;
  elsif o.buyer<>u or i.delivered_at is null or i.delivery not in ('delivered','disputed','completed')
    then raise exception 'Presentkortskoden är inte tillgänglig'; end if;
  select jsonb_build_object('code',gift_card_code,'pin',pin) into strict secret
    from private.gift_card_secrets where listing_id=i.listing;
  insert into private.card_events(listing_id,event) values(i.listing,
    case when coalesce(p_admin,false) then 'pre_delivery_credentials_read' else 'buyer_credentials_read' end);
  return secret;
end $$;

create function public.order_review_delivery(p_item uuid,p_decision text,p_amount numeric,p_expiry date,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare i private.order_items; o private.orders; l public.gift_card_listings; b public.gift_card_brands;
  u uuid:=auth.uid(); note text:=trim(coalesce(p_reason,''));
begin
  if u is null or not public.is_passiton_admin() or p_decision is null or p_decision not in ('approve','reject','retry')
    or char_length(note) not between 3 and 500 or (p_amount is not null and (p_amount<0 or p_amount>10000000))
    then raise exception 'Admin, kontrollresultat och motivering krävs'; end if;
  i:=private.lock_paid_item(p_item);
  select * into strict o from private.orders where id=i.order_id;
  if u in(o.buyer,i.seller) or i.delivery<>'awaiting_final_balance_check'
    then raise exception 'Orderraden kan inte granskas'; end if;
  select * into strict l from public.gift_card_listings where id=i.listing for share;
  select * into strict b from public.gift_card_brands where name=i.brand for share;
  perform private.assert_no_card_secret(i.id,note);
  if p_decision='approve' and (l.status<>'sold' or l.test_listing or b.status<>'active'
    or p_amount is distinct from i.face_value or p_expiry is distinct from l.expires_on
    or l.expires_on is null or l.expires_on<current_date
    or not exists(select 1 from private.gift_card_secrets s join private.card_claims c
      on c.digest=private.card_digest(b,s.gift_card_code)
      where s.listing_id=i.listing and c.listing_id=i.listing and not c.blocked
      and s.gift_card_code ~ ('^('||b.code_pattern||')$')
      and (not b.pin_required or s.pin ~ ('^('||b.pin_pattern||')$'))))
    then raise exception 'Saldo, giltighet, företag eller kortuppgifter stämmer inte'; end if;
  insert into private.gift_card_balance_checks(listing_id,brand,order_item_id,check_type,amount,expiry,method,result,decision,checklist,comment)
    values(i.listing,i.brand,i.id,'pre_delivery',p_amount,p_expiry,b.method,
      case p_decision when 'approve' then 'passed' when 'reject' then 'failed' else 'unavailable' end,
      'delivery_'||p_decision,array[p_decision='approve',p_decision='approve'],note);
  insert into private.admin_audit_log(subject,action,reason) values(i.id,'delivery_'||p_decision,note);
  perform private.order_item_event(i,'delivery_'||p_decision);
  if p_decision='approve' then
    update private.order_items set delivery='delivered',delivered_at=now(),review_deadline=now()+interval '48 hours',
      payout_status='on_hold' where id=i.id;
    perform private.order_item_notice(i,'delivered','Presentkortet är levererat · kontrollera inom 48 timmar');
  elsif p_decision='reject' then
    update private.order_items set delivery='refund_required',payout_status='on_hold' where id=i.id;
    perform private.order_item_notice(i,'review_rejected','Slutkontrollen nekades · återbetalning inväntas',null,null,null,'delivery');
  end if;
end $$;

create function public.order_confirm_delivery(p_item uuid) returns void
language plpgsql security definer set search_path='' as $$
declare i private.order_items;
begin
  i:=private.lock_paid_item(p_item);
  if auth.uid() is null or not exists(select 1 from private.orders where id=i.order_id and buyer=auth.uid())
    or i.delivery<>'delivered' then raise exception 'Presentkortet kan inte godkännas'; end if;
  perform private.complete_order_item(i,'buyer_confirmed');
end $$;

create function public.order_open_dispute(p_item uuid,p_reason text,p_details text) returns uuid
language plpgsql security definer set search_path='' as $$
declare i private.order_items; d uuid; u uuid:=auth.uid(); body text:=trim(coalesce(p_details,''));
begin
  i:=private.lock_paid_item(p_item);
  if u is null or not exists(select 1 from private.orders where id=i.order_id and buyer=u)
    or i.delivery<>'delivered' or i.review_deadline is null or i.review_deadline<=now()
    or p_reason is null or p_reason not in ('invalid_code','wrong_balance','expired','not_received','other')
    or char_length(body) not between 15 and 2000 then raise exception 'Dispyt kan inte öppnas'; end if;
  perform private.assert_no_card_secret(i.id,body);
  insert into private.order_item_disputes(order_item_id,reason) values(i.id,p_reason) returning id into d;
  insert into private.order_item_messages(dispute_id,author,role,body) values(d,u,'buyer',body);
  update private.order_items set delivery='disputed',payout_status='on_hold' where id=i.id;
  perform private.order_item_event(i,'dispute_opened');
  perform private.order_item_notice(i,'dispute_opened','En dispyt har öppnats',d,'dispute_opened',u);
  return d;
end $$;

-- An admin gains thread access only after escalation, and cannot adjudicate
-- a transaction in which they are personally the buyer or seller.
create function private.order_case_role(p_case uuid) returns text
language sql stable security definer set search_path='' as $$
  select case when auth.uid()=o.buyer then 'buyer' when auth.uid()=i.seller then 'seller'
    when d.escalated_at is not null and public.is_passiton_admin() then 'admin' end
  from private.order_item_disputes d join private.order_items i on i.id=d.order_item_id
  join private.orders o on o.id=i.order_id where d.id=p_case and auth.uid() is not null
$$;

-- Separate private bucket: random case/file IDs only (no user UUID in paths).
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('passiton-order-evidence','passiton-order-evidence',false,3145728,array['image/jpeg','image/png','image/webp']);

create function public.can_access_order_evidence(p_path text,p_upload boolean default false) returns boolean
language plpgsql stable security definer set search_path='' as $$
declare d private.order_item_disputes; r text;
begin
  if auth.uid() is null or p_path is null or p_path !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'
    then return false; end if;
  select * into d from private.order_item_disputes where id=split_part(p_path,'/',1)::uuid;
  if not found then return false; end if;
  r:=private.order_case_role(d.id);
  if r is null then return false; end if;
  if p_upload then
    return d.status in ('open','escalated') and (r<>'admin' or d.status='escalated') and
      (select count(*) from storage.objects where bucket_id='passiton-order-evidence'
        and owner_id=auth.uid()::text and split_part(name,'/',1)=d.id::text)<30;
  end if;
  return exists(select 1 from private.order_item_messages where dispute_id=d.id and evidence_path=p_path);
end $$;
create policy passiton_order_evidence_upload on storage.objects for insert to authenticated
  with check(bucket_id='passiton-order-evidence' and public.can_access_order_evidence(name,true));
create policy passiton_order_evidence_read on storage.objects for select to authenticated
  using(bucket_id='passiton-order-evidence' and public.can_access_order_evidence(name,false));

create function public.order_case_thread(p_case uuid,p_offset integer default 0) returns setof jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if private.order_case_role(p_case) is null then raise exception 'Ingen behörighet till ärendet'; end if;
  return query select jsonb_build_object('role',m.role,'own',coalesce(m.author=auth.uid(),false),'body',m.body,
    'evidence_path',m.evidence_path,'created_at',m.created_at)
  from (select * from private.order_item_messages where dispute_id=p_case order by created_at desc,id desc
    limit 100 offset greatest(0,coalesce(p_offset,0))) m order by m.created_at,m.id;
end $$;

create function public.order_post_case_message(p_case uuid,p_body text,p_evidence_path text default null) returns void
language plpgsql security definer set search_path='' as $$
declare d private.order_item_disputes; i private.order_items; r text; u uuid:=auth.uid();
  body text:=trim(coalesce(p_body,'')); mid uuid;
begin
  select * into strict d from private.order_item_disputes where id=p_case;
  i:=private.lock_paid_item(d.order_item_id);
  select * into strict d from private.order_item_disputes where id=p_case for update;
  r:=private.order_case_role(d.id);
  if r is null or d.status not in ('open','escalated') or (r='admin' and d.status<>'escalated')
    or char_length(body)>2000 or (body='' and p_evidence_path is null)
    then raise exception 'Meddelandet är inte tillåtet'; end if;
  if (select count(*) from private.order_item_messages where dispute_id=d.id and author=u
    and created_at>now()-interval '1 minute')>=15
    or (select count(*) from private.order_item_messages where dispute_id=d.id)>=500
    then raise exception 'Meddelandegränsen har nåtts'; end if;
  perform private.assert_no_card_secret(i.id,body);
  if p_evidence_path is not null and (
    p_evidence_path !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$'
    or split_part(p_evidence_path,'/',1)<>d.id::text
    or not exists(select 1 from storage.objects where bucket_id='passiton-order-evidence'
      and name=p_evidence_path and owner_id=u::text and created_at>=d.opened_at)
  ) then raise exception 'Ogiltigt bildbevis'; end if;
  insert into private.order_item_messages(dispute_id,author,role,body,evidence_path)
    values(d.id,u,r,case when body='' then 'Bildbevis bifogat' else body end,p_evidence_path) returning id into mid;
  perform private.order_item_notice(i,'message:'||mid,'Nytt meddelande i dispyt',d.id,'dispute_message',u,
    case when d.status='escalated' then 'disputes' end);
end $$;

create function public.order_case_action(p_case uuid,p_action text,p_reason text default null) returns void
language plpgsql security definer set search_path='' as $$
declare d private.order_item_disputes; i private.order_items; r text; note text:=trim(coalesce(p_reason,'')); msg text;
begin
  select * into strict d from private.order_item_disputes where id=p_case;
  i:=private.lock_paid_item(d.order_item_id);
  select * into strict d from private.order_item_disputes where id=p_case for update;
  r:=private.order_case_role(d.id);
  if r is null or i.delivery<>'disputed' or d.status not in ('open','escalated') then raise exception 'Ärendet är inte aktivt'; end if;
  if p_action='escalate' and r in ('buyer','seller') and d.status='open' then
    if d.opened_at+interval '24 hours'>now() and not exists(select 1 from private.order_item_messages where dispute_id=d.id and role='seller')
      then raise exception 'Invänta säljarens svar eller 24 timmar'; end if;
    update private.order_item_disputes set status='escalated',escalated_at=now() where id=d.id;
    msg:='Ärendet är eskalerat till PassItOn';
    perform private.order_item_notice(i,'escalated',msg,d.id,'dispute_updated',null,'disputes');
  elsif (p_action='withdraw' and r='buyer') or (p_action in ('release','refund') and r='admin' and d.status='escalated') then
    if r='admin' then
      if char_length(note) not between 3 and 500 then raise exception 'En motivering krävs'; end if;
      perform private.assert_no_card_secret(i.id,note);
      insert into private.admin_audit_log(subject,action,reason) values(i.id,'dispute_'||p_action,note);
    end if;
    if p_action='refund' then
      update private.order_item_disputes set status='refund_required',resolution='refund_required' where id=d.id;
      update private.order_items set delivery='refund_required',payout_status='on_hold' where id=i.id;
      msg:='PassItOn har beslutat om återbetalning · inväntar betalningshantering';
      perform private.order_item_notice(i,'refund_required',msg,d.id,'dispute_updated',null,'delivery');
    else
      update private.order_item_disputes set status='resolved',resolved_at=now(),
        resolution=case when p_action='withdraw' then 'withdrawn' else 'release_simulated' end where id=d.id;
      perform private.complete_order_item(i,'dispute_'||p_action);
      msg:='Ärendet avslutades · säljarutbetalningen är simulerad';
      perform private.order_item_notice(i,'dispute_resolved',msg,d.id,'dispute_resolved');
    end if;
  else raise exception 'Åtgärden är inte tillåten'; end if;
  insert into private.order_item_messages(dispute_id,role,body) values(d.id,'system',msg);
  if p_action not in ('withdraw','release') then perform private.order_item_event(i,'dispute_'||p_action); end if;
end $$;

-- Participant/admin views contain only permitted rows; no identities or codes.
create function public.order_delivery_page(p_admin boolean default false,p_filter text default 'all',
  p_offset integer default 0,p_search text default '') returns setof jsonb
language plpgsql stable security definer set search_path='' as $$
declare u uuid:=auth.uid(); a boolean:=coalesce(p_admin,false); q text:='%'||left(coalesce(p_search,''),120)||'%';
begin
  if u is null or (a and not public.is_passiton_admin()) or p_filter is null or p_filter not in ('all','review','cases')
    then raise exception 'Behörighet saknas'; end if;
  return query
  select jsonb_build_object(
    'id',i.id,'order_id',o.id,'number',o.number,'brand',i.brand,'value',i.face_value,'price',i.price,
    'seller_amount',i.seller_amount,'delivery',i.delivery,'payout_status',i.payout_status,
    'role',case when a then 'admin' when o.buyer=u then 'buyer' else 'seller' end,
    'expires_on',l.expires_on,'balance_url',b.balance_url,'method',b.method,'delivered_at',i.delivered_at,
    'review_deadline',i.review_deadline,'settled_at',i.settled_at,'refund_pending',o.refund_pending,
    'can_review',a and u not in(o.buyer,i.seller) and not o.refund_pending and t.status='succeeded' and i.delivery='awaiting_final_balance_check',
    'can_reveal',not a and o.buyer=u and not o.refund_pending and t.status='succeeded' and i.delivered_at is not null and i.delivery in ('delivered','disputed','completed'),
    'can_confirm',not a and o.buyer=u and not o.refund_pending and i.delivery='delivered',
    'can_dispute',not a and o.buyer=u and not o.refund_pending and i.delivery='delivered' and i.review_deadline>now(),
    'can_refund_order',a and o.status='processing' and t.status='succeeded' and
      not exists(select 1 from private.order_items x where x.order_id=o.id and (x.delivery<>'refund_required' or x.seller=u))
      and u<>o.buyer and (i.delivery='refund_required' or o.refund_pending),
    'case',case when d.id is not null then jsonb_build_object('id',d.id,'reason',d.reason,'status',d.status,'resolution',d.resolution,
      'opened_at',d.opened_at,'escalated_at',d.escalated_at,'resolved_at',d.resolved_at,
      'can_read',case when a then private.order_case_role(d.id)='admin' else private.order_case_role(d.id) in ('buyer','seller') end,
      'can_post',not o.refund_pending and d.status in ('open','escalated') and
        (case when a then private.order_case_role(d.id)='admin' and d.status='escalated' else private.order_case_role(d.id) in ('buyer','seller') end),
      'can_escalate',not a and d.status='open' and (d.opened_at+interval '24 hours'<=now() or
        exists(select 1 from private.order_item_messages m where m.dispute_id=d.id and m.role='seller')),
      'can_withdraw',not a and o.buyer=u and d.status in ('open','escalated'),
      'can_resolve',a and private.order_case_role(d.id)='admin' and d.status='escalated') end)
  from private.order_items i join private.orders o on o.id=i.order_id
  join private.payment_transactions t on t.order_id=o.id
  join public.gift_card_listings l on l.id=i.listing
  join public.gift_card_brands b on b.name=i.brand
  left join private.order_item_disputes d on d.order_item_id=i.id
  where (a or o.buyer=u or i.seller=u) and t.provider='paypal_sandbox' and t.status in ('succeeded','refunded')
    and (p_filter='all' or (p_filter='review' and i.delivery in ('awaiting_final_balance_check','refund_required')) or (p_filter='cases' and d.id is not null))
    and (o.number ilike q or i.brand ilike q)
  order by case when a and i.delivery='awaiting_final_balance_check' then 0 when a and d.status='escalated' then 1 else 2 end,
    o.created_at desc,i.id limit 25 offset greatest(0,coalesce(p_offset,0));
end $$;

-- Preserve Patch 02's PayPal verification/refund implementation, but reserve
-- full refunds BEFORE calling PayPal and disallow them for mixed delivered/
-- completed orders. A partial refund is intentionally NOT simulated as paid.
alter function public.paypal_order_step(uuid,uuid,text,text,text) set schema private;
alter function private.paypal_order_step(uuid,uuid,text,text,text) rename to paypal_order_step_v2;
revoke all on function private.paypal_order_step_v2(uuid,uuid,text,text,text) from public,anon,authenticated,service_role;
create function public.paypal_order_step(p_order uuid,p_actor uuid,p_step text,p_ref text default null,p_reason text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare o private.orders; t private.payment_transactions; i private.order_items; d private.order_item_disputes; result jsonb;
begin
  if p_step not in ('refund_read','refund_reference','refunded') then
    return private.paypal_order_step_v2(p_order,p_actor,p_step,p_ref,p_reason);
  end if;
  select * into strict o from private.orders where id=p_order for update;
  select * into strict t from private.payment_transactions where order_id=o.id and provider='paypal_sandbox' for update;
  if p_actor is null or not exists(select 1 from private.passiton_admins where user_id=p_actor)
    or o.buyer=p_actor or exists(select 1 from private.order_items where order_id=o.id and seller=p_actor)
    or char_length(trim(coalesce(p_reason,''))) not between 3 and 500
    then raise exception 'Admin och motivering krävs'; end if;
  if t.status='refunded' then return private.paypal_order_step_v2(p_order,p_actor,p_step,p_ref,p_reason); end if;
  if p_step='refund_read' then
    if o.status<>'processing' or t.status<>'succeeded' or exists(select 1 from private.order_items
      where order_id=o.id and delivery not in ('awaiting_final_balance_check','refund_required'))
      or (exists(select 1 from private.order_items where order_id=o.id and delivery='refund_required') and exists(select 1 from private.order_items where order_id=o.id and delivery<>'refund_required'))
      then raise exception 'Helåterbetalning är inte säker för denna order. Delåterbetalning krävs.'; end if;
    update private.orders set refund_pending=true where id=o.id;
  elsif not o.refund_pending then raise exception 'Återbetalning har inte reserverats';
  end if;
  result:=private.paypal_order_step_v2(p_order,p_actor,p_step,p_ref,p_reason);
  if p_step='refunded' and result->>'status'='refunded' then
    update private.orders set refund_pending=false where id=o.id;
    for i in select * from private.order_items where order_id=o.id order by id for update loop
      update private.order_items set delivery='refunded',payout_status='cancelled',settled_at=now() where id=i.id;
      select * into d from private.order_item_disputes where order_item_id=i.id for update;
      if found then
        update private.order_item_disputes set status='resolved',resolution='refunded',resolved_at=now() where id=d.id;
        insert into private.order_item_messages(dispute_id,role,body) values(d.id,'system','PayPal Sandbox har bekräftat återbetalningen.');
        perform private.order_item_notice(i,'refund_confirmed','Återbetalningen är bekräftad i PayPal Sandbox',d.id,'dispute_resolved');
      end if;
      perform private.order_item_event(i,'refund_confirmed');
    end loop;
  end if;
  return result;
end $$;
revoke all on function public.paypal_order_step(uuid,uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.paypal_order_step(uuid,uuid,text,text,text) to service_role;

create or replace function public.my_order_totals() returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('value',coalesce(sum(i.face_value),0),'saved',coalesce(sum(i.face_value-i.price),0))
  from private.order_items i join private.orders o on o.id=i.order_id
  where o.buyer=auth.uid() and o.status in ('processing','completed') and i.delivery not in ('refund_required','refunded')
$$;

-- Database clock, not a browser timer, determines automatic settlement.
create function private.settle_order_deliveries() returns void language plpgsql security definer set search_path='' as $$
declare oid uuid; i private.order_items;
begin
  for oid in select o.id from private.orders o join private.payment_transactions t on t.order_id=o.id
    where o.status='processing' and not o.refund_pending and t.status='succeeded' and t.provider='paypal_sandbox'
      and exists(select 1 from private.order_items x where x.order_id=o.id and x.delivery='delivered' and x.review_deadline<=now())
    order by o.id limit 100 for update of o skip locked loop
    for i in select * from private.order_items where order_id=oid and delivery='delivered' and review_deadline<=now() order by id for update loop
      perform private.complete_order_item(i,'review_expired');
    end loop;
  end loop;
end $$;
select cron.schedule('passiton-delivery-settlement','* * * * *','select private.settle_order_deliveries()');

do $$ declare sig text; begin
  foreach sig in array array['lock_paid_item(uuid)','order_item_event(private.order_items,text)',
    'order_item_notice(private.order_items,text,text,uuid,text,uuid,text)','assert_no_card_secret(uuid,text)',
    'complete_order_item(private.order_items,text)','order_case_role(uuid)','settle_order_deliveries()'] loop
    execute 'revoke all on function private.'||sig||' from public,anon,authenticated';
  end loop;
  foreach sig in array array['order_delivery_credentials(uuid,boolean)','order_review_delivery(uuid,text,numeric,date,text)',
    'order_confirm_delivery(uuid)','order_open_dispute(uuid,text,text)','can_access_order_evidence(text,boolean)',
    'order_case_thread(uuid,integer)','order_post_case_message(uuid,text,text)','order_case_action(uuid,text,text)',
    'order_delivery_page(boolean,text,integer,text)'] loop
    execute 'revoke all on function public.'||sig||' from public,anon';
    execute 'grant execute on function public.'||sig||' to authenticated';
  end loop;
end $$;
commit;
