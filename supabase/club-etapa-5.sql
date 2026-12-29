-- Dopa Club, etapa 5: loja de recompensas, reserva de pontos, QR Code de resgate e balcão.
-- Rode depois de club-etapa-4.sql, club-diagnostico.sql e club-leitura.sql.
--
-- Como os pontos andam (o saldo continua sendo a soma de club_points_ledger):
--   resgatar   lança 'resgate' (-custo): os pontos saem do saldo na hora e ficam reservados
--   entregar   não lança nada: o resgate vira definitivo e não pode mais ser devolvido
--   cancelar ou vencer   lança 'devolucao' (+custo), uma única vez
--
-- Ordem das travas, sempre a mesma: cliente, depois recompensa, depois resgate.
-- Vencimento: todo caminho que mostra ou usa saldo devolve antes o que venceu (club_settle).

/* ---------- Quem é quem ---------- */

-- Administrador = menu_admins. Funcionário = club_staff: só valida recompensas, não mexe no
-- cardápio, nas fichas, nos pontos nem vê dados de clientes.
create table if not exists public.club_staff (
  user_id uuid primary key references auth.users (id) on delete cascade,
  active boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now()
);

create or replace function public.club_role()
returns text language sql stable security definer set search_path = '' as $$
  select case
    when coalesce((select stage from public.club_settings where id = 1), 'off') = 'off' then null
    when exists (select 1 from public.menu_admins where user_id = auth.uid()) then 'admin'
    when exists (select 1 from public.club_staff where user_id = auth.uid() and active) then 'staff'
  end;
$$;
create or replace function public.club_counter_guard()
returns uuid language plpgsql stable security definer set search_path = '' as $$
begin
  if public.club_role() is null then raise exception 'so_para_a_equipe'; end if;
  return auth.uid();
end;
$$;

-- O funcionário precisa abrir a página privada para chegar ao balcão.
create or replace function public.club_access()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((
    select case s.stage
      when 'public' then true
      when 'private' then exists (select 1 from public.menu_admins a where a.user_id = (select auth.uid()))
        or exists (select 1 from public.club_staff f where f.user_id = (select auth.uid()) and f.active)
      else false
    end
    from public.club_settings s where s.id = 1
  ), false);
$$;

/* ---------- Contas de teste ---------- */

-- Conta criada sem confirmar o telefone. Os pontos dela nunca valem produto de verdade: o balcão
-- mostra TESTE, e com o clube aberto ao público ela não resgata mais.
alter table public.club_members add column if not exists is_test boolean not null default false;
update public.club_members set is_test = true where not is_test and id in (select user_id from public.menu_admins);

