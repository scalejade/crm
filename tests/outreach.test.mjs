// Outreach readiness (setup.sql, Part 10): which emails may leave, from where, and what stops them; the review
// queue; first-draft candidates; the weekly numbers. Every person, company and message is fictional.
import { test, before, beforeEach } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm } from './db.mjs'
import { diffLines, parsePlan, planText, rate, reviewOrder } from '../lib/outreach.ts'

let crm
let seq = 0
let clock
const RAKA = 'raka@mail.example'
const at = iso => crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${clock = iso}'::timestamptz $f$`)
const call = (fn, ...args) => crm.call('service', fn, ...args)
const refused = (promise, pattern, code) => assert.rejects(promise, e => { assert.match(e.message, pattern); if (code) assert.equal(e.code, code); return true })
const SIGNAL = { signal: 'Opened a second warehouse', signal_url: 'https://buyer.example/news' }
const words = v => String(v).replace(/\d/g, n => 'abcdefghij'[n])
const text = email => `Your second warehouse, ${words(email)}. Reply "no" and I will not write again.`

async function person({ country = 'SG', publish = true, ...extra } = {}) {
  const n = ++seq
  const email = extra.email ?? `person${n}@buyer${n}.example`
  delete extra.email
  const { lead_id } = await crm.capture({ title: `Outreach ${n}`, source_type: 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`,
    company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country }, contact: { name: `Person ${n}`, email },
    market_country: country, market_time_zone: country === 'ID' ? 'Asia/Jakarta' : 'Asia/Singapore', acquisition_channel: 'outbound', ...extra })
  const lead = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  if (publish) await call('record_outreach_contact', { contact_id: lead.contact_id, source_url: `https://buyer${n}.example/team` }, 'raka')
  return { n, lead, email }
}
/** Somebody who really wrote to us before. */
async function acquaintance() {
  const p = await person({ source_type: 'inbound', acquisition_channel: null })
  await crm.service(`INSERT INTO crm.activities (user_id, lead_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, actor, provider, provider_account, provider_message_id)
    VALUES ($1, $2, $3, 'email', 'email', 'inbound', 'delivered', 'neutral', '2027-01-04T02:00:00Z', 'adrian', 'mailbox', 'adrian@mail.example', $4)`, [p.lead.user_id, p.lead.id, p.lead.contact_id, `<hello${p.n}@buyer.example>`])
  return p
}
const revise = (id, revision, p, body = text(p.email), subject = 'second warehouse') =>
  crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, cold_rationale) SELECT $1, $2, 'email', $3, $4, $5, owner, $6 FROM crm.sales_drafts WHERE id = $1`,
    [id, revision, JSON.stringify([{ address: p.email }]), subject, body, JSON.stringify({ ...SIGNAL, whats_new: 'First email', why_now: 'It is new' })])
async function draft(p, { cold = true, owner = 'raka', body, subject } = {}) {
  const t = cold ? await call('propose_cold_outreach', { lead_id: p.lead.id, segment: 'startup_sme', ...SIGNAL }, 'raka') : null
  const d = await crm.one('service', 'INSERT INTO crm.sales_drafts (user_id, lead_id, owner, cold_thread_id) VALUES ($1, $2, $3, $4) RETURNING *', [p.lead.user_id, p.lead.id, owner, t?.id ?? null])
  await revise(d.id, 1, p, body, subject)
  return d
}
const request = (id, revision = 1) => crm.one('service', `INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) SELECT user_id, id, $2, owner FROM crm.sales_drafts WHERE id = $1 RETURNING *`, [id, revision])
const decide = (a, decision = 'approved', { cold = {}, comment = null, by = 'admin' } = {}) => call('decide_draft', a.id, a.revision, decision, by, 'crm', comment, cold)
const mid = (id, revision = 1) => `<draft-${id}-r${revision}@mail.example>`
const reserve = (id, { revision = 1, account = RAKA, actor = 'raka' } = {}) => call('reserve_draft_send', id, revision, actor, 'admin', account, mid(id, revision))
const finalize = (a, outcome) => call('finalize_draft_send', a.id, a.draft_id, a.revision, a.provider_message_id, 'raka', outcome, clock, null, false)
/** A cold email that is approved and could leave now. */
async function approved(extra) {
  const p = await person(extra)
  const d = await draft(p)
  await decide(await request(d.id))
  return { p, d }
}
const queue = async id => (await call('outreach_review')).find(x => x.draft_id === id)

before(async () => {
  crm = await openCrm()
  await at('2027-01-05T02:00:00Z') // Tuesday 10:00 in Singapore
  for (const country of ['SG', 'ID']) await call('save_cold_calendar', { country, covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: [{ day: '2027-02-08', name: 'Fictional holiday' }] }, 'admin')
  await call('save_cold_settings', { enabled: true }, 'admin')
})
beforeEach(async () => { await at('2027-01-05T02:00:00Z'); await crm.openRoute(); for (const route of [null, 'outreach']) await call('set_outreach_pause', route, false, null, 'admin') })

test('a route opens only step by step, on evidence, and only by the approver', async () => {
  const fresh = await openCrm()
  const go = (mode, reason = 'We decided to start', who = 'admin') => fresh.call('service', 'set_outreach_mode', 'outreach', mode, reason, who)
  await refused(go('controlled_test'), /not ready: approved route/)
  await refused(go('live', undefined, 'raka'), /only an admin/)
  await fresh.openRoute({ mode: 'off' })
  await refused(go('live'), /no approver is chosen/)
  await fresh.call('service', 'save_cold_calendar', { country: 'SG', covered_from: '2020-01-01', covered_through: '2099-12-31', holidays: [{ day: '2027-02-08', name: 'x' }] }, 'admin')
  await fresh.call('service', 'save_cold_settings', { enabled: true }, 'admin')
  await fresh.call('service', 'save_cold_settings', { enabled: false }, 'admin')
  await refused(go('live'), /not ready: cold email switch/)
  await fresh.call('service', 'save_cold_settings', { enabled: true }, 'admin')
  const check = (key, basis, status = 'pass') => fresh.call('service', 'record_outreach_check', { route_key: 'outreach', key, status, basis, evidence: 'Fictional evidence for a test', source_url: 'https://provider.example' }, 'admin')
  await check('reply_test', 'simulated')
  await refused(go('live'), /only simulated so far/)
  await check('reply_test', 'observed')
  await check('auth_received', 'observed')
  await refused(go('live'), /a message that really arrived/)
  await check('auth_received', 'received_message')
  await refused(go('live', 'ok'), /write down the launch decision/)
  assert.equal((await go('live')).mode, 'live')
  // Changing the address closes it again, and the old evidence no longer counts.
  await fresh.call('service', 'save_outreach_route', { key: 'outreach', mailbox: 'other@mail.example' }, 'admin')
  assert.equal((await fresh.call('service', 'outreach_state')).routes.find(r => r.key === 'outreach').mode, 'off')
  await refused(go('live'), /checked before the provider, mailbox or address changed/)
  await fresh.pg.close()
})

test('a first approach nobody marked as cold does not go out, whatever its label or sender', async () => {
  const p = await person({ source_type: 'referral', agent_objective_ref: 'O-1' }) // the label is wrong: a search found it
  await crm.owns(p.lead, 'raka')
  const d = await draft(p, { cold: false })
  await decide(await request(d.id), 'approved', { cold: null })
  for (const account of [RAKA, 'raka.wijaya@scalejade.example']) await refused(reserve(d.id, { account }), /first approach|another route/)
  assert.match((await queue((await (async () => { const x = await draft(await person(), { cold: false }); await request(x.id); return x })()).id)).hold, /nothing shows that this person knows us/)
  // An admin can say how they know us; the agent cannot.
  await refused(call('set_contact_basis', d.id, 'They asked us at a fair', 'raka'), /only an admin/)
  await call('set_contact_basis', d.id, 'They asked us at a fair', 'admin')
  await refused(reserve(d.id, { account: 'raka.wijaya@scalejade.example' }), /not approved|draft is draft/) // the approval was for the other route
  await decide(await request(d.id), 'approved', { cold: null })
  assert.equal((await reserve(d.id, { account: 'raka.wijaya@scalejade.example' })).state, 'reserved')
})

test('switching cold outreach or the route off holds what was approved', async () => {
  const { d } = await approved()
  await call('set_outreach_mode', 'outreach', 'off', null, 'admin')
  await refused(reserve(d.id), /route is switched off/, '23514')
  await call('set_outreach_mode', 'outreach', 'live', 'Fictional launch decision', 'admin')
  await call('save_cold_settings', { enabled: false }, 'admin')
  await refused(reserve(d.id), /cannot send/)
  await call('save_cold_settings', { enabled: true }, 'admin')
  assert.equal((await reserve(d.id)).state, 'reserved')
})

test('an approval is for one sender, one reply address and one recipient', async () => {
  const { d, p } = await approved()
  await refused(reserve(d.id, { account: 'raka.wijaya@scalejade.example' }), /not approved for outreach/)
  await crm.pg.exec(`UPDATE crm.contacts SET email = 'new${p.n}@buyer${p.n}.example' WHERE id = '${p.lead.contact_id}'`)
  await refused(reserve(d.id), /cannot send/)
  const b = await approved()
  await call('save_outreach_route', { key: 'outreach', senders: [{ owner: 'raka', address: RAKA, reply_to: 'answers@mail.example' }] }, 'admin')
  const [a] = await crm.service('SELECT status, expired_reason FROM crm.approvals WHERE draft_id = $1', [b.d.id])
  assert.deepEqual(a, { status: 'expired', expired_reason: 'the sending route changed' })
  await refused(reserve(b.d.id), /cannot send/)
})

test('a test route reaches only our own inboxes', async () => {
  const a = await approved()
  const b = await approved({ email: `test${seq}@own.example` })
  await call('save_outreach_route', { key: 'outreach', test_recipients: [b.p.email] }, 'admin')
  await call('set_outreach_mode', 'outreach', 'controlled_test', null, 'admin')
  await refused(reserve(a.d.id), /test mode and this is not one of our own/)
  const r = await reserve(b.d.id)
  assert.equal(r.route_mode, 'controlled_test')
  await finalize(r, 'accepted')
  const week = await call('outreach_weekly', '2027-01-04T00:00:00Z', '2027-01-11T00:00:00Z')
  assert.equal(week.synthetic.test_threads, 1)
  assert.equal(week.total.contacted, 0) // tests are no outreach
})

test('a pause holds everything on both routes without losing an approval, and only an admin lifts it', async () => {
  const { d } = await approved()
  await call('set_outreach_pause', null, true, 'Asked in Lark', 'nadia')
  await refused(reserve(d.id), /sending is paused/, 'PT425')
  const known = await acquaintance()
  await crm.owns(known.lead, 'raka')
  const o = await draft(known, { cold: false })
  await decide(await request(o.id), 'approved', { cold: null })
  await refused(reserve(o.id, { account: 'raka.wijaya@scalejade.example' }), /sending is paused/, 'PT425')
  await refused(call('set_outreach_pause', null, false, null, 'nadia'), /only an admin/)
  // Answers, opt-outs and settling carry on.
  await call('record_cold_mail', { kind: 'reply', provider_message_id: '<p1@buyer.example>', address: 'nobody@buyer.example' }, 'nadia')
  await call('set_outreach_pause', null, false, null, 'admin')
  await call('set_outreach_pause', 'outreach', true, null, 'admin')
  await refused(reserve(d.id), /paused on the route outreach/, 'PT425')
  assert.equal((await reserve(o.id, { account: 'raka.wijaya@scalejade.example' })).state, 'reserved')
  await call('set_outreach_pause', 'outreach', false, null, 'admin')
  assert.equal((await reserve(d.id)).state, 'reserved')
})

test('a daily limit and a distance between emails keep a backlog from leaving at once', async () => {
  const [a, b, c] = [await approved(), await approved(), await approved()]
  await crm.openRoute({ min_gap_minutes: 10, daily_limit: 500 })
  const used = (await call('outreach_readiness')).routes.find(r => r.key === 'outreach').used_today
  await call('save_outreach_route', { key: 'outreach', daily_limit: used + 2 }, 'admin')
  await crm.pg.exec(`UPDATE crm.draft_send_attempts SET gate_at = gate_at - interval '1 hour' WHERE gate_at IS NOT NULL`)
  await finalize(await reserve(a.d.id), 'accepted')
  await assert.rejects(reserve(b.d.id), e => { assert.match(e.message, /distance of 10 minutes/); assert.equal(e.detail, '2027-01-05T02:10:00Z'); return true })
  await at('2027-01-05T02:11:00Z')
  await finalize(await reserve(b.d.id), 'accepted')
  await at('2027-01-05T02:30:00Z')
  await refused(reserve(c.d.id), /limit of \d+ emails in 24 hours/, 'PT425')
})

test('an unread return mailbox makes emails wait; it does not throw the approval away', async () => {
  const { d } = await approved()
  await crm.pg.exec(`UPDATE crm.outreach_health SET last_ok_at = '2027-01-05T01:30:00Z'`)
  await refused(reserve(d.id), /return mailbox has not been read/, 'PT425')
  await call('report_outreach_health', { mailboxes: [{ route_key: 'outreach', ok: false, error_code: 'EAUTH' }] }, 'nadia')
  await refused(reserve(d.id), /return mailbox/, 'PT425')
  await call('report_outreach_health', { mailboxes: [{ route_key: 'outreach', ok: true }] }, 'nadia')
  assert.equal((await reserve(d.id)).state, 'reserved')
})

test('an old approval, an expired check and an expired country review hold a send', async () => {
  const { d } = await approved()
  await at('2027-02-10T02:00:00Z')
  await refused(reserve(d.id), /older than 30 days/)
  const b = await approved()
  await crm.pg.exec(`UPDATE crm.outreach_checks SET expires_at = '2027-01-10' WHERE key = 'provider_terms'`)
  await refused(reserve(b.d.id), /provider allows this use: the evidence expired/)
  await crm.openRoute()
  await crm.allowMarket('MY')
  await call('save_cold_calendar', { country: 'MY', covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: [{ day: '2027-02-08', name: 'Fictional holiday' }] }, 'admin')
  await crm.pg.exec(`UPDATE crm.outreach_markets SET expires_at = '2027-01-10' WHERE country = 'SG'`)
  await refused(reserve(b.d.id), /review of the email rules of SG expired/)
})

test('a country has to be reviewed, and may ask for recorded permission', async () => {
  const id = await person({ country: 'ID' })
  const d = await draft(id)
  await request(d.id)
  assert.match((await queue(d.id)).hold, /nobody has reviewed the email rules of ID/)
  await crm.allowMarket('ID', { requires_permission: true })
  assert.match((await queue(d.id)).hold, /needs recorded permission/)
  await refused(call('record_outreach_contact', { contact_id: id.lead.contact_id, basis: 'permission', permission: 'She agreed by phone on 4 January' }, 'raka'), /only an admin/)
  await call('record_outreach_contact', { contact_id: id.lead.contact_id, basis: 'permission', permission: 'She agreed by phone on 4 January' }, 'admin')
  assert.equal((await queue(d.id)).hold, null)
  // A page found later does not replace what a person wrote down.
  assert.equal((await call('record_outreach_contact', { contact_id: id.lead.contact_id, source_url: 'https://buyer.example/x' }, 'raka')).basis, 'permission')
  const nowhere = await person({ publish: false })
  const x = await draft(nowhere)
  await request(x.id)
  assert.match((await queue(x.id)).hold, /source of this email address is not recorded/)
  // Approving through an old screen does not help: the rules of the country are checked at sending too.
  const my = await draft(await person({ country: 'ID' }))
  await crm.pg.exec(`UPDATE crm.outreach_markets SET status = 'blocked' WHERE country = 'ID'`)
  await decide(await request(my.id))
  await refused(reserve(my.id), /outreach to ID is blocked/)
})

test('copy with a placeholder, without a way out, or written before is not put up for approval', async () => {
  const p = await person()
  for (const [body, subject, why] of [
    ['Hello [Name]. Reply "no" to stop.', 'Hi', /placeholder/], ['Hello {{first_name}}. Reply no to stop.', 'Hi', /placeholder/],
    ['We build integrations. Interested?', 'Hi', /how to stop/], [text(p.email), '', /subject is empty/],
  ]) {
    const q = await person()
    const d = await draft(q, { body, subject })
    await refused(request(d.id), why)
  }
  const same = 'We saw your news and build warehouse software for companies like yours. Reply "no" and I stop.'
  await request((await draft(await person(), { body: same })).id)
  const again = await draft(await person(), { body: same.replace('We saw', 'We  SAW') })
  await refused(request(again.id), /already written to somebody else/)
  await request((await draft(await person(), { body: 'Kami melihat gudang kedua Anda. Balas "tidak" dan saya berhenti.' })).id)
})

test('the older mailer refuses strangers, opted-out people and cold threads', async () => {
  const stranger = await person()
  assert.match(await call('mailer_block_reason', JSON.stringify([{ email: stranger.email }]), true), /has not been in contact with us/)
  assert.match(await call('mailer_block_reason', JSON.stringify([{ email: 'who@nowhere.example' }]), true), /has not been in contact/)
  assert.match(await call('mailer_block_reason', JSON.stringify([{ email: 'who@nowhere.example' }]), false), /has not been in contact/) // also when a person presses send
  assert.equal(await call('mailer_block_reason', JSON.stringify([{ email: 'admin@example.test' }]), false), null) // a colleague, for example to test a mailbox
  const cold = await approved()
  assert.match(await call('mailer_block_reason', JSON.stringify([{ email: cold.p.email }]), false), /in a cold email thread/)
  const known = await acquaintance()
  assert.equal(await call('mailer_block_reason', JSON.stringify([{ email: known.email }]), true), null)
  await crm.pg.exec(`UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all' WHERE id = '${known.lead.contact_id}'`)
  assert.match(await call('mailer_block_reason', JSON.stringify([{ email: known.email }]), false), /asked not to be contacted/)
})

