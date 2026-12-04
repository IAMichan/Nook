// The page agent (page/agent.js) in a real Chromium: it fills in, chooses, clicks through a shadow root, says what
// covers a button, scrolls, and shows its cursor with a badge. Runs where Playwright is installed; skipped elsewhere,
// so `npm test` needs no dependencies.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
let chromium = null;
try {
  ({ chromium } = require('playwright'));
} catch {
  // No Playwright here: the test below is skipped.
}

const agentSource = readFileSync(new URL('../page/agent.js', import.meta.url), 'utf8');
const presenceSource = readFileSync(new URL('../page/presence.js', import.meta.url), 'utf8');
const page = fileURLToPath(new URL('./fixtures/checkout.html', import.meta.url));
const texts = { presenceWorking: 'Nook is hier bezig', presenceBlocked: 'Je klikken wachten', presenceStop: 'Stop', cursorClick: 'Klikt', cursorType: 'Typt', cursorScroll: 'Scrolt', cursorKey: 'Drukt op $1', cursorChoose: 'Kiest' };

test('the page agent works on a real page and shows what it does', { skip: !chromium && 'Playwright is not installed' }, async () => {
  const browser = await chromium.launch();
  try {
    const tab = await browser.newPage({ viewport: { width: 900, height: 640 } });
    await tab.goto('file://' + page);
    await tab.evaluate((nl) => {
      window.chrome = window.chrome || {};
      window.chrome.i18n = { getMessage: (key, subs) => (nl[key] || '').replace('$1', (subs || [])[0] || '') };
    }, texts);
    await tab.addScriptTag({ content: agentSource });
    const run = (method, params = {}) => tab.evaluate(([m, p]) => window.__nookAgent.run(m, p), [method, params]);
    const badge = () => tab.evaluate(() => {
      // The cursor lives in a closed shadow root: read its badge through the agent's own element by layout.
      const host = document.querySelector('nook-cursor');
      return host ? host.getBoundingClientRect().width > 0 : false;
    });

    const typed = await run('type', { text: 'Naam', value: 'Lisa de Vries' });
    assert.equal(typed.ok, true, typed.error);
    assert.equal(await tab.inputValue('#name'), 'Lisa de Vries');
    assert.ok(Number.isFinite(typed.cursor?.x), 'the cursor position comes back, for the next page');
    assert.equal(await badge(), true, 'the cursor is on the page');

    assert.equal((await run('type', { text: 'Verzending', value: 'Express' })).ok, true);
    assert.equal(await tab.inputValue('#ship'), 'Express');

    const covered = await run('click', { text: 'Helemaal onderaan' });
    assert.equal(covered.ok, false);
    assert.match(covered.error, /covered by a banner or dialog/);
    const accept = covered.error.match(/\[(e\d+)\] button "Accepteren"/);
    assert.ok(accept, 'the banner\'s own button comes with its ref');
    assert.equal((await run('click', { ref: accept[1] })).ok, true);
    assert.equal(await tab.$('#banner'), null, 'the banner is gone');

    assert.equal((await run('click', { text: 'Nieuwsbrief' })).ok, true, 'a button inside a shadow root');
    assert.equal(await tab.evaluate(() => document.querySelector('my-widget').shadowRoot.querySelector('button').textContent), 'Nieuwsbrief: aan');

    assert.equal((await run('click', { text: 'Betalen' })).ok, true);
    assert.equal(await tab.textContent('#out'), 'Betaald!');

    const scrolled = await run('scroll', { direction: 'bottom' });
    assert.equal(scrolled.ok, true);
    assert.match(scrolled.text, /In view:\n\[e\d+\] button "Helemaal onderaan"/, 'what can be used now comes along');

    const look = await run('glance');
    assert.match(look.text, /^Now: Testwinkel · Afrekenen \|/);

    // Double Tap reads the form and fills it in one go, next to Nook's own stepped typing (each has its own setter).
    const form = JSON.parse((await run('form')).text);
    const city = form.fields.find((field) => field.label.includes('Plaats'));
    assert.ok(city, 'the form names its fields');
    const filled = await run('fill', { values: [{ ref: city.ref, value: 'Utrecht' }] });
    assert.equal(filled.ok, true, filled.error);
    assert.equal(await tab.inputValue('#city'), 'Utrecht');
    assert.equal((await run('type', { text: 'Naam', value: 'Sam' })).ok, true);
    assert.equal(await tab.inputValue('#name'), 'Sam', 'typing still goes in steps after a fill');
  } finally {
    await browser.close();
  }
});

