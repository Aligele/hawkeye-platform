-- Removes the Sidra Thobes shop tables and functions. A backup was taken first.
drop function public.sd_move(text,uuid,smallint,int,smallint,numeric,text);
drop function public.sd_void_sale(uuid);
drop function public.sd_delete_item(uuid);
drop function public.sd_set_qty(uuid,smallint,int);
drop table public.sd_moves, public.sd_stock, public.sd_items, public.sd_branches;
drop function public.sd_block_hidden();
