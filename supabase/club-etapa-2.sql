-- Dopa Club, etapa 2: clientes, consentimentos e extrato de pontos.
-- Rode depois de club-etapa-1.sql. Só cria coisas novas (prefixo club_), fora um gatilho em
-- auth.users que copia a troca de telefone. Não toca no cardápio, nos pedidos nem nos pagamentos.
--
-- Dois controles separados:
--   club_access()  (etapa 1) decide quem recebe a tela. Login de cliente não muda nada nele.
--   club_testers   decide quais telefones podem criar conta enquanto stage = 'private'.
-- O cliente nunca grava direto nas tabelas: tudo passa pelas funções abaixo, que validam os
-- dados e usam auth.uid(), nunca um id enviado pelo celular.

-- Celular brasileiro com DDD existente, só dígitos, do jeito que o Supabase Auth guarda.
create or replace function public.club_valid_phone(p text)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p ~ '^55(1[1-9]|2[12478]|3[1-578]|4[1-9]|5[1345]|6[1-9]|7[134579]|8[1-9]|9[1-9])9[0-9]{8}$', false);
$$;

create table if not exists public.club_testers (
  phone text primary key check (public.club_valid_phone(phone)),
  note text not null default '',
  created_at timestamptz not null default now()
);

create table if not exists public.club_members (
  id uuid primary key references auth.users (id) on delete cascade,
  name text not null check (length(name) between 5 and 80),
  phone text not null unique check (public.club_valid_phone(phone)),
  birth_date date not null check (birth_date >= date '1900-01-01'),
  sex text not null check (sex in ('masculino', 'feminino', 'nao_informado')),
  status text not null default 'active' check (status in ('active', 'suspended', 'closed')),
  promos_ok boolean not null default false,
  birthday_ok boolean not null default false,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

-- Prova de cada autorização dada ou retirada (LGPD): uma linha por mudança.
create table if not exists public.club_consents (
  id bigint generated always as identity primary key,
  member_id uuid not null references public.club_members (id) on delete cascade,
  topic text not null check (topic in ('promos', 'birthday')),
  granted boolean not null,
  source text not null check (source in ('cadastro', 'perfil')),
  created_at timestamptz not null default now()
);
create index if not exists club_consents_member_idx on public.club_consents (member_id, created_at);

-- Extrato de pontos. O saldo não fica gravado em lugar nenhum: é sempre a soma do extrato.
-- source + source_id impede lançar a mesma ficha ou o mesmo resgate duas vezes.
-- Nesta etapa nada escreve aqui.
create table if not exists public.club_points_ledger (
  id bigint generated always as identity primary key,
  member_id uuid not null references public.club_members (id) on delete restrict,
  kind text not null check (kind in ('credito', 'debito', 'ajuste')),
  points int not null,
  source text not null check (length(source) > 0),
  source_id text not null check (length(source_id) > 0),
  note text not null default '',
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  constraint club_points_sign check (
    (kind = 'credito' and points > 0) or (kind = 'debito' and points < 0) or (kind = 'ajuste' and points <> 0)
  ),
  unique (source, source_id, kind)
);
create index if not exists club_points_member_idx on public.club_points_ledger (member_id, created_at desc);

-- O extrato só cresce. Um erro se corrige com um lançamento de ajuste.
create or replace function public.club_ledger_is_append_only()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'extrato_nao_pode_ser_alterado';
end;
$$;
drop trigger if exists club_ledger_append_only on public.club_points_ledger;
create trigger club_ledger_append_only before update or delete or truncate on public.club_points_ledger
  for each statement execute function public.club_ledger_is_append_only();

/* ---------- Funções internas (o celular não consegue chamar) ---------- */

create or replace function public.club_phone_allowed(p_phone text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((
    select case s.stage
      when 'public' then true
      when 'private' then exists (select 1 from public.club_testers t where t.phone = p_phone)
      else false
    end from public.club_settings s where s.id = 1
  ), false);
$$;

create or replace function public.club_clean_name(p_name text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g');
begin
  if length(v) not between 5 and 80
    or v !~ '^[A-Za-zÀ-ÖØ-öø-ÿ][A-Za-zÀ-ÖØ-öø-ÿ''’.-]*( [A-Za-zÀ-ÖØ-öø-ÿ''’.-]+)+$' then
    raise exception 'nome_invalido';
  end if;
  return v;
end;
$$;

-- Conta ativa de quem está logado; dá erro se não houver.
create or replace function public.club_current_member()
returns public.club_members language plpgsql stable security definer set search_path = '' as $$
declare m public.club_members;
begin
  select * into m from public.club_members where id = auth.uid();
  if m.id is null then raise exception 'sem_cadastro'; end if;
  if m.status <> 'active' then raise exception 'conta_bloqueada'; end if;
  if (select stage from public.club_settings where id = 1) = 'off' then raise exception 'indisponivel'; end if;
  return m;
end;
$$;

create or replace function public.club_member_json(m public.club_members)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'name', m.name, 'phone', m.phone, 'birth_date', m.birth_date, 'sex', m.sex,
    'promos_ok', m.promos_ok, 'birthday_ok', m.birthday_ok, 'created_at', m.created_at,
    'points', (
      select jsonb_build_object(
        'available', coalesce(sum(l.points), 0),
        'earned', coalesce(sum(l.points) filter (where l.kind = 'credito'), 0),
        'redeemed', coalesce(-sum(l.points) filter (where l.kind = 'debito'), 0))
      from public.club_points_ledger l where l.member_id = m.id));
$$;

/* ---------- O que o celular do cliente pode chamar ---------- */

-- Meus dados. Devolve null se o telefone foi confirmado mas o cadastro ainda não terminou.
create or replace function public.club_me()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members;
begin
  if auth.uid() is null then raise exception 'sem_login'; end if;
  if not exists (select 1 from public.club_members where id = auth.uid()) then return null; end if;
  m := public.club_current_member();
  if m.last_seen_at < now() - interval '5 minutes' then
    update public.club_members set last_seen_at = now() where id = m.id;
  end if;
  return public.club_member_json(m);
end;
$$;

-- Valida e grava o cadastro de quem está logado. Interna: quem chama já conferiu o telefone.
create or replace function public.club_create_member(p_phone text, p_name text, p_birth_date date, p_sex text, p_promos boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_name text;
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  m public.club_members;
begin
  if exists (select 1 from public.club_members where id = auth.uid()) then
    return public.club_member_json(public.club_current_member());
  end if;
  if not public.club_valid_phone(p_phone) then raise exception 'telefone_invalido'; end if;
  v_name := public.club_clean_name(p_name);
  if p_birth_date is null or p_birth_date > v_today or p_birth_date < v_today - interval '110 years' then
    raise exception 'nascimento_invalido';
  end if;
  if p_birth_date > v_today - interval '18 years' then raise exception 'menor_de_idade'; end if;
  if p_sex is null or p_sex not in ('masculino', 'feminino', 'nao_informado') then raise exception 'sexo_invalido'; end if;
  begin
    insert into public.club_members (id, name, phone, birth_date, sex, promos_ok)
    values (auth.uid(), v_name, p_phone, p_birth_date, p_sex, coalesce(p_promos, false))
    returning * into m;
  exception when unique_violation then
    raise exception 'telefone_ja_cadastrado';
  end;
  insert into public.club_consents (member_id, topic, granted, source) values (m.id, 'promos', m.promos_ok, 'cadastro');
  return public.club_member_json(m);
end;
$$;
revoke all on function public.club_create_member(text, text, date, text, boolean) from public, anon, authenticated;

-- O telefone vem do login confirmado por código, nunca do formulário.
create or replace function public.club_register(p_name text, p_birth_date date, p_sex text, p_promos boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_phone text;
begin
  select u.phone into v_phone from auth.users u where u.id = auth.uid() and u.phone_confirmed_at is not null;
  if v_phone is null then raise exception 'telefone_nao_confirmado'; end if;
  if not public.club_phone_allowed(v_phone) then raise exception 'telefone_nao_liberado'; end if;
  return public.club_create_member(v_phone, p_name, p_birth_date, p_sex, p_promos);
end;
$$;

create or replace function public.club_update_name(p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  update public.club_members set name = public.club_clean_name(p_name) where id = m.id returning * into m;
  return public.club_member_json(m);
end;
$$;

create or replace function public.club_update_preferences(p_promos boolean, p_birthday boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  if p_promos is null or p_birthday is null then raise exception 'preferencia_invalida'; end if;
  insert into public.club_consents (member_id, topic, granted, source)
  select m.id, c.topic, c.granted, 'perfil'
  from (values ('promos', p_promos, m.promos_ok), ('birthday', p_birthday, m.birthday_ok)) as c (topic, granted, previous)
  where c.granted <> c.previous;
  update public.club_members set promos_ok = p_promos, birthday_ok = p_birthday where id = m.id returning * into m;
  return public.club_member_json(m);
end;
$$;

/* ---------- Ligações com o Supabase Auth ---------- */

-- A troca de telefone é feita e confirmada por código no Supabase Auth; aqui só se copia.
create or replace function public.club_copy_phone()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.club_members where id = new.id) then
    if not public.club_phone_allowed(new.phone) then raise exception 'telefone_nao_liberado'; end if;
    update public.club_members set phone = new.phone where id = new.id;
  end if;
  return null;
end;
$$;
drop trigger if exists club_copy_phone on auth.users;
create trigger club_copy_phone after update of phone on auth.users
  for each row when (old.phone is distinct from new.phone) execute function public.club_copy_phone();

-- "Before User Created hook": decide quem pode criar conta ANTES de o código ser enviado, para
-- ninguém de fora gastar o saldo de mensagens. Só aceita cadastro por telefone liberado; por
-- e-mail recusa sempre, senão alguém criaria uma conta de e-mail e pediria códigos para
-- qualquer número pela troca de telefone. Contas da equipe continuam sendo criadas no painel,
-- que não passa por aqui. Precisa ser ligado no painel: Authentication > Hooks.
create or replace function public.club_before_user_created(event jsonb)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_phone text := coalesce(event -> 'user' ->> 'phone', '');
begin
  if public.club_valid_phone(v_phone) and public.club_phone_allowed(v_phone) then return '{}'::jsonb; end if;
  return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'telefone_nao_liberado'));
end;
$$;

/* ---------- Permissões ---------- */

alter table public.club_testers enable row level security;
alter table public.club_members enable row level security;
alter table public.club_consents enable row level security;
alter table public.club_points_ledger enable row level security;

revoke all on public.club_testers, public.club_members, public.club_consents, public.club_points_ledger from anon, authenticated;
grant select on public.club_members, public.club_consents, public.club_points_ledger to authenticated;

drop policy if exists "members_read_self" on public.club_members;
create policy "members_read_self" on public.club_members
  for select to authenticated using (id = (select auth.uid()));
drop policy if exists "consents_read_self" on public.club_consents;
create policy "consents_read_self" on public.club_consents
  for select to authenticated using (member_id = (select auth.uid()));
drop policy if exists "points_read_self" on public.club_points_ledger;
create policy "points_read_self" on public.club_points_ledger
  for select to authenticated using (member_id = (select auth.uid()));

revoke all on function
  public.club_valid_phone(text), public.club_ledger_is_append_only(), public.club_phone_allowed(text),
  public.club_clean_name(text), public.club_current_member(), public.club_member_json(public.club_members),
  public.club_me(), public.club_register(text, date, text, boolean), public.club_update_name(text),
  public.club_update_preferences(boolean, boolean), public.club_copy_phone(), public.club_before_user_created(jsonb)
  from public, anon, authenticated;
grant execute on function
  public.club_me(), public.club_register(text, date, text, boolean), public.club_update_name(text),
  public.club_update_preferences(boolean, boolean)
  to authenticated;
grant usage on schema public to supabase_auth_admin;
grant execute on function public.club_before_user_created(jsonb) to supabase_auth_admin;

-- Liberar um telefone para testar (só dígitos, com 55 e DDD):
--   insert into public.club_testers (phone, note) values ('55DDD9XXXXXXXX', 'quem é');
