import { serviceKeys } from '@/lib/commercial'

/**
 * A profile's services as shared keys. Text nobody recognises is listed for review, and the
 * stored list is returned unchanged next to it when the two differ.
 */
export function profileServices(stored: string[] | null) {
  const { keys, review } = serviceKeys(stored)
  const same = !review.length && keys.length === (stored ?? []).length && keys.every((k, i) => k === stored![i])
  return { services: keys, services_to_review: review, ...(!same && { services_original: stored ?? [] }) }
}
