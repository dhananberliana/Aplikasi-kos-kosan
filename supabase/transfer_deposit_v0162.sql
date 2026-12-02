-- v0.16.2: room transfer and deposit ledger. Requires recovery_v015 and lifecycle_v016.
begin;
alter table public.rental_contracts add column if not exists transferred_from uuid references public.rental_contracts(id);
create table if not exists public.deposit_movements (
 id uuid primary key default gen_random_uuid(), owner_id uuid not null, property_id uuid not null, contract_id uuid not null,
 kind text not null check(kind in ('receive','refund')), amount bigint not null check(amount>0),
 note text not null check(length(trim(note)) between 1 and 500), occurred_at timestamptz not null default now(),
 foreign key(contract_id,property_id,owner_id) references public.rental_contracts(id,property_id,owner_id)
);
alter table public.deposit_movements enable row level security;
revoke all on public.deposit_movements from public,anon,authenticated;
grant select on public.deposit_movements to authenticated;
drop policy if exists deposit_owner_read on public.deposit_movements;
create policy deposit_owner_read on public.deposit_movements for select to authenticated using(owner_id=(select auth.uid()));
create index if not exists deposit_contract_idx on public.deposit_movements(contract_id);
drop trigger if exists kostora_audit_row on public.deposit_movements;
create trigger kostora_audit_row after insert on public.deposit_movements for each row execute function kostora_private.audit_row();

create or replace function public.kostora_record_deposit(p_contract uuid,p_kind text,p_amount bigint,p_note text,p_request uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare c public.rental_contracts%rowtype; balance numeric; prior public.deposit_movements%rowtype;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 select * into c from public.rental_contracts where id=p_contract and owner_id=auth.uid() for update;
 if not found then raise exception 'Kontrak tidak ditemukan'; end if;
 if p_request is null or p_kind is null or p_kind not in ('receive','refund') or p_amount is null or p_amount<=0 or length(trim(coalesce(p_note,''))) not between 1 and 500 then raise exception 'Data deposit tidak valid'; end if;
 select * into prior from public.deposit_movements where id=p_request;
 if found then
  if prior.contract_id=c.id and prior.owner_id=c.owner_id and prior.kind=p_kind and prior.amount=p_amount and prior.note=trim(p_note) then return prior.id; end if;
  raise exception 'ID transaksi sudah digunakan';
 end if;
 select coalesce(sum(case when kind='receive' then amount else -amount end),0) into balance from public.deposit_movements where contract_id=c.id;
 if p_kind='receive' and balance+p_amount>c.deposit then raise exception 'Penerimaan melebihi deposit kontraktual'; end if;
 if p_kind='refund' and (c.active or p_amount>balance) then raise exception 'Refund hanya untuk kontrak nonaktif dan maksimal saldo deposit'; end if;
 insert into public.deposit_movements(id,owner_id,property_id,contract_id,kind,amount,note)
 values(p_request,c.owner_id,c.property_id,c.id,p_kind,p_amount,trim(p_note));
 return p_request;
end $$;
create or replace function public.kostora_transfer_room(p_contract uuid,p_room uuid,p_first_due date)
returns uuid language plpgsql security definer set search_path='' as $$
declare c public.rental_contracts%rowtype; r public.rooms%rowtype; new_id uuid; d date:=timezone('Asia/Makassar',now())::date;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 select * into c from public.rental_contracts where id=p_contract and owner_id=auth.uid() for update;
 if not found or not c.active or c.start_date>d or (c.end_date is not null and c.end_date<d) then raise exception 'Kontrak aktif yang berlaku diperlukan'; end if;
 if p_room=c.room_id or p_first_due is null or p_first_due<=d or (c.end_date is not null and p_first_due>c.end_date) then raise exception 'Kamar atau jatuh tempo baru tidak valid'; end if;
 select * into r from public.rooms where id=p_room and owner_id=c.owner_id and property_id=c.property_id;
 if not found or r.maintenance then raise exception 'Kamar tujuan tidak tersedia'; end if;
 -- Checkout and insertion are atomic; failure restores the original contract.
 perform public.kostora_checkout(c.id);
 insert into public.rental_contracts(owner_id,property_id,room_id,tenant_id,start_date,end_date,first_due_date,monthly_rent,deposit,active,transferred_from)
 values(c.owner_id,c.property_id,r.id,c.tenant_id,d,c.end_date,p_first_due,r.rent,r.deposit,true,c.id) returning id into new_id;
 return new_id;
end $$;
-- Browser cannot forge transfer lineage on new contracts.
revoke insert on public.rental_contracts from authenticated;
grant insert(owner_id,property_id,room_id,tenant_id,start_date,end_date,first_due_date,monthly_rent,deposit) on public.rental_contracts to authenticated;
revoke all on function public.kostora_record_deposit(uuid,text,bigint,text,uuid),public.kostora_transfer_room(uuid,uuid,date) from public,anon,authenticated;
grant execute on function public.kostora_record_deposit(uuid,text,bigint,text,uuid),public.kostora_transfer_room(uuid,uuid,date) to authenticated;
create or replace function public.kostora_backup_property_v3(p_property uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb; entries jsonb;
begin
 result:=public.kostora_backup_property(p_property);
 select coalesce(jsonb_agg(to_jsonb(d)),'[]'::jsonb) into entries from public.deposit_movements d where d.owner_id=auth.uid() and d.property_id=p_property;
 return jsonb_set(jsonb_set(result,'{version}','3'::jsonb),'{data,deposit_movements}',entries,true);
end $$;
revoke all on function public.kostora_backup_property_v3(uuid) from public,anon,authenticated;
grant execute on function public.kostora_backup_property_v3(uuid) to authenticated;
commit;
select to_regprocedure('public.kostora_transfer_room(uuid,uuid,date)') is not null as transfer_ready,
 to_regprocedure('public.kostora_record_deposit(uuid,text,bigint,text,uuid)') is not null as deposit_ready,
 to_regprocedure('public.kostora_backup_property_v3(uuid)') is not null as backup_ready;
