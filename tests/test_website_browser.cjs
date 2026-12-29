// Run against a local static server with playwright-core and its browsers installed.
const assert = require('node:assert/strict');
const { chromium, webkit } = require('playwright-core');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const origin = process.argv[2] || 'http://127.0.0.1:8846';
const shots = process.env.SEAT_SITE_SHOTS;

async function checkSelectors(page, lang, url, engine) {
  await page.setViewportSize({ width: 390, height: 844 });
  const gallery = await page.locator('.gallery figcaption').boundingBox();
  assert.ok(gallery.y + gallery.height <= 844, 'Show all four gallery choices on a 390px phone');
  await page.click('.hero .button-secondary');
  await page.waitForURL(url + '#servers');
  const choices = page.locator('[data-server]');
  const servers = ['emby', 'jellyfin', 'plex', 'fnos', 'zspace', 'ugreen', 'kinoflow', 'compatible'];
  assert.deepEqual(await choices.evaluateAll(list => list.map(a => a.dataset.server)), servers);
  await page.waitForFunction(() => [...document.querySelectorAll('[data-server]')].every(item => {
    const bounds = item.getBoundingClientRect();
    return bounds.top >= document.querySelector('header').getBoundingClientRect().bottom &&
      bounds.bottom <= innerHeight && bounds.left >= 0 && bounds.right <= innerWidth;
  }));
  const panelHeight = await page.locator('.connections').evaluate(el => el.offsetHeight);
  for (const [i, key] of servers.entries()) {
    const button = choices.nth(i);
    await button.click();
    const panel = page.locator('#connect-' + key);
    assert.equal(await button.getAttribute('aria-current'), 'true');
    assert.equal(await page.locator('.connection:visible').count(), 1);
    assert.equal(await panel.locator('h3').evaluate(el => el.firstChild.textContent), await button.innerText());
    assert.equal(/兼容播放|Compatibility/.test(await panel.locator('h3 span').innerText()), i < 2);
    assert.equal(await panel.locator('dd').count(), 3);
    assert.ok(await panel.locator('h3').evaluate(el => el.getBoundingClientRect().bottom < innerHeight));
    assert.equal(await page.locator('.connections').evaluate(el => el.offsetHeight), panelHeight);
    await panel.locator('.login-shot').click();
    await page.waitForSelector('dialog[open]');
    const dimensions = await page.locator('dialog img').evaluate(async img => {
      await img.decode();
      return [img.naturalWidth, img.naturalHeight, new URL(img.src).pathname];
    });
    assert.deepEqual(dimensions, [560, 630, '/assets/login-' + key + '.webp']);
    assert.ok(await page.isVisible('dialog a span'));
    assert.equal(new URL(await page.getAttribute('dialog a', 'href'), url).pathname, dimensions[2]);
    assert.ok(!await page.isVisible('dialog .next'));
    await page.keyboard.press('ArrowRight');
    assert.equal(new URL(await page.getAttribute('dialog img', 'src'), url).pathname, dimensions[2]);
    await page.keyboard.press('Escape');
    assert.equal(await page.isVisible('dialog'), false);
  }
  await choices.last().focus();
  await page.keyboard.press('ArrowRight');
  assert.equal(await choices.first().getAttribute('aria-current'), 'true');
  await page.click('[data-server=plex]');
  await page.click('a[href="#playback"]');
  const demos = page.locator('[data-demo]');
  const features = ['subtitles', 'timeline', 'controls', 'pip'];
  assert.deepEqual(await demos.evaluateAll(list => list.map(a => a.dataset.demo)), features);
  for (const [i, key] of features.entries()) {
    await demos.nth(i).click();
    const panel = page.locator('#demo-' + key);
    assert.equal(await page.locator('.demo:visible').count(), 1);
    assert.ok(await panel.isVisible());
    const shot = panel.locator('.demo-shot');
    const image = shot.locator('img');
    const active = ['translated', 'timeline', 'custom', 'pip'][i];
    await image.evaluate(img => img.decode());
    assert.equal(new URL(await shot.getAttribute('href'), url).pathname, '/assets/' + active + '.webp');
    await shot.click();
    await page.waitForSelector('dialog[open]');
    await page.locator('dialog img').evaluate(img => img.decode());
    assert.equal(new URL(await page.getAttribute('dialog img', 'src'), url).pathname, '/assets/' + active + '.webp');
    if (key === 'subtitles' || key === 'controls') {
      assert.match(await page.textContent('dialog [aria-live]'), /2 \/ 2/);
      await page.keyboard.press('ArrowLeft');
      const before = key === 'subtitles' ? 'original' : 'play';
      await page.locator('dialog img').evaluate(img => img.decode());
      assert.equal(new URL(await image.getAttribute('src'), url).pathname, '/assets/' + before + '.webp');
      assert.equal(await panel.locator('[aria-current=true]').getAttribute('data-frame'), before);
      await page.click('dialog .close');
      await panel.locator('[data-frame=' + active + ']').click();
      await image.evaluate(img => img.decode());
      assert.equal(new URL(await image.getAttribute('src'), url).pathname, '/assets/' + active + '.webp');
    } else {
      assert.ok(!await page.isVisible('dialog .prev'));
      await page.keyboard.press('ArrowLeft');
      assert.equal(new URL(await page.getAttribute('dialog img', 'src'), url).pathname, '/assets/' + active + '.webp');
      await page.keyboard.press('Escape');
    }
    if (shots) await panel.screenshot({ path: shots + '/' + engine + '-' + lang + '-' + key + '.png' });
  }
  await demos.first().click();
  await page.click('[data-frame=original]');
  await page.click('[data-demo=controls]');
  await page.click('[data-frame=play]');
  await page.locator('#modes').evaluate(el => el.scrollIntoView());
  await page.click('label[for=compatible]');
  const other = page.locator('.language-switch a:not([aria-current])');
  await page.waitForFunction(() => document.querySelector('.language-switch a:not([aria-current])').hash === '#modes');
  await other.click();
  await page.waitForURL(u => u.pathname !== new URL(url).pathname && u.hash === '#modes');
  assert.ok(await page.isVisible('#panel-compatible'));
  assert.ok(await page.isVisible('#connect-plex'));
  assert.ok(await page.isVisible('#demo-controls'));
  assert.equal(await page.getAttribute('#demo-controls [aria-current=true]', 'data-frame'), 'play');
  assert.equal(await page.getAttribute('#demo-subtitles [aria-current=true]', 'data-frame'), 'original');
  // A copied fallback link must show its requested panel even with JS enabled.
  await page.goto(url + '?server=bogus&demo=bogus&mode=no&extra=external#connect-ugreen');
  assert.ok(await page.isVisible('#connect-ugreen'));
  assert.ok(await page.isVisible('#demo-subtitles'));
  assert.ok(await page.isVisible('#panel-direct'));
  assert.equal(new URL(await other.getAttribute('href'), url).search, '?server=ugreen');
  for (const [width, height] of [[320, 568], [390, 844], [768, 1024], [1440, 900]]) {
    await page.setViewportSize({ width, height });
    await page.goto(url);
    const compatibility = await page.locator('.compatibility').boundingBox();
    assert.ok(compatibility.y + compatibility.height <= height, engine + lang + width + ' compatibility');
    assert.ok((await page.locator('.screen').boundingBox()).y < height, 'Show the library on the first screen');
    assert.equal(await page.locator('.first-links, .upgrade, video, link[as=video]').count(), 0);
    assert.ok(await page.isVisible('.main-nav a[href="#install"]'));
    await page.click('.main-nav a[href="#servers"]');
    const last = await choices.last().boundingBox();
    assert.ok(last.y + last.height <= height, engine + lang + width + ' server list');
    for (const key of servers) {
      await page.click('[data-server=' + key + ']');
      const rect = await page.locator('#server-' + key).boundingBox();
      assert.ok(rect.y >= 0 && rect.y + rect.height <= height, engine + lang + width + key);
    }
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width);
  }
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(url);
}

