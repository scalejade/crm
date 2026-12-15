import { readDoc } from '@/lib/api-docs'

export const dynamic = 'force-static'

/** The v1 integration guide as Markdown, for AI agents and other tools. Public: contains no secrets. */
export async function GET() {
  return new Response(await readDoc('api-v1.md'), {
    headers: { 'content-type': 'text/markdown; charset=utf-8' },
  })
}
