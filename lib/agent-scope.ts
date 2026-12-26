// What each token and restricted agent may call. No imports, so tests can load this file directly.
//
// Agents that are not listed keep the access they had. Daniel (delivery) and Victoria (finance
// and operations) get only what their job needs; everything else goes through the admin.

type Rule = readonly [method: string, path: RegExp]

const RESTRICTED: Record<string, readonly Rule[]> = {
  // A won deal's handoff, internal notes and his own delivery follow-ups.
  // The routes also check that the deal is won: see requireDeliveryDeal in lib/api-v1.ts.
  daniel: [
    ['GET', /^\/deals\/[^/]+\/context$/],
    ['POST', /^\/activities$/],
    ['GET', /^\/follow-ups$/],
    ['POST', /^\/follow-ups$/],
    ['PATCH', /^\/follow-ups\/[^/]+$/],
    ['GET', /^\/capabilities$/],
  ],
  // Provider usage and the list of her own tools. No leads, deals, reports or money.
  victoria: [
    ['GET', /^\/agent-tools\/usage$/],
    ['GET', /^\/agent-tools$/],
    ['GET', /^\/capabilities$/],
  ],
}

/** The Lark gateway relays approval decisions and nothing else. */
const LARK: readonly Rule[] = [['POST', /^\/approvals\/[^/]+\/decision$/]]

const matches = (rules: readonly Rule[], method: string, url: string) => {
  const path = new URL(url).pathname.replace(/^\/api\/v1/, '').replace(/\/+$/, '')
  return rules.some(([m, re]) => m === method && re.test(path))
}

export const isDelivery = (caller: { kind: string; actor: string }) => caller.kind === 'service' && caller.actor === 'daniel'
export const agentMayCall = (actor: string, method: string, url: string) =>
  !Object.hasOwn(RESTRICTED, actor) || matches(RESTRICTED[actor], method, url)
export const larkMayCall = (method: string, url: string) => matches(LARK, method, url)
