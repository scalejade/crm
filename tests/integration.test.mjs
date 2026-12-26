// The rules behind the agent service and website endpoints: lead identity, website enquiries,
// two-step email and who may call what. The HTTP side is checked by tests/contract-check.mjs.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { openCrm, USERS } from './db.mjs'
import { SERVICES, serviceKeys } from '../lib/commercial.ts'
import { INTAKE_SERVICES, validateIntake } from '../lib/intake.ts'
import { agentMayCall, larkMayCall } from '../lib/agent-scope.ts'

let crm
before(async () => { crm = await openCrm() })

const count = async (text, params) => Number((await crm.one('service', `SELECT count(*) AS n FROM ${text}`, params)).n)
const uuid = n => `7a961cb7-2fa9-4808-83f6-${String(n).padStart(12, '0')}`
const DAY = '2026-12-01T03:00:00Z'

// ── Lead identity ───────────────────────────────────────────────────────────

const AGENCY = {
  source_type: 'marketplace', source_name: 'board.example', source_url: 'https://board.example/agency', vendor_intent: 'explicit',
  company: { name: 'Example Agency', domain: 'agency.example', country: 'SG', industry: 'Software agency' },
  contact: { name: 'Ana Example', email: 'ana@agency.example', title: 'Delivery Director' },
  buyer_type: 'agency_integrator', market_country: 'SG', market_time_zone: 'Asia/Singapore', service: 'data_integration',
  engagement_type: 'subcontracted', agent_objective_ref: 'O-7',
}
const REQUEST = [{ kind: 'vendor_request', strength: 'strong', url: AGENCY.source_url, excerpt: 'Budget US$500' }]

test('two named projects on one listing page are two leads, and a retry adds nothing', async () => {
  const save = (project, extra = {}) => crm.capture({ ...AGENCY, title: project, project, ...extra }, REQUEST)
  const [api, stock] = [await save('Order API'), await save('Stock sync')]
  assert.notEqual(api.lead_id, stock.lead_id)
  assert.deepEqual(await save('order api'), { lead_id: api.lead_id, created: false })
  assert.equal(await count(`crm.companies WHERE normalized_domain = 'agency.example'`), 1)
  assert.equal(await count(`crm.contacts WHERE normalized_email = 'ana@agency.example'`), 1)
  assert.equal(await count(`crm.outbox_events WHERE type = 'lead.created' AND lead_id = ANY ($1)`, [[api.lead_id, stock.lead_id]]), 2)
  const lead = await crm.one('service', `SELECT * FROM crm.leads WHERE id = $1`, [api.lead_id])
  assert.deepEqual([lead.agent_objective_ref, lead.service, lead.engagement_type, lead.acquisition_channel], ['O-7', 'data_integration', 'subcontracted', 'marketplace'])

  // Without a domain the listing alone must keep them apart, and a retry must not add a company.
  const nameless = { company: { name: 'Quiet Studio' }, contact: undefined, source_url: 'https://board.example/quiet' }
  const [a, b, again] = [await save('Order API', nameless), await save('Stock sync', nameless), await save('Order API', nameless)]
  assert.notEqual(a.lead_id, b.lead_id)
  assert.deepEqual(again, { lead_id: a.lead_id, created: false })
  assert.equal(await count(`crm.companies WHERE name = 'Quiet Studio'`), 2)
})

test('an unnamed capture of a page takes the first project name it gets, not the second', async () => {
  const save = project => crm.capture({ title: 'Listing', source_type: 'marketplace', source_name: 'board', source_url: 'https://board.example/9', project })
  const first = await save(undefined)
  assert.equal((await save('Portal')).lead_id, first.lead_id)
  assert.equal((await save(undefined)).lead_id, first.lead_id)
  assert.notEqual((await save('Mobile app')).lead_id, first.lead_id)
})

