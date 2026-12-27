import {
  fetchMenu, formatPrice, slugify, h, BADGES,
  barNow, promotionStatus, promotionAppliesTo, formatCountdown, formatTime, comparePromotions,
} from './shared.js?v=202612272259';

const els = {
  barName: document.getElementById('bar-name'),
  tagline: document.getElementById('tagline'),
  notice: document.getElementById('notice'),
  tabs: document.getElementById('tabs'),
  panel: document.getElementById('panel'),
  promos: document.getElementById('promo-banner'),
};

let sections = [];
let firstLoad = true;
let activeSlug = decodeURIComponent(location.hash.slice(1));
let tabScrollFrame = 0;
let tabScrollTimer = 0;
let ignoreTabScrollUntil = 0;

const CACHE_KEY = 'menu-cache-v1';
let lastJson = '';

let currentMenu = null;
let activePromoKey = '';

function show(menu) {
  currentMenu = menu;
  const { settings, categories, subcategories = [], items } = menu;
  const now = barNow();
  const running = (menu.promotions ?? []).filter((p) => promotionStatus(p, now).active);
  activePromoKey = running.map((p) => p.id).join();

  sections = categories
    .filter((c) => c.visible)
    .map((c) => ({
      ...c,
      slug: slugify(c.name),
      subcategories: subcategories
        .filter((s) => s.category_id === c.id && s.visible)
        .sort((a, b) => a.position - b.position),
      items: items
        .filter((i) => i.category_id === c.id && i.visible)
        .map((i) => withPromotions(i, running))
        // Esgotados vão para o fim somente na exibição. A posição salva continua intacta,
        // então o item volta ao lugar original assim que ficar disponível novamente.
        .sort((a, b) => Number(b.available) - Number(a.available) || a.position - b.position),
    }))
    .filter((c) => c.items.length > 0);
  renderHeader(settings);
  renderTabs();
  renderPanel(firstLoad);
  renderPromoBanner();
  firstLoad = false;
}

// Aplica a promoção programada que estiver valendo agora (fica com o menor preço, se houver mais de uma).
function withPromotions(item, running) {
  if (item.price === null) return item;
  const scheduled = running.filter((p) => promotionAppliesTo(p, item));
  const prices = scheduled.map((p) => Number(p.price));
  if (item.promo_price !== null) prices.push(Number(item.promo_price));
  const best = Math.min(...prices);
  if (!(best < Number(item.price))) return item;
  return { ...item, promo_price: best, badge: scheduled.length ? 'promo' : (item.badge || 'promo') };
}

/* ---------- Faixa de promoções com cronômetro ---------- */

function promoTarget(promo) {
  const category = currentMenu.categories.find((c) => c.id === promo.category_id);
  const name = category?.name ?? '';
  // Evita concordância errada ("Todos os cervejas"): usa o nome da aba como está
  return promo.item_ids ? `${name}: itens selecionados` : name;
}

const promoTrack = document.getElementById('promo-track');
const promoDots = document.getElementById('promo-dots');
let bannerKey = '';
let bannerIndex = 0;
let pausedUntil = 0;

function currentPromos() {
  const now = barNow();
  const visible = new Set(sections.map((s) => s.id));
  return (currentMenu.promotions ?? [])
    .filter((p) => visible.has(p.category_id))
    .map((p) => ({ promo: p, status: promotionStatus(p, now) }))
    .filter(({ status }) => status.active || status.startsIn !== undefined)
    .sort((a, b) => comparePromotions(a.promo, b.promo));
}

const promoTagText = (promo, status) =>
  status.active ? 'Promoção agora' : `Hoje das ${formatTime(promo.start_time)} às ${formatTime(promo.end_time)}`;

