// What is accepted from Bulko's webhook, before the database sees it (lib/bulko.ts).
import assert from 'node:assert/strict'
import { createHmac } from 'node:crypto'
import { test } from 'node:test'
import { parseEvent, signatureProblem } from '../lib/bulko.ts'
import { sides } from '../lib/outreach.ts'

const SECRET = 'whsec_test-only'
const NOW = Date.parse('2026-12-28T03:00:00Z')
const bytes = v => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v))
const sign = (raw, { at = NOW, secret = SECRET } = {}) => {
  const t = Math.floor(at / 1000)
  return `t=${t},v1=${createHmac('sha256', secret).update(`${t}.`).update(raw).digest('hex')}`
}
const event = (type = 'delivered', data = {}) => ({
  id: 'evt_1', type, created_at: '2026-12-28T02:59:00Z',
  data: { email: 'Ana@Agency.example', source: 'smtp', message_id: '<draft-1-r1@outreach.example>', timestamp: '2026-12-28T02:58:00Z', smtp_code: 250, response: '250 ok ana@agency.example', ...data },
})
const parse = (body, headers = { event: body.type, id: body.id }) => parseEvent(bytes(body), headers)

test('a signature counts for the exact bytes, one secret and five minutes', () => {
  const raw = bytes(event())
  assert.equal(signatureProblem(sign(raw), raw, SECRET, NOW), null)
  assert.equal(signatureProblem(sign(raw), bytes(`${raw} `), SECRET, NOW), 'signature_wrong')
  assert.equal(signatureProblem(sign(raw, { secret: 'whsec_other' }), raw, SECRET, NOW), 'signature_wrong')
  assert.equal(signatureProblem(sign(raw, { at: NOW - 299_000 }), raw, SECRET, NOW), null)
  assert.equal(signatureProblem(sign(raw, { at: NOW - 301_000 }), raw, SECRET, NOW), 'signature_stale')
  assert.equal(signatureProblem(sign(raw, { at: NOW + 301_000 }), raw, SECRET, NOW), 'signature_stale')
  for (const header of [null, '', 't=1', 'v1=abc', `t=${NOW},v1=zz`, sign(raw).replace('t=', 'x=')]) assert.equal(signatureProblem(header, raw, SECRET, NOW), 'signature_missing')
})

test('only the few fields that are needed are kept, never the words of the server', () => {
  const e = parse(event('bounced', { bounce_type: 'hard', smtp_code: 550, enhanced_code: '5.1.1', suppressed: true }))
  assert.deepEqual(e, {
    event_id: 'evt_1', type: 'bounced', source: 'smtp', message_id: '<draft-1-r1@outreach.example>', address: 'ana@agency.example',
    bounce_type: 'hard', suppressed: true, code: '550 5.1.1', is_test: false, occurred_at: '2026-12-28T02:58:00.000Z',
  })
})

test('an event that cannot be read is refused with a code', () => {
  assert.equal(parseEvent(bytes('{'), { event: 'delivered', id: 'evt_1' }), 'body_not_json')
  assert.equal(parseEvent(Buffer.from([0xff, 0xfe]), { event: 'delivered', id: 'evt_1' }), 'body_not_json')
  for (const body of ['null', '[]', '"x"', '{"id":"evt_1","type":"delivered"}', '{"type":"delivered","data":{}}']) assert.equal(parseEvent(bytes(body), { event: 'delivered', id: 'evt_1' }), 'body_shape')
  assert.equal(parse(event(), { event: 'bounced', id: 'evt_1' }), 'headers_differ')
  assert.equal(parse(event(), { event: 'delivered', id: 'evt_2' }), 'headers_differ')
  assert.equal(parse(event('delivered', { email: 'nobody' })), 'address_invalid')
  assert.equal(parse(event('delivered', { source: 'elsewhere' })), 'source_unknown')
  assert.equal(parse(event('bounced', { bounce_type: 'maybe' })), 'bounce_type_unknown')
  assert.equal(parse(event('delivered', { message_id: 'no brackets' })), 'message_id_invalid')
})

test('an unsubscribe through a link may name no message; an event type nobody handles keeps no address', () => {
  assert.equal(parse(event('unsubscribed', { source: 'link', message_id: null })).message_id, null)
  const other = parse(event('replied'))
  assert.deepEqual([other.type, other.address, other.message_id], ['replied', null, null])
  assert.equal(parse(event('delivered', { test: true })).is_test, true)
})

test('readiness is grouped by side, each with one next step', () => {
  const need = (key, problem, checked_at) => ({ key, problem, fix: `fix ${key}`, owner: 'Bisma', last: checked_at ? { checked_at } : null })
  const out = sides([need('outbound', 'login refused'), need('spf', null, '2026-12-01'), need('dkim', null, '2026-12-03'), need('webhook', null, '2026-12-02'), need('direct_reply', 'not tested')])
  assert.deepEqual(out.map(s => [s.key, s.open, s.total, s.next?.key ?? null, s.checked_at]), [
    ['outbound', 1, 3, 'outbound', '2026-12-03'], ['inbound', 1, 1, 'direct_reply', null], ['webhook', 0, 1, null, '2026-12-02'],
  ])
})
