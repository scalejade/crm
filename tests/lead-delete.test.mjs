// Deleting a lead: when it is refused, and what the database takes with it. The API uses the same statement.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { deleteBlocker, erasedWith, refusedForMoney } from '../lib/lead-delete.ts'
import { openCrm, USERS } from './db.mjs'

const NOW = Date.parse('2027-01-04T03:00:00Z')
const facts = (lead = {}, more = {}) => ({ lead: { deal_id: null, sales_drafts: [], ...lead }, deals: [], threads: [], ...more })
const draft = (status, approved_at, ...states) => ({
  status, approvals: approved_at ? [{ status: 'approved', decided_at: approved_at }] : [], draft_send_attempts: states.map(state => ({ state })),
})
const blocked = (f, words) => assert.match(deleteBlocker(f, NOW) ?? 'allowed', words)

test('a lead with a deal, live or unanswered cold outreach, or an email on its way stays', () => {
  assert.equal(deleteBlocker(facts(), NOW), null)
  blocked(facts({ deal_id: 'd1' }), /became a deal/)
  blocked(facts({}, { deals: [{ id: 'd1' }] }), /became a deal/)
  for (const status of ['proposed', 'active', 'paused']) blocked(facts({}, { threads: [{ status: 'stopped' }, { status }] }), /Stop that first/)
  blocked(facts({}, { threads: [{ status: 'archived' }] }), /has to stay/)
  assert.equal(deleteBlocker(facts({}, { threads: [{ status: 'stopped' }] }), NOW), null)
  for (const state of ['reserved', 'uncertain']) blocked(facts({ sales_drafts: [draft('approved', '2027-01-01T00:00:00Z', 'failed', state)] }), /being sent/)
  blocked(facts({ sales_drafts: [draft('approved', '2027-01-04T02:50:00Z')] }), /15 minutes/)
  assert.equal(deleteBlocker(facts({ sales_drafts: [draft('approved', '2027-01-04T02:45:00Z')] }), NOW), null)
  assert.equal(deleteBlocker(facts({ sales_drafts: [draft('sent', '2027-01-04T02:59:00Z', 'accepted'), draft('pending_approval')] }), NOW), null)
})

test('the dialog counts what goes with the lead', () => {
  const f = facts({ lead_evidence: [{ count: 2 }], activities: [{ count: 6 }], follow_ups: [{ count: 0 }], sales_drafts: [draft('sent'), draft('draft')] })
  assert.deepEqual(erasedWith(f), { evidence: 2, activities: 6, follow_ups: 0, drafts: 2, sent: 1 })
})

const MONEY = [
  ['cost_entries', 'kind, amount, currency, incurred_on, description, created_by', `'acquisition', 10, 'USD', '2027-01-04', 'Ticket', 'admin'`],
  ['time_entries', 'founder_id, kind, hours, worked_on, created_by', `(SELECT id FROM crm.founders LIMIT 1), 'sales', 1, '2027-01-04', 'admin'`],
]
let crm
before(async () => { crm = await openCrm() })
const remove = id => crm.service(`DELETE FROM crm.leads WHERE id = $1 AND deal_id IS NULL RETURNING id`, [id])
const count = async (from, id) => Number((await crm.one('service', `SELECT count(*) AS n FROM crm.${from}`, [id])).n)

test('a sent email goes with its lead; the company and the opted-out contact stay', async () => {
  const { lead_id: id } = await crm.capture({ title: 'Test', source_external_id: 'del-1', company: { name: 'Test Co', domain: 'test-co.example' },
    contact: { name: 'Tia Test', email: 'tia@test-co.example' } }, [{ kind: 'vendor_request', strength: 'strong', excerpt: 'x' }])
  const { contact_id, company_id } = await crm.one('service', `SELECT contact_id, company_id FROM crm.leads WHERE id = $1`, [id])
  const d = await crm.one('service', `INSERT INTO crm.sales_drafts (user_id, lead_id, owner) VALUES ($1, $2, 'raka') RETURNING id`, [USERS.admin, id])
  await crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, body, created_by) VALUES ($1, 1, 'email', '[{"address":"tia@test-co.example"}]', 'Hi', 'raka')`, [d.id])
  const a = await crm.one('service', `INSERT INTO crm.activities (user_id, lead_id, contact_id, kind, direction, actor, body) VALUES ($1, $2, $3, 'email', 'outbound', 'raka', 'x') RETURNING id`, [USERS.admin, id, contact_id])
  await crm.service(`INSERT INTO crm.follow_ups (user_id, lead_id, draft_id, owner, action, due_at) VALUES ($1, $2, $3, 'raka', 'x', now())`, [USERS.admin, id, d.id])
  await crm.service(`INSERT INTO crm.draft_send_attempts (draft_id, revision, provider_account, provider_message_id, recipients, state, actor, activity_id) VALUES ($1, 1, 'a', 'b', '{x}', 'accepted', 'raka', $2)`, [d.id, a.id])
  await crm.service(`UPDATE crm.contacts SET do_not_contact = true WHERE id = $1`, [contact_id])

  assert.equal((await remove(id)).length, 1)
  for (const t of ['lead_evidence', 'activities', 'follow_ups', 'sales_drafts']) assert.equal(await count(`${t} WHERE lead_id = $1`, id), 0, t)
  assert.equal(await count('draft_send_attempts WHERE draft_id = $1', d.id), 0)
  assert.equal(await count('companies WHERE id = $1', company_id), 1)
  assert.equal(await count('contacts WHERE id = $1 AND do_not_contact', contact_id), 1)
})

test('a lead with a deal, costs or hours is not deleted by the statement either', async () => {
  const { lead_id: sold } = await crm.capture({ title: 'Sold', source_external_id: 'del-2' })
  await crm.service(`UPDATE crm.leads SET decision = 'pursue', decision_reason = 'fits', status = 'qualified' WHERE id = $1`, [sold])
  await crm.convert(sold)
  assert.equal((await remove(sold)).length, 0)

  await crm.pg.query(`INSERT INTO crm.founders (name) VALUES ('Example Founder')`)
  for (const [table, columns, values] of MONEY) {
    const { lead_id: id } = await crm.capture({ title: table, source_external_id: table })
    await crm.pg.query(`INSERT INTO crm.${table} (lead_id, ${columns}) VALUES ($1, ${values})`, [id])
    await assert.rejects(remove(id), refusedForMoney, table)
    assert.equal(await count('leads WHERE id = $1', id), 1)
  }
})
