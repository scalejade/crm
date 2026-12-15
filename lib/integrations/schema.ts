import type { JsonSchema } from './types.ts'

export class InputError extends Error {}

/**
 * Validate agent-supplied arguments against a tool's schema. Unknown parameters are
 * rejected (the admin decides what agents may supply); URLs must be on an allowed host.
 */
export function validateArgs(args: unknown, schema: JsonSchema, allowedDomains: string[] = []): Record<string, unknown> {
  if (args == null) args = {}
  if (typeof args !== 'object' || Array.isArray(args)) throw new InputError('arguments must be an object')
  const props = schema.properties ?? {}
  const out: Record<string, unknown> = {}
  for (const [k, v] of Object.entries(args as Record<string, unknown>)) {
    if (!(k in props)) throw new InputError(`unexpected parameter "${k}"`)
    out[k] = check(v, props[k], k, allowedDomains)
  }
  for (const r of schema.required ?? []) {
    if (out[r] === undefined) throw new InputError(`missing required parameter "${r}"`)
  }
  return out
}

function check(v: unknown, s: JsonSchema, path: string, domains: string[]): unknown {
  switch (s.type) {
    case 'string': {
      if (typeof v !== 'string') throw new InputError(`${path} must be a string`)
      if (s.maxLength && v.length > s.maxLength) throw new InputError(`${path} is longer than ${s.maxLength}`)
      if (s.enum && !s.enum.includes(v)) throw new InputError(`${path} must be one of ${s.enum.join(', ')}`)
      if (s.format === 'uri' || /^https?:\/\//i.test(v)) checkUrl(v, path, domains)
      return v
    }
    case 'number':
    case 'integer': {
      if (typeof v !== 'number' || !Number.isFinite(v)) throw new InputError(`${path} must be a number`)
      if (s.type === 'integer' && !Number.isInteger(v)) throw new InputError(`${path} must be an integer`)
      if (s.minimum !== undefined && v < s.minimum) throw new InputError(`${path} must be ≥ ${s.minimum}`)
      if (s.maximum !== undefined && v > s.maximum) throw new InputError(`${path} must be ≤ ${s.maximum}`)
      if (s.enum && !s.enum.includes(v)) throw new InputError(`${path} must be one of ${s.enum.join(', ')}`)
      return v
    }
    case 'boolean':
      if (typeof v !== 'boolean') throw new InputError(`${path} must be true or false`)
      return v
    case 'array': {
      if (!Array.isArray(v)) throw new InputError(`${path} must be a list`)
      if (s.maxItems !== undefined && v.length > s.maxItems) throw new InputError(`${path} has more than ${s.maxItems} items`)
      return v.map((x, i) => (s.items ? check(x, s.items, `${path}[${i}]`, domains) : x))
    }
    case 'object':
      return validateArgs(v, s, domains)
    default:
      throw new InputError(`${path} has no declared type in the tool schema`)
  }
}

function checkUrl(v: string, path: string, domains: string[]) {
  let host: string
  try { host = new URL(v).hostname.toLowerCase() } catch { throw new InputError(`${path} is not a valid URL`) }
  if (domains.length && !domains.some(d => host === d || host.endsWith('.' + d))) {
    throw new InputError(`${path}: ${host} is not an allowed source domain`)
  }
}
