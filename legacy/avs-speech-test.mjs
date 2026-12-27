// SPDX-FileCopyrightText: 2026 Joe Freeman joe@freemansoft.com
//
// SPDX-License-Identifier: MIT
//
// Asks Alexa a spoken question and saves the spoken answer. Run it through avs-check.sh --speech.
// Usage: avs-speech-test.mjs config.json gateway-url question   (access token on stdin)
// Sends the same messages as AVS Device SDK 3.0.0:
//   downchannel, VerifyGateway, AddOrUpdateReport, SynchronizeState, Recognize
import http2 from 'node:http2';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [cfgPath, firstGateway, question] = process.argv.slice(2);
const cfg = JSON.parse(readFileSync(cfgPath, 'utf8'));
const { clientId, productId } = cfg.deviceInfo ?? cfg;
const token = readFileSync(0, 'utf8').trim();
const serial = 'avs-check-1';
const sleep = ms => new Promise(r => setTimeout(r, ms));
const fail = msg => { console.log(`STEP 4 FAILED: ${msg}`); process.exit(1); };
setTimeout(() => fail('timed out after 90 seconds'), 90000).unref();

const directives = [];         // every directive received, on any stream
const audio = new Map();       // Content-ID -> audio bytes

function onPart(raw) {
  const split = raw.indexOf('\r\n\r\n');
  if (split < 0) return;
  const head = raw.subarray(0, split).toString();
  const body = raw.subarray(split + 4);
  if (/application\/json/i.test(head)) {
    let d;
    try { d = JSON.parse(body.toString()).directive; } catch { return; }
    if (!d) return;
    directives.push(d);
    console.log(`  received ${d.header.namespace}.${d.header.name}`);
    if (d.header.name === 'Exception') console.log(`    ${d.payload.code}: ${d.payload.description}`);
  } else {
    const id = head.match(/Content-ID:\s*<?([^>\r\n]+)>?/i);
    if (id) audio.set(id[1], Buffer.from(body));
  }
}

// Splits a multipart response into parts as they arrive.
function multipart(boundary) {
  const mark = Buffer.from(`\r\n--${boundary}`);
  let buf = Buffer.from('\r\n'), started = false;
  return chunk => {
    buf = Buffer.concat([buf, chunk]);
    for (let at; (at = buf.indexOf(mark)) >= 0;) {
      if (started) onPart(buf.subarray(0, at));
      started = true;
      buf = buf.subarray(at + mark.length);
    }
  };
}

// Resolves once the response ends, or once headers arrive when keepOpen is set.
function request(session, method, path, { type, body, keepOpen } = {}) {
  return new Promise((resolve, reject) => {
    const headers = { ':method': method, ':path': path, authorization: `Bearer ${token}` };
    if (type) headers['content-type'] = type;
    const s = session.request(headers, { endStream: !body });
    let status, parse, text = '';
    s.on('response', h => {
      status = h[':status'];
      const b = /boundary="?([^";]+)"?/i.exec(h['content-type'] ?? '');
      if (b) parse = multipart(b[1]);
      if (keepOpen) resolve({ status, text });
    });
    s.on('data', c => { if (parse) parse(c); else text += c; });
    s.on('end', () => resolve({ status, text }));
    s.on('error', reject);
    if (body) s.end(body);
  });
}

function sendEvent(session, { namespace, name, payload = {}, header = {}, context, sound }) {
  const b = `avs-check-${randomUUID()}`;
  const json = JSON.stringify({ ...(context && { context }),
    event: { header: { namespace, name, messageId: randomUUID(), ...header }, payload } });
  const parts = [`--${b}\r\nContent-Disposition: form-data; name="metadata"\r\nContent-Type: application/json\r\n\r\n${json}`];
  if (sound) parts.push(`\r\n--${b}\r\nContent-Disposition: form-data; name="audio"\r\nContent-Type: application/octet-stream\r\n\r\n`, sound);
  parts.push(`\r\n--${b}--\r\n`);
  return request(session, 'POST', '/v20160207/events',
    { type: `multipart/form-data; boundary=${b}`, body: Buffer.concat(parts.map(p => Buffer.from(p))) });
}

function expectOk(what, r) {
  if (!(r.status >= 200 && r.status < 300)) fail(`${what} returned HTTP ${r.status} ${r.text.slice(0, 300)}`);
  console.log(`  ${what}: HTTP ${r.status}`);
}

// The login token is sent to the gateway, so only follow redirects to Amazon or the host we started with.
function trusted(url) {
  if (!URL.canParse(url)) return false;
  const { protocol, hostname } = new URL(url);
  return protocol === 'https:' &&
    (/\.(amazon|a2z)\.com$/.test(hostname) || hostname === new URL(firstGateway).hostname);
}