test('one decision confirms and approves, for the exact revision, once', async () => {
  const p = await person()
  const d = await draft(p)
  const a = await request(d.id)
  await refused(call('decide_draft', a.id, 2, 'approved', 'admin', 'crm', null, {}), /revision 1, not 2/, 'PT409')
  await refused(decide(a, 'approved', { by: 'raka' }), /./)
  assert.equal((await crm.one('service', 'SELECT status FROM crm.cold_threads WHERE id = $1', [d.cold_thread_id])).status, 'proposed') // both or neither
  assert.equal((await decide(a)).status, 'approved')
  assert.equal((await crm.one('service', 'SELECT status FROM crm.cold_threads WHERE id = $1', [d.cold_thread_id])).status, 'active')
  assert.equal((await decide(a)).status, 'approved') // a second click
  await refused(decide(a, 'rejected'), /already approved/, 'PT409')
  const e = await draft(await person())
  const q = await request(e.id)
  await decide(q, 'changes_requested', { comment: 'Shorter please' })
  const [ev] = await crm.service(`SELECT * FROM crm.outbox_events WHERE type = 'approval.decided' ORDER BY id DESC LIMIT 1`)
  assert.equal((ev.data ?? ev.payload?.data).comment, 'Shorter please')
})

test('the review queue puts conversations first, then first contacts, then follow-ups, and shows what changed', async () => {
  const known = await acquaintance()
  const first = await draft(await person())
  await request(first.id)
  const talk = await draft(known, { cold: false, owner: 'adrian' })
  await request(talk.id)
  const items = await call('outreach_review')
  const rank = id => items.findIndex(x => x.draft_id === id)
  assert.ok(rank(talk.id) < rank(first.id))
  const i = items[rank(first.id)]
  assert.equal(i.from, RAKA)
  assert.equal(i.rank, 2)
  assert.ok(i.send_from_at && i.source.url && i.to[0])
  await crm.service(`UPDATE crm.approvals SET status = 'changes_requested', decided_by = 'admin', decided_via = 'crm', decided_at = $2, comment = 'Shorter' WHERE draft_id = $1`, [first.id, clock])
  await revise(first.id, 2, { email: i.to[0] }, `Shorter. ${text(i.to[0])}`)
  await request(first.id, 2)
  const next = await queue(first.id)
  assert.equal(next.last_reviewed.comment, 'Shorter')
  assert.notEqual(next.last_reviewed.body, next.body)
  const s = await call('outreach_review_summary')
  assert.equal(s.conversations + s.first_contacts + s.follow_ups, (await call('outreach_review')).filter(x => !x.hold).length)
  assert.doesNotMatch(JSON.stringify(s), /@|Buyer|Person/)
})