test('the id of a merged lead resolves through every merge', async () => {
  const ids = []
  for (const n of [1, 2, 3]) ids.push((await crm.capture({ title: `M${n}`, source_external_id: `m${n}` })).lead_id)
  const merge = async (keep, drop) => {
    const r = await crm.one('service', `INSERT INTO crm.duplicate_reviews (entity, record_a, record_b, match_reasons, flagged_by) VALUES ('lead', least($1::uuid, $2::uuid), greatest($1::uuid, $2::uuid), '{same}', 'clara') RETURNING id`, [keep, drop])
    await crm.call('service', 'resolve_duplicate', r.id, 'merged', keep, 'clara')
  }
  await merge(ids[1], ids[0])
  await merge(ids[2], ids[1])
  const resolve = async id => (await crm.one('service', `SELECT crm.resolve_lead($1) AS id`, [id])).id
  assert.deepEqual([await resolve(ids[0]), await resolve(ids[1]), await resolve(ids[2]), await resolve(uuid(0))], [ids[2], ids[2], ids[2], null])
})

// ── Website enquiries ───────────────────────────────────────────────────────

const enquiry = (n, extra = {}) => {
  const r = validateIntake({ submission_id: uuid(n), email: `visitor${n}@personal.example`, intent: 'project', locale: 'en',
    description: 'We need our two order systems to talk to each other.', ...extra })
  assert.ok(r.ok, JSON.stringify(r))
  return r.intake
}
const receive = p => crm.one('service', `SELECT * FROM crm.receive_website_enquiry($1, $2)`, [USERS.admin, JSON.stringify(p)])
const leadOf = async n => crm.one('service', `SELECT l.*, to_jsonb(w) AS enquiry FROM crm.website_enquiries w JOIN crm.leads l ON l.id = w.lead_id WHERE w.submission_id = $1`, [uuid(n)])

test('one submission: one receipt, one lead for Adrian, one event; edited content conflicts', async () => {
  const p = enquiry(1, { intent: 'partner', service: 'data_integration', organization: 'Example Agency', origin_path: '/partners', budget_text: '500–750', currency: 'USD', timeline: 'Next month', locale: 'id' })
  const first = await receive(p)
  assert.equal(first.created, true)
  assert.deepEqual(await receive(p), { receipt_id: first.receipt_id, created: false })
  await assert.rejects(receive({ ...p, description: `${p.description} Edited.` }), e => e.code === '23505')

  const lead = await leadOf(1)
  assert.deepEqual([lead.source_type, lead.source_name, lead.source_external_id, lead.acquisition_channel, lead.owner, lead.service, lead.origin],
    ['inbound', 'website', uuid(1), 'website', 'adrian', 'data_integration', 'inbound'])
  // Interest in a partnership and a page language say nothing about who or where the buyer is.
  assert.deepEqual([lead.buyer_type, lead.engagement_type, lead.market_country, lead.company_id, lead.vendor_intent], [null, null, null, null, 'unknown'])
  assert.deepEqual([lead.enquiry.intent, lead.enquiry.locale, lead.enquiry.origin_path, lead.enquiry.budget_text, lead.enquiry.currency, lead.enquiry.organization],
    ['partner', 'id', '/partners', '500–750', 'USD', 'Example Agency'])
  const events = await crm.service(`SELECT data FROM crm.outbox_events WHERE type = 'lead.created' AND lead_id = $1`, [lead.id])
  assert.deepEqual(events.map(e => e.data), [{ source_name: 'website', source_type: 'inbound', owner: 'adrian', contact_suppressed: false }])

  const deal = await crm.convert(lead.id)
  assert.deepEqual([deal.value, deal.currency, deal.value_status], [null, null, 'unknown'])
  assert.equal((await leadOf(1)).deal_id, deal.id)            // the enquiry stays with the converted lead
})

