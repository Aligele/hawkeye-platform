-- Roles for the three portals: pump attendant (role staff), supervisor (role staff + is_supervisor), manager and admin.
alter table public.hk_members add column if not exists is_supervisor boolean not null default false;

create function public.fp_level() returns text language sql stable security definer set search_path = '' as $$
  select case when m.role = 'staff' and m.is_supervisor then 'supervisor' else m.role end from public.hk_members m where m.user_id = auth.uid() and m.active $$;

create function public.fp_set_supervisor(p_user uuid, p_on boolean) returns void language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  update public.hk_members set is_supervisor = (coalesce(p_on,false) and role = 'staff') where user_id = p_user;
end $$;

create function public.fp_supervisors() returns setof uuid language sql stable security definer set search_path = '' as $$
  select user_id from public.hk_members where is_supervisor and role = 'staff' and coalesce(public.hk_my_role(),'') in ('admin','manager') $$;

create or replace function public.fp_close_shift(p_shift uuid, p_close jsonb, p_mpesa numeric, p_card numeric, p_cash numeric, p_note text default null) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; r record; c numeric; tl numeric; tot_l numeric := 0; tot_s numeric := 0; cr numeric; exp numeric; role text := public.fp_level();
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found then raise exception 'Shift not found'; end if;
  if role is null or (s.opened_by <> auth.uid() and role not in ('admin','manager','supervisor')) then raise exception 'permission denied' using errcode = '42501'; end if;
  if s.status <> 'open' then raise exception 'This shift is already closed'; end if;
  if coalesce(p_mpesa,0) < 0 or coalesce(p_card,0) < 0 or coalesce(p_cash,0) < 0 then raise exception 'Amounts cannot be negative'; end if;
  for r in select rd.*, p.name as pname from public.fp_readings rd join public.fp_pumps p on p.id = rd.pump_id where rd.shift_id = p_shift loop
    if p_close is null or not (p_close ? r.pump_id::text) then raise exception 'Enter the closing meter for %', r.pname; end if;
    c := (p_close ->> r.pump_id::text)::numeric;
    if c < r.open_meter then raise exception 'Closing meter for % is below the opening meter (%)', r.pname, r.open_meter; end if;
    update public.fp_readings set close_meter = c where shift_id = p_shift and pump_id = r.pump_id;
    update public.fp_pumps set meter = c where id = r.pump_id;
    tot_l := tot_l + (c - r.open_meter); tot_s := tot_s + round((c - r.open_meter) * r.price, 2);
  end loop;
  for r in select p.tank_id, t.name, sum(rd.close_meter - rd.open_meter) as l from public.fp_readings rd join public.fp_pumps p on p.id = rd.pump_id join public.fp_tanks t on t.id = p.tank_id where rd.shift_id = p_shift group by p.tank_id, t.name loop
    update public.fp_tanks set litres = litres - r.l where id = r.tank_id and litres >= r.l returning litres into tl;
    if not found then raise exception '% would go below zero. Check the meter readings or record the delivery first', r.name; end if;
    if r.l > 0 then insert into public.fp_tank_log (tank_id, kind, litres, after_litres, shift_id) values (r.tank_id, 'sales', -r.l, tl, p_shift); end if;
  end loop;
  select coalesce(sum(amount), 0) into cr from public.fp_credit where shift_id = p_shift and kind = 'sale';
  if coalesce(p_mpesa,0) + coalesce(p_card,0) + cr > tot_s then raise exception 'M-PESA, card and credit are more than the total sales (%)', tot_s; end if;
  exp := tot_s - coalesce(p_mpesa,0) - coalesce(p_card,0) - cr;
  update public.fp_shifts set status = 'closed', closed_by = auth.uid(), closed_at = now(), litres = tot_l, sales = tot_s, mpesa = coalesce(p_mpesa,0), card = coalesce(p_card,0),
    credit = cr, cash_expected = exp, cash_counted = coalesce(p_cash,0), variance = coalesce(p_cash,0) - exp, note = nullif(trim(p_note), '') where id = p_shift;