async function checkStory(page, url) {
  const dock = page.locator('.dock');
  const scenes = page.locator('.scene');
  const other = page.locator('.language-switch a:not([aria-current])');
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 844 });
    await page.goto(url);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    assert.ok(!await dock.isVisible());
    assert.equal(await dock.getAttribute('href'), await page.getAttribute('.hero .button-primary', 'href'));
    const screen = await page.locator('.screen img').boundingBox();
    const title = await page.locator('.hero h1').boundingBox();
    assert.ok(screen.width > width * .65 && screen.y > title.y + title.height && screen.y < 600);
    assert.ok(Math.abs(screen.x + screen.width / 2 - width / 2) < 1);
    for (const [index, name] of ['series', 'detail', 'desert'].entries()) {
      const item = scenes.nth(index);
      await item.locator('.scene-copy').evaluate(e => e.scrollIntoView({ block: 'center' }));
      await page.waitForSelector('.active #scene-' + name);
      await page.waitForFunction(name => document.querySelector('.language-switch a').hash === '#scene-' + name, name);
      assert.ok(await dock.isVisible());
      assert.equal(await page.locator('.still:visible').count(), width === 1440 ? 1 : 3);
      const frame = item.locator('.scene-frame');
      const image = frame.locator('img');
      await image.evaluate(e => e.decode());
      const rect = await frame.boundingBox();
      const original = await image.boundingBox();
      assert.ok(Math.abs(rect.width / rect.height - 16 / 9) < .01);
      assert.ok(original.x <= rect.x + 1 && original.y <= rect.y + 1);
      assert.ok(original.x + original.width >= rect.x + rect.width - 1);
      assert.ok(original.y + original.height >= rect.y + rect.height - 1);
      if (name !== 'desert') assert.ok(original.width > rect.width);
      const text = await item.locator('.scene-copy').boundingBox();
      if (width === 1440) {
        assert.ok(rect.x > text.x + text.width && rect.y >= 65 && rect.y + rect.height <= 844);
      } else {
        assert.ok(rect.y >= text.y + text.height && rect.x + rect.width <= width);
      }
      await frame.click();
      await page.waitForSelector('dialog[open]');
      assert.equal(new URL(await page.getAttribute('dialog img', 'src'), url).pathname, '/assets/' + name + '.webp');
      assert.equal(await page.getAttribute('dialog img', 'alt'), await image.getAttribute('alt'));
      await page.keyboard.press('Escape');
    }
    await other.click();
    await page.waitForURL(u => u.pathname !== new URL(url).pathname && u.hash === '#scene-desert');
    await page.waitForSelector('.active #scene-desert');
    await page.goto(url + '?screen=play');
    assert.match(await page.getAttribute('.screen img', 'src'), /desert\.webp$/);
    await page.emulateMedia({ reducedMotion: 'no-preference' });
  }
  await page.goto(url);
}

