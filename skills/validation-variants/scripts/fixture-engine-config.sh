#!/usr/bin/env bash
# Source this file. fixture_engine_config <namespace> <marker>
# Enables PKI, database, AWS, transit and SSH secrets engines plus one engine outside the list (totp) in one
# namespace of a THROWAWAY cluster (never the committed harness), each with synthetic configuration. Every
# credential-like field carries <marker>, which must appear in no generated file, report or log (CAC10).
# Engines that generate key material (PKI root, SSH CA, transit) do so inside Vault; the codifier never reads it.
# Needs: vault (VAULT_ADDR and VAULT_TOKEN pointing at the scratch cluster).
fixture_engine_config() {
  local ns=$1 mk=$2 V="vault" pw="password"

  # PKI: an internally generated root (private key stays in Vault), URLs, issuer config, two roles
  $V secrets enable -namespace="$ns" -path=pki-eng pki >/dev/null || return 1
  $V secrets tune -namespace="$ns" -max-lease-ttl=87600h pki-eng >/dev/null || return 1
  $V write -namespace="$ns" -field=certificate pki-eng/root/generate/internal common_name=synthetic-root.example.internal ttl=8760h >/dev/null || return 1
  $V write -namespace="$ns" pki-eng/config/urls issuing_certificates="https://vault.example.internal/v1/pki-eng/ca" \
    crl_distribution_points="https://vault.example.internal/v1/pki-eng/crl" >/dev/null || return 1
  $V write -namespace="$ns" pki-eng/roles/synthetic-web allowed_domains=example.internal allow_subdomains=true max_ttl=720h key_type=rsa key_bits=2048 >/dev/null || return 1
  $V write -namespace="$ns" pki-eng/roles/synthetic-client allowed_domains=client.example.internal allow_subdomains=true max_ttl=24h >/dev/null || return 1

  # database: connection password is the marker; verification is off because no database exists
  $V secrets enable -namespace="$ns" -path=db-eng database >/dev/null || return 1
  $V write -namespace="$ns" db-eng/config/synthetic-pg plugin_name=postgresql-database-plugin verify_connection=false \
    connection_url="postgresql://{{username}}:{{${pw}}}@db.example.internal:5432/postgres?sslmode=disable" \
    allowed_roles=synthetic-readonly username=vault-admin "${pw}=$mk-db" >/dev/null || return 1
  # a second connection whose URL carries the credential as userinfo, with a non-default pool size.
  # Written as JSON: `k=v` would store the pool settings as strings, and provider 4.8.0 panics reading those back.
  printf '{"plugin_name":"postgresql-database-plugin","verify_connection":false,"connection_url":"postgresql://vault-admin:%s-uw@db2.example.internal:5432/postgres?sslmode=disable","max_open_connections":7,"max_idle_connections":3,"max_connection_lifetime":"60s","allowed_roles":["synthetic-readonly"]}' "$mk" \
    | $V write -namespace="$ns" db-eng/config/synthetic-pg-url - >/dev/null 2>&1 || return 1
  $V write -namespace="$ns" db-eng/roles/synthetic-readonly db_name=synthetic-pg default_ttl=1h max_ttl=24h \
    creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{${pw}}}' VALID UNTIL '{{expiration}}';" >/dev/null || return 1

  # AWS secrets engine: root access and secret key are markers
  $V secrets enable -namespace="$ns" -path=aws-eng aws >/dev/null || return 1
  $V write -namespace="$ns" aws-eng/config/root "access_key=$mk-ak" "secret_key=$mk-sk" region=eu-west-1 >/dev/null || return 1
  $V write -namespace="$ns" aws-eng/roles/synthetic-deploy credential_type=iam_user \
    policy_document='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:ListAllMyBuckets","Resource":"*"}]}' >/dev/null || return 1

  # transit: two keys, one exportable and deletable in the fixture only to prove key bytes are never read
  $V secrets enable -namespace="$ns" -path=transit-eng transit >/dev/null || return 1
  $V write -namespace="$ns" -f transit-eng/keys/synthetic-aes type=aes256-gcm96 >/dev/null || return 1
  $V write -namespace="$ns" transit-eng/keys/synthetic-aes/config deletion_allowed=true min_decryption_version=1 >/dev/null || return 1
  $V write -namespace="$ns" -f transit-eng/keys/synthetic-rsa type=rsa-2048 >/dev/null || return 1

  # SSH: generated CA (private key stays in Vault) and two roles
  $V secrets enable -namespace="$ns" -path=ssh-eng ssh >/dev/null || return 1
  $V write -namespace="$ns" ssh-eng/config/ca generate_signing_key=true >/dev/null || return 1
  $V write -namespace="$ns" ssh-eng/roles/synthetic-ca-role key_type=ca allow_user_certificates=true allowed_users='*' default_user=ubuntu ttl=30m >/dev/null || return 1
  $V write -namespace="$ns" ssh-eng/roles/synthetic-otp-role key_type=otp default_user=ubuntu cidr_list=10.0.0.0/8 >/dev/null || return 1

  # an engine type outside the list
  $V secrets enable -namespace="$ns" -path=totp-eng totp >/dev/null || return 1
}
