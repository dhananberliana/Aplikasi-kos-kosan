-- Kostora v0.15. Run after portal_v09.sql. Non-destructive migration.
begin;
create table if not exists public.kostora_audit_log (
 id uuid primary key default gen_random_uuid(),
 owner_id uuid not null,
 property_id uuid not null,
 actor_id uuid,
 table_name text not null,
 record_id uuid not null,
 action text not null check(action in ('INSERT','UPDATE','DELETE')),
 occurred_at timestamptz not null default now()
);
alter table public.kostora_audit_log enable row level security;
revoke all on public.kostora_audit_log from public,anon,authenticated;
grant select on public.kostora_audit_log to authenticated;
drop policy if exists audit_owner_read on public.kostora_audit_log;
create policy audit_owner_read on public.kostora_audit_log for select to authenticated using(owner_id=(select auth.uid()));
create index if not exists kostora_audit_owner_property_date on public.kostora_audit_log(owner_id,property_id,occurred_at desc);
create or replace function kostora_private.audit_row() returns trigger
language plpgsql security definer set search_path='' as $$
declare r jsonb;
begin
 r:=case when tg_op='DELETE' then to_jsonb(old) else to_jsonb(new) end;
 insert into public.kostora_audit_log(owner_id,property_id,actor_id,table_name,record_id,action)
 values ((r->>'owner_id')::uuid,coalesce((r->>'property_id')::uuid,(r->>'id')::uuid),auth.uid(),tg_table_name,(r->>'id')::uuid,tg_op);
 if tg_op='DELETE' then return old; end if;
 return new;
end $$;
revoke all on function kostora_private.audit_row() from public,anon,authenticated;
do $$
declare t text;
begin
 foreach t in array array['properties','rooms','tenants','rental_contracts','invoices','payments','expenses','complaints'] loop
 execute format('drop trigger if exists kostora_audit_row on public.%I',t);
 execute format('create trigger kostora_audit_row after insert or update or delete on public.%I for each row execute function kostora_private.audit_row()',t);
 end loop;
end $$;
-- A single statement snapshot, explicitly scoped to the authenticated owner.
create or replace function public.kostora_backup_property(p_property uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=auth.uid(); result jsonb;
begin
 if u is null then raise exception 'Authentication required'; end if;
 select jsonb_build_object(
 'format','kostora-property-backup','version',2,'created_at',now(),'property_id',p.id,
 'exclusions',jsonb_build_array('portal_tokens','auth_users','database_schema','database_policies','audit_log'),
 'data',jsonb_build_object(
 'properties',jsonb_build_array(to_jsonb(p)),
 'rooms',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.rooms r where r.owner_id=u and r.property_id=p.id),
 'tenants',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.tenants r where r.owner_id=u and r.property_id=p.id),
 'rental_contracts',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.rental_contracts r where r.owner_id=u and r.property_id=p.id),
 'invoices',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.invoices r where r.owner_id=u and r.property_id=p.id),
 'payments',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.payments r where r.owner_id=u and r.property_id=p.id),
 'expenses',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.expenses r where r.owner_id=u and r.property_id=p.id),
 'complaints',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.complaints r where r.owner_id=u and r.property_id=p.id),
 'complaint_photos',(select coalesce(jsonb_agg(to_jsonb(f)),'[]'::jsonb) from kostora_private.complaint_photos f join public.complaints q on q.id=f.complaint_id where q.owner_id=u and q.property_id=p.id)))
 into result from public.properties p where p.id=p_property and p.owner_id=u;
 if result is null then raise exception 'Property not found'; end if;
 return result;
end $$;
revoke all on function public.kostora_backup_property(uuid) from public,anon,authenticated;
grant execute on function public.kostora_backup_property(uuid) to authenticated;
commit;
-- Verify migration (no personal data).
select to_regclass('public.kostora_audit_log') is not null as audit_table_ready,
 to_regprocedure('public.kostora_backup_property(uuid)') is not null as backup_function_ready,
 (select count(*) from pg_trigger where tgname='kostora_audit_row' and not tgisinternal) as audit_triggers;
