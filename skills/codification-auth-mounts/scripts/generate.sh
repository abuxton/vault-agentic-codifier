#!/usr/bin/env bash
# codification-auth-mounts (TASK-018, extended by TASK-S05 / CAP-010)
#   generate.sh [raw-dir] [out-root]
# Reads <raw>/<ns>/auth_mounts.json for the root namespace and every namespace in <raw>/namespaces.json
# and writes under <out-root>:
#   admin/<ns>_auth_mounts.tf, admin/imports_auth_mounts.tf    root and `admin` mounts
#   seed/<ns>_auth_mounts.tf,  seed/imports_auth_mounts.tf     tenant mounts
#   auth-mounts/coverage.md
# Fully codified: approle (+roles); kubernetes (config, roles); aws (client, roles); ldap (the mount is
# vault_ldap_auth_backend; groups, users); jwt and oidc outside the `admin` namespace (the mount is
# vault_jwt_auth_backend; roles); and the token/ roles of every namespace. cert gets the backend only
# (provider 4.8.0 cannot import cert roles). Every other type gets vault_auth_backend only; coverage.md
# lists what was not codified. role_id, secret_id and every credential field are never written: bindpass,
# oidc_client_secret, token_reviewer_jwt, the AWS keys and the header value become sensitive variables
# with no default (CAC10).
# Import IDs (task-006-decision.md, task-s01-decision.md section 6): backend = bare path;
# role = auth/<path>/role/<name>; ldap group, user = auth/<path>/groups|users/<name>;
# kubernetes config = auth/<path>/config; aws client = auth/<path>/config/client;
# token role = auth/token/roles/<name>.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
RAW=${1:-discovered_terraform/raw}
OUT=${2:-discovered_terraform/terraform}
TF=${TERRAFORM:-terraform}
DOC=https://registry.terraform.io/providers/hashicorp/vault/4.8.0/docs/resources
scaffold=$here/../../vault-codifier-conventions/scripts/scaffold-layer.sh
{ test -s "$RAW/namespaces.json" && jq -e 'type=="array"' "$RAW/namespaces.json" >/dev/null; } \
  || { echo "STOP: $RAW/namespaces.json missing or invalid" >&2; exit 2; }

dir_of() { if [ -z "$1" ]; then echo "$RAW/root"; else echo "$RAW/$1"; fi; }
nss=$( { echo ""; jq -r '.[] | select(.path != "" and .path != "root") | .path' "$RAW/namespaces.json"; } )

read -r -d '' LIB <<'JQ' || true
def lbl: ascii_downcase | gsub("[/+. -]+";"_") | gsub("_+";"_") | sub("^_";"") | sub("_$";"")
         | if test("^[0-9]") then "r_"+. else . end | if .=="" then "_empty" else . end;