test('first drafts are off by default and then only for fresh, reachable, unwritten people, a few a day', async () => {
  const lead = async (extra = {}, published = '2027-01-01') => {
    const p = await person(extra)
    await crm.pg.exec(`UPDATE crm.leads SET decision = 'pursue', decision_reason = 'fits', status = 'qualified' WHERE id = '${p.lead.id}'`)
    if (published) await crm.service(`INSERT INTO crm.lead_evidence (lead_id, kind, strength, url, published_at, note) VALUES ($1, 'news', 'strong', 'https://buyer.example/a', $2, 'Fictional')`, [p.lead.id, published])
    return p.lead.id
  }
  const good = await lead()
  const [old, unknown, unreviewed] = [await lead({}, '2026-01-01'), await lead({ publish: false }), await lead({ country: 'ID' })]
  assert.deepEqual(await call('outreach_candidates'), { enabled: false, candidates: [], held: {} })
  await refused(call('save_outreach_control', { draft_preparation: true }, 'raka'), /only an admin/)
  await call('save_outreach_control', { draft_preparation: true, drafts_per_day: 10, max_waiting: 30 }, 'admin')
  // Everything drafted so far in this file counts for the day, so look a day later.
  await at('2027-01-06T02:00:00Z')
  const r = await call('outreach_candidates')
  const ids = r.candidates.map(c => c.lead_id)
  assert.ok(ids.includes(good), JSON.stringify(r))
  for (const id of [old, unknown, unreviewed]) assert.ok(!ids.includes(id))
  assert.ok(Object.keys(r.held).some(k => /120 days/.test(k)))
  await call('save_outreach_control', { drafts_per_day: 1 }, 'admin')
  assert.ok((await call('outreach_candidates')).candidates.length <= 1)
  await call('set_outreach_pause', null, true, null, 'admin')
  assert.equal((await call('outreach_candidates')).enabled, false)
  await call('save_outreach_control', { draft_preparation: false }, 'admin')
})

