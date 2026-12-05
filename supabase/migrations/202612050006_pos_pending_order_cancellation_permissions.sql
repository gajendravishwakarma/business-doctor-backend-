revoke all on function public.cancel_pos_pending_order(uuid,uuid,text) from anon, public;
grant execute on function public.cancel_pos_pending_order(uuid,uuid,text) to authenticated;
