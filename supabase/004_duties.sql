-- Duties: attendants run their own shifts, supervisors check and report, managers and admins step in only to correct. Checklists and an activity log.
create table public.fp_check_items (id smallint generated always as identity primary key, kind text not null check (kind in ('start','end')), pos smallint not null, text text not null);
insert into public.fp_check_items (kind, pos, text) values
 ('start',1,'Pump meters match the last closing reading'),
 ('start',2,'Pumps, nozzles and hoses are clean with no leaks'),
 ('start',3,'Fire extinguishers are in place'),
 ('start',4,'Price boards show the current prices'),
 ('start',5,'Cash float counted and recorded'),
 ('end',1,'All sales are recorded, including credit sales'),
 ('end',2,'Cash is counted and sealed for banking'),
 ('end',3,'Pumps are switched off and the area is clean'),
 ('end',4,'Anything unusual is written in the note');
alter table public.fp_check_items enable row level security;
create policy fp_read on public.fp_check_items for select to authenticated using (public.hk_my_role() is not null);
revoke all on public.fp_check_items from anon, authenticated; grant select on public.fp_check_items to authenticated;

alter table public.fp_shifts add column start_checks smallint[], add column end_checks smallint[], add column closed_override boolean not null default false;

create table public.fp_activity (id bigint generated always as identity primary key, at timestamptz not null default now(), user_id uuid default auth.uid(), action text not null, station_id smallint, detail text);
alter table public.fp_activity enable row level security;
create policy fp_read on public.fp_activity for select to authenticated using (public.hk_my_role() in ('admin','manager'));
revoke all on public.fp_activity from anon, authenticated; grant select on public.fp_activity to authenticated;
create index fp_activity_at on public.fp_activity (at desc);

create function public.fp_log(p_action text, p_station smallint, p_detail text) returns void language sql security definer set search_path = '' as $$
  insert into public.fp_activity (action, station_id, detail) values (p_action, p_station, left(p_detail, 300)) $$;
revoke execute on function public.fp_log(text, smallint, text) from public, anon, authenticated;

create function public.fp_trg_fuel() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.price is distinct from old.price then perform public.fp_log('price', null, new.name || ': ' || old.price || ' to ' || new.price); end if;
  if new.low_at is distinct from old.low_at then perform public.fp_log('setup', null, new.name || ' low-stock warning: ' || old.low_at || ' to ' || new.low_at || ' L'); end if;
  return new;
end $$;
create trigger fp_fuel_log after update on public.fp_fuels for each row execute function public.fp_trg_fuel();
create function public.fp_trg_cust() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then perform public.fp_log('customer', null, 'Added ' || new.name || ', limit ' || new.credit_limit);
  elsif new.credit_limit is distinct from old.credit_limit or new.active is distinct from old.active then perform public.fp_log('customer', null, new.name || ': limit ' || old.credit_limit || ' to ' || new.credit_limit || (case when new.active then '' else ', deactivated' end)); end if;
  return new;
end $$;
create trigger fp_cust_log after insert or update on public.fp_customers for each row execute function public.fp_trg_cust();
create function public.fp_trg_setup() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_table_name = 'fp_stations' then perform public.fp_log('setup', new.id, 'Added station ' || new.name);
  elsif tg_table_name = 'fp_tanks' then perform public.fp_log('setup', new.station_id, 'Added tank ' || new.name);
  else perform public.fp_log('setup', new.station_id, 'Added pump ' || new.name); end if;
  return new;
end $$;
create trigger fp_st_log after insert on public.fp_stations for each row execute function public.fp_trg_setup();
create trigger fp_tk_log after insert on public.fp_tanks for each row execute function public.fp_trg_setup();
create trigger fp_pm_log after insert on public.fp_pumps for each row execute function public.fp_trg_setup();

drop function public.fp_open_shift(smallint, text);
drop function public.fp_close_shift(uuid, jsonb, numeric, numeric, numeric, text);

