// node --test scripts/user-stream.test.mjs
import assert from 'node:assert/strict';
import { mock, test } from 'node:test';

const opened = [];
globalThis.window = new EventTarget();
globalThis.EventSource = class extends EventTarget {
  static OPEN = 1;
  readyState = 0;
  constructor() { super(); opened.push(this); }
  open() { this.readyState = 1; this.onopen(); }
  close() { this.readyState = 2; }
};
const live = () => opened.filter((s) => s.readyState !== 2);
const { listenToUserStream } = await import('../src/lib/stores/user-stream.ts');

test('listeners share one connection, through a drop, until the last leaves', () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  const got = [];
  const on = (name) => ({ events: { ping: () => got.push(name) }, onopen: () => got.push(`${name} open`) });
  const ping = () => { got.length = 0; live()[0].dispatchEvent(new Event('ping')); return got.join(); };

  const stopA = listenToUserStream('', on('a'));
  live()[0].open();
  const stopB = listenToUserStream('', on('b'));
  assert.equal(opened.length, 1);
  assert.deepEqual(got, ['a open', 'b open']);
  assert.equal(ping(), 'a,b');

  // Two failures in a row: waits 1s, then 2s.
  live()[0].onerror();
  assert.equal(live().length, 0);
  mock.timers.tick(1000);
  live()[0].onerror();
  mock.timers.tick(1999);
  assert.equal(live().length, 0);
  mock.timers.tick(1);
  assert.equal(live().length, 1);
  assert.equal(ping(), 'a,b');

  stopA();
  stopA();
  assert.equal(ping(), 'b');
  live()[0].onerror();
  window.dispatchEvent(new Event('online'));
  mock.timers.tick(60_000);
  assert.equal(live().length, 1);

  live()[0].onerror();
  stopB();
  window.dispatchEvent(new Event('online'));
  mock.timers.tick(60_000);
  assert.equal(live().length, 0);
});
