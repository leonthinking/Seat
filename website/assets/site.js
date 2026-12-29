// Every selector links to a real article or image when JavaScript is unavailable.
const header = document.querySelector('.site-header');
const languages = document.querySelectorAll('.language-switch a');
const sections = [...document.querySelectorAll('main > section')];
const incoming = new URLSearchParams(location.search);
const choices = new URLSearchParams();
const dock = header.querySelector('.dock');
const actions = document.querySelector('.hero-actions');
const story = document.querySelector('.scenes');
const scenes = [...document.querySelectorAll('.scene-copy')];
story?.classList.add('interactive');
// Older gallery links used the name of the blue control-bar capture.
if (incoming.get('screen') === 'play') incoming.set('screen', 'desert');

function updateScene(inset) {
  if (!story) return;
  const middle = (innerHeight + inset) / 2;
  const distances = scenes.map(scene => {
    // Mobile steps include their own image. The desktop grid gives only the copy a box.
    const step = scene.parentElement.getBoundingClientRect();
    const rect = step.height ? step : scene.getBoundingClientRect();
    return Math.abs(rect.top + rect.height / 2 - middle);
  });
  const active = scenes[distances.indexOf(Math.min(...distances))];
  for (const scene of scenes) scene.parentElement.classList.toggle('active', scene === active);
  return active;
}

function remember(key, value, initial) {
  // Only forward known choices. Never copy the incoming query to another page.
  if (value === initial) choices.delete(key);
  else choices.set(key, value);
  for (const link of languages) link.search = choices.toString();
}

function updateLanguageLinks() {
  const inset = getComputedStyle(header).position === 'sticky' ? header.offsetHeight : 0;
  const scene = updateScene(inset);
  if (dock) dock.hidden = !inset || actions.getBoundingClientRect().bottom > inset;
  // Focusing a sticky link can scroll the document before Enter activates it.
  if (document.activeElement.matches('.language-switch a')) return;
  const last = window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 2;
  // WebKit can scroll a sticky control by nearly one header height before a click.
  // Use the upper part of the reading area, not a few pixels of the previous section.
  const readingLine = inset + Math.min(160, (window.innerHeight - inset) / 4);
  const visible = sections.findLast(item => item.getBoundingClientRect().top <= readingLine);
  const anchor = sections.find(item => '#' + item.id === location.hash);
  // A short final section may share the bottom of the viewport with the previous one.
  let section = visible;
  if (last) section = anchor && anchor.getBoundingClientRect().top >= inset - 2 ? anchor : sections.at(-1);
  if (!inset && window.scrollY <= 1 && anchor) section = anchor;
  if (scene && (section?.id === 'story' ||
      (section?.id === 'home' && story.getBoundingClientRect().top <= (innerHeight + inset) / 2))) {
    section = scene;
  }
  const hash = section && section.id !== 'home' ? '#' + section.id : '';
  for (const link of languages) {
    if (link.hash !== hash) link.hash = hash;
  }
}
new ResizeObserver(() => {
  document.documentElement.style.setProperty('--header', header.offsetHeight + 'px');
  updateLanguageLinks();
}).observe(header);
header.addEventListener('focusout', () => requestAnimationFrame(updateLanguageLinks));
window.addEventListener('scroll', updateLanguageLinks, { passive: true });
window.addEventListener('resize', updateLanguageLinks);
window.addEventListener('pageshow', updateLanguageLinks);
window.addEventListener('hashchange', updateLanguageLinks);

function bindChoices(links, key, valueOf, select, initial = links[0]) {
  const fromHash = () => links.find(link => link.hash && link.hash === location.hash);
  function activate(selected) {
    for (const link of links) link.setAttribute('aria-current', String(link === selected));
    select(selected);
    remember(key, valueOf(selected), valueOf(initial));
  }
  links.forEach((link, index) => {
    link.addEventListener('click', event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      activate(link);
    });
    link.addEventListener('keydown', event => {
      if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
      event.preventDefault();
      const direction = event.key === 'ArrowLeft' ? -1 : 1;
      const next = links[(index + links.length + direction) % links.length];
      next.focus();
      activate(next);
    });
  });
  if (initial.hash) window.addEventListener('hashchange', () => {
    const link = fromHash();
    if (link) activate(link);
  });
  activate(fromHash() || links.find(link => valueOf(link) === incoming.get(key)) || initial);
  return activate;
}

