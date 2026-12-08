-- Expose the order date in the authorized delivery projection. Existing grants and checks are preserved.
create or replace function public.order_delivery_page(p_admin boolean default false,p_filter text default 'all',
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
    'created_at',o.created_at,'expires_on',l.expires_on,'balance_url',b.balance_url,'method',b.method,'delivered_at',i.delivered_at,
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
