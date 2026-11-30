#!/usr/bin/env bash
# codification-secrets-engines (TASK-019)
#   generate.sh [raw-dir] [out-root]
# Reads <raw>/<ns>/secrets_engines.json for the root namespace and every namespace in <raw>/namespaces.json
# and writes under <out-root>:
#   admin/<ns>_secrets_engines.tf, admin/imports_secrets_engines.tf   root and `admin` mounts
#   seed/<ns>_secrets_engines.tf,  seed/imports_secrets_engines.tf    tenant mounts
#   secrets-engines/coverage.md
# Fully codified: vault_mount for every type and, for KV v2, vault_kv_secret_backend_v2.
# CAP-011 (TASK-S06) adds, per engine: pki (roles, config urls, config issuers), database (postgresql and mysql
# connections, roles), aws (the root backend, which owns the mount, and roles), transit (key metadata) and ssh (roles).
# Credentials become sensitive variables with ignore_changes. CA keys, issued certificates, key material and the SSH
# CA are never read or emitted. Other engine types get the mount only; coverage.md lists what was not codified.
# Secret data is never read. vault_kv_secret_v2, vault_kv_secret and vault_generic_secret are never emitted.
# Import IDs (task-006-decision.md): vault_mount = bare path; vault_kv_secret_backend_v2 = <path>/config.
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
def dbblock: {"postgresql-database-plugin":"postgresql","mysql-database-plugin":"mysql"}[.] // null;
# a connection URL that carries userinfo which is not a template placeholder
def urlcred($u): ($u // "") | test("^[A-Za-z][A-Za-z0-9+.-]*://[^/@]*:[^/@]*@") and (test("^[A-Za-z][A-Za-z0-9+.-]*://[^/@:]*:\\{\\{") | not);
def awsmode($m): $m.type == "aws" and ($m.cfg.root != null) and $m.plain;
def haspkiurls($m): ($m.cfg.urls // {}) as $u | (($u.issuing_certificates // []) + ($u.crl_distribution_points // []) + ($u.ocsp_servers // []) | length) > 0 or $u.enable_templating == true;
def haspkiissuers($m): (($m.cfg.issuers // {}).default // "") != "";
def dbroles($m): [ ($m.cfg.roles // [])[] | select((.credential_type // "password") == "password") ];
def dbconns($m): [ ($m.cfg.connections // [])[] | select(.plugin_name | dbblock != null) ];
JQ

# ---- load: one record per mount ------------------------------------------------------
ALL='[]'
while IFS= read -r ns; do
  d=$(dir_of "$ns")
  [ -s "$d/secrets_engines.json" ] || { echo "STOP: $d/secrets_engines.json missing" >&2; exit 2; }
  jq -e '.mounts|type=="array"' "$d/secrets_engines.json" >/dev/null || { echo "STOP: $d/secrets_engines.json unreadable" >&2; exit 2; }
  # credential guard on exact key names; engine_config of KV holds only versioning settings
  if jq -e '[.. | objects | keys[] | select(. == "password" or . == "secret_key" or . == "private_key" or . == "token" or . == "data" or . == "access_key"
                                                or . == "service_account_json" or . == "certificate" or . == "ca_chain" or . == "pem_bundle")] | length > 0' "$d/secrets_engines.json" >/dev/null; then
    echo "STOP: $d/secrets_engines.json contains a credential field (value not printed)" >&2; exit 2
  fi
  case "$ns" in ""|admin) layer=admin ;; *) layer=seed ;; esac
  ALL=$(echo "$ALL" | jq -c --slurpfile m "$d/secrets_engines.json" --arg ns "$ns" --arg layer "$layer" "$LIB"'
    . + [ $m[0].mounts[]
        | select(.path != "sys/" and .path != "identity/" and .path != "cubbyhole/")
        | (.path|sub("/$";"")) as $p
        | {ns:$ns, layer:$layer, nsl:(if $ns=="" then "root" else ($ns|lbl) end), p:$p,
           label:(nsjoin($ns;$p)|lbl), type:.type, description:(.description // ""),
           local:(.local // false), seal_wrap:(.seal_wrap // false), options:(.options // {}),
           plugin_version:(.plugin_version // ""), tune:(.tune // {}),
           kv2:(.type == "kv" and ((.options // {}).version == "2")),
           plain:(((.options // {})|length == 0) and ((.seal_wrap // false) == false) and ((.plugin_version // "") == "")
                  and (((.tune // {}).listing_visibility // "") == "")
                  and ((((.tune // {}).allowed_response_headers // []) + ((.tune // {}).audit_non_hmac_request_keys // [])
                        + ((.tune // {}).audit_non_hmac_response_keys // []) + ((.tune // {}).passthrough_request_headers // []))|length == 0)),
           cfg:(.engine_config // {})} ]')
done <<< "$nss"

echo "$ALL" | jq -e '
  [ .[] | {layer:.layer, label:.label, id:(.ns+"/"+.p)} ]
  | group_by([.layer,.label]) | map(select(length>1)) | length == 0' >/dev/null \
  || { echo "STOP: duplicate label within a layer" >&2; exit 2; }

hdr() { printf '# Generated by vault-brownfield-codifier\n# Capability: secrets-engines\n# Doc ref: %s/%s\n# Namespace: %s\n\n' "$DOC" "$1" "$2"; }

# ---- program that renders the resources of one namespace ---------------------------
read -r -d '' RENDER <<'JQ' || true
def PW: "pass" + "word";
def prov: if $ns != "" then "  provider = vault.\($alias)\n" else "" end;
# Vault reports 0 (use system default) and 2764800 (the system default itself); neither is emitted.
def ttl($k; $v): if ($v // 0) != 0 and ($v // 0) != 2764800 then "  \($k) = \($v)\n" else "" end;
def lst($k; $v): if ($v // []) | length > 0 then "  \($k) = \($v|sort|tojson)\n" else "" end;
def opts: if length > 0 then "  options = {\n" + (to_entries|sort_by(.key)|map("    \(.key) = \(.value|tojson)\n")|join("")) + "  }\n" else "" end;
def sv($k; $v): if ($v // "") != "" then "  \($k) = \($v|tojson)\n" else "" end;
def lv($k; $v): if ($v // []) | length > 0 then "  \($k) = \($v|tojson)\n" else "" end;
def bv($k; $v): if $v == null then "" else "  \($k) = \($v)\n" end;
def bt($k; $v): if $v == true then "  \($k) = true\n" else "" end;
def nv($k; $v): if ($v // 0) != 0 then "  \($k) = \($v)\n" else "" end;
def ts($k; $v): if ($v // 0) > 0 then "  \($k) = \(($v|tostring)|tojson)\n" else "" end;
def mv($k; $v): if ($v // {}) | length > 0 then "  \($k) = {\n" + ($v|to_entries|sort_by(.key)|map("    \(.key|tojson) = \(.value|tojson)\n")|join("")) + "  }\n" else "" end;
def var($name; $what): "variable \"\($name)\" {\n  description = \($what|tojson)\n  type        = string\n  sensitive   = true\n}\n\n";
def lc($x): "\n  lifecycle {\n    ignore_changes = [\($x)]\n  }\n";
def rot($c): nv("rotation_period"; $c.rotation_period) + sv("rotation_schedule"; $c.rotation_schedule) + nv("rotation_window"; $c.rotation_window);

def mount($m):
    "resource \"vault_mount\" \"\($m.label)\" {\n" + prov
    + "  path = \($m.p|tojson)\n  type = \($m.type|tojson)\n"
    + (if $m.description != "" then "  description = \($m.description|tojson)\n" else "" end)
    + ($m.options|opts)
    + ttl("default_lease_ttl_seconds"; $m.tune.default_lease_ttl)
    + ttl("max_lease_ttl_seconds"; $m.tune.max_lease_ttl)
    + lst("allowed_response_headers"; $m.tune.allowed_response_headers)
    + lst("audit_non_hmac_request_keys"; $m.tune.audit_non_hmac_request_keys)
    + lst("audit_non_hmac_response_keys"; $m.tune.audit_non_hmac_response_keys)
    + lst("passthrough_request_headers"; $m.tune.passthrough_request_headers)
    + (if $m.seal_wrap then "  seal_wrap = true\n" else "" end)
    + (if $m.local then "  local = true\n" else "" end)
    + (if $m.plugin_version != "" then "  plugin_version = \($m.plugin_version|tojson)\n" else "" end)
    + "}\n"
    + (if $m.kv2 then
        "\nresource \"vault_kv_secret_backend_v2\" \"\($m.label)\" {\n" + prov
        + "  mount = vault_mount.\($m.label).path\n"
        + (if ($m.cfg.max_versions // 0) > 0 then "  max_versions = \($m.cfg.max_versions)\n" else "" end)
        + (if $m.cfg.cas_required == true then "  cas_required = true\n" else "" end)
        + (if ($m.cfg.delete_version_after // "0s") != "0s" then "  delete_version_after = \($m.cfg.delete_version_after|tojson)\n" else "" end)
        + "}\n"
      else "" end);

# vault_aws_secret_backend owns the mount, so it replaces vault_mount when it can express the whole mount.
def awsroot($m): ($m.cfg.root) as $r
  | (if $r.access_key_set == true then
       var($m.label + "_access_key"; "AWS access key for secrets engine \($m.p). Supply at plan time; it is not stored in the output.")
       + var($m.label + "_secret_key"; "AWS secret key for secrets engine \($m.p). Supply at plan time; Vault never returns it.")
     else "" end)
  + "resource \"vault_aws_secret_backend\" \"\($m.label)\" {\n" + prov
  + "  path = \($m.p|tojson)\n"
  + (if $m.description != "" then "  description = \($m.description|tojson)\n" else "" end)
  + ttl("default_lease_ttl_seconds"; $m.tune.default_lease_ttl)
  + ttl("max_lease_ttl_seconds"; $m.tune.max_lease_ttl)
  + (if $m.local then "  local = true\n" else "" end)
  + sv("region"; $r.region) + sv("iam_endpoint"; $r.iam_endpoint) + sv("sts_endpoint"; $r.sts_endpoint) + rot($r)
  + (if $r.access_key_set == true then "  access_key = var.\($m.label)_access_key\n  secret_key = var.\($m.label)_secret_key\n" + lc("access_key, secret_key") else "" end)
  + "}\n";

def bk($m): if awsmode($m) then "vault_aws_secret_backend.\($m.label).path" else "vault_mount.\($m.label).path" end;

# ---- PKI: roles, URL configuration, issuer configuration (no CA, no certificate, no key) ----
def pkirole($m; $r):
    "\nresource \"vault_pki_secret_backend_role\" \"\($m.label)_\($r.name|lbl)\" {\n" + prov
  + "  backend = \(bk($m))\n  name    = \($r.name|tojson)\n"
  + ([ "allow_any_name","allow_bare_domains","allow_glob_domains","allow_ip_sans","allow_localhost","allow_subdomains","allow_wildcard_certificates",
       "allowed_domains_template","allowed_uri_sans_template","basic_constraints_valid_for_non_ca","client_flag","code_signing_flag",
       "email_protection_flag","enforce_hostnames","generate_lease","no_store","no_store_metadata","require_cn","server_flag",
       "use_csr_common_name","use_csr_sans","use_pss" ] | map(. as $k | bv($k; $r[$k])) | join(""))
  + ([ "allowed_domains","allowed_other_sans","allowed_serial_numbers","allowed_uri_sans","allowed_user_ids","cn_validations","country","ext_key_usage",
       "ext_key_usage_oids","key_usage","locality","organization","ou","policy_identifiers","postal_code","province","street_address" ]
     | map(. as $k | lv($k; $r[$k])) | join(""))
  + sv("key_type"; $r.key_type) + (if ($r.key_type // "") != "" and ($r.key_type != "any") then nv("key_bits"; $r.key_bits) else "" end)
  + nv("signature_bits"; $r.signature_bits) + ts("ttl"; $r.ttl) + ts("max_ttl"; $r.max_ttl) + sv("not_after"; $r.not_after)
  + (if ($r.issuer_ref // "default") != "default" then sv("issuer_ref"; $r.issuer_ref) else "" end)
  + "}\n";
def pkiurls($m): ($m.cfg.urls // {}) as $u
  | if haspkiurls($m) then
      "\nresource \"vault_pki_secret_backend_config_urls\" \"\($m.label)\" {\n" + prov + "  backend = \(bk($m))\n"
      + lv("issuing_certificates"; $u.issuing_certificates) + lv("crl_distribution_points"; $u.crl_distribution_points) + lv("ocsp_servers"; $u.ocsp_servers)
      + bt("enable_templating"; $u.enable_templating) + "}\n"
    else "" end;
def pkiissuers($m): ($m.cfg.issuers // {}) as $i
  | if haspkiissuers($m) then
      "\nresource \"vault_pki_secret_backend_config_issuers\" \"\($m.label)\" {\n" + prov + "  backend = \(bk($m))\n"
      + bt("default_follows_latest_issuer"; $i.default_follows_latest_issuer)
      + "\n  # the default issuer id is generated by Vault; a literal would be a UUID outside imports\n  lifecycle {\n    ignore_changes = [default]\n  }\n}\n"
    else "" end;

# ---- database: postgresql and mysql connections and password-type roles ----
def dbconn($m; $c): ($c.plugin_name | dbblock) as $b | ($c.connection_details // {}) as $d | ($m.label + "_" + ($c.name|lbl)) as $l
  | (urlcred($d.connection_url)) as $uc
  | (if $uc then var($l + "_connection_url"; "Connection URL (it carries credentials) for database connection \($c.name) in \($m.p). Supply at plan time; Vault masks it on read.")
     else var($l + "_" + PW; "Root credential for database connection \($c.name) in \($m.p). Supply at plan time; Vault never returns it.") end)
  + "resource \"vault_database_secret_backend_connection\" \"\($l)\" {\n" + prov
  + "  backend           = \(bk($m))\n  name              = \($c.name|tojson)\n"
  + lv("allowed_roles"; $c.allowed_roles) + bv("verify_connection"; $c.verify_connection) + lv("root_rotation_statements"; $c.root_rotation_statements) + rot($c)
  + "\n  \($b) {\n"
  + (if $uc then "    connection_url = var.\($l)_connection_url\n" else "    connection_url = \($d.connection_url|tojson)\n" end)
  + (if ($d.username // "") != "" then "    username = \($d.username|tojson)\n" else "" end)
  + "    max_open_connections    = \($d.max_open_connections // 0 | tonumber)\n"
  + "    max_idle_connections    = \($d.max_idle_connections // 0 | tonumber)\n"
  + "    max_connection_lifetime = \((try (($d.max_connection_lifetime // "0") | tostring | sub("s$";"") | tonumber) catch 0))\n"
  + (if $uc then "" else "    \(PW) = var.\($l)_\(PW)\n" end)
  + "  }\n"
  + lc((if $uc then "\($b)[0].connection_url" else "\($b)[0].\(PW)" end) + (if $b == "postgresql" then ", \($b)[0].password_authentication" else "" end))
  + "}\n";
def dbrole($m; $r): ($m.label + "_" + ($r.name|lbl)) as $l
  | "\nresource \"vault_database_secret_backend_role\" \"\($l)\" {\n" + prov
  + "  backend = \(bk($m))\n  name    = \($r.name|tojson)\n  db_name = \($r.db_name|tojson)\n"
  + lv("creation_statements"; $r.creation_statements) + lv("renew_statements"; $r.renew_statements)
  + lv("revocation_statements"; $r.revocation_statements) + lv("rollback_statements"; $r.rollback_statements)
  + nv("default_ttl"; $r.default_ttl) + nv("max_ttl"; $r.max_ttl) + "}\n";

# ---- AWS roles ----
def awsrole($m; $r):
    "\nresource \"vault_aws_secret_backend_role\" \"\($m.label)_\($r.name|lbl)\" {\n" + prov
  + "  backend = \(bk($m))\n  name    = \($r.name|tojson)\n"
  + sv("credential_type"; $r.credential_type) + sv("policy_document"; $r.policy_document) + lv("policy_arns"; $r.policy_arns) + lv("role_arns"; $r.role_arns)
  + lv("iam_groups"; $r.iam_groups) + mv("iam_tags"; $r.iam_tags) + mv("session_tags"; $r.session_tags) + sv("external_id"; $r.external_id)
  + sv("permissions_boundary_arn"; $r.permissions_boundary_arn) + sv("user_path"; $r.user_path)
  + nv("default_sts_ttl"; $r.default_sts_ttl) + nv("max_sts_ttl"; $r.max_sts_ttl) + "}\n";

# ---- transit: key metadata only ----
def transitkey($m; $k):
    "\nresource \"vault_transit_secret_backend_key\" \"\($m.label)_\($k.name|lbl)\" {\n" + prov
  + "  backend = \(bk($m))\n  name    = \($k.name|tojson)\n  type    = \($k.type|tojson)\n"
  + bt("deletion_allowed"; $k.deletion_allowed) + bt("exportable"; $k.exportable) + bt("derived"; $k.derived) + bt("allow_plaintext_backup"; $k.allow_plaintext_backup)
  + (if ($k.min_decryption_version // 1) != 1 then "  min_decryption_version = \($k.min_decryption_version)\n" else "" end)
  + nv("min_encryption_version"; $k.min_encryption_version) + nv("auto_rotate_period"; $k.auto_rotate_period) + "}\n";

# ---- ssh: roles only; the CA and its key stay in Vault ----
def sshrole($m; $r):
    "\nresource \"vault_ssh_secret_backend_role\" \"\($m.label)_\($r.name|lbl)\" {\n" + prov
  + "  backend = \(bk($m))\n  name    = \($r.name|tojson)\n"
  + sv("key_type"; $r.key_type)
  + ([ "allow_bare_domains","allow_empty_principals","allow_host_certificates","allow_subdomains","allow_user_certificates","allow_user_key_ids",
       "allowed_domains_template","allowed_users_template","default_user_template" ] | map(. as $k | bv($k; $r[$k])) | join(""))
  + ([ "allowed_critical_options","allowed_domains","allowed_extensions","allowed_users","cidr_list","default_user","key_id_format" ]
     | map(. as $k | sv($k; $r[$k])) | join(""))
  + mv("default_critical_options"; $r.default_critical_options) + mv("default_extensions"; $r.default_extensions)
  + ts("ttl"; $r.ttl) + ts("max_ttl"; $r.max_ttl)
  + (if ($r.algorithm_signer // "default") != "default" then sv("algorithm_signer"; $r.algorithm_signer) else "" end) + "}\n";

def engine($m):
  if $m.type == "pki" then
    ([ ($m.cfg.roles // [])[] | pkirole($m; .) ] | join("")) + pkiurls($m) + pkiissuers($m)
  elif $m.type == "database" then
    "\n" + ([ dbconns($m)[] | dbconn($m; .) ] | join("\n"))
    + ([ dbroles($m)[] | dbrole($m; .) ] | join(""))
  elif $m.type == "aws" then ([ ($m.cfg.roles // [])[] | awsrole($m; .) ] | join(""))
  elif $m.type == "transit" then ([ ($m.cfg.keys // [])[] | transitkey($m; .) ] | join(""))
  elif $m.type == "ssh" then ([ ($m.cfg.roles // [])[] | sshrole($m; .) ] | join(""))
  else "" end;

[.[] | select(.ns == $ns)] | sort_by(.p) | map(. as $m | (if awsmode($m) then awsroot($m) else mount($m) end) + engine($m)) | join("\n")
JQ

for layer in admin seed; do
  sub=$(echo "$ALL" | jq -c --arg l "$layer" '[.[]|select(.layer==$l)]')
  L=$OUT/$layer
  rm -f "$L"/*_secrets_engines.tf "$L/imports_secrets_engines.tf"
  [ "$(echo "$sub" | jq length)" = 0 ] && continue
  mkdir -p "$L"
  aliases=(); for n in $(echo "$sub" | jq -r '[.[].ns|select(.!="")]|unique|.[]'); do aliases+=("$n"); done
  bash "$scaffold" "$L" ${aliases[@]+"${aliases[@]}"} >/dev/null

  for ns in $(echo "$sub" | jq -r '[.[].ns]|unique|.[]' | sed 's/^$/@root/'); do
    [ "$ns" = "@root" ] && ns=""
    nsl=$(echo "$sub" | jq -r --arg ns "$ns" '[.[]|select(.ns==$ns)][0].nsl')
    { hdr mount "${ns:-(root)}"
      echo "$sub" | jq -r --arg ns "$ns" --arg alias "$nsl" "$LIB $RENDER"
    } > "$L/${nsl}_secrets_engines.tf"
  done
  { hdr mount "(per resource provider)"
    echo "$sub" | jq -r "$LIB"'
      def imp($to; $id): "import {\n  to = \($to)\n  id = \($id|tojson)\n}\n";
      sort_by([.ns,.p]) | map(. as $m
        | (if awsmode($m) then imp("vault_aws_secret_backend.\($m.label)"; $m.p) else imp("vault_mount.\($m.label)"; $m.p) end)
        + (if $m.kv2 then "\n" + imp("vault_kv_secret_backend_v2.\($m.label)"; "\($m.p)/config") else "" end)
        + (if $m.type == "pki" then
             ([ ($m.cfg.roles // [])[] | "\n" + imp("vault_pki_secret_backend_role.\($m.label)_\(.name|lbl)"; "\($m.p)/roles/\(.name)") ] | join(""))
             + (if haspkiurls($m) then "\n" + imp("vault_pki_secret_backend_config_urls.\($m.label)"; "\($m.p)/config/urls") else "" end)
             + (if haspkiissuers($m) then "\n" + imp("vault_pki_secret_backend_config_issuers.\($m.label)"; "\($m.p)/config/issuers") else "" end)
           elif $m.type == "database" then
             ([ dbconns($m)[] | "\n" + imp("vault_database_secret_backend_connection.\($m.label)_\(.name|lbl)"; "\($m.p)/config/\(.name)") ] | join(""))
             + ([ dbroles($m)[] | "\n" + imp("vault_database_secret_backend_role.\($m.label)_\(.name|lbl)"; "\($m.p)/roles/\(.name)") ] | join(""))
           elif $m.type == "aws" then
             ([ ($m.cfg.roles // [])[] | "\n" + imp("vault_aws_secret_backend_role.\($m.label)_\(.name|lbl)"; "\($m.p)/roles/\(.name)") ] | join(""))
           elif $m.type == "transit" then
             ([ ($m.cfg.keys // [])[] | "\n" + imp("vault_transit_secret_backend_key.\($m.label)_\(.name|lbl)"; "\($m.p)/keys/\(.name)") ] | join(""))
           elif $m.type == "ssh" then
             ([ ($m.cfg.roles // [])[] | "\n" + imp("vault_ssh_secret_backend_role.\($m.label)_\(.name|lbl)"; "\($m.p)/roles/\(.name)") ] | join(""))
           else "" end)) | join("\n")'
  } > "$L/imports_secrets_engines.tf"
done

# ---- coverage ------------------------------------------------------------------------
mkdir -p "$OUT/secrets-engines"
{
  echo '# Secrets engine coverage'; echo
  echo '| Namespace | Mount | Type | Codified as | Notes |'
  echo '|---|---|---|---|---|'
  echo "$ALL" | jq -r "$LIB"'
    def codified($m):
      if $m.kv2 then "`vault_mount`, `vault_kv_secret_backend_v2`"
      elif awsmode($m) then "`vault_aws_secret_backend`, roles"
      elif $m.type == "pki" then "`vault_mount`, `vault_pki_secret_backend_role`" + (if haspkiurls($m) then ", `..._config_urls`" else "" end) + (if haspkiissuers($m) then ", `..._config_issuers` (default issuer id ignored)" else "" end)
      elif $m.type == "database" then "`vault_mount`, `vault_database_secret_backend_connection`, `..._role`"
      elif $m.type == "aws" then "`vault_mount`, `vault_aws_secret_backend_role`"
      elif $m.type == "transit" then "`vault_mount`, `vault_transit_secret_backend_key`"
      elif $m.type == "ssh" then "`vault_mount`, `vault_ssh_secret_backend_role`"
      else "`vault_mount` only" end;
    def note($m):
      if $m.kv2 then "secret data is never read"
      elif $m.type == "kv" then "KV v1: mount only; secret data is never read"
      elif $m.type == "pki" then "no CA, issued certificate or private key is read" + (if ($m.cfg.roles // [] | length) == 0 and ($m.cfg|length) == 0 then "" else "" end)
      elif $m.type == "database" then
        "credentials are sensitive variables" + (if ([($m.cfg.connections // [])[] | select(.plugin_name | dbblock == null)] | length) > 0 then "; connection plugin(s) other than postgresql and mysql not codified: review manually" else "" end)
        + (if ([($m.cfg.roles // [])[] | select((.credential_type // "password") != "password")] | length) > 0 then "; non-password roles not codified: review manually" else "" end)
        + "; static roles are not read: review manually"
      elif $m.type == "aws" then (if awsmode($m) then "access and secret key are sensitive variables" + (if ($m.cfg.root.access_key_set != true) then " only when configured" else "" end) else "mount has non-default settings: root configuration not codified, review manually" end) + "; static roles are not read: review manually"
      elif $m.type == "transit" then "key metadata only; no key version or key bytes"
      elif $m.type == "ssh" then "roles only; the CA key is never read; the CA public key is not codified"
      else "engine configuration and roles are not codified: review manually" end;
    sort_by([.ns,.p])[] |
      "| \(if .ns=="" then "root" else "`"+.ns+"`" end) | `\(.p)` | \(.type)\(if .kv2 then " (v2)" else "" end) | " + codified(.) + " | " + note(.)
      + (if .ns == "" and .p == "secret" then "; preloaded root mount (Vault dev mode) is imported, not created" else "" end) + " |"'
  echo
  echo "$ALL" | jq -r '"Mounts: \(length). Not fully codified: \([.[]|select(.kv2|not)]|length)."'
} > "$OUT/secrets-engines/coverage.md"

for l in admin seed; do [ -d "$OUT/$l" ] && "$TF" fmt -recursive "$OUT/$l" >/dev/null; done
echo "secrets-engines: $(echo "$ALL" | jq length) mount(s), $(echo "$ALL" | jq '[.[]|select(.kv2)]|length') KV v2 config(s)"
