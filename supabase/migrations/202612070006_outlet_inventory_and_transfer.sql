create table if not exists public.outlet_inventory (
 id uuid primary key default gen_random_uuid(),
 business_id uuid not null references public.businesses(id) on delete cascade,
 outlet_id uuid not null references public.outlets(id) on delete cascade,
 product_id uuid not null references public.products(id) on delete cascade,
 quantity numeric(14,3) not null default 0 check(quantity>=0),
 low_stock_threshold numeric(14,3) not null default 0 check(low_stock_threshold>=0),
 updated_at timestamptz not null default now(),
 unique(business_id,outlet_id,product_id)
);
create index if not exists outlet_inventory_business_outlet_idx on public.outlet_inventory(business_id,outlet_id,product_id);

create table if not exists public.outlet_inventory_movements (
 id uuid primary key default gen_random_uuid(),
 business_id uuid not null references public.businesses(id) on delete cascade,
 outlet_id uuid not null references public.outlets(id) on delete cascade,
 product_id uuid not null references public.products(id) on delete cascade,
 movement_type text not null check(movement_type in ('opening','sale','adjustment','transfer_in','transfer_out')),
 quantity_change numeric(14,3) not null,
 balance_after numeric(14,3) not null check(balance_after>=0),
 reference_id uuid,
 reason text not null,
 created_by uuid references auth.users(id),
 created_at timestamptz not null default now()
);
create index if not exists outlet_inventory_movements_lookup_idx on public.outlet_inventory_movements(business_id,outlet_id,product_id,created_at desc);

alter table public.outlet_inventory enable row level security;
alter table public.outlet_inventory_movements enable row level security;
drop policy if exists outlet_inventory_member_read on public.outlet_inventory;
create policy outlet_inventory_member_read on public.outlet_inventory for select to authenticated
using(public.is_authorized_business_member(business_id,array['owner','admin','manager','staff']));
drop policy if exists outlet_inventory_movements_member_read on public.outlet_inventory_movements;
create policy outlet_inventory_movements_member_read on public.outlet_inventory_movements for select to authenticated
using(public.is_authorized_business_member(business_id,array['owner','admin','manager','staff']));

insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity)
select p.business_id,o.id,p.id,coalesce(p.stock_quantity,0)
from public.products p join public.outlets o on o.business_id=p.business_id and o.is_default=true and o.status='active'
on conflict(business_id,outlet_id,product_id) do nothing;

create or replace function public.seed_default_outlet_product_stock()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity)
 select new.business_id,o.id,new.id,coalesce(new.stock_quantity,0)
 from public.outlets o where o.business_id=new.business_id and o.is_default=true and o.status='active'
 on conflict(business_id,outlet_id,product_id) do nothing;
 return new;
end; $$;
drop trigger if exists trg_seed_default_outlet_product_stock on public.products;
create trigger trg_seed_default_outlet_product_stock after insert on public.products
for each row execute function public.seed_default_outlet_product_stock();

create or replace function public.adjust_outlet_inventory(
 p_business_id uuid,p_outlet_id uuid,p_product_id uuid,p_quantity_delta numeric,p_reason text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_balance numeric(14,3); v_global numeric(14,3);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if p_quantity_delta is null or p_quantity_delta=0 then raise exception 'Quantity adjustment must be non-zero'; end if;
 if coalesce(length(trim(p_reason)),0)<3 then raise exception 'Adjustment reason is required'; end if;
 if not exists(select 1 from public.outlets where id=p_outlet_id and business_id=p_business_id and status='active') then raise exception 'Outlet not found in this business'; end if;
 perform 1 from public.products where id=p_product_id and business_id=p_business_id for update;
 if not found then raise exception 'Product not found in this business'; end if;
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity)
 values(p_business_id,p_outlet_id,p_product_id,0) on conflict(business_id,outlet_id,product_id) do nothing;
 select quantity into v_balance from public.outlet_inventory where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id for update;
 select stock_quantity into v_global from public.products where id=p_product_id and business_id=p_business_id for update;
 if v_balance+p_quantity_delta<0 or coalesce(v_global,0)+p_quantity_delta<0 then raise exception 'Adjustment would make stock negative'; end if;
 update public.outlet_inventory set quantity=quantity+p_quantity_delta,updated_at=now()
 where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id returning quantity into v_balance;
 update public.products set stock_quantity=stock_quantity+p_quantity_delta,updated_at=now()
 where id=p_product_id and business_id=p_business_id;
 insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reason,created_by)
 values(p_business_id,p_outlet_id,p_product_id,'adjustment',p_quantity_delta,v_balance,left(trim(p_reason),300),auth.uid());
 return jsonb_build_object('success',true,'outlet_quantity',v_balance,'global_quantity',v_global+p_quantity_delta);
end; $$;
revoke all on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) to authenticated;

