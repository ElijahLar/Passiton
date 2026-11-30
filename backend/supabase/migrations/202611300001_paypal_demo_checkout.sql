begin;
alter table public.paypal_sandbox_payments
  add column demo_order_id uuid unique references public.demo_orders(id),
  drop constraint paypal_sandbox_payments_amount_check,
  drop constraint paypal_sandbox_flow_terms,
  add constraint paypal_sandbox_flow_terms check (
    (demo_order_id is null and amount = 10 and (
      (flow_version = 1 and platform_fee_amount = 0 and disbursement_mode = 'INSTANT') or
      (flow_version = 2 and platform_fee_amount = 1 and disbursement_mode = 'DELAYED' and partner_merchant_id is not null)))
    or (demo_order_id is not null and flow_version = 2 and amount > 0 and platform_fee_amount > 0
      and platform_fee_amount = round(amount * 0.05, 2) and request_id = demo_order_id
      and disbursement_mode = 'DELAYED' and partner_merchant_id is not null)
  );

create function public.claim_demo_paypal_release(payment uuid, buyer uuid)
returns setof public.paypal_sandbox_payments language plpgsql set search_path = '' as $$
declare
  p public.paypal_sandbox_payments%rowtype;
  d public.demo_orders%rowtype;
begin
  select * into strict p from public.paypal_sandbox_payments
    where id = payment and buyer_id = buyer and status = 'completed' for update;
  if p.release_status <> 'not_requested' then return; end if;
  select * into strict d from public.demo_orders where id = p.demo_order_id and buyer_id = buyer for update;
  if d.status not in ('held','released') or exists (
    select 1 from public.demo_disputes where order_id = d.id
  ) then raise exception 'Beställningen kan inte godkännas'; end if;
  if d.status = 'held' then
    update public.demo_orders set status='released', settled_at=now() where id=d.id;
  end if;
  return query update public.paypal_sandbox_payments set release_status='requested',
    release_requested_at=now(), updated_at=now() where id=p.id returning *;
end;
$$;
revoke all on function public.claim_demo_paypal_release(uuid, uuid) from public, anon, authenticated;
grant execute on function public.claim_demo_paypal_release(uuid, uuid) to service_role;
commit;
