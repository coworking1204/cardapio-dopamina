-- Dopa Club, etapa 3: fichas escaneadas. Rode depois de club-etapa-2.sql e club-teste-sem-codigo.sql.
--
-- O celular lê o QR Code e o texto, mas quem decide é este arquivo. Mesmo assim, o que chega
-- aqui foi lido no aparelho do cliente e pode ser inventado: por isso o melhor status que uma
-- leitura alcança é 'lida'. 'confirmada' exige uma prova de fora (Megauê ou equipe) e nenhuma
-- função daqui a concede. Nenhuma foto é enviada nem guardada, e nada aqui credita pontos.
create extension if not exists pg_trgm with schema extensions;

-- Eventos da Megauê que são do Dopamina. O número pode mudar quando criarem outro evento:
--   insert into public.club_ticket_events (event_id, name) values (NNN, 'Dopamina Gastrobar | Mes 1');
create table if not exists public.club_ticket_events (
  event_id bigint primary key,
  name text not null,
  created_at timestamptz not null default now()
);
insert into public.club_ticket_events (event_id, name) values (483, 'Dopamina Gastrobar | Mes 12') on conflict do nothing;

create table if not exists public.club_tickets (
  id uuid primary key default gen_random_uuid(),
  ticket_uuid uuid not null,
  locator text not null check (locator ~ '^[A-Z0-9]{6,12}$'),
  event_id bigint not null,
  -- Se a conta for apagada, a ficha continua usada.
  member_id uuid references public.club_members (id) on delete set null,
  establishment text not null default '' check (length(establishment) <= 80),
  product text not null default '' check (length(product) <= 80),
  menu_item_id uuid references public.menu_items (id) on delete set null,
  value_cents int check (value_cents > 0 and value_cents < 200000),
  purchased_at timestamptz not null,
  scanned_at timestamptz not null default now(),
  status text not null check (status in ('lida', 'pendente', 'confirmada', 'rejeitada')),
  reasons text[] not null default '{}',
  ocr_confidence smallint check (ocr_confidence between 0 and 100),
  read_method text not null check (read_method in ('camera', 'foto', 'galeria')),
  check (status not in ('pendente', 'rejeitada') or cardinality(reasons) > 0)
);
-- Uma ficha, um registro, seja qual for o cliente. Leitura rejeitada não "gasta" a ficha.
create unique index if not exists club_tickets_uuid_once on public.club_tickets (ticket_uuid) where status <> 'rejeitada';
create index if not exists club_tickets_member_idx on public.club_tickets (member_id, scanned_at desc);
create index if not exists club_tickets_locator_idx on public.club_tickets (locator);
create index if not exists club_tickets_item_idx on public.club_tickets (menu_item_id);

-- Toda tentativa conta para o limite, inclusive as repetidas.
create table if not exists public.club_scan_attempts (
  id bigint generated always as identity primary key,
  member_id uuid not null references public.club_members (id) on delete cascade,
  ticket_uuid uuid,
  result text not null,
  created_at timestamptz not null default now()
);
create index if not exists club_scan_attempts_member_idx on public.club_scan_attempts (member_id, created_at desc);

-- "Água", "Agua s/ gas" e "AGUA SEM GAS" viram o mesmo texto.
create or replace function public.club_plain(p text)
returns text language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(regexp_replace(regexp_replace(
    translate(lower(coalesce(p, '')), 'áàâãäéèêëíìîïóòôõöúùûüç', 'aaaaaeeeeiiiiooooouuuuc'),
    's\s*/\s*', ' sem ', 'g'), 'c\s*/\s*', ' com ', 'g'), '[^a-z0-9]+', ' ', 'g'));
$$;

-- Produto do cardápio mais parecido com o texto da ficha, e se o valor é um dos preços dele.
create or replace function public.club_match_menu(p_product text, p_cents int, p_at timestamptz)
returns table (item_id uuid, price_ok boolean) language sql stable security definer set search_path = '' as $$
  with wanted as (
    select public.club_plain(p_product) as product, p_at at time zone 'America/Sao_Paulo' as at
  ), items as (
    select i.id, i.category_id, i.price, i.price2, i.promo_price,
      extensions.word_similarity(public.club_plain(i.name), w.product) as name_score,
      extensions.similarity(public.club_plain(i.name || ' ' || coalesce(i.detail, '')), w.product) as full_score, w.at
    from public.menu_items i, wanted w where length(w.product) >= 2
  ), scored as (
    select i.*, coalesce(
      p_cents in (round(i.price * 100), round(i.price2 * 100), round(i.promo_price * 100))
      or exists (select 1 from public.menu_item_addons a where a.menu_item_id = i.id
        -- adicional sozinho ou somado ao preço do produto
        and p_cents in (round(a.price * 100), round(a.price2 * 100), round((i.price + a.price) * 100), round((i.price2 + a.price2) * 100)))
      or exists (select 1 from public.menu_promotions p where p.active and p_cents = round(p.price * 100)
        and (i.id = any (p.item_ids) or (cardinality(p.item_ids) = 0 and p.category_id = i.category_id))
        and extract(dow from i.at)::int = any (p.days) and i.at::time between p.start_time and p.end_time), false) as price_ok
    from items i where i.name_score >= 0.6
  )
  select s.id, s.price_ok from scored s order by s.price_ok desc, s.full_score + s.name_score desc limit 1;