def nsjoin($ns; $x): if $ns == "" then $x else $ns + "/" + $x end;
def refs($pmap): ((. // []) | sort | map(if $pmap[.] then {ref:$pmap[.]} else {lit:.} end));
def splitcsv: if type == "array" then . elif type == "string" then split(",") else [] end | map(select(. != "")) | sort;
JQ

# ---- load: one record per mount (roles, groups, users nested) and one per token role ----
ALL='[]'; TOK='[]'
while IFS= read -r ns; do
  d=$(dir_of "$ns")
  [ -s "$d/auth_mounts.json" ] || { echo "STOP: $d/auth_mounts.json missing" >&2; exit 2; }
  jq -e '.mounts|type=="array"' "$d/auth_mounts.json" >/dev/null || { echo "STOP: $d/auth_mounts.json unreadable" >&2; exit 2; }
  # credential guard on exact key names (secret_id_ttl, bind_secret_id, token_reviewer_jwt_set etc. are configuration)
  if jq -e '[.. | objects | keys[] | select(. == "role_id" or . == "secret_id" or . == "secret_id_accessor")] | length > 0' "$d/auth_mounts.json" >/dev/null; then
    echo "STOP: $d/auth_mounts.json contains a role_id/secret_id field (value not printed)" >&2; exit 2
  fi
  if jq -e '[.mounts[].config? | objects | to_entries[]
             | select((.key|IN("bindpass","client_secret","oidc_client_secret","token_reviewer_jwt","secret_key","access_key","iam_server_id_header_value","client_tls_key","password","private_key"))
                      and (.value|type=="string") and .value != "" and .value != "REDACTED")] | length > 0' "$d/auth_mounts.json" >/dev/null; then
    echo "STOP: $d/auth_mounts.json holds an unmasked credential in a method configuration (value not printed)" >&2; exit 2
  fi
  case "$ns" in ""|admin) layer=admin ;; *) layer=seed ;; esac
  pols='[]'; [ -s "$d/policies.json" ] && pols=$(cat "$d/policies.json")
  ALL=$(echo "$ALL" | jq -c --slurpfile m "$d/auth_mounts.json" --argjson pols "$pols" --arg ns "$ns" --arg layer "$layer" "$LIB"'
    ($pols | map({key:.name, value:(nsjoin($ns; .name)|lbl)}) | from_entries) as $pmap
    | . + [ $m[0].mounts[]
        | select(.path != "token" and .path != "token/")
        | select(($ns != "admin") or ((.type | IN("oidc","jwt","ldap")) | not))   # owned by codification-admin-config
        | (.path|sub("/$";"")) as $p
        | {ns:$ns, layer:$layer, nsl:(if $ns=="" then "root" else ($ns|lbl) end), p:$p,
           label:(nsjoin($ns;$p)|lbl), type:.type, description:(.description // ""),
           local:(.local // false), tune:(.tune // {}),
           config:((.config // {}) + {pols:((.config.token_policies // []) | refs($pmap))}),
           cert_roles:(.cert_roles // []),
           roles:[ (.roles // [])[] | . + {
               rlabel:(nsjoin($ns; $p + "/" + .name)|lbl),
               pols:((.token_policies // []) | refs($pmap)) } ],
           groups:[ (.groups // [])[] | . + {
               rlabel:(nsjoin($ns; $p + "/group/" + .name)|lbl), pols:((.policies // []) | refs($pmap)) } ],
           users:[ (.users // [])[] | . + {
               rlabel:(nsjoin($ns; $p + "/user/" + .name)|lbl), pols:((.policies // []) | refs($pmap)),
               grps:((.groups // []) | splitcsv) } ] } ]')
  TOK=$(echo "$TOK" | jq -c --slurpfile m "$d/auth_mounts.json" --argjson pols "$pols" --arg ns "$ns" --arg layer "$layer" "$LIB"'
    ($pols | map({key:.name, value:(nsjoin($ns; .name)|lbl)}) | from_entries) as $pmap
    | . + [ ($m[0].token_roles // [])[]
        | {ns:$ns, layer:$layer, nsl:(if $ns=="" then "root" else ($ns|lbl) end), name:.name,
           label:(nsjoin($ns; "token/" + .name)|lbl)} + .
        + {allowed:((.allowed_policies // []) | refs($pmap)), disallowed:((.disallowed_policies // []) | refs($pmap)),
           pols:((.token_policies // []) | refs($pmap))} ]')
done <<< "$nss"

echo "$ALL" "$TOK" | jq -s -e '
  ( .[0] | [ .[] | . as $m | {layer:$m.layer, label:$m.label, id:($m.ns+"/"+$m.p)},
             ($m.roles[], $m.groups[], $m.users[] | {layer:$m.layer, label:.rlabel, id:($m.ns+"/"+$m.p+"/"+.name)}) ] )
  + ( .[1] | [ .[] | {layer:.layer, label:.label, id:(.ns+"/token/"+.name)} ] )
  | group_by([.layer,.label]) | map(select(length>1)|map(.id)) | length == 0' >/dev/null \
  || { echo "STOP: duplicate label within a layer" >&2; exit 2; }

hdr() { printf '# Generated by vault-brownfield-codifier\n# Capability: auth-mounts\n# Doc ref: %s/%s\n# Namespace: %s\n\n' "$DOC" "$1" "$2"; }

# ---- shared jq helpers ----------------------------------------------------------------------
read -r -d '' HELP <<'JQ' || true
def prov: if $ns != "" then "  provider = vault.\($alias)\n" else "" end;
def s($k; $v): if ($v // "") != "" then "  \($k) = \($v|tojson)\n" else "" end;
def l($k; $v): if ($v // []) | length > 0 then "  \($k) = \($v|sort|tojson)\n" else "" end;
def lu($k; $v): if ($v // []) | length > 0 then "  \($k) = \($v|tojson)\n" else "" end;
def num($k; $v): if ($v // 0) > 0 then "  \($k) = \($v)\n" else "" end;
def bt($k; $v): if $v == true then "  \($k) = true\n" else "" end;
def refl($a): "[" + ($a | map(if .ref then "vault_policy.\(.ref).name" else (.lit|tojson) end) | join(", ")) + "]";
def var($name; $what): "variable \"\($name)\" {\n  description = \($what|tojson)\n  type        = string\n  sensitive   = true\n}\n\n";
def lc($x; $why): "\n  # \($why)\n  lifecycle {\n    ignore_changes = [\($x)]\n  }\n";
def tok($r):
    (if ($r.pols|length) > 0 then "  token_policies = " + refl($r.pols) + "\n" else "" end)
  + num("token_ttl"; $r.token_ttl) + num("token_max_ttl"; $r.token_max_ttl)
  + num("token_explicit_max_ttl"; $r.token_explicit_max_ttl) + num("token_period"; $r.token_period)
  + num("token_num_uses"; $r.token_num_uses)
  + (if $r.token_no_default_policy == true then "  token_no_default_policy = true\n" else "" end)
  + (if ($r.token_type // "default") != "default" then "  token_type = \($r.token_type|tojson)\n" else "" end)
  + (if ($r.token_bound_cidrs // []) | length > 0 then "  token_bound_cidrs = \($r.token_bound_cidrs|sort|tojson)\n" else "" end);
def mtype($m): if $m.type == "ldap" then "vault_ldap_auth_backend"
               elif ($m.type | IN("jwt","oidc")) then "vault_jwt_auth_backend" else "vault_auth_backend" end;
def hascfg($m): ($m.config) as $c
  | if $m.type == "kubernetes" then ($c.kubernetes_host // "") != ""
    elif $m.type == "aws" then ($c.access_key_set == true or ($c.sts_region // "") != "" or ($c.sts_endpoint // "") != ""
                                or ($c.iam_endpoint // "") != "" or ($c.endpoint // "") != "" or ($c.role_arn // "") != "" or $c.iam_server_id_header_set == true)
    else false end;
JQ

# ---- program that renders the resources of one namespace ---------------------------
read -r -d '' RENDER <<'JQ' || true
def tune: . as $t
  | ( (if ($t.default_lease_ttl // 0) != 2764800 and ($t.default_lease_ttl // 0) != 0 then "    default_lease_ttl = \("\($t.default_lease_ttl)s"|tojson)\n" else "" end)
    + (if ($t.max_lease_ttl // 0) != 2764800 and ($t.max_lease_ttl // 0) != 0 then "    max_lease_ttl = \("\($t.max_lease_ttl)s"|tojson)\n" else "" end)
    + (if ($t.allowed_response_headers // []) | length > 0 then "    allowed_response_headers = \($t.allowed_response_headers|tojson)\n" else "" end)
    + (if ($t.audit_non_hmac_request_keys // []) | length > 0 then "    audit_non_hmac_request_keys = \($t.audit_non_hmac_request_keys|tojson)\n" else "" end)
    + (if ($t.audit_non_hmac_response_keys // []) | length > 0 then "    audit_non_hmac_response_keys = \($t.audit_non_hmac_response_keys|tojson)\n" else "" end)
    + (if ($t.passthrough_request_headers // []) | length > 0 then "    passthrough_request_headers = \($t.passthrough_request_headers|tojson)\n" else "" end)
    + (if ($t.listing_visibility // "") != "" then "    listing_visibility = \($t.listing_visibility|tojson)\n" else "" end)
    + (if ($t.token_type // "default-service") != "default-service" then "    token_type = \($t.token_type|tojson)\n" else "" end) )
  | if . == "" then "" else "\n  tune {\n" + . + "  }\n" end;

def approle_role($m): . as $r
  | "\nresource \"vault_approle_auth_backend_role\" \"\($r.rlabel)\" {\n" + prov
  + "  backend   = vault_auth_backend.\($m.label).path\n"
  + "  role_name = \($r.name|tojson)\n"
  + tok($r)
  + (if $r.bind_secret_id == false then "  bind_secret_id = false\n" else "" end)
  + num("secret_id_num_uses"; $r.secret_id_num_uses) + num("secret_id_ttl"; $r.secret_id_ttl)
  + (if ($r.secret_id_bound_cidrs // []) | length > 0 then "  secret_id_bound_cidrs = \($r.secret_id_bound_cidrs|sort|tojson)\n" else "" end)
  + "}\n";

def k8s_role($m): . as $r
  | "\nresource \"vault_kubernetes_auth_backend_role\" \"\($r.rlabel)\" {\n" + prov
  + "  backend   = vault_auth_backend.\($m.label).path\n"
  + "  role_name = \($r.name|tojson)\n"
  + "  bound_service_account_names      = \(($r.bound_service_account_names // [])|sort|tojson)\n"
  + "  bound_service_account_namespaces = \(($r.bound_service_account_namespaces // [])|sort|tojson)\n"
  + s("audience"; $r.audience) + s("alias_name_source"; $r.alias_name_source) + tok($r)
  + "}\n";

# Vault returns singular names for the bound_* lists; the provider takes plurals
def aws_role($m): . as $r
  | "\nresource \"vault_aws_auth_backend_role\" \"\($r.rlabel)\" {\n" + prov
  + "  backend = vault_auth_backend.\($m.label).path\n"
  + "  role    = \($r.name|tojson)\n"
  + s("auth_type"; $r.auth_type)
  + l("bound_account_ids"; $r.bound_account_id) + l("bound_ami_ids"; $r.bound_ami_id)
  + l("bound_ec2_instance_ids"; $r.bound_ec2_instance_id) + l("bound_iam_instance_profile_arns"; $r.bound_iam_instance_profile_arn)
  + l("bound_iam_principal_arns"; $r.bound_iam_principal_arn) + l("bound_iam_role_arns"; $r.bound_iam_role_arn)
  + l("bound_regions"; $r.bound_region) + l("bound_subnet_ids"; $r.bound_subnet_id) + l("bound_vpc_ids"; $r.bound_vpc_id)
  + bt("allow_instance_migration"; $r.allow_instance_migration) + bt("disallow_reauthentication"; $r.disallow_reauthentication)
  + "  resolve_aws_unique_ids = \(if $r.resolve_aws_unique_ids == false then "false" else "true" end)\n"
  + s("inferred_aws_region"; $r.inferred_aws_region) + s("inferred_entity_type"; $r.inferred_entity_type) + s("role_tag"; $r.role_tag)
  + tok($r)
  + "}\n";

def jwt_role($m): . as $r
  | "\nresource \"vault_jwt_auth_backend_role\" \"\($r.rlabel)\" {\n" + prov
  + "  backend   = vault_jwt_auth_backend.\($m.label).path\n"
  + "  role_name = \($r.name|tojson)\n"
  + s("role_type"; $r.role_type) + "  user_claim = \(($r.user_claim // "")|tojson)\n"
  + s("groups_claim"; $r.groups_claim) + s("bound_subject"; $r.bound_subject)
  + l("bound_audiences"; $r.bound_audiences) + l("oidc_scopes"; $r.oidc_scopes) + l("allowed_redirect_uris"; $r.allowed_redirect_uris)
  + tok($r)
  + num("clock_skew_leeway"; $r.clock_skew_leeway) + num("expiration_leeway"; $r.expiration_leeway)
  + num("not_before_leeway"; $r.not_before_leeway) + num("max_age"; $r.max_age)
  + bt("user_claim_json_pointer"; $r.user_claim_json_pointer) + bt("verbose_oidc_logging"; $r.verbose_oidc_logging)
  + (if ($r.claim_mappings // {}) != {} then "  claim_mappings = {\n" + ($r.claim_mappings|to_entries|sort_by(.key)|map("    \(.key|tojson) = \(.value|tojson)\n")|join("")) + "  }\n" else "" end)
  + (if ($r.bound_claims // {}) != {} and ($r.bound_claims|to_entries|all(.value|type=="string"))
       then "  bound_claims = {\n" + ($r.bound_claims|to_entries|sort_by(.key)|map("    \(.key|tojson) = \(.value|tojson)\n")|join("")) + "  }\n" else "" end)
  + (if ($r.bound_claims // {}) != {} and ($r.bound_claims|to_entries|all(.value|type=="string")|not)
       then lc("bound_claims"; "bound_claims holds non-string values the provider cannot express; review manually") else "" end)
  + "}\n";

def ldap_group($m): . as $g
  | "\nresource \"vault_ldap_auth_backend_group\" \"\($g.rlabel)\" {\n" + prov
  + "  backend   = vault_ldap_auth_backend.\($m.label).path\n"
  + "  groupname = \($g.name|tojson)\n"
  + (if ($g.pols|length) > 0 then "  policies  = " + refl($g.pols) + "\n" else "" end)
  + "}\n";

def ldap_user($m): . as $u
  | "\nresource \"vault_ldap_auth_backend_user\" \"\($u.rlabel)\" {\n" + prov
  + "  backend  = vault_ldap_auth_backend.\($m.label).path\n"
  + "  username = \($u.name|tojson)\n"
  + (if ($u.grps|length) > 0 then "  groups   = \($u.grps|tojson)\n" else "" end)
  + (if ($u.pols|length) > 0 then "  policies = " + refl($u.pols) + "\n" else "" end)
  + "}\n";

def k8s_config($m): ($m.config) as $c
  | (($c.token_reviewer_jwt_set == true)) as $hasjwt
  | (if $hasjwt then var($m.label + "_token_reviewer_jwt"; "Token reviewer JWT for Kubernetes auth mount \($m.p). Supply at plan time; Vault never returns it.") else "" end)
  + "resource \"vault_kubernetes_auth_backend_config\" \"\($m.label)_config\" {\n" + prov
  + "  backend         = vault_auth_backend.\($m.label).path\n"
  + "  kubernetes_host = \($c.kubernetes_host|tojson)\n"
  + s("kubernetes_ca_cert"; $c.kubernetes_ca_cert) + s("issuer"; $c.issuer) + lu("pem_keys"; $c.pem_keys)
  + "  disable_iss_validation = \($c.disable_iss_validation // false)\n"
  + bt("disable_local_ca_jwt"; $c.disable_local_ca_jwt) + bt("use_annotations_as_alias_metadata"; $c.use_annotations_as_alias_metadata)
  + (if $hasjwt then "  token_reviewer_jwt = var.\($m.label)_token_reviewer_jwt\n" + lc("token_reviewer_jwt"; "provider 4.8.0 does not read the reviewer JWT back after import; ignoring it avoids a no-op diff") else "" end)
  + "}\n";

def aws_client($m): ($m.config) as $c
  | ($c.access_key_set == true) as $hask | ($c.iam_server_id_header_set == true) as $hash
  | (if $hask then var($m.label + "_access_key"; "AWS access key for auth mount \($m.p). Supply at plan time; it is not stored in the output.")
                 + var($m.label + "_secret_key"; "AWS secret key for auth mount \($m.p). Supply at plan time; Vault never returns it.") else "" end)
  + (if $hash then var($m.label + "_iam_server_id_header_value"; "IAM server ID header value for auth mount \($m.p). Supply at plan time; it is not stored in the output.") else "" end)
  + "resource \"vault_aws_auth_backend_client\" \"\($m.label)_client\" {\n" + prov
  + "  backend = vault_auth_backend.\($m.label).path\n"
  + (if $hask then "  access_key = var.\($m.label)_access_key\n  secret_key = var.\($m.label)_secret_key\n" else "" end)
  + (if $hash then "  iam_server_id_header_value = var.\($m.label)_iam_server_id_header_value\n" else "" end)
  + s("sts_region"; $c.sts_region) + s("sts_endpoint"; $c.sts_endpoint) + s("iam_endpoint"; $c.iam_endpoint)
  + s("ec2_endpoint"; $c.endpoint) + s("role_arn"; $c.role_arn) + s("identity_token_audience"; $c.identity_token_audience)
  + num("identity_token_ttl"; $c.identity_token_ttl)
  + (if ($c.max_retries // -1) != -1 then "  max_retries = \($c.max_retries)\n" else "" end)
  + bt("use_sts_region_from_client"; $c.use_sts_region_from_client)
  + (if $hask or $hash then lc(([ (if $hask then "access_key, secret_key" else empty end), (if $hash then "iam_server_id_header_value" else empty end) ] | join(", ")); "provider 4.8.0 does not read these credentials back after import; ignoring them avoids a no-op diff") else "" end)
  + "}\n";

def ldap_mount($m): ($m.config) as $c
  | (($c.binddn // "") != "") as $hasbind
  | (if $hasbind then var($m.label + "_bindpass"; "Bind password for LDAP mount \($m.p). Supply at plan time; Vault never returns it.") else "" end)
  + "resource \"vault_ldap_auth_backend\" \"\($m.label)\" {\n" + prov
  + "  path = \($m.p|tojson)\n  url  = \(($c.url // "")|tojson)\n"
  + (if $m.description != "" then "  description = \($m.description|tojson)\n" else "" end)
  + bt("local"; $m.local)
  + s("userdn"; $c.userdn) + s("userattr"; $c.userattr) + s("upndomain"; $c.upndomain) + s("userfilter"; $c.userfilter)
  + s("binddn"; $c.binddn) + (if $hasbind then "  bindpass = var.\($m.label)_bindpass\n" else "" end)
  + s("groupdn"; $c.groupdn) + s("groupfilter"; $c.groupfilter) + s("groupattr"; $c.groupattr) + s("certificate"; $c.certificate)
  + bt("case_sensitive_names"; $c.case_sensitive_names) + bt("starttls"; $c.starttls) + bt("insecure_tls"; $c.insecure_tls)
  + bt("discoverdn"; $c.discoverdn) + bt("use_token_groups"; $c.use_token_groups) + bt("username_as_alias"; $c.username_as_alias)
  + (if $c.deny_null_bind == false then "  deny_null_bind = false\n" else "" end)
  + num("connection_timeout"; $c.connection_timeout) + s("tls_min_version"; $c.tls_min_version) + s("tls_max_version"; $c.tls_max_version)
  + "  max_page_size = \($c.max_page_size // 0)\n"
  + tok($c + {pols: $c.pols})
  + lc("bindpass, disable_remount"; "provider 4.8.0 does not read the bind credential back after import; ignoring it avoids a no-op diff")
  + "}\n"
  + ([ $m.groups | sort_by(.name)[] | ldap_group($m) ] | join(""))
  + ([ $m.users | sort_by(.name)[] | ldap_user($m) ] | join(""));

def jwt_mount($m): ($m.config) as $c
  | ($m.type == "oidc") as $oidc
  | (if $oidc then var($m.label + "_oidc_client_secret"; "OIDC client secret for mount \($m.p). Supply at plan time; Vault never returns it.") else "" end)
  + "resource \"vault_jwt_auth_backend\" \"\($m.label)\" {\n" + prov
  + "  type = \($m.type|tojson)\n  path = \($m.p|tojson)\n"
  + (if $m.description != "" then "  description = \($m.description|tojson)\n" else "" end)
  + bt("local"; $m.local)
  + s("oidc_discovery_url"; $c.oidc_discovery_url) + s("oidc_client_id"; $c.oidc_client_id)
  + (if $oidc then "  oidc_client_secret = var.\($m.label)_oidc_client_secret\n" else "" end)
  + s("bound_issuer"; $c.bound_issuer) + s("default_role"; $c.default_role) + s("jwks_url"; $c.jwks_url)
  + s("oidc_response_mode"; $c.oidc_response_mode) + lu("oidc_response_types"; $c.oidc_response_types)
  + lu("jwt_supported_algs"; $c.jwt_supported_algs) + lu("jwt_validation_pubkeys"; $c.jwt_validation_pubkeys)
  + lc(if $oidc then "disable_remount, oidc_client_secret, tune" else "disable_remount, tune" end;
       "provider 4.8.0 does not read these back after import; ignoring them avoids a no-op diff")
  + "}\n"
  + ([ $m.roles | sort_by(.name)[] | jwt_role($m) ] | join(""));

def backend($m): ($m.tune|tune) as $tb
  | "resource \"vault_auth_backend\" \"\($m.label)\" {\n" + prov
  + "  type = \($m.type|tojson)\n  path = \($m.p|tojson)\n"
  + (if $m.description != "" then "  description = \($m.description|tojson)\n" else "" end)
  + (if $m.local == true then "  local = true\n" else "" end)
  + $tb
  + "\n  # provider 4.8.0 imports disable_remount (and an untuned tune) as unset; ignoring them avoids a no-op diff\n  lifecycle {\n    ignore_changes = [" + (if $tb == "" then "disable_remount, tune" else "disable_remount" end) + "]\n  }\n}\n"
  + (if $m.type == "approle" then ([$m.roles | sort_by(.name)[] | approle_role($m)] | join(""))
     elif $m.type == "kubernetes" then (if hascfg($m) then "\n" + k8s_config($m) else "" end) + ([$m.roles | sort_by(.name)[] | k8s_role($m)] | join(""))
     elif $m.type == "aws" then (if hascfg($m) then "\n" + aws_client($m) else "" end) + ([$m.roles | sort_by(.name)[] | aws_role($m)] | join(""))
     else "" end);

def mount($m): if $m.type == "ldap" then ldap_mount($m)
               elif ($m.type | IN("jwt","oidc")) then jwt_mount($m)
               else backend($m) end;

def token_role: . as $r
  | "resource \"vault_token_auth_backend_role\" \"\($r.label)\" {\n" + prov
  + "  role_name = \($r.name|tojson)\n"
  + (if ($r.allowed|length) > 0 then "  allowed_policies = " + refl($r.allowed) + "\n" else "" end)
  + (if ($r.disallowed|length) > 0 then "  disallowed_policies = " + refl($r.disallowed) + "\n" else "" end)
  + l("allowed_policies_glob"; $r.allowed_policies_glob) + l("disallowed_policies_glob"; $r.disallowed_policies_glob)
  + l("allowed_entity_aliases"; $r.allowed_entity_aliases) + s("path_suffix"; $r.path_suffix)
  + bt("orphan"; $r.orphan) + bt("renewable"; $r.renewable)
  + num("token_explicit_max_ttl"; $r.token_explicit_max_ttl) + num("token_period"; $r.token_period)
  + num("token_ttl"; $r.token_ttl) + num("token_max_ttl"; $r.token_max_ttl) + num("token_num_uses"; $r.token_num_uses)
  + (if $r.token_no_default_policy == true then "  token_no_default_policy = true\n" else "" end)
  + (if ($r.token_type // "default-service") != "default-service" then "  token_type = \($r.token_type|tojson)\n" else "" end)
  + (if ($r.token_bound_cidrs // []) | length > 0 then "  token_bound_cidrs = \($r.token_bound_cidrs|sort|tojson)\n" else "" end)
  + "}\n";

( [ $mounts[] | select(.ns == $ns) ] | sort_by(.p) | map(. as $m | mount($m)) )
+ ( [ $toks[] | select(.ns == $ns) ] | sort_by(.name) | map(token_role) )
| join("\n")
JQ

# ---- program that renders the import blocks -----------------------------------------------
read -r -d '' IMPORTS <<'JQ' || true
def imp($to; $id): "import {\n  to = \($to)\n  id = \($id|tojson)\n}\n";
( [ $mounts[] | . as $m
    | imp("\(mtype($m)).\($m.label)"; $m.p)
      + (if hascfg($m) and $m.type == "kubernetes" then "\n" + imp("vault_kubernetes_auth_backend_config.\($m.label)_config"; "auth/\($m.p)/config") else "" end)
      + (if hascfg($m) and $m.type == "aws" then "\n" + imp("vault_aws_auth_backend_client.\($m.label)_client"; "auth/\($m.p)/config/client") else "" end)
      + ([ $m.roles | sort_by(.name)[] |
           "\n" + imp((if $m.type == "approle" then "vault_approle_auth_backend_role" elif $m.type == "kubernetes" then "vault_kubernetes_auth_backend_role"
                       elif $m.type == "aws" then "vault_aws_auth_backend_role" else "vault_jwt_auth_backend_role" end) + ".\(.rlabel)"; "auth/\($m.p)/role/\(.name)") ] | join(""))
      + ([ $m.groups | sort_by(.name)[] | "\n" + imp("vault_ldap_auth_backend_group.\(.rlabel)"; "auth/\($m.p)/groups/\(.name)") ] | join(""))
      + ([ $m.users | sort_by(.name)[] | "\n" + imp("vault_ldap_auth_backend_user.\(.rlabel)"; "auth/\($m.p)/users/\(.name)") ] | join("")) ] )
+ ( [ $toks[] | imp("vault_token_auth_backend_role.\(.label)"; "auth/token/roles/\(.name)") ] )
| join("\n")
JQ

for layer in admin seed; do
  sub=$(echo "$ALL" | jq -c --arg l "$layer" '[.[]|select(.layer==$l)]')
  tsub=$(echo "$TOK" | jq -c --arg l "$layer" '[.[]|select(.layer==$l)]')
  L=$OUT/$layer
  rm -f "$L"/*_auth_mounts.tf "$L/imports_auth_mounts.tf"
  [ "$(echo "$sub" | jq length)" = 0 ] && [ "$(echo "$tsub" | jq length)" = 0 ] && continue
  mkdir -p "$L"
  aliases=(); for n in $(jq -n -r --argjson a "$sub" --argjson t "$tsub" '[($a[].ns), ($t[].ns)] | map(select(. != "")) | unique | .[]'); do aliases+=("$n"); done
  bash "$scaffold" "$L" ${aliases[@]+"${aliases[@]}"} >/dev/null

  for ns in $(jq -n -r --argjson a "$sub" --argjson t "$tsub" '[($a[].ns), ($t[].ns)] | unique | .[]' | sed 's/^$/@root/'); do
    [ "$ns" = "@root" ] && ns=""
    nsl=$(jq -n -r --arg ns "$ns" '$ns | if . == "" then "root" else (ascii_downcase | gsub("[/+. -]+";"_") | gsub("_+";"_") | sub("^_";"") | sub("_$";"")) end')
    { hdr auth_backend "${ns:-(root)}"
      jq -n -r --argjson mounts "$sub" --argjson toks "$tsub" --arg ns "$ns" --arg alias "$nsl" "$LIB $HELP $RENDER"
    } > "$L/${nsl}_auth_mounts.tf"
  done
  { hdr auth_backend "(per resource provider)"
    jq -n -r --arg ns "" --arg alias "" --argjson mounts "$(echo "$sub" | jq -c 'sort_by([.ns,.p])')" --argjson toks "$(echo "$tsub" | jq -c 'sort_by([.ns,.name])')" "$LIB $HELP $IMPORTS"
  } > "$L/imports_auth_mounts.tf"
done

# ---- coverage ------------------------------------------------------------------------
mkdir -p "$OUT/auth-mounts"
{
  echo '# Auth mount coverage'; echo
  echo '| Namespace | Mount | Type | Codified as | Roles | Notes |'
  echo '|---|---|---|---|---|---|'
  echo "$ALL" | jq -r '
    def dangling: ([ (.roles[]?, .groups[]?, .users[]?, {pols:(.config.pols // [])}) | .pols[] | select(.lit) | .lit ] | unique);
    def dnote: (dangling) as $d | if ($d|length) > 0 then "policy not in namespace: " + ($d|join(", ")) else "-" end;
    sort_by([.ns,.p])[] |
    "| \(if .ns=="" then "root" else "`"+.ns+"`" end) | `\(.p)` | \(.type) | "
    + ( if .type == "approle" then "`vault_auth_backend`, `vault_approle_auth_backend_role`"
        elif .type == "kubernetes" then "`vault_auth_backend`, `vault_kubernetes_auth_backend_config`, `vault_kubernetes_auth_backend_role`"
        elif .type == "aws" then "`vault_auth_backend`, `vault_aws_auth_backend_client`, `vault_aws_auth_backend_role`"
        elif .type == "ldap" then "`vault_ldap_auth_backend`, `vault_ldap_auth_backend_group`, `vault_ldap_auth_backend_user`"
        elif (.type | IN("jwt","oidc")) then "`vault_jwt_auth_backend`, `vault_jwt_auth_backend_role`"
        else "`vault_auth_backend` only" end )
    + " | \(.roles|length) | "
    + ( if (.type | IN("approle","kubernetes","aws","ldap","jwt","oidc")) then dnote
        elif .type == "cert" then "\(.cert_roles|length) cert role(s) not codified: review manually: provider 4.8.0 cannot import cert roles"
        else "method configuration, roles and users are not codified: review manually" end) + " |"'
  echo
  if [ "$(echo "$TOK" | jq length)" -gt 0 ]; then
    echo '## Token roles'; echo
    echo '| Namespace | Role | Codified as | Notes |'
    echo '|---|---|---|---|'
    echo "$TOK" | jq -r 'sort_by([.ns,.name])[] |
      "| \(if .ns=="" then "root" else "`"+.ns+"`" end) | `\(.name)` | `vault_token_auth_backend_role` | "
      + ( ([ (.allowed[]?, .disallowed[]?) | select(.lit) | .lit ] | unique) as $d
          | if ($d|length) > 0 then "policy not in namespace: " + ($d|join(", ")) else "-" end ) + " |"'
    echo
  fi
  echo "$ALL" | jq -r '"Mounts: \(length). Roles: \([.[].roles|length]|add // 0). Not fully codified: \([.[]|select(.type|IN("approle","kubernetes","aws","ldap","jwt","oidc")|not)]|length)."'
  echo "$ALL" "$TOK" | jq -s -r '"LDAP groups: \([.[0][].groups|length]|add // 0). LDAP users: \([.[0][].users|length]|add // 0). Token roles: \(.[1]|length)."'
} > "$OUT/auth-mounts/coverage.md"

for l in admin seed; do [ -d "$OUT/$l" ] && "$TF" fmt -recursive "$OUT/$l" >/dev/null; done
echo "auth-mounts: $(echo "$ALL" | jq length) mount(s), $(echo "$ALL" | jq '[.[].roles|length]|add // 0') role(s), $(echo "$TOK" | jq length) token role(s)"
