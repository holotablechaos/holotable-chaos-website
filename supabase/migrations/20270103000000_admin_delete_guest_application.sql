-- Admin delete for guest applications.
-- One row per call, admins and the owner only (banned admins are refused by require_admin), 30 an hour per admin.
-- The audit entry records only the application ID and its status at deletion (plus who and when, which the log keeps itself):
-- never the applicant's name, topic, link, availability or notes. No Discord alert is sent.
create function public.admin_delete_guest_application(p_id uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_status text;
begin
  perform private.require_admin();
  perform private.enforce_rate_limit('guest_delete', 30, interval '1 hour');
  delete from private.guest_applications where id = p_id returning status into v_status;  -- by primary key: at most one row
  if not found then
    raise exception 'No application with that id.' using errcode = 'P0001';
  end if;
  perform private.audit('guest_application_deleted', null, jsonb_build_object('application_id', p_id, 'status', v_status));
  return 'OK';
end;
$$;

revoke execute on function public.admin_delete_guest_application(uuid) from public, anon, authenticated;
grant execute on function public.admin_delete_guest_application(uuid) to authenticated;
