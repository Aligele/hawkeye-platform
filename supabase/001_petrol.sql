-- Petrol station operations: stations, tanks, pumps, shifts, deliveries, credit customers.
-- Roles come from hk_my_role() (admin, manager, staff). Stock and money change only through the functions below.
create table public.fp_stations (id smallint generated always as identity primary key, name text not null unique check (length(name) between 1 and 60));
create table public.fp_fuels (
  id smallint generated always as identity primary key, name text not null unique,
  price numeric not null default 0 check (price >= 0), low_at numeric not null default 1000 check (low_at >= 0));
insert into public.fp_fuels(name) values ('Super petrol'),('Diesel'),('Kerosene');
create table public.fp_tanks (
  id smallint generated always as identity primary key,
  station_id smallint not null references public.fp_stations, fuel_id smallint not null references public.fp_fuels,
  name text not null check (length(name) between 1 and 40), capacity numeric not null check (capacity > 0),
  litres numeric not null default 0 check (litres >= 0), check (litres <= capacity),
  unique (station_id, name), unique (id, station_id));
create table public.fp_pumps (
  id smallint generated always as identity primary key,
  station_id smallint not null, tank_id smallint not null, name text not null check (length(name) between 1 and 40),
  meter numeric not null default 0 check (meter >= 0), unique (station_id, name),
  foreign key (tank_id, station_id) references public.fp_tanks (id, station_id));
create table public.fp_shifts (
  id uuid primary key default gen_random_uuid(), station_id smallint not null references public.fp_stations,
  day date not null default ((now() at time zone 'Africa/Nairobi')::date), kind text not null default 'Day' check (kind in ('Day','Night')),
  status text not null default 'open' check (status in ('open','closed')),
  opened_by uuid not null default auth.uid(), opened_at timestamptz not null default now(), closed_by uuid, closed_at timestamptz,
  litres numeric, sales numeric, mpesa numeric, card numeric, credit numeric, cash_expected numeric, cash_counted numeric, variance numeric, note text);
create unique index fp_one_open_shift on public.fp_shifts (station_id) where status = 'open';
create table public.fp_readings (
  shift_id uuid not null references public.fp_shifts on delete cascade, pump_id smallint not null references public.fp_pumps,
  open_meter numeric not null, close_meter numeric, price numeric not null, primary key (shift_id, pump_id));
create table public.fp_tank_log (
  id uuid primary key default gen_random_uuid(), tank_id smallint not null references public.fp_tanks,
  kind text not null check (kind in ('delivery','sales','dip')), litres numeric not null, after_litres numeric not null,
  cost_per_l numeric check (cost_per_l >= 0), supplier text, ref text, day date not null default ((now() at time zone 'Africa/Nairobi')::date),
  shift_id uuid references public.fp_shifts on delete cascade, by_user uuid not null default auth.uid(), at timestamptz not null default now());
create table public.fp_customers (
  id uuid primary key default gen_random_uuid(), name text not null check (length(name) between 1 and 80), phone text,
  credit_limit numeric not null default 0 check (credit_limit >= 0), active boolean not null default true);
create table public.fp_credit (
  id uuid primary key default gen_random_uuid(), customer_id uuid not null references public.fp_customers,
  kind text not null check (kind in ('sale','payment')), shift_id uuid references public.fp_shifts on delete cascade,
  fuel_id smallint references public.fp_fuels, litres numeric, amount numeric not null check (amount > 0), method text,
  by_user uuid not null default auth.uid(), at timestamptz not null default now(),
  check ((kind = 'sale' and shift_id is not null and fuel_id is not null and litres > 0) or (kind = 'payment' and shift_id is null and method is not null)));
alter table public.hk_expenses add column station_id smallint references public.fp_stations;

