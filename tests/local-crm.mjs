// The real CRM app (Next.js production build) on fictional data, on 127.0.0.1 only.
//
//   node tests/local-crm.mjs [--port 3400] [--events http://127.0.0.1:3410/v1/events/crm] [--founder bismakho] [--skip-build]
//
// It builds and runs from a copy without .env files, so no real address, key or token can be loaded by accident.
import { spawn, execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, readdirSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { USERS } from './db.mjs'
import { startSupabase, tokenFor } from './local-supabase.mjs'

export const TOKENS = { service: 'local-crm-token', lark: 'local-lark-token', website: 'local-website-token', events: 'local-events-secret', webhook: 'whsec_local-only', serviceKey: 'local-service-key' }
const SUPABASE_PORT = 3499

/** Only what the app needs. Nothing is inherited from the shell except the paths to run node. */
const environment = events => ({
  PATH: process.env.PATH, HOME: process.env.HOME, TMPDIR: process.env.TMPDIR ?? '/tmp', NEXT_TELEMETRY_DISABLED: '1', NODE_ENV: 'production',
  NEXT_PUBLIC_SUPABASE_URL: `http://127.0.0.1:${SUPABASE_PORT}`, NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: 'local-publishable-key', SUPABASE_SERVICE_ROLE_KEY: TOKENS.serviceKey,
  ADMIN_EMAIL: 'admin@example.test', ADMIN_PASSWORD: 'local-only', CRM_API_TOKEN: TOKENS.service, CRM_LARK_GATEWAY_TOKEN: TOKENS.lark, CRM_WEBSITE_INTAKE_TOKEN: TOKENS.website,
  AGENT_EVENTS_SECRET: TOKENS.events, BULKO_WEBHOOK_SECRET: TOKENS.webhook, CRM_REQUIRE_DRAFT_SEND_PHASES: 'true', ...(events && { AGENT_EVENTS_URL: events }),
})

export function build(dir = join(tmpdir(), 'scalejade-local-crm')) {
  const root = fileURLToPath(new URL('..', import.meta.url))
  mkdirSync(dir, { recursive: true })
  const skip = new Set(['node_modules', '.next', '.git', 'tests'])
  const names = readdirSync(root).filter(n => !skip.has(n) && !n.startsWith('.env'))
  execFileSync('rsync', ['-a', '--delete', '--exclude=.env*', '--exclude=node_modules', '--exclude=.next', ...names.map(n => join(root, n)), `${dir}/`])
  if (!existsSync(join(dir, 'node_modules'))) execFileSync('cp', process.platform === 'darwin' ? ['-cR', join(root, 'node_modules'), dir] : ['-R', '--reflink=auto', join(root, 'node_modules'), dir])
  if (readdirSync(dir).some(n => n.startsWith('.env'))) throw new Error('the copy holds an environment file')
  execFileSync(process.execPath, ['node_modules/next/dist/bin/next', 'build'], { cwd: dir, env: environment(), stdio: 'inherit' })
  return dir
}

export async function start({ port = 3400, events, dir = join(tmpdir(), 'scalejade-local-crm'), crm, founder } = {}) {
  const supabase = await startSupabase({ port: SUPABASE_PORT, serviceKey: TOKENS.serviceKey, crm })
  await supabase.crm.pg.exec(`INSERT INTO crm.team_members (key, display_name, title, kind, runtime) VALUES ('daniel', 'Daniel', 'Delivery', 'agent', 'codex'), ('victoria', 'Victoria', 'Operations', 'agent', 'codex') ON CONFLICT DO NOTHING`)
  // The agent service names its approver by team key, so that person gets a sign-in of their own.
  if (founder) await supabase.crm.pg.exec(`INSERT INTO auth.users (id, email) VALUES ('${USERS.founder}', 'founder@example.test');
    INSERT INTO crm.team_members (key, display_name, title, kind, can_approve, auth_user_id) VALUES ('${founder.replace(/\W/g, '')}', 'Founder', 'Founder', 'human', true, '${USERS.founder}')`)
  const app = spawn(process.execPath, ['node_modules/next/dist/bin/next', 'start', '-H', '127.0.0.1', '-p', String(port)], { cwd: dir, env: environment(events), stdio: ['ignore', 'ignore', 'inherit'] })
  const url = `http://127.0.0.1:${port}`
  for (let i = 0; ; i++) {
    try { await fetch(`${url}/api/v1/capabilities/`); break } catch { if (i > 100) throw new Error('the CRM did not start'); await new Promise(r => setTimeout(r, 200)) }
  }
  return { url, clockUrl: `${supabase.url}/local/clock`, crm: supabase.crm, human: tokenFor(founder ? 'founder' : 'admin'), member: tokenFor('member'), close: async () => { app.kill(); await supabase.close(); await supabase.crm.pg.close() } }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const arg = name => { const i = process.argv.indexOf(`--${name}`); return i > 0 ? process.argv[i + 1] : undefined }
  if (!process.argv.includes('--skip-build')) build()
  const app = await start({ port: Number(arg('port') ?? 3400), events: arg('events'), founder: arg('founder') })
  console.log(`CRM: ${app.url}  (sign in as admin@example.test with any password)\nCRM_API_TOKEN=${TOKENS.service}\nCRM_HUMAN_TOKEN=${app.human}`)
  process.on('SIGINT', () => app.close().then(() => process.exit(0)))
  process.on('SIGTERM', () => app.close().then(() => process.exit(0)))
}
