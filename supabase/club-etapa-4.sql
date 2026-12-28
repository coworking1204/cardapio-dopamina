-- Dopa Club, etapa 4: pontos, extrato e confirmação das fichas pela equipe.
-- Rode depois de club-etapa-3.sql. (Rodar a etapa 3 de novo desfaz club_scan_ticket: rode esta em seguida.)
--
-- Unidades: dinheiro em centavos e pontos em CENTÉSIMOS de ponto (coluna *_centi), sempre inteiros.
-- 349 centavos -> 349 centésimos -> 3,49 pontos.
--
-- O saldo não fica gravado: é a soma de club_points_ledger, que só cresce. Ponto pendente não é
-- lançamento; é calculado das fichas que ainda não foram confirmadas.
--
-- A leitura do celular nunca credita. Só club_credit_ticket() credita, e hoje quem a chama é a
-- equipe (menu_admins). Uma futura integração com a Megauê deve chamar essa mesma função.

/* ---------- Regra de pontuação ---------- */

-- Regra nova é linha nova; vale a que estava em vigor no horário da compra. Exemplo, dobro de pontos:
--   insert into public.club_point_rules (centi_per_real, valid_from, note) values (200, '2027-02-01 00:00-03', 'dobro');
create table if not exists public.club_point_rules (
  id int generated always as identity primary key,
  centi_per_real int not null check (centi_per_real between 1 and 10000),
  valid_from timestamptz not null unique,
  note text not null default '',
  created_at timestamptz not null default now()
);
insert into public.club_point_rules (centi_per_real, valid_from, note)
values (100, '2024-01-01 00:00-03', 'R$ 1,00 = 1 ponto') on conflict (valid_from) do nothing;

create or replace function public.club_rule_at(p_at timestamptz)
returns public.club_point_rules language sql stable set search_path = '' as $$
  select r.* from public.club_point_rules r where r.valid_from <= p_at order by r.valid_from desc limit 1;
$$;
-- Arredonda para baixo quando a regra não dá um centésimo exato.
create or replace function public.club_points_for(p_cents int, p_at timestamptz)
returns int language sql stable set search_path = '' as $$
  select (coalesce(p_cents, 0)::bigint * (public.club_rule_at(p_at)).centi_per_real / 100)::int;
$$;

/* ---------- Fichas: quem conferiu ---------- */

-- 'recusada': a equipe não aceitou (a ficha fica gasta). 'estornada': compra cancelada depois de creditada.
-- 'rejeitada' continua sendo a leitura barrada na hora pelo sistema.
alter table public.club_tickets drop constraint if exists club_tickets_status_check;
alter table public.club_tickets add constraint club_tickets_status_check
  check (status in ('lida', 'pendente', 'confirmada', 'rejeitada', 'recusada', 'estornada'));
alter table public.club_tickets
  add column if not exists read_product text,
  add column if not exists read_value_cents int,
  add column if not exists reviewed_by uuid,
  add column if not exists reviewed_at timestamptz,
  add column if not exists review_note text;

-- Ficha que já virou pontos não muda mais; só pode ser estornada.
create or replace function public.club_ticket_is_final()
returns trigger language plpgsql set search_path = '' as $$
begin
  if old.status in ('confirmada', 'estornada')
    and (not (new.status = old.status or (old.status = 'confirmada' and new.status = 'estornada'))
      or (new.ticket_uuid, new.value_cents, new.purchased_at) is distinct from (old.ticket_uuid, old.value_cents, old.purchased_at)
      or (new.member_id is distinct from old.member_id and new.member_id is not null)) then
    raise exception 'ficha_ja_finalizada';
  end if;
  return new;
end;
$$;
drop trigger if exists club_ticket_final on public.club_tickets;
create trigger club_ticket_final before update on public.club_tickets
  for each row execute function public.club_ticket_is_final();

/* ---------- Extrato ---------- */

do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'club_points_ledger' and column_name = 'points') then
    if exists (select 1 from public.club_points_ledger) then raise exception 'extrato_nao_esta_vazio'; end if;
    alter table public.club_points_ledger rename column points to points_centi;
    alter table public.club_points_ledger rename column note to description;
    alter table public.club_points_ledger drop constraint club_points_sign, drop constraint club_points_ledger_kind_check;
  end if;
end;
$$;
alter table public.club_points_ledger
  add column if not exists ticket_id uuid references public.club_tickets (id) on delete restrict,
  add column if not exists reverses_id bigint references public.club_points_ledger (id) on delete restrict,
  add column if not exists rule_id int references public.club_point_rules (id) on delete restrict,
  add column if not exists reason text not null default '';

