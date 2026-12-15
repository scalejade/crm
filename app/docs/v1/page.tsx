import ReactMarkdown from 'react-markdown'
import remarkGfm from 'remark-gfm'
import { readDoc } from '@/lib/api-docs'

export const metadata = { title: 'Agent API v1 — CRM' }

export default async function ApiV1DocsPage() {
  const markdown = await readDoc('api-v1.md')
  return (
    <div className="p-6 max-w-4xl mx-auto pb-20">
      <div className="flex flex-wrap gap-2 mb-6 text-xs">
        <a href="/docs" className="border border-zinc-700 hover:border-zinc-500 text-zinc-400 hover:text-zinc-200 px-3 py-1.5 rounded-lg">← Legacy API</a>
        <a href="/api/v1/openapi" className="border border-zinc-700 hover:border-zinc-500 text-zinc-400 hover:text-zinc-200 px-3 py-1.5 rounded-lg">OpenAPI (YAML)</a>
        <a href="/api/v1/docs" className="border border-zinc-700 hover:border-zinc-500 text-zinc-400 hover:text-zinc-200 px-3 py-1.5 rounded-lg">Raw Markdown</a>
        <a href="/llms.txt" className="border border-zinc-700 hover:border-zinc-500 text-zinc-400 hover:text-zinc-200 px-3 py-1.5 rounded-lg">llms.txt</a>
      </div>
      <article className="text-zinc-300 text-sm leading-relaxed [&_h1]:text-3xl [&_h1]:font-bold [&_h1]:text-zinc-100 [&_h1]:mb-4 [&_h2]:text-xl [&_h2]:font-semibold [&_h2]:text-zinc-100 [&_h2]:mt-10 [&_h2]:mb-3 [&_h3]:font-semibold [&_h3]:text-zinc-200 [&_h3]:mt-6 [&_h3]:mb-2 [&_p]:mb-3 [&_ul]:list-disc [&_ul]:pl-5 [&_ul]:mb-3 [&_ol]:list-decimal [&_ol]:pl-5 [&_ol]:mb-3 [&_li]:mb-1 [&_code]:bg-zinc-800 [&_code]:px-1 [&_code]:rounded [&_code]:text-indigo-300 [&_code]:text-xs [&_pre]:bg-zinc-900 [&_pre]:border [&_pre]:border-zinc-800 [&_pre]:p-3 [&_pre]:rounded-lg [&_pre]:overflow-x-auto [&_pre]:mb-4 [&_pre_code]:bg-transparent [&_pre_code]:text-zinc-300 [&_a]:text-indigo-400 [&_a]:underline [&_strong]:text-zinc-100 [&_table]:w-full [&_table]:mb-4 [&_table]:text-xs [&_table]:border [&_table]:border-zinc-800 [&_th]:bg-zinc-900 [&_th]:text-left [&_th]:text-zinc-200 [&_th]:px-3 [&_th]:py-2 [&_th]:border-b [&_th]:border-zinc-800 [&_td]:px-3 [&_td]:py-2 [&_td]:border-b [&_td]:border-zinc-800 [&_td]:align-top">
        <ReactMarkdown remarkPlugins={[remarkGfm]}>{markdown}</ReactMarkdown>
      </article>
    </div>
  )
}
