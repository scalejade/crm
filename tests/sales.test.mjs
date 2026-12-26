import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm, USERS } from './db.mjs'

let crm
before(async () => { crm = await openCrm() })

const activity = (fields) => {
  const row = { user_id: USERS.admin, kind: 'other', direction: 'inbound', visibility: 'delivered', ...fields }
  const keys = Object.keys(row)
  return crm.one('service', `INSERT INTO crm.activities (${keys.join(', ')}) VALUES (${keys.map((_, i) => `$${i + 1}`).join(', ')}) RETURNING *`, Object.values(row))
}
const contact = (name) => crm.one('service',
  `INSERT INTO crm.contacts (full_name, email, user_id) VALUES ($1, $2, $3) RETURNING *`, [name, `${name.toLowerCase()}@buyer.example`, USERS.admin])
const draft = async (deal, channel, recipients) => {
  const d = await crm.one('service', `INSERT INTO crm.sales_drafts (user_id, deal_id, owner, purpose) VALUES ($1, $2, 'adrian', 'x') RETURNING *`, [USERS.admin, deal])
  await revise(d.id, 1, channel, recipients)
  return d.id
}
const revise = (id, revision, channel, recipients) => crm.service(
  `INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, body, created_by) VALUES ($1, $2, $3, $4, 'Hello', 'adrian')`,
  [id, revision, channel, JSON.stringify(recipients)])
const approve = async (target, id, revision) => {
  const a = await crm.one('service', `INSERT INTO crm.approvals (user_id, ${target}, revision, requested_by) VALUES ($1, $2, $3, 'adrian') RETURNING id`, [USERS.admin, id, revision])
  await crm.service(`UPDATE crm.approvals SET status = 'approved', decided_by = 'admin', decided_at = now(), decided_via = 'crm' WHERE id = $1`, [a.id])
  return a.id
}

test('two projects at one institution stay distinct after re-import and repeated conversion', async () => {
  const lead = project => ({ title: project, project, source_type: 'procurement', source_name: 'tender', source_external_id: project,
    company: { name: 'Example Institution', domain: 'institution.example' }, buyer_type: 'institution', market_country: 'id' })
  const a = await crm.capture(lead('Monitoring')), b = await crm.capture(lead('Reporting'))
  assert.notEqual(a.lead_id, b.lead_id)
  const again = await crm.capture(lead('Monitoring'))
  assert.deepEqual([again.lead_id, again.created], [a.lead_id, false])

  const first = await crm.convert(a.lead_id), retry = await crm.convert(a.lead_id), second = await crm.convert(b.lead_id)
  assert.equal(first.id, retry.id)
  assert.notEqual(first.id, second.id)
  assert.deepEqual([first.buyer_type, first.market_country, first.acquisition_channel, first.company_id], ['institution', 'ID', 'procurement', second.company_id])

  // The combined estimate for both, split unknown, is shown once and is in no total.
  await crm.call('admin', 'save_scenario', { year: 2027, name: 'Combined', amount: 600, currency: 'IDR', deal_ids: [first.id, second.id] })
  const s = await crm.call('admin', 'finance_summary', 2027)
  assert.equal(s.scenarios.length, 1)
  assert.equal(s.scenarios[0].amount, 600)
  assert.ok(s.scenarios[0].deals.every(d => !d.priced))
  assert.equal(s.signed_orders.total, 0)
  await assert.rejects(crm.call('admin', 'save_scenario', { year: 2027, name: 'Again', amount: 600, currency: 'IDR', deal_ids: [first.id] }), /already in another scenario/)
})

test('an unpriced referral in Discovery invents no amount, currency, reply or confirmed scope', async () => {
  const { lead_id } = await crm.capture({ title: 'Referral', source_type: 'referral', source_name: 'friend' })
  const deal = await crm.convert(lead_id)
  assert.deepEqual([deal.stage, deal.value, deal.currency, deal.value_status, deal.scope_confirmed_activity_id], ['Discovery', null, null, 'unknown', null])
  const r = await crm.call('admin', 'sales_report')
  const row = r.open_pipeline.records.find(x => x.id === deal.id)
  assert.deepEqual([row.value, row.currency, row.value_status], [null, null, 'unknown'])
  assert.ok(r.open_pipeline.unpriced_count >= 1)
  assert.ok(!r.buyer_confirmed.records.some(x => x.id === deal.id))
  const f = await crm.call('admin', 'sales_funnel', null, null, 'acquisition_channel')
  assert.ok(!f.groups.find(g => g.key === 'referral'), 'no approach and no reply: not in the funnel')
})

