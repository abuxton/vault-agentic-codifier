#!/usr/bin/env bash
# discovery-auth-mounts (TASK-010, extended by TASK-S05). Writes $RAW/<ns>/auth_mounts.json.
# NEVER reads role-id, secret-id or secret-id-accessor endpoints.
# Per mount type it also reads the method configuration and its roles, groups or users (CAP-010):
#   approle    roles                       ldap   config, groups, users
#   kubernetes config, roles               aws    config/client, roles
#   jwt, oidc  config, roles               cert   role names only (the provider cannot import cert roles)
# Plus the token/ roles of the namespace (token_roles). Secret-bearing fields are removed before anything
# reaches disk; access_key and iam_server_id_header_value become access_key_set and iam_server_id_header_set.
. "$(dirname "$0")/lib.sh"

# Fields that never reach disk. token_reviewer_jwt_set (a bool) is kept; the JWT itself is not returned by Vault.
read -r -d '' CFGMASK <<'JQ' || true
. as $c
| del(.bindpass, .client_secret, .oidc_client_secret, .token_reviewer_jwt, .secret_key, .access_key,
      .iam_server_id_header_value, .client_tls_key, .password, .provider_config, .jwks_pairs, .private_key)
| . + (if ($c|has("access_key")) then {access_key_set: (($c.access_key // "") != ""),
                                        iam_server_id_header_set: (($c.iam_server_id_header_value // "") != "")} else {} end)
JQ

# items <ns> <auth-path> <segment> <jq-filter>: JSON array of {name} + .data for each key of LIST auth/<path>/<segment>
items() {
  : > "$TMP/items.nd"
  vget LIST "$1" "auth/$2/$3" | jq -r '.data.keys[]?' | LC_ALL=C sort | while IFS= read -r n; do
    vget GET "$1" "auth/$2/$3/$(enc "$n")" | jq -S -c --arg n "$n" "(.data // {}) | $4 | {name:\$n} + ." >> "$TMP/items.nd"
  done
  jq -s -c '.' "$TMP/items.nd"
}

all_namespaces | while IFS= read -r ns; do
  d=$(ns_dir "$ns"); mkdir -p "$d"
  : > "$TMP/mounts.nd"
  list=$(vget GET "$ns" sys/auth | jq -c '.data // {}')
  echo "$list" | jq -r 'to_entries[] | select(.key != "token/" and (.value|type=="object")) | .key' \
    | LC_ALL=C sort | while IFS= read -r key; do
      p=${key%/}
      meta=$(echo "$list" | jq -c --arg k "$key" '.[$k] | {path:($k|rtrimstr("/")),type,accessor,description,local,seal_wrap}')
      tune=$(vget GET "$ns" "sys/auth/$p/tune" | jq -S -c '.data // {} | {default_lease_ttl,max_lease_ttl,token_type,listing_visibility,audit_non_hmac_request_keys,audit_non_hmac_response_keys,passthrough_request_headers,allowed_response_headers}')
      type=$(echo "$meta" | jq -r .type)
      roles='[]'; groups='[]'; users='[]'; certs='[]'; cfg='{}'; unsupported=false
      case "$type" in
        approle)
          : > "$TMP/roles.nd"
          vget LIST "$ns" "auth/$p/role" | jq -r '.data.keys[]?' | LC_ALL=C sort | while IFS= read -r r; do
            vget GET "$ns" "auth/$p/role/$(enc "$r")" | jq -S -c --arg n "$r" \
              '.data | {name:$n,bind_secret_id,local_secret_ids,secret_id_bound_cidrs,secret_id_num_uses,secret_id_ttl,token_bound_cidrs,token_explicit_max_ttl,token_max_ttl,token_no_default_policy,token_num_uses,token_period,token_policies,token_ttl,token_type}' >> "$TMP/roles.nd"
          done
          roles=$(jq -s -c '.' "$TMP/roles.nd") ;;
        ldap)
          cfg=$(vget GET "$ns" "auth/$p/config" | jq -S -c ".data // {} | $CFGMASK")
          groups=$(items "$ns" "$p" groups .); users=$(items "$ns" "$p" users .) ;;
        kubernetes|jwt|oidc)
          cfg=$(vget GET "$ns" "auth/$p/config" | jq -S -c ".data // {} | $CFGMASK")
          roles=$(items "$ns" "$p" role .) ;;
        aws)
          cfg=$(vget GET "$ns" "auth/$p/config/client" | jq -S -c ".data // {} | $CFGMASK")
          roles=$(items "$ns" "$p" role 'del(.role_id)') ;;
        cert)
          certs=$(vget LIST "$ns" "auth/$p/certs" | jq -S -c '[.data.keys[]?] | sort') ;;
        *) unsupported=true ;;
      esac
      jq -n -S -c --argjson m "$meta" --argjson t "$tune" --argjson r "$roles" --argjson g "$groups" --argjson us "$users" \
        --argjson ce "$certs" --argjson c "$cfg" --argjson u "$unsupported" \
        '$m + {tune:$t,roles:$r,groups:$g,users:$us,cert_roles:$ce,config:$c,unsupported:$u}' >> "$TMP/mounts.nd"
    done
  troles=$(items "$ns" token roles .)
  jq -s -S --argjson tr "$troles" '{mounts: sort_by(.path), token_roles: $tr}' "$TMP/mounts.nd" > "$d/auth_mounts.json"
done