// Monta os cards só quando a lista muda; a cada segundo atualiza apenas os cronômetros,
// para não atrapalhar quem está arrastando o carrossel.
function renderPromoBanner() {
  if (!currentMenu) return;
  const promos = currentPromos();
  // Inclui todo conteúdo visível do card. Assim, uma edição de nome, preço,
  // horário, itens ou imagem recebida pelo Realtime reconstrói o banner na hora.
  const key = JSON.stringify(promos.map(({ promo, status }) => ({
    id: promo.id,
    active: status.active,
    name: promo.name,
    price: promo.price,
    start_time: promo.start_time,
    end_time: promo.end_time,
    category_id: promo.category_id,
    target: promoTarget(promo),
    item_ids: promo.item_ids,
    image_url: promo.image_url,
  })));
  els.promos.hidden = promos.length === 0;

  if (key !== bannerKey) {
    bannerKey = key;
    promoTrack.replaceChildren(...promos.map(({ promo, status }) => {
      const slug = sections.find((s) => s.id === promo.category_id)?.slug;
      return h('button', {
        type: 'button',
        class: `promo-card${status.active ? ' is-live' : ''}${promo.image_url ? ' has-image' : ''}`,
        dataset: { id: promo.id },
        style: promo.image_url ? `--promo-image: url(${JSON.stringify(promo.image_url)})` : null,
        onclick: () => slug && select(slug),
      },
        h('span', { class: 'promo-tag' }, promoTagText(promo, status)),
        h('span', { class: 'promo-name' }, promo.name),
        h('span', { class: 'promo-offer' }, `${promoTarget(promo)} por ${formatPrice(promo.price)}`),
        h('span', { class: 'promo-timer' },
          status.active ? 'termina em ' : 'começa em ',
          h('strong', { class: 'promo-clock' }, '')),
      );
    }));
    promoDots.hidden = promos.length < 2;
    promoDots.replaceChildren(...promos.map(() => h('span', { class: 'dot' })));
    bannerIndex = Math.min(bannerIndex, Math.max(0, promos.length - 1));
    scrollToPromo(bannerIndex, false);
  }

  promos.forEach(({ promo, status }) => {
    const clock = promoTrack.querySelector(`[data-id="${promo.id}"] .promo-clock`);
    if (clock) {
      const nextText = formatCountdown(status.active ? status.endsIn : status.startsIn);
      if (clock.textContent !== nextText) {
        clock.textContent = nextText;
        pulsePromoClock(clock);
      }
    }
  });
  updateDots();
}

// O Safari do iPhone pode pausar animações CSS contínuas. Disparar um pulso curto
// junto com a troca do segundo mantém o efeito sincronizado e confiável no iOS.
function pulsePromoClock(clock) {
  if (typeof clock.animate === 'function') {
    clock.getAnimations?.().forEach((animation) => animation.cancel());
    clock.animate(
      [{ opacity: 1 }, { opacity: 0.62 }, { opacity: 1 }],
      { duration: 460, easing: 'ease-in-out' },
    );
    return;
  }
  clock.classList.remove('is-ticking');
  void clock.offsetWidth;
  clock.classList.add('is-ticking');
}

function promoStep() {
  const card = promoTrack.firstElementChild;
  if (!card) return 0;
  return card.offsetWidth + parseFloat(getComputedStyle(promoTrack).columnGap || 0);
}

function scrollToPromo(index, smooth = true) {
  const step = promoStep();
  if (!step) return;
  const left = Math.min(index * step, promoTrack.scrollWidth - promoTrack.clientWidth);
  if (smooth) slideTo(left);
  else promoTrack.scrollLeft = left;
}

// Deslize próprio (não depende do "smooth" do navegador, que no iPhone costuma pular direto).
// Durante a animação o encaixe fica desligado, senão ele puxa o card antes da hora.
let slideFrame = 0;
const ease = (t) => (t < 0.5 ? 4 * t * t * t : 1 - (-2 * t + 2) ** 3 / 2);

function slideTo(left, duration = 900) {
  stopSlide();
  const from = promoTrack.scrollLeft;
  const start = performance.now();
  promoTrack.style.scrollSnapType = 'none';
  const frame = (now) => {
    const t = Math.min(1, (now - start) / duration);
    promoTrack.scrollLeft = from + (left - from) * ease(t);
    if (t < 1) slideFrame = requestAnimationFrame(frame);
    else stopSlide();
  };
  slideFrame = requestAnimationFrame(frame);
}

function stopSlide() {
  cancelAnimationFrame(slideFrame);
  slideFrame = 0;
  promoTrack.style.scrollSnapType = '';
}

function updateDots() {
  [...promoDots.children].forEach((dot, i) => dot.classList.toggle('is-active', i === bannerIndex));
}

promoTrack.addEventListener('scroll', () => {
  const step = promoStep();
  if (!step) return;
  bannerIndex = Math.min(promoTrack.children.length - 1, Math.round(promoTrack.scrollLeft / step));
  updateDots();
}, { passive: true });

// Se a pessoa mexer no carrossel, a troca automática espera um pouco
for (const type of ['pointerdown', 'touchstart', 'wheel']) {
  promoTrack.addEventListener(type, () => {
    pausedUntil = Date.now() + 10000;
    if (slideFrame) stopSlide(); // o dedo manda: interrompe o deslize automático
  }, { passive: true });
}