test('value rules: older clients keep working and priced work needs a currency', async () => {
  const legacy = await crm.deal({ value: 5000, currency: 'SGD' })
  assert.equal(legacy.value_status, 'internal_estimate')
  const zero = await crm.deal({ value: 0, currency: 'USD' })
  assert.deepEqual([zero.value, zero.value_status], [null, 'unknown'])
  await assert.rejects(crm.deal({ value: 10 }), /explicit currency/)
  await assert.rejects(crm.deal({ value_status: 'quoted', currency: 'SGD' }), /needs an amount/)

  const patched = await crm.call('service', 'change_deal', zero.id, zero.version, 'adrian', null, null, null, { value: 700, currency: 'sgd' })
  assert.deepEqual([Number(patched.value), patched.currency, patched.value_status], [700, 'SGD', 'internal_estimate'])
  const quoted = await crm.call('service', 'change_deal', zero.id, patched.version, 'adrian', null, null, null, { value: 800, value_status: 'quoted' })
  assert.equal(quoted.value_status, 'quoted')
  await assert.rejects(crm.call('service', 'change_deal', zero.id, 1, 'adrian', null, null, null, { value: 1 }), /version conflict/)
  await assert.rejects(crm.call('service', 'change_deal', zero.id, quoted.version, 'adrian', null, null, null, { user_id: USERS.member }), /cannot be changed here/)
})

test('manual, API and conversion writes store the same classification', async () => {
  const c = { buyer_type: 'agency_integrator', market_country: 'SG', market_time_zone: 'Asia/Singapore', service: 'data_integration',
    engagement_type: 'subcontracted', acquisition_channel: 'linkedin' }
  const keys = Object.keys(c)
  const manual = await crm.deal(c)
  const { lead_id } = await crm.capture({ title: 'API', ...c, commercial_brief: { work_package: 'One API', sponsor: null }, secondary_capabilities: ['Testing', ''] })
  const converted = await crm.convert(lead_id, { commercial_brief: { payment_terms: '30 days' } })
  const blank = await crm.deal()
  const patched = await crm.call('service', 'change_deal', blank.id, blank.version, 'adrian', null, null, null, c)
  for (const d of [manual, converted, patched]) assert.deepEqual(keys.map(k => d[k]), Object.values(c))
  assert.deepEqual(converted.commercial_brief, { work_package: 'One API', payment_terms: '30 days' })
  assert.deepEqual(converted.secondary_capabilities, ['Testing'])

  const unknown = await crm.deal({ buyer_type: 'unknown', market_country: '' })
  assert.deepEqual([unknown.buyer_type, unknown.market_country], [null, null])
  for (const bad of [{ buyer_type: 'cto' }, { market_country: 'Singapore' }, { market_time_zone: 'Mars/Base' }, { commercial_brief: '{"budget":"1"}' }]) {
    await assert.rejects(crm.deal(bad))
  }
})

test('a LinkedIn reply after conversion keeps its channel, pauses outreach everywhere and reaches Adrian', async () => {
  const buyer = await contact('Lina')
  const { lead_id } = await crm.capture({ title: 'LI', source_type: 'community', source_name: 'forum', contact_id: buyer.id })
  const deal = await crm.convert(lead_id, { stage: 'Qualified' })
  await crm.service(`INSERT INTO crm.follow_ups (user_id, deal_id, action, kind, owner, due_at) VALUES ($1, $2, 'Email', 'outreach', 'raka', now() + interval '1 day')`, [USERS.admin, deal.id])

  const neutral = await activity({ lead_id, channel: 'linkedin' })       // logged against the old lead
  assert.deepEqual([neutral.deal_id, neutral.channel, neutral.kind], [deal.id, 'linkedin', 'other'])
  assert.equal((await crm.one('service', `SELECT status FROM crm.follow_ups WHERE deal_id = $1`, [deal.id])).status, 'paused')
  const event = await crm.one('service', `SELECT data FROM crm.outbox_events WHERE type = 'buyer.replied' AND deal_id = $1`, [deal.id])
  assert.equal(event.data.channel, 'linkedin')

  await activity({ lead_id, channel: 'linkedin', buyer_signal: 'positive' })
  const after = await crm.one('service', `SELECT * FROM crm.deals WHERE id = $1`, [deal.id])
  assert.deepEqual([after.owner, after.stage, after.acquisition_channel, after.source], ['adrian', 'Discovery', 'community', 'forum'])
})