create or replace function public.club_test_register(p_phone text, p_name text, p_birth_date date, p_sex text, p_promos boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.club_test_guard();
  r := public.club_create_member(p_phone, p_name, p_birth_date, p_sex, p_promos);
  update public.club_members set is_test = true where id = auth.uid();
  return r;
end;
$$;

/* ---------- Recompensas ---------- */

alter table public.club_settings add column if not exists redeem_minutes int not null default 15 check (redeem_minutes between 1 and 1440);

-- Nome, foto e "esgotado" vêm do cardápio. title e detail só quando o nome do cardápio não basta
-- ("Carne" -> "Espeto de carne") ou é preciso dizer o tamanho.
create table if not exists public.club_rewards (
  id uuid primary key default gen_random_uuid(),
  menu_item_id uuid unique references public.menu_items (id) on delete set null,
  title text not null default '' check (length(title) <= 60),
  detail text not null default '' check (length(detail) <= 60),
  points_centi int not null check (points_centi between 100 and 10000000),
  active boolean not null default true,
  member_limit int check (member_limit between 1 and 1000), -- por cliente, a cada 24 horas
  total_limit int check (total_limit between 1 and 100000), -- de todos os clientes, a cada 24 horas
  cost_cents int check (cost_cents between 0 and 1000000), -- custo interno: só administradores
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.club_redemptions (
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null references public.club_members (id) on delete restrict,
  reward_id uuid not null references public.club_rewards (id) on delete restrict,
  -- Cópia do momento do resgate: mudar o cardápio depois não muda o histórico.
  title text not null,
  detail text not null default '',
  image text,
  points_centi int not null check (points_centi > 0),
  cost_cents int,
  token text not null unique check (length(token) = 32),
  request_key uuid not null,
  status text not null default 'aguardando' check (status in ('aguardando', 'resgatado', 'expirado', 'cancelado')),
  is_test boolean not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  closed_at timestamptz,
  delivered_by uuid,
  delivery_key uuid,
  unique (member_id, request_key),
  constraint club_redemption_closed check ((status = 'aguardando') = (closed_at is null)),
  constraint club_redemption_delivered check ((status = 'resgatado') = (delivered_by is not null)),
  constraint club_redemption_not_self check (delivered_by is distinct from member_id)
);
create index if not exists club_redemptions_member_idx on public.club_redemptions (member_id, created_at desc);
create index if not exists club_redemptions_reward_idx on public.club_redemptions (reward_id, created_at desc);
create index if not exists club_redemptions_waiting_idx on public.club_redemptions (expires_at) where status = 'aguardando';

-- Resgate encerrado não muda mais, e o que foi combinado na criação não muda nunca.
create or replace function public.club_redemption_is_final()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' or old.status <> 'aguardando' or new.status = 'aguardando'
    or (new.id, new.member_id, new.reward_id, new.points_centi, new.token, new.request_key, new.is_test, new.created_at, new.expires_at)
      is distinct from (old.id, old.member_id, old.reward_id, old.points_centi, old.token, old.request_key, old.is_test, old.created_at, old.expires_at) then
    raise exception 'resgate_ja_finalizado';
  end if;
  return new;
end;
$$;
drop trigger if exists club_redemption_final on public.club_redemptions;
create trigger club_redemption_final before update or delete on public.club_redemptions
  for each row execute function public.club_redemption_is_final();

/* ---------- Extrato ---------- */

alter table public.club_points_ledger add column if not exists redemption_id uuid references public.club_redemptions (id) on delete restrict;
create index if not exists club_ledger_redemption_idx on public.club_points_ledger (redemption_id);
alter table public.club_points_ledger drop constraint if exists club_ledger_kind, drop constraint if exists club_ledger_shape;
alter table public.club_points_ledger
  add constraint club_ledger_kind check (kind in ('consumo', 'promocional', 'aniversario', 'indicacao', 'resgate', 'devolucao', 'estorno', 'ajuste')),
  add constraint club_ledger_shape check (case kind
    when 'consumo' then points_centi > 0 and ticket_id is not null and rule_id is not null
    when 'resgate' then points_centi < 0 and redemption_id is not null
    when 'devolucao' then points_centi > 0 and redemption_id is not null and reverses_id is not null
    when 'estorno' then points_centi <> 0 and reverses_id is not null and created_by is not null and length(btrim(reason)) >= 5
    when 'ajuste' then points_centi <> 0 and created_by is not null and length(btrim(reason)) >= 5
    else points_centi > 0 end);

-- available = earned - redeemed - reserved - refunded + adjusted, sempre.
create or replace function public.club_wallet(p_member uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
      'available', coalesce(sum(l.points_centi), 0),
      'earned', coalesce(sum(l.points_centi) filter (where l.kind in ('consumo', 'promocional', 'aniversario', 'indicacao')), 0),
      'refunded', coalesce(-sum(l.points_centi) filter (where l.kind = 'estorno'), 0),
      'adjusted', coalesce(sum(l.points_centi) filter (where l.kind = 'ajuste'), 0))
    || (select jsonb_build_object(
      'reserved', coalesce(sum(r.points_centi) filter (where r.status = 'aguardando'), 0),
      'redeemed', coalesce(sum(r.points_centi) filter (where r.status = 'resgatado'), 0))
      from public.club_redemptions r where r.member_id = p_member)
    || (select jsonb_build_object(
      'pending', coalesce(sum(public.club_points_for(t.value_cents, t.purchased_at)) filter (where t.status in ('lida', 'pendente')), 0),
      'pending_count', count(*) filter (where t.status in ('lida', 'pendente')),
      'spent_cents', coalesce(sum(t.value_cents) filter (where t.status = 'confirmada'), 0))
      from public.club_tickets t where t.member_id = p_member)
  from public.club_points_ledger l where l.member_id = p_member;
$$;

/* ---------- Encerrar sem entrega: o único caminho de volta dos pontos ---------- */

-- Interna. Quem chama já travou o cliente e o resgate, e o resgate está 'aguardando'.
create or replace function public.club_give_back(p_redemption uuid, p_status text)
returns void language plpgsql security definer set search_path = '' as $$
declare r public.club_redemptions; l public.club_points_ledger;
begin
  update public.club_redemptions set status = p_status, closed_at = now() where id = p_redemption returning * into strict r;
  select * into strict l from public.club_points_ledger where redemption_id = r.id and kind = 'resgate';
  insert into public.club_points_ledger (member_id, redemption_id, kind, points_centi, reverses_id, source, source_id, description, created_by)
  values (r.member_id, r.id, 'devolucao', r.points_centi, l.id, 'loja', r.id::text,
    l.description || case p_status when 'expirado' then ': prazo vencido' else ': cancelado' end,
    case when p_status = 'cancelado' then auth.uid() end);
end;
$$;

-- Devolve os pontos dos resgates vencidos de um cliente (ou de todos, com null).
create or replace function public.club_settle(p_member uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_member uuid; v_id uuid;
begin
  for v_member in select distinct x.member_id from public.club_redemptions x
    where x.status = 'aguardando' and x.expires_at <= now() and (p_member is null or x.member_id = p_member) order by 1 loop
    perform 1 from public.club_members where id = v_member for update;
    for v_id in select x.id from public.club_redemptions x
      where x.member_id = v_member and x.status = 'aguardando' and x.expires_at <= now() order by x.created_at for update loop
      perform public.club_give_back(v_id, 'expirado');
    end loop;
  end loop;
end;
$$;

/* ---------- O que o cliente chama ---------- */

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
  perform public.club_settle(m.id);
  return public.club_member_json(m);
end;
$$;

-- O código do QR só sai enquanto ainda serve, e o tempo vai em segundos: o relógio do celular pode estar errado.
create or replace function public.club_redemption_json(r public.club_redemptions)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', r.id, 'name', r.title, 'detail', r.detail, 'image', r.image, 'points_centi', r.points_centi,
      'status', r.status, 'is_test', r.is_test, 'created_at', r.created_at, 'expires_at', r.expires_at, 'closed_at', r.closed_at)
    || case when r.status = 'aguardando' then jsonb_build_object('code', 'DOPA:' || r.token,
      'seconds_left', greatest(0, ceil(extract(epoch from r.expires_at - now())))::int) else '{}'::jsonb end;
$$;

-- Recompensas do jeito que o cliente vê. Produto apagado ou oculto no cardápio some da loja.
create or replace function public.club_shop_items(p_member uuid)
returns table (id uuid, name text, detail text, image text, photo text, points_centi int, state text)
language sql stable security definer set search_path = '' as $$
  select w.id, coalesce(nullif(w.title, ''), i.name), coalesce(nullif(w.detail, ''), i.detail, ''), coalesce(i.thumb_url, i.image_url),
    coalesce(i.image_url, i.thumb_url), w.points_centi,
    case when not i.available then 'esgotado'
      when u.everyone >= w.total_limit then 'limite_total'
      when u.mine >= w.member_limit then 'limite_cliente'
      else 'disponivel' end
  from public.club_rewards w
  join public.menu_items i on i.id = w.menu_item_id and i.visible
  cross join lateral (
    select count(*) as everyone, count(*) filter (where r.member_id = p_member) as mine from public.club_redemptions r
    where r.reward_id = w.id and r.status in ('aguardando', 'resgatado') and r.created_at > now() - interval '24 hours') u
  where w.active
  order by w.points_centi, 2;
$$;

create or replace function public.club_shop()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  perform public.club_settle(m.id);
  return jsonb_build_object(
    'minutes', (select redeem_minutes from public.club_settings where id = 1),
    'points', public.club_wallet(m.id),
    'rewards', (select coalesce(jsonb_agg(to_jsonb(s) order by s.points_centi, s.name), '[]') from public.club_shop_items(m.id) s),
    'waiting', (select coalesce(jsonb_agg(public.club_redemption_json(r) order by r.created_at desc), '[]')
      from public.club_redemptions r where r.member_id = m.id and r.status = 'aguardando'));
end;
$$;

-- p_points_centi: o custo que o cliente viu. Se mudou nesse meio tempo, nada é descontado.
-- p_key: gerada pela tela. Toque duplo ou internet caindo não reserva duas vezes.
create or replace function public.club_redeem(p_reward uuid, p_points_centi int, p_key uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  m public.club_members := public.club_current_member();
  w public.club_rewards;
  s record;
  r public.club_redemptions;
begin
  if p_key is null then raise exception 'pedido_invalido'; end if;
  -- Trava do cliente: dois resgates ao mesmo tempo entram em fila, e o segundo já vê o saldo novo.
  perform 1 from public.club_members where id = m.id for update;
  select * into r from public.club_redemptions x where x.member_id = m.id and x.request_key = p_key;
  if r.id is null then
    if m.is_test and (select stage from public.club_settings where id = 1) <> 'private' then raise exception 'conta_de_teste'; end if;
    perform public.club_settle(m.id);
    -- Trava da recompensa: segura o limite total entre clientes diferentes.
    select * into w from public.club_rewards where id = p_reward for update;
    select * into s from public.club_shop_items(m.id) x where x.id = p_reward;
    if w.id is null or s.id is null then raise exception 'recompensa_indisponivel'; end if;
    if s.state <> 'disponivel' then raise exception 'recompensa_%', s.state; end if;
    if w.points_centi is distinct from p_points_centi then raise exception 'custo_mudou'; end if;
    if (select count(*) from public.club_redemptions x where x.member_id = m.id and x.created_at > now() - interval '24 hours') >= 20 then
      raise exception 'muitos_resgates';
    end if;
    -- Só o saldo do extrato conta: ficha pendente não está nele.
    if (public.club_wallet(m.id) ->> 'available')::bigint < w.points_centi then raise exception 'pontos_insuficientes'; end if;
    insert into public.club_redemptions (member_id, reward_id, title, detail, image, points_centi, cost_cents, token, request_key, is_test, expires_at)
    values (m.id, w.id, s.name, s.detail, s.image, w.points_centi, w.cost_cents,
      -- 122 bits do gerador criptográfico do banco.
      upper(replace(gen_random_uuid()::text, '-', '')), p_key, m.is_test,
      now() + make_interval(mins => (select redeem_minutes from public.club_settings where id = 1)))
    returning * into r;
    insert into public.club_points_ledger (member_id, redemption_id, kind, points_centi, source, source_id, description, created_by)
    values (m.id, r.id, 'resgate', -r.points_centi, 'loja', r.id::text, btrim(r.title || ' ' || lower(r.detail)), m.id);
  end if;
  return jsonb_build_object('redemption', public.club_redemption_json(r), 'points', public.club_wallet(m.id));
end;
$$;

create or replace function public.club_redemption(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member(); r public.club_redemptions;
begin
  perform public.club_settle(m.id);
  select * into r from public.club_redemptions where id = p_id and member_id = m.id;
  if r.id is null then raise exception 'resgate_nao_encontrado'; end if;
  return public.club_redemption_json(r);
end;
$$;

create or replace function public.club_redemption_list(p_limit int default 20)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  perform public.club_settle(m.id);
  return jsonb_build_object(
    'total', (select count(*) from public.club_redemptions where member_id = m.id),
    'items', (select coalesce(jsonb_agg(public.club_redemption_json(r) - 'code' order by r.created_at desc), '[]') from (
      select * from public.club_redemptions where member_id = m.id order by created_at desc limit least(greatest(coalesce(p_limit, 20), 1), 500)) r));
end;
$$;

-- Cancelar de novo, ou depois de vencer, só devolve a situação atual.
create or replace function public.club_cancel_redemption(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member(); r public.club_redemptions;
begin
  perform 1 from public.club_members where id = m.id for update;
  perform public.club_settle(m.id);
  select * into r from public.club_redemptions where id = p_id and member_id = m.id for update;
  if r.id is null then raise exception 'resgate_nao_encontrado'; end if;
  if r.status = 'resgatado' then raise exception 'resgate_ja_entregue'; end if;
  if r.status = 'aguardando' then
    perform public.club_give_back(r.id, 'cancelado');
    select * into r from public.club_redemptions where id = p_id;
  end if;
  return jsonb_build_object('redemption', public.club_redemption_json(r), 'points', public.club_wallet(m.id));
end;
$$;

-- Agora com resgates e devoluções; antes de mostrar, devolve o que venceu.
create or replace function public.club_statement_of(p_member uuid, p_limit int)
returns table (id bigint, ticket_id uuid, kind text, points_centi int, balance_centi bigint, description text, status text,
  source text, created_at timestamptz, reason text, created_by uuid)
language sql stable security definer set search_path = '' as $$
  select l.id, l.ticket_id, l.kind, l.points_centi, sum(l.points_centi) over (order by l.id), l.description,
    case when l.kind = 'resgate' then (select r.status from public.club_redemptions r where r.id = l.redemption_id)
      when exists (select 1 from public.club_points_ledger r where r.reverses_id = l.id) then 'estornada' else 'confirmada' end,
    l.source, l.created_at, l.reason, l.created_by
  from public.club_points_ledger l where l.member_id = p_member
  order by l.id desc limit least(greatest(coalesce(p_limit, 50), 1), 1000);
$$;
create or replace function public.club_statement(p_limit int default 50)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  perform public.club_settle(m.id);
  -- Justificativa e responsável são internos: ficam de fora.
  return jsonb_build_object(
    'total', (select count(*) from public.club_points_ledger where member_id = m.id),
    'items', (select coalesce(jsonb_agg(to_jsonb(s) - 'reason' - 'created_by' order by s.id desc), '[]') from public.club_statement_of(m.id, p_limit) s));
end;
$$;

/* ---------- O que o balcão chama ---------- */

-- Interna. Situação de um código, sem dado nenhum do cliente.
create or replace function public.club_counter_json(r public.club_redemptions, p_result text)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('result', p_result) || case when r.id is null then '{}'::jsonb else jsonb_build_object(
    'name', r.title, 'detail', r.detail, 'image', r.image, 'points_centi', r.points_centi, 'is_test', r.is_test,
    'closed_at', r.closed_at, 'expires_at', r.expires_at) end;
$$;
-- Interna. Acha e trava o resgate do código, devolvendo os pontos se ele já venceu.
create or replace function public.club_counter_find(p_code text)
returns public.club_redemptions language plpgsql security definer set search_path = '' as $$
declare r public.club_redemptions; v_token text := substring(coalesce(p_code, '') from '^DOPA:([0-9A-F]{32})$');
begin
  if v_token is null then return null; end if;
  select * into r from public.club_redemptions where token = v_token;
  if r.id is null then return null; end if;
  perform 1 from public.club_members where id = r.member_id for update;
  perform public.club_settle(r.member_id);
  select * into r from public.club_redemptions where id = r.id for update;
  return r;
end;
$$;
create or replace function public.club_counter_state(r public.club_redemptions)
returns text language sql stable security definer set search_path = '' as $$
  select case
    when r.id is null then 'invalido'
    when r.status = 'resgatado' then 'utilizado'
    when r.status in ('expirado', 'cancelado') then r.status
    when r.member_id = auth.uid() then 'proprio'
    when (select status from public.club_members where id = r.member_id) <> 'active' then 'bloqueado'
    when r.is_test and (select stage from public.club_settings where id = 1) <> 'private' then 'invalido'
    else 'valido' end;
$$;

create or replace function public.club_counter_check(p_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.club_redemptions;
begin
  perform public.club_counter_guard();
  r := public.club_counter_find(p_code);
  return public.club_counter_json(r, public.club_counter_state(r));
end;
$$;

-- p_key: gerada a cada leitura. Se a internet cair depois da entrega, repetir o toque confirma em vez de acusar "já utilizado".
create or replace function public.club_counter_deliver(p_code text, p_key uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_counter_guard(); r public.club_redemptions; v_state text;
begin
  if p_key is null then raise exception 'pedido_invalido'; end if;
  r := public.club_counter_find(p_code);
  if r.status = 'resgatado' and r.delivery_key = p_key and r.delivered_by = v_by then return public.club_counter_json(r, 'entregue'); end if;
  v_state := public.club_counter_state(r);
  if v_state <> 'valido' then return public.club_counter_json(r, v_state); end if;
  update public.club_redemptions set status = 'resgatado', closed_at = now(), delivered_by = v_by, delivery_key = p_key
    where id = r.id returning * into r;
  return public.club_counter_json(r, 'entregue');
end;
$$;

/* ---------- O que o administrador chama ---------- */

create or replace function public.club_manage()
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  perform public.club_settle(null);
  return jsonb_build_object(
    'minutes', (select redeem_minutes from public.club_settings where id = 1),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'menu_item_id', w.menu_item_id, 'title', w.title, 'detail', w.detail,
        'points_centi', w.points_centi, 'active', w.active, 'member_limit', w.member_limit, 'total_limit', w.total_limit, 'cost_cents', w.cost_cents,
        'delivered', (select count(*) from public.club_redemptions r where r.reward_id = w.id and r.status = 'resgatado' and not r.is_test)) order by w.points_centi, w.created_at), '[]')
      from public.club_rewards w),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'name', i.name, 'detail', coalesce(i.detail, ''), 'category', coalesce(c.name, ''),
        'price', i.price, 'price2', i.price2, 'image', coalesce(i.thumb_url, i.image_url), 'available', i.available, 'visible', i.visible) order by c.position, i.name, i.detail), '[]')
      from public.menu_items i left join public.menu_categories c on c.id = i.category_id),
    'staff', (select coalesce(jsonb_agg(jsonb_build_object('email', u.email, 'active', f.active) order by u.email), '[]')
      from public.club_staff f join auth.users u on u.id = f.user_id),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('name', btrim(r.title || ' ' || lower(r.detail)), 'member', m.name, 'status', r.status, 'points_centi', r.points_centi,
        'is_test', r.is_test, 'created_at', r.created_at, 'closed_at', r.closed_at, 'by', u.email) order by r.created_at desc), '[]')
      from (select * from public.club_redemptions order by created_at desc limit 50) r
      join public.club_members m on m.id = r.member_id left join auth.users u on u.id = r.delivered_by));
