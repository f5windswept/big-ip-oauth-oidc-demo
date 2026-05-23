#!/bin/bash
set -euo pipefail

CONFIG_FILE="${1:?config file required}"
SQL_FILE="${2:?sql file required}"

delete_if_exists() {
  local object="$1"
  if tmsh list ${object} >/dev/null 2>&1; then
    tmsh delete ${object}
  fi
}

ensure_google_provider() {
  local base_cmd=(authentication-uri https://accounts.google.com/o/oauth2/v2/auth
    openid-cfg-uri https://accounts.google.com/.well-known/openid-configuration
    token-uri https://oauth2.googleapis.com/token
    token-validation-scope-uri https://www.googleapis.com/oauth2/v3/tokeninfo
    trusted-ca-bundle /Common/ca-bundle.crt
    type google
    userinfo-request-uri https://openidconnect.googleapis.com/v1/userinfo)

  if tmsh list apm aaa oauth-provider /Common/GoogleProvider >/dev/null 2>&1; then
    tmsh modify apm aaa oauth-provider /Common/GoogleProvider "${base_cmd[@]}"
  else
    tmsh create apm aaa oauth-provider /Common/GoogleProvider "${base_cmd[@]}"
  fi
}

wait_for_google_jwt_config() {
  for _ in $(seq 1 24); do
    if tmsh list apm oauth jwt-config /Common/auto_jwt_GoogleProvider >/dev/null 2>&1 && \
      tmsh list apm oauth jwk-config /Common/auto_jwk_GoogleProvider1 >/dev/null 2>&1; then
      return 0
    fi

    sleep 5
  done

  echo "Google auto JWT/JWK config not generated yet; continuing with provider/server bootstrap" >&2
  return 0
}

ensure_manual_google_jwt_config() {
  local metadata_file jwks_file issuer jwks_uri
  local -a key_specs key_names
  local api_base auth_header

  metadata_file=$(mktemp)
  jwks_file=$(mktemp)
  trap 'rm -f "$metadata_file" "$jwks_file"' RETURN
  api_base="https://localhost:443/mgmt/tm/apm/oauth"

  if [ -z "${BIGIP_PASSWORD:-}" ]; then
    echo "BIGIP_PASSWORD is required for manual JWT/JWK bootstrap" >&2
    return 1
  fi

  auth_header=(curl -sk -u "bigipuser:${BIGIP_PASSWORD}" -H 'Content-Type: application/json')

  curl -skf https://accounts.google.com/.well-known/openid-configuration -o "$metadata_file"

  mapfile -t key_specs < <(python3 - "$metadata_file" <<'PY'
import json
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    data = json.load(fh)

print(data['issuer'])
print(data['jwks_uri'])
PY
  )

  issuer="${key_specs[0]:?missing issuer}"
  jwks_uri="${key_specs[1]:?missing jwks uri}"

  curl -skf "$jwks_uri" -o "$jwks_file"

  mapfile -t key_specs < <(python3 - "$jwks_file" <<'PY'
import json
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    data = json.load(fh)

index = 0
for key in data.get('keys', []):
    if key.get('kty') != 'RSA':
        continue
    if key.get('alg', 'RS256') != 'RS256':
        continue
    if not all(field in key for field in ('kid', 'n', 'e')):
        continue
    index += 1
    print("\t".join([
        f"/Common/manual_jwk_GoogleProvider_{index}",
        key['kid'],
        key['n'],
        key['e'],
    ]))
PY
  )

  if [ "${#key_specs[@]}" -eq 0 ]; then
    echo "No usable Google JWKS signing keys found" >&2
    return 1
  fi

  for i in $(seq 1 10); do
    "${auth_header[@]}" -X DELETE "${api_base}/jwk-config/~Common~manual_jwk_GoogleProvider_${i}" >/dev/null 2>&1 || true
  done
  "${auth_header[@]}" -X DELETE "${api_base}/jwt-config/~Common~manual_jwt_GoogleProvider" >/dev/null 2>&1 || true

  for spec in "${key_specs[@]}"; do
    IFS=$'\t' read -r name kid modulus exponent <<<"$spec"
    key_names+=("$name")
    "${auth_header[@]}" -X POST "${api_base}/jwk-config" \
      -d "{\"name\":\"${name##*/}\",\"algType\":\"RS256\",\"keyId\":\"${kid}\",\"keyType\":\"rsa\",\"keyUse\":\"signing\",\"modulus\":\"${modulus}\",\"publicExponent\":\"${exponent}\"}" >/dev/null
  done

  "${auth_header[@]}" -X POST "${api_base}/jwt-config" \
    -d "{\"name\":\"manual_jwt_GoogleProvider\",\"issuer\":\"${issuer}\",\"allowedSigningAlgorithms\":[\"RS256\"]}" >/dev/null

  for name in "${key_names[@]}"; do
    "${auth_header[@]}" -X POST "${api_base}/jwt-config/~Common~manual_jwt_GoogleProvider/allowed-keys" \
      -d "{\"name\":\"${name##*/}\"}" >/dev/null
  done
}

ensure_google_oauth_server() {
  local create_cmd=(client-id "${GOOGLE_OAUTH_CLIENT_ID:?missing GOOGLE_OAUTH_CLIENT_ID}"
    client-secret "${GOOGLE_OAUTH_CLIENT_SECRET:?missing GOOGLE_OAUTH_CLIENT_SECRET}"
    client-serverssl-profile-name /Common/apm-default-serverssl
    dns-resolver-name /Common/f5-aws-dns
    provider-name /Common/GoogleProvider)
  local modify_cmd=(client-id "${GOOGLE_OAUTH_CLIENT_ID:?missing GOOGLE_OAUTH_CLIENT_ID}"
    client-secret "${GOOGLE_OAUTH_CLIENT_SECRET:?missing GOOGLE_OAUTH_CLIENT_SECRET}"
    client-serverssl-profile-name /Common/apm-default-serverssl
    dns-resolver-name /Common/f5-aws-dns)

  if tmsh list apm aaa oauth-server /Common/GoogleOAuthServer >/dev/null 2>&1; then
    tmsh modify apm aaa oauth-server /Common/GoogleOAuthServer "${modify_cmd[@]}"
  else
    tmsh create apm aaa oauth-server /Common/GoogleOAuthServer "${create_cmd[@]}"
  fi
}

cleanup_tlsrenewal_partition() {
  delete_if_exists "ltm virtual /TLSRenewal/vip1_app/vip1_service"
  delete_if_exists "ltm virtual /TLSRenewal/vip2_app/vip2_service"
  delete_if_exists "ltm pool /TLSRenewal/vip1_app/vip1_pool"
  delete_if_exists "ltm pool /TLSRenewal/vip2_app/vip2_pool"
  delete_if_exists "ltm node /TLSRenewal/198.19.255.254"
  delete_if_exists "ltm rule /TLSRenewal/vip1_app/vip1_rule"
  delete_if_exists "ltm rule /TLSRenewal/vip2_app/vip2_rule"
  delete_if_exists "apm aaa localdb /TLSRenewal/ContractorDB"
  delete_if_exists "apm aaa localdb /TLSRenewal/Contractors"

  delete_if_exists "sys folder /TLSRenewal/vip1_app"
  delete_if_exists "sys folder /TLSRenewal/vip2_app"

  if tmsh list auth partition /TLSRenewal >/dev/null 2>&1; then
    tmsh delete auth partition /TLSRenewal >/dev/null 2>&1 || tmsh delete sys folder /TLSRenewal >/dev/null 2>&1 || true
  fi
}

cleanup_obsolete_common_apm_objects() {
  delete_if_exists "apm policy policy-item /Common/contractor-access_act_oauth_logon_page_modern"
  delete_if_exists "apm policy agent logon-page /Common/contractor-access_act_oauth_logon_page_modern_ag"
  delete_if_exists "apm policy customization-group /Common/contractor-access_act_oauth_logon_page_modern_ag"
}

ensure_customization_group() {
  local name="$1"
  local source="$2"
  local type="$3"

  if tmsh list apm policy customization-group "$name" >/dev/null 2>&1; then
    return 0
  fi

  if [ "$type" = "none" ]; then
    tmsh create apm policy customization-group "$name" source "$source"
  else
    tmsh create apm policy customization-group "$name" source "$source" type "$type"
  fi
}

ensure_customization_groups() {
  ensure_customization_group /Common/contractor-access_act_oauth_logon_page_bootstrap_ag standard logon
  ensure_customization_group /Common/ContractorRDP_resource_remote_desktop_customization standard resource-remote-desktop
  ensure_customization_group /Common/ContractorsCP_secure_access_client_customization standard secure-access-client
  ensure_customization_group /Common/F5-Website_resource_webtop_link_customization standard resource-webtop-link
  ensure_customization_group /Common/contractor-access_end_deny_ag_logout modern logout
  ensure_customization_group /Common/contractor-access_eps modern eps
  ensure_customization_group /Common/contractor-access_errormap modern errormap
  ensure_customization_group /Common/contractor-access_framework_installation modern framework-installation
  ensure_customization_group /Common/contractor-access_general_ui modern general-ui
  ensure_customization_group /Common/contractor-access_logout modern logout
  ensure_customization_group /Common/webtop-win_customization modern webtop
}

apply_localdb_sql() {
  local db_pw

  db_pw="$(perl -MPassCrypt -nle 'print PassCrypt::decrypt_password($_)' /var/db/mysqlpw)"
  mysql -uroot -p"${db_pw}" < "${SQL_FILE}"
}

ensure_google_provider
wait_for_google_jwt_config
ensure_manual_google_jwt_config
curl -sk -u "bigipuser:${BIGIP_PASSWORD}" -H 'Content-Type: application/json' -X PATCH \
  https://localhost:443/mgmt/tm/apm/aaa/oauth-provider/~Common~GoogleProvider \
  -d '{"useAutoJwtConfig":"false","manualJwtConfigName":"/Common/manual_jwt_GoogleProvider"}' >/dev/null
ensure_google_oauth_server
ensure_customization_groups
cleanup_tlsrenewal_partition
cleanup_obsolete_common_apm_objects
ensure_customization_group /Common/contractor-access_act_oauth_logon_page_bootstrap_ag standard logon
tmsh list apm policy customization-group /Common/contractor-access_act_oauth_logon_page_bootstrap_ag >/dev/null

tmsh load sys config merge file "${CONFIG_FILE}" verify
tmsh load sys config merge file "${CONFIG_FILE}"
tmsh modify apm profile access /Common/contractor-access \
  customization-group /Common/contractor-access_logout \
  eps-group /Common/contractor-access_eps \
  errormap-group /Common/contractor-access_errormap \
  framework-installation-group /Common/contractor-access_framework_installation \
  general-ui-group /Common/contractor-access_general_ui \
  generation-action increment
tmsh modify apm profile access /Common/contractor-access generation-action increment

apply_localdb_sql

tmsh save sys config
