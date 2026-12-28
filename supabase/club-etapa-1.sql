-- Dopa Club, etapa 1: acesso privado e chave de publicação (feature flag).
-- Só cria coisas novas (prefixo club_). Não altera nenhuma tabela do cardápio nem dos pedidos.
--
-- A tela da fidelidade não fica nos arquivos públicos do site: fica em club_files, e o banco
-- só a entrega para quem pode vê-la. Quem pode:
--   stage = 'off'      ninguém
--   stage = 'private'  só contas que estão em menu_admins (padrão)
--   stage = 'public'   todo mundo
-- A chave do link de edição (x-menu-key) NÃO dá acesso: ela não identifica uma pessoa.

create table if not exists public.club_settings (
  id int primary key default 1 check (id = 1),
  stage text not null default 'private' check (stage in ('off', 'private', 'public'))
);
insert into public.club_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.club_files (
  name text primary key,
  content text not null,
  updated_at timestamptz not null default now()
);

create or replace function public.club_access()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select case s.stage
      when 'public' then true
      when 'private' then exists (
        select 1 from public.menu_admins a where a.user_id = (select auth.uid())
      )
      else false
    end
    from public.club_settings s where s.id = 1
  ), false);
$$;

-- club_settings não tem política nenhuma: pela API ninguém lê nem muda a chave de publicação.
alter table public.club_settings enable row level security;
alter table public.club_files enable row level security;

drop policy if exists "club_files_read" on public.club_files;
create policy "club_files_read" on public.club_files
  for select to anon, authenticated
  using ((select public.club_access()));

revoke all on public.club_settings from anon, authenticated;
revoke all on public.club_files from anon, authenticated;
grant select on public.club_files to anon, authenticated;
revoke all on function public.club_access() from public;
grant execute on function public.club_access() to anon, authenticated;

-- Autorizar uma conta (depois de criada e confirmada em Authentication > Users):
--   insert into public.menu_admins (user_id)
--   select id from auth.users where email = 'EMAIL' and email_confirmed_at is not null
--   on conflict do nothing;
