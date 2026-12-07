create or replace function public.register_external_pos_connection(
 p_business_id uuid,
 p_provider text,
 p_display_name text,
 p_external_account_id text default null,
 p_outlet_id uuid default null,
 p_credential_ref text default null,
 p_field_mapping jsonb default '{}'::jsonb
) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_id uuid;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then
  raise exception 'Owner, admin or manager access required';
 end if;
 if p_provider not in ('petpooja','posist','rista','gofrugal','marg','zoho','vyapar','mybillbook','generic_csv','custom_api') then
  raise exception 'Unsupported POS provider';
 end if;
 if coalesce(length(trim(p_display_name)),0)<2 then raise exception 'Connection name is required'; end if;
 if p_outlet_id is not null and not exists(select 1 from public.outlets where id=p_outlet_id and business_id=p_business_id) then
  raise exception 'Outlet does not belong to this business';
 end if;
 insert into public.external_pos_connections(business_id,outlet_id,provider,display_name,external_account_id,credential_ref,field_mapping,created_by)
 values(p_business_id,p_outlet_id,p_provider,left(trim(p_display_name),120),nullif(trim(p_external_account_id),''),nullif(trim(p_credential_ref),''),coalesce(p_field_mapping,'{}'::jsonb),auth.uid())
 on conflict (business_id,provider,external_account_id) do update set
 display_name=excluded.display_name,outlet_id=excluded.outlet_id,credential_ref=excluded.credential_ref,
 field_mapping=excluded.field_mapping,updated_at=now()
 returning id into v_id;
 return v_id;
end; $$;
revoke all on function public.register_external_pos_connection(uuid,text,text,text,uuid,text,jsonb) from public,anon;
grant execute on function public.register_external_pos_connection(uuid,text,text,text,uuid,text,jsonb) to authenticated;