create function public.fp_open_shift(p_station smallint, p_kind text, p_checks smallint[]) returns uuid language plpgsql security definer set search_path = '' as $$
declare sid uuid; bad text;
begin
  if coalesce(public.fp_level(),'') <> 'staff' then raise exception 'Only a pump attendant opens a shift'; end if;
  if exists (select 1 from public.fp_shifts where station_id = p_station and status = 'open') then raise exception 'A shift is already open at this station'; end if;
  if not exists (select 1 from public.fp_pumps where station_id = p_station) then raise exception 'This station has no pumps yet'; end if;
  select f.name into bad from public.fp_pumps p join public.fp_tanks t on t.id = p.tank_id join public.fp_fuels f on f.id = t.fuel_id where p.station_id = p_station and f.price <= 0 limit 1;
  if bad is not null then raise exception 'Set the price of % first', bad; end if;
  if exists (select 1 from public.fp_check_items where kind = 'start' and not (id = any (coalesce(p_checks, '{}')))) then raise exception 'Tick every item on the start-of-shift checklist'; end if;
  insert into public.fp_shifts (station_id, kind, start_checks) values (p_station, coalesce(p_kind, 'Day'), p_checks) returning id into sid;
  insert into public.fp_readings (shift_id, pump_id, open_meter, price)
    select sid, p.id, p.meter, f.price from public.fp_pumps p join public.fp_tanks t on t.id = p.tank_id join public.fp_fuels f on f.id = t.fuel_id where p.station_id = p_station;
  perform public.fp_log('open', p_station, 'Opened ' || coalesce(p_kind, 'Day') || ' shift');
  return sid;
end $$;

create function public.fp_close_shift(p_shift uuid, p_close jsonb, p_mpesa numeric, p_card numeric, p_cash numeric, p_note text default null, p_checks smallint[] default null) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; r record; c numeric; tl numeric; tot_l numeric := 0; tot_s numeric := 0; cr numeric; exp numeric; lvl text := public.fp_level(); own boolean;
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found then raise exception 'Shift not found'; end if;
  own := s.opened_by = auth.uid();
  if lvl is null or (not own and lvl not in ('admin','manager')) then raise exception 'Only the attendant who opened the shift can close it'; end if;
  if s.status <> 'open' then raise exception 'This shift is already closed'; end if;
  if own and exists (select 1 from public.fp_check_items where kind = 'end' and not (id = any (coalesce(p_checks, '{}')))) then raise exception 'Tick every item on the end-of-shift checklist'; end if;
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
    credit = cr, cash_expected = exp, cash_counted = coalesce(p_cash,0), variance = coalesce(p_cash,0) - exp, note = nullif(trim(p_note), ''),
    end_checks = case when own then p_checks end, closed_override = not own where id = p_shift;
  perform public.fp_log(case when own then 'close' else 'override' end, s.station_id, (case when own then 'Closed ' else 'Closed on behalf of the attendant: ' end) || s.kind || ' shift, sales ' || tot_s || ', cash difference ' || (coalesce(p_cash,0) - exp));
end $$;

create or replace function public.fp_reopen_shift(p_shift uuid) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; r record;
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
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
  update public.fp_shifts set status = 'open', closed_by = null, closed_at = null, litres = null, sales = null, mpesa = null, card = null, credit = null, cash_expected = null, cash_counted = null, variance = null, end_checks = null, closed_override = false where id = p_shift;
  perform public.fp_log('reopen', s.station_id, 'Reopened ' || s.kind || ' shift of ' || s.day);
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
  perform public.fp_log('delivery', t.station_id, 'Received ' || p_litres || ' L into ' || t.name || coalesce(' from ' || nullif(trim(p_supplier),''), ''));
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
  perform public.fp_log('dip', t.station_id, t.name || ': system ' || t.litres || ' L, measured ' || p_measured || ' L');
end $$;

create or replace function public.fp_set_meter(p_pump smallint, p_meter numeric) returns void language plpgsql security definer set search_path = '' as $$
declare st smallint; old numeric; nm text;
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  select station_id, meter, name into st, old, nm from public.fp_pumps where id = p_pump for update;
  if not found then raise exception 'Pump not found'; end if;
  if exists (select 1 from public.fp_shifts where station_id = st and status = 'open') then raise exception 'Close the open shift at this station first'; end if;
  if p_meter is null or p_meter < 0 then raise exception 'Meter cannot be negative'; end if;
  update public.fp_pumps set meter = p_meter where id = p_pump;
  perform public.fp_log('meter', st, nm || ' meter corrected from ' || old || ' to ' || p_meter);
end $$;

