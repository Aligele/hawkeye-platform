-- Sidra Thobes: branches, stock, sales and transfers. Roles come from hk_my_role().
create table public.sd_branches (id smallint generated always as identity primary key, name text not null unique);
insert into public.sd_branches(name) values ('BBS Mall (Main)'),('12th Street'),('Jam Street');
create table public.sd_items (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 80),
  size text not null default '', colour text not null default '',
  price numeric not null check (price >= 0), low_at int not null default 5,
  unique (name, size, colour));
create table public.sd_stock (
  item_id uuid not null references public.sd_items, branch_id smallint not null references public.sd_branches,
  qty int not null default 0 check (qty >= 0), primary key (item_id, branch_id));
create table public.sd_moves (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('receive','sale','transfer')),
  item_id uuid not null references public.sd_items,
  branch_id smallint not null references public.sd_branches,
  to_branch_id smallint references public.sd_branches,
  qty int not null check (qty > 0), amount numeric not null default 0 check (amount >= 0),
  method text, by_user uuid not null default auth.uid(), at timestamptz not null default now());

alter table public.sd_branches enable row level security;
alter table public.sd_items enable row level security;
alter table public.sd_stock enable row level security;
alter table public.sd_moves enable row level security;
create policy sd_read on public.sd_branches for select using (public.hk_my_role() is not null);
create policy sd_read on public.sd_items for select using (public.hk_my_role() is not null);
create policy sd_add on public.sd_items for insert with check (public.hk_my_role() in ('admin','manager'));
create policy sd_edit on public.sd_items for update using (public.hk_my_role() in ('admin','manager')) with check (public.hk_my_role() in ('admin','manager'));
create policy sd_read on public.sd_stock for select using (public.hk_my_role() is not null);
create policy sd_read on public.sd_moves for select using (public.hk_my_role() is not null);

-- Stock only changes through these two functions, so it cannot drift from the log.
create function public.sd_move(p_kind text, p_item uuid, p_from smallint, p_qty int, p_to smallint default null, p_amount numeric default null, p_method text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare r text := public.hk_my_role();
begin
  if r is null or (p_kind = 'receive' and r not in ('admin','manager')) then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be more than zero'; end if;
  if p_kind = 'receive' then
    insert into public.sd_stock values (p_item, p_from, p_qty)
      on conflict (item_id, branch_id) do update set qty = public.sd_stock.qty + excluded.qty;
  elsif p_kind in ('sale','transfer') then
    if p_kind = 'transfer' and (p_to is null or p_to = p_from) then raise exception 'Choose a different branch'; end if;
    update public.sd_stock set qty = qty - p_qty where item_id = p_item and branch_id = p_from and qty >= p_qty;
    if not found then raise exception 'Not enough stock in that branch'; end if;
    if p_kind = 'transfer' then
      insert into public.sd_stock values (p_item, p_to, p_qty)
        on conflict (item_id, branch_id) do update set qty = public.sd_stock.qty + excluded.qty;
    end if;
  else raise exception 'Unknown action';
  end if;
  insert into public.sd_moves(kind,item_id,branch_id,to_branch_id,qty,amount,method)
  values (p_kind, p_item, p_from, case when p_kind = 'transfer' then p_to end, p_qty,
    case when p_kind = 'sale' then coalesce(p_amount, p_qty * (select price from public.sd_items where id = p_item)) else 0 end,
    case when p_kind = 'sale' then p_method end);
end $$;
create function public.sd_void_sale(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare m public.sd_moves;
begin
  if coalesce(public.hk_my_role(),'') not in ('admin','manager') then raise exception 'permission denied' using errcode = '42501'; end if;
  delete from public.sd_moves where id = p_id and kind = 'sale' returning * into m;
  if not found then raise exception 'Sale not found'; end if;
  update public.sd_stock set qty = qty + m.qty where item_id = m.item_id and branch_id = m.branch_id;
end $$;
revoke execute on function public.sd_move(text,uuid,smallint,int,smallint,numeric,text), public.sd_void_sale(uuid) from public, anon;
grant execute on function public.sd_move(text,uuid,smallint,int,smallint,numeric,text), public.sd_void_sale(uuid) to authenticated;
