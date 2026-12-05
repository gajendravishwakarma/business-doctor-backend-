-- Service catalogue checkout for salons, spas and other appointment/service businesses.
alter table public.order_items add column if not exists service_id uuid references public.services(id) on delete set null;
create index if not exists order_items_service_id_idx on public.order_items(service_id);

create or replace function public.create_pos_service_sale_v2(
  p_business_id uuid,p_customer_id uuid,p_items jsonb,p_payment_method text,
  p_idempotency_key text,p_notes text,p_discount_amount numeric,p_tax_amount numeric
) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_user_id uuid := auth.uid(); v_existing public.orders%rowtype; v_order_id uuid := gen_random_uuid();
  v_order_number text; v_item jsonb; v_service_id uuid; v_qty numeric(14,3); v_name text; v_price numeric(14,2);
  v_subtotal numeric(14,2):=0; v_discount numeric(14,2); v_tax numeric(14,2); v_total numeric(14,2);
  v_currency text; v_customer_name text; v_items jsonb;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'You do not have access to this business'; end if;
  if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'At least one service is required'; end if;
  if coalesce(length(trim(p_idempotency_key)),0)<12 then raise exception 'A valid idempotency key is required'; end if;
  if p_payment_method not in ('cash','upi','card','bank_transfer','credit') then raise exception 'Unsupported payment method'; end if;
  if coalesce(p_discount_amount,0)<0 or coalesce(p_tax_amount,0)<0 then raise exception 'Discount and tax cannot be negative'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text,0));
  select * into v_existing from public.orders where business_id=p_business_id and idempotency_key=p_idempotency_key;
  if found then return jsonb_build_object('order_id',v_existing.id,'order_number',v_existing.order_number,'subtotal',v_existing.subtotal,'discount',v_existing.discount,'tax',v_existing.tax,'total',v_existing.total,'payment_status',v_existing.payment_status,'idempotent_replay',true); end if;
  select currency into v_currency from public.businesses where id=p_business_id;
  if not found then raise exception 'Business not found'; end if;
  if p_customer_id is not null then
    select name into v_customer_name from public.customers where id=p_customer_id and business_id=p_business_id;
    if not found then raise exception 'Customer does not belong to this business'; end if;
  end if;
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_service_id := (v_item->>'service_id')::uuid; v_qty := (v_item->>'quantity')::numeric;
    if v_qty is null or v_qty<=0 then raise exception 'Service quantity must be greater than zero'; end if;
    select name,coalesce(price,0) into v_name,v_price from public.services where id=v_service_id and business_id=p_business_id and coalesce(status,'active') not in ('inactive','archived','discontinued');
    if not found then raise exception 'Service not found in this business'; end if;
    v_subtotal := v_subtotal + round(v_price*v_qty,2);
  end loop;
  v_discount:=least(coalesce(p_discount_amount,0),v_subtotal); v_tax:=round(coalesce(p_tax_amount,0),2); v_total:=greatest(0,round(v_subtotal-v_discount+v_tax,2));
  v_order_number:='SVC-'||to_char(now() at time zone 'Asia/Kolkata','YYYYMMDD')||'-'||upper(substr(replace(v_order_id::text,'-',''),1,6));
  insert into public.orders(id,business_id,customer_id,order_number,subtotal,discount,tax,total,payment_status,order_status,source,ordered_at,items,payment_method,notes,idempotency_key,created_by)
  values(v_order_id,p_business_id,p_customer_id,v_order_number,v_subtotal,v_discount,v_tax,v_total,case when p_payment_method='credit' then 'pending' else 'paid' end,case when p_payment_method='credit' then 'pending' else 'completed' end,'pos',now(),'[]'::jsonb,p_payment_method,left(coalesce(p_notes,''),500),p_idempotency_key,v_user_id);
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_service_id:=(v_item->>'service_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    select name,coalesce(price,0) into v_name,v_price from public.services where id=v_service_id and business_id=p_business_id;
    insert into public.order_items(business_id,order_id,product_id,service_id,product_name,sku,quantity,unit_price,unit_cost,line_total)
    values(p_business_id,v_order_id,null,v_service_id,v_name,'SERVICE',v_qty,v_price,0,round(v_price*v_qty,2));
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object('service_id',service_id,'name',product_name,'quantity',quantity,'unit_price',unit_price,'total',line_total)),'[]'::jsonb) into v_items
    from public.order_items where business_id=p_business_id and order_id=v_order_id;
  update public.orders set items=v_items where id=v_order_id and business_id=p_business_id;
  insert into public.payment_transactions(business_id,customer_id,order_id,provider,provider_order_id,amount,currency,status,payment_method,idempotency_key,provider_signature_verified,paid_at,metadata)
  values(p_business_id,p_customer_id,v_order_id,'manual_pos',v_order_number,v_total,coalesce(v_currency,'INR'),case when p_payment_method='credit' then 'pending' else 'captured' end,p_payment_method,p_idempotency_key||':payment',false,case when p_payment_method='credit' then null else now() end,jsonb_build_object('source','pos','recorded_manually',true,'gateway_verified',false,'item_type','service'));
  if p_customer_id is not null then
    update public.customers set total_orders=coalesce(total_orders,0)+1,total_spend=coalesce(total_spend,0)+v_total,last_activity_at=now(),updated_at=now() where id=p_customer_id and business_id=p_business_id;
    if p_payment_method='credit' then insert into public.customer_ledger_entries(business_id,customer_id,customer_name,entry_type,amount,currency,reference_type,reference_id,notes,recorded_by)
      values(p_business_id,p_customer_id,v_customer_name,'charge',v_total,coalesce(v_currency,'INR'),'order',v_order_id::text,'POS service credit sale '||v_order_number,v_user_id); end if;
  end if;
  return jsonb_build_object('order_id',v_order_id,'order_number',v_order_number,'subtotal',v_subtotal,'discount',v_discount,'tax',v_tax,'total',v_total,'payment_status',case when p_payment_method='credit' then 'pending' else 'paid' end,'idempotent_replay',false);
end;
$$;
revoke all on function public.create_pos_service_sale_v2(uuid,uuid,jsonb,text,text,text,numeric,numeric) from public,anon;
grant execute on function public.create_pos_service_sale_v2(uuid,uuid,jsonb,text,text,text,numeric,numeric) to authenticated;
