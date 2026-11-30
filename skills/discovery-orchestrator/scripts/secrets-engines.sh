#!/usr/bin/env bash
# discovery-secrets-engines (TASK-011, extended by TASK-S06). Writes $RAW/<ns>/secrets_engines.json.
# Reads mount config only; NEVER <mount>/data/* or <mount>/metadata/*.
# Per engine type it also reads configuration and roles (CAP-011), never key material:
#   pki       config/urls, config/issuers, roles      (no CA, no issuers' PEM, no certs, no keys)
#   database  config/<conn> (connection_url, username and plugin; the password is never returned), roles
#   aws       config/root (access_key becomes access_key_set), roles
#   transit   keys/<name> metadata (type, deletion_allowed, min_*_version); the `keys` version map is dropped
#   ssh       roles (the CA public key is dropped)
# Anything else keeps mount metadata only. Secret-bearing fields are removed before anything reaches disk.
. "$(dirname "$0")/lib.sh"

# Fields that never reach disk. access_key is replaced by access_key_set.
read -r -d '' ENGMASK <<'JQ' || true
. as $c
| del(.password, .secret_key, .access_key, .private_key, .keys, .public_key, .certificate, .ca_chain, .issuing_ca,
      .pem_bundle, .token, .service_account_json, .tls_certificate_key, .client_secret)
| . + (if ($c|has("access_key")) then {access_key_set: (($c.access_key // "") != "")} else {} end)
JQ

# items <ns> <mount> <segment> <jq-filter>: JSON array of {name} + .data for each key of LIST <mount>/<segment>
items() {
  : > "$TMP/items.nd"
  vget LIST "$1" "$2/$3" | jq -r '.data.keys[]?' | LC_ALL=C sort | while IFS= read -r n; do
    vget GET "$1" "$2/$3/$(enc "$n")" | jq -S -c --arg n "$n" "(.data // {}) | $4 | {name:\$n} + ." >> "$TMP/items.nd"
  done
  jq -s -c '.' "$TMP/items.nd"
}

all_namespaces | while IFS= read -r ns; do
  d=$(ns_dir "$ns"); mkdir -p "$d"
  : > "$TMP/sm.nd"
  mounts=$(vget GET "$ns" sys/mounts | jq -c '.data // {}')
  echo "$mounts" | jq -r 'to_entries[] | select(.value|type=="object") | "\(.key)\t\(.value.type)"' \
    | LC_ALL=C sort | while IFS="$(printf '\t')" read -r key type; do
      case "$key" in sys/|identity/|cubbyhole/|token/) continue;; esac
      case "$type" in agent_registry|ns_agent_registry|system|identity|cubbyhole|ns_system|ns_identity|ns_cubbyhole) continue;; esac
      m=${key%/}
      meta=$(echo "$mounts" | jq -c --arg k "$key" '.[$k] | {path:$k,type,description,accessor,local,seal_wrap,options}')
      tune=$(vget GET "$ns" "sys/mounts/$m/tune" | jq -S -c '.data // {} | {default_lease_ttl,max_lease_ttl,listing_visibility,audit_non_hmac_request_keys,audit_non_hmac_response_keys,passthrough_request_headers,allowed_response_headers}')
      cfg=null
      if [ "$type" = kv ] && [ "$(echo "$meta" | jq -r '.options.version // ""')" = 2 ]; then
        cfg=$(vget GET "$ns" "$m/config" | jq -S -c '.data // null | if .==null then null else {max_versions,cas_required,delete_version_after} end')
      fi
      case "$type" in
        pki)
          urls=$(vget GET "$ns" "$m/config/urls" | jq -S -c '.data // {} | {issuing_certificates,crl_distribution_points,ocsp_servers,enable_templating}')
          iss=$(vget GET "$ns" "$m/config/issuers" | jq -S -c '.data // {} | {default,default_follows_latest_issuer}')
          roles=$(items "$ns" "$m" roles .)
          cfg=$(jq -n -S -c --argjson u "$urls" --argjson i "$iss" --argjson r "$roles" '{urls:$u,issuers:$i,roles:$r}') ;;
        database)
          : > "$TMP/conn.nd"
          vget LIST "$ns" "$m/config" | jq -r '.data.keys[]?' | LC_ALL=C sort | while IFS= read -r c; do
            vget GET "$ns" "$m/config/$(enc "$c")" | jq -S -c --arg n "$c" "(.data // {}) | {name:\$n, plugin_name, allowed_roles, verify_connection, root_rotation_statements, password_policy,
              connection_details: ((.connection_details // {}) | $ENGMASK)}" >> "$TMP/conn.nd"
          done
          conns=$(jq -s -c '.' "$TMP/conn.nd"); roles=$(items "$ns" "$m" roles .)
          cfg=$(jq -n -S -c --argjson c "$conns" --argjson r "$roles" '{connections:$c,roles:$r}') ;;
        aws)
          root=$(vget GET "$ns" "$m/config/root" | jq -S -c ".data // {} | $ENGMASK | {region,iam_endpoint,sts_endpoint,max_retries,username_template,access_key_set}")
          roles=$(items "$ns" "$m" roles .)
          cfg=$(jq -n -S -c --argjson c "$root" --argjson r "$roles" '{root:$c,roles:$r}') ;;
        transit)
          keys=$(items "$ns" "$m" keys '{type,deletion_allowed,min_decryption_version,min_encryption_version,exportable,derived,allow_plaintext_backup,auto_rotate_period,latest_version}')
          cfg=$(jq -n -S -c --argjson k "$keys" '{keys:$k}') ;;
        ssh)
          roles=$(items "$ns" "$m" roles .)
          cfg=$(jq -n -S -c --argjson r "$roles" '{roles:$r}') ;;
      esac
      jq -n -S -c --argjson m "$meta" --argjson t "$tune" --argjson c "$cfg" '$m + {tune:$t,engine_config:$c}' >> "$TMP/sm.nd"
    done
  jq -s -S '{mounts: sort_by(.path)}
    + {coverage: (sort_by(.path) | map({path,type,
        fallback: (if .type=="kv" then null else "mount metadata only" end),
        resource_type: (if .type=="kv" then "vault_mount + vault_kv_secret_backend_v2" else null end)}))}' \
    "$TMP/sm.nd" > "$d/secrets_engines.json"
done