test('someone who opted out, or a missing Adrian, goes to the operator instead of outreach', async () => {
  await receive(enquiry(2))
  const { contact_id } = await leadOf(2)
  await crm.service(`UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all', dnc_reason = 'asked' WHERE id = $1`, [contact_id])
  await receive(enquiry(3, { email: ' Visitor2@Personal.example ' }))
  const lead = await leadOf(3)
  assert.deepEqual([lead.contact_id, lead.owner, lead.enquiry.operator_check], [contact_id, 'admin', 'suppressed'])
  assert.equal((await crm.one('service', `SELECT do_not_contact FROM crm.contacts WHERE id = $1`, [contact_id])).do_not_contact, true)
  const tasks = id => crm.service(`SELECT owner, kind FROM crm.follow_ups WHERE lead_id = $1`, [id])
  assert.deepEqual(await tasks(lead.id), [{ owner: 'admin', kind: 'internal' }])
  assert.equal((await crm.one('service', `SELECT data FROM crm.outbox_events WHERE type = 'lead.created' AND lead_id = $1`, [lead.id])).data.contact_suppressed, true)

  await crm.pg.exec(`UPDATE crm.team_members SET active = false WHERE key = 'adrian'`)
  await receive(enquiry(4))
  await crm.pg.exec(`UPDATE crm.team_members SET active = true WHERE key = 'adrian'`)
  const orphan = await leadOf(4)
  assert.deepEqual([orphan.owner, orphan.enquiry.operator_check, await tasks(orphan.id)], ['admin', 'no_owner', [{ owner: 'admin', kind: 'internal' }]])
})

test('new enquiries are limited; repeating a received one is not', async () => {
  for (let n = 10; n < 15; n++) await receive(enquiry(n, { email: 'busy@personal.example' }))
  await assert.rejects(receive(enquiry(15, { email: 'busy@personal.example' })), e => e.code === 'PT429')
  assert.equal((await receive(enquiry(10, { email: 'busy@personal.example' }))).created, false)
})

test('the intake accepts only its own fields and safe values', () => {
  const base = { submission_id: uuid(1), email: 'a@b.example', description: 'x'.repeat(20), intent: 'project', locale: 'en' }
  assert.ok(validateIntake(base).ok)
  assert.ok(validateIntake({ ...base, origin_path: '/services/data-analytics', name: null, budget_text: '' }).ok)
  const bad = {
    owner: 'raka', source_type: 'referral', email: 'nobody', description: 'brief', intent: 'buy', locale: 'sg', service: 'ai', submission_id: '1',
    origin_path: '/partners?email=x', budget_text: '500', currency: 'usd', name: 5, timeline: 'x'.repeat(161),
  }
  for (const [k, v] of Object.entries(bad)) {
    const r = validateIntake({ ...base, [k]: v })
    assert.equal(r.ok, false, k)
    assert.ok(!JSON.stringify(r.errors).includes(String(v)) || String(v).length < 3, `${k} echoes the value`)
  }
  for (const path of ['//evil.example', '/admin', '/en/partners', 'https://x.example', '/services/../admin', '/partners#a']) {
    assert.equal(validateIntake({ ...base, origin_path: path }).ok, false, path)
  }
  for (const k of ['submission_id', 'email', 'description', 'intent', 'locale']) assert.equal(validateIntake({ ...base, [k]: undefined }).ok, false, k)
})

// ── Two-step email ──────────────────────────────────────────────────────────

