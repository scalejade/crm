import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import * as c from '../lib/commercial.ts'
import { estimateResult } from '../lib/estimate.ts'
import { PILOT_PROFILES } from '../lib/integrations/pilot.ts'

test('US$1,000 fee, US$100 expenses, 16 delivery and 4 coordination hours', () => {
  const e = { fee: 1000, platform_fees: 100, other_expenses: 0, delivery_hours: 16, sales_hours: 0, coordination_hours: 4 }
  const r = estimateResult(e)
  assert.deepEqual([r.contribution, r.contributionPerHour, r.result, r.missing], [900, 45, null, ['internal hourly cost']])
  const full = estimateResult({ ...e, hourly_cost: '30' })
  assert.deepEqual([full.labour, full.result, full.margin], [600, 300, 0.3])
  const zero = estimateResult({ ...e, delivery_hours: 0, coordination_hours: 0 })
  assert.deepEqual([zero.contribution, zero.contributionPerHour], [900, null])
  assert.equal(estimateResult({ ...e, fee: 0, hourly_cost: 1 }).margin, null)
  assert.deepEqual(estimateResult({}).missing.length, 7)
})

const deal = (id, o = {}) => ({ id, stage: 'Discovery', forecast_status: 'active', value_status: 'unknown', value: null, currency: null, ...o })

test('a Singapore agency buying a US$500 integration is in two views and counted once', () => {
  const d = deal('a', { buyer_type: 'agency_integrator', market_country: 'SG', value_status: 'quoted', value: 500, currency: 'USD' })
  assert.deepEqual(c.SEGMENT_KEYS.filter(k => c.SEGMENTS[k].includes(d)), ['partnerships', 'international'])
  assert.deepEqual(c.summarize([d, d]), { count: 1, unpriced: 0, totals: [['USD', 500]] })
})

test('unknown country, domestic SMEs and unclassified deals stay in All only', () => {
  for (const d of [deal('a'), deal('b', { buyer_type: 'direct_business', market_country: 'ID' }), deal('c', { buyer_type: 'institution' })]) {
    assert.deepEqual(c.SEGMENT_KEYS.filter(k => c.SEGMENTS[k].includes(d)), [])
  }
})

test('totals: unpriced is counted, currencies stay apart, cents do not drift', () => {
  const p = (id, value, currency) => deal(id, { value_status: 'quoted', value, currency })
  const s = c.summarize([p('1', '0.10', 'USD'), p('2', 0.2, 'USD'), p('3', 5, 'IDR'), deal('4', { value: 0, currency: 'USD' })])
  assert.deepEqual(s, { count: 4, unpriced: 1, totals: [['IDR', 5], ['USD', 0.3]] })
  assert.equal(c.dealValue(deal('x', { value: 0, currency: 'USD' })), 'Unpriced')
  assert.equal(c.formatMoney(6_000_000, 'IDR'), 'IDR 6,000,000')
})

test('cleanup and stalled apply only to active deals', () => {
  const now = Date.parse('2027-01-20T00:00:00Z')
  assert.deepEqual(c.missingSteps(deal('a', { owner: 'admin' })), ['next action', 'review date'])
  assert.deepEqual(c.missingSteps(deal('a', { forecast_status: 'monitor' })), [])
  assert.equal(c.isStalled(deal('a', { next_review_at: '2027-01-19T00:00:00Z' }), now), true)
  assert.equal(c.isStalled(deal('a', { stage_changed_at: '2027-01-10T00:00:00Z' }), now), false)
  assert.equal(c.isStalled(deal('a', { stage: 'Won', next_review_at: '2027-01-01T00:00:00Z' }), now), false)
})

test("today's decisions: tier, then due date, then one per opportunity", () => {
  const d = (id, kind, due, subject = id) => ({ id, kind, due, subject, buyer: '', reason: '', owner: null, action: '', href: '' })
  const ranked = c.rankDecisions([
    d('approval', 'approval', '2027-01-01T00:00:00Z'), d('late', 'overdue', '2027-01-02T00:00:00Z'), d('later', 'overdue', '2027-01-03T00:00:00Z', 'reply'),
    d('tender', 'deadline', '2027-01-05T00:00:00Z'), d('reply', 'reply', '2027-01-04T00:00:00Z'), d('b', 'approval', null), d('a', 'approval', null),
  ])
  assert.deepEqual(ranked.map(x => x.id), ['reply', 'tender', 'late', 'approval', 'a', 'b'])
})

test('reporting days start at midnight in Jakarta', () => {
  assert.equal(c.jakartaDate(Date.parse('2026-12-31T17:00:00Z')), '2027-01-01')
  assert.equal(c.jakartaYear(Date.parse('2026-12-31T16:59:59Z')), 2026)
  assert.equal(c.jakartaDayStart('2027-01-01'), '2026-12-31T17:00:00.000Z')
  assert.equal(c.rate(0, 0), '—')
  assert.equal(c.rate(3, 8), '38%')
})

test('every key used by the screens is accepted by the database', () => {
  const sql = readFileSync(new URL('../supabase/setup.sql', import.meta.url), 'utf8')
  const has = keys => keys.forEach(k => assert.ok(sql.includes(`'${k}'`), k))
  for (const m of [c.BUYER_TYPES, c.SERVICES, c.ENGAGEMENTS, c.ACQUISITION_CHANNELS, c.INTERACTION_CHANNELS, c.VALUE_STATUSES, c.LOSS_CATEGORIES, c.PARTNER_STATUSES]) has(Object.keys(m))
  has([...c.CORE_BRIEF, ...c.SEGMENT_KEYS.flatMap(k => c.SEGMENTS[k].prompts)].map(f => f.key))
})

test('pilot profiles are paused, small and free', () => {
  for (const p of PILOT_PROFILES) {
    assert.deepEqual([p.status, p.discovery_goal, p.qualification_goal], ['paused', 3, 3])
    assert.match(p.notes, /no paid tools/)
    assert.deepEqual(c.serviceKeys(p.services), { keys: p.services, review: [] })
  }
  assert.notDeepEqual(PILOT_PROFILES[0].schedule_days, PILOT_PROFILES[1].schedule_days)
})
