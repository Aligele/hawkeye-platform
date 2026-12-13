-- Admin only: delete or hide an item, and correct a branch quantity.
alter table public.sd_items add column active boolean not null default true;
alter table public.sd_items drop constraint sd_items_name_size_colour_key;
create unique index sd_items_live_key on public.sd_items (name, size, colour) where active;
drop policy sd_edit on public.sd_items;
alter table public.sd_moves drop constraint sd_moves_kind_check, drop constraint sd_moves_qty_check;
alter table public.sd_moves add constraint sd_moves_kind_check check (kind in ('receive','sale','transfer','adjust')),
  add constraint sd_moves_qty_check check (qty > 0 or (kind = 'adjust' and qty <> 0));

-- Stops new stock movements on a deleted item.
create function public.sd_block_hidden() returns trigger language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from public.sd_items where id = new.item_id and active) then raise exception 'This item was deleted'; end if;
  return new;
end $$;
create trigger sd_block_hidden before insert on public.sd_moves for each row execute function public.sd_block_hidden();

create function public.sd_delete_item(p_item uuid) returns text language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  perform 1 from public.sd_items where id = p_item for update;
  if not found then raise exception 'Item not found'; end if;
  delete from public.sd_stock where item_id = p_item;
  if exists (select 1 from public.sd_moves where item_id = p_item and kind = 'sale') then
    update public.sd_items set active = false where id = p_item;
    return 'hidden';
  end if;
  delete from public.sd_moves where item_id = p_item;
  delete from public.sd_items where id = p_item;
  return 'deleted';
end $$;

create function public.sd_set_qty(p_item uuid, p_branch smallint, p_qty int) returns void language plpgsql security definer set search_path = '' as $$
declare old int;
begin
  if coalesce(public.hk_my_role(),'') <> 'admin' then raise exception 'permission denied' using errcode = '42501'; end if;
  if p_qty is null or p_qty < 0 then raise exception 'Quantity cannot be below zero'; end if;
  insert into public.sd_stock values (p_item, p_branch, 0) on conflict do nothing;
  select qty into old from public.sd_stock where item_id = p_item and branch_id = p_branch for update;
  if old = p_qty then return; end if;
  update public.sd_stock set qty = p_qty where item_id = p_item and branch_id = p_branch;
  insert into public.sd_moves(kind,item_id,branch_id,qty) values ('adjust', p_item, p_branch, p_qty - old);
end $$;
revoke execute on function public.sd_delete_item(uuid), public.sd_set_qty(uuid,smallint,int) from public, anon;
grant execute on function public.sd_delete_item(uuid), public.sd_set_qty(uuid,smallint,int) to authenticated;
