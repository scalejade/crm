import { authenticate, readJson, requireFields, route, ApiError } from '@/lib/api-v1'
import { publicRun, startRun } from '@/lib/integrations/engine'

/**
 * Start an authorized execution. Requires Idempotency-Key: the same key and payload
 * return the original run; a different payload with the same key is rejected (409).
 * Errors carry details.code: not_granted, unavailable, limit_reached, budget_exhausted,
 * invalid_arguments, suppressed, idempotency_conflict.
 */
export const POST = route('agent_tool_runs.start', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
  const key = req.headers.get('idempotency-key')?.trim()
  if (!key) throw new ApiError(422, 'Idempotency-Key header is required for every execution')
  const body = await readJson(req)
  requireFields(body, 'tool_id')
  const run = await startRun(caller.actor, {
    tool_id: String(body.tool_id),
    arguments: (body.arguments ?? {}) as Record<string, unknown>,
    task_ref: (body.task_id as string) ?? caller.taskRef,
    profile_id: (body.profile_id as string) ?? null,
    prospecting_run_id: (body.prospecting_run_id as string) ?? null,
    idempotency_key: key,
  })
  return { status: 202, body: { data: publicRun(run) } }
})
