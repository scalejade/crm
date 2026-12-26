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
  member: '00000000-0000-4000-8000-000000000002',
}

export async function emptyDatabase() {
  const pg = new PGlite()
  await pg.exec(SUPABASE)
  return pg
}

/** Fresh CRM with an admin, an ordinary member and the five agents. */
export async function openCrm(files = ['setup.sql']) {
  const pg = await emptyDatabase()
  for (const f of files) await pg.exec(sqlFile(f))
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
  return crm
}
