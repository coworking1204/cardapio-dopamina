import { h } from './shared.js?v=202612280439';
import { club, createMemberClient, hasClubAccess, loadClubFiles } from './club-client.js?v=202612280439';

// Porta de entrada: esta página pública só tem o login. A tela em si vem do banco.
const root = document.getElementById('club-root');
const login = document.getElementById('login');
const form = document.getElementById('login-form');
const message = document.getElementById('login-message');
const button = form.querySelector('button');

function showLogin(text = '') {
  root.replaceChildren();
  login.hidden = false;
  message.textContent = text;
}

async function signOut() {
  await club.auth.signOut({ scope: 'local' });
  location.reload();
}

async function open() {
  if (!(await hasClubAccess())) return false;
  const files = await loadClubFiles();
  if (!files['club.js']) throw new Error('Arquivos da tela não encontrados');
  // Cada arquivo .js do banco vira um módulo; a tela pede os outros quando precisa.
  const load = async (name) => {
    const url = URL.createObjectURL(new Blob([files[name]], { type: 'text/javascript' }));
    try { return await import(url); } finally { URL.revokeObjectURL(url); }
  };
  document.head.append(h('style', {}, files['club.css']));
  const { mount } = await load('club.js');
  login.hidden = true;
  await mount(root, {
    h, load, data: JSON.parse(files['demo.json']), menuHref: '../', tatu: '../assets/tatu.webp',
    member: createMemberClient(), owner: club, onSignOut: signOut,
  });
  return true;
}

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  button.disabled = true;
  message.textContent = '';
  try {
    const { error } = await club.auth.signInWithPassword({ email: form.email.value.trim(), password: form.password.value });
    form.password.value = '';
    if (error) {
      message.textContent = error.status === 400 ? 'E-mail ou senha incorretos.' : 'Não foi possível entrar agora. Tente de novo em instantes.';
    } else if (!(await open())) {
      await club.auth.signOut({ scope: 'local' });
      message.textContent = 'Esta conta não tem acesso.';
    }
  } catch (error) {
    console.error(error);
    message.textContent = 'Não foi possível abrir. Verifique a internet e tente de novo.';
  }
  button.disabled = false;
});

try {
  if (!(await open())) showLogin();
} catch (error) {
  console.error(error);
  showLogin('Não foi possível conectar. Verifique a internet e recarregue.');
}
