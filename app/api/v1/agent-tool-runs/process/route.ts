import { authenticate, route, ApiError } from '@/lib/api-v1'
import { processActiveRuns, publicRun } from '@/lib/integrations/engine'

/** Advance active runs (poll providers, page results). Call every minute or so from the agent service. */
export const POST = route('agent_tool_runs.process', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
  const runs = await processActiveRuns(20)
  return { body: { data: runs.map(r => (r.error ? r : publicRun(r))) } }
})
