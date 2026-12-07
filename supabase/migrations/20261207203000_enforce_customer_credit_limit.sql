create or replace function public.create_sale(
  p_lines jsonb, p_customer text default null, p_discount numeric default 0, p_device text default null,
  p_payment text default 'cash', p_customer_id bigint default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_sale bigint; v_line jsonb; v_item public.items%rowtype;
  v_qty numeric; v_amt numeric; v_cost numeric; v_total numeric := 0; v_summary text := ''; v_name text;
  v_credit_limit numeric := 0; v_balance numeric := 0;
  v_cust text := nullif(trim(p_customer), '');
begin
  if coalesce(public.my_role(), '') not in ('owner','staff') then
    raise exception 'You are not allowed to make sales';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'The bill has no items';
  end if;
  if coalesce(p_payment, 'cash') not in ('cash','credit') then
    raise exception 'Invalid payment type';
  end if;
  if p_payment = 'credit' and p_customer_id is null then
    raise exception 'Select a customer for an udhaar (credit) sale';
  end if;
  if p_customer_id is not null then
    if p_payment = 'credit' then
      select name, credit_limit into v_cust, v_credit_limit
        from public.customers where id = p_customer_id and active for update;
    else
      select name into v_cust from public.customers where id = p_customer_id and active;
    end if;
    if not found then raise exception 'Customer not found'; end if;
  end if;

  select full_name into v_name from public.profiles where id = auth.uid();
  insert into public.sales (created_by, seller_name, customer, discount, device, payment, customer_id)
  values (auth.uid(), v_name, v_cust, coalesce(p_discount, 0), p_device, coalesce(p_payment, 'cash'), p_customer_id)
  returning id into v_sale;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_qty := (v_line->>'qty')::numeric;
    v_amt := coalesce((v_line->>'amount')::numeric, 0);
    if v_qty is null or v_qty <= 0 then raise exception 'Invalid quantity'; end if;

    select * into v_item from public.items where id = (v_line->>'item_id')::bigint for update;
    if not found then raise exception 'Item not found'; end if;
    if v_item.stock < v_qty then
      raise exception 'Not enough stock: % (only % % left)', v_item.name, trim_scale(v_item.stock), v_item.unit;
    end if;

    select coalesce(purchase_price, 0) into v_cost from public.item_costs where item_id = v_item.id;

    insert into public.sale_lines (sale_id, item_id, item_name, qty, entered_qty, entered_unit, amount, cost)
    values (v_sale, v_item.id, v_item.name, v_qty,
            (v_line->>'entered_qty')::numeric, v_line->>'entered_unit', v_amt,
            round(coalesce(v_cost, 0) * v_qty, 2));

    update public.items set stock = stock - v_qty where id = v_item.id;

    v_total := v_total + v_amt;
    v_summary := v_summary || case when v_summary = '' then '' else ', ' end
                 || coalesce(v_line->>'entered_qty', trim_scale(v_qty)::text) || ' '
                 || coalesce(v_line->>'entered_unit', v_item.unit) || ' ' || v_item.name;
  end loop;

  update public.sales set total = v_total - coalesce(p_discount, 0), summary = v_summary where id = v_sale;
  if p_payment = 'credit' and v_credit_limit > 0 then
    select
        coalesce((select sum(total) from public.sales where customer_id = p_customer_id and payment = 'credit' and not voided), 0)
      + coalesce((select sum(amount) from public.khata_old where customer_id = p_customer_id), 0)
      - coalesce((select sum(amount) from public.khata_payments where customer_id = p_customer_id), 0)
      - coalesce((select sum(total) from public.sale_returns where customer_id = p_customer_id and payment = 'credit'), 0)
      into v_balance;
    if v_balance > v_credit_limit then
      raise exception 'Credit limit exceeded: limit Rs %, balance after this sale Rs %',
        trim_scale(v_credit_limit)::text, trim_scale(v_balance)::text;
    end if;
  end if;
  return v_sale;
end $$;
