-- =====================================================================
-- 提速：称重校验 / 产量 / 个人页（可重复运行）
-- 在 Supabase → SQL Editor 运行一次
--
-- 1. 权限规则：以前每读一行都检查一次"是否有权限"（6 万行 = 6 万次），
--    改成每次查询只检查一次。所有页面都变快，权限范围不变。
-- 2. 单重校准建议：改成只扫一遍数据（结果和以前完全一样）。
-- 3. 称重数据：拆单序号、SKU 明细改成整批计算，不再逐行查询。
-- 4. 新增：按单号查（平台单号 / 快递单号，不限日期）。
-- =====================================================================

-- ---------- 1. 权限规则：每次查询只检查一次 ----------
drop policy if exists wh_employees_rw on public.wh_employees;
create policy wh_employees_rw on public.wh_employees for all to authenticated
  using ((select wh_is_member())) with check ((select wh_is_member()));
drop policy if exists wh_product_lines_r on public.wh_product_lines;
create policy wh_product_lines_r on public.wh_product_lines for select to authenticated using ((select wh_is_member()));
drop policy if exists wh_skus_r on public.wh_skus;
create policy wh_skus_r on public.wh_skus for select to authenticated using ((select wh_is_member()));
drop policy if exists wh_records_r on public.wh_records;
create policy wh_records_r on public.wh_records for select to authenticated using ((select wh_is_member()));

drop policy if exists wh_accounts_r on public.wh_accounts;
create policy wh_accounts_r on public.wh_accounts for select to authenticated
  using (user_id = (select auth.uid()) or (select wh_is_admin()));
drop policy if exists wh_settings_r on public.wh_settings;
create policy wh_settings_r on public.wh_settings for select to authenticated using ((select wh_is_member()));
drop policy if exists wh_settings_w on public.wh_settings;
create policy wh_settings_w on public.wh_settings for all to authenticated
  using ((select wh_is_admin())) with check ((select wh_is_admin()));
drop policy if exists wh_packer_alias_rw on public.wh_packer_alias;
create policy wh_packer_alias_rw on public.wh_packer_alias for all to authenticated
  using ((select wh_is_member())) with check ((select wh_is_member()));
drop policy if exists wh_sku_class_rw on public.wh_sku_class;
create policy wh_sku_class_rw on public.wh_sku_class for all to authenticated
  using ((select wh_is_member())) with check ((select wh_is_member()));
drop policy if exists wh_orders_rw on public.wh_orders;
create policy wh_orders_rw on public.wh_orders for all to authenticated
  using ((select wh_is_member())) with check ((select wh_is_member()));
drop policy if exists wh_order_items_rw on public.wh_order_items;
create policy wh_order_items_rw on public.wh_order_items for all to authenticated
  using ((select wh_is_member())) with check ((select wh_is_member()));
drop policy if exists wh_check_log_r on public.wh_check_log;
create policy wh_check_log_r on public.wh_check_log for select to authenticated using ((select wh_is_member()));

-- ---------- 2. 单重校准建议：一次扫描 ----------
create or replace function public.wh_sku_calibration(p_from date, p_to date)
returns jsonb language sql stable set search_path = public as $$
  with s as (   -- 单 SKU 包裹
    select max(i.sku) as raw_sku, max(i.unit_weight) as uw, sum(i.qty) as qty, o.actual_weight, o.total_qty
    from wh_orders o join wh_order_items i on i.order_no = o.order_no
    where o.ship_date between p_from and p_to and o.actual_weight > 0
    group by o.order_no, o.actual_weight, o.total_qty
    having count(*) = 1
  ),
  g as (
    select upper(raw_sku) as sku,
           mode() within group (order by raw_sku) as raw_sku,          -- 马帮里最常见的写法
           max(uw) as cur, count(*) as n,
           round(percentile_cont(0.5) within group (order by actual_weight::numeric / nullif(qty,0)))::int as med
    from s where qty > 0 and not (uw <= 1 and actual_weight = total_qty)   -- 排除秤未捕获
    group by upper(raw_sku) having count(*) >= 3
  )
  select coalesce(jsonb_agg(jsonb_build_object('sku', raw_sku, 'cur', cur, 'n', n, 'med', med)
                  order by abs(med - cur) desc), '[]'::jsonb)
  from g where cur <= 1 or abs(med - cur) > greatest(cur * 0.10, 50);
$$;

-- ---------- 3. 称重数据：整批算拆单序号和 SKU 明细 ----------
-- 内部共用：给一批包裹组装成称重页用的格式
create or replace function public.wh_weight_rows(p_orders text[])
returns jsonb language sql stable set search_path = public as $$
  with o as (select * from wh_orders where order_no = any(p_orders)),
  sp as (   -- 拆单：同一平台单号的全部包裹（不限日期）
    select order_no,
           count(*) over (partition by platform_no) as ps,
           row_number() over (partition by platform_no order by ship_time, order_no) as pi
    from wh_orders where platform_no in (select platform_no from o where platform_no is not null)
  ),
  it as (
    select order_no, jsonb_agg(jsonb_build_array(sku, qty, unit_weight) order by id) as it
    from wh_order_items where order_no = any(p_orders) group by order_no
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'no', o.order_no, 'pn', coalesce(o.platform_no, o.order_no), 'tr', o.track_no,
           't', o.ship_time, 'e', o.employee_id, 'pr', o.packer_raw,
           'aw', o.actual_weight, 'tw', o.theory_weight, 'q', o.total_qty, 'm', o.has_missing_unit,
           'ck', o.checked_by, 'ca', o.checked_at, 'rs', o.check_reason,
           'ps', coalesce(sp.ps, 1), 'pi', coalesce(sp.pi, 1),
           'it', coalesce(it.it, '[]'::jsonb)
         ) order by o.ship_time desc), '[]'::jsonb)
  from o left join sp on sp.order_no = o.order_no left join it on it.order_no = o.order_no;
$$;

create or replace function public.wh_weight_orders(p_from date, p_to date, p_emp uuid default null)
returns jsonb language sql stable set search_path = public as $$
  select wh_weight_rows(array(
    select order_no from wh_orders
    where ship_date between p_from and p_to and (p_emp is null or employee_id = p_emp)));
$$;

-- ---------- 4. 按单号查（平台单号或快递单号，不限日期，最多 50 个包裹） ----------
create index if not exists wh_orders_track_idx on public.wh_orders(track_no);
create or replace function public.wh_find_order(p_q text)
returns jsonb language sql stable set search_path = public as $$
  select wh_weight_rows(array(
    select order_no from wh_orders
    where order_no in (btrim(p_q), upper(btrim(p_q)))
       or platform_no in (btrim(p_q), upper(btrim(p_q)))
       or track_no in (btrim(p_q), upper(btrim(p_q)))      -- 都能用索引，不扫整表
    limit 50));
$$;

do $$
declare f text;
begin
  foreach f in array array['wh_sku_calibration(date,date)','wh_weight_rows(text[])',
                           'wh_weight_orders(date,date,uuid)','wh_find_order(text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