let n = 0
/** A deal with a contact, an approved email draft and the outreach follow-up it completes. */
async function approvedEmail({ to, approve = true } = {}) {
  const email = `buyer${++n}@buyer.example`
  const contact = await crm.one('service', `INSERT INTO crm.contacts (full_name, email, user_id) VALUES ('Buyer', $1, $2) RETURNING id`, [email, USERS.admin])
  const deal = await crm.deal({ contact_id: contact.id })
  const d = await crm.one('service', `INSERT INTO crm.sales_drafts (user_id, deal_id, owner) VALUES ($1, $2, 'raka') RETURNING id`, [USERS.admin, deal.id])
  const s = { id: d.id, deal: deal.id, contact: contact.id, message: `<draft-${d.id}-r1@mail.example>` }
  s.revise = (revision, recipients = to ?? [{ contact_id: contact.id }]) => crm.service(
    `INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by) VALUES ($1, $2, 'email', $3, 'Hello', 'Text', 'raka')`,
    [d.id, revision, JSON.stringify(recipients)])
  s.approve = revision => crm.service(`WITH a AS (INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) VALUES ($1, $2, $3, 'raka') RETURNING id) SELECT id FROM a`, [USERS.admin, d.id, revision])
    .then(([a]) => crm.service(`UPDATE crm.approvals SET status = 'approved', decided_by = 'admin', decided_via = 'crm', decided_at = now() WHERE id = $1`, [a.id]))
  s.followUp = (await crm.one('service', `INSERT INTO crm.follow_ups (user_id, deal_id, action, kind, owner, due_at, draft_id) VALUES ($1, $2, 'Email', 'outreach', 'raka', now(), $3) RETURNING id`, [USERS.admin, deal.id, d.id])).id
  s.other = (await crm.one('service', `INSERT INTO crm.follow_ups (user_id, deal_id, action, kind, owner, due_at) VALUES ($1, $2, 'Unrelated', 'internal', 'clara', now()) RETURNING id`, [USERS.admin, deal.id])).id
  s.reserve = (revision = 1, actor = 'raka', message = s.message) => crm.call('service', 'reserve_draft_send', d.id, revision, actor, 'admin', 'raka@mail.example', message)
  s.finalize = (r, outcome, { person = false, actor = person ? 'admin' : 'raka', message = r.provider_message_id, revision = r.revision } = {}) =>
    crm.call('service', 'finalize_draft_send', r.id, d.id, revision, message, actor, outcome, DAY, null, person)
  s.state = async () => ({
    draft: (await crm.one('service', `SELECT status FROM crm.sales_drafts WHERE id = $1`, [d.id])).status,
    activities: await count(`crm.activities WHERE deal_id = $1 AND direction = 'outbound'`, [deal.id]),
    events: await count(`crm.outbox_events WHERE type = 'draft.sent' AND deal_id = $1`, [deal.id]),
    followUp: (await crm.one('service', `SELECT status FROM crm.follow_ups WHERE id = $1`, [s.followUp])).status,
    other: (await crm.one('service', `SELECT status FROM crm.follow_ups WHERE id = $1`, [s.other])).status,
  })
  await s.revise(1)
  if (approve) await s.approve(1)
  return s
}
const NOT_SENT = { draft: 'approved', activities: 0, events: 0, followUp: 'open', other: 'open' }
const SENT = { draft: 'sent', activities: 1, events: 1, followUp: 'done', other: 'open' }

test('reserving shows nowhere; an accepted send is recorded exactly once', async () => {
  const s = await approvedEmail()
  const r = await s.reserve()
  assert.deepEqual([r.state, r.recipients.length], ['reserved', 1])
  assert.equal((await s.reserve()).id, r.id)
  assert.deepEqual(await s.state(), NOT_SENT)
  const done = await s.finalize(r, 'accepted')
  assert.deepEqual(await s.state(), SENT)
  assert.equal((await s.finalize(r, 'accepted')).activity_id, done.activity_id)       // lost acknowledgement
  assert.equal((await s.reserve()).state, 'accepted')                                  // never 'reserved' again
  assert.deepEqual(await s.state(), SENT)
  await assert.rejects(s.finalize(r, 'failed'), /already accepted/)
})

