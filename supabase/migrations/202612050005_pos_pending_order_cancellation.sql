-- Safely cancel unpaid POS orders only. Paid orders require a separate verified refund workflow.
create table if not exists public.pos_order_cancellations (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  order_id uuid not null references public.orders(id) on delete cascade,
  cancelled_by uuid not null references auth.users(id),
  reason text not null check (length(trim(reason)) between 3 and 300),
  stock_restored boolean not null default false,
  created_at timestamptz not null default now(),
  unique (business_id, order_id)
);
alter table public.pos_order_cancellations enable row level security;
drop policy if exists pos_order_cancellations_member_select on public.pos_order_cancellations;
create policy pos_order_cancellations_member_select on public.pos_order_cancellations
for select to authenticated
using (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']));

create or replace function public.cancel_pos_pending_order(
  p_business_id uuid,
  p_order_id uuid,
  p_reason text
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_order public.orders%rowtype;
  v_item record;
  v_stock numeric(14,3);
  v_currency text;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if not public.is_authorized_business_member(p_business_id, array['owner','admin','manager']) then
    raise exception 'Only an owner, admin or manager can cancel a POS order';
  end if;
  if length(trim(coalesce(p_reason,''))) < 3 or length(trim(p_reason)) > 300 then
    raise exception 'Enter a cancellation reason (3 to 300 characters)';
  end if;

  select * into v_order from public.orders
   where id=p_order_id and business_id=p_business_id and source='pos'
   for update;
  if not found then raise exception 'POS order not found'; end if;

  if v_order.order_status='cancelled' then
    return jsonb_build_object('order_id',v_order.id,'order_number',v_order.order_number,'cancelled',true,'idempotent_replay',true);
  end if;
  if v_order.payment_status <> 'pending' then
    raise exception 'Only unpaid or credit-pending POS bills can be cancelled here. Paid bills need a verified refund workflow.';
  end if;

  select currency into v_currency from public.businesses where id=p_business_id;

  for v_item in
    select product_id, product_name, quantity
    from public.order_items
    where business_id=p_business_id and order_id=p_order_id and product_id is not null
    order by product_id
  loop
    update public.products
       set stock_quantity=coalesce(stock_quantity,0)+v_item.quantity,
           status=case
             when coalesce(stock_quantity,0)+v_item.quantity <= 0 then 'out_of_stock'
             when reorder_level > 0 and coalesce(stock_quantity,0)+v_item.quantity <= reorder_level then 'low_stock'
             else 'active'
           end,
           updated_at=now()
     where id=v_item.product_id and business_id=p_business_id
     returning stock_quantity into v_stock;
    if not found then raise exception 'Cannot restore stock for %; product record is missing',v_item.product_name; end if;

    insert into public.inventory_movements(business_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by)
    values(p_business_id,v_item.product_id,'return',v_item.quantity,v_stock,p_order_id,'POS cancellation '||v_order.order_number,v_user_id);
  end loop;

  if v_order.customer_id is not null and v_order.payment_method='credit' then
    insert into public.customer_ledger_entries(business_id,customer_id,customer_name,entry_type,amount,currency,
      reference_type,reference_id,notes,recorded_by)
    select p_business_id,v_order.customer_id,c.name,'credit_note',v_order.total,coalesce(v_currency,'INR'),
      'order',p_order_id::text,'Cancellation of POS credit bill '||v_order.order_number,v_user_id
    from public.customers c where c.id=v_order.customer_id and c.business_id=p_business_id;
  end if;

  update public.payment_transactions
     set status='cancelled', updated_at=now(),
         metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('cancel_reason',trim(p_reason),'cancelled_by',v_user_id)
   where business_id=p_business_id and order_id=p_order_id and status in ('created','pending','authorized');

  update public.customers
     set total_orders=greatest(0,coalesce(total_orders,0)-1),
         total_spend=greatest(0,coalesce(total_spend,0)-coalesce(v_order.total,0)),
         updated_at=now()
   where id=v_order.customer_id and business_id=p_business_id;

  update public.orders set order_status='cancelled',payment_status='cancelled',
      notes=left(concat_ws(' | ',nullif(notes,''),'CANCELLED: '||trim(p_reason)),500)
   where id=p_order_id and business_id=p_business_id;

  insert into public.pos_order_cancellations(business_id,order_id,cancelled_by,reason,stock_restored)
  values(p_business_id,p_order_id,v_user_id,trim(p_reason),true)
  on conflict (business_id,order_id) do nothing;

  return jsonb_build_object('order_id',p_order_id,'order_number',v_order.order_number,'cancelled',true,'stock_restored',true,'idempotent_replay',false);
end;
$$;
revoke all on function public.cancel_pos_pending_order(uuid,uuid,text) from public;
grant execute on function public.cancel_pos_pending_order(uuid,uuid,text) to authenticated;
comment on function public.cancel_pos_pending_order(uuid,uuid,text) is
  'Manager-only cancellation for unpaid POS bills; restores stock atomically, reverses customer credit balance and records an audit reason. Paid bills are rejected.';
