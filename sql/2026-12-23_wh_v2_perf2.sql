-- =============================================
-- 仓库工具 V2 · 第二轮提速（2026-12-23）
-- 只新增函数，不改表、不改旧函数；可以重复运行。
-- 没运行这个文件，页面也能用（会自动用旧方法），只是慢一点。
-- =============================================

-- 1) 登录后一次拿齐：我的账号 + 发货员 + 别名 + SKU分类 + 设置
--    security invoker：照常受 RLS 限制，未启用账号拿不到数据
create or replace function public.wh_boot()
returns jsonb language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'acc',  (select to_jsonb(a) from wh_accounts a where a.user_id = (select auth.uid()) limit 1),
    'emps', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'active', active) order by name) from wh_employees), '[]'::jsonb),
    'als',  coalesce((select jsonb_agg(jsonb_build_object('alias', alias, 'employee_id', employee_id)) from wh_packer_alias), '[]'::jsonb),
    'ovs',  coalesce((select jsonb_agg(jsonb_build_object('sku', sku, 'category', category)) from wh_sku_class), '[]'::jsonb),
    'sets', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'value', value)) from wh_settings), '[]'::jsonb)
  );
$$;

-- 2) 称重数据紧凑版：每个包裹一个数组（不重复字段名），内容和 wh_weight_rows 完全一样
--    顺序：no, pn(与no相同时为null), tr, t, e, pr, aw, tw, q, m, ck, ca, rs, ps, pi, it
create or replace function public.wh_weight_rows_c(p_orders text[])
returns jsonb language sql stable set search_path = public as $$
  with o as (select * from wh_orders where order_no = any(p_orders)),
  sp as (
    select order_no,
           count(*) over (partition by platform_no) as ps,
           row_number() over (partition by platform_no order by ship_time, order_no) as pi
    from wh_orders where platform_no in (select platform_no from o where platform_no is not null)
  ),
  it as (
    select order_no, jsonb_agg(jsonb_build_array(sku, qty, unit_weight) order by id) as it
    from wh_order_items where order_no = any(p_orders) group by order_no
  )
  select coalesce(jsonb_agg(jsonb_build_array(
           o.order_no, nullif(o.platform_no, o.order_no), o.track_no,
           o.ship_time, o.employee_id, o.packer_raw,
           o.actual_weight, o.theory_weight, o.total_qty, o.has_missing_unit,
           o.checked_by, o.checked_at, o.check_reason,
           coalesce(sp.ps, 1), coalesce(sp.pi, 1),
           coalesce(it.it, '[]'::jsonb)
         ) order by o.ship_time desc), '[]'::jsonb)
  from o left join sp on sp.order_no = o.order_no left join it on it.order_no = o.order_no;
$$;

create or replace function public.wh_weight_orders_c(p_from date, p_to date, p_emp uuid default null)
returns jsonb language sql stable set search_path = public as $$
  select wh_weight_rows_c(array(
    select order_no from wh_orders
    where ship_date between p_from and p_to and (p_emp is null or employee_id = p_emp)));
$$;

create or replace function public.wh_find_order_c(p_q text)
returns jsonb language sql stable set search_path = public as $$
  select wh_weight_rows_c(array(
    select order_no from wh_orders
    where order_no in (btrim(p_q), upper(btrim(p_q)))
       or platform_no in (btrim(p_q), upper(btrim(p_q)))
       or track_no in (btrim(p_q), upper(btrim(p_q)))
    limit 50));
$$;

-- 3) 个人页专用：只给统计异常次数需要的几项
--    每个包裹：[发货日, 实称, 理论, 件数, 已核查(1/0), 核查原因, [[sku, 单重], ...]]
create or replace function public.wh_person_weight(p_from date, p_to date, p_emp uuid)
returns jsonb language sql stable set search_path = public as $$
  with o as (
    select order_no, ship_date, actual_weight, theory_weight, total_qty, checked_by, check_reason
    from wh_orders where ship_date between p_from and p_to and employee_id = p_emp
  ),
  it as (
    select i.order_no, jsonb_agg(jsonb_build_array(i.sku, i.unit_weight) order by i.id) as it
    from wh_order_items i where i.order_no in (select order_no from o) group by i.order_no
  )
  select coalesce(jsonb_agg(jsonb_build_array(
           o.ship_date, o.actual_weight, o.theory_weight, o.total_qty,
           case when o.checked_by is null then 0 else 1 end, o.check_reason,
           coalesce(it.it, '[]'::jsonb))), '[]'::jsonb)
  from o left join it on it.order_no = o.order_no;
$$;

do $$ declare f text; begin
  foreach f in array array['wh_boot()','wh_weight_rows_c(text[])','wh_weight_orders_c(date,date,uuid)',
                           'wh_find_order_c(text)','wh_person_weight(date,date,uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