-- Já em uso: consumo, estorno, ajuste. Os outros esperam as próximas etapas.
alter table public.club_points_ledger drop constraint if exists club_ledger_kind, drop constraint if exists club_ledger_shape;
alter table public.club_points_ledger
  add constraint club_ledger_kind check (kind in ('consumo', 'promocional', 'aniversario', 'indicacao', 'resgate', 'estorno', 'ajuste')),
  add constraint club_ledger_shape check (case kind
    when 'consumo' then points_centi > 0 and ticket_id is not null and rule_id is not null
    when 'resgate' then points_centi < 0
    when 'estorno' then points_centi <> 0 and reverses_id is not null and created_by is not null and length(btrim(reason)) >= 5
    when 'ajuste' then points_centi <> 0 and created_by is not null and length(btrim(reason)) >= 5
    else points_centi > 0 end);
-- Uma ficha gera um crédito, e um lançamento só é estornado uma vez.
create unique index if not exists club_ledger_one_credit on public.club_points_ledger (ticket_id) where kind = 'consumo';
create unique index if not exists club_ledger_one_refund on public.club_points_ledger (reverses_id);
create index if not exists club_ledger_ticket_idx on public.club_points_ledger (ticket_id);
create index if not exists club_ledger_rule_idx on public.club_points_ledger (rule_id);

/* ---------- Contas internas ---------- */

-- Carteira. available = earned - redeemed - refunded + adjusted, sempre.
create or replace function public.club_wallet(p_member uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
      'available', coalesce(sum(l.points_centi), 0),
      'earned', coalesce(sum(l.points_centi) filter (where l.kind in ('consumo', 'promocional', 'aniversario', 'indicacao')), 0),
      'redeemed', coalesce(-sum(l.points_centi) filter (where l.kind = 'resgate'), 0),
      'refunded', coalesce(-sum(l.points_centi) filter (where l.kind = 'estorno'), 0),
      'adjusted', coalesce(sum(l.points_centi) filter (where l.kind = 'ajuste'), 0))
    || (select jsonb_build_object(
      'pending', coalesce(sum(public.club_points_for(t.value_cents, t.purchased_at)) filter (where t.status in ('lida', 'pendente')), 0),
      'pending_count', count(*) filter (where t.status in ('lida', 'pendente')),
      'spent_cents', coalesce(sum(t.value_cents) filter (where t.status = 'confirmada'), 0))
      from public.club_tickets t where t.member_id = p_member)
  from public.club_points_ledger l where l.member_id = p_member;
$$;

create or replace function public.club_member_json(m public.club_members)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'name', m.name, 'phone', m.phone, 'birth_date', m.birth_date, 'sex', m.sex,
    'promos_ok', m.promos_ok, 'birthday_ok', m.birthday_ok, 'created_at', m.created_at,
    'points', public.club_wallet(m.id));
$$;

-- Uma ficha do jeito que a tela mostra: nome e foto do cardápio quando o produto foi reconhecido.
create or replace function public.club_ticket_json(t public.club_tickets)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', t.id, 'uuid', t.ticket_uuid, 'status', t.status, 'reasons', to_jsonb(t.reasons),
    'product', case when i.id is not null and not 'valor_diferente_do_cardapio' = any (t.reasons)
      then btrim(i.name || ' ' || lower(coalesce(i.detail, ''))) else t.product end,
    'image', case when not 'valor_diferente_do_cardapio' = any (t.reasons) then coalesce(i.thumb_url, i.image_url) end,
    'value_cents', t.value_cents, 'purchased_at', t.purchased_at, 'scanned_at', t.scanned_at,
    'points_centi', case when t.status in ('rejeitada', 'recusada') then 0 else coalesce(
      (select l.points_centi from public.club_points_ledger l where l.ticket_id = t.id and l.kind = 'consumo'),
      public.club_points_for(t.value_cents, t.purchased_at)) end)
  from (select 1) one left join public.menu_items i on i.id = t.menu_item_id;
$$;

/* ---------- Crédito: o único caminho de uma ficha para o saldo ---------- */

-- Interna. p_by = quem confirmou; p_source = de onde veio a confirmação ('equipe'; no futuro, 'megaue').
create or replace function public.club_credit_ticket(p_ticket uuid, p_cents int, p_product text, p_by uuid, p_source text)
returns public.club_tickets language plpgsql security definer set search_path = '' as $$
declare
  t public.club_tickets;
  r public.club_point_rules;
  v_product text := btrim(left(coalesce(p_product, ''), 80));
  v_item uuid;
