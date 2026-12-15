import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, requireAdmin } from '@/lib/integrations/admin'
import { getOperation } from '@/lib/integrations/adapters/index'
import { toolPatch } from '@/lib/integrations/tool-config'

const AGENT_RE = /^[a-z][a-z0-9_-]{1,40}$/

/**
 * Edit a tool (limits, budgets, schema, mapping, enabled) and/or replace its grants:
 * grants: [{ agent_key, allowed_fields?: string[] | null }]. Applies to the next run.
 */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/admin/tools/[id]'>) {
  const { id } = await ctx.params
  return route('admin.tools.update', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const body = await readJson(req)
    const { data: tool, error } = await db().from('agent_tools').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!tool) throw new ApiError(404, 'Tool not found')
    const op = getOperation(tool.operation)?.op
    if (!op) throw new ApiError(422, 'Tool operation has no installed adapter')

    const patch = toolPatch(body, op, false)
    if (Object.keys(patch).length) {
      const { error: upErr } = await db().from('agent_tools').update({ ...patch, updated_at: new Date().toISOString() }).eq('id', id)
      if (upErr) throw dbError(upErr)
    }
    if ('grants' in body) {
      if (!Array.isArray(body.grants)) throw new ApiError(422, 'grants must be a list')
      const rows = body.grants.map(g => {
        const key = String((g as Record<string, unknown>).agent_key ?? '')
        if (!AGENT_RE.test(key)) throw new ApiError(422, `invalid agent key "${key}"`)
        const f = (g as Record<string, unknown>).allowed_fields
        return { tool_id: id, agent_key: key, granted_by: caller.actor,
          allowed_fields: Array.isArray(f) && f.length ? f.map(String) : null }
      })
      await db().from('tool_grants').delete().eq('tool_id', id)
      if (rows.length) {
        const { error: gErr } = await db().from('tool_grants').insert(rows)
        if (gErr) throw dbError(gErr)
      }
    }
    await auditAdmin(caller, 'agent_tool', id, 'update', { ...patch, grants: body.grants })
    const [{ data }, { data: grants }] = await Promise.all([
      db().from('agent_tools').select('*').eq('id', id).single(),
      db().from('tool_grants').select('*').eq('tool_id', id),
    ])
    return { body: { data: { ...data, grants } } }
  })(req)
}
