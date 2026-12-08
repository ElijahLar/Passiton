-- Patch 01: verification settings is a singleton; always scope updates explicitly.
-- This replaces the existing RPC in place without changing its signature or grants.
begin;

create or replace function public.save_verification_brand(
  p_brand text,
  p_data jsonb,
  p_days integer
) returns void
language plpgsql security definer set search_path = ''
as $$
declare
  b public.gift_card_brands%rowtype;
begin
  if not public.is_passiton_admin() then
    raise exception 'Admin krävs';
  end if;

  select * into strict b
  from public.gift_card_brands
  where name = p_brand
  for update;

  if (
    b.ignore_spaces is distinct from coalesce((p_data->>'ignore_spaces')::boolean, false)
    or b.ignore_hyphens is distinct from coalesce((p_data->>'ignore_hyphens')::boolean, false)
  ) and exists (
    select 1 from public.gift_card_listings where brand = p_brand
  ) then
    raise exception 'Normalisering av registrerade kort kräver migrering av fingeravtrycken';
  end if;

  update public.gift_card_brands
  set
    ignore_spaces = coalesce((p_data->>'ignore_spaces')::boolean, false),
    ignore_hyphens = coalesce((p_data->>'ignore_hyphens')::boolean, false),
    category = p_data->>'category',
    status = p_data->>'status',
    digital = (p_data->>'digital')::boolean,
    balance_url = nullif(p_data->>'balance_url', ''),
    method = p_data->>'method',
    validity_info = p_data->>'validity_info',
    code_pattern = p_data->>'code_pattern',
    pin_required = (p_data->>'pin_required')::boolean,
    pin_pattern = p_data->>'pin_pattern',
    reviewed_at = case
      when b.status = 'active'
       and b.balance_url is not distinct from nullif(p_data->>'balance_url', '')
       and b.method = p_data->>'method'
       and b.code_pattern = p_data->>'code_pattern'
       and b.pin_pattern = p_data->>'pin_pattern'
       and b.pin_required = (p_data->>'pin_required')::boolean
      then b.reviewed_at
      else now()
    end
  where name = p_brand;

  perform '' ~ (p_data->>'code_pattern'), '' ~ (p_data->>'pin_pattern');

  insert into private.brand_notes values (p_brand, p_data->>'notes')
  on conflict (brand) do update set notes = excluded.notes;

  -- Explicit singleton predicate avoids the database's unrestricted-UPDATE guard.
  update private.verification_settings
  set days = p_days
  where singleton = true;
  if not found then
    raise exception 'Verifieringsinställningar saknas';
  end if;

  insert into private.card_events(event) values ('catalog:' || p_brand);
  perform private.refresh_card_reviews();
end;
$$;

commit;