test('while Nook works the user\'s own clicks wait, Nook\'s own pass, and a sign-in page frees them',
  { skip: !chromium && 'Playwright is not installed' }, async () => {
    const browser = await chromium.launch();
    try {
      const tab = await browser.newPage({ viewport: { width: 900, height: 640 } });
      await tab.goto('file://' + page);
      await tab.evaluate((nl) => {
        window.chrome = window.chrome || {};
        window.chrome.i18n = { getMessage: (key, subs) => (nl[key] || '').replace('$1', (subs || [])[0] || '') };
        window.chrome.runtime = { sendMessage: async () => ({}) };
      }, texts);
      await tab.addScriptTag({ content: presenceSource });
      await tab.addScriptTag({ content: agentSource });
      const run = (method, params = {}) => tab.evaluate(([m, p]) => window.__nookAgent.run(m, p), [method, params]);
      await tab.click('#ok'); // the cookie banner, as the user would

      // The field has focus before Nook starts, so typing tests the key hold on its own, apart from clicks.
      await tab.focus('#name');
      await tab.evaluate(() => window.__nookPresence.busy(10_000));
      await tab.click('#pay', { force: true }); // a real (trusted) click by the user
      assert.equal(await tab.textContent('#out'), '', 'the user\'s click waited');
      await tab.keyboard.type('xyz');
      assert.equal(await tab.inputValue('#name'), '', 'the user\'s typing waited too');

      assert.equal((await run('type', { text: 'Naam', value: 'Lisa' })).ok, true, 'Nook types');
      assert.equal(await tab.inputValue('#name'), 'Lisa');
      assert.equal((await run('click', { text: 'Betalen' })).ok, true, 'Nook clicks');
      assert.equal(await tab.textContent('#out'), 'Betaald!');

      await tab.evaluate(() => { document.getElementById('out').textContent = ''; window.__nookPresence.release(); });
      await tab.click('#pay');
      assert.equal(await tab.textContent('#out'), 'Betaald!', 'once Nook is done the user\'s clicks work again');

      // A sign-in page: Nook sees that it asks to sign in, and the user's hands are free.
      assert.equal((await run('signin')).needed, false);
      await tab.evaluate(() => {
        const field = document.createElement('input');
        field.type = 'password';
        field.id = 'secret';
        document.querySelector('main').prepend(field);
        window.__nookPresence.busy(10_000);
        window.__nookPresence.signIn();
      });
      assert.equal((await run('signin')).needed, true);
      await tab.click('#secret');
      await tab.keyboard.type('hunter2');
      assert.equal(await tab.inputValue('#secret'), 'hunter2', 'the user types their own password');
      const refused = await run('type', { selector: '#secret', value: 'x' });
      assert.equal(refused.ok, false);
      assert.equal(refused.signIn, true, 'Nook never types a password: it waits for the user');
      await tab.evaluate(() => document.getElementById('secret').remove());
      assert.equal((await run('signin')).needed, false, 'signed in: Nook goes on');

      // A sign-in code the user typed never shows in what Nook reads.
      await tab.evaluate(() => {
        const code = document.createElement('input');
        code.autocomplete = 'one-time-code';
        code.setAttribute('aria-label', 'Code');
        code.value = '483920';
        document.querySelector('main').prepend(code);
      });
      const look = await run('find', { query: 'code' });
      assert.match(look.text, /value=\(hidden\)/);
      assert.doesNotMatch(look.text, /483920/);

      // Escape is Stop from the keyboard while Nook works here.
      await tab.evaluate(() => {
        window.__sent = [];
        window.chrome.runtime.sendMessage = async (message) => { window.__sent.push(message); return { ok: true }; };
        window.__nookPresence.busy(10_000);
      });
      await tab.keyboard.press('Escape');
      assert.deepEqual(await tab.evaluate(() => window.__sent), [{ type: 'pause', paused: true }]);
      assert.equal(await tab.evaluate(() => window.__nookPresence.mode), 'idle', 'the page is the user\'s again');
    } finally {
      await browser.close();
    }
  });