for (const key of ['server', 'demo']) {
  const links = [...document.querySelectorAll('[data-' + key + ']')];
  if (!links.length) continue;
  // Keep panels in the same grid cell so switching doesn't move the section below it.
  const panels = links.map(link => document.getElementById(link.getAttribute('aria-controls')));
  bindChoices(links, key, link => link.dataset[key], selected => {
    panels.forEach((panel, index) => { panel.inert = links[index] !== selected; });
  });
  panels[0].parentElement.classList.add('interactive');
  links.forEach((link, index) => link.addEventListener('click', event => {
    // On a short phone the chosen panel may otherwise be entirely below the fold.
    if (!event.defaultPrevented) return;
    const top = panels[index].getBoundingClientRect().top;
    if (top > innerHeight * .65) window.scrollBy(0, top - innerHeight * .4);
  }));
}

const compatible = document.getElementById('compatible');
compatible.checked = incoming.get('mode') === 'compatible';
if (!compatible.checked) document.getElementById('direct').checked = true;
function saveMode() {
  remember('mode', compatible.checked ? 'compatible' : 'direct', 'direct');
}
document.querySelector('.mode-switch').addEventListener('change', saveMode);
saveMode();

// Keep installation help and FAQ answers independent, including on a quick language switch.
function restoreDetails(selector, key) {
  const items = [...document.querySelectorAll(selector)];
  const open = (incoming.get(key) || '').split(',');
  function save() {
    remember(key, items.flatMap((item, i) => item.open ? [i] : []).join(','), '');
  }
  items.forEach((item, i) => {
    item.open = open.includes(String(i));
    item.addEventListener('toggle', save);
  });
  save();
  for (const language of languages) language.addEventListener('click', save);
}
restoreDetails('.faq details', 'faq');
restoreDetails('.install-help details', 'help');

const viewer = document.querySelector('.viewer');
const full = viewer.querySelector('a');
const caption = viewer.querySelector('[aria-live]');
const viewerTitle = viewer.querySelector('header span');
const galleryTitle = viewerTitle.textContent;
let move;
function zoom(preview, links, select) {
  preview.addEventListener('click', event => {
    if (!viewer.showModal || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    let index = Math.max(0, links.findIndex(link => link.getAttribute('aria-current') === 'true'));
    for (const button of viewer.querySelectorAll('.prev, .next')) button.hidden = links.length < 2;
    move = offset => {
      if (offset && links.length === 1) return;
      index = (index + offset + links.length) % links.length;
      const shot = links[index];
      if (offset) select(shot);
      full.href = shot.href;
      full.firstElementChild.alt = shot.dataset.alt || shot.querySelector('img').alt;
      full.firstElementChild.src = shot.href;
      const name = shot.dataset.label || shot.textContent;
      caption.textContent = links.length > 1 ? name + '  ·  ' + (index + 1) + ' / ' + links.length : name;
    };
    move(0);
    viewerTitle.textContent = preview.closest('.demo') ? viewerTitle.dataset.demoTitle : galleryTitle;
    viewer.showModal();
  });
}
function gallery(preview, links, key) {
  if (links.length === 0) return zoom(preview, [preview]);
  const image = preview.querySelector('img');
  const initial = links.find(link => link.getAttribute('aria-current') === 'true');
  const select = bindChoices(links, key, link => link.dataset.frame || link.pathname.split('/').pop().split('.')[0], link => {
    preview.href = link.href;
    image.alt = link.dataset.alt;
    if (link.dataset.width) {
      image.width = Number(link.dataset.width);
      image.height = Number(link.dataset.height);
    }
    if (image.src !== link.href) image.src = link.href;
  }, initial);
  zoom(preview, links, select);
}
gallery(document.querySelector('.screen'), [...document.querySelectorAll('.screen-link')], 'screen');
for (const card of document.querySelectorAll('.demo')) {
  gallery(card.querySelector('.demo-shot'), [...card.querySelectorAll('[data-frame]')], card.id);
}
for (const link of document.querySelectorAll('.login-shot, .still')) zoom(link, [link]);
viewer.querySelector('.close').onclick = () => viewer.close();
viewer.querySelector('.prev').onclick = () => move(-1);
viewer.querySelector('.next').onclick = () => move(1);
viewer.addEventListener('click', event => {
  if (event.target === viewer) viewer.close();
});
viewer.addEventListener('keydown', event => {
  if (event.key === 'ArrowLeft') move(-1);
  if (event.key === 'ArrowRight') move(1);
});
