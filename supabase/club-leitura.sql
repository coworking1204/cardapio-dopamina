-- Dopa Club: correções da leitura. Rode depois de club-etapa-4.sql.
-- 1. Produto que pode ser mais de um do cardápio não é escolhido sozinho: a ficha vai para
--    conferência com o motivo 'produto_ambiguo' e sem produto do cardápio ligado a ela.
-- 2. As outras regras (valor, data, estabelecimento, repetida) são as mesmas da etapa 3.

-- Sem linha: produto fora do cardápio. Com linha e item_id nulo: ambíguo.
drop function if exists public.club_match_menu(text, int, timestamptz);
create function public.club_match_menu(p_product text, p_cents int, p_at timestamptz)
returns table (item_id uuid, price_ok boolean, ambiguous boolean) language sql stable security definer set search_path = '' as $$
  with wanted as (
    select public.club_plain(p_product) as product, p_at at time zone 'America/Sao_Paulo' as at
  ), items as (
    select i.id, public.club_plain(i.name || ' ' || coalesce(i.detail, '')) as label, i.category_id, i.price, i.price2, i.promo_price,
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
  ), ranked as (
    select s.*, s.full_score + s.name_score as score from scored s
  ), best as (
    select * from ranked order by price_ok desc, score desc limit 1
  ), judged as (
    select b.*, exists (select 1 from ranked o where o.label <> b.label and (
      -- outro produto quase tão parecido quanto o escolhido, na mesma situação de preço
      (o.price_ok = b.price_ok and o.score > b.score - 0.15)
      -- o nome aponta para um produto e o preço para outro
      or (b.price_ok and not o.price_ok and o.score >= b.score + 0.3))) as unsure
    from best b
  )
  select case when not j.unsure then j.id end, j.price_ok, j.unsure from judged j;
$$;

create or replace function public.club_register_scan(p_qr text, p_ocr jsonb, p_method text)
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
  v_ambiguous boolean;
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
    select c.item_id, c.price_ok, c.ambiguous into t.menu_item_id, v_price_ok, v_ambiguous from public.club_match_menu(t.product, t.value_cents, t.purchased_at) c;
    if v_ambiguous is null then v_why := v_why || 'produto_fora_do_cardapio'::text;
    else
      if v_ambiguous then v_why := v_why || 'produto_ambiguo'::text; end if;
      if t.value_cents is not null and not v_price_ok then v_why := v_why || 'valor_diferente_do_cardapio'::text; end if;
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

revoke all on function public.club_match_menu(text, int, timestamptz), public.club_register_scan(text, jsonb, text) from public, anon, authenticated;
