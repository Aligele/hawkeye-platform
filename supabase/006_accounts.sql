-- 006: accountant reports. Read-only functions for admin and manager. Touches no tables.

-- Litres, sales and estimated fuel cost per station and fuel for closed shifts in a period.
-- Fuel cost uses the weighted average cost of all deliveries recorded with a cost, up to the end of the period.
create function public.fp_fuel_pl(p_from date, p_to date)
returns table (station_id smallint, fuel_id smallint, litres numeric, sales numeric, avg_cost numeric, cogs numeric)
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  return query
  with sold as (
    select s.station_id as sid, t.fuel_id as fid, sum(r.close_meter - r.open_meter) as l, sum((r.close_meter - r.open_meter) * r.price) as v
    from public.fp_readings r join public.fp_shifts s on s.id = r.shift_id and s.status = 'closed'
      join public.fp_pumps p on p.id = r.pump_id join public.fp_tanks t on t.id = p.tank_id
    where s.day between p_from and p_to group by s.station_id, t.fuel_id),
  cost as (
    select t.fuel_id as fid, sum(l.litres * l.cost_per_l) / nullif(sum(l.litres), 0) as c
    from public.fp_tank_log l join public.fp_tanks t on t.id = l.tank_id
    where l.kind = 'delivery' and l.cost_per_l > 0 and l.day <= p_to group by t.fuel_id)
  select sold.sid, sold.fid, round(sold.l, 2), round(sold.v, 2), round(coalesce(cost.c, 0), 2), round(sold.l * coalesce(cost.c, 0), 2)
  from sold left join cost on cost.fid = sold.fid order by sold.sid, sold.fid;
end $$;

-- Fuel bought in a period, by supplier and fuel.
create function public.fp_purchases(p_from date, p_to date)
returns table (supplier text, fuel_id smallint, deliveries bigint, litres numeric, cost numeric, last_day date)
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.fp_level(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  return query
  select coalesce(nullif(trim(l.supplier), ''), 'Not recorded'), t.fuel_id, count(*), sum(l.litres), round(sum(l.litres * coalesce(l.cost_per_l, 0)), 2), max(l.day)
  from public.fp_tank_log l join public.fp_tanks t on t.id = l.tank_id
  where l.kind = 'delivery' and l.day between p_from and p_to
  group by 1, t.fuel_id order by 1, 2;
end $$;
revoke all on function public.fp_fuel_pl(date, date), public.fp_purchases(date, date) from public, anon;
grant execute on function public.fp_fuel_pl(date, date), public.fp_purchases(date, date) to authenticated;
