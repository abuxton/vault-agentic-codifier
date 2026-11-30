## Engine dispatch table

| Engine type | Requests | Notes |
|---|---|---|
| `kv` (version 2) | `GET /v1/<M>/config` | Keep `max_versions`, `cas_required`, `delete_version_after`. Never touch `data/` or `metadata/`. |
| `pki` | `GET /v1/<M>/config/urls`, `GET /v1/<M>/config/issuers`, `LIST /v1/<M>/roles` then `GET /v1/<M>/roles/<name>` | No `config/ca`, `/cert/*`, `/issuer/*/pem` or key export. Only the default issuer id is kept. |
| `database` | `LIST /v1/<M>/config` then `GET /v1/<M>/config/<name>`; `LIST /v1/<M>/roles` then `GET /v1/<M>/roles/<name>` | Keep `connection_url`, `username`, pool settings; drop any `password`. Never `creds/*`. |
| `aws` | `GET /v1/<M>/config/root`; `LIST /v1/<M>/roles` then `GET /v1/<M>/roles/<name>` | `access_key` is stored as `access_key_set` (true or false); never `secret_key`. |
| `azure`, `gcp` | `GET /v1/<M>/config/root` | Non-secret fields only; strip `credentials`, `client_secret`. Not codified yet. |
| `transit` | `LIST /v1/<M>/keys` then `GET /v1/<M>/keys/<name>` | Metadata only. Drop the `keys` map (key material/public keys). Never `export/*`. |
| `ssh` | `LIST /v1/<M>/roles` then `GET /v1/<M>/roles/<name>` | Never `config/ca` or `public_key`. |
| other | none | Capture mount metadata + tune only. Add to `coverage` with `resource_type: null` and a `fallback` note. |