alter table public.fp_stations enable row level security; alter table public.fp_fuels enable row level security;
alter table public.fp_tanks enable row level security; alter table public.fp_pumps enable row level security;
alter table public.fp_shifts enable row level security; alter table public.fp_readings enable row level security;
alter table public.fp_tank_log enable row level security; alter table public.fp_customers enable row level security;
alter table public.fp_credit enable row level security;
create policy fp_read on public.fp_stations for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_fuels for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_tanks for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_pumps for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_shifts for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_readings for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_tank_log for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_customers for select to authenticated using (public.hk_my_role() is not null);
create policy fp_read on public.fp_credit for select to authenticated using (public.hk_my_role() is not null);
create policy fp_add on public.fp_stations for insert to authenticated with check (public.hk_my_role() = 'admin');
create policy fp_edit on public.fp_stations for update to authenticated using (public.hk_my_role() = 'admin') with check (public.hk_my_role() = 'admin');
create policy fp_price on public.fp_fuels for update to authenticated using (public.hk_my_role() in ('admin','manager')) with check (public.hk_my_role() in ('admin','manager'));
create policy fp_add on public.fp_tanks for insert to authenticated with check (public.hk_my_role() = 'admin');
create policy fp_edit on public.fp_tanks for update to authenticated using (public.hk_my_role() = 'admin') with check (public.hk_my_role() = 'admin');
create policy fp_add on public.fp_pumps for insert to authenticated with check (public.hk_my_role() = 'admin');
create policy fp_edit on public.fp_pumps for update to authenticated using (public.hk_my_role() = 'admin') with check (public.hk_my_role() = 'admin');
create policy fp_add on public.fp_customers for insert to authenticated with check (public.hk_my_role() in ('admin','manager'));
create policy fp_edit on public.fp_customers for update to authenticated using (public.hk_my_role() in ('admin','manager')) with check (public.hk_my_role() in ('admin','manager'));

revoke all on public.fp_stations, public.fp_fuels, public.fp_tanks, public.fp_pumps, public.fp_shifts, public.fp_readings, public.fp_tank_log, public.fp_customers, public.fp_credit from anon, authenticated;
grant select on public.fp_stations, public.fp_fuels, public.fp_tanks, public.fp_pumps, public.fp_shifts, public.fp_readings, public.fp_tank_log, public.fp_customers, public.fp_credit to authenticated;
grant insert (name), update (name) on public.fp_stations to authenticated;
grant update (price, low_at) on public.fp_fuels to authenticated;
grant insert (station_id, fuel_id, name, capacity), update (name, capacity) on public.fp_tanks to authenticated;
grant insert (station_id, tank_id, name, meter), update (name) on public.fp_pumps to authenticated;
grant insert (name, phone, credit_limit), update (name, phone, credit_limit, active) on public.fp_customers to authenticated;

create function public.fp_balance(p_customer uuid) returns numeric language sql stable security definer set search_path = '' as $$
  select coalesce(sum(case when kind = 'sale' then amount else -amount end), 0) from public.fp_credit where customer_id = p_customer $$;

create function public.fp_open_shift(p_station smallint, p_kind text default 'Day') returns uuid language plpgsql security definer set search_path = '' as $$
declare sid uuid; bad text;
begin
  if public.hk_my_role() is null then raise exception 'permission denied' using errcode = '42501'; end if;
  if exists (select 1 from public.fp_shifts where station_id = p_station and status = 'open') then raise exception 'A shift is already open at this station'; end if;
  if not exists (select 1 from public.fp_pumps where station_id = p_station) then raise exception 'This station has no pumps yet'; end if;
  select f.name into bad from public.fp_pumps p join public.fp_tanks t on t.id = p.tank_id join public.fp_fuels f on f.id = t.fuel_id where p.station_id = p_station and f.price <= 0 limit 1;
  if bad is not null then raise exception 'Set the price of % first', bad; end if;
  insert into public.fp_shifts (station_id, kind) values (p_station, coalesce(p_kind, 'Day')) returning id into sid;
  insert into public.fp_readings (shift_id, pump_id, open_meter, price)
    select sid, p.id, p.meter, f.price from public.fp_pumps p join public.fp_tanks t on t.id = p.tank_id join public.fp_fuels f on f.id = t.fuel_id where p.station_id = p_station;
  return sid;
