-- Kostora v0.16: lifecycle of a rental contract.
-- Requires billing_v06, portal_v09 and recovery_v015. No historical data deleted.
begin;
alter table public.rental_contracts add column if not exists checked_out_at timestamptz;
-- Prevent ordinary browser clients rewriting historical contract identities or charges.
revoke update,delete on public.rental_contracts from public,anon,authenticated;

create or replace function kostora_private.check_in_guard()
returns trigger language plpgsql security definer set search_path='' as $$
declare m boolean; d date:=timezone('Asia/Makassar',now())::date;
begin
 if new.active is distinct from true or new.checked_out_at is not null then raise exception 'Kontrak baru harus aktif'; end if;
 if new.start_date>d or (new.end_date is not null and new.end_date<d) then raise exception 'Check-in harus pada atau sebelum hari ini dengan kontrak belum berakhir'; end if;
 select maintenance into m from public.rooms where id=new.room_id and owner_id=new.owner_id and property_id=new.property_id for update;
 if not found or m then raise exception 'Kamar tidak tersedia'; end if;
 return new;
end $$;
revoke all on function kostora_private.check_in_guard() from public,anon,authenticated;
drop trigger if exists kostora_check_in_guard on public.rental_contracts;
create trigger kostora_check_in_guard before insert on public.rental_contracts for each row execute function kostora_private.check_in_guard();

create or replace function kostora_private.room_maintenance_guard()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.maintenance and exists(select 1 from public.rental_contracts where room_id=new.id and active) then raise exception 'Kamar masih memiliki kontrak aktif'; end if;
 return new;
end $$;
revoke all on function kostora_private.room_maintenance_guard() from public,anon,authenticated;
drop trigger if exists kostora_room_maintenance_guard on public.rooms;
create trigger kostora_room_maintenance_guard before update of maintenance on public.rooms for each row execute function kostora_private.room_maintenance_guard();

-- Lock relevant contracts before generating invoices, coordinating with checkout/renewal.
create or replace function kostora_private.generate_invoices(p_owner uuid)
returns bigint language plpgsql security definer set search_path='' as $$
declare n bigint; d date:=timezone('Asia/Makassar',now())::date+7;
begin
 perform 1 from public.rental_contracts c where c.active and (p_owner is null or c.owner_id=p_owner) order by c.id for update;
 insert into public.invoices(owner_id,property_id,contract_id,period_start,due_date,total)
 select c.owner_id,c.property_id,c.id,x.due,x.due,c.monthly_rent
 from public.rental_contracts c
 cross join lateral generate_series(0,greatest(0,((extract(year from d)::int-extract(year from c.first_due_date)::int)*12+extract(month from d)::int-extract(month from c.first_due_date)::int))) g(i)
 cross join lateral (select (c.first_due_date+make_interval(months=>g.i))::date as due) x
 where c.active and (p_owner is null or c.owner_id=p_owner) and x.due<=d and (c.end_date is null or x.due<=c.end_date)
 on conflict(contract_id,period_start) do nothing;
 get diagnostics n=row_count; return n;
end $$;
revoke all on function kostora_private.generate_invoices(uuid) from public,anon,authenticated;

create or replace function public.kostora_checkout(p_contract uuid)
returns bigint language plpgsql security definer set search_path='' as $$
declare c public.rental_contracts%rowtype; d date:=timezone('Asia/Makassar',now())::date; cutoff date; n bigint;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 select * into c from public.rental_contracts where id=p_contract and owner_id=auth.uid() for update;
 if not found or not c.active then raise exception 'Kontrak aktif tidak ditemukan'; end if;
 if c.start_date>d then raise exception 'Kontrak belum dimulai'; end if;
 cutoff:=least(d,coalesce(c.end_date,d));
 -- Never silently delete or change advance invoices.
 if exists(select 1 from public.invoices where contract_id=c.id and due_date>cutoff) then raise exception 'Ada tagihan setelah tanggal akhir. Selesaikan koreksi tagihan terlebih dahulu; checkout dibatalkan.'; end if;
 -- Record all due cycles up to the contractual cutoff before ending the contract.
 insert into public.invoices(owner_id,property_id,contract_id,period_start,due_date,total)
 select c.owner_id,c.property_id,c.id,x.due,x.due,c.monthly_rent
 from generate_series(0,greatest(0,((extract(year from cutoff)::int-extract(year from c.first_due_date)::int)*12+extract(month from cutoff)::int-extract(month from c.first_due_date)::int))) g(i)
 cross join lateral (select (c.first_due_date+make_interval(months=>g.i))::date as due) x
 where x.due<=cutoff on conflict(contract_id,period_start) do nothing;
 get diagnostics n=row_count;
 update public.rental_contracts set active=false,end_date=cutoff,checked_out_at=now() where id=c.id;
 delete from kostora_private.portal_links where contract_id=c.id;
 return n;
end $$;
create or replace function public.kostora_renew_contract(p_contract uuid,p_end date)
returns void language plpgsql security definer set search_path='' as $$
declare c public.rental_contracts%rowtype; d date:=timezone('Asia/Makassar',now())::date;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 select * into c from public.rental_contracts where id=p_contract and owner_id=auth.uid() for update;
 if not found or not c.active then raise exception 'Kontrak aktif tidak ditemukan'; end if;
 if c.end_date is null then raise exception 'Kontrak tanpa tanggal akhir tidak perlu diperpanjang'; end if;
 if c.end_date<d then raise exception 'Kontrak kedaluwarsa; gunakan checkout dan check-in baru'; end if;
 if p_end is null or p_end<=c.end_date then raise exception 'Tanggal akhir baru harus setelah tanggal akhir lama'; end if;
 update public.rental_contracts set end_date=p_end where id=c.id;
end $$;
revoke all on function public.kostora_checkout(uuid),public.kostora_renew_contract(uuid,date) from public,anon,authenticated;
grant execute on function public.kostora_checkout(uuid),public.kostora_renew_contract(uuid,date) to authenticated;
commit;
select to_regprocedure('public.kostora_checkout(uuid)') is not null as checkout_ready,
 to_regprocedure('public.kostora_renew_contract(uuid,date)') is not null as renewal_ready,
 not has_table_privilege('authenticated','public.rental_contracts','UPDATE') as direct_update_blocked;
