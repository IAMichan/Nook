// Nook's hands on a web page. The service worker injects this file into the page's isolated world (the page's own
// scripts cannot see or change it) and then calls `globalThis.__nookAgent[method](params)`. Every method returns a
// plain object: `{ ok: true, text, … }` or `{ ok: false, error }`. Nothing here sends anything anywhere: the result goes
// back to the service worker, and from there to Nook on this Mac.
//
// Refs ("e7") point at elements through a WeakMap, never through attributes on the page, so the page cannot read or
// forge them. A ref stays the same for the same element across snapshots.
//
// While Nook acts, a cursor in Nook's accent moves to what it clicks, types in or scrolls, with a badge under it that says
// what it does ("Clicking · Send"), so the user can follow along. It is drawn in a closed shadow root and never takes a
// click itself.
(() => {
  if (globalThis.__nookAgent) return;

  const TEXT_LIMIT = 24_000;
  const INTERACTIVE = [
    'a[href]', 'button', 'input', 'textarea', 'select', 'summary', '[role=button]', '[role=link]', '[role=tab]',
    '[role=menuitem]', '[role=menuitemcheckbox]', '[role=menuitemradio]', '[role=checkbox]', '[role=radio]',
    '[role=switch]', '[role=option]', '[role=combobox]', '[role=textbox]', '[role=searchbox]', '[role=slider]',
    '[contenteditable=""]', '[contenteditable=true]', '[onclick]'
  ].join(',');
  const HEADINGS = 'h1,h2,h3';

  const refOf = new WeakMap();
  const elementOf = new Map();
  let nextRef = 0;

  const clean = (text) => String(text ?? '').replace(/\s+/g, ' ').trim();
  const clip = (text, limit) => (text.length > limit ? text.slice(0, limit - 1) + '…' : text);
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  // A tab in the background draws no frames and Chrome slows its timers: there Nook acts at once, without the glide
  // nobody sees, so it goes on at full speed while the user is in another tab.
  const frame = () => (document.hidden ? Promise.resolve()
    : new Promise((resolve) => { requestAnimationFrame(() => resolve()); setTimeout(resolve, 50); }));
  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const still = () => reduced || document.hidden;
  const say = (key, sub) => {
    try {
      return chrome.i18n.getMessage(key, sub === undefined ? undefined : [String(sub)]) || '';
    } catch {
      return '';
    }
  };

  /** Every element matching `selector`, also inside open shadow roots (web components such as many sites build with). */
  function deepAll(selector, root = document) {
    const found = Array.from(root.querySelectorAll(selector));
    for (const host of root.querySelectorAll('*')) {
      if (host.shadowRoot) found.push(...deepAll(selector, host.shadowRoot));
    }
    return found;
  }

  /** The element the user would hit at a point, also inside open shadow roots. */
  function elementAt(x, y) {
    let element = document.elementFromPoint(x, y);
    while (element?.shadowRoot) {
      const inner = element.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === element) break;
      element = inner;
    }
    return element;
  }

  // MARK: - The cursor the user sees

  // `theme`: Nook's own colors from the look the side panel keeps (`--ink` is its accent), only #RRGGBB values.
  const cursor = { host: null, wrap: null, badge: null, ring: null, x: null, y: null, timer: null, ink: null, theme: {} };

  function ensureCursor() {
    if (cursor.host?.isConnected) return;
    const host = document.createElement('nook-cursor');
    host.style.cssText = 'all:initial;position:fixed;inset:0;z-index:2147483647;pointer-events:none';
    const root = host.attachShadow({ mode: 'closed' });
    root.innerHTML = `
      <style>
        :host { all: initial; }
        /* Nook's theme, as the presence strip wears it: the cursor in Nook's accent (soft white by default), or in the color
           of the coding agent that drives the page (its logo's first color); the badge in the color of Nook's menus. */
        .cursor, .ring { --ink: #f4f3f7; --edge: #171717; --menu: #171717; --paper: #f5f5f5; --line: #262626; }
        path { fill: var(--ink); stroke: var(--edge); }
        .cursor { position: fixed; left: 0; top: 0; opacity: 0; transition: opacity .2s ease-out; will-change: transform; }
        .cursor.on { opacity: 1; }
        svg { display: block; filter: drop-shadow(0 2px 6px rgba(0,0,0,.32)); transform-origin: 2px 2px; transition: transform .12s ease-out; }
        .press svg { transform: scale(.82); }
        .badge { position: absolute; left: 18px; top: 24px; display: flex; align-items: center; gap: 7px; max-width: 260px;
                 padding: 5px 10px 5px 9px; border-radius: 8px; background: color-mix(in srgb, var(--menu) 94%, transparent);
                 border: 1px solid var(--line); color: var(--paper); backdrop-filter: blur(12px);
                 font: 500 12px/1.25 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif; white-space: nowrap;
                 box-shadow: 0 8px 28px rgba(0,0,0,.32); }
        .badge span { overflow: hidden; text-overflow: ellipsis; }
        .badge i { flex: none; width: 6px; height: 6px; border-radius: 50%; background: var(--ink); }
        .ring { position: fixed; left: 0; top: 0; width: 28px; height: 28px; margin: -14px 0 0 -14px; border-radius: 50%;
                border: 2px solid var(--ink); background: color-mix(in srgb, var(--ink) 22%, transparent);
                box-shadow: 0 0 0 1px color-mix(in srgb, var(--edge) 55%, transparent), 0 2px 8px rgba(0,0,0,.3); opacity: 0; }
        .ring.go { animation: ripple .55s ease-out; }
        @keyframes ripple { from { opacity: 1; transform: var(--at) scale(.4); } to { opacity: 0; transform: var(--at) scale(1.9); } }
        @media (prefers-reduced-motion: reduce) { .cursor, svg { transition: none; } .ring.go { animation-duration: .01s; } }
      </style>
      <div class="ring"></div>
      <div class="cursor">
        <svg width="22" height="24" viewBox="0 0 22 24" aria-hidden="true">
          <path d="M2 1.5 L2 19.5 L6.8 15 L10.3 22.6 L13.6 21.1 L10.2 13.6 L16.8 13.6 Z" stroke-width="1.6" stroke-linejoin="round"/>
        </svg>
        <div class="badge" role="status"><i></i><span></span></div>
      </div>`;
    cursor.wrap = root.querySelector('.cursor');
    cursor.badge = root.querySelector('.badge span');
    cursor.ring = root.querySelector('.ring');
    cursor.host = host;
    paintCursor();
    Promise.resolve(chrome.storage?.local?.get('look')).then(({ look } = {}) => {
      const colors = look?.dark || {};
      for (const [name, token] of [['--ink', 'accent'], ['--menu', 'menu'], ['--paper', 'paper'], ['--line', 'line2']]) {
        if (/^#[0-9a-f]{6}$/i.test(colors[token] || '')) cursor.theme[name] = colors[token];
      }
      paintCursor();
    }).catch(() => {});
    document.documentElement.appendChild(host);
  }

  /**
   * Moves the cursor to a point in the viewport and shows what Nook does there. Quick: a short, eased glide (none when
   * the user asked for reduced motion), so watching Nook never makes it slow. `from`: where it was on the previous page.
   */
  async function moveTo(x, y, label, from) {
    ensureCursor();
    x = Math.max(4, Math.min(innerWidth - 4, x));
    y = Math.max(4, Math.min(innerHeight - 4, y));
    if (cursor.x === null) {
      const start = from && Number.isFinite(from.x) ? from : { x: innerWidth / 2, y: innerHeight - 70 };
      cursor.x = Math.max(4, Math.min(innerWidth - 4, start.x));
      cursor.y = Math.max(4, Math.min(innerHeight - 4, start.y));
      cursor.wrap.style.transition = 'opacity .2s ease-out';
      cursor.wrap.style.transform = `translate(${cursor.x}px, ${cursor.y}px)`;
      await frame();
    }
    cursor.badge.textContent = label;
    cursor.wrap.classList.add('on');
    const distance = Math.hypot(x - cursor.x, y - cursor.y);
    const duration = still() ? 0 : Math.round(Math.max(90, Math.min(240, 70 + distance * 0.2)));
    cursor.wrap.style.transition = `opacity .2s ease-out, transform ${duration}ms cubic-bezier(.22,.8,.24,1)`;
    cursor.wrap.style.transform = `translate(${x}px, ${y}px)`;
    cursor.x = x;
    cursor.y = y;
    clearTimeout(cursor.timer);
    cursor.timer = setTimeout(() => cursor.wrap?.classList.remove('on'), 3500);
    if (duration) await sleep(duration);
  }

  /** A press and a ripple where the cursor is: the click the user sees. */
  function pulse() {
    if (!cursor.wrap) return;
    cursor.wrap.classList.add('press');
    setTimeout(() => cursor.wrap?.classList.remove('press'), 140);
    const ring = cursor.ring;
    ring.style.setProperty('--at', `translate(${cursor.x}px, ${cursor.y}px)`);
    ring.style.transform = `translate(${cursor.x}px, ${cursor.y}px)`;
    ring.classList.remove('go');
    void ring.offsetWidth;
    ring.classList.add('go');
  }

  /** The middle of an element, where the cursor goes and a click lands. */
  function centerOf(element) {
    const box = element.getBoundingClientRect();
    return { x: box.left + Math.min(box.width / 2, Math.max(8, box.width - 8)), y: box.top + box.height / 2 };
  }

  /** Brings an element into view when it is not, before the cursor goes there. */
  async function reveal(element) {
    const box = element.getBoundingClientRect();
    if (box.top >= 0 && box.bottom <= innerHeight && box.left >= 0 && box.right <= innerWidth) return;
    element.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
    await frame();
  }

  const short = (element) => clip(nameOf(element) || roleOf(element), 32);
  const where = () => ({ x: cursor.x, y: cursor.y });

  function refFor(element) {
    let ref = refOf.get(element);
    if (!ref) {
      nextRef += 1;
      ref = 'e' + nextRef;
      refOf.set(element, ref);
    }
    elementOf.set(ref, new WeakRef(element));
    return ref;
  }

  /** Whether the user can see the element. `checkVisibility` asks the browser's own layout, much faster than styles. */
  function shown(element) {
    if (!element.isConnected) return false;
    if (element.checkVisibility) {
      return element.checkVisibility({ opacityProperty: true, visibilityProperty: true }) && element.getClientRects().length > 0;
    }
    if (element.getClientRects().length === 0) return false;
    const style = getComputedStyle(element);
    return style.visibility !== 'hidden' && style.display !== 'none' && Number(style.opacity) !== 0;
  }

  function inView(element) {
    const box = element.getBoundingClientRect();
    return box.bottom > 0 && box.right > 0 && box.top < innerHeight && box.left < innerWidth;
  }

  // Controls a page builds from plain elements: a div that opens a list (a custom select, a dropdown) and the items in
  // that list. They have no role, but the page marks them as something to click: a pointer cursor, a tab stop, a popup
  // they open. Without them Nook cannot see or choose the "Type" of a DNS record in many control panels.
  const MARKED = '[tabindex]:not([tabindex="-1"]),[aria-haspopup],[aria-expanded],[data-toggle],[data-bs-toggle]';
  const SKIP = 'html,body,script,style,noscript,svg *,option,label';
  const CUSTOM_LIMIT = 400;
  const custom = new WeakSet();

  /**
   * The custom controls on the page: the outermost element with a pointer cursor (the cursor is inherited, so its
   * children have one too) or a control's marks, not a real control itself, not inside one and not around one, and not
   * a large area such as a whole card.
   */
  function customControls() {
    const found = [];
    const area = innerWidth * innerHeight;
    for (const element of deepAll('body *')) {
      if (found.length >= CUSTOM_LIMIT) break;
      if (element.matches(SKIP) || element.matches(INTERACTIVE)) continue;
      const marked = element.matches(MARKED);
      if (!marked) {
        if (getComputedStyle(element).cursor !== 'pointer') continue;
        const parent = element.parentElement;
        if (parent && getComputedStyle(parent).cursor === 'pointer') continue;
      }
      if (element.parentElement?.closest(INTERACTIVE) || element.querySelector(INTERACTIVE)) continue;
      if (!shown(element)) continue;
      const box = element.getBoundingClientRect();
      if (box.width * box.height > area / 3) continue;
      if (!nameOf(element) && !marked) continue;
      custom.add(element);
      found.push(element);
    }
    return found;
  }

  /** Elements in the order the page shows them. */
  function inOrder(elements) {
    return Array.from(new Set(elements)).sort((a, b) => (a === b ? 0
      : a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1));
  }

  /** What a screen reader would call the element: its label first, then its text. */
  function nameOf(element) {
    const labelledBy = element.getAttribute('aria-labelledby');
    if (labelledBy) {
      const text = labelledBy.split(/\s+/).map((id) => document.getElementById(id)?.innerText || '').join(' ');
      if (clean(text)) return clean(text);
    }
    const aria = element.getAttribute('aria-label');
    if (clean(aria)) return clean(aria);
    if (element.labels && element.labels.length) {
      const text = Array.from(element.labels).map((label) => label.innerText).join(' ');
      if (clean(text)) return clean(text);
    }
    const tag = element.tagName.toLowerCase();
    if (tag === 'input' && ['button', 'submit', 'reset'].includes(element.type)) return clean(element.value);
    if (tag === 'img') return clean(element.alt);
    const text = clean(element.innerText || element.textContent);
    if (text) return text;
    return clean(element.getAttribute('title') || element.getAttribute('placeholder') || element.querySelector?.('img[alt]')?.alt);
  }

  function roleOf(element) {
    const role = element.getAttribute('role');
    if (role) return role;
    const tag = element.tagName.toLowerCase();
    if (tag === 'a') return 'link';
    if (tag === 'input') {
      const type = (element.type || 'text').toLowerCase();
      if (['button', 'submit', 'reset'].includes(type)) return 'button';
      return type === 'text' ? 'textbox' : type;
    }
    if (tag === 'textarea') return 'textbox';
    if (tag === 'select') return 'combobox';
    if (element.isContentEditable) return 'textbox';
    if (custom.has(element)) return 'clickable';
    return tag;
  }

  /** A field whose value Nook never reads or types: a password, or a code to sign in with. */
  function secret(field) {
    return field.type === 'password' || /one-time-code/i.test(field.autocomplete || field.getAttribute?.('autocomplete') || '')
      || /otp/i.test(field.name || '') || /otp/i.test(field.id || '');
  }

  /** One line for an element in a snapshot. Passwords never show their value. */
  function line(element, ref) {
    const parts = [`[${ref}] ${roleOf(element)}`];
    const name = clip(nameOf(element), 100);
    if (name) parts.push(JSON.stringify(name));
    const tag = element.tagName.toLowerCase();
    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
      if (element.placeholder && !name.includes(element.placeholder)) parts.push('placeholder=' + JSON.stringify(clip(element.placeholder, 60)));
      if (secret(element)) {
        if (element.value) parts.push('value=(hidden)');
      } else if (element.type === 'checkbox' || element.type === 'radio') {
        parts.push(element.checked ? 'checked' : 'unchecked');
      } else if (tag === 'select') {
        const chosen = element.selectedOptions?.[0];
        if (chosen) parts.push('value=' + JSON.stringify(clip(clean(chosen.text), 60)));
        const options = Array.from(element.options).slice(0, 12).map((o) => clip(clean(o.text), 30));
        if (options.length) parts.push('options=' + JSON.stringify(options));
      } else if (element.value) {
        parts.push('value=' + JSON.stringify(clip(String(element.value), 80)));
      }
      if (element.required) parts.push('required');
    }
    const checked = element.getAttribute('aria-checked') || element.getAttribute('aria-pressed') || element.getAttribute('aria-selected');
    if (checked === 'true') parts.push('on');
    if (element.getAttribute('aria-expanded')) parts.push(element.getAttribute('aria-expanded') === 'true' ? 'expanded' : 'collapsed');
    if (element.disabled || element.getAttribute('aria-disabled') === 'true') parts.push('disabled');
    if (tag === 'a' && element.getAttribute('href')) parts.push('href=' + JSON.stringify(clip(element.href, 120)));
    if (!inView(element)) parts.push('(scroll to see)');
    return parts.join(' ');
  }

  /** The page's elements you can use, with refs, and its headings; optionally only those that match `query`. */
  function find(params = {}) {
    const limit = Math.max(1, Math.min(Number(params.limit) || 150, 400));
    const query = clean(params.query).toLowerCase();
    const nodes = inOrder([...deepAll(INTERACTIVE + ',' + HEADINGS), ...customControls()]);
    const onlyInView = !!params.inView;
    const lines = [];
    let more = 0;
    for (const element of nodes) {
      if (!shown(element) || element.type === 'hidden') continue;
      if (onlyInView && !inView(element)) continue;
      const tag = element.tagName.toLowerCase();
      // A link or button inside another one is the same control.
      if (!/^h[1-3]$/.test(tag) && element.parentElement?.closest(INTERACTIVE) && !element.matches('input,textarea,select')) continue;
      const text = /^h[1-3]$/.test(tag) ? `${tag} ${JSON.stringify(clip(nameOf(element), 100))}` : line(element, refFor(element));
      if (query && !text.toLowerCase().includes(query)) continue;
      if (lines.length >= limit) {
        more += 1;
        continue;
      }
      lines.push(text);
    }
    const head = `${document.title || '(no title)'} | ${location.href}`;
    if (!lines.length) {
      return { ok: true, text: head + '\n\n' + (query ? `Nothing on the page matches "${params.query}".` : 'The page has no elements to use (yet).') };
    }
    const tail = more ? `\n… ${more} more; pass query to narrow it down.` : '';
    return { ok: true, text: `${head}\n\n${lines.join('\n')}${tail}\n\nUse a ref with chrome_click or chrome_type. Refs stay valid until the page reloads.` };
  }

  /** The readable text of the page: its main part when it has one, the selection, and where it scrolled to. */
  function read(params = {}) {
    const limit = Math.max(500, Math.min(Number(params.limit) || TEXT_LIMIT, 100_000));
    const root = document.querySelector('main, [role=main], article') || document.body;
    // innerText lays the page out; it is read once per part, not again for the length check.
    const main = root?.innerText || '';
    const text = root !== document.body && clean(main).length <= 200 ? document.body?.innerText || '' : main;
    const tidy = text.replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
    const selection = clean(String(getSelection() || ''));
    // For a question from the side panel: the text and the selection apart, without the header Nook adds itself.
    if (params.plain) {
      const body = tidy.length > limit ? tidy.slice(0, limit) + `\n… (${tidy.length - limit} more characters; the page is long)` : tidy;
      return { ok: true, text: body, selection: clip(selection, 2_000) };
    }
    const scrolled = document.documentElement.scrollHeight > innerHeight
      ? Math.round((scrollY / Math.max(1, document.documentElement.scrollHeight - innerHeight)) * 100) : null;
    const lines = [`# ${document.title || '(no title)'}`, location.href];
    if (scrolled !== null) lines.push(`Scrolled ${scrolled}% down.`);
    if (selection) lines.push(`The user selected: "${clip(selection, 2_000)}"`);
    lines.push('', tidy.length > limit ? tidy.slice(0, limit) + `\n… (${tidy.length - limit} more characters; the page is long)` : tidy || '(The page shows no text.)');
    return { ok: true, text: lines.join('\n') };
  }

  /**
   * The element a target points at: a ref, a CSS selector, or visible text. For text, what the user can see wins: an
   * exact name before one that starts with it before one that contains it, in view before off screen, and a button or
   * link before a label.
   */
  function locate(target) {
    if (target.ref) {
      const element = elementOf.get(target.ref)?.deref();
      return element && element.isConnected ? element : null;
    }
    if (target.selector) {
      try {
        return document.querySelector(target.selector) || deepAll(target.selector)[0] || null;
      } catch {
        throw new Error('That is not a valid CSS selector.');
      }
    }
    const want = clean(target.text).toLowerCase();
    if (!want) return null;
    let best = null;
    let bestScore = 0;
    for (const candidate of [...deepAll(INTERACTIVE + ',label,option'), ...customControls()]) {
      const name = nameOf(candidate).toLowerCase();
      if (!name.includes(want)) continue;
      let score = name === want ? 60 : name.startsWith(want) ? 40 : 20;
      if (!shown(candidate) && candidate.tagName !== 'OPTION') continue;
      if (inView(candidate)) score += 15;
      if (!['LABEL', 'OPTION'].includes(candidate.tagName)) score += 5;
      if (candidate.disabled || candidate.getAttribute('aria-disabled') === 'true') score -= 30;
      // A shorter name that contains the words is closer to what was asked than a long paragraph that does.
      score -= Math.min(10, Math.floor((name.length - want.length) / 20));
      if (score > bestScore) {
        best = candidate;
        bestScore = score;
      }
    }
    return best;
  }

  function describe(element) {
    const name = clip(nameOf(element), 80);
    return roleOf(element) + (name ? ` "${name}"` : '');
  }

  function element(params) {
    let found;
    try {
      found = locate(params);
    } catch (error) {
      return { error: error.message };
    }
    if (!found) {
      return { error: params.ref ? `Ref ${params.ref} is no longer on the page. Call chrome_find again.` : 'No such element on the page. Call chrome_find to see what is there.' };
    }
    return { found };
  }

  /**
   * Something the user cannot click through lies over the point (a cookie banner, a dialog, a sticky bar): the element
   * that covers it, or null when the click lands on the target, inside it, or on its label.
   */
  function coverAt(target, x, y) {
    const hit = elementAt(x, y);
    if (!hit || hit === target || target.contains(hit) || hit.contains(target)) return null;
    const label = hit.closest('label');
    if (label && (label.control === target || label.contains(target))) return null;
    // Only a layer that floats over the page counts; an element merely next to it in a custom control does not.
    for (let node = hit, depth = 0; node && depth < 12; node = node.parentElement, depth += 1) {
      const position = getComputedStyle(node).position;
      if (node.matches?.('dialog,[role=dialog],[role=alertdialog],[aria-modal=true]') || position === 'fixed' || position === 'sticky') {
        return node;
      }
    }
    return null;
  }

  /** Clicks like a person: the cursor goes there, then pointer and mouse events at that point, then the click. */
  async function click(params) {
    const { found, error } = element(params);
    if (error) return { ok: false, error };
    if (found.tagName === 'OPTION') {
      const select = found.closest('select');
      if (!select) return { ok: false, error: `${describe(found)} is not in a list you can choose from.` };
      await reveal(select);
      const at = centerOf(select);
      await moveTo(at.x, at.y, `${say('cursorChoose')} · ${short(found)}`, params._from);
      pulse();
      select.value = found.value;
      select.dispatchEvent(new Event('input', { bubbles: true }));
      select.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true, element: describe(found), cursor: where(), text: `Chose ${describe(found)}.` };
    }
    const target = found;
    if (target.disabled || target.getAttribute('aria-disabled') === 'true') return { ok: false, error: `${describe(target)} is disabled.` };
    await reveal(target);
    let at = centerOf(target);
    await moveTo(at.x, at.y, `${say('cursorClick')} · ${short(target)}`, params._from);
    // The page may have moved while the cursor glided (a lazy image, an animation): click where it is now.
    at = centerOf(target);
    const cover = coverAt(target, at.x, at.y);
    if (cover) {
      // Name the layer's own buttons with refs, so Nook can close or accept it in one step.
      const buttons = deepAll(INTERACTIVE, cover.shadowRoot || cover).filter(shown).slice(0, 5)
        .map((button) => `[${refFor(button)}] ${describe(button)}`);
      const says = clip(clean(cover.innerText), 80);
      return {
        ok: false, cursor: where(),
        error: `${describe(target)} is covered by a banner or dialog over the page${says ? ` ("${says}")` : ''}. `
          + (buttons.length ? `Its buttons: ${buttons.join(', ')}. Click the one that closes or accepts it, then try again.` : 'Close it first (Escape, or its close button), then try again.')
      };
    }
    const init = { bubbles: true, cancelable: true, composed: true, view: window, clientX: at.x, clientY: at.y, button: 0 };
    pulse();
    target.dispatchEvent(new PointerEvent('pointerover', init));
    target.dispatchEvent(new PointerEvent('pointerenter', { ...init, bubbles: false }));
    target.dispatchEvent(new MouseEvent('mouseover', init));
    target.dispatchEvent(new PointerEvent('pointermove', init));
    target.dispatchEvent(new MouseEvent('mousemove', init));
    target.dispatchEvent(new PointerEvent('pointerdown', { ...init, buttons: 1 }));
    target.dispatchEvent(new MouseEvent('mousedown', { ...init, buttons: 1 }));
    if (target.focus) target.focus({ preventScroll: true });
    target.dispatchEvent(new PointerEvent('pointerup', init));
    target.dispatchEvent(new MouseEvent('mouseup', init));
    target.click();
    return { ok: true, element: describe(target), cursor: where(), text: `Clicked ${describe(target)}.` };
  }

  /** Sets a field's value through its own setter and says so, so frameworks such as React see it. */
  function setValue(field, next, data) {
    const setter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), 'value')?.set;
    if (setter) setter.call(field, next);
    else field.value = next;
    field.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data }));
  }

  /**
   * A control to choose in rather than type in: not a field, a select or editable text, and without a value of its own
   * to set (a button or list item has one, but it is not what the user sees).
   */
  function choosable(field) {
    if (field.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT'].includes(field.tagName)) return false;
    return !('value' in field) || ['BUTTON', 'LI'].includes(field.tagName);
  }

  const OPTIONS = '[role=option],[role=menuitem],[role=menuitemradio],[role=menuitemcheckbox],li';

  /** The item named `want` in a list that is open now, other than the control that opened it: exact name first. */
  function openOption(want, control) {
    const items = [...deepAll(OPTIONS), ...customControls()]
      .filter((item) => item !== control && !item.contains(control) && !control.contains(item) && shown(item));
    const item = items.find((each) => nameOf(each).toLowerCase() === want)
      || items.find((each) => nameOf(each).toLowerCase().startsWith(want));
    // A list item that holds a link or button: the page listens on that one.
    return item ? (item.tagName === 'LI' && item.querySelector(INTERACTIVE)) || item : null;
  }

  /**
   * Chooses `value` in a list the page built itself (a custom select or dropdown): opens it with a click on the
   * control, waits for the item to show, and clicks the item. What it chose shows on the control afterwards.
   */
  async function choose(control, value, params) {
    const want = clean(value).toLowerCase();
    if (!want) return { ok: false, error: `Say which option to choose in ${describe(control)}.` };
    const opened = await click({ ref: refFor(control), _from: params._from });
    if (!opened.ok) return opened;
    let option = null;
    for (let tries = 0; tries < 20 && !option; tries += 1) {
      await sleep(50);
      option = openOption(want, control);
    }
    if (!option) {
      const seen = [...deepAll(OPTIONS), ...customControls()].filter((item) => shown(item) && item !== control)
        .map((item) => clean(nameOf(item))).filter(Boolean).slice(0, 15);
      return {
        ok: false, cursor: where(),
        error: `${describe(control)} opened no option "${value}".` + (seen.length ? ` On the page now: ${seen.join(', ')}.` : '')
      };
    }
    const picked = await click({ ref: refFor(option) });
    if (!picked.ok) return picked;
    return { ok: true, element: describe(control), cursor: where(), text: `Chose "${clean(nameOf(option))}" in ${describe(control)}.` };
  }

  /**
   * Types into a field. Short text goes in a few quick steps, as a person types, so search fields and suggestions react
   * as they do for the user; long text goes at once. Never into a password field.
   */
  async function type(params) {
    const { found, error } = element(params);
    if (error) return { ok: false, error };
    const field = found.tagName === 'LABEL' && found.control ? found.control : found;
    if (secret(field)) {
      return { ok: false, signIn: true, error: 'Nook does not type into password or sign-in code fields; the user signs in themselves.' };
    }
    if (field.disabled || field.readOnly) return { ok: false, error: `${describe(field)} cannot be edited.` };
    const value = String(params.value ?? '');
    if (choosable(field)) return choose(field, value, params);
    await reveal(field);
    const at = centerOf(field);
    const isSelect = field.tagName === 'SELECT';
    await moveTo(at.x, at.y, `${(isSelect ? say('cursorChoose') : say('cursorType'))} · ${clip(value, 28) || short(field)}`, params._from);
    pulse();
    field.focus?.({ preventScroll: true });
    if (isSelect) {
      const want = value.trim().toLowerCase();
      const option = Array.from(field.options).find((o) => clean(o.text).toLowerCase() === want || o.value.toLowerCase() === want)
        || Array.from(field.options).find((o) => clean(o.text).toLowerCase().includes(want));
      if (!option) return { ok: false, cursor: where(), error: `${describe(field)} has no option "${value}". It has: ${Array.from(field.options).slice(0, 15).map((o) => clean(o.text)).join(', ')}.` };
      field.value = option.value;
      field.dispatchEvent(new Event('input', { bubbles: true }));
      field.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true, element: describe(field), cursor: where(), text: `Chose "${clean(option.text)}" in ${describe(field)}.` };
    }
    if (field.isContentEditable) {
      if (!params.append) document.execCommand('selectAll', false, null);
      document.execCommand('insertText', false, value);
    } else if ('value' in field) {
      const start = params.append ? String(field.value || '') : '';
      if (!still() && value.length > 1 && value.length <= 80) {
        const steps = Math.min(4, value.length);
        const size = Math.ceil(value.length / steps);
        for (let index = size; index < value.length + size; index += size) {
          // A page that replaced the field while Nook typed (some frameworks redraw it on input): stop, and say so
          // below, rather than type the rest into a field nobody sees.
          if (!field.isConnected) break;
          setValue(field, start + value.slice(0, index), value.slice(index - size, index));
          await sleep(12);
        }
        if (!field.isConnected) {
          return { ok: false, cursor: where(), error: `The page replaced ${describe(field)} while Nook typed. Look with chrome_find and type again into the field that is there now.` };
        }
      } else {
        setValue(field, start + value, value);
      }
      field.dispatchEvent(new Event('change', { bubbles: true }));
    } else {
      return { ok: false, cursor: where(), error: `${describe(field)} is not a field you can type in.` };
    }
    let submitted = false;
    if (params.submit) {
      const form = field.form || field.closest?.('form');
      if (form?.requestSubmit) {
        form.requestSubmit();
      } else {
        for (const kind of ['keydown', 'keypress', 'keyup']) {
          field.dispatchEvent(new KeyboardEvent(kind, { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
        }
      }
      submitted = true;
    }
    const verb = submitted ? 'Typed into and submitted' : 'Typed into';
    return { ok: true, element: describe(field), submitted, cursor: where(), text: `${verb} ${describe(field)}.` };
  }

  /** Scrolls the page (or an element into view): up, down, top, bottom, by a screen at a time, smoothly. */
  async function scroll(params = {}) {
    if (params.ref || params.selector || params.text) {
      const { found, error } = element(params);
      if (error) return { ok: false, error };
      await moveTo(innerWidth * 0.62, innerHeight * 0.5, `${say('cursorScroll')} · ${short(found)}`, params._from);
      found.scrollIntoView({ block: 'center', behavior: still() ? 'instant' : 'smooth' });
      await scrolled();
      return { ok: true, cursor: where(), text: `Scrolled ${describe(found)} into view.\n\n${glance().text}` };
    }
    const screens = Math.max(0.25, Math.min(Number(params.amount) || 1, 10));
    const step = innerHeight * 0.85 * screens;
    const up = params.direction === 'up' || params.direction === 'top';
    await moveTo(innerWidth * 0.62, innerHeight * 0.5, `${say('cursorScroll')} ${up ? '↑' : '↓'}`, params._from);
    const behavior = still() ? 'instant' : 'smooth';
    switch (params.direction) {
      case 'up': scrollBy({ top: -step, behavior }); break;
      case 'top': scrollTo({ top: 0, behavior }); break;
      case 'bottom': scrollTo({ top: document.documentElement.scrollHeight, behavior }); break;
      default: scrollBy({ top: step, behavior });
    }
    await scrolled();
    const max = Math.max(1, document.documentElement.scrollHeight - innerHeight);
    return { ok: true, cursor: where(), text: `Scrolled; now ${Math.round((scrollY / max) * 100)}% down the page.\n\n${glance().text}` };
  }

  /** Until a smooth scroll ends: at once when nothing moves (already at the end), at most 700 ms. */
  function scrolled() {
    return new Promise((resolve) => {
      let done = false;
      let moved = false;
      const onScroll = () => { moved = true; };
      const finish = () => {
        if (done) return;
        done = true;
        removeEventListener('scroll', onScroll, true);
        removeEventListener('scrollend', finish, true);
        resolve();
      };
      addEventListener('scroll', onScroll, true);
      addEventListener('scrollend', finish, true);
      setTimeout(() => { if (!moved) finish(); }, 120);
      setTimeout(finish, still() ? 60 : 700);
    });
  }

  const KEYS = {
    enter: ['Enter', 13], escape: ['Escape', 27], esc: ['Escape', 27], tab: ['Tab', 9], backspace: ['Backspace', 8],
    delete: ['Delete', 46], space: [' ', 32], arrowup: ['ArrowUp', 38], arrowdown: ['ArrowDown', 40],
    arrowleft: ['ArrowLeft', 37], arrowright: ['ArrowRight', 39], pageup: ['PageUp', 33], pagedown: ['PageDown', 34],
    home: ['Home', 36], end: ['End', 35]
  };

  /**
   * Presses a key on the focused element (or a target). A page sees these as script events, so the browser's own
   * default (a new line, moving focus) does not follow; Enter in a form field submits the form, Tab moves focus.
   */
  async function key(params) {
    let target = document.activeElement || document.body;
    if (params.ref || params.selector || params.text) {
      const { found, error } = element(params);
      if (error) return { ok: false, error };
      target = found;
      await reveal(target);
      target.focus?.();
    }
    const name = String(params.key).trim();
    // Own keys only: "constructor" or "__proto__" must not resolve to Object's prototype.
    const [keyName, code] = (Object.hasOwn(KEYS, name.toLowerCase()) && KEYS[name.toLowerCase()]) || [name, name.length === 1 ? name.toUpperCase().charCodeAt(0) : 0];
    const at = target && target !== document.body && target.getBoundingClientRect().width ? centerOf(target)
      : { x: cursor.x ?? innerWidth / 2, y: cursor.y ?? innerHeight / 2 };
    await moveTo(at.x, at.y, say('cursorKey', keyName === ' ' ? 'Space' : keyName), params._from);
    pulse();
    const init = { key: keyName, code: keyName.length === 1 ? 'Key' + keyName.toUpperCase() : keyName, keyCode: code, which: code, bubbles: true, cancelable: true, composed: true };
    const proceed = target.dispatchEvent(new KeyboardEvent('keydown', init));
    if (keyName.length === 1) target.dispatchEvent(new KeyboardEvent('keypress', init));
    target.dispatchEvent(new KeyboardEvent('keyup', init));
    let effect = '';
    if (proceed && keyName === 'Enter' && target.form && target.tagName === 'INPUT') {
      target.form.requestSubmit?.();
      effect = ' and submitted the form';
    } else if (proceed && keyName === 'Tab') {
      const focusable = deepAll(INTERACTIVE).filter((e) => shown(e) && !e.disabled && e.tabIndex >= 0);
      const index = focusable.indexOf(target);
      focusable[(index + 1) % focusable.length]?.focus();
      effect = ' and moved to the next field';
    }
    return { ok: true, cursor: where(), text: `Pressed ${keyName} on ${describe(target)}${effect}.` };
  }

  // MARK: Forms, for Double Tap

  const FIELDS = 'input,textarea,select,[contenteditable=""],[contenteditable=true],[role=textbox],[role=searchbox],[role=combobox]';
  /** Input types that hold no text Nook could write. */
  const NOT_TEXT = new Set(['hidden', 'button', 'submit', 'reset', 'image', 'file', 'checkbox', 'radio', 'range', 'color']);
  const FORM_LIMIT = 80;
  const PIECE_LIMIT = 600;

  /** Double Tap's names for a field (`UIControl.role` on the Mac): field, textarea, combobox, search, password. */
  function fieldRole(element) {
    const tag = element.tagName.toLowerCase();
    if (tag === 'textarea' || element.isContentEditable) return 'textarea';
    if (tag === 'select') return 'combobox';
    const role = element.getAttribute('role');
    if (role === 'combobox') return 'combobox';
    if (role === 'searchbox') return 'search';
    if (tag === 'input') {
      const type = (element.type || 'text').toLowerCase();
      if (type === 'password') return 'password';
      if (type === 'search') return 'search';
    }
    return 'field';
  }

  function fieldValue(element) {
    if (element.type === 'password') return '';
    if (element.tagName === 'SELECT') return clean(element.selectedOptions?.[0]?.text || '');
    if (element.isContentEditable) return String(element.innerText || '');
    return String(element.value ?? '');
  }

  /** The button that sends the form a field is in (or the page's only form), never one that pays or deletes: Nook
   *  decides that on the Mac (`DoubleTapLogic.submitButton`), so every candidate goes along with its label. */
  function buttonsNear(fields) {
    const forms = new Set(fields.map((f) => f.form || f.closest?.('form')).filter(Boolean));
    const scope = forms.size === 1 ? [...forms][0] : document;
    const buttons = Array.from(scope.querySelectorAll('button,input[type=submit],input[type=button],[role=button]'))
      .filter((b) => shown(b) && !b.disabled && b.getAttribute('aria-disabled') !== 'true')
      .slice(0, 60);
    const preferred = buttons.findIndex((b) => b.type === 'submit' || b.getAttribute('type') === 'submit');
    return { buttons: buttons.map((b) => ({ ref: refFor(b), label: clip(nameOf(b), 80) })), preferred };
  }

  /**
   * The fillable fields of the page in front, for Double Tap: one JSON text with each field (its ref, role, label,
   * value, focus), the page's text around them in reading order, the buttons that could send it, and what is selected
   * or focused. Password values never leave the page.
   */
  function form() {
    const fields = [];
    const pieces = [];
    const active = document.activeElement;
    const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    let skipUntil = null;
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (skipUntil && skipUntil.contains(node)) continue;
      skipUntil = null;
      if (node.nodeType === Node.TEXT_NODE) {
        const text = clean(node.textContent);
        const parent = node.parentElement;
        if (!text || !parent || !shown(parent) || parent.closest('script,style,noscript,button,select,option')) continue;
        if (pieces.length < PIECE_LIMIT && pieces[pieces.length - 1]?.text !== text) pieces.push({ text: clip(text, 300) });
        continue;
      }
      const element = node;
      if (!element.matches(FIELDS)) continue;
      // A field's own text (a contenteditable body, a select's options) is its value, not text around it.
      skipUntil = element;
      if (fields.length >= FORM_LIMIT || !shown(element)) continue;
      if (element.tagName === 'INPUT' && NOT_TEXT.has((element.type || 'text').toLowerCase())) continue;
      if (element.isContentEditable && element.parentElement?.closest('[contenteditable=""],[contenteditable=true]')) continue;
      const role = fieldRole(element);
      const disabled = element.disabled || element.getAttribute('aria-disabled') === 'true';
      const readOnly = element.readOnly || element.getAttribute('aria-readonly') === 'true';
      const label = clip(nameOf(element) || clean(element.getAttribute('placeholder')) || clean(element.name), 120);
      const entry = {
        ref: refFor(element), role, label, value: clip(fieldValue(element), 4_000),
        focused: element === active || element.contains(active), secure: role === 'password',
        settable: !disabled && !readOnly, placeholder: clip(clean(element.getAttribute('placeholder')), 80),
        autocomplete: clean(element.getAttribute('autocomplete')), type: clean(element.type || '')
      };
      if (element.tagName === 'SELECT') entry.options = Array.from(element.options).slice(0, 40).map((o) => clip(clean(o.text), 60));
      pieces.push({ field: fields.length });
      fields.push(entry);
    }
    const elements = fields.map((f) => elementOf.get(f.ref)?.deref()).filter(Boolean);
    const { buttons, preferred } = buttonsNear(elements);
    const focus = fields.find((f) => f.focused);
    const page = {
      title: document.title || '', url: location.href, fields, pieces, buttons, preferred,
      selection: clip(clean(String(getSelection() || '')), 4_000),
      focus: focus ? { role: focus.role, empty: !clean(focus.value), placeholder: focus.placeholder, secure: focus.secure } : null
    };
    return { ok: true, text: JSON.stringify(page) };
  }

  /** Writes a field's value the way `type` does, without the ring or scrolling: Double Tap writes many at once. */
  /** Sets a field's whole value at once, as Double Tap's fill does (React-safe), and says whether it took. */
  function fillValue(field, value) {
    if (field.type === 'password' || field.disabled || field.readOnly) return false;
    if (field.tagName === 'SELECT') {
      const want = value.trim().toLowerCase();
      // Empty (Undo): back to the list's empty choice, or to none.
      const option = want
        ? Array.from(field.options).find((o) => clean(o.text).toLowerCase() === want || o.value.toLowerCase() === want)
          || Array.from(field.options).find((o) => clean(o.text).toLowerCase().includes(want))
        : Array.from(field.options).find((o) => !clean(o.text));
      if (option) field.value = option.value;
      else if (!want) field.selectedIndex = -1;
      else return false;
    } else if (field.isContentEditable) {
      field.focus?.({ preventScroll: true });
      document.execCommand('selectAll', false, null);
      if (value) document.execCommand('insertText', false, value);
      else document.execCommand('delete', false, null);
      return true;
    } else if ('value' in field) {
      const setter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), 'value')?.set;
      if (setter) setter.call(field, value);
      else field.value = value;
    } else {
      return false;
    }
    field.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: value }));
    field.dispatchEvent(new Event('change', { bubbles: true }));
    field.dispatchEvent(new Event('blur'));
    return true;
  }

  /** Fills several fields in one go (`values`: [{ ref, value }]) and says which took their value. */
  function fill(params = {}) {
    const values = Array.isArray(params.values) ? params.values.slice(0, FORM_LIMIT) : [];
    if (!values.length) return { ok: false, error: 'Nothing to fill in.' };
    const written = [];
    let first = null;
    // A rich text field takes its text through the focus: the cursor goes back where the user had it afterwards.
    const active = document.activeElement;
    for (const item of values) {
      const field = elementOf.get(String(item?.ref || ''))?.deref();
      if (!field || !field.isConnected) continue;
      if (fillValue(field, String(item.value ?? ''))) {
        written.push(item.ref);
        first = first || field;
      }
    }
    if (active && active !== document.activeElement) active.focus?.({ preventScroll: true });
    // The same cursor and badge as Nook's own typing show where the form was filled; Double Tap does not wait for it.
    if (first) {
      const at = centerOf(first);
      moveTo(at.x, at.y, `${say('cursorType')} · ${written.length}×`).then(pulse, () => {});
    }
    if (!written.length) return { ok: false, error: 'The page did not take any of the values.' };
    return { ok: true, element: `${written.length} field${written.length === 1 ? '' : 's'}`, text: JSON.stringify({ written }) };
  }

  // MARK: Double Tap's text at the cursor

  /** Longest text `focus` gives (a long mail, a document in a text box); a longer one is left to the Mac. */
  const FOCUS_LIMIT = 200_000;
  const BLOCKS = new Set(['ADDRESS', 'ARTICLE', 'ASIDE', 'BLOCKQUOTE', 'DD', 'DIV', 'DL', 'DT', 'FIGCAPTION', 'FIGURE',
    'FOOTER', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HEADER', 'HR', 'LI', 'MAIN', 'NAV', 'OL', 'P', 'PRE', 'SECTION', 'TABLE',
    'TR', 'UL']);

  /** The editable element that has the keyboard (or `ref`): a text field, a text area, or a rich text editor's root. */
  function editable(params = {}) {
    let element = params.ref ? elementOf.get(String(params.ref))?.deref() : null;
    if (!element) {
      element = document.activeElement;
      // A focus inside a frame's or a shadow root's own document: follow it to the field itself.
      while (element?.shadowRoot?.activeElement) element = element.shadowRoot.activeElement;
    }
    if (!element || !element.isConnected || element === document.body && !element.isContentEditable) return null;
    if (element.isContentEditable) {
      // The editor's root, so the text is the whole document and not one paragraph.
      while (element.parentElement?.isContentEditable) element = element.parentElement;
      return element;
    }
    if (element.tagName === 'TEXTAREA') return element;
    if (element.tagName === 'INPUT' && !NOT_TEXT.has((element.type || 'text').toLowerCase())) return element;
    return null;
  }

  /**
   * The text of a rich text editor as one string, with where each part of it lives: text nodes as they are, a line break
   * for <br> and between blocks. Offsets in the string map back to the DOM (`pointAt`) and from it (`offsetOf`).
   */
  function textModel(root) {
    const parts = [];
    let text = '';
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (node.nodeType === Node.TEXT_NODE) {
        const data = node.data;
        // The page's own indentation between blocks is not text the user sees.
        if (!data || (/^\s*$/.test(data) && data.includes('\n') && !node.parentElement?.closest('pre'))) continue;
        parts.push({ node, start: text.length, length: data.length });
        text += data;
      } else if (node.tagName === 'BR') {
        parts.push({ node, start: text.length, length: 1, br: true });
        text += '\n';
      } else if (BLOCKS.has(node.tagName) && text && !text.endsWith('\n')) {
        parts.push({ node, start: text.length, length: 1, before: true });
        text += '\n';
      }
      if (text.length > FOCUS_LIMIT) break;
    }
    return { text, parts };
  }

  /** The place in the DOM of offset `at` of a text model, for a Range. */
  function pointAt(model, root, at) {
    for (const part of model.parts) {
      if (at > part.start + part.length) continue;
      if (part.node.nodeType === Node.TEXT_NODE) return { node: part.node, offset: Math.max(0, at - part.start) };
      const parent = part.node.parentNode;
      const index = Array.prototype.indexOf.call(parent.childNodes, part.node);
      // Before a block's line break is the end of what came before; after it, the block's own start.
      if (at <= part.start) return { node: parent, offset: index };
      return part.before ? { node: part.node, offset: 0 } : { node: parent, offset: index + 1 };
    }
    return { node: root, offset: root.childNodes.length };
  }

  /** The offset in a text model of a DOM point (a selection's end). */
  function offsetOf(model, root, container, offset) {
    if (container.nodeType === Node.TEXT_NODE) {
      const part = model.parts.find((p) => p.node === container);
      if (part) return part.start + Math.min(offset, part.length);
    }
    const point = document.createRange();
    try {
      point.setStart(container, offset);
    } catch {
      return model.text.length;
    }
    // The first part at or after the point.
    for (const part of model.parts) {
      if (point.comparePoint(part.node, 0) >= 0) return part.start;
    }
    return model.text.length;
  }

  /**
   * What the user is writing in, for Double Tap: the editable element with the keyboard, its whole text, and the
   * selection in it (UTF-16 offsets, the cursor when they are equal). Nothing from a password or sign-in code field.
   */
  function focus(params = {}) {
    const field = editable(params);
    const page = { title: document.title || '', url: location.href };
    if (!field) return { ok: true, text: JSON.stringify({ ...page, editable: false }) };
    if (secret(field)) return { ok: true, text: JSON.stringify({ ...page, editable: true, secure: true }) };
    const writable = !(field.disabled || field.readOnly || field.getAttribute('aria-readonly') === 'true');
    let text = '';
    let start = 0;
    let end = 0;
    if (field.isContentEditable) {
      const model = textModel(field);
      text = model.text;
      const selection = getSelection();
      if (selection?.rangeCount && field.contains(selection.anchorNode)) {
        const range = selection.getRangeAt(0);
        start = offsetOf(model, field, range.startContainer, range.startOffset);
        end = offsetOf(model, field, range.endContainer, range.endOffset);
      } else {
        start = end = text.length;
      }
    } else {
      text = String(field.value ?? '');
      start = field.selectionStart ?? text.length;
      end = field.selectionEnd ?? start;
    }
    if (text.length > FOCUS_LIMIT) return { ok: true, text: JSON.stringify({ ...page, editable: true, tooLong: true }) };
    return {
      ok: true,
      text: JSON.stringify({
        ...page, editable: true, writable, ref: refFor(field), role: fieldRole(field), label: clip(nameOf(field) || '', 120),
        text, start: Math.min(start, end), end: Math.max(start, end), rich: field.isContentEditable
      })
    };
  }

  /** Selects `start`…`end` of a field's text, as `focus` counted it. */
  function selectIn(field, start, end) {
    field.focus?.({ preventScroll: true });
    if (field.isContentEditable) {
      const model = textModel(field);
      const from = pointAt(model, field, start);
      const to = pointAt(model, field, end);
      const range = document.createRange();
      range.setStart(from.node, from.offset);
      range.setEnd(to.node, to.offset);
      const selection = getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      return model;
    }
    field.setSelectionRange?.(start, end);
    return null;
  }

  /**
   * Types `value` over the selection the way the user's typing does (`insertText`), so the editor's own undo takes it back
   * and frameworks see it; a field that refuses gets its value set the React-safe way. True when the text is there now.
   */
  function typeOver(field, value) {
    const before = field.isContentEditable ? field.innerText : String(field.value ?? '');
    const done = value
      ? document.execCommand('insertText', false, value)
      : document.execCommand('delete', false, null);
    const after = field.isContentEditable ? field.innerText : String(field.value ?? '');
    if (done && after !== before) return true;
    if (field.isContentEditable || !('value' in field)) return false;
    const start = field.selectionStart ?? before.length;
    const end = field.selectionEnd ?? start;
    setValue(field, before.slice(0, start) + value + before.slice(end), value);
    field.setSelectionRange?.(start + value.length, start + value.length);
    field.dispatchEvent(new Event('change', { bubbles: true }));
    return String(field.value ?? '') !== before || !value;
  }

  /** Shows Nook's cursor at a field, without waiting for it. */
  function markAt(field, count) {
    const at = centerOf(field);
    moveTo(at.x, at.y, `${say('cursorType')}${count ? ` · ${count}×` : ''}`).then(pulse, () => {});
  }

  /**
   * Double Tap writes at the cursor: `value` goes where the user's cursor is in the field that has the keyboard (or
   * `ref`), over the selection. Never into a password or sign-in code field.
   */
  function insert(params = {}) {
    const field = editable(params);
    if (!field) return { ok: false, error: 'No text field has the keyboard on this page.' };
    if (secret(field)) return { ok: false, error: 'Nook does not type into password or sign-in code fields.' };
    if (field.disabled || field.readOnly) return { ok: false, error: `${describe(field)} cannot be edited.` };
    const value = String(params.value ?? '');
    // `start`/`end` from `focus`: the selection the user had then, put back when the page lost it meanwhile.
    if (Number.isInteger(params.start) && Number.isInteger(params.end)) selectIn(field, params.start, params.end);
    else field.focus?.({ preventScroll: true });
    if (!typeOver(field, value)) return { ok: false, error: `${describe(field)} did not take the text.` };
    markAt(field, 0);
    return { ok: true, element: describe(field), text: JSON.stringify({ written: value.length }) };
  }

  /**
   * Double Tap changes parts of the text being edited: `edits` [{ start, end, find, value }] by `focus`'s offsets. Each part
   * must still read `find` there (spaces evened out), else it is looked for again, and changed only when it is there once.
   * The last part goes first, so the others keep their place. Says how many changed.
   */
  function replace(params = {}) {
    const field = editable(params);
    if (!field) return { ok: false, error: 'No text field has the keyboard on this page.' };
    if (secret(field)) return { ok: false, error: 'Nook does not type into password or sign-in code fields.' };
    if (field.disabled || field.readOnly) return { ok: false, error: `${describe(field)} cannot be edited.` };
    const even = (text) => String(text ?? '').replace(/\s+/g, ' ').trim();
    const edits = (Array.isArray(params.edits) ? params.edits : []).slice(0, 20)
      .map((edit, index) => ({ ...edit, index }))
      .filter((e) => typeof e.find === 'string' && e.find && typeof e.value === 'string')
      .sort((a, b) => (b.start ?? 0) - (a.start ?? 0));
    const parts = [];
    for (const edit of edits) {
      const text = field.isContentEditable ? textModel(field).text : String(field.value ?? '');
      let start = Number.isInteger(edit.start) ? edit.start : -1;
      let end = Number.isInteger(edit.end) ? edit.end : -1;
      if (start < 0 || end > text.length || even(text.slice(start, end)) !== even(edit.find)) {
        const first = text.indexOf(edit.find);
        if (first < 0 || text.indexOf(edit.find, first + 1) >= 0) continue;
        start = first;
        end = first + edit.find.length;
      }
      selectIn(field, start, end);
      if (typeOver(field, edit.value)) parts.push(edit.index);
    }
    if (!parts.length) return { ok: false, error: 'None of the parts could be changed on the page.' };
    markAt(field, parts.length);
    // `parts`: the place in `edits` of each part that changed.
    return { ok: true, element: describe(field), text: JSON.stringify({ changed: parts.length, parts: parts.sort((a, b) => a - b) }) };
  }

  /** Whether text or an element is on the page (or gone) now; the service worker asks again until it is. */
  function condition(params = {}) {
    let found = true;
    if (params.text) found = (document.body?.innerText || '').includes(params.text);
    if (found && params.selector) {
      try {
        found = !!document.querySelector(params.selector) || deepAll(params.selector).length > 0;
      } catch {
        return { ok: false, error: 'That is not a valid CSS selector.' };
      }
    }
    return { ok: true, met: params.gone ? !found : found };
  }

  /**
   * Waits until the page stops changing after an action (a menu opening, results coming in): no change for `idle` ms,
   * at most `limit` ms. So the next look sees what the action did, without a fixed wait.
   */
  function quiet(params = {}) {
    // In a background tab every timer waits about a second anyway: one wait is enough there.
    const idle = document.hidden ? 0 : Math.max(50, Math.min(Number(params.idle) || 120, 1000));
    const limit = Math.max(idle, Math.min(Number(params.limit) || 1200, 5000));
    return new Promise((resolve) => {
      const started = Date.now();
      let timer = null;
      // Only changes to what the page holds count: a carousel, a spinner or a CSS animation that keeps touching style
      // and class would otherwise keep every action waiting for the full limit. Nook's own cursor never counts.
      const observer = new MutationObserver((records) => {
        if (!records.some(meaningful)) return;
        clearTimeout(timer);
        timer = setTimeout(done, idle);
      });
      const done = () => {
        observer.disconnect();
        clearTimeout(timer);
        clearTimeout(cap);
        resolve({ ok: true, waited: Date.now() - started });
      };
      const cap = setTimeout(done, limit);
      observer.observe(document.documentElement, {
        subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: QUIET_ATTRIBUTES
      });
      timer = setTimeout(done, idle);
    });
  }

  /** The attributes whose change means the page shows something else (a menu opened, a field got its value). */
  const QUIET_ATTRIBUTES = ['open', 'hidden', 'disabled', 'value', 'checked', 'selected', 'src', 'href', 'aria-expanded',
    'aria-hidden', 'aria-busy', 'aria-selected', 'aria-checked', 'aria-invalid', 'aria-live'];

  function meaningful(record) {
    const node = record.target;
    if (cursor.host && (node === cursor.host || cursor.host.contains?.(node))) return false;
    return true;
  }

  /**
   * Everything Nook needs after an action, in one trip to the page: waits until the page is quiet, then whether it now
   * asks to sign in and what the user sees (`glance`). Three trips before; the page is asked once now.
   */
  async function after(params = {}) {
    const waited = params.wait === false ? { waited: 0 } : await quiet(params);
    return { ok: true, waited: waited.waited, signIn: signin(), look: glance(params) };
  }

  /**
   * What the user sees now, in short: the page and what can be used in view. It goes with the result of every action, so
   * Nook can take the next step without first looking again (one round less each time).
   */
  function glance(params = {}) {
    const limit = Math.max(5, Math.min(Number(params.limit) || 30, 80));
    const look = find({ limit, inView: true });
    const lines = look.text.split('\n\n')[1] || '(nothing to use in view)';
    const dialog = deepAll('dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true]').find(shown);
    const head = `Now: ${document.title || '(no title)'} | ${location.href}` + (dialog ? `\nA dialog is open: ${describe(dialog)}.` : '');
    return { ok: true, text: `${head}\nIn view:\n${lines}` };
  }

  /**
   * Whether the page asks the user to sign in: a password field they can see, or a field for a one-time code. Nook
   * never types there; it lets the user sign in and goes on after. Nothing of what is in those fields is read.
   */
  function signin() {
    const fields = deepAll('input[type=password],input[autocomplete~="one-time-code"],input[name*=otp i],input[id*=otp i]')
      .filter((field) => shown(field) && !field.disabled);
    const site = location.hostname.replace(/^www\./, '');
    return { ok: true, needed: fields.length > 0, site, url: location.href };
  }

  /**
   * What a step would touch, in the page's own words, before it runs: the element's name, and for typing that submits
   * (or Enter in a form field) the form's send button too. The side panel decides from this whether the step cannot be
   * undone (paying, sending, deleting…) and so always asks first. Nothing on the page changes.
   */
  function intent(params = {}) {
    const words = [];
    let field = null;
    if (params.ref || params.selector || params.text) {
      const { found } = element(params);
      if (found) {
        words.push(describe(found));
        field = found.tagName === 'LABEL' && found.control ? found.control : found;
      }
    } else {
      field = document.activeElement;
    }
    const submits = params.submit === true || (String(params.key || '').trim().toLowerCase() === 'enter' && field && field.tagName !== 'TEXTAREA');
    const form = submits ? field?.form || field?.closest?.('form') : null;
    if (form) {
      const button = form.querySelector('button[type=submit],input[type=submit],button:not([type])');
      if (button) words.push(describe(button));
    }
    return { ok: true, words: clip(words.join(' · '), 400) };
  }

  /**
   * The cursor, its badge's dot and the click ring in `cursor.ink`, or Nook's accent without one; the badge in Nook's
   * menu colors. The cursor's edge is dark on a light ink and white on a deep one, so it shows on any page.
   */
  function paintCursor() {
    const ink = cursor.ink || cursor.theme['--ink'] || '#f4f3f7';
    const edge = luminance(ink) > 0.45 ? (cursor.theme['--menu'] || '#171717') : '#ffffff';
    for (const element of [cursor.wrap, cursor.ring]) {
      if (!element) continue;
      for (const [name, value] of Object.entries(cursor.theme)) element.style.setProperty(name, value);
      element.style.setProperty('--ink', ink);
      element.style.setProperty('--edge', edge);
    }
  }

  /** Relative luminance (WCAG) of a #RRGGBB color, as `NookTheme.relativeLuminance`. */
  function luminance(hex) {
    const [r, g, b] = [1, 3, 5].map((i) => {
      const c = parseInt(hex.slice(i, i + 2), 16) / 255;
      return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }

  async function run(method, params) {
    // `_by`: the coding agent that takes this step (`driverOf` in the service worker); only a #RRGGBB color passes.
    const ink = params?._by?.colors?.[0];
    cursor.ink = typeof ink === 'string' && /^#[0-9a-f]{6}$/i.test(ink) ? ink : null;
    paintCursor();
    try {
      const handler = { find, read, click, type, scroll, key, condition, quiet, glance, signin, form, fill, focus, insert, replace, after, intent }[method];
      if (!handler) return { ok: false, error: `The page agent has no ${method}.` };
      return await handler(params || {});
    } catch (error) {
      return { ok: false, error: String(error?.message || error) };
    }
  }

  Object.defineProperty(globalThis, '__nookAgent', { value: Object.freeze({ run }), configurable: false });
})();
