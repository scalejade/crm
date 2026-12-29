// A throwaway Postgres in memory (PGlite), loaded from the repository's own SQL files.
// Nothing here connects to Supabase and every record is fictional.
import { readFileSync } from 'node:fs'
import { PGlite } from '@electric-sql/pglite'

export const sqlFile = name => readFileSync(new URL(`../supabase/${name}`, import.meta.url), 'utf8')

// The parts of Supabase the schema relies on: roles, auth.users and the request claims.
const SUPABASE = `
  CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS;
  CREATE SCHEMA auth; GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
  CREATE TABLE auth.users (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), email text, created_at timestamptz DEFAULT now());
  CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
    $$ SELECT nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'sub', '')::uuid $$;
  CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS
    $$ SELECT nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'role' $$;`

export const USERS = {
  admin: '00000000-0000-4000-8000-000000000001',
  member: '00000000-0000-4000-8000-000000000002', founder: '00000000-0000-4000-8000-0000000000f0' }

export async function emptyDatabase() {
  const pg = new PGlite()
  await pg.exec(SUPABASE)
  return pg
}

/** Fresh CRM with an admin, an ordinary member and the five agents. `files`: names in supabase/, or SQL text. */
export async function openCrm(files = ['setup.sql']) {
  const pg = await emptyDatabase()
  for (const f of files) await pg.exec(f.endsWith('.sql') ? sqlFile(f) : f)
  await pg.exec(`
    INSERT INTO auth.users (id, email) VALUES ('${USERS.admin}', 'admin@example.test'), ('${USERS.member}', 'member@example.test');
    UPDATE crm.team_members SET auth_user_id = '${USERS.admin}' WHERE key = 'admin';
    INSERT INTO crm.team_members (key, display_name, title, kind, auth_user_id) VALUES ('member', 'Member', 'Member', 'human', '${USERS.member}');
    INSERT INTO crm.team_members (key, display_name, title, kind, runtime) VALUES
      ('nadia','Nadia','Lead','agent','codex'), ('raka','Raka','Research','agent','codex'), ('maya','Maya','Engineer','agent','codex'),
      ('adrian','Adrian','Sales','agent','codex'), ('clara','Clara','Records','agent','codex');`)

  /** Run one statement the way PostgREST does: as a role, with that caller's claims. */
  const as = (role, sub) => async (text, params = []) =>
    pg.transaction(async tx => {
      await tx.query(`SELECT set_config('request.jwt.claims', $1, true)`, [JSON.stringify({ role, ...(sub && { sub }) })])
      await tx.exec(`SET LOCAL ROLE ${role}`)
      return (await tx.query(text, params)).rows
    })
  const crm = {
    pg,
    admin: as('authenticated', USERS.admin),
    member: as('authenticated', USERS.member),
    service: as('service_role'),
    anon: as('anon'),
  }
  /** Call a function returning one row or one JSON value. */
  crm.call = async (who, fn, ...args) => {
    const params = args.map(a => (a !== null && typeof a === 'object' ? JSON.stringify(a) : a))
    const [row] = await crm[who](`SELECT to_jsonb(crm.${fn}(${args.map((_, i) => `$${i + 1}`).join(', ')})) AS r`, params)
    return row.r
  }
  crm.one = async (who, text, params) => (await crm[who](text, params))[0]
  crm.capture = async (lead, evidence = []) => {
    const [r] = await crm.service(`SELECT * FROM crm.capture_lead($1, $2, $3, $4)`,
      [USERS.admin, 'raka', JSON.stringify({ title: 'Example', source_type: 'manual', source_name: 'manual', ...lead }), JSON.stringify(evidence)])
    return r
  }
  crm.convert = async (leadId, deal = {}) => {
    const { version } = await crm.one('service', `SELECT version FROM crm.leads WHERE id = $1`, [leadId])
    return crm.call('service', 'convert_lead', leadId, version, 'raka', null, deal)
  }
  crm.deal = async (fields = {}) => {
    const row = { title: 'Example deal', user_id: USERS.admin, stage: 'Discovery', ...fields }
    const keys = Object.keys(row)
    return crm.one('admin', `INSERT INTO crm.deals (${keys.join(', ')}) VALUES (${keys.map((_, i) => `$${i + 1}`).join(', ')}) RETURNING *`, Object.values(row))
  }
  crm.won = async (contract, fields = {}) => {
    const deal = await crm.deal({ stage: 'Won', ...fields })
    return { deal, contract: await crm.call('admin', 'create_contract', deal.id, { signed_on: '2026-03-02', reference: 'PO-1', ...contract }) }
  }
  /**
   * An outreach route with fictional evidence for everything it needs, so tests can send. The mailbox
   * reading never goes stale here; tests about that set their own time.
   */
  crm.openRoute = async ({ mode = 'live', address = 'raka@mail.example', countries = ['SG'], daily_limit = 500, min_gap_minutes = 0, approval_days = 30, test_recipients = ['test@own.example'] } = {}) => {
    const admin = (fn, ...args) => crm.call('service', fn, ...args, 'admin')
    await admin('save_outreach_route', { key: 'outreach', provider: 'Fictional Mail', mailbox: 'replies@mail.example', senders: [{ owner: 'raka', address }], daily_limit, min_gap_minutes, approval_days, test_recipients })
    for (const key of ['provider_terms', 'sender_identity', 'spf', 'dkim', 'dmarc', 'auth_received', 'reply_test', 'bounce_test', 'optout_test', 'lark_approval']) {
      const basis = { provider_terms: 'document', auth_received: 'received_message' }[key] ?? 'observed'
      await admin('record_outreach_check', { route_key: 'outreach', key, status: 'pass', basis, evidence: 'Fictional evidence for a test', source_url: 'https://provider.example/terms' })
    }
    for (const country of countries) await crm.allowMarket(country)
    await crm.pg.exec(`INSERT INTO crm.outreach_health (route_key, last_ok_at) VALUES ('outreach', '2100-01-01') ON CONFLICT (route_key) DO UPDATE SET last_ok_at = EXCLUDED.last_ok_at;
      UPDATE crm.outreach_checks SET expires_at = '2100-01-01' WHERE route_key = 'outreach'`)
    if (mode !== 'off') await crm.call('service', 'set_outreach_mode', 'outreach', mode, 'Fictional launch decision', 'admin')
  }
  /**
   * The split transport: one fictional provider sends, the mailbox of ordinary mail receives. Same evidence as
   * openRoute, plus what a split route needs. `transport` is what the agent service states on every send.
   */
  crm.transport = async (extra = {}) => {
    const r = (await crm.call('service', 'outreach_state')).routes.find(x => x.key === 'outreach')
    const s = r.senders.find(x => x.owner === 'raka')
    return { smtp_host: r.smtp_host, mailbox: r.mailbox, inbox_mode: r.inbox_mode, route_version: r.version, from_name: s.display_name, reply_to: s.reply_to, ...extra }
  }
  /** The fictional sender identity of one agent. Only Raka's is switched on. */
  const identity = key => { const name = key[0].toUpperCase() + key.slice(1); return { owner: key, address: `${key}@team.example`, reply_to: 'teams@own.example', display_name: `${name} Example`, signature: `${name} Example\nAI assistant, ScaleJade`, enabled: key === 'raka' } }
  crm.identity = identity
  crm.openSplit = async ({ mode = 'live', approver = 'admin', route = {}, sender = {}, ...rest } = {}) => {
    const admin = (fn, ...args) => crm.call('service', fn, ...args, 'admin')
    await admin('save_outreach_route', { key: 'outreach', provider: 'Bulko (fictional)', smtp_host: 'smtp.bulko.io', sender_domain: 'team.example', inbound_provider: 'Hostinger (fictional)', mailbox: 'teams@own.example', inbox_mode: 'shared',
      reserved_addresses: ['bisma@team.example', 'hello@team.example'],
      senders: ['raka', 'nadia', 'maya', 'adrian', 'clara'].map(key => ({ ...identity(key), reply_to: route.mailbox ?? 'teams@own.example', ...(key === 'raka' && sender) })),
      daily_limit: 500, min_gap_minutes: 0, approval_days: 30, test_recipients: ['test@own.example'], ...route, ...rest })
    for (const key of ['provider_terms', 'receiving_terms', 'sender_identity', 'spf', 'dkim', 'dmarc', 'auth_received', 'reply_test', 'direct_reply', 'bounce_test', 'optout_test', 'lark_approval']) {
      const basis = { provider_terms: 'document', auth_received: 'received_message' }[key] ?? 'observed'
      await admin('record_outreach_check', { route_key: 'outreach', key, sender: sender.address ?? 'raka@team.example', status: 'pass', basis, evidence: 'Fictional evidence for a test', source_url: 'https://provider.example/terms' })
    }
    await crm.allowMarket('SG')
    const t = await crm.transport()
    const { senders } = (await crm.call('service', 'outreach_state')).routes.find(x => x.key === 'outreach')
    await crm.call('service', 'report_outreach_health', { mailboxes: [{ route_key: 'outreach', ok: true, outbound: { ok: true },
      setup: { smtp_host: t.smtp_host, mailbox: t.mailbox, inbox_mode: t.inbox_mode, senders: senders.map(s => ({ owner: s.owner, address: s.address, from_name: s.display_name, reply_to: s.reply_to })) } }] }, 'nadia')
    await crm.call('service', 'receive_provider_event', 'bulko', { event_id: 'evt_test', type: 'delivered', is_test: true })
    await crm.pg.exec(`UPDATE crm.outreach_health SET last_ok_at = '2100-01-01', outbound_ok_at = '2100-01-01' WHERE route_key = 'outreach'; UPDATE crm.outreach_checks SET expires_at = '2100-01-01' WHERE route_key = 'outreach'`)
    if (mode !== 'off') await crm.call('service', 'set_outreach_mode', 'outreach', mode, 'Fictional launch decision', approver)
  }
  /** Who has the conversation, as if it had been assigned that way from the start. */
  crm.owns = (lead, owner) => crm.service('UPDATE crm.leads SET owner = $2 WHERE id = $1', [lead.id, owner])
  crm.allowMarket = async (country, extra = {}) => {
    await crm.call('service', 'save_outreach_market', { country, status: 'allowed', requires_permission: false, conditions: 'Fictional review', sources: ['https://law.example'], expires_at: '2100-01-01', ...extra }, 'admin')
    await crm.pg.exec(`UPDATE crm.outreach_markets SET expires_at = '2100-01-01' WHERE country = '${country}'`)
  }
  return crm
}
