// Split transport (setup.sql, Part 11): one provider sends, the shared mailbox receives, and signed delivery reports
// come back. Every person, company, address and event is fictional.
import { test, before, beforeEach } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm } from './db.mjs'

let crm
let seq = 0
let clock
const FROM = 'raka@team.example'
const SIGNED = 'Raka Example\nAI assistant, ScaleJade'
const at = iso => crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${clock = iso}'::timestamptz $f$`)
const call = (fn, ...args) => crm.call('service', fn, ...args)
const refused = (promise, pattern, code) => assert.rejects(promise, e => { assert.match(e.message, pattern); if (code) assert.equal(e.code, code); return true })
const words = v => String(v).replace(/\d/g, n => 'abcdefghij'[n])
const text = email => `Your second warehouse, ${words(email)}. Reply "no" and I will not write again.\n\n${SIGNED}`
const SIGNAL = { signal: 'Opened a second warehouse', signal_url: 'https://buyer.example/news' }

async function person({ email } = {}) {
  const n = ++seq
  email ??= `person${n}@buyer${n}.example`
  const { lead_id } = await crm.capture({ title: `Split ${n}`, source_type: 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`, company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country: 'SG' },
    contact: { name: `Person ${n}`, email }, market_country: 'SG', market_time_zone: 'Asia/Singapore', acquisition_channel: 'outbound' })
  const lead = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  await call('record_outreach_contact', { contact_id: lead.contact_id, source_url: `https://buyer${n}.example/team` }, 'raka')
  return { n, lead, email }
}
async function draft(p, body = text(p.email)) {
  const t = await call('propose_cold_outreach', { lead_id: p.lead.id, segment: 'startup_sme', ...SIGNAL }, 'raka')
  const d = await crm.one('service', 'INSERT INTO crm.sales_drafts (user_id, lead_id, owner, cold_thread_id) VALUES ($1, $2, $3, $4) RETURNING *', [p.lead.user_id, p.lead.id, 'raka', t.id])
  await crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, cold_rationale) VALUES ($1, 1, 'email', $2, 'second warehouse', $3, 'raka', $4)`,
    [d.id, JSON.stringify([{ address: p.email }]), body, JSON.stringify({ ...SIGNAL, whats_new: 'First email', why_now: 'It is new' })])
  return d
}
const request = id => crm.one('service', `INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) SELECT user_id, id, 1, owner FROM crm.sales_drafts WHERE id = $1 RETURNING *`, [id])
const decide = a => call('decide_draft', a.id, 1, 'approved', 'admin', 'crm', null, {})
const mid = id => `<draft-${id}-r1@team.example>`
const reserve = async (id, extra = {}, account = FROM) => call('reserve_split_send', id, 1, 'raka', 'admin', account, mid(id), extra === null ? null : await crm.transport(extra))
const finalize = (a, outcome, detail = null) => call('finalize_draft_send', a.id, a.draft_id, 1, a.provider_message_id, 'raka', outcome, clock, detail, false)
async function approved(extra) { const p = await person(extra); const d = await draft(p); await decide(await request(d.id)); return { p, d, thread: d.cold_thread_id } }
async function sent(extra) { const x = await approved(extra); await finalize(await reserve(x.d.id), 'accepted'); return x }
const thread = id => crm.one('service', 'SELECT * FROM crm.cold_threads WHERE id = $1', [id])
const contact = p => crm.one('service', 'SELECT * FROM crm.contacts WHERE id = $1', [p.lead.contact_id])
const attempt = d => crm.one('service', 'SELECT * FROM crm.draft_send_attempts WHERE draft_id = $1', [d.id])
const event = (type, x, extra = {}) => call('receive_provider_event', 'bulko', { event_id: extra.event_id ?? `evt_${++seq}`, type, source: 'smtp', message_id: x ? mid(x.d.id) : null, address: x?.p.email, occurred_at: clock, ...extra })
const mail = (kind, extra) => call('record_cold_mail', { kind, provider_message_id: `<in-${++seq}@buyer.example>`, ...extra }, 'nadia')
const route = extra => call('save_outreach_route', { key: 'outreach', ...extra }, 'admin')

before(async () => {
  crm = await openCrm()
  await at('2027-01-05T02:00:00Z')
  await call('save_cold_calendar', { country: 'SG', covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: [{ day: '2027-02-08', name: 'Fictional holiday' }] }, 'admin')
  await call('save_cold_settings', { enabled: true }, 'admin')
})
beforeEach(async () => { await at('2027-01-05T02:00:00Z'); await crm.openSplit() })

test('the settings refuse what would mix up sending and receiving', async () => {
  const sender = { owner: 'raka', address: FROM, reply_to: 'teams@own.example', display_name: 'Raka Example', signature: SIGNED }
  for (const [change, why] of [
    [{ smtp_host: 'smtp.hostinger.com' }, /Hostinger may receive answers, but it never sends/], [{ provider: 'Hostinger' }, /never sends/], [{ smtp_host: 'smtp.other.example' }, /does not belong to this provider/],
    [{ provider: 'Other' }, /does not belong to this provider/], [{ inbound_provider: '' }, /shared inbox needs/], [{ senders: [{ ...sender, reply_to: 'else@own.example' }] }, /every reply address is that mailbox/],
    [{ senders: [{ ...sender, address: 'raka@elsewhere.example' }] }, /outside the verified sending domain/], [{ senders: [{ ...sender, signature: '' }] }, /the name and the signature/],
    [{ sender_domain: 'own.example', senders: [{ ...sender, address: 'teams@own.example' }] }, /have to differ/],
  ]) await refused(route(change), why, '23514')
  // Straight into the table, past the function: the same two rules hold.
  await assert.rejects(crm.pg.exec(`UPDATE crm.outreach_routes SET smtp_host = 'smtp.hostinger.com' WHERE key = 'outreach'`), /no_hostinger|provider_host/)
  await assert.rejects(crm.pg.exec(`UPDATE crm.outreach_routes SET smtp_host = NULL WHERE key = 'outreach'`), /outreach_routes_shared/)
  await call('save_outreach_route', { key: 'correspondence', mailbox: 'other@own.example' }, 'admin')
  await refused(route({ mailbox: 'teams@own.example' }), /not the mailbox of ordinary correspondence/)
  await call('save_outreach_route', { key: 'correspondence', mailbox: 'teams@own.example' }, 'admin')
  await refused(route({ inbox_mode: 'dedicated' }), /choose the shared inbox if you mean that/)
  await call('save_outreach_route', { key: 'correspondence', mailbox: '' }, 'admin')
})

test('changing the visible name, the server or the inbox closes the route and withdraws approvals', async () => {
  const { d } = await approved()
  await route({ senders: [{ owner: 'raka', address: FROM, reply_to: 'teams@own.example', display_name: 'Raka of ScaleJade', signature: 'Raka of ScaleJade\nAI assistant, ScaleJade' }] })
  assert.equal((await call('outreach_state')).routes.find(r => r.key === 'outreach').mode, 'off')
  assert.equal((await crm.one('service', 'SELECT status FROM crm.approvals WHERE draft_id = $1', [d.id])).status, 'expired')
  await refused(call('set_outreach_mode', 'outreach', 'live', 'Fictional launch decision', 'admin'), /not ready: /)
})

test('a split route opens only with a working login, a signed report, evidence per sender and both terms', async () => {
  const problem = async key => (await crm.service(`SELECT * FROM crm.outreach_requirements('outreach') WHERE key = '${key}'`).catch(() => []))[0]
  assert.equal(problem.length, 1)
  await crm.openSplit({ mode: 'off' })
  const go = mode => call('set_outreach_mode', 'outreach', mode, 'Fictional launch decision', 'admin')
  const broken = async (sql, why, mode = 'controlled_test') => { await crm.pg.exec('BEGIN'); try { await crm.pg.exec(sql); await assert.rejects(crm.pg.query(`SELECT crm.set_outreach_mode('outreach', '${mode}', 'Fictional launch decision', 'admin')`), why) } finally { await crm.pg.exec('ROLLBACK') } }
  await broken(`UPDATE crm.outreach_health SET outbound_ok_at = NULL WHERE true`, /never signed in to smtp\.bulko\.io/)
  await broken(`UPDATE crm.outreach_health SET outbound_error_at = '2101-01-01', outbound_error_code = 'EAUTH' WHERE true`, /last sign-in failed \(EAUTH\)/)
  await broken(`UPDATE crm.outreach_health SET setup = jsonb_set(setup, '{senders}', '[{"owner": "raka", "from_name": "Raka"}]') WHERE true`, /another sender address, sender name/)
  await broken(`UPDATE crm.outreach_health SET setup = NULL WHERE true`, /has not said how it is set up/)
  await broken(`DELETE FROM crm.provider_webhooks WHERE true`, /no signed report has ever arrived/)
  await broken(`UPDATE crm.outreach_checks SET sender = 'nadia@team.example' WHERE key = 'sender_identity'`, /raka@team\.example: nobody has checked this/)
  await broken(`UPDATE crm.outreach_senders SET enabled = false WHERE owner = 'raka'`, /sender address of Raka is switched off/)
  await broken(`DELETE FROM crm.outreach_checks WHERE key = 'receiving_terms'`, /mailbox may receive the answers/, 'live')
  await broken(`DELETE FROM crm.outreach_checks WHERE key = 'direct_reply'`, /raka@team\.example: nobody has checked this/, 'live')
  assert.equal((await go('controlled_test')).mode, 'controlled_test')
})

test('the approver sees and approves one name, sender, reply address, recipient and server', async () => {
  const p = await person()
  const unsigned = await draft(p, `Your second warehouse, ${words(p.email)}. Reply "no" and I will not write again.\n\nRaka`)
  await refused(request(unsigned.id), /not signed as Raka Example \/ AI assistant, ScaleJade/)
  const { d, p: q } = await approved()
  const next = await person()
  const w = await draft(next)
  await request(w.id)
  const i = (await call('outreach_queue')).find(x => x.draft_id === w.id)
  assert.deepEqual([i.from_name, i.from, i.reply_to, i.to, i.send_via, i.purpose], ['Raka Example', FROM, 'teams@own.example', [next.email], 'smtp.bulko.io', 'prospecting'])
  const a = await reserve(d.id)
  assert.equal(a.state, 'reserved')
  assert.deepEqual(a.transport, { smtp_host: 'smtp.bulko.io', from_name: 'Raka Example', reply_to: 'teams@own.example', inbox_mode: 'shared', mailbox: 'teams@own.example' })
  assert.ok(a.route_version > 1 && q)
})

test('an older worker, or one set up differently, cannot send on a split route', async () => {
  const { d } = await approved()
  await refused(call('reserve_draft_send', d.id, 1, 'raka', 'admin', FROM, mid(d.id)), /does not say through which server/, '23514')
  await refused(reserve(d.id, null), /does not say through which server/)
  for (const [extra, why] of [[{ smtp_host: 'smtp.hostinger.com' }, /another|differently.*sending server/], [{ from_name: 'Raka Wijaya' }, /sender name/], [{ reply_to: 'raka@own.example' }, /reply address/], [{ inbox_mode: 'dedicated' }, /inbox/], [{ route_version: 1 }, /another version/]]) {
    await refused(reserve(d.id, extra), why, '23514')
  }
  await refused(reserve(d.id, {}, 'raka@own.example'), /not approved for outreach/)
  assert.equal((await reserve(d.id)).state, 'reserved')
})

test('an outage on either side makes emails wait and keeps the approval', async () => {
  const { d } = await approved()
  const waits = async (sql, undo, why) => { await crm.pg.exec(sql); await refused(reserve(d.id), why, 'PT425'); await crm.pg.exec(undo) }
  await waits(`UPDATE crm.outreach_health SET oldest_unprocessed_at = '2027-01-05T01:00:00Z' WHERE true`, `UPDATE crm.outreach_health SET oldest_unprocessed_at = NULL WHERE true`, /waiting to be processed/)
  await waits(`UPDATE crm.outreach_health SET outbound_error_at = '2101-01-01' WHERE true`, `UPDATE crm.outreach_health SET outbound_error_at = NULL WHERE true`, /login at the sending server/)
  await waits(`INSERT INTO crm.provider_events (account, event_id, type, occurred_at) VALUES ('bulko', 'evt_stuck', 'complained', now())`, `DELETE FROM crm.provider_events WHERE event_id = 'evt_stuck'`, /delivery reports are waiting/)
  assert.equal((await reserve(d.id)).state, 'reserved')
})

test('a delivery report is not a sent email and never settles an unclear one', async () => {
  const x = await approved()
  const a = await reserve(x.d.id)
  assert.equal((await event('delivered', x)).state, 'applied') // before our own side has finished
  assert.equal((await attempt(x.d)).state, 'reserved')
  await finalize(a, 'uncertain')
  await event('delivered', x)
  const row = await attempt(x.d)
  assert.deepEqual([row.state, row.delivery], ['uncertain', 'delivered'])
  assert.equal((await crm.service(`SELECT count(*)::int AS n FROM crm.activities WHERE contact_id = $1 AND direction = 'outbound'`, [x.p.lead.contact_id]))[0].n, 0)
  const y = await sent()
  await event('delivered', y)
  assert.equal((await crm.service(`SELECT count(*)::int AS n FROM crm.activities WHERE contact_id = $1 AND direction = 'outbound'`, [y.p.lead.contact_id]))[0].n, 1)
  assert.equal((await thread(y.thread)).next_step, 'day4')
})

test('every kind of report has its own effect, once, and a later success opens nothing', async () => {
  for (const [type, extra, status, code, delivery, blocked] of [
    ['bounced', { bounce_type: 'hard' }, 'stopped', 'hard_bounce', 'bounced', false], ['bounced', { bounce_type: 'soft' }, 'paused', 'delivery_uncertain', 'delayed', false],
    ['bounced', { bounce_type: 'block' }, 'paused', 'delivery_uncertain', 'blocked', false], ['bounced', { bounce_type: 'expired' }, 'paused', 'delivery_uncertain', 'expired', false],
    ['bounced', { bounce_type: 'soft', suppressed: true }, 'stopped', 'provider_suppressed', 'suppressed', false], ['complained', {}, 'stopped', 'complaint', 'complained', true],
    ['unsubscribed', { source: 'link' }, 'stopped', 'opt_out', null, true],
  ]) {
    const x = await sent()
    const id = `evt_${type}_${++seq}`
    assert.equal((await event(type, x, { ...extra, event_id: id })).state, 'applied', type)
    const before = await crm.service('SELECT count(*)::int AS n FROM crm.outbox_events')
    assert.deepEqual(await event(type, x, { ...extra, event_id: id }), { duplicate: true, state: 'applied' })
    assert.deepEqual(await crm.service('SELECT count(*)::int AS n FROM crm.outbox_events'), before)
    await event('delivered', x)
    const [t, c, a] = [await thread(x.thread), await contact(x.p), await attempt(x.d)]
    assert.deepEqual([t.status, t.reason_code, c.do_not_contact], [status, code, blocked], JSON.stringify([type, extra]))
    assert.equal(a.delivery, delivery === 'delayed' || delivery === 'blocked' || delivery === 'expired' || delivery === null ? 'delivered' : delivery)
    assert.equal(a.state, 'accepted')
    // Whatever happened, no address stays behind in a receipt that found its place.
    assert.equal((await crm.one('service', 'SELECT address FROM crm.provider_events WHERE event_id = $1', [id])).address, null)
  }
})

test('an unsubscribe reaches the person even when it names another message, or none', async () => {
  const [x, other] = [await sent(), await sent()]
  await event('unsubscribed', x, { source: 'link', message_id: mid(other.d.id) })
  assert.equal((await contact(x.p)).do_not_contact, true)
  assert.equal((await contact(other.p)).do_not_contact, false)
  assert.equal((await thread(other.thread)).status, 'active')
  const y = await approved()
  await event('unsubscribed', y, { source: 'link', message_id: null })
  await refused(reserve(y.d.id), /cannot send/)
  assert.equal((await thread(y.thread)).reason_code, 'opt_out')
  // Archived long ago, and somebody we only know as an address.
  const z = await sent()
  await call('cold_set_status', z.thread, 'archived', 'no_response', 'No response', 'system').catch(() => crm.pg.query(`SELECT crm.cold_set_status($1, 'archived', 'no_response', 'No response', 'system')`, [z.thread]))
  await event('unsubscribed', z, { message_id: null })
  assert.equal((await contact(z.p)).do_not_contact, true)
  assert.equal((await event('unsubscribed', null, { address: 'later@nowhere.example' })).state, 'unmatched')
  const late = await person({ email: 'later@nowhere.example' })
  assert.equal((await contact(late)).do_not_contact, true) // a contact entered afterwards starts blocked
})

test('a report after a merge or a new route version still finds its email', async () => {
  const x = await sent()
  const keep = await person()
  await crm.pg.query(`INSERT INTO crm.record_aliases (entity, merged_id, kept_id, snapshot, merged_by) SELECT 'contact', id, $2, to_jsonb(c), 'admin' FROM crm.contacts c WHERE id = $1`, [x.p.lead.contact_id, keep.lead.contact_id])
  await crm.pg.query('UPDATE crm.leads SET contact_id = $2 WHERE contact_id = $1', [x.p.lead.contact_id, keep.lead.contact_id])
  await crm.pg.query('DELETE FROM crm.contacts WHERE id = $1', [x.p.lead.contact_id])
  await route({ provider: 'Bulko, renamed' })
  assert.equal((await event('complained', x)).state, 'applied')
  assert.equal((await contact(keep)).do_not_contact, true)
  assert.equal((await thread(x.thread)).reason_code, 'complaint')
})

test('a bounce before our side finished ends the thread and the sent email stays on record', async () => {
  const x = await approved()
  const a = await reserve(x.d.id)
  await event('bounced', x, { bounce_type: 'hard' })
  assert.equal((await finalize(a, 'accepted')).state, 'accepted')
  const t = await thread(x.thread)
  assert.deepEqual([t.status, t.reason_code, t.next_step], ['stopped', 'hard_bounce', null])
  assert.equal((await crm.one('service', 'SELECT status FROM crm.sales_drafts WHERE id = $1', [x.d.id])).status, 'sent')
})

test('the mailbox and the provider reporting the same end count once', async () => {
  const x = await sent()
  await event('bounced', x, { bounce_type: 'hard' })
  assert.equal((await mail('bounce', { references: [mid(x.d.id)], address: x.p.email })).new, false)
  const y = await sent()
  await mail('opt_out', { references: [mid(y.d.id)], address: y.p.email })
  await event('unsubscribed', y)
  for (const [z, kind] of [[x, 'bounce'], [y, 'opt_out']]) assert.equal((await crm.service('SELECT count(*)::int AS n FROM crm.cold_mail_events WHERE thread_id = $1 AND kind = $2', [z.thread, kind]))[0].n, 1)
  assert.equal((await crm.service(`SELECT count(*)::int AS n FROM crm.activities WHERE contact_id = $1 AND buyer_signal = 'opt_out'`, [y.p.lead.contact_id]))[0].n, 1)
})

test('a failing report is kept, holds new outreach, is tried again, and can be replayed or set aside', async () => {
  const [x, y] = [await sent(), await approved()]
  const body = (await crm.pg.query(`SELECT pg_get_functiondef('crm.outreach_stop_address'::regproc) AS d`)).rows[0].d
  await crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.outreach_stop_address(p_address TEXT, p_reason TEXT, p_source TEXT, p_at TIMESTAMPTZ, p_ref TEXT, p_actor TEXT) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $f$ BEGIN RAISE EXCEPTION 'broken for %', p_address; END $f$`)
  assert.equal((await event('complained', x, { event_id: 'evt_broken' })).state, 'failed')
  const [row] = await crm.service(`SELECT * FROM crm.provider_events WHERE event_id = 'evt_broken'`)
  assert.equal(row.error_code, 'P0001') // a code, not the message with the address
  await refused(reserve(y.d.id), /delivery reports are waiting/, 'PT425')
  assert.deepEqual(await call('run_provider_events'), { processed: 0, failed: 0 }) // not yet: it backs off
  await crm.pg.exec(body)
  await refused(call('settle_provider_event', row.id, 'replay', null, 'raka'), /only an admin/)
  await crm.pg.exec(`UPDATE crm.provider_events SET next_try_at = now() - interval '1 minute' WHERE event_id = 'evt_broken'`)
  assert.deepEqual(await call('run_provider_events'), { processed: 1, failed: 0 })
  assert.equal((await contact(x.p)).do_not_contact, true)
  assert.equal((await reserve(y.d.id)).state, 'reserved')
  const { state } = await event('delivered', null, { event_id: 'evt_lost', message_id: '<nobody@team.example>', address: 'who@nowhere.example' })
  assert.equal(state, 'unmatched')
  const lost = await crm.one('service', `SELECT id FROM crm.provider_events WHERE event_id = 'evt_lost'`)
  await refused(call('settle_provider_event', lost.id, 'dismiss', 'ok', 'admin'), /say what you found/)
  assert.equal((await call('settle_provider_event', lost.id, 'dismiss', 'A message from the provider dashboard test', 'admin')).state, 'dismissed')
  // What never arrived is entered by hand and follows the same rules.
  const z = await sent()
  await refused(call('enter_provider_event', 'bulko', { type: 'bounced', address: z.p.email }, 'admin'), /which kind/)
  assert.equal((await call('enter_provider_event', 'bulko', { type: 'unsubscribed', address: z.p.email }, 'admin')).state, 'applied')
  assert.equal((await contact(z.p)).do_not_contact, true)
  const r = await call('outreach_reports')
  assert.ok(r.webhook.last_event_at && r.last_30_days.accepted >= 1)
})