begin
  -- A trava faz a segunda confirmação simultânea esperar e encontrar a ficha já confirmada.
  select * into t from public.club_tickets where id = p_ticket for update;
  if t.id is null then raise exception 'ficha_nao_encontrada'; end if;
  if t.status = 'confirmada' then raise exception 'ficha_ja_confirmada'; end if;
  if t.status not in ('lida', 'pendente', 'recusada') then raise exception 'ficha_nao_pode_ser_confirmada'; end if;
  if t.member_id is null then raise exception 'ficha_sem_cliente'; end if;
  if p_cents is null or p_cents not between 1 and 199999 then raise exception 'valor_invalido'; end if;
  if length(public.club_plain(v_product)) < 2 then raise exception 'produto_invalido'; end if;
  perform 1 from public.club_members where id = t.member_id for update;

  select c.item_id into v_item from public.club_match_menu(v_product, p_cents, t.purchased_at) c;
  r := public.club_rule_at(t.purchased_at);
  update public.club_tickets set status = 'confirmada', reasons = '{}',
    read_product = coalesce(read_product, product), read_value_cents = coalesce(read_value_cents, value_cents),
    product = v_product, value_cents = p_cents, menu_item_id = v_item,
    reviewed_by = p_by, reviewed_at = now(), review_note = null
    where id = t.id returning * into t;
  insert into public.club_points_ledger (member_id, ticket_id, kind, points_centi, rule_id, source, source_id, description, created_by)
  values (t.member_id, t.id, 'consumo', public.club_points_for(p_cents, t.purchased_at), r.id, p_source, t.id::text,
    public.club_ticket_json(t) ->> 'product', p_by);
  return t;
end;
$$;

/* ---------- O que o cliente chama ---------- */

-- A leitura continua sendo a da etapa 3, agora interna; aqui a resposta ganha pontos e saldo.
do $$
begin
  if to_regprocedure('public.club_register_scan(text, jsonb, text)') is null then
    alter function public.club_scan_ticket(text, jsonb, text) rename to club_register_scan;
  end if;