test('a marketplace opt-out blocks later sends, with or without a linked contact', async () => {
  const buyer = await contact('Omar')
  await crm.service(`UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'email' WHERE id = $1`, [buyer.id])
  const deal = await crm.deal({ contact_id: buyer.id })
  const id = await draft(deal.id, 'marketplace', [{ address: 'omar-handle' }])
  await approve('draft_id', id, 1)
  await activity({ deal_id: deal.id, channel: 'marketplace', buyer_signal: 'opt_out' })   // no contact_id
  assert.equal((await crm.one('service', `SELECT dnc_scope FROM crm.contacts WHERE id = $1`, [buyer.id])).dnc_scope, 'all')
  await assert.rejects(crm.call('service', 'confirm_draft_sent', id, 1, 'admin', null, null, null), /opted out/)
})

test('a confirmed LinkedIn send is logged with its channel, once', async () => {
  const deal = await crm.deal()
  const id = await draft(deal.id, 'linkedin', [{ address: 'someone' }])
  await approve('draft_id', id, 1)
  await crm.call('service', 'confirm_draft_sent', id, 1, 'admin', null, null, null)
  await crm.call('service', 'confirm_draft_sent', id, 1, 'admin', null, null, null)
  const rows = await crm.service(`SELECT kind, channel, direction FROM crm.activities WHERE deal_id = $1`, [deal.id])
  assert.deepEqual(rows, [{ kind: 'other', channel: 'linkedin', direction: 'outbound' }])
})

test('buyer confirmation needs a message or meeting on this deal', async () => {
  const deal = await crm.deal(), other = await crm.deal()
  const set = (id) => crm.admin(`UPDATE crm.deals SET scope_confirmed_activity_id = $2 WHERE id = $1`, [deal.id, id])
  const mine = await activity({ deal_id: deal.id, kind: 'email' })
  await assert.rejects(set((await activity({ deal_id: other.id, kind: 'email' })).id), /buyer confirmation/)
  await assert.rejects(set((await activity({ deal_id: deal.id, kind: 'email', direction: 'outbound' })).id), /buyer confirmation/)
  await set(mine.id)
  assert.ok((await crm.call('admin', 'sales_report')).buyer_confirmed.records.some(r => r.id === deal.id))
  await crm.service(`DELETE FROM crm.activities WHERE id = $1`, [mine.id])
  assert.ok(!(await crm.call('admin', 'sales_report')).buyer_confirmed.records.some(r => r.id === deal.id))
  await crm.admin(`DELETE FROM crm.deals WHERE id = $1`, [other.id])      // deletion still works
})

test('a proposal revised twice is one opportunity; an old approval cannot authorise a new revision', async () => {
  const deal = await crm.deal({ acquisition_channel: 'procurement' })
  const propose = revision => crm.one('service',
    `INSERT INTO crm.proposals (user_id, deal_id, revision, currency, amount, scope, created_by) VALUES ($1, $2, $3, 'SGD', 100, 'x', 'adrian') RETURNING id`, [USERS.admin, deal.id, revision])
  for (const n of [1, 2]) {
    const p = await propose(n)
    await approve('proposal_id', p.id, n)
    await crm.call('service', 'confirm_proposal_sent', p.id, 'admin', null)
  }
  const third = await propose(3)
  await assert.rejects(crm.call('service', 'confirm_proposal_sent', third.id, 'admin', null), /approved proposal/)
  const f = await crm.call('admin', 'sales_funnel', null, null, 'acquisition_channel')
  const g = f.groups.find(x => x.key === 'procurement').approached
  assert.deepEqual([g.opportunities.count, g.proposals.count], [1, 1])

  const id = await draft(deal.id, 'email', [{ address: 'a@buyer.example' }])
  await approve('draft_id', id, 1)
  await revise(id, 2, 'email', [{ address: 'a@buyer.example' }])
  await assert.rejects(crm.call('service', 'confirm_draft_sent', id, 2, 'admin', null, null, null), /approved current revision/)
  await assert.rejects(crm.call('service', 'confirm_draft_sent', id, 1, 'admin', null, null, null), /approved current revision/)
})

