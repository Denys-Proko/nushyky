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

select 'houses ready' as status;