end;
$$;
create or replace function public.club_scan_ticket(p_qr text, p_ocr jsonb, p_method text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r jsonb := public.club_register_scan(p_qr, p_ocr, p_method);
  t public.club_tickets;
begin
  if r -> 'ticket' ->> 'uuid' is null or r ->> 'result' = 'rejeitada' then return r; end if;
  select * into t from public.club_tickets x
    where x.ticket_uuid = (r -> 'ticket' ->> 'uuid')::uuid and x.member_id = auth.uid() and x.status <> 'rejeitada';
  if t.id is null then return r; end if;
  return r || jsonb_build_object('ticket', public.club_ticket_json(t), 'points', public.club_wallet(auth.uid()));
end;
$$;

-- Fichas do período (data da compra) e indicadores só das confirmadas.
create or replace function public.club_history(p_from date default null, p_to date default null, p_limit int default 60)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  m public.club_members := public.club_current_member();
  v_from timestamptz := coalesce(p_from::timestamp at time zone 'America/Sao_Paulo', '-infinity');
  v_to timestamptz := coalesce((p_to + 1)::timestamp at time zone 'America/Sao_Paulo', 'infinity');
begin
  return (
    with mine as (
      select t.* from public.club_tickets t where t.member_id = m.id and t.purchased_at >= v_from and t.purchased_at < v_to
    ), good as (
      select t.*, public.club_ticket_json(t) as j from public.club_tickets t join mine using (id) where t.status = 'confirmada'
    )
    select jsonb_build_object(
      'total', (select count(*) from mine),
      'items', coalesce((select jsonb_agg(public.club_ticket_json(t) order by t.purchased_at desc, t.scanned_at desc)
        from public.club_tickets t where t.id in (
          select id from mine order by purchased_at desc, scanned_at desc limit least(greatest(coalesce(p_limit, 60), 1), 1000))), '[]'),
      'spent_cents', (select coalesce(sum(value_cents), 0) from good),
      'count', (select count(*) from good),
      'points_centi', (select coalesce(sum((j ->> 'points_centi')::int), 0) from good),
      'favorite', (select jsonb_build_object('product', min(j ->> 'product'), 'image', min(j ->> 'image'), 'count', count(*))
        from good group by coalesce(menu_item_id::text, public.club_plain(product)) order by count(*) desc, sum(value_cents) desc, max(purchased_at) desc limit 1)));
end;
$$;

-- Extrato: cada linha com o saldo depois dela, para dar para conferir a conta.
create or replace function public.club_statement_of(p_member uuid, p_limit int)
returns table (id bigint, ticket_id uuid, kind text, points_centi int, balance_centi bigint, description text, status text,
  source text, created_at timestamptz, reason text, created_by uuid)
language sql stable security definer set search_path = '' as $$
  select l.id, l.ticket_id, l.kind, l.points_centi, sum(l.points_centi) over (order by l.id), l.description,
    case when exists (select 1 from public.club_points_ledger r where r.reverses_id = l.id) then 'estornada' else 'confirmada' end,
    l.source, l.created_at, l.reason, l.created_by
  from public.club_points_ledger l where l.member_id = p_member
  order by l.id desc limit least(greatest(coalesce(p_limit, 50), 1), 1000);
$$;
create or replace function public.club_statement(p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare m public.club_members := public.club_current_member();
begin
  -- Justificativa e responsável são internos: ficam de fora.
  return jsonb_build_object(
    'total', (select count(*) from public.club_points_ledger where member_id = m.id),
    'items', (select coalesce(jsonb_agg(to_jsonb(s) - 'reason' - 'created_by' order by s.id desc), '[]') from public.club_statement_of(m.id, p_limit) s));
end;
$$;

/* ---------- O que a equipe chama ---------- */

create or replace function public.club_is_team()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.menu_admins where user_id = auth.uid())
    and coalesce((select stage from public.club_settings where id = 1), 'off') <> 'off';
$$;
create or replace function public.club_team_guard()
returns uuid language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.club_is_team() then raise exception 'so_para_a_equipe'; end if;
  return auth.uid();
end;
$$;
create or replace function public.club_clean_reason(p_reason text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := regexp_replace(btrim(coalesce(p_reason, '')), '\s+', ' ', 'g');
begin
  if length(v) not between 5 and 300 then raise exception 'justificativa_invalida'; end if;
  return v;
end;
$$;

-- p_group: 'abertas', 'confirmadas' ou 'encerradas'.
create or replace function public.club_team_tickets(p_group text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_status text[] := case p_group when 'abertas' then array['lida', 'pendente'] when 'confirmadas' then array['confirmada'] else array['recusada', 'estornada'] end;
begin
  perform public.club_team_guard();
  return coalesce((
    select jsonb_agg(public.club_ticket_json(t) || jsonb_build_object(
      'member', x.name, 'phone', x.phone, 'locator', t.locator, 'event', t.event_id, 'confidence', t.ocr_confidence,
      'printed', coalesce(t.read_product, t.product), 'read_value_cents', coalesce(t.read_value_cents, t.value_cents),
      'review_note', t.review_note, 'reviewed_at', t.reviewed_at) order by t.scanned_at desc)
    from (select * from public.club_tickets where status = any (v_status) order by scanned_at desc limit 100) q
    join public.club_tickets t on t.id = q.id left join public.club_members x on x.id = t.member_id), '[]');
end;
$$;

create or replace function public.club_team_confirm(p_ticket uuid, p_cents int, p_product text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard();
begin
  return public.club_ticket_json(public.club_credit_ticket(p_ticket, p_cents, p_product, v_by, 'equipe'));
end;
$$;

create or replace function public.club_team_refuse(p_ticket uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard(); v_reason text := public.club_clean_reason(p_reason);
begin
  update public.club_tickets set status = 'recusada', reviewed_by = v_by, reviewed_at = now(), review_note = v_reason
    where id = p_ticket and status in ('lida', 'pendente');
  if not found then raise exception 'ficha_nao_pode_ser_recusada'; end if;
end;
$$;

-- Compra cancelada: lança o contrário do crédito. O saldo pode ficar negativo se os pontos já foram usados.
create or replace function public.club_team_refund(p_ticket uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard(); v_reason text := public.club_clean_reason(p_reason); t public.club_tickets; l public.club_points_ledger;
begin
  select * into t from public.club_tickets where id = p_ticket for update;
  if t.id is null or t.status <> 'confirmada' then raise exception 'ficha_nao_pode_ser_estornada'; end if;
  perform 1 from public.club_members where id = t.member_id for update;
  select * into strict l from public.club_points_ledger where ticket_id = t.id and kind = 'consumo';
  insert into public.club_points_ledger (member_id, ticket_id, kind, points_centi, reverses_id, source, source_id, description, reason, created_by)
  values (l.member_id, t.id, 'estorno', -l.points_centi, l.id, 'equipe', l.id::text, l.description, v_reason, v_by);
  update public.club_tickets set status = 'estornada', reviewed_by = v_by, reviewed_at = now(), review_note = v_reason where id = t.id;
end;
$$;

-- p_key: gerada pela tela a cada formulário aberto. Tocar duas vezes no botão não lança duas vezes.
create or replace function public.club_team_adjust(p_member uuid, p_points_centi int, p_reason text, p_key uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_by uuid := public.club_team_guard(); v_reason text := public.club_clean_reason(p_reason);
begin
  if p_key is null or coalesce(p_points_centi, 0) = 0 or abs(p_points_centi) > 1000000 then raise exception 'pontos_invalidos'; end if;
  perform 1 from public.club_members where id = p_member for update;
  if not found then raise exception 'cliente_nao_encontrado'; end if;
  if not exists (select 1 from public.club_points_ledger where source = 'equipe' and source_id = p_key::text and kind = 'ajuste') then
    if p_points_centi < 0 and (public.club_wallet(p_member) ->> 'available')::int + p_points_centi < 0 then raise exception 'saldo_insuficiente'; end if;
    insert into public.club_points_ledger (member_id, kind, points_centi, source, source_id, description, reason, created_by)
    values (p_member, 'ajuste', p_points_centi, 'equipe', p_key::text, 'Ajuste da equipe', v_reason, v_by);
  end if;
  return public.club_wallet(p_member);
end;
$$;

create or replace function public.club_team_members()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'phone', m.phone, 'points', public.club_wallet(m.id)) order by m.name)
    from public.club_members m), '[]');
end;
$$;
create or replace function public.club_team_statement(p_member uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.club_team_guard();
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('by', u.email) order by s.id desc)
    from public.club_statement_of(p_member, 200) s left join auth.users u on u.id = s.created_by), '[]');
end;
$$;

-- Conta de teste com extrato não é apagada: lançamento não se apaga.
create or replace function public.club_test_reset()
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_test_guard();
  if exists (select 1 from public.club_points_ledger where member_id = auth.uid()) then raise exception 'conta_com_extrato'; end if;
  delete from public.club_tickets where member_id = auth.uid();
  delete from public.club_members where id = auth.uid();
end;
$$;

/* ---------- Permissões ---------- */

alter table public.club_point_rules enable row level security;
revoke all on public.club_point_rules, public.club_tickets, public.club_points_ledger from anon, authenticated;
-- O cliente lê só as próprias linhas (políticas das etapas 2 e 3) e só as colunas que são dele.
grant select (id, ticket_uuid, locator, event_id, member_id, establishment, product, menu_item_id, value_cents, purchased_at,
  scanned_at, status, reasons, ocr_confidence, read_method) on public.club_tickets to authenticated;
grant select (id, member_id, ticket_id, kind, points_centi, reverses_id, description, source, created_at) on public.club_points_ledger to authenticated;

revoke all on function
  public.club_rule_at(timestamptz), public.club_points_for(int, timestamptz), public.club_ticket_is_final(),
  public.club_wallet(uuid), public.club_member_json(public.club_members), public.club_ticket_json(public.club_tickets),
  public.club_credit_ticket(uuid, int, text, uuid, text), public.club_register_scan(text, jsonb, text),
  public.club_scan_ticket(text, jsonb, text), public.club_history(date, date, int), public.club_statement_of(uuid, int),
  public.club_statement(int), public.club_is_team(), public.club_team_guard(), public.club_clean_reason(text),
  public.club_team_tickets(text), public.club_team_confirm(uuid, int, text), public.club_team_refuse(uuid, text),
  public.club_team_refund(uuid, text), public.club_team_adjust(uuid, int, text, uuid), public.club_team_members(),
  public.club_team_statement(uuid), public.club_test_reset()
  from public, anon, authenticated;
grant execute on function
  public.club_scan_ticket(text, jsonb, text), public.club_history(date, date, int), public.club_statement(int),
  public.club_is_team(), public.club_team_tickets(text), public.club_team_confirm(uuid, int, text),
  public.club_team_refuse(uuid, text), public.club_team_refund(uuid, text), public.club_team_adjust(uuid, int, text, uuid),
  public.club_team_members(), public.club_team_statement(uuid), public.club_test_reset()
  to authenticated;
