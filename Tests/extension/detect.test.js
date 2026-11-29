// Run: node --test Tests/extension
const test = require('node:test');
const assert = require('node:assert');
const D = require('../../SafariExtension/Resources/detect.js');

test('detects file links', () => {
  for (const u of [
    'https://ex.com/a.zip', 'https://ex.com/a/b/movie.MKV', 'https://ex.com/x.pdf?sig=1',
    'https://ex.com/files/app.ipa#x', 'https://ex.com/download/123', 'https://ex.com/get?download=1',
    'https://s3.amazonaws.com/b/k?response-content-disposition=attachment', 'http://ex.com/song.flac',
  ]) assert.ok(D.looksDownloadable(u, false), u);
});

test('ignores normal pages and non-http', () => {
  for (const u of [
    'https://ex.com/', 'https://ex.com/about', 'https://ex.com/index.html', 'https://ex.com/page.php?id=2',
    'https://ex.com/downloads.html', 'javascript:alert(1)', 'mailto:a@b.c', 'data:text/plain,hi', 'blob:https://ex.com/x', null,
  ]) assert.ok(!D.looksDownloadable(u, false), String(u));
});

test('download attribute always wins for http(s)', () => {
  assert.ok(D.looksDownloadable('https://ex.com/whatever', true));
  assert.ok(!D.looksDownloadable('blob:https://ex.com/x', true), 'blob URLs only exist inside Safari');
});

test('handoff URL encodes everything and round-trips', () => {
  const target = 'https://cdn.ex.com/a b/f.zip?t=1&x=2#frag';
  const link = D.handoffURL(target, { name: 'f&g.zip', referer: 'https://ex.com/p?q=1' });
  assert.ok(link.startsWith('reydl://add?url='));
  const q = new URL(link.replace('reydl://add', 'https://h/add')).searchParams;
  assert.strictEqual(q.get('url'), target);
  assert.strictEqual(q.get('name'), 'f&g.zip');
  assert.strictEqual(q.get('referer'), 'https://ex.com/p?q=1');
  assert.strictEqual(q.get('source'), 'safari');
});

test('non-http referer is dropped', () => {
  const link = D.handoffURL('https://ex.com/a.zip', { referer: 'javascript:x' });
  assert.ok(!link.includes('referer'));
});

test('mode normalization', () => {
  assert.strictEqual(D.normalizeMode('safari'), 'safari');
  assert.strictEqual(D.normalizeMode('app'), 'app');
  assert.strictEqual(D.normalizeMode(undefined), 'app');
  assert.strictEqual(D.normalizeMode('junk'), 'app');
});

test('collectMedia finds media + downloadable links, dedups, resolves relative', () => {
  const el = (attrs) => ({ getAttribute: (k) => attrs[k] ?? null, hasAttribute: (k) => k in attrs });
  const doc = {
    querySelectorAll(sel) {
      if (sel.startsWith('video')) return [el({ src: '/v.mp4' }), el({ src: 'https://cdn.x/a.m3u8' }), el({ src: 'blob:x' })];
      return [el({ href: '/v.mp4' }), el({ href: 'about.html' }), el({ href: 'f', download: '' })];
    },
  };
  const out = D.collectMedia(doc, 'https://site.com/page/');
  assert.deepStrictEqual(out.sort(), ['https://cdn.x/a.m3u8', 'https://site.com/page/f', 'https://site.com/v.mp4'].sort());
});
