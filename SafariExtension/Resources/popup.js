(() => {
  'use strict';
  const D = globalThis.ReyDLDetect;
  const ext = globalThis.browser || globalThis.chrome;

  async function activeTab() {
    const tabs = await ext.tabs.query({ active: true, currentWindow: true });
    return tabs && tabs[0];
  }

  async function open(url, referer) {
    const tab = await activeTab();
    const target = D.handoffURL(url, { referer, source: 'safari-popup' });
    if (tab && tab.id !== undefined) await ext.tabs.update(tab.id, { url: target });
    window.close();
  }

  async function init() {
    const stored = await ext.storage.local.get('mode');
    const mode = D.normalizeMode(stored && stored.mode);
    document.querySelectorAll('input[name=mode]').forEach((input) => {
      input.checked = input.value === mode;
      input.addEventListener('change', () => ext.storage.local.set({ mode: input.value }));
    });

    const tab = await activeTab();
    document.getElementById('send-page').addEventListener('click', () => {
      if (tab && D.isHTTP(tab.url)) open(tab.url, tab.url);
    });

    const list = document.getElementById('links');
    let result = null;
    try { result = await ext.tabs.sendMessage(tab.id, { type: 'reydl:collect' }); } catch (_) {}
    list.textContent = '';
    const links = (result && result.links) || [];
    if (!links.length) {
      const li = document.createElement('li');
      li.className = 'muted';
      li.textContent = 'No downloadable files found.';
      list.appendChild(li);
      return;
    }
    for (const url of links) {
      const li = document.createElement('li');
      const span = document.createElement('span');
      span.textContent = decodeURIComponent(new URL(url).pathname.split('/').pop() || url);
      span.title = url;
      const btn = document.createElement('button');
      btn.textContent = 'ReyDL';
      btn.addEventListener('click', () => open(url, result.page));
      li.append(span, btn);
      list.appendChild(li);
    }
  }

  init();
})();
