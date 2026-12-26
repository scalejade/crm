// Quote economics. A missing input is reported, never treated as zero. No imports, so tests
// can load this file directly.

export interface EstimateInput {
  fee?: number | string | null
  delivery_hours?: number | string | null
  sales_hours?: number | string | null
  coordination_hours?: number | string | null
  /** Direct expenses, split so a marketplace fee is entered once. */
  platform_fees?: number | string | null
  other_expenses?: number | string | null
  /** Internal cost of one founder hour, in the same currency as the fee. */
  hourly_cost?: number | string | null
}

export interface EstimateResult {
  expenses: number | null
  hours: number | null
  /** Fee less direct expenses, before founder labour. */
  contribution: number | null
  contributionPerHour: number | null
  labour: number | null
  /** Contribution less founder hours at the internal hourly cost. */
  result: number | null
  /** Result after founder labour as a share of the fee (0.25 = 25%). */
  margin: number | null
  missing: string[]
}

const num = (v: unknown): number | null => {
  if (v === null || v === undefined || v === '') return null
  const n = Number(v)
  return Number.isFinite(n) ? n : null
}
const cents = (n: number) => Math.round(n * 100)
const all = (...v: (number | null)[]) => v.every(x => x !== null)

export function estimateResult(e: EstimateInput): EstimateResult {
  const fee = num(e.fee), platform = num(e.platform_fees), other = num(e.other_expenses), rate = num(e.hourly_cost)
  const parts = [num(e.delivery_hours), num(e.sales_hours), num(e.coordination_hours)]
  const missing = [
    fee === null && 'fee', platform === null && 'platform fees', other === null && 'other direct expenses',
    parts[0] === null && 'delivery hours', parts[1] === null && 'sales hours', parts[2] === null && 'coordination hours',
    rate === null && 'internal hourly cost',
  ].filter(Boolean) as string[]

  const expenses = all(platform, other) ? (cents(platform!) + cents(other!)) / 100 : null
  const hours = all(...parts) ? parts.reduce<number>((a, b) => a + cents(b!), 0) / 100 : null
  const contribution = all(fee, expenses) ? (cents(fee!) - cents(expenses!)) / 100 : null
  const labour = all(hours, rate) ? Math.round(hours! * cents(rate!)) / 100 : null
  const result = all(contribution, labour) ? (cents(contribution!) - cents(labour!)) / 100 : null
  return {
    expenses, hours, contribution, labour, result, missing,
    contributionPerHour: all(contribution, hours) && hours! > 0 ? Math.round(cents(contribution!) / hours!) / 100 : null,
    margin: all(result, fee) && fee! > 0 ? result! / fee! : null,
  }
}
