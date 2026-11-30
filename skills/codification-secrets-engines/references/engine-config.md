# Engine configuration (CAP-011)

Provider `hashicorp/vault` 4.8.0. Import ids verified on a scratch Vault 2.2.2+ent (10 imported, 0 changed, re-plan exit 0).

| Engine | Resource | Import id | Notes |
|---|---|---|---|
| pki | `vault_pki_secret_backend_role` | `<m>/roles/<n>` | role settings only |
| pki | `vault_pki_secret_backend_config_urls` | `<m>/config/urls` | |
| pki | `vault_pki_secret_backend_config_issuers` | `<m>/config/issuers` | `ignore_changes = [default]`: Vault generates the issuer UUID, and a literal would break the ownership check |
| database | `vault_database_secret_backend_connection` | `<m>/config/<n>` | postgresql and mysql only; others are listed for manual review |
| database | `vault_database_secret_backend_role` | `<m>/roles/<n>` | password roles only |
| aws | `vault_aws_secret_backend` | `<m>` | owns the mount, so it replaces `vault_mount` when the mount has default settings |
| aws | `vault_aws_secret_backend_role` | `<m>/roles/<n>` | |
| transit | `vault_transit_secret_backend_key` | `<m>/keys/<n>` | metadata only; the `keys` map of versions is dropped |
| ssh | `vault_ssh_secret_backend_role` | `<m>/roles/<n>` | `config/ca` is never read |

## Pitfalls

- **Pool settings.** Vault omits `max_open_connections`, `max_idle_connections` and `max_connection_lifetime`
  when they are unset, but the provider defaults differ, so the generator always emits all three as numbers.
- **`password_authentication`** is not read back on import. It goes in `ignore_changes` with the password.
- **URL userinfo.** A `connection_url` with `user:pw@` (not a `{{` template) is a credential: Vault returns the
  password masked as `xxxxx`. It becomes a sensitive variable `<label>_connection_url`.
- **Provider panic.** Provider 4.8.0 panics ("interface {} is string, not json.Number") when Vault holds the
  pool settings as strings, which happens when they were written as `key=value` on the CLI. Written as JSON numbers
  they read back as numbers. The validation fixture writes them as JSON.
- **AWS.** `config/root` returns `access_key` in clear. Discovery masks it to `access_key_set`; the access and
  secret key are sensitive variables.
- **Exporter policy.** `+/config/*` also matches `sys/config/*`, so the policy denies `<prefix>sys/config/*`
  at four depths. The more specific `sys/config/ui/headers` grant still wins.
- Never read: PKI `config/ca`, `ca/pem`, transit `export/*`, SSH `public_key`, database `creds/*`.
