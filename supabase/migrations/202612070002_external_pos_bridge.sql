-- External POS bridge foundation: secure connection registry + idempotent import inbox.
-- Provider credentials are never stored here; only a vault reference is allowed.
create table if not exists public.external_pos_connections (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  outlet_id uuid references public.outlets(id) on delete set null,
  provider text not null check (provider in ('petpooja','posist','rista','gofrugal','marg','zoho','vyapar','mybillbook','generic_csv','custom_api')),
  display_name text not null,
  status text not null default 'pending' check (status in ('pending','connected','paused','error','disconnected')),
  external_account_id text,
  credential_ref text,
  field_mapping jsonb not null default '{}'::jsonb,
  last_synced_at timestamptz,
  last_error text,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (business_id, provider, external_account_id)
);
create index if not exists external_pos_connections_business_idx
  on public.external_pos_connections(business_id, created_at desc);

create table if not exists public.external_pos_import_batches (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  connection_id uuid not null references public.external_pos_connections(id) on delete cascade,
  source_type text not null check (source_type in ('csv','api','webhook','manual')),
  status text not null default 'received' check (status in ('received','processing','completed','partial','failed')),
  received_count integer not null default 0 check (received_count >= 0),
  inserted_count integer not null default 0 check (inserted_count >= 0),
  duplicate_count integer not null default 0 check (duplicate_count >= 0),
  rejected_count integer not null default 0 check (rejected_count >= 0),
  error_summary jsonb not null default '[]'::jsonb,
  started_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists external_pos_batches_business_idx
  on public.external_pos_import_batches(business_id, started_at desc);

create table if not exists public.external_pos_sales_inbox (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  connection_id uuid not null references public.external_pos_connections(id) on delete cascade,
  batch_id uuid not null references public.external_pos_import_batches(id) on delete cascade,
  external_sale_id text not null,
  external_outlet_id text,
  external_ordered_at timestamptz,
  currency text not null default 'INR',
  subtotal numeric(14,2) not null default 0 check (subtotal >= 0),
  discount numeric(14,2) not null default 0 check (discount >= 0),
  tax numeric(14,2) not null default 0 check (tax >= 0),
  total numeric(14,2) not null check (total >= 0),
  payment_method text,
  payment_status text,
  raw_payload jsonb not null,
  reconciliation_status text not null default 'unreviewed' check (reconciliation_status in ('unreviewed','matched','imported','ignored','needs_review')),
  canonical_order_id uuid references public.orders(id) on delete set null,
  received_at timestamptz not null default now(),
  unique (business_id, connection_id, external_sale_id)
);
create index if not exists external_pos_sales_inbox_business_idx
  on public.external_pos_sales_inbox(business_id, external_ordered_at desc);

alter table public.external_pos_connections enable row level security;
alter table public.external_pos_import_batches enable row level security;
alter table public.external_pos_sales_inbox enable row level security;

drop policy if exists external_pos_connections_member_read on public.external_pos_connections;
create policy external_pos_connections_member_read on public.external_pos_connections
  for select to authenticated using (public.is_authorized_business_member(business_id, array['owner','admin','manager']));
drop policy if exists external_pos_batches_member_read on public.external_pos_import_batches;
create policy external_pos_batches_member_read on public.external_pos_import_batches
  for select to authenticated using (public.is_authorized_business_member(business_id, array['owner','admin','manager']));
drop policy if exists external_pos_sales_member_read on public.external_pos_sales_inbox;
create policy external_pos_sales_member_read on public.external_pos_sales_inbox
  for select to authenticated using (public.is_authorized_business_member(business_id, array['owner','admin','manager']));

create or replace function public.ingest_external_pos_sales(
  p_business_id uuid,
  p_connection_id uuid,
  p_source_type text,
  p_sales jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_connection public.external_pos_connections%rowtype;
  v_batch_id uuid := gen_random_uuid();
  v_item jsonb;
  v_inserted integer := 0;
  v_duplicates integer := 0;
  v_rejected integer := 0;
  v_sale_id text;
  v_total numeric(14,2);
  v_ordered_at timestamptz;
  v_count integer := 0;
begin
  if v_user is null then raise exception 'Authentication required'; end if;
  if not public.is_authorized_business_member(p_business_id, array['owner','admin','manager']) then
    raise exception 'Owner, admin or manager access required';
  end if;
  if p_source_type not in ('csv','api','webhook','manual') then raise exception 'Unsupported import source'; end if;
  if p_sales is null or jsonb_typeof(p_sales) <> 'array' or jsonb_array_length(p_sales) = 0 then
    raise exception 'At least one external sale is required';
  end if;
  if jsonb_array_length(p_sales) > 1000 then raise exception 'Import batch limit is 1000 sales'; end if;
  select * into v_connection from public.external_pos_connections
    where id=p_connection_id and business_id=p_business_id for update;
  if not found then raise exception 'External POS connection not found for this business'; end if;
  if v_connection.status not in ('connected','pending') then raise exception 'External POS connection is not active'; end if;

  insert into public.external_pos_import_batches(business_id,connection_id,source_type,status,received_count)
  values(p_business_id,p_connection_id,p_source_type,'processing',jsonb_array_length(p_sales))
  returning id into v_batch_id;

  for v_item in select value from jsonb_array_elements(p_sales) as x(value) loop
    begin
      v_sale_id := nullif(trim(v_item->>'external_sale_id'),'');
      v_total := nullif(v_item->>'total','')::numeric;
      v_ordered_at := nullif(v_item->>'ordered_at','')::timestamptz;
      if v_sale_id is null or v_total is null or v_total < 0 then
        v_rejected := v_rejected + 1;
        continue;
      end if;
      insert into public.external_pos_sales_inbox(
        business_id,connection_id,batch_id,external_sale_id,external_outlet_id,external_ordered_at,
        currency,subtotal,discount,tax,total,payment_method,payment_status,raw_payload
      ) values (
        p_business_id,p_connection_id,v_batch_id,v_sale_id,nullif(v_item->>'external_outlet_id',''),v_ordered_at,
        coalesce(nullif(v_item->>'currency',''),'INR'),
        greatest(0,coalesce(nullif(v_item->>'subtotal','')::numeric,0)),
        greatest(0,coalesce(nullif(v_item->>'discount','')::numeric,0)),
        greatest(0,coalesce(nullif(v_item->>'tax','')::numeric,0)),
        v_total,nullif(v_item->>'payment_method',''),nullif(v_item->>'payment_status',''),v_item
      ) on conflict (business_id,connection_id,external_sale_id) do nothing;
      if found then v_inserted := v_inserted + 1; else v_duplicates := v_duplicates + 1; end if;
    exception when others then
      v_rejected := v_rejected + 1;
    end;
  end loop;

  update public.external_pos_import_batches set
    inserted_count=v_inserted,duplicate_count=v_duplicates,rejected_count=v_rejected,
    status=case when v_rejected > 0 and v_inserted > 0 then 'partial'
                when v_rejected > 0 and v_inserted = 0 then 'failed' else 'completed' end,
    completed_at=now()
  where id=v_batch_id and business_id=p_business_id;
  update public.external_pos_connections set last_synced_at=now(),
    status='connected',last_error=null,updated_at=now()
  where id=p_connection_id and business_id=p_business_id;
  return jsonb_build_object('batch_id',v_batch_id,'received',jsonb_array_length(p_sales),
    'inserted',v_inserted,'duplicates',v_duplicates,'rejected',v_rejected,
    'canonical_orders_created',0,'requires_reconciliation',true);
end;
$$;

revoke all on function public.ingest_external_pos_sales(uuid,uuid,text,jsonb) from public;
grant execute on function public.ingest_external_pos_sales(uuid,uuid,text,jsonb) to authenticated;