end;
$$;

-- p_id nulo cria. Mudar os pontos não muda resgates já feitos.
create or replace function public.club_manage_reward(p_id uuid, p_item uuid, p_title text, p_detail text, p_points_centi int,
  p_active boolean, p_member_limit int, p_total_limit int, p_cost_cents int)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  if p_item is null or not exists (select 1 from public.menu_items where id = p_item) then raise exception 'produto_nao_encontrado'; end if;
  if p_points_centi is null or p_points_centi not between 100 and 10000000 then raise exception 'custo_invalido'; end if;
  if p_member_limit not between 1 and 1000 or p_total_limit not between 1 and 100000 then raise exception 'limite_invalido'; end if;
  if p_cost_cents not between 0 and 1000000 then raise exception 'custo_interno_invalido'; end if;
  if length(btrim(coalesce(p_title, ''))) > 60 or length(btrim(coalesce(p_detail, ''))) > 60 then raise exception 'nome_longo'; end if;
  begin
    if p_id is null then
      insert into public.club_rewards (menu_item_id, title, detail, points_centi, active, member_limit, total_limit, cost_cents)
      values (p_item, btrim(coalesce(p_title, '')), btrim(coalesce(p_detail, '')), p_points_centi, coalesce(p_active, true), p_member_limit, p_total_limit, p_cost_cents);
    else
      update public.club_rewards set menu_item_id = p_item, title = btrim(coalesce(p_title, '')), detail = btrim(coalesce(p_detail, '')), points_centi = p_points_centi,
        active = coalesce(p_active, true), member_limit = p_member_limit, total_limit = p_total_limit, cost_cents = p_cost_cents, updated_at = now() where id = p_id;
      if not found then raise exception 'recompensa_nao_encontrada'; end if;
    end if;
  exception when unique_violation then raise exception 'produto_ja_e_recompensa';
  end;
