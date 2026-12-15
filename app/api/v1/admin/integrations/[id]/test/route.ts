import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, loadCredentials, recordTest, requireAdmin, runTest } from '@/lib/integrations/admin'

/** Re-test the stored credentials and refresh capabilities, plan and missing scopes. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/admin/integrations/[id]/test'>) {
  const { id } = await ctx.params
  return route('admin.integrations.test', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const { data: acc, error } = await db().from('integration_accounts').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!acc || acc.status === 'removed') throw new ApiError(404, 'Account not found')
    if (acc.mode === 'simulated') return { body: { data: acc, test: { ok: true, simulated: true } } }
    const creds = await loadCredentials(id)
    if (!creds) throw new ApiError(422, 'No credentials stored; reconnect the account')
    const test = await runTest(acc.provider, creds)
    // A paused account stays paused; otherwise the result sets active / error.
    await recordTest(id, creds, acc.provider, test, acc.status === 'paused')
    await auditAdmin(caller, 'integration_account', id, 'test', { ok: test.ok, error_kind: test.errorKind ?? null })
    const { data } = await db().from('integration_accounts').select('*').eq('id', id).single()
    return { body: { data, test } }
  })(req)
}
