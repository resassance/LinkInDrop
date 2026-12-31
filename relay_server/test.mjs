import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { once } from 'node:events';
import { WebSocket } from 'ws';
import { createRelay } from './server.mjs';

function connect(base, role, room, id) {
  return new WebSocket(`${base}/${role}?room=${room}${id ? `&id=${id}` : ''}`);
}

test('joins are matched to the selected room and carry binary bytes', async () => {
  const relay = createRelay();
  const port = await relay.listen(0);
  const base = `ws://127.0.0.1:${port}`;
  const room = crypto.randomBytes(32).toString('base64url');
  const host = connect(base, 'host', room);
  await once(host, 'open');
  try {
    const request = once(host, 'message');
    const client = connect(base, 'join', room);
    await once(client, 'open');
    const [{ id }] = [(JSON.parse((await request)[0].toString()))];
    const accepted = connect(base, 'accept', room, id);
    await once(accepted, 'open');
    const forward = once(accepted, 'message');
    client.send(Buffer.from([0, 1, 2, 255]));
    assert.deepEqual(Buffer.from((await forward)[0]), Buffer.from([0, 1, 2, 255]));
    const back = once(client, 'message');
    accepted.send(Buffer.from('reply'));
    assert.equal((await back)[0].toString(), 'reply');
    client.terminate();
    accepted.terminate();
  } finally { host.terminate(); await relay.close(); }
});

test('unknown rooms, malformed tokens and duplicate hosts are rejected', async () => {
  const relay = createRelay();
  const port = await relay.listen(0);
  const base = `ws://127.0.0.1:${port}`;
  const room = crypto.randomBytes(32).toString('base64url');
  async function rejected(role, token) {
    const ws = connect(base, role, token);
    const error = await once(ws, 'error');
    assert.match(error[0].message, /Unexpected server response/);
  }
  try {
    await rejected('join', room);
    await rejected('host', 'bad');
    const host = connect(base, 'host', room);
    await once(host, 'open');
    await rejected('host', room);
    host.terminate();
  } finally { await relay.close(); }
});

test('a host can publish private routes and revoke them without losing its room', { timeout: 10000 }, async t => {
  const relay = createRelay();
  t.after(() => relay.close());
  const base = 'ws://127.0.0.1:' + await relay.listen(0);
  const token = () => crypto.randomBytes(32).toString('base64url');
  const room = token(), alias = token(), other = token();
  const owner = connect(base, 'host', other);
  await once(owner, 'open');
  const host = new WebSocket(base + '/host?room=' + room + '&routes=1');
  const read = async () => JSON.parse((await once(host, 'message'))[0].toString());
  try {
    assert.equal((await read()).type, 'routes');
    host.send(JSON.stringify({ type: 'routes', rooms: [alias, other] }));
    assert.equal((await read()).count, 1);
    const opened = read();
    const client = connect(base, 'join', alias);
    await once(client, 'open');
    const {id, type} = await opened;
    assert.equal(type, 'open');
    const accepted = connect(base, 'accept', room, id);
    await once(accepted, 'open');
    const forward = once(accepted, 'message');
    client.send(Buffer.from('ok'));
    assert.equal((await forward)[0].toString(), 'ok');
    client.terminate();
    accepted.terminate();
    host.send(JSON.stringify({ type: 'routes', rooms: [] }));
    assert.equal((await read()).count, 0);
    assert.match((await once(connect(base, 'join', alias), 'error'))[0].message, /503/);
    assert.match((await once(connect(base, 'host', other), 'error'))[0].message, /409/);
    assert.match((await once(connect(base, 'host', room), 'error'))[0].message, /409/);
  } finally { owner.terminate(); host.terminate(); }
});