test('test events and unknown kinds change nothing, and "resubscribed" lifts no stop', async () => {
  const x = await sent()
  assert.equal((await event('unsubscribed', x, { is_test: true })).state, 'ignored')
  assert.equal((await contact(x.p)).do_not_contact, false)
  await event('unsubscribed', x)
  for (const type of ['resubscribed', 'replied', 'opened']) assert.equal((await event(type, x)).state, 'ignored')
  assert.equal((await contact(x.p)).do_not_contact, true)
  await assert.rejects(crm.service(`DELETE FROM crm.outreach_suppressions`), /permission denied/)
})

test('the provider refusing the address stops the person; refusing the text only asks for a look', async () => {
  const x = await approved()
  await finalize(await reserve(x.d.id), 'failed', '[recipient_suppressed] 550 5.1.1')
  assert.deepEqual([(await thread(x.thread)).reason_code, (await attempt(x.d)).delivery, (await contact(x.p)).do_not_contact], ['provider_suppressed', 'suppressed', false])
  const again = await person({ email: x.p.email.replace('person', 'colleague') })
  assert.equal(await crm.pg.query('SELECT crm.outreach_contact_problem($1, $2) AS p', [again.lead.contact_id, 'SG']).then(r => r.rows[0].p), null)
  const y = await approved()
  await finalize(await reserve(y.d.id), 'failed', '[policy_rejected] 554 5.7.1')
  const t = await thread(y.thread)
  assert.deepEqual([t.status, t.reason_code, (await contact(y.p)).do_not_contact], ['paused', 'provider_refused', false])
  assert.equal((await reserve(y.d.id)).state, 'failed') // only `reserved` allows sending: this text needs a new revision and approval
  assert.equal((await crm.one('service', 'SELECT status FROM crm.approvals WHERE draft_id = $1', [y.d.id])).status, 'expired')
  assert.equal((await crm.service('SELECT count(*)::int AS n FROM crm.outreach_suppressions WHERE address = $1', [y.p.email]))[0].n, 0)
})