create or replace function public.fp_credit_sale(p_shift uuid, p_customer uuid, p_fuel smallint, p_litres numeric) returns void language plpgsql security definer set search_path = '' as $$
declare s public.fp_shifts; c public.fp_customers; pr numeric; amt numeric;
begin
  select * into s from public.fp_shifts where id = p_shift for update;
  if not found or s.status <> 'open' then raise exception 'The shift is not open'; end if;
  if s.opened_by <> auth.uid() then raise exception 'Only the attendant on this shift records its credit sales'; end if;
  if p_litres is null or p_litres <= 0 then raise exception 'Litres must be more than zero'; end if;
  select * into c from public.fp_customers where id = p_customer and active;
  if not found then raise exception 'Customer not found or inactive'; end if;
  select price into pr from public.fp_fuels where id = p_fuel;
  if pr is null or pr <= 0 then raise exception 'That fuel has no price'; end if;
  amt := round(p_litres * pr, 2);
  if c.credit_limit > 0 and public.fp_balance(c.id) + amt > c.credit_limit then raise exception 'Over the credit limit of % for %', c.credit_limit, c.name; end if;
  insert into public.fp_credit (customer_id, kind, shift_id, fuel_id, litres, amount) values (p_customer, 'sale', p_shift, p_fuel, p_litres, amt);
  perform public.fp_log('credit', s.station_id, 'Credit sale to ' || c.name || ': ' || p_litres || ' L, ' || amt);
end $$;

create or replace function public.fp_credit_payment(p_customer uuid, p_amount numeric, p_method text) returns void language plpgsql security definer set search_path = '' as $$
declare nm text;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Amount must be more than zero'; end if;
  select name into nm from public.fp_customers where id = p_customer;
  if not found then raise exception 'Customer not found'; end if;
  if p_amount > public.fp_balance(p_customer) then raise exception 'That is more than the customer owes (%)', public.fp_balance(p_customer); end if;
  insert into public.fp_credit (customer_id, kind, amount, method) values (p_customer, 'payment', p_amount, coalesce(nullif(p_method,''),'Cash'));
  perform public.fp_log('payment', null, 'Payment from ' || nm || ': ' || p_amount || ' by ' || coalesce(nullif(p_method,''),'Cash'));
end $$;

create or replace function public.fp_void_credit(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare x public.fp_credit;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into x from public.fp_credit where id = p_id for update;
  if not found then raise exception 'Entry not found'; end if;
  if x.kind = 'sale' and not exists (select 1 from public.fp_shifts where id = x.shift_id and status = 'open') then raise exception 'That sale belongs to a closed shift'; end if;
  delete from public.fp_credit where id = p_id;
  perform public.fp_log('void', null, 'Removed a credit ' || x.kind || ' of ' || x.amount);
end $$;

create or replace function public.fp_submit_report(p_station smallint, p_day date, p_body text, p_banked numeric default null) returns void language plpgsql security definer set search_path = '' as $$
declare n int; l numeric; s numeric; v numeric;
begin
  if coalesce(public.fp_level(),'') <> 'supervisor' then raise exception 'Only a supervisor sends the daily report'; end if;
  if p_body is null or length(trim(p_body)) = 0 then raise exception 'Write a short report first'; end if;
  if p_day is null or p_day > (now() at time zone 'Africa/Nairobi')::date then raise exception 'Choose today or an earlier day'; end if;
  if exists (select 1 from public.fp_shifts where station_id = p_station and status = 'open' and day = p_day) then raise exception 'Close the open shift at this station first'; end if;
  select count(*), coalesce(sum(litres),0), coalesce(sum(sales),0), coalesce(sum(variance),0) into n, l, s, v from public.fp_shifts where station_id = p_station and day = p_day and status = 'closed';
  if n = 0 then raise exception 'No closed shifts at this station on that day'; end if;
  insert into public.fp_reports (station_id, day, shifts, litres, sales, variance, cash_banked, body) values (p_station, p_day, n, l, s, v, p_banked, trim(p_body));
  perform public.fp_log('report', p_station, 'Daily report for ' || p_day);
end $$;

revoke execute on function public.fp_open_shift(smallint,text,smallint[]), public.fp_close_shift(uuid,jsonb,numeric,numeric,numeric,text,smallint[]) from public, anon;
grant execute on function public.fp_open_shift(smallint,text,smallint[]), public.fp_close_shift(uuid,jsonb,numeric,numeric,numeric,text,smallint[]) to authenticated;