async function checkInstallHelp(page) {
  const help = page.locator('.install-help');
  const summaries = help.locator('summary');
  assert.equal(await summaries.count(), 2);
  assert.equal(await help.locator('details[open]').count(), 0);
  assert.ok(!await help.locator('.digest').isVisible());
  assert.ok(!await help.locator('a').first().isVisible());
  await summaries.first().press('Enter');
  assert.ok(await help.locator('a').first().isVisible());
  assert.match(await help.innerText(), /ad-hoc/);
  assert.ok(!await help.locator('.digest').isVisible());
  await summaries.last().click();
  assert.ok(await help.locator('.digest').isVisible());
  assert.equal(await help.locator('a').last().getAttribute('href'),
    await page.getAttribute('.hero .button-primary', 'href') + '.sha256');
  assert.equal(await page.locator('.faq details[open]').count(), 0);
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), page.viewportSize().width);
}

async function check(engine, browserType) {
  const browser = await browserType.launch({ executablePath: process.env[engine.toUpperCase() + '_PATH'] });
  try {
    for (const lang of ['zh', 'en']) {
      const page = await browser.newPage();
      page.setDefaultTimeout(8000);
      const errors = [];
      page.on('pageerror', e => errors.push(e.message));
      page.on('response', r => { if (r.status() >= 400) errors.push(r.url()); });
      const url = origin + (lang === 'zh' ? '/' : '/en/');
      await page.goto(url);
      const tag = await page.locator('.compatibility a').innerText();
      if (!/^v0\.1\.[0-3]$/.test(tag)) {
        const groups = page.locator('.server-groups dd');
        assert.equal(await groups.count(), 2);
        assert.match(await groups.first().innerText(), /Emby.*Jellyfin/s);
        assert.match(await groups.last().innerText(), /Plex.*KinoFlow.*Emby/s);
        assert.equal(await page.getAttribute('.guide a', 'href'),
          'https://github.com/leonthinking/Seat/blob/' + tag + '/docs/media-servers.md');
        assert.ok(await groups.last().isVisible());
      }
      for (const width of [1440, 1089, 1024, 992, 920, 913, 768, 721, 600, 541, 430, 390, 375, 320]) {
        await page.setViewportSize({ width, height: width > 768 ? 900 : 844 });
        await page.evaluate(() => document.querySelector('.screen img').decode());
        if (shots && [1440, 1024, 768, 390, 320].includes(width))
          await page.screenshot({ path: shots + '/' + engine + '-' + lang + width + '.png', fullPage: true });
        assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width, engine + lang + width);
        const aligned = await page.evaluate(() => {
          const center = selector => {
            const rect = document.querySelector(selector).getBoundingClientRect();
            return rect.top + rect.height / 2;
          };
          return Math.abs(center('.brand') - center('.language-switch')) < 2;
        });
        assert.ok(aligned, engine + lang + width + ' language switch must stay on the logo row');
      }
      await checkStory(page, url);
      await checkSelectors(page, lang, url, engine);
      for (const [index, name] of ['library', 'detail', 'series', 'desert'].entries()) {
        await page.locator('.screen-link').nth(index).click();
        const path = '/assets/' + name + '.webp';
        assert.equal(await page.getAttribute('.screen img', 'src').then(src => new URL(src, url).pathname), path);
        await page.evaluate(() => document.querySelector('.screen img').decode());
        assert.equal(await page.locator('.screen-link[aria-current=true]').count(), 1);
      }
      await page.click('.screen');
      await page.waitForSelector('dialog[open]');
      await page.evaluate(() => document.querySelector('dialog img').decode());
      assert.equal(await page.getAttribute('dialog a', 'href').then(src => new URL(src, url).pathname), '/assets/desert.webp');
      if (shots) await page.screenshot({ path: shots + '/' + engine + '-' + lang + '-viewer.png' });
      assert.match(await page.textContent('dialog header'), /演示片库|Demo library/);
      assert.match(await page.textContent('dialog [aria-live]'), /4 \/ 4/);
      await page.keyboard.press('ArrowRight');
      assert.match(await page.textContent('dialog [aria-live]'), /1 \/ 4/);
      assert.match(await page.getAttribute('dialog img', 'src'), /library\.webp$/);
      await page.click('dialog .prev');
      assert.match(await page.getAttribute('dialog img', 'src'), /desert\.webp$/);
      await page.keyboard.press('Escape');
      assert.equal(await page.isVisible('dialog'), false);
      for (const width of [1440, 390]) {
        await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
        for (const id of ['servers', 'playback', 'modes', 'privacy', 'install', 'faq']) {
          await page.goto(url);
          if (id === 'modes' || id === 'privacy') await page.locator('#'+id).evaluate(el => el.scrollIntoView());
          else await page.click('.main-nav a[href="#' + id + '"]');
          if (id === 'servers') await page.click('[data-server=compatible]');
          if (id === 'playback') await page.click('[data-demo=timeline]');
          if (id === 'modes') {
            await page.click('label[for=compatible]');
            assert.ok(await page.isVisible('#panel-compatible'));
            assert.ok(!await page.isVisible('#panel-direct'));
          }
          if (id === 'install') await checkInstallHelp(page);
          if (id === 'faq') {
            await page.locator('.faq summary').first().click();
            assert.ok(await page.isVisible('.faq details[open] p'));
          }
          const otherLanguage = '.language-switch a:not([aria-current])';
          await page.waitForFunction(([selector, id]) => document.querySelector(selector).hash === '#' + id, [otherLanguage, id]);
          if (width === 390) {
            const box = await page.locator(otherLanguage).boundingBox();
            await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
          } else {
            await page.focus(otherLanguage);
            await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
            await page.keyboard.press('Enter');
          }
          await page.waitForURL(u => u.origin === origin && u.pathname === (lang === 'zh' ? '/en/' : '/') &&
            u.hash === '#' + id);
          if (id === 'servers') assert.ok(await page.isVisible('#connect-compatible'));
          if (id === 'playback') assert.ok(await page.isVisible('#demo-timeline'));
          if (id === 'modes') assert.ok(await page.isVisible('#panel-compatible'));
          if (id === 'install') {
            assert.equal(await page.locator('.install-help details[open]').count(), 2);
            assert.ok(await page.isVisible('.install-help .digest'));
            assert.equal(await page.locator('.faq details[open]').count(), 0);
          }
          if (id === 'faq') {
            assert.ok(await page.isVisible('.faq details[open] p'));
            assert.equal(await page.locator('.install-help details[open]').count(), 0);
          }
          await page.waitForFunction(id => {
            const rect = document.querySelector('#' + id + ' h2').getBoundingClientRect();
            return rect.top >= document.querySelector('header').getBoundingClientRect().bottom - 1 &&
              rect.bottom <= innerHeight;
          }, id);
        }
      }
      // A previous fragment must not override returning to the top by hand.
      await page.evaluate(() => window.scrollTo(0, 0));
      await page.waitForFunction(() => [...document.querySelectorAll('.language-switch a')].every(a => !a.hash));
      assert.deepEqual(errors, []);
      await page.close();
      const fallback = await browser.newPage({ javaScriptEnabled: false });
      await fallback.setViewportSize({ width: 390, height: 844 });
      await fallback.goto(url);
      assert.equal(await fallback.evaluate(() => document.documentElement.scrollWidth), 390);
      assert.equal(await fallback.locator('.connection:visible').count(), 8);
      assert.equal(await fallback.locator('.demo:visible').count(), 4);
      assert.equal(await fallback.locator('.still:visible').count(), 3);
      assert.ok(!await fallback.isVisible('.dock'));
      await fallback.click('.main-nav a[href="#install"]');
      await checkInstallHelp(fallback);
      await fallback.click('#scene-detail + .still');
      await fallback.waitForURL(origin + '/assets/detail.webp');
      await fallback.goto(url);
      await fallback.click('[data-server=compatible]');
      await fallback.waitForURL(url + '#connect-compatible');
      await fallback.click('[data-frame=original]');
      await fallback.waitForURL(origin + '/assets/original.webp');
      await fallback.goto(url);
      await fallback.locator('.screen-link').last().click();
      await fallback.waitForURL(origin + '/assets/desert.webp');
      await fallback.close();
      console.log(engine, lang, 'OK');
    }
  } finally { await browser.close(); }
}