test('the pilot plan is only looked at', async () => {
  const count = async () => Number((await crm.one('service', 'SELECT (SELECT count(*) FROM crm.prospecting_profiles) + (SELECT count(*) FROM crm.outbox_events) AS n')).n)
  const before = await count()
  assert.equal((await call('outreach_readiness')).plan.per_week, 15)
  assert.equal(await count(), before)
  await refused(call('save_outreach_control', { pilot_plan: [{ label: 'x', segment: 'nobody', countries: ['ID'], per_week: 1 }] }, 'admin'), /each line of the plan/)
})

test('the weekly numbers count companies and people once, and leave the unknown unknown', async () => {
  await at('2027-03-02T02:00:00Z')
  await crm.openRoute()
  const { p, d } = await approved()
  await finalize(await reserve(d.id), 'accepted')
  for (const n of [1, 2]) await crm.service(`INSERT INTO crm.activities (user_id, lead_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, actor, provider, provider_account, provider_message_id)
    VALUES ($1, $2, $3, 'email', 'email', 'inbound', 'delivered', 'positive', $4, 'raka', 'mailbox', $5, $6)`, [p.lead.user_id, p.lead.id, p.lead.contact_id, '2027-03-03T02:00:00Z', RAKA, `<w${n}@buyer.example>`])
  const w = await call('outreach_weekly', '2027-03-01T00:00:00Z', '2027-03-08T00:00:00Z')
  assert.equal(w.total.contacted, 1)
  assert.equal(w.total.accepted, 1)
  assert.equal(w.total.positive_replies, 1)
  assert.equal(w.unknown.inbox_placement, null)
  assert.equal(w.groups.find(g => g.segment === 'startup_sme').country, 'SG')
})