// Troca de card a cada 5 segundos; depois do último volta para o primeiro
setInterval(() => {
  const count = promoTrack.children.length;
  if (count < 2 || els.promos.hidden || document.hidden || Date.now() < pausedUntil) return;
  bannerIndex = (bannerIndex + 1) % count;
  scrollToPromo(bannerIndex);
  updateDots();
}, 5000);

// A cada segundo: atualiza os cronômetros e, quando uma promoção começa ou acaba, os preços.
setInterval(() => {
  if (!currentMenu || document.hidden) return;
  const now = barNow();
  const key = (currentMenu.promotions ?? []).filter((p) => promotionStatus(p, now).active).map((p) => p.id).join();
  if (key !== activePromoKey) {
    show(currentMenu);
    return;
  }
  renderPromoBanner();
}, 1000);

async function load() {
  try {
    const menu = await fetchMenu();
    const json = JSON.stringify(menu);
    if (json === lastJson) return; // nada mudou desde o que já está na tela
    lastJson = json;
    show(menu);
    try {
      localStorage.setItem(CACHE_KEY, json);
    } catch {}
  } catch (error) {
    console.error(error);
    if (!sections.length) {
      els.panel.replaceChildren(h('p', { class: 'state' }, 'Não foi possível carregar o cardápio. Verifique sua conexão e recarregue a página.'));
    }
  }
}

// Na volta ao cardápio, mostra na hora a última versão guardada neste celular e atualiza em seguida.
function showCached() {
  try {
    const json = localStorage.getItem(CACHE_KEY);
    if (!json) return;
    lastJson = json;
    show(JSON.parse(json));
  } catch {}
}

function renderHeader(settings) {
  const name = settings.bar_name || 'Dopamina Gastrobar';
  renderBrandName(name);
  document.title = `Cardápio ${name} | Uberaba - MG`;
  els.tagline.textContent = settings.tagline || '';
  els.tagline.hidden = !settings.tagline;
  els.notice.textContent = settings.notice_text || '';
  els.notice.hidden = !(settings.notice_active && settings.notice_text);
}

function renderBrandName(name) {
  const normalized = name.trim().toUpperCase();
  els.barName.setAttribute('aria-label', name);
  if (normalized !== 'DOPAMINA') {
    els.barName.textContent = name;
    return;
  }

  els.barName.replaceChildren(...[...normalized].map((letter, index) => h('span', {
    class: `brand-letter${index === 1 ? ' brand-letter-o' : ''}${index === 5 ? ' brand-letter-i' : ''}`,
    'aria-hidden': 'true',
  }, letter)));
}

function currentSection() {
  return sections.find((s) => s.slug === activeSlug) ?? sections[0];
}

function renderTabs({ center = true } = {}) {
  const current = currentSection();
  // As abas só são recriadas quando a lista muda. Recriar no meio do toque tiraria a aba da
  // página antes de o navegador acionar o interruptor da vibração.
  const signature = sections.map((s) => `${s.slug}:${s.name}`).join('|');
  if (els.tabs.dataset.signature !== signature) {
    els.tabs.dataset.signature = signature;
    els.tabs.replaceChildren(
      ...sections.map((s) =>
        // Cada aba é o rótulo de um interruptor escondido: o toque real do dedo aciona o
        // interruptor e o iPhone dá o "tique" de vibração do sistema (veja tapFeedback)
        h('label', {
          class: 'tab',
          for: 'tab-haptic',
          role: 'tab',
          tabindex: '0',
          dataset: { slug: s.slug },
          onclick: () => {
            tapFeedback();
            select(s.slug);
          },
          onkeydown: (event) => {
            if (event.key !== 'Enter' && event.key !== ' ') return;
            event.preventDefault();
            select(s.slug);
          },
        }, s.name),
      ),
    );
  }
  for (const tab of els.tabs.children) {
    tab.setAttribute('aria-selected', String(tab.dataset.slug === current?.slug));
  }
  requestAnimationFrame(() => {
    updateTabEdgeSpace();
    if (center) centerTab(current?.slug, 'smooth');
  });
}

// Dá espaço nas pontas para a primeira e a última categoria também conseguirem parar no centro.
function updateTabEdgeSpace() {
  const first = els.tabs.firstElementChild;
  const last = els.tabs.lastElementChild;
  if (!first || !last) return;
  els.tabs.style.setProperty('--tab-edge-start', `${first.offsetWidth / 2}px`);
  els.tabs.style.setProperty('--tab-edge-end', `${last.offsetWidth / 2}px`);
}

