# Soren Supabase (dev/QA)

The Soren database, project **`gllbvpxudusuluygmwvp`**, which is the **dev/QA**
environment: the project the team uses for tests. It is **not production**;
production will be a separate Supabase project, still to be created, and the two
are swapped by configuration alone.

Product-only repository: apart from the JayV Supabase
(`exvsozyemolrjbjetqww`), which is in production, belongs to jayv-coder and is
never touched from here (see #127 in `Soren-Team/backend`).

| Schema       | Owner                                | Reach                                 |
|--------------|--------------------------------------|---------------------------------------|
| `public`     | shared with the site: profiles, Organizations, members, invites, admin role | exposed in the data API |
| `soren`      | product tables and helpers           | out of the data API                   |
| `soren_read` | functions the site calls straight on Supabase, with the caller's RLS | the **only** product schema exposed in the data API |

## How the database is born

- **One baseline, not 271 migrations.** The new project starts empty, so
  `migrations/20261209120000_baseline.sql` brings the whole database: the three
  schemas, tables, indexes, RLS policies, functions, grants and comments. Later
  migrations start from it, and an applied migration is never edited: a fix
  becomes a new migration with a later timestamp than the baseline.
- **Deploy is manual:** the `Deploy` workflow (Actions tab → Run workflow) runs
  `supabase db push` on the project in `config.toml`, which today is **dev/QA**.
  A push to `main` publishes nothing. Before that, `Check migrations` shows in
  the PR what the deploy would apply.
- **The tenant comes only from the JWT** (`tenant_id` and `tenant_role`), issued
  by the Custom Access Token Hook at `soren.custom_access_token_hook`. The client
  never sends the Organization: the policies read the claim.

## What is set in the dashboard, not in a file

These settings belong to the hosted project and live in the Supabase dashboard,
in the dev/QA project:

- **Data API:** expose `public` and `soren_read`; do **not** expose `soren`.
- **Realtime:** the feature has to be on in the project, but the table list lives in
  code: the baseline puts `soren.incidents` in the `supabase_realtime`
  publication where that publication exists, and that is the only table the site
  listens to today. A new subscribed table needs a migration, not a click.
- **`vector` extension** (pgvector) in the `extensions` schema, plus `pgcrypto`.
- **Auth:** Redirect URLs on `https://soren.dev/**`, email templates on
  `soren.dev`, and the JWT hook pointing at `soren.custom_access_token_hook`.
- **SAML** (Pro plan) for the Organizations that use SSO.
- **Backups and PITR** according to the plan.

## Tests

`tests/` holds the pgTAP suite, which runs in `supabase test db` against a local
Postgres with the migrations applied from zero. `tests/soren/` covers the schema,
multi-tenant isolation (matrix per table and per Role), the raw log Storage and
the `soren_read` reads; `tests/helpers/tenancy.psql` creates the accounts, the
Organizations and the test JWT claims.

## English rule

Everything in this repository is in English: code, comments, test descriptions,
documentation, file and folder names, workflow and job names. Only the i18n
files stay in pt-BR and en.

`scripts/check-english.mjs` is the team gate (#137): it reads the lines a pull
request adds and fails on Portuguese in a comment, a string, an identifier, a
document or a path. It is a copy of the site repository version, the team
standard (`Soren-Team/site`, `scripts/check-english.mjs`, branch
`chore/english-only` until that PR merges). To refresh the copy:

```bash
curl -fsSL https://raw.githubusercontent.com/Soren-Team/site/main/scripts/check-english.mjs \
  -o scripts/check-english.mjs
```

Local use:

```bash
node scripts/check-english.mjs                       # the lines of this branch
node scripts/check-english.mjs --base origin/main     # against another base
node scripts/check-english.mjs --all                  # the whole tree
```

Data, not code, stays in Portuguese without a marker:

- the text the database returns to the user: `raise exception` messages,
  `COMMENT ON` descriptions and the seeded rows (the 12 rules). The API hands
  those straight to the site, which shows them;
- fixture values inside a test.

In a migration the gate reads only the comments and the names, because what a
migration inserts is data. `--all` in this repository therefore reports about 36
findings, all of them comments that still have to be translated. The gate in CI
is the diff only, so the debt already there does not stop anyone, and a line that
must carry Portuguese prose can opt out with the `english-ok` marker.
