// Pilot prospecting profiles (docs/operator-guide.md). They are only ever created when an
// admin picks one in Settings → Integrations → Prospecting, and always paused.
// discovery_goal is a target, not a hard cap: the limit of three is stated in the notes too.

export interface PilotProfile {
  name: string
  status: 'paused'
  markets: string[]
  industries: string[]
  decision_makers: string[]
  services: string[]
  discovery_goal: number
  qualification_goal: number
  schedule_days: number[]
  schedule_time: string
  time_zone: string
  notes: string
}

const LIMIT = 'Stop after three results in total, even if more are available. Use free public sources only: no paid tools, no email or message sending.'

export const PILOT_PROFILES: PilotProfile[] = [
  {
    name: 'Pilot · Indonesian integrators', status: 'paused',
    markets: ['Indonesia'], industries: ['Systems integration', 'Software agencies'],
    decision_makers: ['CTO', 'Delivery Director', 'Head of Engineering'],
    services: ['data_integration', 'engineering_partnerships'],
    discovery_goal: 3, qualification_goal: 3, schedule_days: [1], schedule_time: '08:00', time_zone: 'Asia/Jakarta',
    notes: `${LIMIT} Each result needs public evidence of a specific work package the integrator must deliver. Exclude central bank work. Record research time, the approach route and why you rejected a candidate.`,
  },
  {
    name: 'Pilot · Overseas remote assignments', status: 'paused',
    markets: ['Singapore', 'Malaysia'], industries: ['Software agencies', 'Technology companies'],
    decision_makers: ['CTO', 'Founder', 'Head of Engineering'],
    services: ['data_integration', 'applied_ai'],
    discovery_goal: 3, qualification_goal: 3, schedule_days: [3], schedule_time: '08:00', time_zone: 'Asia/Jakarta',
    notes: `${LIMIT} Each result must allow remote delivery from Indonesia. Record time zone, submission rules, currency and payment method. Marketplace and tender submissions stay on the prescribed channel. Move to Australia and the US only after Singapore and Malaysia are reviewed.`,
  },
]
