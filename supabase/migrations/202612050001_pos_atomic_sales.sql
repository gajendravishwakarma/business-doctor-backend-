-- POS core: atomic bill, order items, stock deduction and payment ledger.
-- Additive migration only. All writes are tenant-scoped and idempotent.
alter table public.orders
  add column if not exists items jsonb not null default '[]'::jsonb,
  add column if not exists payment_method text,
  add column if not exists notes text,
  add column if not exists idempotency_key text,
  add column if not exists created_by uuid references auth.users(id);

create unique index if not exists orders_business_idempotency_key_uidx
  on public.orders(business_id, idempotency_key)
  where idempotency_key is not null;

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  order_id uuid not null references public.orders(id) on delete cascade,
  product_id uuid references public.products(id) on delete set null,
  product_name text not null,
  sku text,
  quantity numeric(14,3) not null check (quantity > 0),
  unit_price numeric(14,2) not null check (unit_price >= 0),
  unit_cost numeric(14,2) not null default 0 check (unit_cost >= 0),
  line_total numeric(14,2) not null check (line_total >= 0),
  created_at timestamptz not null default now()
);
create index if not exists order_items_order_idx on public.order_items(business_id, order_id);

create table if not exists public.inventory_movements (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  movement_type text not null check (movement_type in ('sale','purchase_restock','adjustment','return','wastage')),
  quantity_change numeric(14,3) not null,
  balance_after numeric(14,3) not null check (balance_after >= 0),
  reference_id uuid,
  reason text not null,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);
create index if not exists inventory_movements_product_idx on public.inventory_movements(business_id, product_id, created_at desc);

alter table public.order_items enable row level security;
alter table public.inventory_movements enable row level security;

