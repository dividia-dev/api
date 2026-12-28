// Exercise the actual demo page with an isolated socket, without accounts or cameras.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');

async function exercise(browser, root) {
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  await page.route('**/*', route => {
    const {origin, pathname} = new URL(route.request().url());
    if (origin !== 'http://localhost' ||
        !['/cloud-api-demo-v3.html', '/WSPlayer.js', '/messageQueue.js'].includes(pathname))
      return route.abort();
    return route.fulfill({path:root + pathname});
  });
  await page.addInitScript(() => {
    window.connections = [];
    window.WebSocket = class {
      static OPEN = 1;
      constructor(url) {
        this.url = url;
        this.readyState = 1;
        connections.push(this);
      }
      send() {}
      close() { this.readyState = 3; }
    };
  });
  await page.goto('http://localhost/cloud-api-demo-v3.html');
  const result = await page.evaluate(() => {
    selectedDevice = {sDeviceID:'demo', sName:'Sample'};
    selectedCamera = {bCamera:2};
    token = 'sample+token';
    document.querySelector('#ws-url-override').value = 'wss://example.invalid/';
    startWebsocketStream(1);
    const socket = connections[0];
    socket.onopen();
    const status = () => document.querySelector('#live-status').textContent;
    const connected = status();
    socket.onmessage({data:JSON.stringify({type:'error', code:'invalid_token', error:'Denied'})});
    socket.onclose({code:1008, reason:'Denied'});
    const stopped = status();
    const restartEnabled = !document.querySelector('#btn-start-live').disabled;
    startWebsocketStream(1);
    connections[1].onopen();
    stopWebsocketStream();
    return {url:socket.url, connected, stopped, restartEnabled,
      closed:connections[1].readyState === 3, count:connections.length};
  });
  assert.deepEqual(errors, []);
  assert.deepEqual(result, {url:'wss://example.invalid/demo-cam2-pro1?token=sample%2Btoken',
    connected:'Connected, buffering...', stopped:'Stopped: Denied (invalid_token)',
    restartEnabled:true, closed:true, count:2});
  console.log('PASS demo connection, server stop, restart and teardown', root);
  await page.close();
}

(async () => {
  const browser = await chromium.launch({channel:'chrome', args:['--no-sandbox']});
  try {
    for (const root of ['.', 'site']) await exercise(browser, root);
  } finally { await browser.close(); }
})().catch(error => {console.error(error); process.exitCode = 1;});