$$;

create or replace function public.club_scan_ticket(p_qr text, p_ocr jsonb, p_method text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  m public.club_members := public.club_current_member();
  t public.club_tickets;
  old public.club_tickets;
  q text[];
  v_header text := left(coalesce(p_ocr ->> 'header', ''), 80);
  v_printed text := left(coalesce(p_ocr ->> 'locator', ''), 12);
  v_event_known boolean;
  v_is_home boolean;
  v_price_ok boolean;
  v_reject boolean := false;
  v_why text[] := '{}';
  v_result text;
begin
  -- Um pedido por vez para cada cliente: sem isso, pedidos simultâneos furariam o limite.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('club_scan:' || m.id::text, 0));
  if (select count(*) from public.club_scan_attempts where member_id = m.id and created_at > now() - interval '5 minutes') >= 40
    or (select count(*) from public.club_scan_attempts where member_id = m.id and created_at > now() - interval '1 day') >= 200 then
    return jsonb_build_object('result', 'limite');
  end if;

  q := regexp_match(left(coalesce(p_qr, ''), 400),
    '^\s*Locator:\s*([A-Za-z0-9]{6,12})\s*[,;\n]\s*Evento:\s*([0-9]{1,9})\s*[,;\n]\s*Data:\s*([0-9]{2}/[0-9]{2}/[0-9]{4} [0-9]{2}:[0-9]{2})\s*[,;\n]\s*Number:\s*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12})\s*$');
  if q is null or p_method is null or p_method not in ('camera', 'foto', 'galeria') then
    insert into public.club_scan_attempts (member_id, result) values (m.id, 'qr_invalido');
    return jsonb_build_object('result', 'qr_invalido');
  end if;

  t.ticket_uuid := q[4]::uuid;
  t.locator := upper(q[1]);
  t.event_id := q[2]::bigint;
  begin
    -- to_timestamp aceita 31/02; a volta para texto mostra se a data existe.
    t.purchased_at := to_timestamp(q[3], 'DD/MM/YYYY HH24:MI')::timestamp at time zone 'America/Sao_Paulo';
    if to_char(t.purchased_at at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') <> q[3] then raise exception 'data'; end if;
  exception when others then
    insert into public.club_scan_attempts (member_id, ticket_uuid, result) values (m.id, t.ticket_uuid, 'qr_invalido');
    return jsonb_build_object('result', 'qr_invalido');
  end;
  t.product := btrim(left(coalesce(p_ocr ->> 'product', ''), 80));
  if p_ocr ->> 'cents' ~ '^[0-9]{1,6}$' and (p_ocr ->> 'cents')::int between 1 and 199999 then t.value_cents := (p_ocr ->> 'cents')::int; end if;
  if p_ocr ->> 'confidence' ~ '^[0-9]{1,3}$' then t.ocr_confidence := least((p_ocr ->> 'confidence')::int, 100); end if;

  -- De que estabelecimento é
  v_event_known := exists (select 1 from public.club_ticket_events e where e.event_id = t.event_id);
  v_is_home := extensions.word_similarity('dopamina', public.club_plain(v_header)) >= 0.5
    or extensions.word_similarity('gastrobar', public.club_plain(v_header)) >= 0.5;
  t.establishment := case when v_is_home or (v_event_known and v_header = '') then 'Dopamina Gastrobar' else v_header end;
  if not v_event_known and not v_is_home and length(public.club_plain(v_header)) >= 5 then
    v_reject := true; v_why := v_why || 'outro_estabelecimento'::text;
  elsif not v_event_known then v_why := v_why || 'evento_novo'::text;
  elsif not v_is_home then v_why := v_why || 'estabelecimento_ilegivel'::text;
  end if;

  -- Data
  if t.purchased_at > now() + interval '10 minutes' or t.purchased_at < timestamptz '2024-01-01 00:00-03' then
    v_reject := true; v_why := v_why || 'data_impossivel'::text;
  elsif t.purchased_at < now() - interval '30 days' then v_why := v_why || 'ficha_antiga'::text;
  end if;

  -- Texto impresso
  if v_printed = 'diferente' then v_why := v_why || 'localizador_diferente'::text;
  elsif v_printed <> 'igual' then v_why := v_why || 'localizador_ilegivel'::text;
  end if;
  if length(public.club_plain(t.product)) < 2 then v_why := v_why || 'produto_ilegivel'::text; end if;
  if t.value_cents is null then v_why := v_why || 'valor_ilegivel'::text; end if;
  if length(public.club_plain(t.product)) >= 2 then
    select c.item_id, c.price_ok into t.menu_item_id, v_price_ok from public.club_match_menu(t.product, t.value_cents, t.purchased_at) c;
    if t.menu_item_id is null then v_why := v_why || 'produto_fora_do_cardapio'::text;
    elsif t.value_cents is not null and not v_price_ok then v_why := v_why || 'valor_diferente_do_cardapio'::text;
    end if;
  end if;
  if coalesce(t.ocr_confidence, 0) < 40 then v_why := v_why || 'leitura_fraca'::text; end if;

  t.id := gen_random_uuid();
  t.member_id := m.id;
  t.scanned_at := now();
  t.read_method := p_method;
  -- Rejeitada: guarda só o que rejeitou, sem os avisos menores.
  if v_reject then v_why := array(select w from unnest(v_why) w where w in ('outro_estabelecimento', 'data_impossivel')); end if;
  t.reasons := v_why;
  t.status := case when v_reject then 'rejeitada' when cardinality(v_why) > 0 then 'pendente' else 'lida' end;
  v_result := t.status;

  select * into old from public.club_tickets x where x.ticket_uuid = t.ticket_uuid and x.status <> 'rejeitada';
  if old.id is null and v_reject then
    -- Guarda uma vez só por cliente; repetir a mesma leitura ruim não enche a tabela.
    insert into public.club_tickets select t.* where not exists (
      select 1 from public.club_tickets x where x.ticket_uuid = t.ticket_uuid and x.member_id = m.id and x.status = 'rejeitada');
  elsif old.id is null then
    insert into public.club_tickets select t.*
      on conflict (ticket_uuid) where status <> 'rejeitada' do nothing;
    if not found then v_result := 'duplicada'; end if;
  elsif old.member_id = m.id and old.status = 'pendente' and t.status = 'lida' then
    -- Leitura melhor da própria ficha pendente.
    update public.club_tickets set product = t.product, menu_item_id = t.menu_item_id, value_cents = t.value_cents,
      establishment = t.establishment, status = 'lida', reasons = '{}', ocr_confidence = t.ocr_confidence, read_method = t.read_method
      where id = old.id;
  else
    v_result := 'duplicada';
  end if;

  insert into public.club_scan_attempts (member_id, ticket_uuid, result)
  values (m.id, t.ticket_uuid, case
    -- Mesmo UUID com outro localizador: sinal de que o Number não é único por ficha.
    when v_result = 'duplicada' and old.locator <> t.locator then 'duplicada_outro_localizador' else v_result end);

  if v_result = 'duplicada' then
    return jsonb_build_object('result', 'duplicada', 'mine', coalesce(old.member_id = m.id, false),
      'ticket', jsonb_build_object('uuid', t.ticket_uuid, 'purchased_at', t.purchased_at)
        || case when old.member_id = m.id then jsonb_build_object('product', old.product, 'value_cents', old.value_cents) else '{}'::jsonb end);
  end if;
  return jsonb_build_object('result', v_result, 'reasons', to_jsonb(t.reasons), 'ticket', jsonb_build_object(
    'uuid', t.ticket_uuid, 'product', t.product, 'value_cents', t.value_cents, 'purchased_at', t.purchased_at,
    -- Simulação: R$ 1,00 = 1 ponto. Nada é creditado.
    'points_estimate', coalesce(t.value_cents, 0) / 100));
end;
$$;

-- Refazer o cadastro de teste também libera as fichas de teste (club-teste-sem-codigo.sql).
create or replace function public.club_test_reset()
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_test_guard();
  delete from public.club_tickets where member_id = auth.uid();
  delete from public.club_members where id = auth.uid();
end;
$$;

/* ---------- Permissões ---------- */

alter table public.club_ticket_events enable row level security;
alter table public.club_tickets enable row level security;
alter table public.club_scan_attempts enable row level security;
revoke all on public.club_ticket_events, public.club_tickets, public.club_scan_attempts from anon, authenticated;
grant select on public.club_tickets to authenticated;
drop policy if exists "tickets_read_self" on public.club_tickets;
create policy "tickets_read_self" on public.club_tickets
  for select to authenticated using (member_id = (select auth.uid()));

revoke all on function public.club_plain(text), public.club_match_menu(text, int, timestamptz),
  public.club_scan_ticket(text, jsonb, text), public.club_test_reset() from public, anon, authenticated;
grant execute on function public.club_scan_ticket(text, jsonb, text), public.club_test_reset() to authenticated;