test('an answer is matched by who wrote it and which email it quotes', async () => {
  const [a, b] = [await sent(), await sent()]
  const own = await mail('reply', { references: [mid(a.d.id)], address: a.p.email })
  assert.deepEqual([own.cold_thread_id, own.ambiguous, own.owner], [a.thread, false, 'raka'])
  assert.equal((await thread(b.thread)).status, 'active')
  const colleague = await mail('reply', { references: [mid(b.d.id)], address: `boss@buyer${b.p.n}.example` })
  assert.deepEqual([colleague.cold_thread_id, colleague.ambiguous], [b.thread, false])
  // A stranger quoting us, and a "stop" from somebody else: held, decided by a person, nobody suppressed.
  const c = await sent()
  assert.equal((await mail('reply', { references: [mid(c.d.id)], address: 'stranger@nowhere.example' })).ambiguous, true)
  assert.equal((await thread(c.thread)).status, 'paused')
  const d = await sent()
  assert.equal((await mail('opt_out', { references: [mid(d.d.id)], address: `boss@buyer${d.p.n}.example` })).ambiguous, true)
  assert.deepEqual([(await thread(d.thread)).status, (await contact(d.p)).do_not_contact], ['paused', false])
  // Quoting two of our conversations: both wait.
  const [e, f] = [await sent(), await sent()]
  assert.equal((await mail('reply', { references: [mid(e.d.id), mid(f.d.id)], address: 'assistant@nowhere.example' })).ambiguous, true)
  assert.deepEqual([(await thread(e.thread)).status, (await thread(f.thread)).status], ['paused', 'paused'])
  // A person in both: only their own thread.
  const [g, h] = [await sent(), await sent()]
  assert.equal((await mail('reply', { references: [mid(g.d.id), mid(h.d.id)], address: h.p.email })).cold_thread_id, h.thread)
  assert.equal((await thread(g.thread)).status, 'active')
})