end;
$$;

-- Vale para os próximos resgates; os códigos já gerados mantêm o prazo deles.
create or replace function public.club_manage_minutes(p_minutes int)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  if p_minutes is null or p_minutes not between 1 and 1440 then raise exception 'prazo_invalido'; end if;
  update public.club_settings set redeem_minutes = p_minutes where id = 1;
end;
$$;

-- A conta (e-mail e senha) é criada antes, em Authentication > Users.
create or replace function public.club_manage_staff(p_email text, p_active boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard(); v_user uuid;
begin
  select id into v_user from auth.users where lower(email) = lower(btrim(coalesce(p_email, ''))) and email_confirmed_at is not null;
  if v_user is null then raise exception 'conta_nao_encontrada'; end if;
  if exists (select 1 from public.menu_admins where user_id = v_user) then raise exception 'conta_ja_e_administrador'; end if;
  insert into public.club_staff (user_id, active, created_by) values (v_user, coalesce(p_active, true), v_by)
    on conflict (user_id) do update set active = excluded.active;
end;
$$;

-- Etapa 4, agora devolvendo antes o que venceu.
create or replace function public.club_team_adjust(p_member uuid, p_points_centi int, p_reason text, p_key uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard(); v_reason text := public.club_clean_reason(p_reason);
begin
  if p_key is null or coalesce(p_points_centi, 0) = 0 or abs(p_points_centi) > 1000000 then raise exception 'pontos_invalidos'; end if;
  perform 1 from public.club_members where id = p_member for update;
  if not found then raise exception 'cliente_nao_encontrado'; end if;
  perform public.club_settle(p_member);
  if not exists (select 1 from public.club_points_ledger where source = 'equipe' and source_id = p_key::text and kind = 'ajuste') then
    if p_points_centi < 0 and (public.club_wallet(p_member) ->> 'available')::int + p_points_centi < 0 then raise exception 'saldo_insuficiente'; end if;
    insert into public.club_points_ledger (member_id, kind, points_centi, source, source_id, description, reason, created_by)
    values (p_member, 'ajuste', p_points_centi, 'equipe', p_key::text, 'Ajuste da equipe', v_reason, v_by);
  end if;
  return public.club_wallet(p_member);
end;
$$;
create or replace function public.club_team_members()
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  perform public.club_settle(null);
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'phone', m.phone, 'points', public.club_wallet(m.id)) order by m.name)
    from public.club_members m), '[]');
