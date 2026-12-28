// A stand-in for Supabase on 127.0.0.1: the CRM's own SQL in memory (PGlite) behind the part of the PostgREST and
// Auth interfaces this app uses. It lets the real Next.js routes and pages run against fictional records, without
// Docker, an account or a credential. Not for anything else: tokens are not verified and data is gone on exit.
import { createServer } from 'node:http'
import { openCrm, USERS } from './db.mjs'

const b64 = v => Buffer.from(JSON.stringify(v)).toString('base64url')
export const tokenFor = who => `${b64({ alg: 'none', typ: 'JWT' })}.${b64({ sub: USERS[who], role: 'authenticated', aud: 'authenticated', email: `${who}@example.test`, exp: Math.floor(Date.now() / 1000) + 86400 })}.local`
const userOf = id => ({ id, aud: 'authenticated', role: 'authenticated', email: `${Object.keys(USERS).find(k => USERS[k] === id)}@example.test`, app_metadata: {}, user_metadata: {}, created_at: '2027-01-01T00:00:00Z' })

/** "a, b, c(d, e(f))" → top-level parts. */
function split(text, sep = ',') {
  const out = []
  let depth = 0, quoted = false, cur = ''
  for (const ch of text) {
    if (ch === '"') quoted = !quoted
    if (!quoted && ch === '(') depth++
    if (!quoted && ch === ')') depth--
    if (ch === sep && !depth && !quoted) { out.push(cur); cur = '' } else cur += ch
  }
  if (cur.trim()) out.push(cur)
  return out.map(x => x.trim())
}
const id = name => { if (!/^[a-z_][a-z0-9_]*$/i.test(name)) throw Object.assign(new Error(`bad name ${name}`), { code: '42703' }); return `"${name}"` }