test('a message without a thread holds the company, and "stop" from a known person counts', async () => {
  const x = await sent()
  assert.deepEqual(await mail('reply', { address: `new@buyer${x.p.n}.example` }), { matched: false, held: 1 })
  assert.equal((await thread(x.thread)).status, 'paused')
  assert.deepEqual(await mail('reply', { address: 'supplier@unrelated.example' }), { matched: false, held: 0 })
  const y = await sent()
  await call('cold_action', y.thread, 'stop', { reason: 'We decided to stop here' }, 'admin', null)
  assert.equal((await mail('opt_out', { address: y.p.email, needs_thread: true })).matched, false) // a bare "no" to nothing
  assert.equal((await contact(y.p)).do_not_contact, false)
  assert.equal((await mail('opt_out', { address: y.p.email })).suppressed, true)
  assert.equal((await contact(y.p)).do_not_contact, true)
  assert.equal((await mail('opt_out', { address: 'newsletter@unrelated.example' })).suppressed, undefined)
})

test('a dedicated route without a sending server keeps the rules it had', async () => {
  await route({ smtp_host: '', sender_domain: '', inbound_provider: '', inbox_mode: 'dedicated', provider: 'Fictional Mail' })
  await crm.openRoute()
  const p = await person()
  const d = await draft(p)
  await decide(await request(d.id))
  assert.equal((await call('reserve_draft_send', d.id, 1, 'raka', 'admin', 'raka@mail.example', mid(d.id))).state, 'reserved')
  await route({ provider: '', mailbox: '', senders: [] })
})

test('only the server reads receipts and suppressions', async () => {
  for (const who of ['admin', 'member', 'anon']) {
    for (const t of ['provider_events', 'outreach_suppressions', 'provider_webhooks']) await assert.rejects(crm[who](`SELECT * FROM crm.${t}`), /permission denied/)
    await assert.rejects(crm.call(who, 'receive_provider_event', 'bulko', { event_id: 'x', type: 'complained', address: 'a@b.example' }), /permission denied/)
  }
})