test('Double Tap reads the text at the cursor, writes there and changes parts of it', { skip: !chromium && 'Playwright is not installed' }, async () => {
  const browser = await chromium.launch();
  try {
    const tab = await browser.newPage({ viewport: { width: 900, height: 640 } });
    await tab.setContent(`<main>
      <textarea id="note" aria-label="Note">Dear Sam,

Thanks for your mail.</textarea>
      <div id="mail" contenteditable="true" aria-label="Message"><p>1. Milk</p><p>2. Bread<br>3. Cheese</p></div>
      <input id="pw" type="password" value="hunter2">
      <a href="#">Not a field</a>
    </main>`);
    await tab.evaluate((nl) => {
      window.chrome = window.chrome || {};
      window.chrome.i18n = { getMessage: (key, subs) => (nl[key] || '').replace('$1', (subs || [])[0] || '') };
    }, texts);
    await tab.addScriptTag({ content: agentSource });
    const run = (method, params = {}) => tab.evaluate(([m, p]) => window.__nookAgent.run(m, p), [method, params]);
    const read = async () => JSON.parse((await run('focus')).text);

    // Nothing with the keyboard: no text to write in.
    await tab.focus('a');
    assert.equal((await read()).editable, false);

    // A text area: its text and the selection, by the page's own offsets.
    await tab.focus('#note');
    await tab.evaluate(() => document.getElementById('note').setSelectionRange(11, 17));
    const note = await read();
    assert.equal(note.editable, true);
    assert.equal(note.text.slice(note.start, note.end), 'Thanks');
    const inserted = await run('insert', { ref: note.ref, value: 'Many thanks', start: note.start, end: note.end });
    assert.equal(inserted.ok, true, inserted.error);
    assert.equal(await tab.inputValue('#note'), 'Dear Sam,\n\nMany thanks for your mail.');

    // A rich text editor: paragraphs and line breaks become lines, and parts change in place.
    await tab.focus('#mail');
    await tab.evaluate(() => {
      const text = document.querySelector('#mail p').firstChild;
      getSelection().setBaseAndExtent(text, 3, text, 7);
    });
    const mail = await read();
    assert.equal(mail.rich, true);
    assert.equal(mail.text, '1. Milk\n2. Bread\n3. Cheese');
    assert.equal(mail.text.slice(mail.start, mail.end), 'Milk');
    const changed = await run('replace', {
      ref: mail.ref,
      edits: [
        { start: 11, end: 16, find: 'Bread', value: 'Rye bread' },
        // Moved since it was read: found again by its text.
        { start: 0, end: 4, find: 'Cheese', value: 'Goat cheese' },
        { start: 0, end: 2, find: 'Butter', value: 'x' }
      ]
    });
    assert.equal(changed.ok, true, changed.error);
    assert.deepEqual(JSON.parse(changed.text).parts, [0, 1], 'a part that is not there is left alone');
    assert.equal((await read()).text, '1. Milk\n2. Rye bread\n3. Goat cheese');

    // The cursor in a rich editor: writing goes there.
    await tab.evaluate(() => {
      const text = document.querySelector('#mail p').firstChild;
      getSelection().setBaseAndExtent(text, 7, text, 7);
    });
    const at = await read();
    assert.equal(at.start, 7);
    assert.equal((await run('insert', { ref: at.ref, value: ' (oat)', start: at.start, end: at.end })).ok, true);
    assert.equal((await read()).text, '1. Milk (oat)\n2. Rye bread\n3. Goat cheese');

    // A password field is never read or written.
    await tab.focus('#pw');
    const secret = await read();
    assert.equal(secret.secure, true);
    assert.equal(secret.text, undefined);
    assert.equal((await run('insert', { value: 'x' })).ok, false);
    assert.equal(await tab.inputValue('#pw'), 'hunter2');
  } finally {
    await browser.close();
  }
});

test('the page agent sees and chooses in a select a page built from plain elements', { skip: !chromium && 'Playwright is not installed' }, async () => {
  const browser = await chromium.launch();
  try {
    const tab = await browser.newPage({ viewport: { width: 900, height: 640 } });
    await tab.goto('file://' + fileURLToPath(new URL('./fixtures/custom-select.html', import.meta.url)));
    await tab.evaluate((nl) => {
      window.chrome = window.chrome || {};
      window.chrome.i18n = { getMessage: (key, subs) => (nl[key] || '').replace('$1', (subs || [])[0] || '') };
    }, texts);
    await tab.addScriptTag({ content: agentSource });
    const run = (method, params = {}) => tab.evaluate(([m, p]) => window.__nookAgent.run(m, p), [method, params]);
    const chosen = () => tab.textContent('#chosen');

    const listed = await run('find');
    assert.match(listed.text, /\[e\d+\] clickable "A"/, 'the custom select is listed');
    assert.doesNotMatch(listed.text, /clickable "TXT"/, 'the closed list is not');

    const picked = await run('type', { text: 'A', value: 'TXT' });
    assert.equal(picked.ok, true, picked.error);
    assert.equal(await chosen(), 'TXT');
    assert.equal(await tab.evaluate(() => location.hash), '', 'the "Apps" link was not clicked for the text "A"');

    assert.equal((await run('click', { text: 'TXT' })).ok, true, 'the custom select by its value');
    assert.equal((await run('click', { text: 'CNAME' })).ok, true, 'an item of the open list');
    assert.equal(await chosen(), 'CNAME');

    const missing = await run('type', { text: 'CNAME', value: 'SRV' });
    assert.equal(missing.ok, false);
    assert.match(missing.error, /opened no option "SRV"/);
  } finally {
    await browser.close();
  }
});