end;
$$;
create or replace function public.club_team_statement(p_member uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  perform public.club_settle(p_member);
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('by', u.email) order by s.id desc)
    from public.club_statement_of(p_member, 200) s left join auth.users u on u.id = s.created_by), '[]');
end;
$$;

/* ---------- Valores demonstrativos ---------- */

-- Só na primeira vez. Depois disso vale o que o administrador configurar.
insert into public.club_rewards (menu_item_id, title, detail, points_centi)
select i.id, v.title, v.reward_detail, v.points * 100
from (values
  ('Coca Zero', 'Lata', '', '', 150),
  ('Carne', '', 'Espeto de carne', '', 250),
  ('Cachorro Quente', 'Simples', 'Cachorro-quente', '', 350),
  ('Batata frita', '', 'Porção de batata', 'Individual (150g)', 400),
  ('Frango do Dopa', '', '', 'Inteira (450g)', 650)
) v (item, item_detail, title, reward_detail, points)
join public.menu_items i on i.name = v.item and coalesce(i.detail, '') = v.item_detail
where not exists (select 1 from public.club_rewards);

/* ---------- Permissões ---------- */

alter table public.club_staff enable row level security;
alter table public.club_rewards enable row level security;
alter table public.club_redemptions enable row level security;
-- Sem política e sem permissão: tudo passa pelas funções, e o custo interno só sai em club_manage().
revoke all on public.club_staff, public.club_rewards, public.club_redemptions from anon, authenticated;

