// Loads content.js in a fake browser environment and checks interception per mode.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const RES = path.join(__dirname, '../../SafariExtension/Resources');

function setup(mode) {
  const listeners = {};
  const assigned = [];
  let storageListener = null;
  const ctx = {
    console,
    URL,
    location: { href: 'https://site.com/page', assign: (u) => assigned.push(u) },
    document: {
      baseURI: 'https://site.com/page',
      addEventListener: (name, fn) => { listeners[name] = fn; },
    },
    browser: {
      storage: {
        local: { get: async () => ({ mode }) },
        onChanged: { addListener: (fn) => { storageListener = fn; } },
      },
      runtime: { onMessage: { addListener: () => {} } },
    },
  };
  ctx.window = { location: ctx.location };
  ctx.globalThis = ctx;
  vm.createContext(ctx);
  vm.runInContext(fs.readFileSync(path.join(RES, 'detect.js'), 'utf8'), ctx);
  vm.runInContext(fs.readFileSync(path.join(RES, 'content.js'), 'utf8'), ctx);
  const click = (href, extra = {}) => {
    const anchor = { href, getAttribute: (k) => (k === 'href' ? href : extra[k] ?? null), hasAttribute: (k) => k in extra };
    let prevented = false;
    listeners.click({
      button: 0, defaultPrevented: false, altKey: false, metaKey: false,
      target: { closest: () => anchor },
      preventDefault: () => { prevented = true; }, stopImmediatePropagation: () => {},
    });
    return prevented;
  };
  return { click, assigned, setMode: (m) => storageListener({ mode: { newValue: m } }, 'local') };
}

const tick = () => new Promise((r) => setImmediate(r));

test('app mode hands download links to ReyDL', async () => {
  const env = setup('app');
  await tick();
  assert.strictEqual(env.click('https://cdn.com/f.zip'), true);
  assert.strictEqual(env.assigned.length, 1);
  assert.ok(env.assigned[0].startsWith('reydl://add?url=https%3A%2F%2Fcdn.com%2Ff.zip'));
  assert.ok(env.assigned[0].includes('referer=https%3A%2F%2Fsite.com%2Fpage'));
});

test('app mode leaves normal navigation alone', async () => {
  const env = setup('app');
  await tick();
  assert.strictEqual(env.click('https://site.com/other'), false);
  assert.strictEqual(env.assigned.length, 0);
});

test('safari mode never intercepts', async () => {
  const env = setup('safari');
  await tick();
  assert.strictEqual(env.click('https://cdn.com/f.zip'), false);
  assert.strictEqual(env.assigned.length, 0);
});

test('mode change takes effect live', async () => {
  const env = setup('app');
  await tick();
  env.setMode('safari');
  assert.strictEqual(env.click('https://cdn.com/f.zip'), false);
  env.setMode('app');
  assert.strictEqual(env.click('https://cdn.com/f.zip'), true);
});