function connect(gateway) {
  const session = http2.connect(gateway);
  session.on('error', e => fail(`connection error: ${e.message}`));
  return session;
}

async function waitFor(test, ms) {
  for (const end = Date.now() + ms; Date.now() < end; await sleep(100)) if (test()) return true;
  return false;
}

// Speaks the question with the Mac's own voice: 16 kHz, 16-bit mono, then a pause so Alexa hears the end.
function speak(text) {
  const dir = mkdtempSync(join(tmpdir(), 'avs-'));
  try {
    const file = join(dir, 'q.wav');
    execFileSync('say', ['-o', file, '--file-format=WAVE', '--data-format=LEI16@16000', text]);
    const wav = readFileSync(file);
    for (let p = 12; p + 8 <= wav.length;) {
      const size = wav.readUInt32LE(p + 4);
      if (wav.toString('latin1', p, p + 4) === 'data')
        return Buffer.concat([wav.subarray(p + 8, p + 8 + size), Buffer.alloc(16000 * 2 * 1.5)]);
      p += 8 + size + (size % 2);
    }
    throw new Error('no audio data in the recording');
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

const sound = speak(question);

// Connect, and move if Amazon names a different gateway for this account.
let gateway = firstGateway, session;
for (let hop = 0; ; hop++) {
  session = connect(gateway);
  expectOk('Downchannel', await request(session, 'GET', '/v20160207/directives', { keepOpen: true }));
  expectOk('VerifyGateway', await sendEvent(session, { namespace: 'Alexa.ApiGateway', name: 'VerifyGateway' }));
  const next = directives.findLast(d => d.header.name === 'SetGateway')?.payload.gateway;
  if (!next || next.replace(/\/$/, '') === gateway.replace(/\/$/, '')) break;
  if (hop >= 2) fail('Amazon kept redirecting to another gateway');
  if (!trusted(next)) fail(`refusing to send the login token to ${next}`);
  console.log(`  Amazon moved us to ${next}`);
  session.close();
  gateway = next;
}

const capability = (name, version, extra) => ({ type: 'AlexaInterface', interface: name, version, ...extra });
const correlation = randomUUID();
expectOk('AddOrUpdateReport', await sendEvent(session, {
  namespace: 'Alexa.Discovery', name: 'AddOrUpdateReport',
  header: { payloadVersion: '3', eventCorrelationToken: correlation },
  payload: {
    scope: { type: 'BearerToken', token },
    endpoints: [{
      endpointId: `${clientId}::${productId}::${serial}`,
      friendlyName: '', description: 'AVS check', manufacturerName: 'freemansoft',
      displayCategories: ['ALEXA_VOICE_ENABLED'],
      registration: { productId, deviceSerialNumber: serial },
      capabilities: [
        capability('Alexa', '3'),
        capability('Alexa.ApiGateway', '1.0'),
        capability('SpeechRecognizer', '2.3', { configurations: { wakeWords: [{ scopes: ['DEFAULT'], values: [['ALEXA']] }] } }),
        capability('SpeechSynthesizer', '1.3'),
        capability('System', '2.1'),
      ],
    }],
  },
}));
if (!await waitFor(() => directives.some(d => d.header.eventCorrelationToken === correlation), 10000))
  console.log('  no confirmation of the device features yet, carrying on');

const context = [{ header: { namespace: 'SpeechSynthesizer', name: 'SpeechState' },
  payload: { token: '', offsetInMilliseconds: 0, playerActivity: 'FINISHED' } }];
expectOk('SynchronizeState', await sendEvent(session, { namespace: 'System', name: 'SynchronizeState', context }));

console.log(`  asking: "${question}"`);
expectOk('Recognize', await sendEvent(session, {
  namespace: 'SpeechRecognizer', name: 'Recognize', context, sound,
  header: { dialogRequestId: randomUUID() },
  payload: { profile: 'NEAR_FIELD', format: 'AUDIO_L16_RATE_16000_CHANNELS_1', initiator: { type: 'TAP' } },
}));

const reply = () => {
  for (const d of directives)
    if (d.header.name === 'Speak' && audio.has(d.payload.url?.replace(/^cid:/, ''))) return d;
};
if (!await waitFor(reply, 20000)) fail('Alexa accepted the question but sent no spoken answer.');

const out = join(tmpdir(), 'alexa-reply.mp3');
writeFileSync(out, audio.get(reply().payload.url.replace(/^cid:/, '')));
console.log('STEP 4 OK: Alexa answered. Playing the reply.');
console.log(`  saved to ${out}`);
if (!process.env.AVS_NO_PLAY) execFileSync('afplay', [out]);
process.exit(0);