function centerTab(slug, behavior = 'smooth') {
  const tab = [...els.tabs.children].find((item) => item.dataset.slug === slug);
  if (!tab) return;
  clearTimeout(tabScrollTimer);
  const left = tab.offsetLeft + tab.offsetWidth / 2 - els.tabs.clientWidth / 2;
  ignoreTabScrollUntil = performance.now() + (behavior === 'smooth' ? 450 : 80);
  els.tabs.scrollTo({ left, behavior });
}

function closestTabToCenter() {
  const track = els.tabs.getBoundingClientRect();
  const center = track.left + track.width / 2;
  let closest = null;
  let distance = Infinity;
  for (const tab of els.tabs.children) {
    const rect = tab.getBoundingClientRect();
    const nextDistance = Math.abs(rect.left + rect.width / 2 - center);
    if (nextDistance < distance) {
      closest = tab;
      distance = nextDistance;
    }
  }
  return closest;
}

// Enquanto a pessoa desliza, a categoria que atravessa o centro vira a categoria aberta.
// Ao parar, o scroll-snap do CSS encaixa a cápsula mais próxima exatamente no centro.
els.tabs.addEventListener('scroll', () => {
  if (performance.now() < ignoreTabScrollUntil) return;
  cancelAnimationFrame(tabScrollFrame);
  tabScrollFrame = requestAnimationFrame(() => {
    const tab = closestTabToCenter();
    if (tab?.dataset.slug && tab.dataset.slug !== currentSection()?.slug) {
      tapFeedback();
      select(tab.dataset.slug, { center: false, scrollPage: false, animate: false });
    }
  });

  clearTimeout(tabScrollTimer);
  tabScrollTimer = setTimeout(() => {
    const tab = closestTabToCenter();
    if (tab?.dataset.slug) centerTab(tab.dataset.slug);
  }, 120);
}, { passive: true });

// Se a pessoa encostar durante um encaixe automático, o dedo volta a comandar na hora.
for (const type of ['pointerdown', 'touchstart', 'wheel']) {
  els.tabs.addEventListener(type, () => {
    ignoreTabScrollUntil = 0;
    clearTimeout(tabScrollTimer);
  }, { passive: true });
}

// Tatu do fundo: fica no meio do espaço entre a barra de abas (na posição dela com a página
// no topo) e o fim da tela. É calculado só quando o topo muda de altura (banner de promoção
// entrando ou saindo, tela girando), não durante a rolagem, para o tatu não se mexer.
const tabsNav = els.tabs.closest('.tabs');
function placeWatermark() {
  const barBottom = tabsNav.offsetTop + tabsNav.offsetHeight;
  const limit = Math.max(0, window.innerHeight / 2 - 170);
  document.body.style.setProperty('--tatu-shift', `${Math.round(Math.min(barBottom / 2, limit))}px`);
}

// Lente do vidro das abas: um mapa que empurra o fundo para dentro perto das bordas, como a
// refração do Liquid Glass. Só o Chrome e parentes aceitam filtro SVG no fundo; nos outros
// (Safari/iPhone) fica o vidro sem a distorção.
const lensSupported = Boolean(navigator.userAgentData) && CSS.supports('backdrop-filter', 'url(#a)');
let lensSize = '';
function buildLens() {
  if (!lensSupported) return;
  const w = Math.round(els.tabs.offsetWidth);
  const hgt = Math.round(els.tabs.offsetHeight);
  if (!w || !hgt || lensSize === `${w}x${hgt}`) return;
  lensSize = `${w}x${hgt}`;
  const canvas = document.createElement('canvas');
  canvas.width = w;
  canvas.height = hgt;
  const ctx = canvas.getContext('2d');
  const img = ctx.createImageData(w, hgt);
  const radius = hgt / 2;
  const edge = 16;
  for (let y = 0; y < hgt; y += 1) {
    for (let x = 0; x < w; x += 1) {
      // Distância até a borda do retângulo arredondado e direção para o centro.
      const qx = Math.abs(x + 0.5 - w / 2) - (w / 2 - radius);
      const qy = Math.abs(y + 0.5 - hgt / 2) - (hgt / 2 - radius);
      const ox = Math.max(qx, 0);
      const oy = Math.max(qy, 0);
      const outside = Math.hypot(ox, oy);
      const dist = radius - outside - Math.min(Math.max(qx, qy), 0);
      let nx = 0;
      let ny = 0;
      if (outside > 0) {
        nx = ox / outside;
        ny = oy / outside;
      } else if (qx > qy) nx = 1;
      else ny = 1;
      const force = dist < edge ? (1 - Math.max(dist, 0) / edge) ** 2 : 0;
      const i = (y * w + x) * 4;
      img.data[i] = 128 - Math.sign(x + 0.5 - w / 2) * nx * force * 127;
      img.data[i + 1] = 128 - Math.sign(y + 0.5 - hgt / 2) * ny * force * 127;
      img.data[i + 2] = 128;
      img.data[i + 3] = 255;
    }
  }
  ctx.putImageData(img, 0, 0);
  let svg = document.getElementById('tabs-lens-svg');
  if (!svg) {
    svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.id = 'tabs-lens-svg';
    svg.setAttribute('aria-hidden', 'true');
    svg.style.cssText = 'position:absolute;width:0;height:0';
    document.body.append(svg);
  }
  svg.innerHTML = `<filter id="tabs-lens" x="0" y="0" width="${w}" height="${hgt}" filterUnits="userSpaceOnUse" primitiveUnits="userSpaceOnUse" color-interpolation-filters="sRGB">
    <feImage href="${canvas.toDataURL()}" x="0" y="0" width="${w}" height="${hgt}" preserveAspectRatio="none" result="map"/>
    <feGaussianBlur in="SourceGraphic" stdDeviation="2.5" result="soft"/>
    <feDisplacementMap in="soft" in2="map" scale="46" xChannelSelector="R" yChannelSelector="G" result="bent"/>
    <feColorMatrix in="bent" type="saturate" values="1.5"/>
  </filter>`;
  document.documentElement.classList.add('glass-lens');
}