export async function startSupabase({ port = 0, serviceKey = 'local-service-key', crm } = {}) {
  crm ??= await openCrm()
  const { pg } = crm
  const fks = (await pg.query(`SELECT c.conrelid::regclass::text AS child, a.attname AS col, c.confrelid::regclass::text AS parent,
      EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.conrelid AND i.indisunique AND i.indpred IS NULL AND i.indnatts = 1 AND i.indkey[0] = c.conkey[1]) AS uniq
    FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1] WHERE c.contype = 'f' AND cardinality(c.conkey) = 1`)).rows
    .map(f => ({ ...f, child: f.child.replace('crm.', ''), parent: f.parent.replace('crm.', '') }))
  const cols = {}
  for (const c of (await pg.query(`SELECT c.relname AS t, a.attname AS n, format_type(a.atttypid, a.atttypmod) AS ty FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
      WHERE c.relnamespace = 'crm'::regnamespace AND a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r', 'v', 'm')`)).rows) (cols[c.t] ??= {})[c.n] = c.ty
  const fns = {}
  for (const f of (await pg.query(`SELECT p.proname AS n, p.proargnames AS names, p.proretset AS many, t.typtype AS kind, t.typname AS ret,
      (SELECT array_agg(format_type(x, NULL) ORDER BY o) FROM unnest(p.proargtypes) WITH ORDINALITY u(x, o)) AS types FROM pg_proc p JOIN pg_type t ON t.oid = p.prorettype WHERE p.pronamespace = 'crm'::regnamespace`)).rows) fns[f.n] = f
  /** A JSON value as a parameter of a column or argument of this type. */
  const value = (v, type) => v === null || v === undefined ? null : /json/.test(type) ? JSON.stringify(v) : type.endsWith('[]') ? v : typeof v === 'object' ? JSON.stringify(v) : String(v)

  function select(table, text, alias, params, filters) {
    const out = [], inner = []
    for (const part of split(text || '*')) {
      const m = /^(?:(\w+):)?(\w+)(!\w+)?(?:!(\w+))?\((.*)\)$/s.exec(part)
      if (!m) { out.push(part === '*' ? Object.keys(cols[table]).map(c => `'${c}', ${alias}.${id(c)}`) : `'${part.split(':')[0]}', ${alias}.${id(part.split(':').pop())}`); continue }
      const [, name, target, hint, , sub] = m
      const up = fks.find(f => f.child === table && f.parent === target)
      const down = fks.find(f => f.child === target && f.parent === table)
      if (!up && !down) throw Object.assign(new Error(`no relationship between ${table} and ${target}`), { code: 'PGRST200' })
      const a = `${alias}_${target}`
      const on = up ? `${a}.id = ${alias}.${id(up.col)}` : `${a}.${id(down.col)} = ${alias}.id`
      const nested = filters.filter(f => f.path === target).map(f => condition(target, a, f, params))
      const json = select(target, sub, a, params, [])
      const from = `FROM crm.${id(target)} ${a} WHERE ${[on, ...nested, ...json.inner].join(' AND ')}`
      out.push(`'${name ?? target}', ${up || down.uniq ? `(SELECT ${json.sql} ${from} LIMIT 1)` : `(SELECT coalesce(jsonb_agg(${json.sql}), '[]') ${from})`}`)
      if (hint === '!inner') inner.push(`EXISTS (SELECT 1 ${from})`)
    }
    // jsonb_build_object takes at most 100 arguments.
    const flat = out.flat()
    const chunks = []
    for (let i = 0; i < flat.length; i += 40) chunks.push(`jsonb_build_object(${flat.slice(i, i + 40).join(', ')})`)
    return { sql: `(${chunks.join(' || ') || "'{}'::jsonb"})`, inner }
  }
  function condition(table, alias, { col, op, arg, not }, params) {
    const type = cols[table]?.[col.split('->')[0]]
    if (!type) throw Object.assign(new Error(`column ${table}.${col} does not exist`), { code: '42703' })
    const [base, key] = col.split('->>')
    const left = key ? `${alias}.${id(base)}->>'${key.replace(/'/g, '')}'` : `${alias}.${id(col)}`
    const p = (v, t = key ? 'text' : type) => { params.push(v); return `$${params.length}::text::${t}` }
    const list = () => split(arg.slice(1, -1)).map(v => v.replace(/^"|"$/g, ''))
    const sql = {
      eq: () => `${left} = ${p(arg)}`, neq: () => `${left} <> ${p(arg)}`, gt: () => `${left} > ${p(arg)}`, gte: () => `${left} >= ${p(arg)}`, lt: () => `${left} < ${p(arg)}`, lte: () => `${left} <= ${p(arg)}`,
      is: () => `${left} IS ${{ null: 'NULL', true: 'TRUE', false: 'FALSE' }[arg]}`, in: () => (list().length ? `${left} IN (${list().map(v => p(v)).join(', ')})` : 'false'),
      like: () => `${left}::text LIKE ${p(arg.replaceAll('*', '%'), 'text')}`, ilike: () => `${left}::text ILIKE ${p(arg.replaceAll('*', '%'), 'text')}`,
      cs: () => `${left} @> ${p(arg)}`, ov: () => `${left} && ${p(arg)}`,
    }[op]
    if (!sql) throw Object.assign(new Error(`operator ${op} is not supported here`), { code: 'PGRST100' })
    return not ? `NOT coalesce(${sql()}, false)` : sql()
  }
  const parse = (col, text) => {
    const not = text.startsWith('not.')
    const rest = not ? text.slice(4) : text
    const dot = rest.indexOf('.')
    const at = col.indexOf('.')
    return { col: at > 0 ? col.slice(at + 1) : col, path: at > 0 ? col.slice(0, at) : null, op: rest.slice(0, dot), arg: rest.slice(dot + 1), not }
  }
  const RESERVED = ['select', 'order', 'limit', 'offset', 'on_conflict', 'columns', 'or', 'and']
  function where(table, q, params) {
    const filters = [...q].filter(([k]) => !RESERVED.includes(k)).map(([k, v]) => parse(k, v))
    const own = filters.filter(f => !f.path).map(f => condition(table, 't', f, params))
    for (const group of q.getAll('or')) own.push(`(${split(group.slice(1, -1)).map(x => { const [c, ...r] = x.split('.'); return condition(table, 't', parse(c, r.join('.')), params) }).join(' OR ')})`)
    return { filters, own }
  }

  async function rest(req, url, body) {
    const token = (req.headers.authorization ?? '').replace('Bearer ', '')
    let claims = {}
    try { claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url')) } catch { /* not a user */ }
    const run = token === serviceKey ? crm.service : claims.sub === USERS.admin ? crm.admin : claims.sub === USERS.member ? crm.member : crm.anon
    const name = url.pathname.replace(/^\/rest\/v1\//, '')
    const q = url.searchParams
    const params = []
    const prefer = req.headers.prefer ?? ''
    const single = (req.headers.accept ?? '').includes('pgrst.object')
    const answer = rows => {
      if (!single) return { status: 200, body: rows }
      return rows.length === 1 ? { status: 200, body: rows[0] } : { status: 406, body: { code: 'PGRST116', message: 'JSON object requested, multiple (or no) rows returned', details: `The result contains ${rows.length} rows` } }
    }
    if (name.startsWith('rpc/')) {
      const fn = fns[name.slice(4)]
      if (!fn) return { status: 404, body: { code: 'PGRST202', message: `function ${name.slice(4)} not found` } }
      const args = Object.entries(body ?? {}).map(([k, v]) => { const type = fn.types[fn.names.indexOf(k)]; params.push(value(v, type)); return `${id(k)} => $${params.length}${type.endsWith('[]') ? '' : '::text'}::${type}` })
      const [r] = await run(fn.many ? `SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]') AS r FROM crm.${id(fn.n)}(${args.join(', ')}) x` : `SELECT to_jsonb(crm.${id(fn.n)}(${args.join(', ')})) AS r`, params)
      return single && fn.many ? answer(r.r) : { status: 200, body: fn.ret === 'void' ? null : r.r }
    }
    if (!cols[name]) return { status: 404, body: { code: '42P01', message: `relation ${name} does not exist` } }
    if (req.method === 'GET' || req.method === 'HEAD') {
      const { filters, own } = where(name, q, params)
      const json = select(name, q.get('select'), 't', params, filters)
      const cond = [...own, ...json.inner].join(' AND ') || 'true'
      const order = (q.get('order') ?? '').split(',').filter(Boolean).map(o => { const [c, ...f] = o.split('.'); return `t.${id(c)} ${f.includes('desc') ? 'DESC' : 'ASC'}${f.includes('nullslast') ? ' NULLS LAST' : f.includes('nullsfirst') ? ' NULLS FIRST' : ''}` })
      const rows = (await run(`SELECT ${json.sql} AS r FROM crm.${id(name)} t WHERE ${cond} ${order.length ? `ORDER BY ${order.join(', ')}` : ''} LIMIT ${Number(q.get('limit') ?? 1000)} OFFSET ${Number(q.get('offset') ?? 0)}`, params)).map(r => r.r)
      const count = /count=/.test(prefer) ? (await run(`SELECT count(*)::int AS n FROM crm.${id(name)} t WHERE ${cond}`, params))[0].n : null
      return { ...answer(rows), count, rows: rows.length }
    }
    let changed
    if (req.method === 'POST') {
      const list = Array.isArray(body) ? body : [body]
      const keys = [...new Set(list.flatMap(r => Object.keys(r)))]
      for (const k of keys) if (!cols[name][k]) throw Object.assign(new Error(`column ${k} does not exist`), { code: 'PGRST204' })
      const rows = list.map(r => `(${keys.map(k => { if (r[k] === undefined) return 'DEFAULT'; const t = cols[name][k]; params.push(value(r[k], t)); return `$${params.length}${t.endsWith('[]') ? '' : '::text'}::${t}` }).join(', ')})`)
      const conflict = /resolution=(\w+)/.exec(prefer)?.[1]
      const target = (q.get('on_conflict') ?? 'id').split(',').map(id).join(', ')
      const tail = !conflict ? '' : conflict === 'ignore' ? `ON CONFLICT (${target}) DO NOTHING` : `ON CONFLICT (${target}) DO UPDATE SET ${keys.map(k => `${id(k)} = EXCLUDED.${id(k)}`).join(', ')}`
      changed = await run(`INSERT INTO crm.${id(name)} ${keys.length ? `(${keys.map(id).join(', ')}) VALUES ${rows.join(', ')}` : 'DEFAULT VALUES'} ${tail} RETURNING *`, params)
    } else {
      const set = req.method === 'PATCH' ? Object.entries(body).map(([k, v]) => { const t = cols[name][k]; if (!t) throw Object.assign(new Error(`column ${k} does not exist`), { code: 'PGRST204' }); params.push(value(v, t)); return `${id(k)} = $${params.length}${t.endsWith('[]') ? '' : '::text'}::${t}` }) : null
      const { own } = where(name, q, params)
      if (!own.length) return { status: 400, body: { code: '21000', message: `${req.method === 'PATCH' ? 'UPDATE' : 'DELETE'} requires a WHERE clause` } }
      changed = await run(`${set ? `UPDATE crm.${id(name)} t SET ${set.join(', ')}` : `DELETE FROM crm.${id(name)} t`} WHERE ${own.join(' AND ')} RETURNING *`, params)
    }
    if (!prefer.includes('return=representation')) return { status: req.method === 'POST' ? 201 : 204, body: null }
    let rows = JSON.parse(JSON.stringify(changed))
    const wanted = q.get('select')
    if (wanted && wanted !== '*' && rows.length && rows[0].id) {
      const p = [rows.map(r => r.id)]
      rows = (await run(`SELECT ${select(name, wanted, 't', p, []).sql} AS r FROM crm.${id(name)} t WHERE t.id = ANY ($1)`, p)).map(r => r.r)
    }
    return answer(rows)
  }

  const server = createServer(async (req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1')
    const cors = { 'access-control-allow-origin': '*', 'access-control-allow-headers': '*, authorization', 'access-control-allow-methods': '*', 'access-control-expose-headers': '*' }
    const send = (status, body, extra = {}) => { res.writeHead(status, { ...cors, 'content-type': 'application/json', ...extra }); res.end(body === null || req.method === 'HEAD' || status === 204 ? undefined : JSON.stringify(body)) }
    if (req.method === 'OPTIONS') return send(204, null)
    let raw = ''
    for await (const chunk of req) raw += chunk
    try {
      const body = raw ? JSON.parse(raw) : null
      // Simulated time for the cold outreach rules, for the dry run only.
      if (url.pathname === '/local/clock' && req.headers.apikey === serviceKey) {
        await pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${new Date(body.now).toISOString()}'::timestamptz $f$`)
        return send(200, { now: body.now })
      }
      if (url.pathname.startsWith('/rest/v1/')) {
        const r = await rest(req, url, body)
        return send(r.status, r.body, r.count == null ? {} : { 'content-range': `${r.rows ? `0-${r.rows - 1}` : '*'}/${r.count}` })
      }
      if (url.pathname === '/auth/v1/user') {
        const sub = JSON.parse(Buffer.from((req.headers.authorization ?? '').split('.')[1] ?? '', 'base64url').toString() || '{}').sub
        return Object.values(USERS).includes(sub) ? send(200, userOf(sub)) : send(401, { code: 401, msg: 'invalid token' })
      }
      if (url.pathname === '/auth/v1/token') {
        const who = String(body?.email ?? 'admin').split('@')[0]
        return USERS[who] ? send(200, { access_token: tokenFor(who), refresh_token: 'local', token_type: 'bearer', expires_in: 86400, user: userOf(USERS[who]) }) : send(400, { error: 'invalid_grant', error_description: 'Unknown user' })
      }
      if (url.pathname === '/auth/v1/admin/users') return send(200, req.method === 'POST' ? userOf(USERS.admin) : { users: Object.values(USERS).map(userOf) })
      return send(404, { message: 'not part of this stand-in' })
    } catch (e) {
      const status = { P0002: 404, 42501: 403, 23505: 409 }[e.code] ?? (/^PT\d{3}$/.test(e.code) ? Number(e.code.slice(2)) : e.code ? 400 : 500)
      if (!e.code) console.error('[local-supabase]', req.method, url.pathname, e.message)
      return send(status, { code: e.code ?? 'XX000', message: e.message, details: e.detail ?? null, hint: e.hint ?? null })
    }
  })
  await new Promise(done => server.listen(port, '127.0.0.1', done))
  return { crm, server, serviceKey, url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise(done => { server.closeAllConnections(); server.close(done) }) }
}
