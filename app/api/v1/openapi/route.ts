import { readDoc } from '@/lib/api-docs'

export const dynamic = 'force-static'

/** The machine-readable v1 contract (OpenAPI 3.1, YAML). Public: contains no secrets. */
export async function GET() {
  return new Response(await readDoc('openapi-v1.yaml'), {
    headers: { 'content-type': 'application/yaml; charset=utf-8' },
  })
}
