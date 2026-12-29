// The release of upgrades 004, 005 and 006 on a database that is already in use: nothing existing changes, buyers
// still get answers, and no cold email leaves, whatever was approved before. Every record is fictional.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm, sqlFile } from './db.mjs'

const setup = sqlFile('setup.sql')
const older = setup.slice(0, setup.lastIndexOf('\n', setup.indexOf('-- PART 7 · Commercial CRM')))
const NOW = '2027-01-05T02:00:00Z' // Tuesday 10:00 in Singapore
const SIGNAL = { signal: 'Opened a second warehouse', signal_url: 'https://buyer.example/news' }
const refused = (promise, pattern) => assert.rejects(promise, e => { assert.match(e.message, pattern); return true })
let crm, buyer, stranger, unmarked, first, second

const call = (fn, ...args) => crm.call('service', fn, ...args)
const check = async () => (await crm.pg.query(sqlFile('checks/release-004-006.sql'))).rows
const kept = rows => rows.filter(r => r.what === 'keep')
const mid = id => `<draft-${id}-r1@mail.example>`
const reserve = (d, actor) => call('reserve_draft_send', d.id, 1, actor, 'admin', `${actor}@own.example`, mid(d.id))

/** A lead with a draft that was approved before the upgrade. */
async function approved(n, { owner = 'raka', cold = false, wrote = false } = {}) {
  const email = `person${n}@buyer${n}.example`
  const { lead_id } = await crm.capture({ title: `Lead ${n}`, source_type: wrote ? 'inbound' : 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`,
    company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country: 'SG' }, contact: { name: `Person ${n}`, email }, market_country: 'SG', market_time_zone: 'Asia/Singapore' })
  const lead = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  if (wrote) await crm.service(`INSERT INTO crm.activities (user_id, lead_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, actor, provider, provider_account, provider_message_id)
    VALUES ($1, $2, $3, 'email', 'email', 'inbound', 'delivered', 'neutral', '2027-01-04T02:00:00Z', 'adrian', 'mailbox', 'adrian@own.example', $4)`, [lead.user_id, lead.id, lead.contact_id, `<hello${n}@buyer.example>`])
  const thread = cold ? await call('propose_cold_outreach', { lead_id, segment: 'startup_sme', ...SIGNAL }, 'raka') : null
  if (thread) await call('cold_action', thread.id, 'confirm', {}, 'admin', null)
  const d = await crm.one('service', 'INSERT INTO crm.sales_drafts (user_id, lead_id, owner, cold_thread_id) VALUES ($1, $2, $3, $4) RETURNING *', [lead.user_id, lead.id, owner, thread?.id ?? null])
  await crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, cold_rationale) VALUES ($1, 1, 'email', $2, 'Second warehouse', $3, $4, $5)`,
    [d.id, JSON.stringify([{ address: email }]), 'Hello. Reply "no" and I will not write again.', owner, cold ? JSON.stringify({ ...SIGNAL, whats_new: 'First email', why_now: 'It is new' }) : null])
  const a = await crm.one('service', `INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) VALUES ($1, $2, 1, $3) RETURNING *`, [lead.user_id, d.id, owner])
  await crm.service(`UPDATE crm.approvals SET status = 'approved', decided_by = 'admin', decided_via = 'lark', decided_at = $2 WHERE id = $1`, [a.id, NOW])
  return d
}

before(async () => {
  // Exactly what production runs before the release: 001 to 003 on the older schema.
  crm = await openCrm([older, 'upgrades/001-commercial-crm.sql', 'upgrades/002-integration.sql', 'upgrades/003-cold-follow-ups.sql'])
  await clock()
  await crm.pg.exec(`UPDATE crm.team_members SET lark_user_id = 'ou_admin', can_approve = true WHERE key = 'admin';
    INSERT INTO crm.team_members (key, display_name, title, kind, runtime) VALUES ('daniel', 'Daniel', 'Delivery', 'agent', 'codex'), ('victoria', 'Victoria', 'Operations', 'agent', 'codex') ON CONFLICT DO NOTHING`)
  await call('save_cold_calendar', { country: 'SG', covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: [{ day: '2027-02-08', name: 'Fictional holiday' }] }, 'admin')
  await call('save_cold_settings', { enabled: true }, 'admin')
  buyer = await approved(1, { owner: 'adrian', wrote: true })
  stranger = await approved(2, { cold: true })
  unmarked = await approved(3)
  await crm.deal({ title: 'Priced', value: 5000, currency: 'SGD' })
  first = await check()
  await crm.pg.exec(sqlFile('upgrades/004-outreach-readiness.sql'))
  await crm.pg.exec(sqlFile('upgrades/005-split-transport.sql'))
  await crm.pg.exec(sqlFile('upgrades/006-sales-permissions.sql'))
  second = await check()
  await clock()
})
const clock = () => crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${NOW}'::timestamptz $f$`)

test('the upgrade changes no existing record, and the check would notice it', async () => {
  assert.equal(kept(first).length, 12)
  assert.deepEqual(kept(second), kept(first))
  assert.ok(kept(first).filter(r => /^(leads|contacts|deals|drafts|approvals|cold threads)$/.test(r.name)).every(r => !r.value.startsWith('0 ')))
  await crm.pg.exec('BEGIN')
  await crm.pg.exec(`UPDATE crm.deals SET notes = 'changed'`)
  const changed = kept(await check()).filter((r, i) => r.value !== kept(second)[i].value).map(r => r.name)
  await crm.pg.exec('ROLLBACK')
  assert.deepEqual(changed, ['deals'])
})

test('the check names what has to be settled first', async () => {
  const value = (rows, name) => rows.find(r => r.name.startsWith(name)).value
  assert.equal(value(first, 'emails to check'), '0')
  assert.equal(value(first, 'agents missing'), 'ok')
  assert.equal(value(first, 'a person can approve'), 'ok')
  assert.equal(value(first, 'cold emails approved'), '1')
  assert.equal(value(first, 'cold email follow-ups'), 'switched on')
  assert.ok(!value(first, 'what this database').includes('outreach_gate'))
  await crm.pg.exec('BEGIN')
  await crm.pg.exec(`UPDATE crm.team_members SET active = false WHERE key = 'adrian'; UPDATE crm.team_members SET lark_user_id = NULL`)
  const broken = await check()
  await crm.pg.exec('ROLLBACK')
  assert.equal(value(broken, 'agents missing'), 'adrian')
  assert.match(value(broken, 'a person can approve'), /nobody/)
})

test('after the upgrade every point is in order, and it says so when one is not', async () => {
  const after = async () => (await crm.pg.query(sqlFile('checks/after-006.sql'))).rows
  assert.deepEqual((await after()).filter(r => r.result !== 'ok'), [])
  assert.equal((await after()).length, 11)
  await crm.pg.exec('BEGIN')
  await crm.pg.exec(`UPDATE crm.outreach_control SET draft_preparation = true`)
  assert.deepEqual((await after()).filter(r => r.result !== 'ok').map(r => r.name), ['first drafts are not prepared by themselves'])
  await crm.pg.exec('ROLLBACK')
  // An approved email of an agent that doesn't own the conversation is named, not lost.
  await crm.pg.exec('BEGIN')
  await crm.pg.exec(`ALTER TABLE crm.leads DISABLE TRIGGER USER; UPDATE crm.leads SET owner = 'nadia' WHERE id = (SELECT lead_id FROM crm.sales_drafts WHERE id = '${buyer.id}')`)
  const [held] = (await after()).filter(r => r.result !== 'ok')
  await crm.pg.exec('ROLLBACK')
  assert.match(held.result, /^look: .*\(adrian\): this conversation belongs to nadia/)
})

test('an answer to a buyer approved before the upgrade still goes out', async () => {
  const a = await reserve(buyer, 'adrian')
  assert.equal(a.state, 'reserved')
  assert.equal((await call('finalize_draft_send', a.id, a.draft_id, 1, a.provider_message_id, 'adrian', 'accepted', NOW, null, false)).state, 'accepted')
})

test('a cold email approved before the upgrade does not, also when nobody marked it as cold', async () => {
  await refused(reserve(stranger, 'raka'), /route/)
  await refused(reserve(unmarked, 'raka'), /first approach/)
  assert.equal((await crm.pg.query(`SELECT count(*)::INT AS n FROM crm.draft_send_attempts WHERE draft_id <> '${buyer.id}'`)).rows[0].n, 0)
})

test('running all files again changes nothing', async () => {
  const before = await check()
  await crm.pg.exec(sqlFile('upgrades/004-outreach-readiness.sql'))
  await crm.pg.exec(sqlFile('upgrades/005-split-transport.sql'))
  await crm.pg.exec(sqlFile('upgrades/006-sales-permissions.sql'))
  assert.deepEqual(await check(), before)
})
