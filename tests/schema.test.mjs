// The clean install, the upgrade and re-running either must end in the same schema.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { emptyDatabase, sqlFile, USERS } from './db.mjs'

const UPGRADE = 'upgrades/001-commercial-crm.sql'
const UPGRADE_2 = 'upgrades/002-integration.sql'
const UPGRADE_3 = 'upgrades/003-cold-follow-ups.sql'
const UPGRADE_4 = 'upgrades/004-outreach-readiness.sql'
const UPGRADE_5 = 'upgrades/005-split-transport.sql'
const UPGRADE_6 = 'upgrades/006-sales-permissions.sql'
const setup = sqlFile('setup.sql')
const marker = setup.indexOf('-- PART 7 · Commercial CRM')
// The schema as it was before Part 7. Function bodies updated in place still work without the
// new columns until they are called, so this is a faithful older database for the tables.
const older = setup.slice(0, setup.lastIndexOf('\n', marker))

const FINGERPRINT = `
  SELECT 'column' AS kind, table_name || '.' || column_name AS name, concat_ws('|', data_type, is_nullable, column_default) AS def
    FROM information_schema.columns WHERE table_schema = 'crm'
  UNION ALL SELECT 'constraint', conrelid::regclass || '.' || conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace = 'crm'::regnamespace
  UNION ALL SELECT 'function', oid::regprocedure::text, pg_get_functiondef(oid) || coalesce(proacl::text, '') FROM pg_proc WHERE pronamespace = 'crm'::regnamespace
  UNION ALL SELECT 'trigger', tgrelid::regclass || '.' || tgname, pg_get_triggerdef(oid) || tgenabled::text FROM pg_trigger WHERE NOT tgisinternal
  UNION ALL SELECT 'policy', tablename || '.' || policyname, concat_ws('|', roles::text, cmd, qual, with_check) FROM pg_policies WHERE schemaname = 'crm'
  UNION ALL SELECT 'index', indexname, indexdef FROM pg_indexes WHERE schemaname = 'crm'
  UNION ALL SELECT 'grants', relname, coalesce(relacl::text, '') || relrowsecurity FROM pg_class WHERE relnamespace = 'crm'::regnamespace AND relkind IN ('r', 'S')
  ORDER BY 1, 2`

async function build(...scripts) {
  const pg = await emptyDatabase()
  for (const s of scripts) await pg.exec(s)
  const rows = (await pg.query(FINGERPRINT)).rows
  return new Map(rows.map(r => [`${r.kind} ${r.name}`, r.def]))
}

test('clean install, upgrade and re-runs give the same schema', async () => {
  const [clean, twice, upgraded, upgradedTwice] = await Promise.all([
    build(setup), build(setup, setup), build(older, sqlFile(UPGRADE), sqlFile(UPGRADE_2), sqlFile(UPGRADE_3), sqlFile(UPGRADE_4), sqlFile(UPGRADE_5), sqlFile(UPGRADE_6)),
    build(older, sqlFile(UPGRADE), sqlFile(UPGRADE), sqlFile(UPGRADE_2), sqlFile(UPGRADE_2), sqlFile(UPGRADE_3), sqlFile(UPGRADE_3), sqlFile(UPGRADE_4), sqlFile(UPGRADE_4), sqlFile(UPGRADE_5), sqlFile(UPGRADE_5), sqlFile(UPGRADE_6), sqlFile(UPGRADE_6), setup),
  ])
  assert.ok(clean.size > 500)
  for (const [label, other] of Object.entries({ twice, upgraded, upgradedTwice })) {
    const diff = [...new Set([...clean.keys(), ...other.keys()])].filter(k => clean.get(k) !== other.get(k))
    assert.deepEqual(diff, [], label)
  }
})

test('the upgrade files contain the same parts and functions as setup.sql', () => {
  const [first, second, third, fourth] = [sqlFile(UPGRADE), sqlFile(UPGRADE_2), sqlFile(UPGRADE_3), sqlFile(UPGRADE_4)]
  const [marker8, marker9, marker10, marker11, marker12] = [setup.indexOf('-- PART 8 · Integration'), setup.indexOf('-- PART 9 · Cold email'), setup.indexOf('-- PART 10 · Outreach'), setup.indexOf('-- PART 11 · Split'), setup.indexOf('-- PART 12 · Who writes')]
  const until = next => setup.lastIndexOf('\n', setup.lastIndexOf('-- ═', next - 5))
  const part7 = setup.slice(marker, until(marker8)).trim()
  assert.ok(first.includes(part7), 'Part 7 differs')
  assert.ok(second.includes(setup.slice(marker8, until(marker9)).trim()), 'Part 8 differs')
  assert.ok(third.includes(setup.slice(marker9, until(marker10)).trim()), 'Part 9 differs')
  assert.ok(fourth.includes(setup.slice(marker10, until(marker11)).trim()), 'Part 10 differs')
  assert.ok(sqlFile(UPGRADE_5).includes(setup.slice(marker11, until(marker12)).trim()), 'Part 11 differs')
  assert.ok(sqlFile(UPGRADE_6).includes(setup.slice(marker12).trim()), 'Part 12 differs')
  const functions = text => text.match(/CREATE OR REPLACE FUNCTION crm\.[\s\S]*?\n(?:END;\n)?\$\$;/g)
  const name = f => f.match(/FUNCTION crm\.(\w+)/)[1]
  const newest = functions(fourth.slice(0, fourth.indexOf('-- PART 10 · Outreach')))
  assert.deepEqual(newest.map(name), ['on_approval_change'])
  for (const f of newest) assert.ok(setup.includes(f), name(f))
  const latest = functions(third.slice(0, third.indexOf('-- PART 9 · Cold email')))
  assert.deepEqual(latest.map(name), ['escalate_overdue_follow_ups'])
  for (const f of latest) assert.ok(setup.includes(f), name(f))
  const updated = functions(second.slice(0, second.indexOf('-- PART 8 · Integration')))
  assert.ok(updated.length >= 4)
  // An earlier upgrade holds each function as it was then, unless a later one replaces it.
  const later = new Set([...latest, ...newest].map(name))
  for (const f of updated) assert.ok(later.has(name(f)) || setup.includes(f), name(f))
  for (const f of updated) later.add(name(f))
  for (const f of functions(first.slice(0, first.indexOf('-- PART 7 · Commercial CRM')))) {
    assert.ok(later.has(name(f)) || setup.includes(f), name(f))
  }
})