end $$;

create or replace function public.fp_receive(p_tank smallint, p_litres numeric, p_cost numeric, p_supplier text, p_ref text, p_day date default null) returns void language plpgsql security definer set search_path = '' as $$
declare t public.fp_tanks;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_litres is null or p_litres <= 0 then raise exception 'Litres must be more than zero'; end if;
  if coalesce(p_cost,0) < 0 then raise exception 'Cost cannot be negative'; end if;
  select * into t from public.fp_tanks where id = p_tank for update;
  if not found then raise exception 'Tank not found'; end if;
  if t.litres + p_litres > t.capacity then raise exception 'Not enough room: % has space for % litres', t.name, t.capacity - t.litres; end if;
  update public.fp_tanks set litres = litres + p_litres where id = p_tank;
  insert into public.fp_tank_log (tank_id, kind, litres, after_litres, cost_per_l, supplier, ref, day)
    values (p_tank, 'delivery', p_litres, t.litres + p_litres, p_cost, nullif(trim(p_supplier),''), nullif(trim(p_ref),''), coalesce(p_day, (now() at time zone 'Africa/Nairobi')::date));
end $$;

create or replace function public.fp_dip(p_tank smallint, p_measured numeric) returns void language plpgsql security definer set search_path = '' as $$
declare t public.fp_tanks;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into t from public.fp_tanks where id = p_tank for update;
  if not found then raise exception 'Tank not found'; end if;
  if exists (select 1 from public.fp_shifts where station_id = t.station_id and status = 'open') then raise exception 'Close the open shift at this station first'; end if;
  if p_measured is null or p_measured < 0 or p_measured > t.capacity then raise exception 'The measured litres must be between 0 and % (tank capacity)', t.capacity; end if;
  if p_measured = t.litres then return; end if;
  update public.fp_tanks set litres = p_measured where id = p_tank;
  insert into public.fp_tank_log (tank_id, kind, litres, after_litres) values (p_tank, 'dip', p_measured - t.litres, p_measured);
end $$;

create or replace function public.fp_credit_sale(p_shift uuid, p_customer uuid, p_fuel smallint, p_litres numeric) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; c public.fp_customers; pr numeric; amt numeric; role text := public.fp_level();
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found or s.status <> 'open' then raise exception 'The shift is not open'; end if;
  if role is null or (s.opened_by <> auth.uid() and role not in ('admin','manager','supervisor')) then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_litres is null or p_litres <= 0 then raise exception 'Litres must be more than zero'; end if;
  select * into c from public.fp_customers where id = p_customer and active;
  if not found then raise exception 'Customer not found or inactive'; end if;
  select price into pr from public.fp_fuels where id = p_fuel;
  if pr is null or pr <= 0 then raise exception 'That fuel has no price'; end if;
  amt := round(p_litres * pr, 2);
  if c.credit_limit > 0 and public.fp_balance(c.id) + amt > c.credit_limit then raise exception 'Over the credit limit of % for %', c.credit_limit, c.name; end if;
  insert into public.fp_credit (customer_id, kind, shift_id, fuel_id, litres, amount) values (p_customer, 'sale', p_shift, p_fuel, p_litres, amt);
end $$;

create or replace function public.fp_credit_payment(p_customer uuid, p_amount numeric, p_method text) returns void language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Amount must be more than zero'; end if;
  if not exists (select 1 from public.fp_customers where id = p_customer) then raise exception 'Customer not found'; end if;
  if p_amount > public.fp_balance(p_customer) then raise exception 'That is more than the customer owes (%)', public.fp_balance(p_customer); end if;
  insert into public.fp_credit (customer_id, kind, amount, method) values (p_customer, 'payment', p_amount, coalesce(nullif(p_method,''),'Cash'));
