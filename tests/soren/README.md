# Soren tests (schemas `soren`, `soren_read` and the shared `public`)

The Soren pgTAP tests run in `supabase test db`, on top of the baseline applied
from zero. They use the `../helpers/tenancy.psql` helper (test users,
Organizations and JWT claims).

| File | What it checks |
|---|---|
| `01_schema` | the schema, the helpers and the tenancy functions exist and read the JWT |
| `02_tenancy_rls` | the RLS of `soren.tenants`: each one sees only its own Organization, and an admin action asks for MFA |
| `31_isolation_matrix` | isolation matrix: every Role of Organization A tries to read, write, update and delete data of B across every tenant table |
| `32_storage_isolation` | the raw logs in Storage stay in the Organization folder, with no leak between tenants |
| `43_read_schema` | `soren_read` holds only what the site needs, always with the caller's RLS |
| `45_require_mfa` | MFA required on admin actions |

Each test opens a transaction and ends in `rollback`: the database stays as it was.
