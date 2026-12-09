# Testes do Soren (schemas `soren`, `soren_read` e o `public` compartilhado)

Os testes pgTAP do Soren rodam em `supabase test db`, junto com a baseline
aplicada do zero. Usam o helper `../helpers/tenancy.psql` (usuários, Organizações
e as claims do JWT de teste).

| Arquivo | O que confere |
|---|---|
| `01_schema` | o schema, os helpers e as funções de tenancy existem e leem o JWT |
| `02_tenancy_rls` | o RLS de `soren.tenants`: cada um vê só a própria Organização, e ação administrativa pede MFA |
| `31_isolation_matrix` | matriz de isolamento: cada Papel da Organização A tenta ler, escrever, alterar e apagar dados da B em todas as tabelas de tenant |
| `32_storage_isolation` | os logs crus no Storage ficam na pasta da Organização, sem vazamento entre tenants |
| `43_read_schema` | `soren_read` só tem o que o site precisa, e sempre com o RLS de quem chama |
| `45_require_mfa` | MFA obrigatório nas ações administrativas |

Cada teste abre uma transação e termina em `rollback`: o banco fica como estava.