create or replace function public.transfer_outlet_inventory(
 p_business_id uuid,p_product_id uuid,p_from_outlet_id uuid,p_to_outlet_id uuid,p_quantity numeric,p_reason text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_from numeric(14,3); v_to numeric(14,3);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if p_quantity is null or p_quantity<=0 then raise exception 'Transfer quantity must be greater than zero'; end if;
 if p_from_outlet_id=p_to_outlet_id then raise exception 'Source and destination outlets must differ'; end if;
 if coalesce(length(trim(p_reason)),0)<3 then raise exception 'Transfer reason is required'; end if;
 if (select count(*) from public.outlets where business_id=p_business_id and status='active' and id in (p_from_outlet_id,p_to_outlet_id))<>2 then raise exception 'Both outlets must be active in this business'; end if;
 if not exists(select 1 from public.products where id=p_product_id and business_id=p_business_id) then raise exception 'Product not found in this business'; end if;
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity)
 values(p_business_id,p_from_outlet_id,p_product_id,0),(p_business_id,p_to_outlet_id,p_product_id,0)
 on conflict(business_id,outlet_id,product_id) do nothing;
 perform 1 from public.outlet_inventory where business_id=p_business_id and product_id=p_product_id and outlet_id in (p_from_outlet_id,p_to_outlet_id) order by outlet_id for update;
 select quantity into v_from from public.outlet_inventory where business_id=p_business_id and outlet_id=p_from_outlet_id and product_id=p_product_id;
 select quantity into v_to from public.outlet_inventory where business_id=p_business_id and outlet_id=p_to_outlet_id and product_id=p_product_id;
 if v_from<p_quantity then raise exception 'Insufficient stock at source outlet'; end if;
 update public.outlet_inventory set quantity=quantity-p_quantity,updated_at=now() where business_id=p_business_id and outlet_id=p_from_outlet_id and product_id=p_product_id returning quantity into v_from;
 update public.outlet_inventory set quantity=quantity+p_quantity,updated_at=now() where business_id=p_business_id and outlet_id=p_to_outlet_id and product_id=p_product_id returning quantity into v_to;
 insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by)
 values(p_business_id,p_from_outlet_id,p_product_id,'transfer_out',-p_quantity,v_from,null,left(trim(p_reason),300),auth.uid()),
 (p_business_id,p_to_outlet_id,p_product_id,'transfer_in',p_quantity,v_to,null,left(trim(p_reason),300),auth.uid());
 return jsonb_build_object('success',true,'source_balance',v_from,'destination_balance',v_to);
end; $$;
revoke all on function public.transfer_outlet_inventory(uuid,uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.transfer_outlet_inventory(uuid,uuid,uuid,uuid,numeric,text) to authenticated;

create or replace function public.create_pos_sale_for_outlet(
 p_business_id uuid,p_customer_id uuid,p_items jsonb,p_discount_amount numeric default 0,
 p_tax_amount numeric default 0,p_payment_method text default 'cash',p_payment_status text default 'paid',
 p_idempotency_key text default null,p_notes text default null,p_outlet_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_result jsonb; v_order_id uuid; v_outlet_id uuid:=p_outlet_id; v_existing_outlet uuid; v_item jsonb;
 v_product_id uuid; v_qty numeric(14,3); v_balance numeric(14,3);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'Business access required'; end if;
 if v_outlet_id is not null and not exists(select 1 from public.outlets where id=v_outlet_id and business_id=p_business_id and status='active') then raise exception 'Selected outlet is not active in this business'; end if;
 if v_outlet_id is null then select id into v_outlet_id from public.outlets where business_id=p_business_id and is_default=true and status='active' limit 1; end if;
 if v_outlet_id is not null then
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
   v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
   select quantity into v_balance from public.outlet_inventory where business_id=p_business_id and outlet_id=v_outlet_id and product_id=v_product_id for update;
   if not found or coalesce(v_balance,0)<v_qty then raise exception 'Insufficient outlet stock for product %',v_product_id; end if;
  end loop;
 end if;
 v_result:=public.create_pos_sale(p_business_id,p_customer_id,p_items,p_discount_amount,p_tax_amount,p_payment_method,p_payment_status,p_idempotency_key,p_notes);
 v_order_id:=(v_result->>'order_id')::uuid;
 select outlet_id into v_existing_outlet from public.orders where id=v_order_id and business_id=p_business_id for update;
 if v_existing_outlet is not null and v_outlet_id is not null and v_existing_outlet<>v_outlet_id then raise exception 'Idempotency key was already used for a different outlet'; end if;
 update public.orders set outlet_id=coalesce(outlet_id,v_outlet_id) where id=v_order_id and business_id=p_business_id;
 update public.inventory_movements set outlet_id=coalesce(outlet_id,v_outlet_id) where business_id=p_business_id and reference_id=v_order_id;
 if coalesce((v_result->>'idempotent_replay')::boolean,false)=false and v_outlet_id is not null then
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
   v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
   update public.outlet_inventory set quantity=quantity-v_qty,updated_at=now()
    where business_id=p_business_id and outlet_id=v_outlet_id and product_id=v_product_id and quantity>=v_qty
    returning quantity into v_balance;
   if not found then raise exception 'Outlet stock changed during checkout; sale rolled back'; end if;
   insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by)
   values(p_business_id,v_outlet_id,v_product_id,'sale',-v_qty,v_balance,v_order_id,'POS sale '||(v_result->>'order_number'),auth.uid());
  end loop;
 end if;
 return v_result||jsonb_build_object('outlet_id',v_outlet_id);
end; $$;
revoke all on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) from public,anon;
grant execute on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) to authenticated;