end $$;

create or replace function public.fp_void_credit(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare x public.fp_credit;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into x from public.fp_credit where id = p_id for update;
  if not found then raise exception 'Entry not found'; end if;
  if x.kind = 'sale' and not exists (select 1 from public.fp_shifts where id = x.shift_id and status = 'open') then raise exception 'That sale belongs to a closed shift'; end if;
  delete from public.fp_credit where id = p_id;
end $$;


-- Attendants see only their own shifts, readings and credit sales. Stock history is for supervisors and above.
drop policy fp_read on public.fp_shifts; drop policy fp_read on public.fp_readings; drop policy fp_read on public.fp_credit; drop policy fp_read on public.fp_tank_log;
create policy fp_read on public.fp_shifts for select to authenticated using (public.fp_level() in ('admin','manager','supervisor') or (opened_by = auth.uid() and public.fp_level() is not null));
create policy fp_read on public.fp_readings for select to authenticated using (public.fp_level() in ('admin','manager','supervisor') or exists (select 1 from public.fp_shifts s where s.id = shift_id and s.opened_by = auth.uid()));
create policy fp_read on public.fp_credit for select to authenticated using (public.fp_level() in ('admin','manager','supervisor') or by_user = auth.uid());
create policy fp_read on public.fp_tank_log for select to authenticated using (public.fp_level() in ('admin','manager','supervisor'));

-- Supervisor reports to the manager.
create table public.fp_reports (
  id uuid primary key default gen_random_uuid(), station_id smallint not null references public.fp_stations, day date not null,
  shifts int not null, litres numeric not null, sales numeric not null, variance numeric not null, cash_banked numeric check (cash_banked >= 0),
  body text not null check (length(body) between 1 and 2000), by_user uuid not null default auth.uid(), at timestamptz not null default now(),
  seen_by uuid, seen_at timestamptz);
alter table public.fp_reports enable row level security;
create policy fp_read on public.fp_reports for select to authenticated using (public.fp_level() in ('admin','manager') or (public.fp_level() = 'supervisor' and by_user = auth.uid()));
revoke all on public.fp_reports from anon, authenticated;
grant select on public.fp_reports to authenticated;

create function public.fp_submit_report(p_station smallint, p_day date, p_body text, p_banked numeric default null) returns void language plpgsql security definer set search_path = '' as $$
declare n int; l numeric; s numeric; v numeric;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_body is null or length(trim(p_body)) = 0 then raise exception 'Write a short report first'; end if;
  if p_day is null or p_day > (now() at time zone 'Africa/Nairobi')::date then raise exception 'Choose today or an earlier day'; end if;
  if exists (select 1 from public.fp_shifts where station_id = p_station and status = 'open' and day = p_day) then raise exception 'Close the open shift at this station first'; end if;
  select count(*), coalesce(sum(litres),0), coalesce(sum(sales),0), coalesce(sum(variance),0) into n, l, s, v from public.fp_shifts where station_id = p_station and day = p_day and status = 'closed';
  if n = 0 then raise exception 'No closed shifts at this station on that day'; end if;
  insert into public.fp_reports (station_id, day, shifts, litres, sales, variance, cash_banked, body) values (p_station, p_day, n, l, s, v, p_banked, trim(p_body));
end $$;

create function public.fp_mark_seen(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  update public.fp_reports set seen_by = auth.uid(), seen_at = now() where id = p_id and seen_at is null;
end $$;

revoke execute on function public.fp_level(), public.fp_set_supervisor(uuid,boolean), public.fp_supervisors(), public.fp_submit_report(smallint,date,text,numeric), public.fp_mark_seen(uuid) from public, anon;
grant execute on function public.fp_level(), public.fp_set_supervisor(uuid,boolean), public.fp_supervisors(), public.fp_submit_report(smallint,date,text,numeric), public.fp_mark_seen(uuid) to authenticated;