test('people read, and only the server writes', async () => {
  for (const who of ['admin', 'member']) {
    assert.ok(await crm.call(who, 'outreach_readiness'))
    await assert.rejects(crm.call(who, 'set_outreach_mode', 'outreach', 'live', 'We decided to start', 'admin'), /permission denied/)
    await assert.rejects(crm[who](`UPDATE crm.outreach_control SET paused_at = NULL`), /permission denied/)
  }
  await assert.rejects(crm.service(`UPDATE crm.outreach_routes SET mode = 'live'`), /permission denied/)
  await assert.rejects(crm.service(`UPDATE crm.sales_drafts SET contact_basis = 'We know them well'`), /recorded by an admin/)
})

test('helpers for the pages', () => {
  const i = (approval_id, hold = null) => ({ approval_id, revision: 1, hold })
  const r = reviewOrder([i('a'), i('b'), i('c', 'x'), i('d')], new Set(['a:1']), ['b'])
  assert.deepEqual([r.ready.map(x => x.approval_id), r.held.map(x => x.approval_id)], [['d', 'b'], ['c']])
  assert.deepEqual(diffLines('a\nb', 'a\nc').map(l => l.kind + l.text), ['samea', 'removedb', 'addedc'])
  const plan = parsePlan('Integrators | integrator_id | id, sg | 5', ['bank_fintech', 'integrator_id'])
  assert.deepEqual(plan, [{ label: 'Integrators', segment: 'integrator_id', countries: ['ID', 'SG'], per_week: 5 }])
  assert.equal(planText(plan), 'Integrators | integrator_id | ID, SG | 5')
  assert.match(parsePlan('nonsense', ['bank_fintech']), /should look like/)
  assert.equal(rate(1, 0), 'Unknown: nobody contacted')
  assert.equal(rate(1, 4), '1 of 4 (25%)')
})