test('stale, unapproved, suppressed and answered drafts cannot be reserved or retried', async () => {
  await assert.rejects(async () => (await approvedEmail({ approve: false })).reserve(), /not approved/)
  await assert.rejects(async () => (await approvedEmail({ to: [{ name: 'No address' }] })).reserve(), /no usable email address/)

  const revised = await approvedEmail()
  await revised.reserve()
  await revised.revise(2)
  await assert.rejects(revised.reserve(), /replaced this one/)
  await assert.rejects(revised.reserve(2, 'raka', '<r2@mail.example>'), /not approved/)

  const optedOut = await approvedEmail()
  await optedOut.reserve()
  await crm.service(`INSERT INTO crm.activities (user_id, deal_id, contact_id, kind, channel, direction, visibility, buyer_signal) VALUES ($1, $2, $3, 'other', 'marketplace', 'inbound', 'delivered', 'opt_out')`, [USERS.admin, optedOut.deal, optedOut.contact])
  await assert.rejects(optedOut.reserve(), /opted out/)

  const answered = await approvedEmail()
  await crm.service(`INSERT INTO crm.activities (user_id, deal_id, kind, channel, direction, visibility) VALUES ($1, $2, 'other', 'linkedin', 'inbound', 'delivered')`, [USERS.admin, answered.deal])
  await assert.rejects(answered.reserve(), /buyer wrote after/)

  // A second recipient counts too, and so does the owner of an address typed by hand.
  const blocked = await crm.one('service', `INSERT INTO crm.contacts (full_name, email, user_id, do_not_contact, dnc_scope) VALUES ('No', 'no@buyer.example', $1, true, 'email') RETURNING id`, [USERS.admin])
  const other = await crm.one('service', `INSERT INTO crm.contacts (full_name, email, user_id) VALUES ('Yes', 'yes@buyer.example', $1) RETURNING id`, [USERS.admin])
  for (const to of [[{ address: 'new@buyer.example' }, { contact_id: blocked.id }], [{ contact_id: other.id, address: 'NO@buyer.example' }]]) {
    await assert.rejects(async () => (await approvedEmail({ to })).reserve(), /opted out/)
  }
  for (const s of [optedOut, answered]) assert.equal((await s.state()).activities, 0)
})

test('only the author sends, one attempt at a time, and the ids must match', async () => {
  const s = await approvedEmail()
  await assert.rejects(s.reserve(1, 'clara'), /did not write this draft/)
  const r = await s.reserve()
  await assert.rejects(s.reserve(1, 'raka', '<other@mail.example>'), /still open/)
  await assert.rejects(s.finalize(r, 'accepted', { message: '<other@mail.example>' }), /another revision or message/)
  await assert.rejects(s.finalize(r, 'accepted', { revision: 2 }), /another revision or message/)
  await assert.rejects(s.finalize(r, 'accepted', { actor: 'clara' }), /only raka/)
  await assert.rejects(s.finalize(r, 'delivered'), /outcome must be/)
  assert.deepEqual(await s.state(), NOT_SENT)
})

test('a failed send leaves the work open and may be tried again as a new message', async () => {
  const s = await approvedEmail()
  const r = await s.reserve()
  await s.finalize(r, 'failed')
  assert.deepEqual(await s.state(), NOT_SENT)
  assert.equal((await s.reserve()).state, 'failed')
  const retry = await s.reserve(1, 'raka', '<second@mail.example>')
  await s.finalize(retry, 'accepted')
  assert.deepEqual(await s.state(), SENT)
})

test('an uncertain send waits for a person and is never reserved again', async () => {
  for (const [outcome, expected] of [['accepted', SENT], ['failed', NOT_SENT]]) {
    const s = await approvedEmail()
    const r = await s.finalize(await s.reserve(), 'uncertain')
    assert.deepEqual(await s.state(), NOT_SENT)
    const check = () => crm.one('service', `SELECT status, owner FROM crm.follow_ups WHERE id = $1`, [r.check_follow_up_id])
    assert.deepEqual(await check(), { status: 'open', owner: 'admin' })
    assert.equal((await s.reserve()).state, 'uncertain')
    await assert.rejects(s.reserve(1, 'raka', '<second@mail.example>'), /still open/)
    await assert.rejects(s.finalize(r, 'accepted'), /already uncertain/)
    await s.finalize(r, outcome, { person: true })
    assert.deepEqual([await s.state(), (await check()).status], [expected, 'done'])
  }
})

test('a message that left stays history after an opt-out or a newer revision', async () => {
  const s = await approvedEmail()
  const r = await s.reserve()
  await s.revise(2)
  await s.approve(2)
  await crm.service(`UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all', dnc_reason = 'asked' WHERE id = $1`, [s.contact])
  await s.finalize(r, 'accepted')
  const { draft, activities, events } = await s.state()
  assert.deepEqual([draft, activities, events], ['sent', 1, 1])
  assert.equal(await count(`crm.approvals WHERE draft_id = $1 AND status = 'approved'`, [s.id]), 0)     // no second copy
})

