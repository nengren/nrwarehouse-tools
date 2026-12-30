-- =============================================
-- 仓库工具 V2 · 任务 Tasks（2026-12-30）
-- 管理员派任务 → 账号「收到」→「完成」，可回复。可以重复运行。
-- 表只能通过下面的函数读写（RLS 开着、没有直接访问的策略）。
-- =============================================

create table if not exists public.wh_tasks (
  id          bigserial primary key,
  title       text not null,
  body        text not null default '',
  urgent      boolean not null default false,
  due_at      timestamptz,
  created_by  uuid not null references auth.users(id),
  created_at  timestamptz not null default now(),
  archived_at timestamptz
);

create table if not exists public.wh_task_assignees (
  task_id   bigint not null references public.wh_tasks(id) on delete cascade,
  user_id   uuid   not null references auth.users(id) on delete cascade,
  ack_at    timestamptz,
  done_at   timestamptz,
  done_note text,
  primary key (task_id, user_id)
);
create index if not exists wh_task_assignees_user_idx on public.wh_task_assignees(user_id) where done_at is null;

create table if not exists public.wh_task_replies (
  id         bigserial primary key,
  task_id    bigint not null references public.wh_tasks(id) on delete cascade,
  user_id    uuid   not null references auth.users(id),
  body       text   not null,
  created_at timestamptz not null default now()
);
create index if not exists wh_task_replies_task_idx on public.wh_task_replies(task_id, created_at);

-- 每个人看到某个任务回复的位置（用来显示红点）
create table if not exists public.wh_task_reads (
  task_id bigint not null references public.wh_tasks(id) on delete cascade,
  user_id uuid   not null references auth.users(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (task_id, user_id)
);

alter table public.wh_tasks          enable row level security;
alter table public.wh_task_assignees enable row level security;
alter table public.wh_task_replies   enable row level security;
alter table public.wh_task_reads     enable row level security;
revoke all on public.wh_tasks, public.wh_task_assignees, public.wh_task_replies, public.wh_task_reads from anon, authenticated;

-- 一个任务的完整内容（给列表和详情用）
create or replace function public.wh_task_json(p_id bigint, p_me uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', t.id, 'title', t.title, 'body', t.body, 'urgent', t.urgent, 'due', t.due_at,
    'at', t.created_at, 'by', (select username from wh_accounts where user_id = t.created_by),
    'archived', t.archived_at,
    'people', coalesce((select jsonb_agg(jsonb_build_object(
        'uid', a.user_id, 'name', ac.username, 'ack', a.ack_at, 'done', a.done_at, 'note', a.done_note)
        order by ac.username)
      from wh_task_assignees a join wh_accounts ac on ac.user_id = a.user_id where a.task_id = t.id), '[]'::jsonb),
    'replies', coalesce((select jsonb_agg(jsonb_build_object(
        'name', ac.username, 'body', r.body, 'at', r.created_at, 'mine', r.user_id = p_me) order by r.created_at)
      from wh_task_replies r join wh_accounts ac on ac.user_id = r.user_id where r.task_id = t.id), '[]'::jsonb),
    'unread', exists(select 1 from wh_task_replies r where r.task_id = t.id and r.user_id <> p_me
      and r.created_at > coalesce((select read_at from wh_task_reads x where x.task_id = t.id and x.user_id = p_me), '-infinity'))
  ) from wh_tasks t where t.id = p_id;
$$;
revoke all on function public.wh_task_json(bigint, uuid) from public, anon, authenticated;

-- 派任务（管理员）。p_users 为空 = 除自己以外所有启用的账号
create or replace function public.wh_task_create(p_title text, p_body text, p_urgent boolean, p_due timestamptz, p_users uuid[])
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  if not wh_is_admin() then raise exception '只有管理员能派任务 Admin only'; end if;
  if coalesce(btrim(p_title), '') = '' then raise exception '请填写任务 Task is empty'; end if;
  insert into wh_tasks(title, body, urgent, due_at, created_by)
  values (btrim(p_title), coalesce(btrim(p_body), ''), coalesce(p_urgent, false), p_due, auth.uid()) returning id into v_id;
  insert into wh_task_assignees(task_id, user_id)
  select v_id, user_id from wh_accounts
  where active and (case when p_users is null or cardinality(p_users) = 0 then user_id <> auth.uid() else user_id = any(p_users) end);
  if not found then raise exception '请选择接收人 Pick who gets this task'; end if;
  return v_id;
end $$;

-- 我的任务（每 30 秒检查一次用）：没完成的 + 最近 7 天完成的
create or replace function public.wh_task_mine()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(wh_task_json(t.id, auth.uid())
           || jsonb_build_object('my_ack', a.ack_at, 'my_done', a.done_at, 'my_note', a.done_note)
           order by (a.done_at is not null), t.urgent desc, t.created_at desc), '[]'::jsonb)
  from wh_task_assignees a join wh_tasks t on t.id = a.task_id
  where wh_is_member() and a.user_id = auth.uid() and t.archived_at is null
    and (a.done_at is null or a.done_at > now() - interval '7 days');
