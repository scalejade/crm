import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, cleanCredentials, recordTest, requireAdmin, runTest, storeCredentials } from '@/lib/integrations/admin'

const FIELDS = ['label', 'budget_unit', 'daily_budget', 'monthly_budget', 'rate_limit_per_minute', 'max_concurrency'] as const

/**
 * Update an account: label, budgets, limits, status ("active" to enable, "paused"), or
 * rotate credentials. New credentials are tested before they replace the old ones.
 * Changes apply at runtime; nothing is redeployed.
 */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/admin/integrations/[id]'>) {
  const { id } = await ctx.params
  return route('admin.integrations.update', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const body = await readJson(req)
    const { data: acc, error } = await db().from('integration_accounts').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!acc || acc.status === 'removed') throw new ApiError(404, 'Account not found')

    const patch: Record<string, unknown> = {}
    for (const f of FIELDS) if (f in body) patch[f] = body[f]
    if ('status' in body) {
      if (!['active', 'paused'].includes(String(body.status))) throw new ApiError(422, 'status must be active or paused')
      if (body.status === 'active' && acc.mode === 'live' && !acc.last_test_ok) throw new ApiError(422, 'Test the connection successfully before enabling it')
      patch.status = body.status
    }

    let test = null
    if (body.credentials) {
      if (acc.mode !== 'live') throw new ApiError(422, 'Simulated accounts have no credentials')
      const creds = cleanCredentials(acc.provider, body.credentials)
      test = await runTest(acc.provider, creds)
      if (!test.ok) {
        // Old credentials stay in place.
        await auditAdmin(caller, 'integration_account', id, 'rotate_rejected', { error_kind: test.errorKind })
        return { status: 422, body: { error: `New credentials failed the connection test: ${test.error}`, details: { code: test.errorKind, test } } }
      }
      await storeCredentials(id, creds)
      await recordTest(id, creds, acc.provider, test, acc.status === 'paused')
    }

    if (Object.keys(patch).length) {
      const { error: upErr } = await db().from('integration_accounts').update({ ...patch, updated_at: new Date().toISOString() }).eq('id', id)
      if (upErr) throw dbError(upErr)
    }
    await auditAdmin(caller, 'integration_account', id, body.credentials ? 'rotate_credentials' : 'update', { ...patch, credentials: !!body.credentials })
    const { data } = await db().from('integration_accounts').select('*').eq('id', id).single()
    return { body: { data, test } }
  })(req)
}

/** Remove an account: credentials are destroyed, its tools disabled; run history and audit stay. */
export async function DELETE(req: NextRequest, ctx: RouteContext<'/api/v1/admin/integrations/[id]'>) {
  const { id } = await ctx.params
  return route('admin.integrations.remove', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const client = db()
    await client.from('integration_secrets').delete().eq('account_id', id)
    await client.from('agent_tools').update({ enabled: false, updated_at: new Date().toISOString() }).eq('account_id', id)
    const { data, error } = await client.from('integration_accounts')
      .update({ status: 'removed', removed_at: new Date().toISOString(), credential_set: false, updated_at: new Date().toISOString() })
      .eq('id', id).select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) throw new ApiError(404, 'Account not found')
    await auditAdmin(caller, 'integration_account', id, 'remove', { provider: data.provider, label: data.label })
    return { body: { data } }
  })(req)
}
