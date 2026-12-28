-- Dopa Club: cadastro SEM código, só durante o desenvolvimento. Rode depois de club-etapa-2.sql.
-- Serve apenas para contas de menu_admins e apenas com stage = 'private'. Com stage = 'public'
-- estas funções recusam tudo. A conta de teste usa o próprio id da conta autorizada.
--
-- Antes de abrir ao público, apague tudo isto:
--   delete from public.club_members where id in (select user_id from public.menu_admins);
--   drop function public.club_test_register(text, text, date, text, boolean),
--     public.club_test_change_phone(text), public.club_test_reset(), public.club_test_guard();

create or replace function public.club_test_guard()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null
    or not exists (select 1 from public.menu_admins where user_id = auth.uid())
    or (select stage from public.club_settings where id = 1) is distinct from 'private' then
    raise exception 'teste_nao_permitido';
  end if;
end;
$$;

create or replace function public.club_test_register(p_phone text, p_name text, p_birth_date date, p_sex text, p_promos boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_test_guard();
  return public.club_create_member(p_phone, p_name, p_birth_date, p_sex, p_promos);
end;
$$;

create or replace function public.club_test_change_phone(p_phone text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare m public.club_members;
begin
  perform public.club_test_guard();
  m := public.club_current_member();
  if not public.club_valid_phone(p_phone) then raise exception 'telefone_invalido'; end if;
  begin
    update public.club_members set phone = p_phone where id = m.id returning * into m;
  exception when unique_violation then
    raise exception 'telefone_ja_cadastrado';
  end;
  return public.club_member_json(m);
end;
$$;

-- Apaga só a própria conta de teste, para refazer o cadastro.
create or replace function public.club_test_reset()
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_test_guard();
  delete from public.club_members where id = auth.uid();
end;
$$;

revoke all on function public.club_test_guard(), public.club_test_register(text, text, date, text, boolean),
  public.club_test_change_phone(text), public.club_test_reset() from public, anon, authenticated;
grant execute on function public.club_test_register(text, text, date, text, boolean),
  public.club_test_change_phone(text), public.club_test_reset() to authenticated;