test('confirming by hand settles an open attempt without a second record', async () => {
  const s = await approvedEmail()
  const r = await s.finalize(await s.reserve(), 'uncertain')
  await crm.call('service', 'confirm_draft_sent', s.id, 1, 'admin', null, null, null)
  assert.deepEqual(await s.state(), SENT)
  assert.equal((await s.finalize(r, 'accepted')).state, 'accepted')
  assert.deepEqual(await s.state(), SENT)
})

test('signed-in users cannot reach the send and intake functions or write their tables', async () => {
  const s = await approvedEmail()
  for (const who of ['admin', 'member', 'anon']) {
    await assert.rejects(crm.call(who, 'reserve_draft_send', s.id, 1, 'raka', 'admin', 'x', 'y'), /permission denied/)
    await assert.rejects(crm[who](`SELECT * FROM crm.receive_website_enquiry($1, '{}')`, [USERS.admin]), /permission denied/)
    await assert.rejects(crm[who](`INSERT INTO crm.website_enquiries (submission_id, payload_hash, intent, locale) VALUES (gen_random_uuid(), 'x', 'project', 'en')`), /permission denied/)
  }
  await assert.rejects(crm.anon(`SELECT * FROM crm.website_enquiries`), /permission denied/)
})

// ── Vocabulary and scopes ───────────────────────────────────────────────────

test('service labels and older names become keys; anything else is left for review', () => {
  assert.deepEqual(serviceKeys(['Data & Systems Integration', 'applied ai & automation', 'software_engineering', 'data_integration', ' Blockchain ', '']),
    { keys: ['data_integration', 'applied_ai', 'enterprise_systems'], review: ['Blockchain'] })
  assert.deepEqual(serviceKeys(null), { keys: [], review: [] })
  assert.deepEqual(INTAKE_SERVICES, Object.keys(SERVICES))
})

test('Daniel, Victoria and the Lark gateway reach only their own endpoints', () => {
  const at = path => `https://crm.example/api/v1${path}`
  const id = uuid(1)
  const all = [['GET', '/leads/'], ['GET', `/leads/${id}/`], ['POST', '/leads/'], ['GET', '/reports/'], ['GET', '/reports/funnel/'], ['GET', '/contacts/search/'],
    ['POST', '/drafts/'], ['POST', `/drafts/${id}/sent/`], ['PATCH', `/deals/${id}/`], ['GET', '/approvals/'], ['POST', `/leads/${id}/convert/`], ['GET', '/prospecting/profiles/']]
  for (const [m, p] of all) {
    for (const who of ['daniel', 'victoria']) assert.equal(agentMayCall(who, m, at(p)), false, `${who} ${m} ${p}`)
    assert.equal(larkMayCall(m, at(p)), false, p)
  }
  assert.ok(agentMayCall('daniel', 'GET', at(`/deals/${id}/context/`)) && agentMayCall('daniel', 'POST', at('/activities/')))
  assert.ok(agentMayCall('victoria', 'GET', at('/agent-tools/usage/?from=2026-12-01')) && !agentMayCall('victoria', 'GET', at(`/deals/${id}/context`)))
  assert.ok(agentMayCall('raka', 'POST', at('/leads/')))
  assert.ok(larkMayCall('POST', at(`/approvals/${id}/decision/`)))
})

test('the capability is advertised by the database and matches the published fixture', async () => {
  const { cases } = JSON.parse(readFileSync(new URL('../docs/contract-fixtures.json', import.meta.url), 'utf8'))
  const advertised = cases.find(c => c.id === 'capabilities').response.body.data
  const { capabilities } = await crm.one('service', `SELECT crm.capabilities() AS capabilities`)
  for (const [k, v] of Object.entries(advertised)) assert.equal(capabilities[k], v, k)
  // Every published intake body passes or fails validation the way the fixture says.
  for (const c of cases.filter(x => x.request.path === '/intake/website/' && x.request.auth === 'website')) {
    assert.equal(validateIntake(c.request.body).ok, c.response.status !== 422, c.id)
  }
})
