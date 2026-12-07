-- =====================================================================
-- Нушики — схема бази даних для Supabase
-- Запуск: Supabase Dashboard → SQL Editor → New query → вставити все → Run
-- Скрипт можна запускати повторно (він ідемпотентний).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Таблиці ----------
create table if not exists public.families (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  join_code    text not null unique default upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6)),
  rate_points  int  not null default 10 check (rate_points > 0),
  rate_uah     numeric(10,2) not null default 10 check (rate_uah >= 0),
  created_at   timestamptz not null default now()
);

create table if not exists public.profiles (
  id           uuid primary key references auth.users on delete cascade,
  family_id    uuid not null references public.families on delete cascade,
  role         text not null check (role in ('parent', 'child')),
  display_name text not null,
  emoji        text not null default '🙂',
  created_at   timestamptz not null default now()
);

create table if not exists public.tasks (
  id             uuid primary key default gen_random_uuid(),
  family_id      uuid not null references public.families on delete cascade,
  child_id       uuid references public.profiles on delete cascade,  -- null = для всіх дітей
  title          text not null check (length(title) between 1 and 120),
  emoji          text not null default '⭐',
  points         int  not null check (points between 1 and 1000),
  days           int[] not null default '{1,2,3,4,5,6,0}',            -- 0 = неділя (як у JS)
  requires_photo boolean not null default false,
  active         boolean not null default true,
  created_at     timestamptz not null default now()
);

-- Вимоги до задачі (чекліст) і фото-приклад від батьків
alter table public.tasks add column if not exists requirements text[] not null default '{}';
alter table public.tasks add column if not exists example_photo_path text;
alter table public.tasks add column if not exists once_per_week boolean not null default false;  -- раз на тиждень у будь-який із днів
alter table public.tasks add column if not exists one_time boolean not null default false;  -- разова: зникає після зарахування
alter table public.tasks drop constraint if exists tasks_requirements_check;
alter table public.tasks add constraint tasks_requirements_check check (coalesce(array_length(requirements, 1), 0) <= 20);

create table if not exists public.completions (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families on delete cascade,
  task_id     uuid not null references public.tasks on delete cascade,
  child_id    uuid not null references public.profiles on delete cascade,
  for_date    date not null,
  photo_path  text,
  note        text,
  status      text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  points      int  not null,
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by uuid references public.profiles on delete set null,
  unique (task_id, child_id, for_date)
);

create table if not exists public.ledger (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families on delete cascade,
  child_id    uuid not null references public.profiles on delete cascade,
  amount      int  not null check (amount <> 0),
  kind        text not null check (kind in ('task', 'bonus', 'penalty', 'exchange')),
  reason      text,
  ref_id      uuid,
  created_by  uuid references public.profiles on delete set null,
  created_at  timestamptz not null default now()
);

create table if not exists public.exchanges (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families on delete cascade,
  child_id    uuid not null references public.profiles on delete cascade,
  points      int  not null check (points > 0),
  uah         numeric(10,2) not null,
  status      text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by uuid references public.profiles on delete set null
);

create table if not exists public.push_subscriptions (
  endpoint    text primary key,
  user_id     uuid not null references auth.users on delete cascade,
  p256dh      text not null,
  auth        text not null,
  created_at  timestamptz not null default now()
);

create index if not exists ledger_child_idx       on public.ledger (child_id);
create index if not exists completions_family_idx on public.completions (family_id, status);
create index if not exists exchanges_family_idx   on public.exchanges (family_id, status);
create index if not exists push_user_idx          on public.push_subscriptions (user_id);

-- ---------- Допоміжні функції ----------
create or replace function public.my_family() returns uuid
language sql stable security definer set search_path = public as $$
  select family_id from profiles where id = auth.uid()
$$;

create or replace function public.is_parent() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'parent')
$$;

create or replace function public.require_parent() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare v profiles;
begin
  select * into v from profiles where id = auth.uid();
  if v.id is null or v.role <> 'parent' then raise exception 'Тільки для батьків'; end if;
  return v;
end $$;

create or replace function public.require_child() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare v profiles;
begin
  select * into v from profiles where id = auth.uid();
  if v.id is null or v.role <> 'child' then raise exception 'Тільки для дитини'; end if;
  return v;
end $$;

create or replace function public.child_balance(p_child uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0)::int from ledger where child_id = p_child
$$;

-- ---------- Дії (RPC) ----------
create or replace function public.create_family(p_family_name text, p_display_name text, p_emoji text default '🙂')
returns uuid language plpgsql security definer set search_path = public as $$
declare v_family uuid;
begin
  if auth.uid() is null then raise exception 'Потрібно увійти'; end if;
  if exists (select 1 from profiles where id = auth.uid()) then raise exception 'Ви вже є в сім’ї'; end if;
  if coalesce(trim(p_display_name), '') = '' then raise exception 'Вкажіть ім’я'; end if;
  insert into families (name) values (coalesce(nullif(trim(p_family_name), ''), 'Наша сім’я')) returning id into v_family;
  insert into profiles (id, family_id, role, display_name, emoji)
    values (auth.uid(), v_family, 'parent', trim(p_display_name), coalesce(nullif(p_emoji, ''), '🙂'));
  return v_family;
