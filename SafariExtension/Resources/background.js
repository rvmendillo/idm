// Sets the default mode on install. All other logic lives in content.js and popup.js.
const ext = globalThis.browser || globalThis.chrome;
ext.runtime.onInstalled.addListener(async () => {
  const current = await ext.storage.local.get('mode');
  if (!current || !current.mode) await ext.storage.local.set({ mode: 'app' });
});
