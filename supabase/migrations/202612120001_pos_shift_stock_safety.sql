-- Reproducible POS safety patch applied to the linked Supabase project.
-- Enforces an open shift for new product/service sales, associates orders with that shift,
-- protects reserved outlet inventory, and allows idempotent retries after shift closure.

CREATE OR REPLACE FUNCTION public.create_pos_sale_at_outlet(p_business_id uuid, p_outlet_id uuid, p_register_id uuid, p_customer_id uuid, p_items jsonb, p_discount_amount numeric, p_tax_amount numeric, p_payment_method text, p_payment_status text, p_idempotency_key text, p_notes text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_user_id uuid:=auth.uid(); v_existing public.orders%rowtype; v_order_id uuid:=gen_random_uuid();
  v_order_number text; v_item jsonb; v_product_id uuid; v_qty numeric(14,3);
  v_name text; v_sku text; v_price numeric(14,2); v_cost numeric(14,2);
  v_stock numeric(14,3); v_reserved numeric(14,3); v_total_stock numeric(14,3); v_shift_id uuid; v_subtotal numeric(14,2):=0;
  v_discount numeric(14,2); v_tax numeric(14,2); v_total numeric(14,2);
  v_currency text; v_customer_name text; v_line jsonb;
begin
  perform public.assert_user_outlet_access(p_business_id,p_outlet_id);
  if not exists(select 1 from public.pos_registers where business_id=p_business_id and id=p_register_id
    and outlet_id=p_outlet_id and pos_mode='native' and status='active') then raise exception 'Active Native POS register not found for this outlet'; end if;
  if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'At least one cart item is required'; end if;
  if coalesce(length(trim(p_idempotency_key)),0)<12 then raise exception 'A valid idempotency key is required'; end if;
  if p_payment_method not in ('cash','upi','card','bank_transfer','credit') then raise exception 'Unsupported payment method'; end if;
  if p_payment_status not in ('paid','pending') then raise exception 'Unsupported payment status'; end if;
  if p_payment_method='credit' and p_payment_status<>'pending' then raise exception 'Credit sales must remain pending until paid'; end if;
  if coalesce(p_discount_amount,0)<0 or coalesce(p_tax_amount,0)<0 then raise exception 'Discount and tax cannot be negative'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text,0));
  select * into v_existing from public.orders where business_id=p_business_id and idempotency_key=p_idempotency_key;
  if found then return jsonb_build_object('order_id',v_existing.id,'order_number',v_existing.order_number,'subtotal',v_existing.subtotal,'discount',v_existing.discount,'tax',v_existing.tax,'total',v_existing.total,'payment_status',v_existing.payment_status,'idempotent_replay',true); end if;
  select id into v_shift_id from public.pos_shifts where business_id=p_business_id and outlet_id=p_outlet_id and register_id=p_register_id and status='open' for update;
  if v_shift_id is null then raise exception 'Open register shift required before billing'; end if;
  select currency into v_currency from public.businesses where id=p_business_id;
  if not found then raise exception 'Business not found'; end if;
  if p_customer_id is not null then
    select name into v_customer_name from public.customers where id=p_customer_id and business_id=p_business_id;
    if not found then raise exception 'Customer does not belong to this business'; end if;
  end if;
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    if v_qty is null or v_qty<=0 then raise exception 'Item quantity must be greater than zero'; end if;
    select name,sku,selling_price,cost_price into v_name,v_sku,v_price,v_cost from public.products
      where id=v_product_id and business_id=p_business_id and status<>'discontinued' for update;
    if not found then raise exception 'Product not found in this business'; end if;
    insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity_on_hand,reorder_level)
      values(p_business_id,p_outlet_id,v_product_id,0,0) on conflict do nothing;
    select quantity_on_hand,quantity_reserved into v_stock,v_reserved from public.outlet_inventory
      where business_id=p_business_id and outlet_id=p_outlet_id and product_id=v_product_id for update;
    if coalesce(v_stock,0)-coalesce(v_reserved,0)<v_qty then raise exception 'Insufficient available stock for % at this outlet (available %, requested %)',v_name,greatest(0,coalesce(v_stock,0)-coalesce(v_reserved,0)),v_qty; end if;
    v_subtotal:=v_subtotal+round(v_price*v_qty,2);
  end loop;
  v_discount:=least(coalesce(p_discount_amount,0),v_subtotal); v_tax:=round(coalesce(p_tax_amount,0),2);
  v_total:=greatest(0,round(v_subtotal-v_discount+v_tax,2));
  v_order_number:='POS-'||to_char(now() at time zone 'Asia/Kolkata','YYYYMMDD')||'-'||upper(substr(replace(v_order_id::text,'-',''),1,6));
  insert into public.orders(id,business_id,customer_id,order_number,subtotal,discount,tax,total,payment_status,order_status,source,ordered_at,items,payment_method,notes,idempotency_key,created_by,outlet_id,pos_register_id,pos_shift_id)
  values(v_order_id,p_business_id,p_customer_id,v_order_number,v_subtotal,v_discount,v_tax,v_total,p_payment_status,
    case when p_payment_status='paid' then 'completed' else 'pending' end,'pos',now(),'[]'::jsonb,p_payment_method,
    left(coalesce(p_notes,''),500),p_idempotency_key,v_user_id,p_outlet_id,p_register_id,v_shift_id);
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    select name,sku,selling_price,cost_price into v_name,v_sku,v_price,v_cost from public.products
      where id=v_product_id and business_id=p_business_id;
    update public.outlet_inventory set quantity_on_hand=quantity_on_hand-v_qty,updated_at=now()
      where business_id=p_business_id and outlet_id=p_outlet_id and product_id=v_product_id returning quantity_on_hand into v_stock;
    update public.products set stock_quantity=greatest(0,coalesce(stock_quantity,0)-v_qty),
      status=case when greatest(0,coalesce(stock_quantity,0)-v_qty)<=0 then 'out_of_stock'
        when reorder_level>0 and greatest(0,coalesce(stock_quantity,0)-v_qty)<=reorder_level then 'low_stock' else 'active' end,
      updated_at=now() where business_id=p_business_id and id=v_product_id returning stock_quantity into v_total_stock;
    insert into public.order_items(business_id,order_id,product_id,product_name,sku,quantity,unit_price,unit_cost,line_total,outlet_id)
      values(p_business_id,v_order_id,v_product_id,v_name,v_sku,v_qty,v_price,v_cost,round(v_price*v_qty,2),p_outlet_id);
    insert into public.inventory_movements(business_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by,outlet_id)
      values(p_business_id,v_product_id,'sale',-v_qty,v_stock,v_order_id,'POS sale '||v_order_number,v_user_id,p_outlet_id);
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object('product_id',product_id,'name',product_name,'sku',sku,'quantity',quantity,'unit_price',unit_price,'unit_cost',unit_cost,'total',line_total)),'[]'::jsonb)
    into v_line from public.order_items where business_id=p_business_id and order_id=v_order_id;
  update public.orders set items=v_line where id=v_order_id and business_id=p_business_id;
  insert into public.payment_transactions(business_id,customer_id,order_id,provider,provider_order_id,amount,currency,status,payment_method,idempotency_key,provider_signature_verified,paid_at,metadata)
  values(p_business_id,p_customer_id,v_order_id,'manual_pos',v_order_number,v_total,coalesce(v_currency,'INR'),
    case when p_payment_status='paid' then 'captured' else 'pending' end,p_payment_method,p_idempotency_key||':payment',false,
    case when p_payment_status='paid' then now() else null end,jsonb_build_object('source','pos','recorded_manually',true,'gateway_verified',false,'outlet_id',p_outlet_id,'register_id',p_register_id,'shift_id',v_shift_id));
  if p_customer_id is not null then
    update public.customers set total_orders=coalesce(total_orders,0)+1,total_spend=coalesce(total_spend,0)+v_total,last_activity_at=now(),updated_at=now()
      where id=p_customer_id and business_id=p_business_id;
    if p_payment_method='credit' then
      insert into public.customer_ledger_entries(business_id,customer_id,customer_name,entry_type,amount,currency,reference_type,reference_id,notes,recorded_by)
      values(p_business_id,p_customer_id,v_customer_name,'charge',v_total,coalesce(v_currency,'INR'),'order',v_order_id::text,'POS credit sale '||v_order_number,v_user_id);
    end if;
  end if;
  return jsonb_build_object('order_id',v_order_id,'order_number',v_order_number,'subtotal',v_subtotal,'discount',v_discount,'tax',v_tax,'total',v_total,'payment_status',p_payment_status,'outlet_id',p_outlet_id,'register_id',p_register_id,'idempotent_replay',false);