end $$;

create function public.fp_close_shift(p_shift uuid, p_close jsonb, p_mpesa numeric, p_card numeric, p_cash numeric, p_note text default null) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; r record; c numeric; tl numeric; tot_l numeric := 0; tot_s numeric := 0; cr numeric; exp numeric; role text := public.hk_my_role();
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found then raise exception 'Shift not found'; end if;
  if role is null or (s.opened_by <> auth.uid() and role not in ('admin','manager')) then raise exception 'permission denied' using errcode = '42501'; end if;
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

create function public.fp_reopen_shift(p_shift uuid) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; r record;
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found or s.status <> 'closed' then raise exception 'Only a closed shift can be reopened'; end if;
  if exists (select 1 from public.fp_shifts where station_id = s.station_id and opened_at > s.opened_at) then raise exception 'Only the latest shift of a station can be reopened'; end if;
  if exists (select 1 from public.fp_tank_log l join public.fp_tanks t on t.id = l.tank_id where t.station_id = s.station_id and l.at > s.closed_at) then raise exception 'A delivery or dip was recorded after this shift, so it cannot be reopened'; end if;
  for r in select tank_id, sum(-litres) as l from public.fp_tank_log where shift_id = p_shift and kind = 'sales' group by tank_id loop
    update public.fp_tanks set litres = litres + r.l where id = r.tank_id;
  end loop;
  delete from public.fp_tank_log where shift_id = p_shift and kind = 'sales';
  update public.fp_pumps p set meter = rd.open_meter from public.fp_readings rd where rd.shift_id = p_shift and rd.pump_id = p.id;
  update public.fp_readings set close_meter = null where shift_id = p_shift;
  update public.fp_shifts set status = 'open', closed_by = null, closed_at = null, litres = null, sales = null, mpesa = null, card = null, credit = null, cash_expected = null, cash_counted = null, variance = null where id = p_shift;
end $$;

create function public.fp_receive(p_tank smallint, p_litres numeric, p_cost numeric, p_supplier text, p_ref text, p_day date default null) returns void language plpgsql security definer set search_path = '' as $$
declare t public.fp_tanks;
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_litres is null or p_litres <= 0 then raise exception 'Litres must be more than zero'; end if;
  if coalesce(p_cost,0) < 0 then raise exception 'Cost cannot be negative'; end if;
  select * into t from public.fp_tanks where id = p_tank for update;
  if not found then raise exception 'Tank not found'; end if;
  if t.litres + p_litres > t.capacity then raise exception 'Not enough room: % has space for % litres', t.name, t.capacity - t.litres; end if;
  update public.fp_tanks set litres = litres + p_litres where id = p_tank;
  insert into public.fp_tank_log (tank_id, kind, litres, after_litres, cost_per_l, supplier, ref, day)
    values (p_tank, 'delivery', p_litres, t.litres + p_litres, p_cost, nullif(trim(p_supplier),''), nullif(trim(p_ref),''), coalesce(p_day, (now() at time zone 'Africa/Nairobi')::date));
end $$;

create function public.fp_dip(p_tank smallint, p_measured numeric) returns void language plpgsql security definer set search_path = '' as $$
declare t public.fp_tanks;
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into t from public.fp_tanks where id = p_tank for update;
  if not found then raise exception 'Tank not found'; end if;
  if exists (select 1 from public.fp_shifts where station_id = t.station_id and status = 'open') then raise exception 'Close the open shift at this station first'; end if;
  if p_measured is null or p_measured < 0 or p_measured > t.capacity then raise exception 'The measured litres must be between 0 and % (tank capacity)', t.capacity; end if;
  if p_measured = t.litres then return; end if;
  update public.fp_tanks set litres = p_measured where id = p_tank;
  insert into public.fp_tank_log (tank_id, kind, litres, after_litres) values (p_tank, 'dip', p_measured - t.litres, p_measured);
