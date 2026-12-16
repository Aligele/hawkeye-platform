-- 005: wet-stock reconciliation, water readings in dips, EPRA price cap, reorder level and stock forecast.
-- Safe to run once. Touches only fp_* objects.

alter table public.fp_tank_log add column water_l numeric check (water_l is null or water_l >= 0);
alter table public.fp_fuels add column epra_cap numeric not null default 0 check (epra_cap >= 0);
alter table public.fp_fuels add column reorder_days smallint not null default 3 check (reorder_days between 0 and 30);
grant update (price, low_at, epra_cap, reorder_days) on public.fp_fuels to authenticated;

-- Price may not be above the EPRA maximum retail price, when one is set.
create function public.fp_trg_cap() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.epra_cap > 0 and new.price > new.epra_cap then
    raise exception '% price % is above the EPRA maximum % per litre', new.name, new.price, new.epra_cap;
  end if;
  return new;
end $$;
create trigger fp_fuel_cap before update on public.fp_fuels for each row execute function public.fp_trg_cap();

create or replace function public.fp_trg_fuel() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.price is distinct from old.price then perform public.fp_log('price', null, new.name || ': ' || old.price || ' to ' || new.price); end if;
  if new.low_at is distinct from old.low_at then perform public.fp_log('setup', null, new.name || ' low-stock warning: ' || old.low_at || ' to ' || new.low_at || ' L'); end if;
  if new.epra_cap is distinct from old.epra_cap then perform public.fp_log('setup', null, new.name || ' EPRA maximum: ' || old.epra_cap || ' to ' || new.epra_cap); end if;
  if new.reorder_days is distinct from old.reorder_days then perform public.fp_log('setup', null, new.name || ' reorder lead time: ' || old.reorder_days || ' to ' || new.reorder_days || ' days'); end if;
  return new;
end $$;

-- Dip with optional water reading (litres of water found at the bottom of the tank).
drop function public.fp_dip(smallint, numeric);
create function public.fp_dip(p_tank smallint, p_measured numeric, p_water numeric default null) returns void language plpgsql security definer set search_path = '' as $$
declare t public.fp_tanks;
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  select * into t from public.fp_tanks where id = p_tank for update;
  if not found then raise exception 'Tank not found'; end if;
  if exists (select 1 from public.fp_shifts where station_id = t.station_id and status = 'open') then raise exception 'Close the open shift at this station first'; end if;
  if p_measured is null or p_measured < 0 or p_measured > t.capacity then raise exception 'The measured litres must be between 0 and % (tank capacity)', t.capacity; end if;
  if p_water is not null and (p_water < 0 or p_water > p_measured) then raise exception 'Water must be between 0 and the litres measured'; end if;
  if p_measured = t.litres and p_water is null then return; end if;
  update public.fp_tanks set litres = p_measured where id = p_tank;
  insert into public.fp_tank_log (tank_id, kind, litres, after_litres, water_l) values (p_tank, 'dip', p_measured - t.litres, p_measured, p_water);
  perform public.fp_log('dip', t.station_id, t.name || ': system ' || t.litres || ' L, measured ' || p_measured || ' L' || coalesce(', water ' || p_water || ' L', ''));
end $$;
revoke all on function public.fp_dip(smallint, numeric, numeric) from public, anon;
grant execute on function public.fp_dip(smallint, numeric, numeric) to authenticated;

-- Wet-stock reconciliation per tank from a start day until now:
-- opening + delivered - sold + dip corrections = current stock.
create function public.fp_wetstock(p_from date) returns table (
  tank_id smallint, station_id smallint, opening numeric, delivered numeric, sold numeric, dip_adjust numeric, closing numeric, water_l numeric)
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  return query
  select t.id, t.station_id,
    t.litres - coalesce(sum(l.litres) filter (where l.day >= p_from), 0),
    coalesce(sum(l.litres) filter (where l.day >= p_from and l.kind = 'delivery'), 0),
    coalesce(-sum(l.litres) filter (where l.day >= p_from and l.kind = 'sales'), 0),
    coalesce(sum(l.litres) filter (where l.day >= p_from and l.kind = 'dip'), 0),
    t.litres,
    (select d.water_l from public.fp_tank_log d where d.tank_id = t.id and d.kind = 'dip' and d.water_l is not null order by d.at desc limit 1)
  from public.fp_tanks t left join public.fp_tank_log l on l.tank_id = t.id
  group by t.id, t.station_id, t.litres order by t.id;
end $$;

-- Average daily sales over the last 14 days and days of stock left, per tank.
create function public.fp_forecast() returns table (tank_id smallint, avg_daily numeric, days_left numeric)
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager','supervisor') then raise exception 'permission denied' using errcode = '42501'; end if;
  return query
  select t.id, round(coalesce(-sum(l.litres), 0) / 14, 1),
    case when coalesce(-sum(l.litres), 0) > 0 then round(t.litres / (-sum(l.litres) / 14), 1) end
  from public.fp_tanks t left join public.fp_tank_log l on l.tank_id = t.id and l.kind = 'sales' and l.day >= ((now() at time zone 'Africa/Nairobi')::date - 14)
  group by t.id, t.litres order by t.id;
end $$;
revoke all on function public.fp_wetstock(date), public.fp_forecast(), public.fp_trg_cap() from public, anon, authenticated;
grant execute on function public.fp_wetstock(date), public.fp_forecast() to authenticated;
