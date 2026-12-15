import { authenticate, db, dbError, readJson, requireFields, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, loadCredentials, requireAdmin } from '@/lib/integrations/admin'
import { getAdapter, getOperation } from '@/lib/integrations/adapters/index'
import { toolPatch } from '@/lib/integrations/tool-config'

/**
 * Register a tool on a connected account: a built-in operation (Apollo, Instantly) or an
 * approved Apify Actor / saved task with its input schema, output mapping and limits.
 * Default grants follow the permission matrix; edit them with PATCH.
 */
export const POST = route('admin.tools.create', async (req) => {
  const caller = await authenticate(req)
  requireAdmin(caller)
  const body = await readJson(req)
  requireFields(body, 'account_id', 'operation', 'name', 'description')
  const { data: acc, error } = await db().from('integration_accounts').select('*').eq('id', String(body.account_id)).maybeSingle()
  if (error) throw dbError(error)
  if (!acc || acc.status === 'removed') throw new ApiError(404, 'Account not found')
  const found = getOperation(String(body.operation))
  if (!found || found.adapter.provider !== acc.provider) throw new ApiError(422, `Operation ${body.operation} does not belong to ${acc.provider}`)
  const { op } = found

  const fields = toolPatch(body, op, true)
  if (op.needsResource) {
    if (!fields.resource_id || !fields.resource_kind) throw new ApiError(422, 'Actor or saved task id is required')
    if (!fields.output_mapping || !Object.keys(fields.output_mapping as object).length) throw new ApiError(422, 'Output mapping is required for Apify tools')
    // Bind to an approved resource that really exists on this account.
    if (acc.mode === 'live') {
      const creds = await loadCredentials(acc.id)
      const check = creds ? await getAdapter(acc.provider)!.checkResource?.(creds, fields.resource_kind as 'actor' | 'task', String(fields.resource_id), fetch) : null
      if (check && !check.ok) throw new ApiError(422, `Apify could not find that ${fields.resource_kind}: ${check.error}`)
    }
  }

  const { data: tool, error: insErr } = await db().from('agent_tools').insert({
    account_id: acc.id, operation: op.key, category: body.category ?? op.category, cost_unit: body.cost_unit ?? op.costUnit,
    cost_per_run: body.cost_per_run ?? op.defaultCost.perRun, cost_per_result: body.cost_per_result ?? op.defaultCost.perResult,
    created_by: caller.actor, ...fields,
  }).select().single()
  if (insErr) throw dbError(insErr)
  await auditAdmin(caller, 'agent_tool', tool.id, 'create', { ...fields, operation: op.key, account_id: acc.id })
  const { data: grants } = await db().from('tool_grants').select('*').eq('tool_id', tool.id)
  return { status: 201, body: { data: { ...tool, grants } } }
})
