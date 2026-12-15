import { ProviderError, type ErrorKind } from './types.ts'

/** Remove any credential value from a message before it is stored, logged or returned. */
export function redact(message: string, secrets: string[]): string {
  let out = message
  for (const s of secrets) if (s && s.length >= 6) out = out.split(s).join('***')
  return out.replace(/(api[_-]?key|token|authorization)["'=:\s]+[A-Za-z0-9._\-]{12,}/gi, '$1=***')
}

const KIND_BY_STATUS: Record<number, ErrorKind> = {
  400: 'invalid_input', 401: 'invalid_credentials', 402: 'missing_entitlement', 403: 'missing_entitlement',
  404: 'not_found', 422: 'invalid_input', 429: 'rate_limited',
}

/** JSON request with a timeout. Errors carry a kind and a sanitized message. */
export async function requestJson<T = unknown>(
  fetchFn: typeof fetch, url: string,
  init: RequestInit & { timeoutMs?: number; secrets: string[] },
): Promise<T> {
  const { timeoutMs = 30_000, secrets, ...rest } = init
  let res: Response
  try {
    res = await fetchFn(url, { ...rest, signal: AbortSignal.timeout(timeoutMs) })
  } catch (e) {
    const timedOut = e instanceof Error && (e.name === 'TimeoutError' || e.name === 'AbortError')
    throw new ProviderError('network', timedOut ? 'provider request timed out' : 'could not reach the provider')
  }
  const text = await res.text()
  if (!res.ok) {
    let msg = text
    try {
      const j = JSON.parse(text)
      msg = j?.error?.message ?? j?.error ?? j?.message ?? j?.errors?.[0]?.message ?? text
      if (typeof msg !== 'string') msg = JSON.stringify(msg)
    } catch { /* plain text */ }
    const kind = KIND_BY_STATUS[res.status] ?? (res.status >= 500 ? 'provider_error' : 'provider_error')
    throw new ProviderError(kind, redact(`${res.status}: ${msg}`.slice(0, 300), secrets), res.status)
  }
  if (!text) return {} as T
  try {
    return JSON.parse(text) as T
  } catch {
    throw new ProviderError('provider_error', 'provider returned invalid JSON')
  }
}

/** Read a value by dot path ("organization.primary_domain", "emails.0"). */
export function getPath(obj: unknown, path: string): unknown {
  let cur: unknown = obj
  for (const part of path.split('.')) {
    if (cur == null) return undefined
    cur = (cur as Record<string, unknown>)[part]
  }
  return cur
}

export const str = (v: unknown): string | null =>
  v == null || v === '' ? null : typeof v === 'string' ? v.trim() || null : typeof v === 'number' ? String(v) : null

/** "https://www.acme.com/about" → "acme.com" */
export function domainOf(v: unknown): string | null {
  const s = str(v)
  if (!s) return null
  return s.toLowerCase().replace(/^(https?:\/\/)?(www\.)?/, '').split(/[/?#]/)[0] || null
}