drop policy if exists order_items_member_select on public.order_items;
create policy order_items_member_select on public.order_items for select to authenticated
using (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']));
drop policy if exists inventory_movements_member_select on public.inventory_movements;
create policy inventory_movements_member_select on public.inventory_movements for select to authenticated
using (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']));

create or replace function public.create_pos_sale(
  p_business_id uuid,
  p_customer_id uuid,
  p_items jsonb,
  p_discount_amount numeric default 0,
  p_tax_amount numeric default 0,
  p_payment_method text default 'cash',
  p_payment_status text default 'paid',
  p_idempotency_key text default null,
  p_notes text default null
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_existing public.orders%rowtype;
  v_order_id uuid := gen_random_uuid();
  v_order_number text;
  v_item jsonb;
  v_product_id uuid;
  v_qty numeric(14,3);
  v_name text;
  v_sku text;
  v_price numeric(14,2);
  v_cost numeric(14,2);
  v_stock numeric(14,3);
  v_subtotal numeric(14,2) := 0;
  v_discount numeric(14,2);
  v_tax numeric(14,2);
  v_total numeric(14,2);
  v_currency text;
  v_customer_name text;
  v_line jsonb;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if not public.is_authorized_business_member(p_business_id, array['owner','admin','manager','staff']) then
    raise exception 'You do not have access to this business';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'At least one cart item is required';
  end if;
  if coalesce(length(trim(p_idempotency_key)),0) < 12 then
    raise exception 'A valid idempotency key is required';
  end if;
  if p_payment_method not in ('cash','upi','card','bank_transfer','credit') then
    raise exception 'Unsupported payment method';
  end if;
  if p_payment_status not in ('paid','pending') then
    raise exception 'Unsupported payment status';
  end if;
  if p_payment_method = 'credit' and p_payment_status <> 'pending' then
    raise exception 'Credit sales must remain pending until paid';
  end if;
  if p_discount_amount < 0 or p_tax_amount < 0 then raise exception 'Discount and tax cannot be negative'; end if;

  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text, 0));
  select * into v_existing from public.orders
    where business_id=p_business_id and idempotency_key=p_idempotency_key;
  if found then
    return jsonb_build_object('order_id',v_existing.id,'order_number',v_existing.order_number,
      'subtotal',v_existing.subtotal,'discount',v_existing.discount,'tax',v_existing.tax,
      'total',v_existing.total,'payment_status',v_existing.payment_status,'idempotent_replay',true);
  end if;

  select currency into v_currency from public.businesses where id=p_business_id;
  if not found then raise exception 'Business not found'; end if;
  if p_customer_id is not null then
    select name into v_customer_name from public.customers
      where id=p_customer_id and business_id=p_business_id;
    if not found then raise exception 'Customer does not belong to this business'; end if;
  end if;

  -- Lock each product and calculate subtotal using the trusted catalogue price.
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_product_id := (v_item->>'product_id')::uuid;
    v_qty := (v_item->>'quantity')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'Item quantity must be greater than zero'; end if;
    select name, sku, selling_price, cost_price, stock_quantity
      into v_name, v_sku, v_price, v_cost, v_stock
      from public.products
      where id=v_product_id and business_id=p_business_id and status <> 'discontinued'
      for update;
    if not found then raise exception 'Product not found in this business'; end if;
    if coalesce(v_stock,0) < v_qty then raise exception 'Insufficient stock for % (available %, requested %)',v_name,coalesce(v_stock,0),v_qty; end if;
    v_subtotal := v_subtotal + round(v_price * v_qty,2);
  end loop;

  v_discount := least(coalesce(p_discount_amount,0),v_subtotal);
  v_tax := round(coalesce(p_tax_amount,0),2);
  v_total := greatest(0,round(v_subtotal-v_discount+v_tax,2));
  v_order_number := 'POS-' || to_char(now() at time zone 'Asia/Kolkata','YYYYMMDD') || '-' || upper(substr(replace(v_order_id::text,'-',''),1,6));

  insert into public.orders(id,business_id,customer_id,order_number,subtotal,discount,tax,total,
    payment_status,order_status,source,ordered_at,items,payment_method,notes,idempotency_key,created_by)
  values(v_order_id,p_business_id,p_customer_id,v_order_number,v_subtotal,v_discount,v_tax,v_total,
    p_payment_status,case when p_payment_status='paid' then 'completed' else 'pending' end,
    'pos',now(),'[]'::jsonb,p_payment_method,left(coalesce(p_notes,''),500),p_idempotency_key,v_user_id);

  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_product_id := (v_item->>'product_id')::uuid;
    v_qty := (v_item->>'quantity')::numeric;
    select name, sku, selling_price, cost_price, stock_quantity
      into v_name, v_sku, v_price, v_cost, v_stock
      from public.products
      where id=v_product_id and business_id=p_business_id
      for update;
    if coalesce(v_stock,0) < v_qty then raise exception 'Insufficient stock for %',v_name; end if;
    update public.products set stock_quantity=stock_quantity-v_qty,
      status=case when stock_quantity-v_qty <= 0 then 'out_of_stock'
                  when reorder_level > 0 and stock_quantity-v_qty <= reorder_level then 'low_stock'
                  else 'active' end,
      updated_at=now()
      where id=v_product_id and business_id=p_business_id
      returning stock_quantity into v_stock;

    insert into public.order_items(business_id,order_id,product_id,product_name,sku,quantity,unit_price,unit_cost,line_total)
    values(p_business_id,v_order_id,v_product_id,v_name,v_sku,v_qty,v_price,v_cost,round(v_price*v_qty,2));
    insert into public.inventory_movements(business_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by)
    values(p_business_id,v_product_id,'sale',-v_qty,v_stock,v_order_id,'POS sale '||v_order_number,v_user_id);
  end loop;

  select coalesce(jsonb_agg(jsonb_build_object('product_id',product_id,'name',product_name,'sku',sku,
    'quantity',quantity,'unit_price',unit_price,'unit_cost',unit_cost,'total',line_total)), '[]'::jsonb)
    into v_line from public.order_items where business_id=p_business_id and order_id=v_order_id;
  update public.orders set items=v_line where id=v_order_id and business_id=p_business_id;

  insert into public.payment_transactions(business_id,customer_id,order_id,provider,provider_order_id,amount,currency,
    status,payment_method,idempotency_key,provider_signature_verified,paid_at,metadata)
  values(p_business_id,p_customer_id,v_order_id,'manual_pos',v_order_number,v_total,coalesce(v_currency,'INR'),
    case when p_payment_status='paid' then 'captured' else 'pending' end,p_payment_method,
    p_idempotency_key||':payment',false,case when p_payment_status='paid' then now() else null end,
    jsonb_build_object('source','pos','recorded_manually',true,'gateway_verified',false));

  if p_customer_id is not null then
    update public.customers set total_orders=coalesce(total_orders,0)+1,
      total_spend=coalesce(total_spend,0)+v_total,last_activity_at=now(),updated_at=now()
      where id=p_customer_id and business_id=p_business_id;
    if p_payment_method='credit' then
      insert into public.customer_ledger_entries(business_id,customer_id,customer_name,entry_type,amount,currency,
        reference_type,reference_id,notes,recorded_by)
      values(p_business_id,p_customer_id,v_customer_name,'charge',v_total,coalesce(v_currency,'INR'),
        'order',v_order_id::text,'POS credit sale '||v_order_number,v_user_id);
    end if;
  end if;

  return jsonb_build_object('order_id',v_order_id,'order_number',v_order_number,
    'subtotal',v_subtotal,'discount',v_discount,'tax',v_tax,'total',v_total,
    'payment_status',p_payment_status,'idempotent_replay',false);
end;
$$;

revoke all on function public.create_pos_sale(uuid,uuid,jsonb,numeric,numeric,text,text,text,text) from public;
grant execute on function public.create_pos_sale(uuid,uuid,jsonb,numeric,numeric,text,text,text,text) to authenticated;

comment on function public.create_pos_sale(uuid,uuid,jsonb,numeric,numeric,text,text,text,text) is
  'Atomically creates a POS sale, stores line items, deducts tenant inventory, writes movement and manual payment ledger, and prevents duplicate submission.';
