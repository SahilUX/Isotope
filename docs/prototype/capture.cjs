// Run with Node and an installed Playwright package. See the review document.
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');

(async () => {
  const browser = await chromium.launch({
    ...(process.env.PLAYWRIGHT_CHROMIUM ? { executablePath: process.env.PLAYWRIGHT_CHROMIUM } : {}),
    headless: true,
    args: ['--disable-dev-shm-usage'],
  });
  try {
    const page = await browser.newPage({ viewport: { width: 1160, height: 1100 } });
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.goto(pathToFileURL(path.join(__dirname, 'index.html')).href);
    await page.evaluate(() => document.fonts.ready);
    const screens = await page.evaluate(() => window.prototypeScreens);
    if (!screens) throw new Error('Prototype failed to initialise');
    const out = path.join(__dirname, 'screens');
    fs.mkdirSync(out, { recursive: true });
    for (const theme of ['light', 'dark']) {
      await page.setViewportSize({ width: 1160, height: 1100 });
      await page.evaluate(t => document.body.classList.toggle('dark', t === 'dark'), theme);
      for (const [index, screen] of screens.entries()) {
        await page.evaluate(id => window.go(id), screen.id);
        const problem = await page.evaluate(() => {
          for (const button of document.querySelectorAll('[data-go]')) {
            if (!window.prototypeScreens.some(s => s.id === button.dataset.go)) return 'Broken target';
          }
          if (document.querySelector('.eyebrow,.hand')) return 'Eyebrow or handwritten label';
          for (const element of document.querySelectorAll('body *')) {
            const style = getComputedStyle(element);
            if (style.fontFamily.includes('Gochi')) return 'Handwritten text';
            if (['rgb(198, 227, 58)', 'rgb(255, 176, 0)'].includes(style.backgroundColor)
              && style.color !== 'rgb(17, 17, 17)') return 'Wrong ink on lime or amber';
          }
          for (const button of document.querySelectorAll('button.primary')) {
            const style = getComputedStyle(button);
            if (style.backgroundColor !== 'rgb(17, 17, 17)' || style.color !== 'rgb(255, 255, 255)') return 'Wrong primary button colours';
          }
          for (const group of document.querySelectorAll('.group')) {
            if (group.matches('.warning,.error,.sample-filled,.comparison')) continue;
            const style = getComputedStyle(group);
            if (style.backgroundColor !== 'rgba(0, 0, 0, 0)' || style.boxShadow !== 'none'
              || ['Top', 'Right', 'Bottom', 'Left'].some(side => parseFloat(style[`padding${side}`]) !== 0
                || parseFloat(style[`border${side}Width`]) !== 0)) return 'Ordinary content has a container';
          }
          for (const row of document.querySelectorAll('.row')) {
            if (row.closest('.sample-filled,.comparison,.warning,.error')) return 'Icon-led row has a container';
          }
          const active = document.querySelector('.sheet') || document.querySelector('.content');
          if (active.querySelectorAll('button.primary').length > 1) return 'Multiple primary actions';
          for (const button of document.querySelectorAll('.sheet-footer button,.content-footer button,#phone-actions button')) {
            if (/^(Back|‹ Back)/.test(button.textContent.trim())) return 'Back in bottom actions';
          }
          for (const button of active.querySelectorAll('button')) {
            const style = getComputedStyle(button);
            if (style.whiteSpace !== 'nowrap' || button.scrollWidth > button.clientWidth + 1) return 'Wrapping or clipped action label';
            if (/^(Cancel|Skip)/.test(button.textContent.trim()) && style.backgroundColor !== 'rgba(0, 0, 0, 0)') return 'Filled secondary action';
          }
          const primary = active.querySelector('button.primary');
          if (primary && !primary.closest('.sheet-footer,.content-footer')) return 'Primary is not bottom-pinned';
          const footer = document.querySelector('.sheet-footer');
          const frame = document.querySelector('.mac').getBoundingClientRect();
          if (footer && footer.getBoundingClientRect().bottom > frame.bottom + 1) return 'Clipped footer';
          return null;
        });
        if (problem) errors.push(`${theme}/${screen.id}: ${problem}`);
        await page.locator('.mac').screenshot({ path: path.join(out, `${String(index + 1).padStart(2, '0')}-${screen.id}-${theme}.png`) });
      }
      await page.setViewportSize({ width: 390, height: 900 });
      for (const screen of screens) {
        await page.evaluate(id => window.go(id), screen.id);
        const fits = await page.evaluate(() => document.documentElement.scrollWidth <= 390
          && [...document.querySelectorAll('#phone-actions button')].every(b => b.getBoundingClientRect().height >= 44));
        if (!fits) errors.push(`${theme}/${screen.id}: Phone overflow or small target`);
      }
    }
    await page.evaluate(() => window.go('update'));
    await page.locator('#phone-actions [data-go="downloading"]').click();
    await page.locator('#phone-actions [data-go="paused"]').click();
    await page.locator('#phone-actions [data-go="downloading"]').click();
    await page.locator('#phone-actions [data-go="verifying"]').click();
    await page.locator('#phone-actions [data-go="verified"]').click();
    await page.locator('#phone-actions [data-go="copying"]').click();
    await page.locator('#phone-actions [data-go="complete"]').click();
    await page.evaluate(() => window.go('flash'));
    await page.locator('#phone-actions [data-go="authorization"]').click();
    await page.locator('#phone-actions [data-go="flashing"]').click();
    await page.locator('#phone-actions [data-go="readback"]').click();
    await page.locator('#phone-actions [data-go="flash-complete"]').click();
    await page.evaluate(() => window.go('source'));
    await page.locator('.sheet select').selectOption('GitHub release');
    if (await page.getByLabel('Repository', { exact: true }).count() !== 1) errors.push('Mechanism fields did not change');
    await page.locator('#phone-actions [data-go="source-tested"]').click();
    await page.locator('#phone-actions [data-go="catalog"]').click();
    await page.evaluate(() => window.go('about'));
    const about = await page.locator('.sheet-body').innerText();
    const expected = ['Isotope', 'Version 0.2.19-alpha · Build 30', 'Keep the ISOs', 'Made by Sahil Saleem', 'Privacy policy', 'Send feedback', 'Open-source licences', 'GitHub'];
    let lastIndex = -1;
    for (const item of expected) {
      const index = about.indexOf(item, lastIndex + 1);
      if (index < 0) errors.push(`About content missing or out of order: ${item}`);
      lastIndex = index;
    }
    if (await page.locator('.sheet a[href^="mailto:hello@sahilsaleem.com"]').count() !== 1) errors.push('Missing feedback email');
    await page.locator('.sheet [data-go="privacy"]').click();
    if (await page.locator('.sheet-body').innerText().then(text => !text.includes('pending approval'))) errors.push('Missing policy placeholder');
    await page.locator('#phone-back [data-go="about"]').click();
    console.log(JSON.stringify({ screens: screens.length, pngs: screens.length * 2, errors }, null, 2));
    if (errors.length) process.exitCode = 1;
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