end $$;

create function public.fp_set_meter(p_pump smallint, p_meter numeric) returns void language plpgsql security definer set search_path = '' as $$
declare st smallint;
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  select station_id into st from public.fp_pumps where id = p_pump for update;
  if not found then raise exception 'Pump not found'; end if;
  if exists (select 1 from public.fp_shifts where station_id = st and status = 'open') then raise exception 'Close the open shift at this station first'; end if;
  if p_meter is null or p_meter < 0 then raise exception 'Meter cannot be negative'; end if;
  update public.fp_pumps set meter = p_meter where id = p_pump;
end $$;

create function public.fp_credit_sale(p_shift uuid, p_customer uuid, p_fuel smallint, p_litres numeric) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; c public.fp_customers; pr numeric; amt numeric; role text := public.hk_my_role();
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found or s.status <> 'open' then raise exception 'The shift is not open'; end if;
  if role is null or (s.opened_by <> auth.uid() and role not in ('admin','manager')) then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_litres is null or p_litres <= 0 then raise exception 'Litres must be more than zero'; end if;
  select * into c from public.fp_customers where id = p_customer and active;
  if not found then raise exception 'Customer not found or inactive'; end if;
  select price into pr from public.fp_fuels where id = p_fuel;
  if pr is null or pr <= 0 then raise exception 'That fuel has no price'; end if;
  amt := round(p_litres * pr, 2);
  if c.credit_limit > 0 and public.fp_balance(c.id) + amt > c.credit_limit then raise exception 'Over the credit limit of % for %', c.credit_limit, c.name; end if;
  insert into public.fp_credit (customer_id, kind, shift_id, fuel_id, litres, amount) values (p_customer, 'sale', p_shift, p_fuel, p_litres, amt);
end $$;

create function public.fp_credit_payment(p_customer uuid, p_amount numeric, p_method text) returns void language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Amount must be more than zero'; end if;
  if not exists (select 1 from public.fp_customers where id = p_customer) then raise exception 'Customer not found'; end if;
  if p_amount > public.fp_balance(p_customer) then raise exception 'That is more than the customer owes (%)', public.fp_balance(p_customer); end if;
  insert into public.fp_credit (customer_id, kind, amount, method) values (p_customer, 'payment', p_amount, coalesce(nullif(p_method,''),'Cash'));
end $$;

create function public.fp_void_credit(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare x public.fp_credit;
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into x from public.fp_credit where id = p_id for update;
  if not found then raise exception 'Entry not found'; end if;
  if x.kind = 'sale' and not exists (select 1 from public.fp_shifts where id = x.shift_id and status = 'open') then raise exception 'That sale belongs to a closed shift'; end if;
  delete from public.fp_credit where id = p_id;
end $$;

revoke execute on function public.fp_balance(uuid), public.fp_open_shift(smallint,text), public.fp_close_shift(uuid,jsonb,numeric,numeric,numeric,text), public.fp_reopen_shift(uuid),
  public.fp_receive(smallint,numeric,numeric,text,text,date), public.fp_dip(smallint,numeric), public.fp_set_meter(smallint,numeric), public.fp_credit_sale(uuid,uuid,smallint,numeric),
  public.fp_credit_payment(uuid,numeric,text), public.fp_void_credit(uuid) from public, anon;
grant execute on function public.fp_balance(uuid), public.fp_open_shift(smallint,text), public.fp_close_shift(uuid,jsonb,numeric,numeric,numeric,text), public.fp_reopen_shift(uuid),
  public.fp_receive(smallint,numeric,numeric,text,text,date), public.fp_dip(smallint,numeric), public.fp_set_meter(smallint,numeric), public.fp_credit_sale(uuid,uuid,smallint,numeric),
  public.fp_credit_payment(uuid,numeric,text), public.fp_void_credit(uuid) to authenticated;
