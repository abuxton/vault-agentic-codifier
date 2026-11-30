## Discovery flow

```
[Start Auth Mount Discovery]
       │
       ▼
[1. Load Namespaces: Root ("") + entries from namespaces.json]
       │
       ▼
[2. For each namespace (set X-Vault-Namespace)]
       ├──► [GET /v1/sys/auth (List all mounts)]
       │       │
       │       ▼
       │    [Filter out 'token/' mount]
       │       │
       │       ▼
       │    [For each mount path]
       │       ├──► [GET /v1/sys/auth/<path>/tune (TTL / tuning)]
       │       └──► [Read Method-Specific Config]
       │               ├── approle: LIST roles + GET role/<name> (NO role-id/secret-id)
       │               ├── oidc/jwt: GET config + LIST roles + GET role/<name>
       │               ├── ldap: GET config (strip bindpass) + LIST/GET groups + LIST/GET users
       │               ├── kubernetes: GET config + LIST roles + GET role/<name>
       │               ├── aws: GET config/client + LIST roles + GET role/<name>
       │               ├── cert: LIST certs (names only; the provider cannot import cert roles)
       │               └── fallback: Mark unhandled types as "unsupported"
       │
       ▼
[3. Write discovered_terraform/raw/<namespace>/auth_mounts.json via jq -S]
       │
       ▼
[4. Record coverage into coverage.json & non-200s into run_report.jsonl]
```
