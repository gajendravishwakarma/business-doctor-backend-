create or replace function public.create_pos_sale_for_outlet(
 p_business_id uuid,p_customer_id uuid,p_items jsonb,p_discount_amount numeric default 0,
 p_tax_amount numeric default 0,p_payment_method text default 'cash',p_payment_status text default 'paid',
 p_idempotency_key text default null,p_notes text default null,p_outlet_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_result jsonb; v_order_id uuid; v_outlet_id uuid:=p_outlet_id; v_existing_outlet uuid;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'Business access required'; end if;
 if v_outlet_id is not null and not exists(select 1 from public.outlets where id=v_outlet_id and business_id=p_business_id and status='active') then
  raise exception 'Selected outlet is not active in this business';
 end if;
 if v_outlet_id is null then
  select id into v_outlet_id from public.outlets where business_id=p_business_id and is_default=true and status='active' limit 1;
 end if;
 v_result:=public.create_pos_sale(p_business_id,p_customer_id,p_items,p_discount_amount,p_tax_amount,p_payment_method,p_payment_status,p_idempotency_key,p_notes);
 v_order_id:=(v_result->>'order_id')::uuid;
 select outlet_id into v_existing_outlet from public.orders where id=v_order_id and business_id=p_business_id for update;
 if v_existing_outlet is not null and v_outlet_id is not null and v_existing_outlet<>v_outlet_id then
  raise exception 'Idempotency key was already used for a different outlet';
 end if;
 update public.orders set outlet_id=coalesce(outlet_id,v_outlet_id) where id=v_order_id and business_id=p_business_id;
 update public.inventory_movements set outlet_id=coalesce(outlet_id,v_outlet_id) where business_id=p_business_id and reference_id=v_order_id;
 return v_result||jsonb_build_object('outlet_id',v_outlet_id);
end; $$;
revoke all on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) from public,anon;
grant execute on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) to authenticated;

create or replace function public.create_pos_service_sale_for_outlet(
 p_business_id uuid,p_customer_id uuid,p_items jsonb,p_payment_method text,p_idempotency_key text,
 p_notes text,p_discount_amount numeric,p_tax_amount numeric,p_outlet_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_result jsonb; v_order_id uuid; v_outlet_id uuid:=p_outlet_id; v_existing_outlet uuid;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'Business access required'; end if;
 if v_outlet_id is not null and not exists(select 1 from public.outlets where id=v_outlet_id and business_id=p_business_id and status='active') then
  raise exception 'Selected outlet is not active in this business';
 end if;
 if v_outlet_id is null then
  select id into v_outlet_id from public.outlets where business_id=p_business_id and is_default=true and status='active' limit 1;
 end if;
 v_result:=public.create_pos_service_sale_v2(p_business_id,p_customer_id,p_items,p_payment_method,p_idempotency_key,p_notes,p_discount_amount,p_tax_amount);
 v_order_id:=(v_result->>'order_id')::uuid;
 select outlet_id into v_existing_outlet from public.orders where id=v_order_id and business_id=p_business_id for update;
 if v_existing_outlet is not null and v_outlet_id is not null and v_existing_outlet<>v_outlet_id then
  raise exception 'Idempotency key was already used for a different outlet';
 end if;
 update public.orders set outlet_id=coalesce(outlet_id,v_outlet_id) where id=v_order_id and business_id=p_business_id;
 return v_result||jsonb_build_object('outlet_id',v_outlet_id);
end; $$;
revoke all on function public.create_pos_service_sale_for_outlet(uuid,uuid,jsonb,text,text,text,numeric,numeric,uuid) from public,anon;
grant execute on function public.create_pos_service_sale_for_outlet(uuid,uuid,jsonb,text,text,text,numeric,numeric,uuid) to authenticated;