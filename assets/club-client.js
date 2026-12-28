import { createClient } from 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.119.0/+esm';
import { SUPABASE_URL, SUPABASE_KEY } from './config.js?v=202612280404';

// Conexão com login por conta, separada da conexão do cardápio (que não tem login).
// A sessão guardada no aparelho só diz ao banco quem está pedindo; quem decide se a pessoa
// pode ver é o banco, a cada pedido (supabase/club-etapa-1.sql).
export const club = createClient(SUPABASE_URL, SUPABASE_KEY, {
  auth: { storageKey: 'dopa-club-auth', persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
});

export async function hasClubAccess() {
  const { data, error } = await club.rpc('club_access');
  if (error) throw error;
  return data === true;
}

export async function loadClubFiles() {
  const { data, error } = await club.from('club_files').select('name,content');
  if (error) throw error;
  return Object.fromEntries(data.map((file) => [file.name, file.content]));
}

// Conta do cliente do Dopa Club (telefone + código). Sessão separada de propósito: entrar como
// cliente não dá o acesso privado acima, e sair de uma não encerra a outra.
export const createMemberClient = () => createClient(SUPABASE_URL, SUPABASE_KEY, {
  auth: { storageKey: 'dopa-club-cliente', persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
});