function updateChrome() {
  placeWatermark();
  buildLens();
}
new ResizeObserver(updateChrome).observe(document.querySelector('.masthead'));
new ResizeObserver(updateChrome).observe(tabsNav);
for (const node of document.querySelectorAll('#promo-banner')) new ResizeObserver(updateChrome).observe(node);
window.addEventListener('resize', updateChrome);
updateChrome();

// Vibração curtinha ao tocar numa aba.
// Android: API de vibração do navegador.
// iPhone: o Safari não tem essa API; mas tocar num rótulo ligado a um <input switch> faz o
// próprio iPhone vibrar, como nos interruptores dos Ajustes. Precisa ser o toque de verdade
// (a Apple bloqueou o clique feito por código no iOS 26.5), por isso a aba é o rótulo.
function tapFeedback() {
  navigator.vibrate?.(10);
}

function renderPanel(animate = false) {
  const section = currentSection();
  if (!section) {
    els.panel.replaceChildren(h('p', { class: 'state' }, 'O cardápio está sendo atualizado. Volte em instantes.'));
    return;
  }
  const ungrouped = section.items.filter((item) => !item.subcategory_id);
  const groups = [
    ungrouped.length ? { id: null, name: '', items: ungrouped } : null,
    ...section.subcategories.map((subcategory) => ({
      ...subcategory,
      items: section.items.filter((item) => item.subcategory_id === subcategory.id),
    })),
  ].filter((group) => group?.items.length);
  els.panel.replaceChildren(...[
    h('h2', { class: 'section-title' }, section.name),
    ...groups.map((group) => h('section', { class: `menu-subsection${group.name ? '' : ' is-ungrouped'}` },
      group.name ? h('h3', { class: 'subsection-title' }, group.name) : null,
      h('ul', { class: animate ? 'items is-entering' : 'items' }, group.items.map((item) => renderItem(item, section))),
    )),
  ].filter(Boolean));
}

function renderItem(item, section) {
  const row = item.image_url ? renderPhotoItem(item, section) : renderPlainItem(item, section);
  row.addEventListener('click', () => {
    const name = [item.name, item.detail].filter(Boolean).join(' ').trim();
    window.gtag?.('event', 'ver_item', { item: name.slice(0, 80) });
  });
  return row;
}

function itemPrice(item, money) {
  if (!item.available) return h('span', { class: 'price price-out' }, 'Esgotado');
  if (item.price === null) return null;
  const promo = item.promo_price !== null && Number(item.promo_price) < Number(item.price);
  return h('span', { class: 'price' },
    promo ? h('s', { class: 'price-old' }, money(item.price)) : null,
    money(promo ? item.promo_price : item.price));
}

const SVG_NS = 'http://www.w3.org/2000/svg';

