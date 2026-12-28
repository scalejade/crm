This is a [Next.js](https://nextjs.org) project bootstrapped with [`create-next-app`](https://nextjs.org/docs/app/api-reference/cli/create-next-app).

## Getting Started

First, run the development server:

```bash
npm run dev
# or
yarn dev
# or
pnpm dev
# or
bun dev
```

Open [http://localhost:3000](http://localhost:3000) with your browser to see the result.

You can start editing the page by modifying `app/page.tsx`. The page auto-updates as you edit the file.

This project uses [`next/font`](https://nextjs.org/docs/app/building-your-application/optimizing/fonts) to automatically optimize and load [Geist](https://vercel.com/font), a new font family for Vercel.

## CRM guides

- [Operator guide](docs/operator-guide.md): the first pilot, daily sales work, and recording money and hours
- [Rollout](docs/rollout-2027.md): backup, database upgrade, deployment and going back
- [Agent API](docs/api-v1.md)

A new database runs `supabase/setup.sql`. An existing one runs the files in `supabase/upgrades/` in number order. After running an older file again, run all later ones again too.

## Tests

```bash
npm test
```

The tests use an in-memory Postgres that is installed in `tests/`. They never connect to Supabase.

`tests/contract-check.mjs` compares a running CRM with the published examples in `docs/contract-fixtures.json`. It creates records, so it
accepts only a local address. Use an empty, disposable database.

`node tests/local-crm.mjs` builds this app from a copy without `.env` files and runs it on fictional data in memory, on 127.0.0.1 only. The agent
service's `npm run dry-run` uses it to play three working weeks of outreach through both systems.

## Learn More

To learn more about Next.js, take a look at the following resources:

- [Next.js Documentation](https://nextjs.org/docs) - learn about Next.js features and API.
- [Learn Next.js](https://nextjs.org/learn) - an interactive Next.js tutorial.

You can check out [the Next.js GitHub repository](https://github.com/vercel/next.js) - your feedback and contributions are welcome!

## Deploy on Vercel

The easiest way to deploy your Next.js app is to use the [Vercel Platform](https://vercel.com/new?utm_medium=default-template&filter=next.js&utm_source=create-next-app&utm_campaign=create-next-app-readme) from the creators of Next.js.

Check out our [Next.js deployment documentation](https://nextjs.org/docs/app/building-your-application/deploying) for more details.
