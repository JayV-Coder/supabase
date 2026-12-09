# Supabase do Soren

O banco do Soren, projeto **`gllbvpxudusuluygmwvp`**. Repositório só do produto:
separado do Supabase do JayV (`exvsozyemolrjbjetqww`), que continua sendo do
jayv-coder (ver #127 do `Soren-Team/backend`).

| Schema       | De quem                              | Onde                                  |
|--------------|--------------------------------------|---------------------------------------|
| `public`     | dividido com o site: perfis, Organizações, membros, convites, papel de admin | exposto na API de dados |
| `soren`      | tabelas e helpers do produto         | fora da API de dados                  |
| `soren_read` | funções que o site chama direto no Supabase, com o RLS de quem chama | **único** schema do produto exposto na API de dados |

## Como o banco nasce

- **Uma baseline, não 271 migrações.** O projeto novo começa vazio, então
  `migrations/20261209120000_baseline.sql` traz o banco inteiro: os três schemas,
  tabelas, índices, políticas de RLS, funções, grants e comentários. As migrações
  seguintes nascem a partir dela, e migração aplicada não se edita: ajuste vira
  migração nova, com carimbo de data maior que a baseline.
- **Deploy é manual:** o workflow `Deploy` (aba Actions → Run workflow) roda
  `supabase db push` no projeto do `config.toml`. Push na `main` não publica
  nada. O PR mostra antes, no `Conferir migrations`, o que o deploy vai aplicar.
- **O tenant vem só do JWT** (`tenant_id` e `tenant_role`), emitido pelo Custom
  Access Token Hook em `soren.custom_access_token_hook`. O cliente nunca manda a
  Organização: as políticas leem a claim.

## O que se ajusta no painel, não em arquivo

Estas configurações são do projeto hospedado e ficam no painel da Supabase:

- **API de dados:** expor `public` e `soren_read`; **não** expor `soren`.
- **Realtime:** ligado nas tabelas do `soren` que o app assina (`connectors`,
  `incidents`, `diagnoses` e as demais que as migrações põem na publicação
  `supabase_realtime`).
- **Extensão `vector`** (pgvector) no schema `extensions`, e a extensão `pgcrypto`.
- **Auth:** Redirect URLs em `https://soren.dev/**`, templates de e-mail em
  `soren.dev` e o hook do JWT apontando para `soren.custom_access_token_hook`.
- **SAML** (plano Pro) para as Organizações que usam SSO.
- **Backups e PITR** conforme o plano contratado.

## Testes

`tests/` tem o pgTAP, que roda em `supabase test db` sobre um Postgres local com
as migrações aplicadas do zero. `tests/soren/` cobre o schema, o isolamento
multi-tenant (matriz por tabela e por Papel), o Storage dos logs crus e as
leituras de `soren_read`; `tests/helpers/tenancy.psql` cria as contas, as
Organizações e as claims do JWT de teste.
