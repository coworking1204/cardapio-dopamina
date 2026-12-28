-- Dopa Club: diagnóstico TEMPORÁRIO do scanner. Rode depois de club-etapa-4.sql.
-- Passa a leitura pelas mesmas regras de club_register_scan() e desfaz tudo em seguida:
-- não grava ficha, tentativa nem pontos. Só a equipe (menu_admins) pode chamar.
-- Para remover:
--   drop function public.club_scan_diagnose(text, jsonb, text); drop function public.club_dry_scan(text, jsonb, text);

create or replace function public.club_dry_scan(p_qr text, p_ocr jsonb, p_method text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  begin
    -- Os testes não gastam nem esbarram no limite de leituras (a limpeza também é desfeita).
    delete from public.club_scan_attempts where member_id = auth.uid();
    v := public.club_register_scan(p_qr, p_ocr, p_method);
    raise exception using errcode = 'DC001', message = 'desfazer';
  exception
    when sqlstate 'DC001' then null;
    when others then v := jsonb_build_object('result', 'erro', 'error', sqlerrm, 'code', sqlstate);
  end;
  return v;
end;
$$;

create or replace function public.club_scan_diagnose(p_qr text, p_ocr jsonb, p_method text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_start timestamptz := clock_timestamp();
  v_real jsonb;
  v_rules jsonb;
  v_rest jsonb;
  v_qr text := regexp_replace(p_qr, '(Number:\s*)[0-9a-fA-F-]{36}', '\1' || gen_random_uuid()::text);
  v_now text := to_char(now() at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI');
  v_product text := left(coalesce(p_ocr ->> 'product', ''), 80);
  v_header text := public.club_plain(left(coalesce(p_ocr ->> 'header', ''), 80));
begin
  perform public.club_team_guard();
  v_real := public.club_dry_scan(p_qr, p_ocr, p_method);
  -- Outro Number: mostra as regras mesmo quando a ficha já foi registrada.
  v_rules := public.club_dry_scan(v_qr, p_ocr, p_method);
  -- Ficha rejeitada esconde os avisos menores: repete com data e nome aceitos para vê-los.
  if v_rules ->> 'result' = 'rejeitada' then
    v_rest := public.club_dry_scan(regexp_replace(v_qr, '[0-9]{2}/[0-9]{2}/[0-9]{4} [0-9]{2}:[0-9]{2}', v_now),
      p_ocr || jsonb_build_object('header', 'Dopamina Gastrobar'), p_method);
  end if;
  return jsonb_build_object(
    'result', v_real ->> 'result', 'error', coalesce(v_real ->> 'error', v_rules ->> 'error'), 'code', coalesce(v_real ->> 'code', v_rules ->> 'code'),
    'mine', v_real -> 'mine', 'rules', v_rules ->> 'result',
    'reasons', coalesce(v_rules -> 'reasons', '[]') || coalesce(v_rest -> 'reasons', '[]'),
    'now', v_now,
    'header_score', round(greatest(extensions.word_similarity('dopamina', v_header), extensions.word_similarity('gastrobar', v_header))::numeric, 2),
    'menu', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'price', c.price, 'price2', c.price2, 'score', c.score) order by c.score desc, c.full_score desc)
      from (select btrim(i.name || ' ' || coalesce(i.detail, '')) as name, i.price, i.price2,
          round(extensions.word_similarity(public.club_plain(i.name), public.club_plain(v_product))::numeric, 2) as score,
          extensions.similarity(public.club_plain(i.name || ' ' || coalesce(i.detail, '')), public.club_plain(v_product)) as full_score
        from public.menu_items i where length(public.club_plain(v_product)) >= 2 order by 4 desc, 5 desc limit 3) c), '[]'),
    'ms', round(extract(epoch from clock_timestamp() - v_start) * 1000));
end;
$$;

revoke all on function public.club_dry_scan(text, jsonb, text), public.club_scan_diagnose(text, jsonb, text) from public, anon, authenticated;
grant execute on function public.club_scan_diagnose(text, jsonb, text) to authenticated;
