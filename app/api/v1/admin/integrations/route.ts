import { authenticate, db, dbError, readJson, requireFields, route, ApiError } from '@/lib/api-v1'
import { adminOverview, auditAdmin, cleanCredentials, recordTest, requireAdmin, runTest, storeCredentials } from '@/lib/integrations/admin'
import { getAdapter } from '@/lib/integrations/adapters/index'

/** Accounts, tools, grants, runs, spend and prospecting profiles. Never returns credentials. */
export const GET = route('admin.integrations.list', async (req) => {
  const caller = await authenticate(req)
  requireAdmin(caller)
  return { body: { data: await adminOverview() } }
})

/**
 * Connect a provider account. Credentials are encrypted before storage and tested
 * immediately; the result distinguishes invalid credentials from missing entitlements.
 * mode "simulated" needs no credentials and never calls the provider.
 */
export const POST = route('admin.integrations.create', async (req) => {
  const caller = await authenticate(req)
  requireAdmin(caller)
  const body = await readJson(req)
  requireFields(body, 'provider', 'label')
  const provider = String(body.provider)
  const adapter = getAdapter(provider)
  if (!adapter || adapter.status !== 'available') throw new ApiError(422, `${provider} is not available yet`)
  const mode = body.mode === 'simulated' ? 'simulated' : 'live'
  const creds = mode === 'live' ? cleanCredentials(provider, body.credentials) : null

  const { data: account, error } = await db().from('integration_accounts').insert({
    provider, label: String(body.label).slice(0, 80), mode, created_by: caller.actor,
    status: mode === 'simulated' ? 'active' : 'untested',
    budget_unit: body.budget_unit ?? null, daily_budget: body.daily_budget ?? null, monthly_budget: body.monthly_budget ?? null,
    rate_limit_per_minute: body.rate_limit_per_minute ?? null, max_concurrency: body.max_concurrency ?? 2,
  }).select().single()
  if (error) throw dbError(error)

  let test = null
  if (creds) {
    await storeCredentials(account.id, creds)
    test = await runTest(provider, creds)
    await recordTest(account.id, creds, provider, test)
  }
  await auditAdmin(caller, 'integration_account', account.id, 'create', { provider, label: account.label, mode, credentials: !!creds })
  const { data: fresh } = await db().from('integration_accounts').select('*').eq('id', account.id).single()
  return { status: 201, body: { data: fresh, test } }
})
