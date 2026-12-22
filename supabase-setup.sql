-- Facturas — серверная часть для ролей (администратор / бухгалтер / клиент)
-- Выполните один раз: Supabase → SQL Editor → New query → вставьте весь файл → Run.
-- Повторный запуск безопасен.

-- 1. Профили пользователей и приглашения ---------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  email text,
  name text,
  role text not null default 'none' check (role in ('admin','accountant','client','none')),
  client_vat text,
  created_at timestamptz default now()
);

create table if not exists public.invites (
  code text primary key,
  email text not null,
  role text not null check (role in ('admin','accountant','client')),
  client_vat text,
  name text,
  used_by uuid,
  created_at timestamptz default now()
);

-- 2. Данные приложения: счета, расходы, основные средства, настройки ------
-- col: invoices | expenses | fixed | scans | claims | app
create table if not exists public.docs (
  col text not null,
  id text not null,
  data jsonb not null,
  buyer_vat text generated always as
    (upper(regexp_replace(coalesce(data->'buyer'->>'vat',''), '[^A-Za-z0-9]', '', 'g'))) stored,
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid(),
  primary key (col, id)
);

alter table public.profiles enable row level security;
alter table public.invites  enable row level security;
alter table public.docs     enable row level security;

-- 3. Кто я ---------------------------------------------------------------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), 'none')
$$;

create or replace function public.my_vat() returns text
language sql stable security definer set search_path = public as $$
  select upper(regexp_replace(coalesce((select client_vat from public.profiles where id = auth.uid()), ''), '[^A-Za-z0-9]', '', 'g'))
$$;

-- 4. Регистрация: первый пользователь — администратор, остальные — по коду приглашения
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  is_first boolean;
begin
  select not exists (select 1 from public.profiles where role = 'admin') into is_first;
  select * into inv from public.invites
   where code = new.raw_user_meta_data->>'invite'
     and lower(email) = lower(new.email)
     and used_by is null;
  if is_first then
    insert into public.profiles (id, email, role) values (new.id, new.email, 'admin');
  elsif inv.code is not null then
    insert into public.profiles (id, email, name, role, client_vat)
      values (new.id, new.email, inv.name, inv.role, inv.client_vat);
    update public.invites set used_by = new.id where code = inv.code;
  else
    insert into public.profiles (id, email, role) values (new.id, new.email, 'none');
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- 5. Бухгалтер может менять в выставленном счёте только оплату -------------
create or replace function public.guard_docs() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.col = 'invoices' and public.my_role() = 'accountant' then
    if (old.data - array['paid','pdate','method','stamp','saved'])
       is distinct from (new.data - array['paid','pdate','method','stamp','saved']) then
      raise exception 'Бухгалтер может менять только данные об оплате';
    end if;
  end if;
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;

drop trigger if exists docs_guard on public.docs;
create trigger docs_guard before update on public.docs
  for each row execute function public.guard_docs();

-- 6. Правила доступа -------------------------------------------------------
drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid() or public.my_role() = 'admin');
drop policy if exists profiles_admin on public.profiles;
create policy profiles_admin on public.profiles for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

drop policy if exists invites_admin on public.invites;
create policy invites_admin on public.invites for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

drop policy if exists docs_read on public.docs;
create policy docs_read on public.docs for select to authenticated using (
  public.my_role() in ('admin','accountant')
  or (col = 'app' and id = 'seller' and public.my_role() = 'client')
  or (public.my_role() = 'client' and col = 'invoices' and buyer_vat = public.my_vat()
      and coalesce((data->>'issued')::boolean, true))
  or (public.my_role() = 'client' and col = 'claims' and data->>'by' = auth.uid()::text)
);

drop policy if exists docs_insert on public.docs;
create policy docs_insert on public.docs for insert to authenticated with check (
  public.my_role() = 'admin'
  or (public.my_role() = 'accountant' and (col in ('expenses','fixed','scans') or (col = 'app' and id = 'cfg')))
  or (public.my_role() = 'client' and col = 'claims' and data->>'by' = auth.uid()::text
      and exists (select 1 from public.docs i where i.col = 'invoices' and i.id = docs.data->>'num'
                  and i.buyer_vat = public.my_vat()))
);

drop policy if exists docs_update on public.docs;
create policy docs_update on public.docs for update to authenticated using (
  public.my_role() = 'admin'
  or (public.my_role() = 'accountant' and (col in ('expenses','fixed','scans','invoices','claims') or (col = 'app' and id = 'cfg')))
) with check (
  public.my_role() = 'admin'
  or (public.my_role() = 'accountant' and (col in ('expenses','fixed','scans','invoices','claims') or (col = 'app' and id = 'cfg')))
);

drop policy if exists docs_delete on public.docs;
create policy docs_delete on public.docs for delete to authenticated using (
  public.my_role() = 'admin'
  or (public.my_role() = 'accountant' and col in ('expenses','fixed','scans'))
);

-- 7. Файлы: сканы расходов (админ, бухгалтер) и подтверждения оплаты (клиент)
insert into storage.buckets (id, name, public) values ('files', 'files', false)
  on conflict (id) do nothing;

drop policy if exists files_staff on storage.objects;
create policy files_staff on storage.objects for all to authenticated
  using (bucket_id = 'files' and public.my_role() in ('admin','accountant'))
  with check (bucket_id = 'files' and public.my_role() in ('admin','accountant'));

drop policy if exists files_client_insert on storage.objects;
create policy files_client_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and public.my_role() = 'client'
              and (storage.foldername(name))[1] = 'proofs'
              and (storage.foldername(name))[2] = auth.uid()::text);

drop policy if exists files_client_read on storage.objects;
create policy files_client_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and (storage.foldername(name))[1] = 'proofs'
         and (storage.foldername(name))[2] = auth.uid()::text);

-- 9. Доступ через API (нужно, если в проекте выключено «Grant API access to new tables automatically»)
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.profiles, public.invites, public.docs to authenticated;
revoke all on public.profiles, public.invites, public.docs from anon;
grant execute on function public.my_role(), public.my_vat() to authenticated;
-- функция распознавания (Edge Function «ocr») проверяет роль пользователя
grant usage on schema public to service_role;
grant select on public.profiles to service_role;