$$;

-- 管理员看全部：未归档的；p_archived = true 时看最近 30 天归档的
create or replace function public.wh_task_admin_list(p_archived boolean default false)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(wh_task_json(t.id, auth.uid()) order by t.created_at desc), '[]'::jsonb)
  from wh_tasks t
  where wh_is_admin() and case when p_archived then t.archived_at > now() - interval '30 days' else t.archived_at is null end;
$$;

-- 收到 / 完成 / 撤销完成
create or replace function public.wh_task_ack(p_ids bigint[])
returns void language sql security definer set search_path = public as $$
  update wh_task_assignees set ack_at = coalesce(ack_at, now())
  where task_id = any(p_ids) and user_id = auth.uid() and wh_is_member();
$$;

create or replace function public.wh_task_done(p_id bigint, p_done boolean, p_note text default null)
returns void language sql security definer set search_path = public as $$
  update wh_task_assignees
  set done_at = case when p_done then now() end,
      done_note = case when p_done then nullif(btrim(coalesce(p_note, '')), '') end,
      ack_at = coalesce(ack_at, now())
  where task_id = p_id and user_id = auth.uid() and wh_is_member();
$$;

-- 回复（接收人或管理员）
create or replace function public.wh_task_reply(p_id bigint, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(btrim(p_body), '') = '' then return; end if;
  if not (wh_is_admin() or exists(select 1 from wh_task_assignees where task_id = p_id and user_id = auth.uid() and wh_is_member()))
    then raise exception '没有权限 not allowed'; end if;
  insert into wh_task_replies(task_id, user_id, body) values (p_id, auth.uid(), btrim(p_body));
  -- 回复了就说明看到了：接收人回复时自动算「收到」
  update wh_task_assignees set ack_at = coalesce(ack_at, now()) where task_id = p_id and user_id = auth.uid();
  insert into wh_task_reads(task_id, user_id, read_at) values (p_id, auth.uid(), now())
  on conflict (task_id, user_id) do update set read_at = now();
end $$;

-- 标记回复已读（打开任务时）
create or replace function public.wh_task_read(p_id bigint)
returns void language sql security definer set search_path = public as $$
  insert into wh_task_reads(task_id, user_id, read_at)
  select p_id, auth.uid(), now()
  where wh_is_admin() or exists(select 1 from wh_task_assignees where task_id = p_id and user_id = auth.uid() and wh_is_member())
  on conflict (task_id, user_id) do update set read_at = now();
$$;

-- 归档 / 取消归档（管理员）
create or replace function public.wh_task_archive(p_id bigint, p_archive boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not wh_is_admin() then raise exception '只有管理员 Admin only'; end if;
  update wh_tasks set archived_at = case when p_archive then now() end where id = p_id;
end $$;

do $$ declare f text; begin
  foreach f in array array['wh_task_create(text,text,boolean,timestamptz,uuid[])','wh_task_mine()','wh_task_admin_list(boolean)',
    'wh_task_ack(bigint[])','wh_task_done(bigint,boolean,text)','wh_task_reply(bigint,text)','wh_task_read(bigint)',
    'wh_task_archive(bigint,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