test('only a human approver can mark Won, and nobody can borrow the admin key', async () => {
  const deal = await crm.deal({ stage: 'Negotiation' })
  const won = (who, actor) => crm.call(who, 'change_deal', deal.id, deal.version, actor, null, null, null, { stage: 'Won' })
  await assert.rejects(won('service', 'adrian'), /only the admin/)
  await assert.rejects(won('member', 'admin'), /cannot act as admin/)
  await assert.rejects(crm.member(`UPDATE crm.deals SET stage = 'Won' WHERE id = $1`, [deal.id]), /only the admin/)
  // The API acts as admin through the service role; the dashboard updates the row directly.
  assert.equal((await won('service', 'admin')).stage, 'Won')
  const second = await crm.deal({ stage: 'Negotiation' })
  assert.equal((await crm.one('admin', `UPDATE crm.deals SET stage = 'Won' WHERE id = $1 RETURNING stage`, [second.id])).stage, 'Won')
})

test('funnel: cohort by first approach, inbound separate, tests and drafts excluded', async () => {
  const day = d => `2026-02-${String(d).padStart(2, '0')}T03:00:00Z`
  const opp = (title, extra = {}) => crm.deal({ title, owner: 'raka', service: 'applied_ai', stage: 'New', ...extra })
  const out = (id, d) => activity({ deal_id: id, kind: 'email', direction: 'outbound', occurred_at: day(d) })
  const [replied, silent, draftOnly, later, inbound] = await Promise.all(['replied', 'silent', 'draft', 'later', 'inbound'].map(t => opp(t)))
  await out(replied.id, 2); await out(replied.id, 3)                       // a retry is still one opportunity
  await activity({ deal_id: replied.id, kind: 'email', buyer_signal: 'positive', occurred_at: day(20) })
  await activity({ deal_id: replied.id, kind: 'meeting', direction: 'internal', visibility: 'internal', occurred_at: day(21) })
  await out(silent.id, 4)
  await activity({ deal_id: draftOnly.id, kind: 'email', direction: 'outbound', visibility: 'draft', occurred_at: day(4) })
  await out(later.id, 25)
  await activity({ deal_id: inbound.id, kind: 'email', occurred_at: day(5) }); await out(inbound.id, 6)
  const { lead_id } = await crm.capture({ title: 'simulated', service: 'applied_ai', source_type: 'discovery' }, [{ kind: 'directory' }])
  await crm.service(`UPDATE crm.lead_evidence SET simulated = true WHERE lead_id = $1`, [lead_id])
  await activity({ lead_id, kind: 'email', direction: 'outbound', occurred_at: day(4) })

  const funnel = async cutoff => (await crm.call('member', 'sales_funnel', day(1), day(10), 'service', cutoff)).groups.find(g => g.key === 'applied_ai')
  const counts = g => ['opportunities', 'replied', 'positive', 'meetings', 'wins'].map(k => g[k].count)
  assert.deepEqual(counts((await funnel(null)).approached), [2, 1, 1, 1, 0])
  assert.deepEqual(counts((await funnel(day(15))).approached), [2, 0, 0, 0, 0])
  assert.equal((await funnel(null)).inbound.opportunities.count, 1)
  await assert.rejects(crm.call('member', 'sales_funnel', null, null, 'title'), /cannot group by/)
})

test('funnel: outreach to a lead counts before and after it becomes a deal, once', async () => {
  const week = ['2026-03-02T00:00:00+07:00', '2026-03-08T23:59:59.999+07:00']
  const { lead_id } = await crm.capture({ title: 'Still a lead', source_type: 'event', source_name: 'meetup' })
  await activity({ lead_id, kind: 'email', direction: 'outbound', occurred_at: '2026-03-03T03:00:00Z' })
  await activity({ lead_id, kind: 'email', buyer_signal: 'neutral', occurred_at: '2026-03-04T03:00:00Z' })
  const read = async () => {
    const f = await crm.call('service', 'sales_funnel', ...week, 'acquisition_channel', week[1])
    const g = f.groups.find(x => x.key === 'event')
    return [g.approached.opportunities.count, g.approached.replied.count, g.approached.positive.count, g.inbound]
  }
  assert.deepEqual(await read(), [1, 1, 0, null])
  await crm.convert(lead_id)
  assert.deepEqual(await read(), [1, 1, 0, null])
})
