-- =====================================================================
-- Нушики — вечірнє нагадування дитині
-- 1) Спершу задеплойте функцію "remind" (Verify JWT: OFF).
-- 2) Замініть <PROJECT_REF> на ID вашого проєкту (з адреси https://<PROJECT_REF>.supabase.co)
-- 3) Запустіть цей скрипт у SQL Editor. Повторний запуск безпечний.
-- =====================================================================

alter table public.families add column if not exists reminder_enabled boolean not null default true;
alter table public.families add column if not exists reminder_hour int not null default 19;
alter table public.families add column if not exists timezone text not null default 'Europe/Kyiv';
alter table public.families drop constraint if exists families_reminder_hour_check;
alter table public.families add constraint families_reminder_hour_check check (reminder_hour between 0 and 23);

create table if not exists public.reminders_sent (
  family_id uuid not null references public.families on delete cascade,
  child_id  uuid not null references public.profiles on delete cascade,
  for_date  date not null,
  sent_at   timestamptz not null default now(),
  primary key (child_id, for_date)
);
alter table public.reminders_sent enable row level security;  -- без політик: лише сервер

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- щогодини о :00 — функція сама вирішує, чи настала година нагадування для сім'ї
select cron.schedule(
  'nushyky-evening-reminder',
  '0 * * * *',
  $$ select net.http_post(
       url := 'https://<PROJECT_REF>.supabase.co/functions/v1/remind',
       headers := '{"Content-Type": "application/json"}'::jsonb,
       body := '{}'::jsonb
     ) $$
);