// Ícone desenhado em SVG: cada traço recebe uma classe para ser animado pelo CSS.
function svgIcon(name, paths) {
  const svg = document.createElementNS(SVG_NS, 'svg');
  svg.setAttribute('class', name);
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('aria-hidden', 'true');
  for (const [pathClass, d] of paths) {
    const path = document.createElementNS(SVG_NS, 'path');
    path.setAttribute('class', pathClass);
    path.setAttribute('d', d);
    svg.append(path);
  }
  return svg;
}

const flameIcon = () => svgIcon('flame', [
  ['flame-outer', 'M12 1.5C13 6 18.5 8.5 18.5 14.8A6.5 6.5 0 0 1 5.5 14.8C5.5 11.6 7.2 9.8 8.8 8.4C9 10.2 9.8 11 10.7 11.3C10 8 10.7 4.2 12 1.5Z'],
  ['flame-mid', 'M12.2 8.5C13 11.2 16 12.6 16 16.2A4 4 0 0 1 8 16.2C8 14.2 9.2 13.2 10.2 12.2C10.5 13.2 11 13.6 11.5 13.7C11.2 12 11.5 10 12.2 8.5Z'],
  ['flame-core', 'M12 14C12.8 15.3 14 16.2 14 17.8A2 2 0 0 1 10 17.8C10 16.4 11.3 15.4 12 14Z'],
]);

// Megafone apontando para a direita, com três risquinhos de som saindo da boca.
const megaphoneIcon = () => svgIcon('megaphone', [
  ['mega-handle', 'M5.6 14.2L7.2 19.2A1 1 0 0 0 8.2 19.9H9.3A1 1 0 0 0 10.2 18.6L8.9 14.6Z'],
  ['mega-body', 'M2.5 9.6A1.2 1.2 0 0 1 3.7 8.4H7L14.2 4.3A0.8 0.8 0 0 1 15.4 5V18A0.8 0.8 0 0 1 14.2 18.7L7 14.6H3.7A1.2 1.2 0 0 1 2.5 13.4Z'],
  ['mega-wave mega-wave-1', 'M18 8.2L20.6 6.2'],
  ['mega-wave mega-wave-2', 'M18.6 11.5H22'],
  ['mega-wave mega-wave-3', 'M18 14.8L20.6 16.8'],
]);

// Raio do selo "promo": fino, com duas faíscas bem pequenas que piscam em volta.
const boltIcon = () => svgIcon('bolt', [
  ['bolt-shape', 'M13.4 2.5L7.6 12.9H11.4L10.4 21.5L16.4 10.7H12.5Z'],
  ['bolt-spark bolt-spark-1', 'M19.6 2Q19.6 4.6 22.2 4.6Q19.6 4.6 19.6 7.2Q19.6 4.6 17 4.6Q19.6 4.6 19.6 2Z'],
  ['bolt-spark bolt-spark-2', 'M5 15.4Q5 17.5 7.1 17.5Q5 17.5 5 19.6Q5 17.5 2.9 17.5Q5 17.5 5 15.4Z'],
]);

function badge(item) {
  // "promo": cada letra é um elemento, para a luz e o pulinho passarem de letra em letra.
  // A cor de cada uma vem do degradê roxo → amarelo.
  if (item.badge === 'promo') {
    const colors = ['#b14dff', '#c56ec7', '#d8908f', '#ecb157', '#ffd21f'];
    return h('span', { class: 'badge-deal', role: 'img', 'aria-label': BADGES.promo },
      [...'promo'].map((letter, index) => h('span', {
        class: 'badge-deal-letter',
        'aria-hidden': 'true',
        style: `--i: ${index}; --c: ${colors[index]}`,
      }, letter)),
      boltIcon());
  }
  // "em alta": texto com um foguinho desenhado em SVG, que balança por CSS.
  if (item.badge === 'mais_pedido') {
    return h('span', { class: 'badge-hot' }, h('span', { class: 'badge-hot-text' }, BADGES.mais_pedido), flameIcon());
  }
  // "novo": texto roxo que cresce e volta devagar, com um megafone ao lado.
  if (item.badge === 'novo') {
    return h('span', { class: 'badge-new' }, h('span', { class: 'badge-new-text' }, BADGES.novo), megaphoneIcon());
  }
  return item.badge && BADGES[item.badge] ? h('span', { class: `badge badge-${item.badge}` }, BADGES[item.badge]) : null;
}