end $function$
;

CREATE OR REPLACE FUNCTION public.create_pos_service_sale_at_outlet(p_business_id uuid, p_outlet_id uuid, p_register_id uuid, p_customer_id uuid, p_items jsonb, p_payment_method text, p_idempotency_key text, p_notes text, p_discount_amount numeric, p_tax_amount numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_user_id uuid:=auth.uid(); v_existing public.orders%rowtype; v_order_id uuid:=gen_random_uuid();
  v_order_number text; v_item jsonb; v_service_id uuid; v_qty numeric(14,3); v_name text; v_price numeric(14,2);
  v_subtotal numeric(14,2):=0; v_discount numeric(14,2); v_tax numeric(14,2); v_total numeric(14,2);
  v_currency text; v_customer_name text; v_items jsonb; v_shift_id uuid;
begin
  perform public.assert_user_outlet_access(p_business_id,p_outlet_id);
  if not exists(select 1 from public.pos_registers where business_id=p_business_id and id=p_register_id and outlet_id=p_outlet_id and pos_mode='native' and status='active') then raise exception 'Active Native POS register not found for this outlet'; end if;
  if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'At least one service is required'; end if;
  if coalesce(length(trim(p_idempotency_key)),0)<12 then raise exception 'A valid idempotency key is required'; end if;
  if p_payment_method not in ('cash','upi','card','bank_transfer','credit') then raise exception 'Unsupported payment method'; end if;
  if coalesce(p_discount_amount,0)<0 or coalesce(p_tax_amount,0)<0 then raise exception 'Discount and tax cannot be negative'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text||':'||p_outlet_id::text,0));
  select * into v_existing from public.orders where business_id=p_business_id and idempotency_key=p_idempotency_key;
  if found then return jsonb_build_object('order_id',v_existing.id,'order_number',v_existing.order_number,'subtotal',v_existing.subtotal,'discount',v_existing.discount,'tax',v_existing.tax,'total',v_existing.total,'payment_status',v_existing.payment_status,'idempotent_replay',true); end if;
  select id into v_shift_id from public.pos_shifts where business_id=p_business_id and outlet_id=p_outlet_id and register_id=p_register_id and status='open' for update;
  if v_shift_id is null then raise exception 'Open register shift required before billing'; end if;
  select currency into v_currency from public.businesses where id=p_business_id;
  if not found then raise exception 'Business not found'; end if;
  if p_customer_id is not null then select name into v_customer_name from public.customers where id=p_customer_id and business_id=p_business_id; if not found then raise exception 'Customer does not belong to this business'; end if; end if;
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_service_id:=(v_item->>'service_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    if v_qty is null or v_qty<=0 then raise exception 'Service quantity must be greater than zero'; end if;
    select name,coalesce(price,0) into v_name,v_price from public.services where id=v_service_id and business_id=p_business_id and coalesce(status,'active') not in ('inactive','archived','discontinued');
    if not found then raise exception 'Service not found in this business'; end if;
    v_subtotal:=v_subtotal+round(v_price*v_qty,2);
  end loop;
  v_discount:=least(coalesce(p_discount_amount,0),v_subtotal); v_tax:=round(coalesce(p_tax_amount,0),2); v_total:=greatest(0,round(v_subtotal-v_discount+v_tax,2));
  v_order_number:='SVC-'||to_char(now() at time zone 'Asia/Kolkata','YYYYMMDD')||'-'||upper(substr(replace(v_order_id::text,'-',''),1,6));
  insert into public.orders(id,business_id,customer_id,order_number,subtotal,discount,tax,total,payment_status,order_status,source,ordered_at,items,payment_method,notes,idempotency_key,created_by,outlet_id,pos_register_id,pos_shift_id)
  values(v_order_id,p_business_id,p_customer_id,v_order_number,v_subtotal,v_discount,v_tax,v_total,case when p_payment_method='credit' then 'pending' else 'paid' end,
    case when p_payment_method='credit' then 'pending' else 'completed' end,'pos',now(),'[]'::jsonb,p_payment_method,left(coalesce(p_notes,''),500),p_idempotency_key,v_user_id,p_outlet_id,p_register_id,v_shift_id);
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
    v_service_id:=(v_item->>'service_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    select name,coalesce(price,0) into v_name,v_price from public.services where id=v_service_id and business_id=p_business_id;
    insert into public.order_items(business_id,order_id,product_id,service_id,product_name,sku,quantity,unit_price,unit_cost,line_total,outlet_id)
    values(p_business_id,v_order_id,null,v_service_id,v_name,'SERVICE',v_qty,v_price,0,round(v_price*v_qty,2),p_outlet_id);
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object('service_id',service_id,'name',product_name,'quantity',quantity,'unit_price',unit_price,'total',line_total)),'[]'::jsonb) into v_items
    from public.order_items where business_id=p_business_id and order_id=v_order_id;
  update public.orders set items=v_items where id=v_order_id and business_id=p_business_id;
  insert into public.payment_transactions(business_id,customer_id,order_id,provider,provider_order_id,amount,currency,status,payment_method,idempotency_key,provider_signature_verified,paid_at,metadata)
  values(p_business_id,p_customer_id,v_order_id,'manual_pos',v_order_number,v_total,coalesce(v_currency,'INR'),case when p_payment_method='credit' then 'pending' else 'captured' end,
    p_payment_method,p_idempotency_key||':payment',false,case when p_payment_method='credit' then null else now() end,jsonb_build_object('source','pos','recorded_manually',true,'gateway_verified',false,'item_type','service','outlet_id',p_outlet_id,'register_id',p_register_id,'shift_id',v_shift_id));
  if p_customer_id is not null then
    update public.customers set total_orders=coalesce(total_orders,0)+1,total_spend=coalesce(total_spend,0)+v_total,last_activity_at=now(),updated_at=now() where id=p_customer_id and business_id=p_business_id;
    if p_payment_method='credit' then insert into public.customer_ledger_entries(business_id,customer_id,customer_name,entry_type,amount,currency,reference_type,reference_id,notes,recorded_by)
      values(p_business_id,p_customer_id,v_customer_name,'charge',v_total,coalesce(v_currency,'INR'),'order',v_order_id::text,'POS service credit sale '||v_order_number,v_user_id); end if;
  end if;
  return jsonb_build_object('order_id',v_order_id,'order_number',v_order_number,'subtotal',v_subtotal,'discount',v_discount,'tax',v_tax,'total',v_total,'payment_status',case when p_payment_method='credit' then 'pending' else 'paid' end,'outlet_id',p_outlet_id,'register_id',p_register_id,'idempotent_replay',false);
end $function$
;
