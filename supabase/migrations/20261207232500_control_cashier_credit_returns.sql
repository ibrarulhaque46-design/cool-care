create or replace function public.returnable_lines(p_customer bigint default null, p_sale bigint default null)
returns table (line_id bigint, sale_id bigint, sold_at timestamptz, payment text, item_id bigint, item_name text,
               qty numeric, returned numeric, entered_qty numeric, entered_unit text, amount numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare r text := coalesce(public.my_role(), '');
begin
  if r not in ('owner','staff') then raise exception 'Not allowed'; end if;
  if p_customer is null and p_sale is null then raise exception 'Choose a customer or a bill'; end if;
  if r = 'staff' and not public.cashier_can_edit_credit_sales()
     and (p_customer is not null or exists (select 1 from public.sales where id = p_sale and payment = 'credit')) then
    raise exception 'The owner has disabled credit-sale returns';
  end if;
  if r = 'staff' and p_customer is null and not exists (select 1 from public.sales where id = p_sale and created_by = auth.uid()) then
    raise exception 'You can only open your own bills';
  end if;
  return query
    select l.id, s.id, s.created_at, s.payment, l.item_id, l.item_name, l.qty,
           coalesce((select sum(rl.qty) from public.return_lines rl where rl.sale_line_id = l.id), 0)::numeric,
           l.entered_qty, l.entered_unit,
           round(l.amount * case when s.total + s.discount > 0 then greatest(s.total, 0) / (s.total + s.discount) else 1 end, 2)
    from public.sale_lines l join public.sales s on s.id = l.sale_id
    where not s.voided
      and (p_customer is null or s.customer_id = p_customer)
      and (p_sale is null or s.id = p_sale)
      and (r = 'owner' or s.payment = 'credit' or s.created_by = auth.uid())
    order by s.created_at desc, l.id;
end $$;

create or replace function public.create_return(p_lines jsonb, p_note text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  r text := coalesce(public.my_role(), ''); v_ret bigint; x jsonb; l record;
  v_qty numeric; v_done numeric; v_amt numeric; v_total numeric := 0; v_sum text := '';
  v_cust bigint; v_pay text; v_first boolean := true; v_name text;
begin
  if r not in ('owner','staff') then raise exception 'Not allowed'; end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then raise exception 'Nothing to return'; end if;
  select full_name into v_name from public.profiles where id = auth.uid();
  insert into public.sale_returns (seller_name, note) values (v_name, nullif(trim(p_note), '')) returning id into v_ret;

  for x in select * from jsonb_array_elements(p_lines) loop
    v_qty := (x->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'Invalid quantity'; end if;
    select sl.id, sl.sale_id, sl.item_id, sl.item_name, sl.qty, sl.cost,
           round(sl.amount * case when s.total + s.discount > 0 then greatest(s.total, 0) / (s.total + s.discount) else 1 end, 2) as amount,
           s.customer_id as cust, s.payment as pay, s.voided as voided, s.created_by as by_user
      into l
      from public.sale_lines sl join public.sales s on s.id = sl.sale_id
      where sl.id = (x->>'line_id')::bigint
      for update of sl;
    if not found or l.voided then raise exception 'Sale item not found'; end if;
    if r = 'staff' and l.pay = 'credit' and not public.cashier_can_edit_credit_sales() then
      raise exception 'The owner has disabled credit-sale returns';
    end if;
    if r = 'staff' and l.pay <> 'credit' and l.by_user is distinct from auth.uid() then raise exception 'You can only return cash sales you made'; end if;
    if v_first then v_cust := l.cust; v_pay := l.pay; v_first := false;
    elsif v_cust is distinct from l.cust or v_pay <> l.pay then
      raise exception 'Return items of one customer and one payment type at a time';
    end if;
    select coalesce(sum(qty), 0) into v_done from public.return_lines where sale_line_id = l.id;
    if v_qty > l.qty - v_done + 0.0005 then
      raise exception 'Cannot return more than sold: % (only % left)', l.item_name, trim_scale(l.qty - v_done);
    end if;
    v_amt := round(l.amount * v_qty / l.qty, 2);
    insert into public.return_lines (return_id, sale_line_id, sale_id, item_id, item_name, qty, amount, cost)
    values (v_ret, l.id, l.sale_id, l.item_id, l.item_name, v_qty, v_amt, round(l.cost * v_qty / l.qty, 2));
    update public.items set stock = stock + v_qty where id = l.item_id;
    v_total := v_total + v_amt;
    v_sum := v_sum || case when v_sum = '' then '' else ', ' end || trim_scale(v_qty)::text || ' ' || l.item_name;
  end loop;

  update public.sale_returns set customer_id = v_cust, payment = v_pay, total = v_total, summary = v_sum where id = v_ret;
  return v_ret;
end $$;