test('no function raises 40001: PostgREST would retry it forever instead of answering 409', () => {
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(setup))
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(sqlFile(UPGRADE_2)))
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(sqlFile(UPGRADE_3)))
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(sqlFile(UPGRADE_4)))
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(sqlFile(UPGRADE_5)))
  assert.ok(!/ERRCODE = '(serialization_failure|40001)'/.test(sqlFile(UPGRADE_6)))
})

test('the second upgrade changes no existing row and accepts one page with two projects', async () => {
  const pg = await emptyDatabase()
  await pg.exec(older)
  await pg.exec(sqlFile(UPGRADE))
  await pg.exec(`CREATE UNIQUE INDEX leads_source_url_dedupe_idx ON crm.leads (user_id, source_url) WHERE source_url IS NOT NULL AND source_external_id IS NULL;
    INSERT INTO auth.users (id, email) VALUES ('${USERS.admin}', 'admin@example.test');
    INSERT INTO crm.leads (title, source_type, source_name, source_url, project, user_id) VALUES ('Old', 'marketplace', 'board', 'https://board.example/1', 'Order API', '${USERS.admin}')`)
  const read = async () => (await pg.query(`SELECT to_jsonb(l) - 'agent_objective_ref' AS row FROM crm.leads l WHERE title = 'Old'`)).rows
  const before = await read()
  await pg.exec(sqlFile(UPGRADE_2))
  assert.deepEqual(await read(), before)
  await pg.exec(`INSERT INTO crm.leads (title, source_type, source_name, source_url, project, user_id) VALUES ('Second', 'marketplace', 'board', 'https://board.example/1', 'Stock sync', '${USERS.admin}')`)
})

test('the upgrade keeps existing deals, versions and amounts, and flags ambiguous zeros', async () => {
  const pg = await emptyDatabase()
  await pg.exec(older)
  await pg.exec(`INSERT INTO auth.users (id, email) VALUES ('${USERS.admin}', 'admin@example.test')`)
  // Before the upgrade the older columns were filled by defaults.
  await pg.exec(`INSERT INTO crm.deals (title, value, currency, stage, user_id) VALUES
    ('Priced', 5000, 'SGD', 'Discovery', '${USERS.admin}'), ('Zero', DEFAULT, DEFAULT, 'New', '${USERS.admin}')`)
  await pg.exec(`UPDATE crm.deals SET notes = 'edited'`)
  const read = `SELECT title, value, currency, stage, version, updated_at, notes FROM crm.deals ORDER BY title`
  const before = (await pg.query(read)).rows
  await pg.exec(sqlFile(UPGRADE))
  assert.deepEqual((await pg.query(read)).rows, before)
  const flags = (await pg.query(`SELECT title, value_status, value_review FROM crm.deals ORDER BY title`)).rows
  assert.deepEqual(flags, [
    { title: 'Priced', value_status: 'internal_estimate', value_review: false },
    { title: 'Zero', value_status: 'unknown', value_review: true },
  ])
  // An unrelated edit leaves the flag; confirming "unpriced" clears it.
  await pg.exec(`UPDATE crm.deals SET next_action = 'Ask for a budget' WHERE title = 'Zero'`)
  const zero = async () => (await pg.query(`SELECT value::float, value_review FROM crm.deals WHERE title = 'Zero'`)).rows[0]
  assert.deepEqual(await zero(), { value: 0, value_review: true })
  await pg.exec(`UPDATE crm.deals SET value = NULL WHERE title = 'Zero'`)
  assert.deepEqual(await zero(), { value: null, value_review: false })
})

// Supabase loads `safeupdate` for API connections: an UPDATE or DELETE without its own WHERE fails there, also inside
// a function, and PGlite does not. This reads the SQL instead.
test('every UPDATE and DELETE has a WHERE of its own', () => {
  const unfiltered = sql => {
    const text = sql.replace(/--[^\n]*/g, '')
    return [...text.matchAll(/\b(?:UPDATE\s+(?:ONLY\s+)?[\w.]+(?:\s+(?:AS\s+)?\w+)?\s+SET|DELETE\s+FROM)\b/gi)].flatMap(m => {
      let depth = 0, own = ''
      for (let i = m.index; i < text.length; i++) {
        if (text[i] === '(') depth++
        else if (text[i] === ')') { if (--depth < 0) break }
        else if (depth === 0) { if (text[i] === ';') break; own += text[i] }
      }
      return /\bWHERE\b/i.test(own) ? [] : [own.replace(/\s+/g, ' ').slice(0, 100)]
    })
  }
  assert.equal(unfiltered('UPDATE crm.x SET a = (SELECT 1 FROM y WHERE z); DELETE FROM crm.x;').length, 2)
  for (const f of ['setup.sql', UPGRADE, UPGRADE_2, UPGRADE_3, UPGRADE_4, UPGRADE_5]) assert.deepEqual(unfiltered(sqlFile(f)), [], f)
})
