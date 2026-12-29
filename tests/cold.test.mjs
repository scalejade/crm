// Cold email follow-ups (setup.sql, Part 9): the timeline, what stops it, and the pilot.
// The clock is replaced and every person, company and message is fictional.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm } from './db.mjs'

let crm
let seq = 0
const RAKA = 'raka@mail.example'
let clock
const at = iso => crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${clock = iso}'::timestamptz $f$`)
const thread = id => crm.one('service', 'SELECT * FROM crm.cold_threads WHERE id = $1', [id])
const run = () => crm.call('service', 'run_cold_outreach')
const act = async (id, action, p = {}, actor = 'admin', version = null) => crm.call('service', 'cold_action', id, action, p, actor, version)
const refused = (promise, pattern, code) => assert.rejects(promise, e => { assert.match(e.message, pattern); if (code) assert.equal(e.code, code); return true })
const iso = d => new Date(d).toISOString()
const count = async (text, params) => Number((await crm.one('service', `SELECT count(*) AS n FROM ${text}`, params)).n)

const SIGNAL = { signal: 'Announced a payment API migration', signal_url: 'https://buyer.example/news' }
const RATIONALE = { ...SIGNAL, whats_new: 'A duplicate-event acceptance test', why_now: 'Four working days without an answer' }
const HOLIDAYS_SG = [{ day: '2027-02-08', name: 'Fictional holiday' }]

before(async () => {
  crm = await openCrm()
  await at('2027-01-04T02:00:00Z')
  await crm.call('service', 'save_cold_calendar', { country: 'SG', covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: HOLIDAYS_SG }, 'admin')
  await crm.pg.exec(`UPDATE crm.team_members SET lark_user_id = 'ou_admin' WHERE key = 'admin'`)
  await crm.call('service', 'save_cold_settings', { enabled: true }, 'admin')
  // Part 10 lets nothing out without a launched route. Its own rules are in outreach.test.mjs.
  await crm.openRoute({ address: RAKA, countries: ['SG', 'MY'] })
})
/** What a real email always has: its own words (a changed number is not enough) and a way to say no. */
const words = v => String(v).replace(/\d/g, n => 'abcdefghij'[n])
const signed = (body, to) => `${body}, ${words(to?.[0]?.address ?? to?.[0]?.contact_id ?? 'you')}. Reply "no" and I will not write again.`