end $$;

create or replace function public.join_family(p_code text, p_display_name text, p_role text, p_emoji text default '🙂')
returns uuid language plpgsql security definer set search_path = public as $$
declare v_family uuid;
begin
  if auth.uid() is null then raise exception 'Потрібно увійти'; end if;
  if p_role not in ('parent', 'child') then raise exception 'Невірна роль'; end if;
  if exists (select 1 from profiles where id = auth.uid()) then raise exception 'Ви вже є в сім’ї'; end if;
  if coalesce(trim(p_display_name), '') = '' then raise exception 'Вкажіть ім’я'; end if;
  select id into v_family from families where join_code = upper(trim(p_code));
  if v_family is null then raise exception 'Код сім’ї не знайдено'; end if;
  insert into profiles (id, family_id, role, display_name, emoji)
    values (auth.uid(), v_family, p_role, trim(p_display_name), coalesce(nullif(p_emoji, ''), '🙂'));
  return v_family;
end $$;

create or replace function public.regenerate_join_code() returns text
language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_parent(); v text;
begin
  v := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));
  update families set join_code = v where id = v_me.family_id;
  return v;
end $$;

create or replace function public.submit_completion(p_task uuid, p_date date, p_photo text, p_note text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_child(); v_task tasks; v_old completions; v_id uuid;
begin
  select * into v_task from tasks where id = p_task and family_id = v_me.family_id and active;
  if v_task.id is null then raise exception 'Задачу не знайдено'; end if;
  if v_task.child_id is not null and v_task.child_id <> v_me.id then raise exception 'Це не твоя задача'; end if;
  if v_task.requires_photo and coalesce(p_photo, '') = '' then raise exception 'Потрібне фото'; end if;
  if p_photo is not null and split_part(p_photo, '/', 1) <> v_me.family_id::text then raise exception 'Невірний шлях фото'; end if;
  if p_date < current_date - 2 or p_date > current_date + 1 then raise exception 'Невірна дата'; end if;
  if v_task.one_time and exists (
       select 1 from completions c where c.task_id = p_task and c.child_id = v_me.id and c.for_date <> p_date
          and c.status in ('pending', 'approved')) then
    raise exception 'Цю задачу вже надіслано';
  end if;
  if v_task.once_per_week and exists (
       select 1 from completions c
        where c.task_id = p_task and c.child_id = v_me.id and c.for_date <> p_date
          and c.status in ('pending', 'approved')
          and c.for_date between date_trunc('week', p_date)::date and date_trunc('week', p_date)::date + 6) then
    raise exception 'Цю задачу вже зроблено цього тижня';
  end if;
  select * into v_old from completions where task_id = p_task and child_id = v_me.id and for_date = p_date for update;
  if v_old.id is not null then
    if v_old.status <> 'rejected' then raise exception 'Вже надіслано'; end if;
    update completions set status = 'pending', photo_path = p_photo, note = p_note, points = v_task.points,
           created_at = now(), reviewed_at = null, reviewed_by = null
     where id = v_old.id;
    return v_old.id;
  end if;
  insert into completions (family_id, task_id, child_id, for_date, photo_path, note, points)
    values (v_me.family_id, p_task, v_me.id, p_date, p_photo, p_note, v_task.points)
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.review_completion(p_id uuid, p_approve boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_parent(); v_c completions; v_task tasks;
begin
  select * into v_c from completions where id = p_id and family_id = v_me.family_id for update;
  if v_c.id is null then raise exception 'Не знайдено'; end if;
  if v_c.status <> 'pending' then raise exception 'Вже перевірено'; end if;
  update completions set status = case when p_approve then 'approved' else 'rejected' end,
         reviewed_at = now(), reviewed_by = v_me.id
   where id = p_id;
  if p_approve then
    select * into v_task from tasks where id = v_c.task_id;
    insert into ledger (family_id, child_id, amount, kind, reason, ref_id, created_by)
      values (v_me.family_id, v_c.child_id, v_c.points, 'task', v_task.title, p_id, v_me.id);
    if v_task.one_time then update tasks set active = false where id = v_task.id; end if;  -- разова зникає
  end if;
end $$;

create or replace function public.adjust_points(p_child uuid, p_amount int, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_parent(); v_id uuid;
begin
  if coalesce(p_amount, 0) = 0 then raise exception 'Кількість не може бути 0'; end if;
  if not exists (select 1 from profiles where id = p_child and family_id = v_me.family_id and role = 'child') then
    raise exception 'Дитину не знайдено';
  end if;
  insert into ledger (family_id, child_id, amount, kind, reason, created_by)
    values (v_me.family_id, p_child, p_amount, case when p_amount > 0 then 'bonus' else 'penalty' end,
            nullif(trim(p_reason), ''), v_me.id)
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.request_exchange(p_points int)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_child(); v_f families; v_avail int; v_id uuid;
begin
  if coalesce(p_points, 0) <= 0 then raise exception 'Вкажи кількість'; end if;
  select * into v_f from families where id = v_me.family_id;
  v_avail := public.child_balance(v_me.id)
           - coalesce((select sum(points) from exchanges where child_id = v_me.id and status = 'pending'), 0);
  if p_points > v_avail then raise exception 'Недостатньо нушиків'; end if;
  insert into exchanges (family_id, child_id, points, uah)
    values (v_me.family_id, v_me.id, p_points, round(p_points::numeric * v_f.rate_uah / v_f.rate_points, 2))
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.review_exchange(p_id uuid, p_approve boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_parent(); v_x exchanges;
begin
  select * into v_x from exchanges where id = p_id and family_id = v_me.family_id for update;
  if v_x.id is null then raise exception 'Не знайдено'; end if;
  if v_x.status <> 'pending' then raise exception 'Вже оброблено'; end if;
  if p_approve and public.child_balance(v_x.child_id) < v_x.points then raise exception 'Недостатньо нушиків на балансі'; end if;
  update exchanges set status = case when p_approve then 'approved' else 'rejected' end,
         reviewed_at = now(), reviewed_by = v_me.id
   where id = p_id;
  if p_approve then
    insert into ledger (family_id, child_id, amount, kind, reason, ref_id, created_by)
      values (v_me.family_id, v_x.child_id, -v_x.points, 'exchange',
              'Обмін на ' || rtrim(rtrim(v_x.uah::text, '0'), '.') || ' грн', p_id, v_me.id);
  end if;
end $$;

create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Потрібно увійти'; end if;
  insert into push_subscriptions (endpoint, user_id, p256dh, auth)
    values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();
end $$;

-- Службові функції не повинні викликатися напряму з застосунку
revoke execute on function public.child_balance(uuid) from public, anon, authenticated;
revoke execute on function public.require_parent()   from public, anon;
revoke execute on function public.require_child()    from public, anon;

-- ---------- Права для застосунку (незалежно від налаштувань Data API проєкту) ----------
grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to service_role;      -- для Edge Functions
grant all on all routines in schema public to service_role;
alter default privileges in schema public grant all on tables to service_role;
grant select on public.families, public.profiles, public.tasks, public.completions, public.ledger, public.exchanges to authenticated;
grant insert, update on public.tasks to authenticated;
grant update on public.families to authenticated;
grant execute on function public.my_family(), public.is_parent(),
  public.create_family(text, text, text), public.join_family(text, text, text, text), public.regenerate_join_code(),
  public.submit_completion(uuid, date, text, text), public.review_completion(uuid, boolean),
  public.adjust_points(uuid, int, text), public.request_exchange(int), public.review_exchange(uuid, boolean),
  public.save_push_subscription(text, text, text) to authenticated;

-- ---------- Row Level Security ----------
alter table public.families           enable row level security;
alter table public.profiles           enable row level security;
alter table public.tasks              enable row level security;
alter table public.completions        enable row level security;
alter table public.ledger             enable row level security;
alter table public.exchanges          enable row level security;
alter table public.push_subscriptions enable row level security;

drop policy if exists fam_select on public.families;
create policy fam_select on public.families for select to authenticated using (id = public.my_family());
drop policy if exists fam_update on public.families;
create policy fam_update on public.families for update to authenticated
  using (id = public.my_family() and public.is_parent()) with check (id = public.my_family());

drop policy if exists prof_select on public.profiles;
create policy prof_select on public.profiles for select to authenticated
  using (id = auth.uid() or family_id = public.my_family());

drop policy if exists tasks_select on public.tasks;
create policy tasks_select on public.tasks for select to authenticated using (family_id = public.my_family());
drop policy if exists tasks_insert on public.tasks;
create policy tasks_insert on public.tasks for insert to authenticated
  with check (family_id = public.my_family() and public.is_parent());
drop policy if exists tasks_update on public.tasks;
create policy tasks_update on public.tasks for update to authenticated
  using (family_id = public.my_family() and public.is_parent()) with check (family_id = public.my_family());

drop policy if exists comp_select on public.completions;
create policy comp_select on public.completions for select to authenticated using (family_id = public.my_family());
drop policy if exists ledger_select on public.ledger;
create policy ledger_select on public.ledger for select to authenticated using (family_id = public.my_family());
drop policy if exists ex_select on public.exchanges;
create policy ex_select on public.exchanges for select to authenticated using (family_id = public.my_family());
-- push_subscriptions: без політик → доступ лише через save_push_subscription та service role

-- ---------- Сховище фото ----------
insert into storage.buckets (id, name, public) values ('photos', 'photos', false)
on conflict (id) do nothing;

drop policy if exists "nushyky family read photos" on storage.objects;
create policy "nushyky family read photos" on storage.objects for select to authenticated
  using (bucket_id = 'photos' and (storage.foldername(name))[1] = public.my_family()::text);

drop policy if exists "nushyky family upload photos" on storage.objects;
create policy "nushyky family upload photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and (storage.foldername(name))[1] = public.my_family()::text
              and (storage.foldername(name))[2] = auth.uid()::text);


-- ===== gifts.sql =====
-- =====================================================================
-- Нушики — подарунки від батьків (нушики нараховуються, коли дитина відкриє)
-- Запустіть у SQL Editor. Повторний запуск безпечний.
-- =====================================================================
create table if not exists public.gifts (
  id         uuid primary key default gen_random_uuid(),
  family_id  uuid not null references public.families on delete cascade,
  child_id   uuid not null references public.profiles on delete cascade,
  from_id    uuid references public.profiles on delete set null,
  amount     int  not null check (amount between 1 and 1000),
  reason     text,
  created_at timestamptz not null default now(),
  opened_at  timestamptz,
  ledger_id  uuid
);
create index if not exists gifts_child_idx on public.gifts (child_id, opened_at);
alter table public.gifts enable row level security;
drop policy if exists gifts_select on public.gifts;
create policy gifts_select on public.gifts for select to authenticated using (family_id = public.my_family());
grant select on public.gifts to authenticated;
grant all on public.gifts to service_role;

create or replace function public.send_gift(p_child uuid, p_amount int, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_parent(); v_id uuid;
begin
  if coalesce(p_amount, 0) <= 0 or p_amount > 1000 then raise exception 'Невірна кількість'; end if;
  if not exists (select 1 from profiles where id = p_child and family_id = v_me.family_id and role = 'child') then
    raise exception 'Дитину не знайдено';
  end if;
  insert into gifts (family_id, child_id, from_id, amount, reason)
    values (v_me.family_id, p_child, v_me.id, p_amount, nullif(trim(p_reason), ''))
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.open_gift(p_id uuid)
returns int language plpgsql security definer set search_path = public as $$
declare v_me profiles := public.require_child(); v_g gifts; v_from text; v_lid uuid;
begin
  select * into v_g from gifts where id = p_id and child_id = v_me.id for update;
  if v_g.id is null then raise exception 'Подарунок не знайдено'; end if;
  if v_g.opened_at is not null then return v_g.amount; end if;
  select display_name into v_from from profiles where id = v_g.from_id;
  insert into ledger (family_id, child_id, amount, kind, reason, ref_id, created_by)
    values (v_g.family_id, v_me.id, v_g.amount, 'bonus',
            '🎁 ' || coalesce(v_from, 'Подарунок') || ': ' || coalesce(v_g.reason, 'подарунок'), v_g.id, v_g.from_id)
    returning id into v_lid;
  update gifts set opened_at = now(), ledger_id = v_lid where id = p_id;
  return v_g.amount;
end $$;

grant execute on function public.send_gift(uuid, int, text), public.open_gift(uuid) to authenticated;


-- ===== avatar.sql =====
-- =====================================================================
-- Нушики — аватари (кожен редагує лише свій профіль)
-- =====================================================================
alter table public.profiles add column if not exists avatar jsonb;

create or replace function public.update_my_profile(p_display_name text, p_emoji text, p_avatar jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Потрібно увійти'; end if;
  if coalesce(trim(p_display_name), '') = '' or length(p_display_name) > 30 then raise exception 'Невірне ім’я'; end if;
  if p_avatar is not null and (jsonb_typeof(p_avatar) <> 'object' or length(p_avatar::text) > 2000) then
    raise exception 'Невірний аватар';
  end if;
  update profiles set display_name = trim(p_display_name),
                      emoji = coalesce(nullif(left(p_emoji, 16), ''), emoji),
                      avatar = p_avatar
   where id = auth.uid();
end $$;
grant execute on function public.update_my_profile(text, text, jsonb) to authenticated;



-- Академія Чарів: Дім (факультет) дитини
alter table public.profiles add column if not exists house text
  check (house in ('fox', 'goat', 'cat', 'unicorn'));

create or replace function public.set_my_house(p_house text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Потрібно увійти'; end if;
  if p_house not in ('fox', 'goat', 'cat', 'unicorn') then raise exception 'Невідомий Дім'; end if;
  update profiles set house = p_house where id = auth.uid();
end $$;
grant execute on function public.set_my_house(text) to authenticated;