revoke all on function
  public.club_role(), public.club_counter_guard(), public.club_redemption_is_final(), public.club_wallet(uuid),
  public.club_give_back(uuid, text), public.club_settle(uuid), public.club_me(), public.club_redemption_json(public.club_redemptions),
  public.club_shop_items(uuid), public.club_shop(), public.club_redeem(uuid, int, uuid), public.club_redemption(uuid),
  public.club_redemption_list(int), public.club_cancel_redemption(uuid), public.club_statement_of(uuid, int), public.club_statement(int),
  public.club_counter_json(public.club_redemptions, text), public.club_counter_find(text), public.club_counter_state(public.club_redemptions),
  public.club_counter_check(text), public.club_counter_deliver(text, uuid), public.club_manage(),
  public.club_manage_reward(uuid, uuid, text, text, int, boolean, int, int, int), public.club_manage_minutes(int),
  public.club_manage_staff(text, boolean), public.club_team_adjust(uuid, int, text, uuid), public.club_team_members(), public.club_team_statement(uuid),
  public.club_test_register(text, text, date, text, boolean)
  from public, anon, authenticated;
grant execute on function
  public.club_role(), public.club_me(), public.club_shop(), public.club_redeem(uuid, int, uuid), public.club_redemption(uuid),
  public.club_redemption_list(int), public.club_cancel_redemption(uuid), public.club_statement(int),
  public.club_counter_check(text), public.club_counter_deliver(text, uuid), public.club_manage(),
  public.club_manage_reward(uuid, uuid, text, text, int, boolean, int, int, int), public.club_manage_minutes(int),
  public.club_manage_staff(text, boolean), public.club_team_adjust(uuid, int, text, uuid), public.club_team_members(), public.club_team_statement(uuid),
  public.club_test_register(text, text, date, text, boolean)
  to authenticated;
