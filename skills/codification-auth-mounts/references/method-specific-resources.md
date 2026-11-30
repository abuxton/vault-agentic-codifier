# Method-specific resources by auth type

Loaded from `SKILL.md` step 2. Provider `hashicorp/vault` 4.8.0. Import ids are relative to the provider's namespace alias.

| Auth type | Resources | Import id | Notes |
|---|---|---|---|
| `approle` | `vault_approle_auth_backend_role` per role | `auth/<p>/role/<name>` | Never emit `role_id` or `secret_id`. |
| `oidc`, `jwt` | `vault_jwt_auth_backend`, `vault_jwt_auth_backend_role` | `<p>`, `auth/<p>/role/<name>` | `oidc_client_secret` becomes a sensitive variable. `admin` namespace mounts belong to `codification-admin-config`. |
| `ldap` | `vault_ldap_auth_backend` (owns the mount, so no `vault_auth_backend`), `vault_ldap_auth_backend_group`, `vault_ldap_auth_backend_user` | `auth/<p>`, `auth/<p>/groups/<name>`, `auth/<p>/users/<name>` | `bindpass` becomes a sensitive variable; `ignore_changes = [bindpass, disable_remount]`; `max_page_size` is always emitted, even at 0. |
| `kubernetes` | `vault_kubernetes_auth_backend_config`, `vault_kubernetes_auth_backend_role` | `auth/<p>/config`, `auth/<p>/role/<name>` | `token_reviewer_jwt` becomes a sensitive variable, ignored after import. |
| `aws` | `vault_aws_auth_backend_client`, `vault_aws_auth_backend_role` | `auth/<p>/config/client`, `auth/<p>/role/<name>` | Vault returns singular `bound_*` names; the provider takes plurals. `resolve_aws_unique_ids` is kept when `false` (test it with `== false`; `false // true` yields `true`). `access_key`, `secret_key` and `iam_server_id_header_value` become sensitive variables, ignored after import. |
| `cert` | `vault_auth_backend` only | `<p>` | `vault_cert_auth_backend_role` has no importer in 4.8.0. Cert roles are listed in `coverage.md` as review manually. |
| `token` | `vault_token_auth_backend_role` per role | `auth/token/roles/<name>` | The `token/` mount is not in `sys/auth`; roles come from `auth/token/roles`. Never emit the mount or `vault_token`. |
| other | `vault_auth_backend` plus a documented `vault_generic_endpoint` fallback | none | Listed in `coverage.md` as review manually. |

Every credential argument is a `variable` with `sensitive = true` and no default, named `<label>_<field>`.
