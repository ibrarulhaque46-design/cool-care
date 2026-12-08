create or replace function public.get_editable_credit_sale_lines(p_sale bigint)
returns table (id bigint, item_id bigint, item_name text, qty numeric, entered_qty numeric, entered_unit text, amount numeric)
language plpgsql security definer set search_path = public as $$
begin
  if not public.cashier_can_edit_credit_sales() then
    raise exception 'You are not allowed to edit credit sales';
  end if;
  if not exists (
    select 1
      from public.sales s
     where s.id = p_sale
       and not s.voided
       and s.payment = 'credit'
       and s.customer_id is not null
  ) then
    raise exception 'Credit sale not found or cannot be edited';
  end if;
  return query
    select l.id, l.item_id, l.item_name, l.qty, l.entered_qty, l.entered_unit, l.amount
      from public.sale_lines l
     where l.sale_id = p_sale
     order by l.id;
end $$;