async function checkLargeText(size) {
  // Set the browser preference itself so em-based media queries use the same initial size.
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'seat-site-'));
  try {
    fs.mkdirSync(path.join(profile, 'Default'));
    fs.writeFileSync(path.join(profile, 'Default', 'Preferences'),
      JSON.stringify({ webkit: { webprefs: { default_font_size: size } } }));
    const context = await chromium.launchPersistentContext(profile, { channel: 'chromium', headless: true });
    try {
      const page = context.pages()[0];
      for (const route of ['/', '/en/']) {
        await page.goto(origin + route);
        for (const width of [320, 390, 600, 768]) {
          await page.setViewportSize({ width, height: 844 });
          const result = await page.evaluate(() => [
            getComputedStyle(document.documentElement).fontSize,
            document.documentElement.scrollWidth,
            document.querySelector('.language-switch').getBoundingClientRect().right <= innerWidth,
            document.querySelector('label[for=compatible]').getBoundingClientRect().right <= innerWidth
          ]);
          assert.deepEqual(result, [size + 'px', width, true, true], route + ' at ' + width + 'px');
          if (shots && width === 600)
            await page.screenshot({ path: shots + '/' + (route === '/' ? 'zh' : 'en') + size + '-600.png' });
        }
      }
    } finally { await context.close(); }
  } finally { fs.rmSync(profile, { recursive: true, force: true }); }
  console.log('Chromium default font', size, 'OK');
}

(async () => {
  await check('chromium', chromium);
  await check('webkit', webkit);
  for (const size of [24, 32]) await checkLargeText(size);
})().catch(e => { console.error(e); process.exitCode = 1; });