function renderAddons(item, section) {
  const addons = (currentMenu.addons ?? [])
    .filter((addon) => addon.menu_item_id === item.id)
    .sort((a, b) => a.position - b.position);
  if (!addons.length) return null;
  const twoPrices = Boolean(section.price2_label);
  // O nome do tamanho só aparece quando há os dois preços; com um só, fica apenas o valor.
  const sized = (label, value, both) => value === null
    ? null
    : h('span', { class: 'price' }, both && label ? h('span', { class: 'price-label' }, label) : null, formatPrice(value));
  return h('div', { class: 'item-addons' },
    h('span', { class: 'item-addons-title' }, 'Adicionais'),
    h('ul', { class: 'item-addons-list' }, addons.map((addon) => h('li', {
      class: `item-addon-line${addon.available ? '' : ' is-out'}`,
    },
      h('span', { class: 'item-addon-name' }, addon.name),
      !addon.available
        ? h('span', { class: 'price price-out' }, 'Esgotado')
        : twoPrices
          ? h('span', { class: 'item-addon-prices' }, sized(section.price_label, addon.price, addon.price !== null && addon.price2 !== null), sized(section.price2_label, addon.price2, addon.price !== null && addon.price2 !== null))
          : h('span', { class: 'price' }, formatPrice(addon.price ?? addon.price2)),
    ))),
  );
}

// Preços das abas com dois preços, um por linha. O nome do tamanho só aparece
// quando o item tem os dois; com um preço só, fica apenas o valor.
function sizedPrices(item, section) {
  const both = Boolean(section.price2_label) && item.price !== null && item.price2 !== null;
  const label = (text) => (both && text ? h('span', { class: 'price-label' }, text) : null);
  const first = itemPrice(item, formatPrice);
  if (item.available && first) first.prepend(...[label(section.price_label)].filter(Boolean));
  return [
    first,
    item.available && section.price2_label && item.price2 !== null
      ? h('span', { class: 'price' }, label(section.price2_label), formatPrice(item.price2))
      : null,
  ].filter(Boolean);
}

// Sem foto: nome à esquerda e preço à direita, numa linha só (layout clássico).
// Em abas com dois preços, cada preço vai embaixo, com o nome do tamanho ao lado.
function renderPlainItem(item, section) {
  const twoPrices = Boolean(section.price2_label);
  return h('li', { class: `item item-plain${item.available ? '' : ' is-out'}` },
    h('p', { class: 'item-line' },
      h('span', { class: 'item-name' },
        h('strong', {}, item.name),
        item.detail ? h('span', { class: 'item-detail' }, ` ${item.detail}`) : null,
        badge(item),
      ),
      twoPrices && item.available ? null : itemPrice(item, formatPrice),
    ),
    item.description ? h('p', { class: 'item-desc' }, item.description) : null,
    twoPrices && item.available ? h('p', { class: 'item-prices' }, sizedPrices(item, section)) : null,
    renderAddons(item, section),
  );
}

// Com foto: texto e preço à esquerda, foto pequena à direita; tocar abre a foto grande.
function renderPhotoItem(item, section) {
  const prices = sizedPrices(item, section);

  return h('li', { class: `item item-photo-row${item.available ? '' : ' is-out'}` },
    h('button', {
      type: 'button',
      class: 'item-row',
      'aria-label': `Ver foto: ${item.name} ${item.detail}`.trim(),
      onclick: () => openPhoto(item),
    },
      h('span', { class: 'item-body' },
        h('span', { class: 'item-title' }, item.name, badge(item)),
        item.detail ? h('span', { class: 'item-sub' }, item.detail) : null,
        item.description ? h('span', { class: 'item-desc' }, item.description) : null,
        h('span', { class: 'item-prices' }, prices),
      ),
      h('img', { class: 'item-photo', src: item.thumb_url || item.image_url, alt: '', loading: 'lazy', decoding: 'async' }),
    ),
    renderAddons(item, section),
  );
}

/* ---------- Foto do item (desliza para ver as outras fotos da aba) ---------- */

const photoDialog = document.getElementById('photo-dialog');
const photoImg = document.getElementById('photo-img');
let gallery = [];
let galleryIndex = 0;

function openPhoto(item) {
  gallery = currentSection().items.filter((i) => i.image_url);
  galleryIndex = Math.max(0, gallery.indexOf(item));
  showPhoto(0);
  photoDialog.showModal();
}