/** A sourced lead with one contact, the way Raka creates it. */
async function person(extra = {}) {
  const n = ++seq
  const { lead_id } = await crm.capture({ title: `Cold ${n}`, source_type: 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`,
    company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country: 'SG' }, contact: { name: `Person ${n}`, email: `person${n}@buyer${n}.example` },
    market_country: 'SG', market_time_zone: 'Asia/Singapore', acquisition_channel: 'outbound', ...extra })
  const lead = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  await crm.call('service', 'record_outreach_contact', { contact_id: lead.contact_id, source_url: `https://buyer${n}.example/team` }, 'raka')
  return { n, lead, email: `person${n}@buyer${n}.example` }
}
const propose = (p, extra = {}, actor = 'raka') => crm.call('service', 'propose_cold_outreach', { lead_id: p.lead.id, segment: 'agency_overseas', ...SIGNAL, ...extra }, actor)

/** What POST /drafts/ does. */
async function draft(p, threadId, { body = 'Hello', rationale = RATIONALE, channel = 'email', to = [{ address: p.email }], owner = 'raka' } = {}) {
  const d = await crm.one('service', `INSERT INTO crm.sales_drafts (user_id, lead_id, owner, cold_thread_id) VALUES ($1, $2, $3, $4) RETURNING *`, [p.lead.user_id, p.lead.id, owner, threadId])
  try { await revise(d.id, 1, { body, rationale, channel, to, by: owner }) } catch (e) { await crm.service('DELETE FROM crm.sales_drafts WHERE id = $1', [d.id]); throw e }
  return d
}
const revise = (id, revision, { body = 'Hello again', rationale = null, channel = 'email', to, by = 'raka' }) =>
  crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, cold_rationale) VALUES ($1, $2, $3, $4, 'payment API migration', $5, $6, $7)`,
    [id, revision, channel, JSON.stringify(to), signed(body, to), by, rationale && JSON.stringify(rationale)])
const request = async (id, revision = 1) => crm.one('service', `INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) SELECT user_id, id, $2, owner FROM crm.sales_drafts WHERE id = $1 RETURNING *`, [id, revision])
const decide = (a, status, by = 'admin') => crm.service(`UPDATE crm.approvals SET status = $2, decided_by = $3, decided_via = 'crm', decided_at = $4 WHERE id = $1`, [a.id, status, by, clock])
const approve = async (id, revision = 1) => decide(await request(id, revision), 'approved')
const mid = (id, revision = 1) => `<draft-${id}-r${revision}@mail.example>`
const reserve = (id, revision = 1, account = RAKA) => crm.call('service', 'reserve_draft_send', id, revision, 'raka', 'admin', account, mid(id, revision))
const finalize = (a, outcome, when, person = false) => crm.call('service', 'finalize_draft_send', a.id, a.draft_id, a.revision, a.provider_message_id, person ? 'admin' : 'raka', outcome, when, null, person)
async function send(id, when, revision = 1) {
  await at(when)
  return finalize(await reserve(id, revision), 'accepted', when)
}

/** A confirmed thread whose first email was accepted at `when`. */
async function started(when = '2027-01-04T02:00:00Z', extra = {}, leadExtra = {}) {
  const p = await person(leadExtra)
  await at(when)
  const t = await propose(p, extra)
  await act(t.id, 'confirm')
  const d = await draft(p, t.id, { body: 'First email' })
  await approve(d.id)
  await send(d.id, when)
  return { p, id: t.id, first: d }
}
/** …and whose first follow-up was accepted at `when4`. */
async function followedUp(when = '2027-01-04T02:00:00Z', when4 = '2027-01-08T02:00:00Z', extra, leadExtra) {
  const s = await started(when, extra, leadExtra)
  await at(when4)
  const d = await draft(s.p, s.id, { body: 'First follow-up' })
  await approve(d.id)
  await send(d.id, when4)
  return { ...s, day4: d }
}
const USEFUL = { signal_holds: true, useful: true, reason: 'The migration is still open', new_angle: 'A sandbox endpoint', offer: 'One endpoint with tests and handover' }
const activity = (p, fields) => crm.one('service', `INSERT INTO crm.activities (user_id, lead_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, reconnect_at)
  VALUES ($1, $2, $3, $4, $4, $5, 'delivered', $6, $7, $8) RETURNING *`,
  [p.lead.user_id, p.lead.id, p.lead.contact_id, fields.kind ?? 'email', fields.direction ?? 'inbound', fields.signal ?? null, fields.at ?? '2027-01-06T02:00:00Z', fields.reconnect_at ?? null])
const mail = (kind, extra) => crm.call('service', 'record_cold_mail', { kind, provider_message_id: `<in-${++seq}@buyer.example>`, ...extra }, 'raka')

test('a draft to a contact alone gets the address that will be approved', async () => {
  const p = await person()
  const t = await propose(p)
  const d = await draft(p, t.id, { to: [{ contact_id: p.lead.contact_id }] })
  const rev = await crm.one('service', 'SELECT recipients FROM crm.sales_draft_revisions WHERE draft_id = $1', [d.id])
  assert.deepEqual(rev.recipients, [{ contact_id: p.lead.contact_id, address: p.email }])
  const q = await person()
  const u = await propose(q)
  await crm.service(`UPDATE crm.contacts SET email = '' WHERE id = $1`, [q.lead.contact_id])
  await refused(draft(q, u.id, { to: [{ contact_id: q.lead.contact_id }] }), /no email address/, '23514')
})

// ── Timeline ────────────────────────────────────────────────────────────────

test('the timeline: day 0, 4, 10, 15 and a renewed approach after day 90', async () => {
  const p = await person()
  const t = await propose(p)
  assert.deepEqual([t.status, t.next_step, t.owner, t.day0_at], ['proposed', 'first_email', 'raka', null])
  const d0 = await draft(p, t.id, { body: 'First email' })
  await act(t.id, 'confirm')
  await approve(d0.id)
  assert.equal((await thread(t.id)).day0_at, null)                 // approval starts nothing
  const a = await reserve(d0.id)
  assert.equal((await thread(t.id)).day0_at, null)                 // neither does a reservation
  await finalize(a, 'accepted', '2027-01-04T02:00:00Z')            // Monday 10:00 in Singapore
  let now = await thread(t.id)
  assert.deepEqual([now.status, now.next_step, iso(now.next_at), now.accepted_count, now.last_message_id], ['active', 'day4', '2027-01-08T01:00:00.000Z', 1, mid(d0.id)])

  await at('2027-01-07T08:00:00Z')
  assert.deepEqual(await run(), [])                                // not due, nothing to draft
  await refused(draft(p, t.id), /not due until/)
  await at('2027-01-08T02:00:00Z')
  const [work] = (await run()).filter(w => w.cold_thread_id === t.id)
  assert.deepEqual([work.step, work.phase, work.in_reply_to, work.contact.email, work.emails.length], ['day4', 'draft', mid(d0.id), p.email, 1])
  const d4 = await draft(p, t.id)
  assert.equal((await run()).filter(w => w.cold_thread_id === t.id).length, 0)    // one draft per step
  await refused(draft(p, t.id), /duplicate key/, '23505')
  const rev = await crm.one('service', 'SELECT * FROM crm.sales_draft_revisions WHERE draft_id = $1', [d4.id])
  assert.deepEqual([rev.in_reply_to, rev.subject, rev.cold_rationale.whats_new], [mid(d0.id), 'Re: payment API migration', RATIONALE.whats_new])
  await approve(d4.id)
  await send(d4.id, '2027-01-08T03:00:00Z')

  now = await thread(t.id)
  assert.deepEqual([now.next_step, iso(now.next_at), now.accepted_count], ['day10', '2027-01-18T01:00:00.000Z', 2])
  await at('2027-01-18T02:00:00Z')
  assert.equal((await run()).find(w => w.cold_thread_id === t.id).phase, 'assess')
  await refused(draft(p, t.id), /not been reviewed as useful/)
  await act(t.id, 'assess', USEFUL, 'raka')
  assert.equal((await run()).find(w => w.cold_thread_id === t.id).phase, 'draft')
  const d10 = await draft(p, t.id)
  await approve(d10.id)
  await send(d10.id, '2027-01-18T03:00:00Z')

  now = await thread(t.id)
  assert.deepEqual([now.next_step, iso(now.next_at), now.accepted_count], ['archive', '2027-01-25T01:00:00.000Z', 3])
  await at('2027-01-25T02:00:00Z')
  await run(); await run()
  now = await thread(t.id)
  assert.deepEqual([now.status, now.reason_code, now.next_step], ['archived', 'no_response', null])
  // Silence changes nothing else.
  const lead = await crm.one('service', 'SELECT status FROM crm.leads WHERE id = $1', [p.lead.id])
  const contact = await crm.one('service', 'SELECT do_not_contact FROM crm.contacts WHERE id = $1', [p.lead.contact_id])
  assert.deepEqual([lead.status, contact.do_not_contact], ['new', false])
  assert.equal(await count(`crm.follow_ups WHERE cold_thread_id = $1 AND status IN ('open', 'paused')`, [t.id]), 0)
  assert.equal(await count(`crm.audit_log WHERE entity = 'cold_thread' AND entity_id = $1 AND action = 'archived'`, [t.id]), 1)

  // Day 90 counts working days from day 0. Time alone does nothing, and neither does an old trigger.
  assert.equal(iso(now.reconsider_at), '2027-05-11T01:00:00.000Z')
  const trigger = { signal: 'Published a tender-free partner call', signal_url: 'https://buyer.example/partners', published_on: '2027-05-03' }
  await refused(act(t.id, 'reconsider', trigger), /can be reconsidered from 2027-05-11/)
  await at('2027-05-12T02:00:00Z')
  assert.deepEqual(await run(), [])
  await refused(act(t.id, 'reconsider', { ...trigger, published_on: '2027-01-02' }), /new business trigger/)
  await refused(act(t.id, 'reconsider', { ...trigger, signal_url: SIGNAL.signal_url }), /new business trigger/)
  await refused(act(t.id, 'reconsider', trigger, 'raka'), /may not do this/, '42501')
  await refused(propose(p), /approached before/)
  const again = await act(t.id, 'reconsider', trigger)
  assert.deepEqual([again.status, again.next_step, again.previous_id, again.accepted_count], ['active', 'first_email', t.id, 0])
})

test('weekends and local holidays do not count, in the time zone of the recipient', async () => {
  // Day 0 is a Thursday. Monday 8 February is a holiday in this calendar.
  const s = await started('2027-02-04T02:00:00Z')
  assert.equal(iso((await thread(s.id)).next_at), '2027-02-11T01:00:00.000Z')       // 5, 9, 10, 11 February
  // Accepted late on Thursday in London time is already Friday in Singapore, so day 0 is Friday.
  const p = await person()
  const t = await propose(p)
  await act(t.id, 'confirm')
  const d = await draft(p, t.id)
  await approve(d.id)
  await finalize(await reserve(d.id), 'accepted', '2027-02-04T23:30:00Z')
  const now = await thread(t.id)
  assert.equal((await crm.one('service', 'SELECT day0_date::text AS d FROM crm.cold_threads WHERE id = $1', [t.id])).d, '2027-02-05')
  assert.equal(iso(now.next_at), '2027-02-12T01:00:00.000Z')
})

test('sending waits for working hours of the recipient and keeps the approval', async () => {
  const p = await person()
  await at('2027-01-04T02:00:00Z')
  const t = await propose(p)
  await act(t.id, 'confirm')
  const d = await draft(p, t.id)
  await approve(d.id)
  for (const [when, retry] of [['2027-01-04T12:00:00Z', '2027-01-05T01:00:00Z'], ['2027-01-09T03:00:00Z', '2027-01-11T01:00:00Z'], ['2027-01-04T22:00:00Z', '2027-01-05T01:00:00Z']]) {
    await at(when)
    await assert.rejects(reserve(d.id), e => { assert.deepEqual([e.code, e.detail], ['PT425', retry]); return true })
  }
  assert.equal(await count(`crm.draft_send_attempts WHERE draft_id = $1`, [d.id]), 0)
  await send(d.id, '2027-01-11T01:00:00Z')
  assert.equal(iso((await thread(t.id)).next_at), '2027-01-15T01:00:00.000Z')
})

test('a late approval moves every later date and nothing is bunched', async () => {
  const s = await followedUp('2027-01-04T02:00:00Z', '2027-01-20T02:00:00Z')        // day 12 instead of day 4
  let t = await thread(s.id)
  assert.deepEqual([t.next_step, iso(t.next_at)], ['day10', '2027-01-28T01:00:00.000Z'])    // six working days later
  await at('2027-03-01T02:00:00Z')
  await act(s.id, 'assess', { signal_holds: true, useful: false, reason: 'Nothing new to say' }, 'raka')
  t = await thread(s.id)
  assert.deepEqual([t.next_step, t.day10_outcome, t.skip_reason], ['archive', 'skipped', 'Nothing new to say'])
  await run()
  assert.equal((await thread(s.id)).status, 'archived')
})

test('a pending approval is never advanced or archived, however long it waits', async () => {
  const s = await started()
  await at('2027-01-08T02:00:00Z')
  const d = await draft(s.p, s.id)
  await request(d.id)
  await at('2027-04-01T02:00:00Z')
  await run()
  const t = await thread(s.id)
  assert.deepEqual([t.status, t.next_step], ['active', 'day4'])
  assert.equal((await crm.one('service', 'SELECT status FROM crm.sales_drafts WHERE id = $1', [d.id])).status, 'pending_approval')
})

test('skipping day 4 skips day 10, and a rejected draft is a skip', async () => {
  const [a, b] = [await started(), await started()]
  await at('2027-01-08T02:00:00Z')
  await act(a.id, 'skip', { reason: 'No useful insight' }, 'raka')
  const d = await draft(b.p, b.id)
  await decide(await request(d.id), 'rejected')
  for (const s of [a, b]) {
    const t = await thread(s.id)
    assert.deepEqual([t.day4_outcome, t.day10_outcome, t.next_step, iso(t.next_at)], ['skipped', 'skipped', 'archive', '2027-01-25T01:00:00.000Z'])
  }
  await refused(draft(a.p, a.id), /next step is archive|not due/)
})

test('postponing only moves a date later; pausing and resuming keep one action', async () => {
  const s = await started()
  await refused(act(s.id, 'postpone', { until: '2027-01-06', reason: 'x' }), /later date/)
  await act(s.id, 'postpone', { until: '2027-01-16', reason: 'They are at a conference' })          // a Saturday
  assert.equal(iso((await thread(s.id)).next_at), '2027-01-18T01:00:00.000Z')
  await act(s.id, 'pause', { reason: 'Checking the company' })
  assert.equal((await crm.one('service', 'SELECT status FROM crm.follow_ups WHERE cold_thread_id = $1', [s.id])).status, 'paused')
  await act(s.id, 'resume')
  const rows = await crm.service('SELECT status, due_at FROM crm.follow_ups WHERE cold_thread_id = $1', [s.id])
  assert.deepEqual(rows.map(r => [r.status, iso(r.due_at)]), [['open', '2027-01-18T01:00:00.000Z']])
  await refused(act(s.id, 'pause', { reason: 'stale screen' }, 'admin', 1), /version conflict/, 'PT409')
})

test('an unknown location or calendar goes to a person instead of guessing', async () => {
  const p = await person({ market_country: 'MY', market_time_zone: undefined })
  const t = await propose(p, { country: 'MY' })
  await refused(act(t.id, 'confirm'), /time zone of the recipient is unknown/)
  await refused(act(t.id, 'confirm', { time_zone: 'GMT+8' }), /time zone of the recipient is unknown/)
  await act(t.id, 'confirm', { time_zone: 'Asia/Kuala_Lumpur' })
  const d = await draft(p, t.id)
  await approve(d.id)
  await refused(reserve(d.id), /no holiday calendar for MY/)
  await crm.call('service', 'save_cold_calendar', { country: 'MY', covered_from: '2027-01-01', covered_through: '2027-01-06' }, 'admin')
  await send(d.id, '2027-01-04T02:00:00Z')
  assert.deepEqual([(await thread(t.id)).status, (await thread(t.id)).reason_code], ['paused', 'calendar'])
  await crm.call('service', 'save_cold_calendar', { country: 'MY', covered_from: '2027-01-01', covered_through: '2027-12-31' }, 'admin')
  assert.deepEqual([(await thread(t.id)).status, iso((await thread(t.id)).next_at)], ['active', '2027-01-08T01:00:00.000Z'])
  await refused(propose(await person({ market_country: 'US', market_time_zone: 'America/New_York' }), { country: 'US' }), /postal address/)
})

// ── Who may be pursued ──────────────────────────────────────────────────────

test('excluded workflows are refused as cold outreach and still work as before', async () => {
  for (const lead of [{ source_type: 'inbound' }, { source_type: 'referral' }, { source_type: 'marketplace' }, { source_type: 'procurement' }, { source_type: 'forwarded_brief' }, { acquisition_channel: 'referral' }]) {
    const p = await person(lead)
    await refused(propose(p), /not a cold approach/)
    await crm.owns(p.lead, 'adrian')
    const d = await draft(p, null, { owner: 'adrian' })            // the ordinary route
    assert.equal(d.cold_thread_id, null)
    await approve(d.id)
    await crm.call('service', 'confirm_draft_sent', d.id, 1, 'admin', '2027-01-04T02:00:00Z', null, null)
    assert.equal(await count(`crm.follow_ups WHERE lead_id = $1 AND cold_thread_id IS NOT NULL`, [p.lead.id]), 0)
  }
  const tender = await person()
  await crm.service(`INSERT INTO crm.lead_evidence (lead_id, kind) VALUES ($1, 'tender_notice')`, [tender.lead.id])
  await refused(propose(tender), /tender/)
  const talking = await person()
  await crm.deal({ contact_id: talking.lead.contact_id, stage: 'Discovery' })
  await refused(propose(talking), /active discussion/)
  await refused(propose(await person(), { segment: 'public_institution' }), /permitted contact route/)
  const written = await person()
  await activity(written, { direction: 'outbound' })
  await refused(propose(written), /already been written to/)
  await refused(propose(await person(), {}, 'adrian'), /may not start/, '42501')
})

test('one pursuit per person: no second lead, agent, address or channel', async () => {
  const s = await started()
  const twin = await crm.one('service', `INSERT INTO crm.leads (user_id, title, source_type, source_name, contact_id, company_id) VALUES ($1, 'Second', 'manual', 'manual', $2, $3) RETURNING *`, [s.p.lead.user_id, s.p.lead.contact_id, s.p.lead.company_id])
  await refused(propose({ lead: twin }), /already in a cold email thread/, 'PT409')
  const other = { lead: twin, email: s.p.email }
  await refused(draft(other, null, { owner: 'adrian' }), /write through it/)
  await refused(draft(other, null, { channel: 'linkedin', to: [{ contact_id: s.p.lead.contact_id }] }), /write through it/)
  await refused(draft(s.p, null, { channel: 'linkedin', to: [{ address: 'linkedin.example/in/person' }] }), /write through it/)
  // Somebody contacts them by hand: the thread waits for a decision.
  await activity(s.p, { direction: 'outbound', kind: 'whatsapp' })
  assert.equal((await thread(s.id)).reason_code, 'contacted_elsewhere')
})

test('an ordinary draft can be marked as the cold email before it is sent, and unmarked', async () => {
  await at('2027-01-04T02:00:00Z')
  const p = await person()
  const d = await draft(p, null)
  const t = await propose(p, { draft_id: d.id }, 'admin')
  const linked = () => crm.one('service', 'SELECT cold_thread_id, cold_step FROM crm.sales_drafts WHERE id = $1', [d.id])
  assert.deepEqual(await linked(), { cold_thread_id: t.id, cold_step: 'first_email' })
  assert.equal((await propose(p, { draft_id: d.id }, 'admin')).id, t.id)
  await act(t.id, 'decline', { reason: 'We met at an event' })
  assert.deepEqual(await linked(), { cold_thread_id: null, cold_step: null })
  await approve(d.id)
  await refused(reserve(d.id), /nothing shows that this person was in contact/, '23514')    // unmarking alone opens no way around the rules
  await refused(crm.call('service', 'set_contact_basis', d.id, 'We met at an event', 'raka'), /only an admin/, '42501')
  await crm.call('service', 'set_contact_basis', d.id, 'We met at an event', 'admin')
  await refused(reserve(d.id), /this revision is not approved/)      // that approval was for the outreach address
  await approve(d.id)
  await refused(reserve(d.id), /belongs to another route/)          // and never from the outreach address
  assert.equal((await reserve(d.id, 1, 'office@mail.example')).state, 'reserved')             // an ordinary email again
  const theirs = await person()
  await crm.owns(theirs.lead, 'adrian')
  await refused(propose(theirs, { draft_id: (await draft(theirs, null, { owner: 'adrian' })).id }, 'admin'), /sent as Raka/)
})

test('a draft written before the thread existed cannot be approved or sent around it', async () => {
  const p = await person()
  const loose = await draft(p, null)
  await approve(loose.id)
  await propose(p)
  await refused(reserve(loose.id), /write through it/)
})

test('duplicate review joins two pursuits of one person', async () => {
  const [a, b] = [await started(), await started()]
  const r = await crm.one('service', `INSERT INTO crm.duplicate_reviews (entity, record_a, record_b, match_reasons, flagged_by)
    VALUES ('contact', least($1::uuid, $2::uuid), greatest($1::uuid, $2::uuid), '{name}', 'clara') RETURNING id`, [a.p.lead.contact_id, b.p.lead.contact_id])
  await crm.call('service', 'resolve_duplicate', r.id, 'merged', b.p.lead.contact_id, 'clara')
  const [x, y] = [await thread(a.id), await thread(b.id)]
  assert.deepEqual([x.contact_id, x.status], [b.p.lead.contact_id, 'active'])
  assert.deepEqual([y.status, y.reason_code], ['stopped', 'duplicate'])
})

test('nothing is possible while switched off, and switching on enrols nobody', async () => {
  const s = await started()
  await at('2027-01-08T02:00:00Z')
  const d = await draft(s.p, s.id)
  await approve(d.id)
  const before = await count('crm.cold_threads')
  await crm.call('service', 'save_cold_settings', { enabled: false }, 'admin')
  assert.equal((await crm.call('service', 'capabilities')).cold_follow_ups, false)
  assert.deepEqual(await run(), [])
  await refused(reserve(d.id), /switched off/)
  await refused(propose(await person()), /switched off/)
  await draft(await person(), null)                                // ordinary drafts are not affected
  await crm.call('service', 'save_cold_settings', { enabled: true }, 'admin')
  assert.equal(await count('crm.cold_threads'), before)
  assert.equal((await crm.call('service', 'capabilities')).cold_follow_ups, true)
  await refused(crm.call('service', 'save_cold_settings', { second_gap: 3 }, 'admin'), /second_gap/)
  await refused(crm.call('service', 'save_cold_settings', { enabled: true }, 'raka'), /only an admin/, '42501')
})

// ── Stops ───────────────────────────────────────────────────────────────────

test('a reply on any channel pauses an approved, unsent email; the signal decides what follows', async () => {
  const cases = { positive: ['stopped', 'positive_reply'], neutral: ['stopped', 'conversation'], rejection: ['stopped', 'rejected'], ambiguous: ['paused', 'reply_unclear'], null: ['paused', 'reply_unclear'] }
  for (const [signal, expected] of Object.entries(cases)) {
    const s = await started()
    await at('2027-01-08T02:00:00Z')
    const d = await draft(s.p, s.id)
    await approve(d.id)
    await activity(s.p, { kind: 'whatsapp', signal: signal === 'null' ? null : signal })
    const t = await thread(s.id)
    assert.deepEqual([t.status, t.reason_code], expected, signal)
    await refused(reserve(d.id), /cannot send/)
    const lead = await crm.one('service', 'SELECT owner, status FROM crm.leads WHERE id = $1', [s.p.lead.id])
    if (signal === 'positive') assert.equal(lead.owner, 'adrian')
    if (signal === 'rejection') assert.equal(lead.status, 'skipped')
    // Once they have answered, an ordinary reply is allowed again.
    if (signal === 'neutral') await draft(s.p, null)
    if (expected[0] === 'paused') await refused(act(s.id, 'resume'), /the buyer answered/)
  }
})

test('a reply on a converted lead reaches the thread, and one dated reminder is kept', async () => {
  const s = await started()
  const deal = await crm.convert(s.p.lead.id, { stage: 'Contacted' }).catch(() => crm.convert(s.p.lead.id, { stage: 'Qualified' }))
  const say = when => crm.service(`INSERT INTO crm.activities (user_id, deal_id, kind, direction, visibility, buyer_signal, reconnect_at) VALUES ($1, $2, 'email', 'inbound', 'delivered', 'reconnect_later', $3)`, [s.p.lead.user_id, deal.id, when])
  await say('2027-03-01T02:00:00Z')
  assert.deepEqual([(await thread(s.id)).status, (await thread(s.id)).reason_code], ['stopped', 'reconnect_later'])
  assert.equal(await count(`crm.follow_ups WHERE deal_id = $1 AND kind = 'reminder' AND status = 'open'`, [deal.id]), 1)
})

test('opting out after approval suppresses the person everywhere and cancels the draft', async () => {
  const s = await started()
  await at('2027-01-08T02:00:00Z')
  const d = await draft(s.p, s.id)
  await approve(d.id)
  const r = await mail('opt_out', { references: [mid(s.first.id)], needs_thread: true })
  assert.deepEqual([r.matched, r.status, r.reason_code], [true, 'stopped', 'opt_out'])
  const c = await crm.one('service', 'SELECT do_not_contact, dnc_scope FROM crm.contacts WHERE id = $1', [s.p.lead.contact_id])
  assert.deepEqual([c.do_not_contact, c.dnc_scope], [true, 'all'])
  assert.equal((await crm.one('service', 'SELECT status FROM crm.sales_drafts WHERE id = $1', [d.id])).status, 'cancelled')
  await refused(reserve(d.id), /cannot send/)
  // Known only by address, and told twice because the first answer got lost: still the same thread.
  const again = { provider_message_id: '<no-again@buyer.example>', address: (await started()).p.email }
  const first = await mail('opt_out', again)
  assert.deepEqual([first.new, first.status], [true, 'stopped'])
  assert.deepEqual(await mail('opt_out', again), { ...first, new: false })
  // A bare "no" that answers none of our emails proves nothing.
  assert.equal((await mail('opt_out', { address: (await started()).p.email, needs_thread: true })).matched, false)
})

test('out of office holds until the return date; without a date a person decides', async () => {
  const s = await started()
  await at('2027-01-05T02:00:00Z')
  const r = await mail('auto_reply', { references: [mid(s.first.id)], return_on: '2027-01-16' })
  assert.equal(r.reason_code, 'out_of_office')
  await at('2027-01-15T02:00:00Z')
  await run()
  assert.equal((await thread(s.id)).status, 'paused')
  await at('2027-01-18T01:30:00Z')                                  // the first working day after
  await run()
  const t = await thread(s.id)
  assert.deepEqual([t.status, t.next_step, iso(t.next_at)], ['active', 'day4', '2027-01-18T01:00:00.000Z'])
  const vague = await started()
  assert.equal((await mail('auto_reply', { address: vague.p.email })).reason_code, 'absence_unclear')
  await at('2027-03-01T02:00:00Z')
  await run()
  assert.equal((await thread(vague.id)).status, 'paused')
  // Automatic replies are not buyer engagement.
  assert.equal(await count(`crm.activities WHERE lead_id = ANY ($1) AND direction = 'inbound'`, [[s.p.lead.id, vague.p.lead.id]]), 0)
})

test('a hard bounce or a complaint ends it; a delivery problem waits for a person', async () => {
  const [bounce, spam, slow] = [await started(), await started(), await started()]
  assert.equal((await mail('bounce', { references: [mid(bounce.first.id)] })).reason_code, 'hard_bounce')
  assert.equal((await mail('complaint', { address: spam.p.email })).reason_code, 'complaint')
  assert.equal((await crm.one('service', 'SELECT do_not_contact FROM crm.contacts WHERE id = $1', [spam.p.lead.contact_id])).do_not_contact, true)
  assert.deepEqual([(await mail('delivery_problem', { references: [mid(slow.first.id)] })).status, (await thread(slow.id)).reason_code], ['paused', 'delivery_uncertain'])
})

test('a late reply is accepted and shown on the archived record', async () => {
  const s = await started()
  await at('2027-01-08T02:00:00Z')
  await act(s.id, 'skip', { reason: 'Weak' })
  await at('2027-01-25T02:00:00Z')
  await run()
  await at('2027-01-28T02:00:00Z')
  await mail('reply', { address: s.p.email })
  let t = await thread(s.id)
  assert.deepEqual([t.status, t.reason_code, !!t.late_reply_at, !!t.archived_at], ['paused', 'reply_unclear', true, true])
  await refused(act(s.id, 'resume', { not_a_reply: true }), /late reply is a conversation/)
  await activity(s.p, { signal: 'positive' })
  t = await thread(s.id)
  assert.equal(t.reason_code, 'positive_reply')
})

// ── Approval and sending ────────────────────────────────────────────────────

test('only the named approver approves, and an edit needs a new approval', async () => {
  const p = await person()
  const t = await propose(p)
  await act(t.id, 'confirm')
  await crm.pg.exec(`INSERT INTO crm.team_members (key, display_name, title, kind, can_approve) VALUES ('second-admin', 'Second', 'Admin', 'human', true) ON CONFLICT DO NOTHING`)
  const d = await draft(p, t.id)
  const a = await request(d.id)
  await refused(decide(a, 'approved', 'second-admin'), /only admin approves cold emails/, '42501')
  await refused(act(t.id, 'skip', { reason: 'x' }, 'second-admin'), /may not decide/, '42501')
  await decide(a, 'approved')
  await revise(d.id, 2, { to: [{ address: p.email }], by: 'admin' })
  await at('2027-01-04T02:00:00Z')
  await refused(reserve(d.id, 1), /revision 2 replaced/)
  await refused(reserve(d.id, 2), /not approved/)
  await approve(d.id, 2)
  await send(d.id, '2027-01-04T02:00:00Z', 2)
  const rows = await crm.service('SELECT cold_rationale FROM crm.sales_draft_revisions WHERE draft_id = $1 ORDER BY revision', [d.id])
  assert.deepEqual(rows[1].cold_rationale, rows[0].cold_rationale)  // the edit kept the reasoning
})

test('a failed send does not move the clock and an uncertain one holds everything', async () => {
  const p = await person()
  await at('2027-01-04T02:00:00Z')
  const t = await propose(p)
  await act(t.id, 'confirm')
  const d = await draft(p, t.id)
  await approve(d.id)
  await finalize(await reserve(d.id), 'failed', '2027-01-04T02:00:00Z')
  assert.equal((await thread(t.id)).day0_at, null)
  const a = await crm.call('service', 'reserve_draft_send', d.id, 1, 'raka', 'admin', RAKA, '<second@mail.example>')
  await finalize(a, 'uncertain', '2027-01-04T02:01:00Z')
  assert.equal((await thread(t.id)).reason_code, 'send_uncertain')
  await at('2027-06-01T02:00:00Z')
  await run()
  assert.equal((await thread(t.id)).status, 'paused')
  await refused(act(t.id, 'resume'), /settle the uncertain email/)
  await finalize(a, 'accepted', '2027-01-04T02:01:00Z', true)       // a person found it in the Sent folder
  const now = await thread(t.id)
  assert.deepEqual([now.status, now.next_step, now.accepted_count, now.last_message_id], ['active', 'day4', 1, '<second@mail.example>'])
})

test('a replayed finalization, a duplicate event and two workers change nothing twice', async () => {
  const s = await started()
  const a = await crm.one('service', `SELECT * FROM crm.draft_send_attempts WHERE draft_id = $1`, [s.first.id])
  const version = (await thread(s.id)).version
  await finalize(a, 'accepted', '2027-01-20T02:00:00Z')
  assert.equal((await thread(s.id)).version, version)
  await at('2027-01-08T02:00:00Z')
  const [x, y] = await Promise.all([run(), run()])
  assert.deepEqual(x, y)
  assert.equal(await count(`crm.follow_ups WHERE cold_thread_id = $1`, [s.id]), 1)
  const both = await Promise.allSettled([draft(s.p, s.id), draft(s.p, s.id)])
  assert.deepEqual(both.map(r => r.status).sort(), ['fulfilled', 'rejected'])
  const event = { references: [mid(s.first.id)], provider_message_id: '<same@buyer.example>' }
  assert.deepEqual([(await mail('reply', event)).new, (await mail('reply', event)).new], [true, false])
})

test('cold emails are sent by the coordinator only, in their own thread and from the same address', async () => {
  const s = await started()
  await at('2027-01-08T02:00:00Z')
  await refused(draft(s.p, s.id, { rationale: null }), /what is new/)
  await refused(draft(s.p, s.id, { to: [{ address: s.p.email }, { address: 'boss@buyer.example' }] }), /one contact only/)
  await refused(draft(s.p, s.id, { channel: 'whatsapp' }), /email in the same thread/)
  const d = await draft(s.p, s.id)
  await approve(d.id)
  await refused(crm.call('service', 'confirm_draft_sent', d.id, 1, 'admin', null, null, null), /only by the coordinator/)
  await refused(reserve(d.id, 1, 'adrian@mail.example'), /another address/)
})

test('a member cannot step around the rules in the dashboard', async () => {
  const s = await started()
  const f = await crm.one('service', 'SELECT id FROM crm.follow_ups WHERE cold_thread_id = $1', [s.id])
  for (const set of [`due_at = now()`, `status = 'cancelled', status_reason = 'x'`, `status = 'done', completion_evidence = 'x'`, `cold_thread_id = NULL`]) {
    await refused(crm.member(`UPDATE crm.follow_ups SET ${set} WHERE id = $1`, [f.id]), /cold outreach list/)
  }
  await refused(crm.member(`UPDATE crm.sales_drafts SET cold_thread_id = NULL WHERE id = $1`, [s.first.id]), /cannot be edited/)
  for (const text of [`UPDATE crm.cold_threads SET status = 'active'`, `UPDATE crm.cold_settings SET enabled = true`, `DELETE FROM crm.cold_pilot_assignments`]) await refused(crm.member(text), /permission denied/)
  await refused(crm.member(`SELECT crm.cold_action($1, 'skip', '{}', 'admin', NULL)`, [s.id]), /permission denied/)
  await refused(crm.service(`UPDATE crm.cold_threads SET status = 'active'`), /permission denied/)
  assert.ok((await crm.call('member', 'cold_overview')).threads.length > 0)
})

test('an overdue cold email is not escalated like an ordinary follow-up', async () => {
  const s = await started()
  await crm.pg.exec(`ALTER TABLE crm.follow_ups DISABLE TRIGGER follow_ups_cold`)
  await crm.service(`UPDATE crm.follow_ups SET due_at = now() - interval '1 day' WHERE cold_thread_id = $1`, [s.id])
  await crm.pg.exec(`ALTER TABLE crm.follow_ups ENABLE TRIGGER follow_ups_cold`)
  await crm.call('service', 'escalate_overdue_follow_ups')
  assert.equal((await crm.one('service', 'SELECT escalated_at FROM crm.follow_ups WHERE cold_thread_id = $1', [s.id])).escalated_at, null)
})

// ── Pilot ───────────────────────────────────────────────────────────────────

test('the pilot assigns a company once, after the same review, and reports both groups over one window', async () => {
  await at('2027-07-01T02:00:00Z')
  await crm.call('service', 'set_cold_pilot', 'startup_sme', 'admin')
  await refused(crm.call('service', 'set_cold_pilot', 'bank_fintech', 'admin'), /end the pilot/, 'PT409')
  const segment = { segment: 'startup_sme' }
  const all = []
  for (let i = 0; i < 12; i++) all.push(await followedUp('2027-07-05T02:00:00Z', '2027-07-09T02:00:00Z', segment))
  const weak = await followedUp('2027-07-05T02:00:00Z', '2027-07-09T02:00:00Z', segment)
  const unknown = await followedUp('2027-07-05T02:00:00Z', '2027-07-09T02:00:00Z', segment)
  await crm.service(`INSERT INTO crm.companies (user_id, name, domain) SELECT user_id, 'Copy', domain FROM crm.companies WHERE id = $1`, [unknown.p.lead.company_id])
  assert.equal(await count('crm.cold_pilot_assignments'), 0)        // nobody is assigned before the review
  await at('2027-07-19T02:00:00Z')
  for (const s of [...all, unknown]) await act(s.id, 'assess', USEFUL, 'raka')
  await act(all[0].id, 'assess', { ...USEFUL, useful: false }, 'raka')      // a retry cannot change the answer
  await act(weak.id, 'assess', { signal_holds: false, useful: true, reason: 'They hired a team' }, 'raka')
  const arms = Object.fromEntries((await crm.service('SELECT thread_id, arm FROM crm.cold_pilot_assignments')).map(r => [r.thread_id, r.arm]))
  assert.deepEqual(Object.keys(arms).sort(), all.map(s => s.id).sort())
  assert.equal((await thread(unknown.id)).day10_outcome, 'skipped')

  // Force one known company into each arm, so the rest of this test does not depend on chance.
  const [a, b, b2] = all
  await crm.pg.exec(`UPDATE crm.cold_pilot_assignments SET arm = 'A' WHERE thread_id = '${a.id}'; UPDATE crm.cold_pilot_assignments SET arm = 'B' WHERE thread_id IN ('${b.id}', '${b2.id}');
    UPDATE crm.cold_threads SET next_step = 'day10', day10_outcome = NULL, status = 'active', next_at = '2027-07-19T01:00:00Z' WHERE id IN ('${a.id}', '${b.id}', '${b2.id}')`)
  await refused(draft(a.p, a.id), /pilot assigned this company/)
  const second = await draft(b.p, b.id)
  await approve(second.id)
  await send(second.id, '2027-07-19T03:00:00Z')

  // A second contact at a company in group A gets the same treatment.
  const colleague = { ...a.p, email: 'colleague@buyer.example' }
  const c = await crm.one('service', `INSERT INTO crm.contacts (user_id, full_name, email, company_id) VALUES ($1, 'Colleague', $2, $3) RETURNING id`, [a.p.lead.user_id, colleague.email, a.p.lead.company_id])
  colleague.lead = await crm.one('service', `INSERT INTO crm.leads (user_id, title, source_type, source_name, contact_id, company_id) VALUES ($1, 'Colleague', 'manual', 'manual', $2, $3) RETURNING *`, [a.p.lead.user_id, c.id, a.p.lead.company_id])
  await crm.call('service', 'record_outreach_contact', { contact_id: c.id, source_url: 'https://buyer.example/team' }, 'raka')
  const t2 = await propose(colleague, { ...segment, country: 'SG', time_zone: 'Asia/Singapore' })
  await act(t2.id, 'confirm')
  for (const when of ['2027-07-19T03:00:00Z', '2027-07-23T03:00:00Z']) {
    await at(when)
    const d = await draft(colleague, t2.id)
    await approve(d.id)
    await send(d.id, when)
  }
  await at('2027-08-02T03:00:00Z')
  await act(t2.id, 'assess', USEFUL, 'raka')
  assert.equal((await thread(t2.id)).day10_outcome, 'holdout')

  // Group A: archived, then a positive reply and a meeting inside the window. Group B: a win after it.
  await at('2027-07-30T02:00:00Z')
  await run()
  await activity(a.p, { signal: 'positive', at: '2027-07-30T03:00:00Z' })
  await activity(a.p, { signal: 'positive', at: '2027-07-30T04:00:00Z' })
  await crm.service(`UPDATE crm.leads SET status = 'qualified' WHERE id = $1`, [a.p.lead.id])
  await activity(a.p, { kind: 'meeting', at: '2027-07-30T05:00:00Z' })
  await activity(b.p, { signal: 'positive', at: '2027-08-20T03:00:00Z' })       // after day 20
  const deal = await crm.convert(b.p.lead.id)
  await crm.admin(`UPDATE crm.deals SET stage = 'Won', value = 900, currency = 'SGD' WHERE id = $1`, [deal.id])
  await crm.pg.exec(`ALTER TABLE crm.deals DISABLE TRIGGER USER; UPDATE crm.deals SET stage_changed_at = '2027-09-01T00:00:00Z', created_at = '2027-08-25T00:00:00Z' WHERE id = '${deal.id}'; ALTER TABLE crm.deals ENABLE TRIGGER USER`)

  const early = await crm.call('member', 'cold_pilot_report', null)
  assert.equal(early.arms.A.pending + early.arms.B.pending, 12)     // no window has ended yet, so no rate
  assert.equal(early.arms.A.observed_positive, 0)
  await at('2027-09-02T02:00:00Z')
  const r = await crm.call('member', 'cold_pilot_report', null)
  assert.equal(r.arms.A.assigned + r.arms.B.assigned, 12)
  assert.deepEqual([r.arms.A.observed_positive, r.arms.A.positive, r.arms.A.met, r.arms.A.meetings, r.arms.A.second_follow_ups], [1, 1, 1, 1, 0])
  assert.deepEqual([r.arms.B.positive, r.arms.B.second_follow_ups, r.arms.B.won, r.arms.B.won_later], [0, 1, 0, 1])
  assert.deepEqual([r.arms.B.won_value, r.arms.B.won_value_later], [{}, { SGD: 900 }])
  assert.ok(r.arms.B.without_second_follow_up >= 1)                 // b2 stays in its group without an email
  assert.deepEqual(r.not_assigned, { 'company identity unresolved': 1, 'no useful second follow-up': 1 })
  await crm.call('service', 'set_cold_pilot', null, 'admin')
})
