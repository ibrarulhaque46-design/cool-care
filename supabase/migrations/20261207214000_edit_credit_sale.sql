create or replace function public.edit_credit_sale(p_sale bigint, p_lines jsonb) returns numeric
language plpgsql security definer set search_path = public as $$
declare
  v_sale public.sales%rowtype; v_customer public.customers%rowtype; v_line public.sale_lines%rowtype;
  v_item public.items%rowtype; v_input jsonb; v_qty numeric; v_entered_qty numeric; v_amount numeric;
  v_cost numeric; v_total numeric := 0; v_summary text := ''; v_other_balance numeric := 0;
  v_current_balance numeric := 0; v_new_balance numeric := 0; v_new_total numeric := 0;
  v_first boolean := true;
begin
  if public.my_role() is distinct from 'owner' then
    raise exception 'Only the owner can edit a credit sale';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Sale must include its existing items';
  end if;

  select * into v_sale from public.sales where id = p_sale for update;
  if not found or v_sale.voided or v_sale.payment <> 'credit' or v_sale.customer_id is null then
    raise exception 'Credit sale not found or cannot be edited';
  end if;
  select * into v_customer from public.customers where id = v_sale.customer_id and active for update;
  if not found then raise exception 'Customer not found'; end if;

  if jsonb_array_length(p_lines) <> (select count(*) from public.sale_lines where sale_id = p_sale)
     or jsonb_array_length(p_lines) <> (
       select count(distinct (x->>'line_id')::bigint) from jsonb_array_elements(p_lines) x
     ) then
    raise exception 'All existing sale items must be included exactly once';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_lines) x
    left join public.sale_lines l on l.id = (x->>'line_id')::bigint and l.sale_id = p_sale
    where l.id is null
  ) then
    raise exception 'Sale item not found';
  end if;

  perform l.id from public.sale_lines l where l.sale_id = p_sale order by l.id for update;
  if exists (select 1 from public.return_lines where sale_id = p_sale) then
    raise exception 'A sale with returned items cannot be edited';
  end if;

  perform i.id
    from public.items i
   where i.id in (
     select l.item_id from public.sale_lines l where l.sale_id = p_sale
     union
     select (x->>'item_id')::bigint from jsonb_array_elements(p_lines) x
   )
   order by i.id
   for update;

  update public.items i
     set stock = i.stock + totals.qty
    from (
      select item_id, sum(qty) as qty
        from public.sale_lines
       where sale_id = p_sale
       group by item_id
    ) totals
   where i.id = totals.item_id;

  for v_input in select * from jsonb_array_elements(p_lines) loop
    select * into v_line
      from public.sale_lines
     where id = (v_input->>'line_id')::bigint and sale_id = p_sale;
    if not found or v_line.item_id is null then raise exception 'Sale item is no longer available'; end if;

    v_qty := (v_input->>'qty')::numeric;
    v_entered_qty := (v_input->>'entered_qty')::numeric;
    v_amount := (v_input->>'amount')::numeric;
    if v_qty is null or v_qty <= 0 or v_entered_qty is null or v_entered_qty <= 0
       or v_amount is null or v_amount < 0 or nullif(trim(v_input->>'entered_unit'), '') is null then
      raise exception 'Enter a valid product, quantity, unit, and amount';
    end if;

    select * into v_item
      from public.items
     where id = (v_input->>'item_id')::bigint and active;
    if not found then raise exception 'Selected product is not active'; end if;
    if v_item.stock < v_qty then
      raise exception 'Not enough stock: % (only % % left)', v_item.name, trim_scale(v_item.stock), v_item.unit;
    end if;

    update public.items set stock = stock - v_qty where id = v_item.id;
    select coalesce((select purchase_price from public.item_costs where item_id = v_item.id), 0) into v_cost;
    update public.sale_lines
       set item_id = v_item.id, item_name = v_item.name, qty = v_qty,
           entered_qty = v_entered_qty, entered_unit = trim(v_input->>'entered_unit'),
           amount = v_amount, cost = round(coalesce(v_cost, 0) * v_qty, 2)
     where id = v_line.id;

    v_total := v_total + v_amount;
    v_summary := v_summary || case when v_first then '' else ', ' end
      || trim_scale(v_entered_qty)::text || ' ' || trim(v_input->>'entered_unit') || ' ' || v_item.name;
    v_first := false;
  end loop;

  if v_total < v_sale.discount then raise exception 'Sale amount cannot be less than its discount'; end if;
  v_new_total := v_total - v_sale.discount;

  select
      coalesce((select sum(total) from public.sales where customer_id = v_sale.customer_id and payment = 'credit' and not voided and id <> p_sale), 0)
    + coalesce((select sum(amount) from public.khata_old where customer_id = v_sale.customer_id), 0)
    - coalesce((select sum(amount) from public.khata_payments where customer_id = v_sale.customer_id), 0)
    - coalesce((select sum(total) from public.sale_returns where customer_id = v_sale.customer_id and payment = 'credit'), 0)
    into v_other_balance;
  v_current_balance := v_other_balance + v_sale.total;
  v_new_balance := v_other_balance + v_new_total;
  if v_customer.credit_limit > 0 and v_new_balance > v_customer.credit_limit
     and v_new_balance > v_current_balance then
    raise exception 'Edit would exceed credit limit Rs %', trim_scale(v_customer.credit_limit)::text;
  end if;

  update public.sales set total = v_new_total, summary = v_summary where id = p_sale;
  return v_new_total;
end $$;

revoke execute on function public.edit_credit_sale(bigint, jsonb) from public, anon;
grant execute on function public.edit_credit_sale(bigint, jsonb) to authenticated;