function showPhoto(direction) {
  const section = currentSection();
  const twoPrices = Boolean(section.price2_label);
  const item = gallery[galleryIndex];
  photoImg.src = item.image_url;
  photoImg.alt = `${item.name} ${item.detail}`.trim();
  photoImg.classList.remove('slide-next', 'slide-prev');
  if (direction) {
    void photoImg.offsetWidth; // reinicia a animação
    photoImg.classList.add(direction > 0 ? 'slide-next' : 'slide-prev');
  }
  document.getElementById('photo-name').replaceChildren(
    h('strong', {}, item.name),
    ...(item.detail ? [h('span', { class: 'item-detail' }, ` ${item.detail}`)] : []),
  );
  const both = twoPrices && item.price !== null && item.price2 !== null;
  const promo = item.price !== null && item.promo_price !== null && Number(item.promo_price) < Number(item.price);
  document.getElementById('photo-price').textContent = !item.available
    ? 'Esgotado'
    : [
        item.price !== null ? `${both && section.price_label ? `${section.price_label}: ` : ''}${formatPrice(promo ? item.promo_price : item.price)}` : null,
        twoPrices && item.price2 !== null ? `${both ? `${section.price2_label}: ` : ''}${formatPrice(item.price2)}` : null,
      ].filter(Boolean).join(' · ');
  const desc = document.getElementById('photo-desc');
  desc.textContent = item.description || '';
  desc.hidden = !item.description;

  const many = gallery.length > 1;
  document.getElementById('photo-prev').hidden = !many;
  document.getElementById('photo-next').hidden = !many;
  const dots = document.getElementById('photo-dots');
  dots.hidden = !many;
  dots.replaceChildren(...gallery.map((_, i) => h('span', { class: i === galleryIndex ? 'dot is-active' : 'dot' })));
  // Já carrega a próxima foto para o deslize ser instantâneo
  if (many) new Image().src = gallery[(galleryIndex + 1) % gallery.length].image_url;
}

function step(delta) {
  if (gallery.length < 2) return;
  galleryIndex = (galleryIndex + delta + gallery.length) % gallery.length;
  showPhoto(delta);
}

document.getElementById('photo-prev').addEventListener('click', () => step(-1));
document.getElementById('photo-next').addEventListener('click', () => step(1));

photoDialog.addEventListener('keydown', (event) => {
  if (event.key === 'ArrowRight') step(1);
  if (event.key === 'ArrowLeft') step(-1);
});

let touchStart = null;
photoDialog.addEventListener('touchstart', (event) => {
  touchStart = { x: event.touches[0].clientX, y: event.touches[0].clientY };
}, { passive: true });
photoDialog.addEventListener('touchend', (event) => {
  if (!touchStart) return;
  const dx = event.changedTouches[0].clientX - touchStart.x;
  const dy = event.changedTouches[0].clientY - touchStart.y;
  touchStart = null;
  if (Math.abs(dx) > 45 && Math.abs(dx) > Math.abs(dy)) step(dx < 0 ? 1 : -1);
});

photoDialog.addEventListener('click', (event) => {
  // Toque fora da foto (no fundo escuro) ou no botão fecha
  if (event.target === photoDialog || event.target.closest('[data-close]')) photoDialog.close();
});

function select(slug, { center = true, scrollPage = true, animate = true } = {}) {
  const section = sections.find((entry) => entry.slug === slug);
  if (section) window.gtag?.('event', 'ver_categoria', { categoria: section.name });
  if (slug === currentSection()?.slug) return;
  activeSlug = slug;
  history.replaceState(null, '', `#${slug}`);
  renderTabs({ center });
  renderPanel(animate);
  if (scrollPage) window.scrollTo({ top: 0, behavior: 'instant' });
}

window.addEventListener('hashchange', () => {
  activeSlug = decodeURIComponent(location.hash.slice(1));
  renderTabs();
  renderPanel(true);
});

// Tempo real: qualquer edição carimba menu_settings, e a página recarrega o cardápio.
let reloadTimer;
function scheduleReload() {
  clearTimeout(reloadTimer);
  reloadTimer = setTimeout(load, 400);
}

document.addEventListener('visibilitychange', () => {
  if (!document.hidden) scheduleReload();
});
window.addEventListener('online', scheduleReload);

showCached();
load().then(startLiveUpdates);

// Tempo real: a biblioteca do Supabase só é baixada depois que o cardápio já está na tela.
async function startLiveUpdates() {
  try {
    const { supabase } = await import('./client.js?v=202612272259');
    supabase
      .channel('cardapio')
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'menu_settings' }, scheduleReload)
      .subscribe((status) => {
        // Ao entrar ou reconectar no canal, busca a versão atual. Isso cobre uma
        // edição que tenha acontecido enquanto o celular estava sem internet.
        if (status === 'SUBSCRIBED') scheduleReload();
      });
  } catch (error) {
    console.error(error); // sem tempo real, o cardápio ainda atualiza ao voltar para a página
  }
}
