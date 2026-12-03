'use strict';

// node --test command-cloud-server-example/server.test.js  (Node 18+). The example's --uom choice: the codes Dividia reads, and
// what each one sends. No server is started and nothing is sent anywhere.

const test = require('node:test');
const assert = require('node:assert');
const { spawnSync } = require('node:child_process');
const path = require('node:path');

const SERVER = path.join(__dirname, 'server.js');
const { weights, UOMS, sampleTicket } = require(SERVER);

test('--uom with a value Dividia does not read stops before the server starts', () => {
  for (const bad of ['bad', 'LB', 'tn', '']) {
    const run = spawnSync(process.execPath, [SERVER, '--uom', bad], { encoding: 'utf8', timeout: 10000, env: { PATH: process.env.PATH } });
    assert.strictEqual(run.status, 1, `--uom ${JSON.stringify(bad)}`);
    assert.match(run.stderr, /--uom must be one of lb, kg, TN, t\./);
  }
});

test('each --uom sends the truck in its unit and the quantity Dividia reads', () => {
  assert.deepStrictEqual(UOMS, ['lb', 'kg', 'TN', 't']);
  // 74,000 lb gross, 27,000 lb tare: 47,000 lb net = 23.5 US tons; in kg 33,566 - 12,247 = 21,319 kg = 21.32 t
  const lb = weights(74000, 27000, 'lb');
  assert.deepStrictEqual([lb.gross, lb.net, lb.quantity], [{ value: 74000, uom: 'lb' }, { value: 47000, uom: 'lb' }, { value: 47000, uom: 'lb' }]);
  const tn = weights(74000, 27000, 'TN');
  assert.deepStrictEqual([tn.net, tn.quantity], [{ value: 47000, uom: 'lb' }, { value: 23.5, uom: 'TN' }]);
  const kg = weights(74000, 27000, 'kg');
  assert.deepStrictEqual([kg.gross, kg.tare, kg.net, kg.quantity],
    [{ value: 33566, uom: 'kg' }, { value: 12247, uom: 'kg' }, { value: 21319, uom: 'kg' }, { value: 21319, uom: 'kg' }]);
  const t = weights(74000, 27000, 't');
  assert.deepStrictEqual([t.net, t.quantity], [{ value: 21319, uom: 'kg' }, { value: 21.32, uom: 't' }]);
});

test('a sample ticket carries its weights on vehicle and its quantity on product (lb by default)', () => {
  const ticket = sampleTicket({ locationId: 'PLANT-1', locationName: 'Plant 1', scaleId: 'S1' });
  for (const key of ['gross', 'tare', 'net', 'maxGVW']) assert.strictEqual(ticket.vehicle[key].uom, 'lb', key);
  assert.strictEqual(ticket.product.quantity.uom, 'lb');
  assert.strictEqual(ticket.product.quantity.value, ticket.vehicle.net.value);
  assert.deepStrictEqual([ticket.location, ticket.scaleId], [{ id: 'PLANT-1', name: 'Plant 1' }, 'S1']);
});
