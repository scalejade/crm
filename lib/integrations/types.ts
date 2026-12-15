// Shared types for provider adapters. Adapters never see the database; the engine
// hands them decrypted credentials and validated arguments and stores what they return.

export type Credentials = Record<string, string>

export type ErrorKind =
  | 'invalid_credentials'
  | 'missing_entitlement'
  | 'rate_limited'
  | 'invalid_input'
  | 'not_found'
  | 'network'
  | 'provider_error'

export class ProviderError extends Error {
  kind: ErrorKind
  status?: number
  constructor(kind: ErrorKind, message: string, status?: number) {
    super(message)
    this.kind = kind
    this.status = status
  }
}

export type Category = 'company_discovery' | 'contact_enrichment' | 'technical_research' | 'lead_qualification' | 'list_access'
export type CostUnit = 'USD' | 'credits'

/** JSON Schema subset used for tool inputs. */
export interface JsonSchema {
  type?: 'object' | 'string' | 'number' | 'integer' | 'boolean' | 'array'
  description?: string
  properties?: Record<string, JsonSchema>
  required?: string[]
  items?: JsonSchema
  enum?: (string | number)[]
  minimum?: number
  maximum?: number
  maxLength?: number
  maxItems?: number
  format?: 'uri'
}

/** Candidate shape every provider result is mapped to. */
export interface NormalizedItem {
  source_item_id: string
  source: { provider: string; record_id: string; url?: string | null }
  company?: { name?: string | null; domain?: string | null; country?: string | null; industry?: string | null; size?: string | null; linkedin_url?: string | null }
  contact?: { name?: string | null; title?: string | null; email?: string | null; email_status?: string | null; linkedin_url?: string | null; phone?: string | null }
  evidence?: { kind: string; excerpt?: string | null; url?: string | null; published_at?: string | null }
  extra?: Record<string, unknown>
}

export interface ToolConfig {
  resource_kind: 'actor' | 'task' | null
  resource_id: string | null
  max_results: number
  timeout_seconds: number
  max_cost_per_run: number | null
  output_mapping: Record<string, string>
}

export interface ExecContext {
  credentials: Credentials
  args: Record<string, unknown>
  tool: ToolConfig
  fetch: typeof fetch
}

export type ProviderRunStatus = 'running' | 'succeeded' | 'failed' | 'aborted' | 'timed_out'

export interface OperationDef {
  key: string
  label: string
  description: string
  category: Category
  costUnit: CostUnit
  /** Suggested cost model; the admin can change it per tool. */
  defaultCost: { perRun: number; perResult: number }
  /** Built-in input schema. Apify tools use the schema the admin defines instead. */
  inputSchema: JsonSchema
  /** Needs an Actor / saved task id (Apify). */
  needsResource?: boolean
  /** No side effects outside the CRM (never sends messages or enrolls contacts). */
  readOnly: true
  /** Synchronous operations return items in one call. */
  execute?: (ctx: ExecContext) => Promise<{ items: unknown[]; cost?: number }>
  /** Asynchronous operations (Apify): start, poll, page through results, abort. */
  start?: (ctx: ExecContext) => Promise<{ providerRunId: string; datasetId?: string | null; status: ProviderRunStatus }>
  poll?: (ctx: ExecContext, providerRunId: string) => Promise<{ status: ProviderRunStatus; datasetId?: string | null; cost?: number | null; message?: string }>
  fetchPage?: (ctx: ExecContext, datasetId: string, offset: number, limit: number) => Promise<unknown[]>
  abort?: (ctx: ExecContext, providerRunId: string) => Promise<void>
  map: (raw: unknown, ctx: ExecContext) => NormalizedItem | null
}

export interface TestResult {
  ok: boolean
  identifier?: string | null
  plan?: string | null
  capabilities: Record<string, { available: boolean; reason?: string }>
  missingScopes: string[]
  errorKind?: ErrorKind
  error?: string
}

export interface ProviderAdapter {
  provider: string
  name: string
  status: 'available' | 'planned'
  summary: string
  credentialFields: { name: string; label: string; secret: boolean; placeholder?: string; help?: string }[]
  test: (credentials: Credentials, fetchFn: typeof fetch) => Promise<TestResult>
  /** Optional check that an Actor / task id exists before a tool is saved. */
  checkResource?: (credentials: Credentials, kind: 'actor' | 'task', id: string, fetchFn: typeof fetch) => Promise<{ ok: boolean; title?: string; error?: string }>
  operations: OperationDef[]
}
