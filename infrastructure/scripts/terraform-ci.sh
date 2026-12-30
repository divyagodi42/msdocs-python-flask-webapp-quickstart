#!/usr/bin/env bash
set -euo pipefail
umask 077

# Run from infrastructure/: bash scripts/terraform-ci.sh <command>.
# Plan commands accept a saved-plan path (default tfplan); plan-changes also
# accepts an output path (default plan-changes.json) and prints the fingerprint.

fail() { printf '%s\n' "$*" >&2; exit 1; }

state_container=msdocs-python-flask-webapp-quickstart-dev-tfstate
state_key=msdocs-pytho-dev.tfstate

probe_state_blob() (
  local assertion storage_token blob_url request_date
  [[ ${ARM_TENANT_ID:-} =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || fail 'A valid Azure tenant ID is required.'
  [[ ${TF_STATE_STORAGE_ACCOUNT:-} =~ ^[a-z0-9]{3,24}$ ]] || fail 'A valid Terraform state storage account is required.'
  assertion=$(printf 'Authorization: Bearer %s\n' "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?OIDC request token is required}" |
    curl --fail --silent --show-error --max-time 30 --header @- \
      "${ACTIONS_ID_TOKEN_REQUEST_URL:?OIDC request URL is required}&audience=api%3A%2F%2FAzureADTokenExchange" |
    jq -er '.value | strings | select(length > 0)') || fail 'Cannot obtain the preview OIDC assertion.'
  storage_token=$(printf '%s' "$assertion" |
    curl --fail --silent --show-error --max-time 30 \
      --data-urlencode 'client_assertion@-' \
      --data-urlencode "client_id=${ARM_CLIENT_ID:?Azure client ID is required}" \
      --data-urlencode 'client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer' \
      --data-urlencode 'grant_type=client_credentials' \
      --data-urlencode 'scope=https://storage.azure.com/.default' \
      "https://login.microsoftonline.com/${ARM_TENANT_ID}/oauth2/v2.0/token" |
    jq -er '.access_token | strings | select(length > 0)') || fail 'Cannot obtain an Azure Storage access token for the preview.'
  blob_url="https://${TF_STATE_STORAGE_ACCOUNT}.blob.core.windows.net/${state_container}/${state_key}"
  request_date=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')
  printf 'Authorization: Bearer %s\n' "$storage_token" |
    curl --silent --show-error --head --max-time 30 --header @- \
      --header 'x-ms-version: 2023-11-03' --header "x-ms-date: $request_date" \
      --output /dev/null --write-out '%{http_code}:%header{x-ms-error-code}' "$blob_url"
)

init_backend() {
  : "${TF_STATE_RESOURCE_GROUP:?State resource group is required}"
  # Only the deployment preview can use local state; apply and other operations
  # that need the remote backend must retain it.
  if [[ ${GITHUB_WORKFLOW:-} == 'Deploy infrastructure' && ${GITHUB_JOB:-} == plan-dev ]]; then
    local result state_dir override
    result=$(probe_state_blob) || fail 'Cannot check whether the dev state blob exists.'
    case "$result" in
      200:) ;;
      404:BlobNotFound)
        echo 'No remote dev state yet; planning with temporary local state.'
        state_dir=$(mktemp -d "${RUNNER_TEMP:?Runner temporary directory is required}/dev-plan-state.XXXXXX")
        override=zz_ci_backend_override.tf.json
        # The following plan command needs this override until the runner is
        # discarded. Refuse to replace any existing configuration file.
        (set -o noclobber; jq -n --arg path "$state_dir/terraform.tfstate" \
          '{terraform:{backend:{local:{path:$path}}}}' > "$override") || fail 'Cannot create the temporary backend override.'
        terraform init -input=false -reconfigure
        return
        ;;
      *) fail "Azure state probe failed ($result); refusing to plan from empty state." ;;
    esac
  fi
  terraform init -input=false -reconfigure \
    -backend-config="resource_group_name=${TF_STATE_RESOURCE_GROUP:?State resource group is required}" \
    -backend-config="storage_account_name=${TF_STATE_STORAGE_ACCOUNT:?State storage account is required}" \
    -backend-config="container_name=$state_container" \
    -backend-config="key=$state_key" \
    -backend-config=use_azuread_auth=true -backend-config=use_oidc=true
}

read_plan() {
  terraform show -json "${1:-tfplan}" | jq -ce -s '
    def valid_change:
      (.address | type == "string") and (.mode == "managed" or .mode == "data")
      and (.type | type == "string") and
      (.change.actions | type == "array" and length > 0 and all(.[]; type == "string"));
    if length == 1 and (.[0] | type == "object") and
      (.[0] | if has("resource_changes") then
        (.resource_changes | type == "array" and all(.[]; valid_change))
      else has("format_version") and (has("planned_values") or has("configuration")) end)
    then .[0] else error("Invalid saved Terraform plan JSON") end
  '
}

# Use one filter for both identities. Take strings from every identity data
# source, including nested values. Treat them as literals (not jq regexes).
normalize_plan() {
  jq -ceS '
    def identity_source:
      .mode == "data" and (.type | IN("azurerm_client_config", "aws_caller_identity",
        "aws_iam_session_context", "google_client_openid_userinfo"));
    def modules: ., (.child_modules[]? | modules);
    def literal_regex:
      explode | map(. as $c | if ([92,46,94,36,124,63,42,43,40,41,91,93,123,125] | index($c)) != null
        then [92,$c] else [$c] end) | flatten | implode;
    def scrub($pattern):
      if $pattern == "" then .
      elif type == "string" then gsub($pattern; "<pipeline-identity>")
      elif type == "array" then map(scrub($pattern))
      elif type == "object" then
        length as $count | with_entries(.key |= scrub($pattern) | .value |= scrub($pattern))
        | if length == $count then . else error("Identity normalization produced duplicate keys") end
      else . end;
    [.prior_state.values.root_module | modules | .resources[]? | select(identity_source)
      | .values | .. | strings | select(length > 0)] | unique
      | sort_by([-length, .]) | map(literal_regex) | join("|")
  ' > /dev/null
}

canonical_changes() {
  jq -ceS '
    def identity_source:
      .mode == "data" and (.type | IN("azurerm_client_config", "aws_caller_identity",
        "aws_iam_session_context", "google_client_openid_userinfo"));
    def modules: ., (.child_modules[]? | modules);
    def literal_regex:
      explode | map(. as $c | if ([92,46,94,36,124,63,42,43,40,41,91,93,123,125] | index($c)) != null
        then [92,$c] else [$c] end) | flatten | implode;
    def scrub($pattern):
      if $pattern == "" then .
      elif type == "string" then gsub($pattern; "<pipeline-identity>")
      elif type == "array" then map(scrub($pattern))
      elif type == "object" then
        length as $count | with_entries(.key |= scrub($pattern) | .value |= scrub($pattern))
        | if length == $count then . else error("Identity normalization produced duplicate keys") end
      else . end;
    ([.prior_state.values.root_module | modules | .resources[]? | select(identity_source)
      | .values | .. | strings | select(length > 0)] | unique
      | sort_by([-length, .]) | map(literal_regex) | join("|")) as $pattern
    | [.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])
        | {address, actions: .change.actions, after: .change.after,
           after_unknown: .change.after_unknown, replace_paths: .change.replace_paths}
        | .after |= scrub($pattern) | .after_unknown |= scrub($pattern)
        | .replace_paths |= scrub($pattern) | .address |= scrub($pattern)]
    | sort_by([.address, .actions, .after, .after_unknown, .replace_paths])
  '
}

plan_digest() {
  local result
  result=$(canonical_changes | sha256sum) || return 1
  printf '%s\n' "${result%% *}"
}

fingerprint() {
  read_plan "${1:-tfplan}" | plan_digest
}

plan_changes() {
  local plan digest artifact
  plan=$(read_plan "${1:-tfplan}") || fail 'Cannot read the saved plan.'
  digest=${3:-}
  if [[ -z $digest ]]; then
    digest=$(plan_digest <<< "$plan") || fail 'Cannot fingerprint the saved plan.'
  elif [[ ! $digest =~ ^[0-9a-f]{64}$ ]]; then
    fail 'Cannot render the plan artifact with an invalid fingerprint.'
  fi
  artifact=$(jq -ceS --arg sha256 "$digest" '
    def first_block: if type == "array" then .[0] // {} elif type == "object" then . else {} end;
    def fact_scalar: if type == "string" or type == "number" then . else null end;
    def first_fact($values): [$values[] | fact_scalar | select(. != null)][0];
    def switches($fields):
      ["public_network_access_enabled", "public_network_access", "allow_blob_public_access",
       "allow_nested_items_to_be_public", "publicly_accessible", "internet_ingestion_enabled",
       "internet_query_enabled", "internet_ingestion_access_type", "internet_query_access_type",
       "infrastructure_encryption_enabled", "end_to_end_tls_encryption_enabled", "encryption_enabled",
       "disk_encryption_enabled", "https_only"] as $keys
      | reduce $keys[] as $k ({}; if ($fields[$k] | type) == "boolean" then
          .[$k] = $fields[$k] elif ($fields[$k] | type) == "string" then
          ($fields[$k] | ascii_downcase) as $value
          | if $value == "enabled" or $value == "disabled" then .[$k] = ($value == "enabled") else . end
        else . end);
    [.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])]
    | sort_by(.address) as $changes
    | {sha256: $sha256,
       changes: [$changes[:500][] | {address, type, actions: .change.actions}],
       facts: [$changes[:500][] | select(any(.change.actions[]; . == "create" or . == "update"))
         | (.change.after // {}) as $a | ($a.site_config | first_block) as $site
         | {address, type,
            region: first_fact([$a.location, $a.region]),
            tags: ($a.tags // {} | keys | map(ascii_downcase) | unique),
            size: first_fact([$a.sku_name, ($a.sku | first_block | .name), $a.sku, $a.size, $a.vm_size]),
            tls: ([$a.minimum_tls_version, $a.min_tls_version, $a.min_tls_version_enforced,
                   $site.minimum_tls_version, $site.min_tls_version, $site.scm_minimum_tls_version]
                 | map(fact_scalar | select(. != null) | tostring) | sort | .[0]),
            acl: first_fact([($a.network_acls | first_block | .default_action),
                  ($a.network_rules | first_block | .default_action), $site.ip_restriction_default_action]),
            switches: switches($a)}]}
  ' <<< "$plan") || fail 'Cannot render the plan artifact.'
  printf '%s\n' "$artifact" > "${2:-plan-changes.json}"
  printf '%s\n' "$digest"
}

approved_plan() {
  local approved=${APPROVED_PLAN_SHA256:-} actual
  [[ $approved =~ ^[0-9a-f]{64}$ ]] || fail 'The approved plan fingerprint is missing or invalid.'
  [[ $approved != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]] || fail 'An empty fingerprint cannot approve a plan.'
  actual=$(fingerprint "${1:-tfplan}") || fail 'Cannot fingerprint the saved plan.'
  [[ $actual == "$approved" ]] || fail 'The saved plan differs from the approved plan. Review a new plan before applying.'
  printf '%s\n' 'The saved plan matches the approved fingerprint.'
}

freeze() {
  local config=${DEPLOY_FREEZE:-} environment=${FREEZE_ENVIRONMENT:-dev}
  [[ -n $config ]] || return 0
  local now record kind targets start end note expires='' matched='' exception=''
  local number='(0|[1-9][0-9]{0,11})' target='(\*|[a-zA-Z0-9_-]+(\|[a-zA-Z0-9_-]+)*)'
  local until_re="^until,${number}$" freeze_re="^freeze,${target},${number},${number},([^,]+)$"
  local open_re="^open,${target},${number},([^,]+)$"
  local -a records
  [[ $config != *$'\n'* && $config != *$'\r'* && $config != ';'* && $config != *';' && $config != *';;'* ]] || fail 'Unreadable deployment freeze list.'
  IFS=';' read -r -a records <<< "$config"
  now=$(date -u +%s) || fail 'Cannot read the current time for the freeze guard.'
  for record in "${records[@]}"; do
    if [[ $record =~ $until_re ]]; then
      [[ -z $expires ]] || fail 'Unreadable deployment freeze list: multiple expiry records.'
      expires=${BASH_REMATCH[1]}
      continue
    fi
    if [[ $record =~ $freeze_re ]]; then
      IFS=',' read -r kind targets start end note <<< "$record"
      (( start < end )) || fail 'Unreadable deployment freeze list: invalid freeze interval.'
      if [[ $targets == '*' || "|$targets|" == *"|$environment|"* ]] && (( start <= now && now < end )); then
        matched=$note
      fi
    elif [[ $record =~ $open_re ]]; then
      IFS=',' read -r kind targets end note <<< "$record"
      if [[ $targets == '*' || "|$targets|" == *"|$environment|"* ]] && (( now < end )); then
        exception=$note
      fi
    else
      fail 'Unreadable deployment freeze list.'
    fi
  done
  if [[ -n $expires ]] && (( now > expires )); then
    printf '%s\n' 'Deployment freeze list is out of date; proceeding.'
  elif [[ -n $exception ]]; then
    printf 'Deployment freeze exception for %s granted by %s.\n' "$environment" "$exception"
  elif [[ -n $matched ]]; then
    fail "Deployments to $environment are frozen: $matched"
  fi
}

policies() (
  local repo list entry path temp asset base
  local version=0.62.0
  local -a args=()
  repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
  list="$repo/.github/policy/plan.list"
  [[ -e $list || -L $list ]] || { printf '%s\n' 'No saved-plan policies are configured.'; exit 0; }
  [[ -f $list && -r $list ]] || fail 'The policy list is not readable.'
  while IFS= read -r entry || [[ -n $entry ]]; do
    entry=${entry%$'\r'}
    [[ $entry =~ ^[[:space:]]*($|\#) ]] && continue
    [[ $entry != /* ]] || fail 'Policy paths must be relative to the repository.'
    path="$repo/$entry"
    [[ -f $path ]] || path="$(dirname -- "$list")/$entry"
    path=$(realpath -e -- "$path") || fail "Cannot resolve policy: $entry"
    [[ $path == "$repo/"* && -f $path && -r $path ]] || fail "Cannot read repository policy: $entry"
    args+=(--policy "$path")
  done < "$list"
  ((${#args[@]} > 0)) || fail 'The policy list exists but names no policies.'
  temp=$(mktemp -d)
  trap 'rm -rf -- "$temp"' EXIT
  read_plan "${1:-tfplan}" > "$temp/plan.json" || fail 'Cannot read the saved plan for policy evaluation.'
  asset="conftest_${version}_Linux_x86_64.tar.gz"
  base="https://github.com/open-policy-agent/conftest/releases/download/v${version}"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --output "$temp/$asset" "$base/$asset" || fail 'Cannot download Conftest.'
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --output "$temp/checksums.txt" "$base/conftest_${version}_checksums.txt" || fail 'Cannot download the Conftest checksums.'
  (
    cd -- "$temp"
    awk -v asset="$asset" '$2 == asset || $2 == "*" asset {print}' checksums.txt > checksum
    [[ $(wc -l < checksum) -eq 1 ]] || fail 'Expected one checksum for the Conftest archive.'
    sha256sum --check --status --strict checksum || fail 'Conftest archive checksum does not match.'
    tar -xzf "$asset" -- conftest
  )
  "$temp/conftest" test --all-namespaces "${args[@]}" "$temp/plan.json" || fail 'Saved-plan policy evaluation failed.'
)

data_loss() {
  local environment=${DATA_LOSS_ENVIRONMENT:-${FREEZE_ENVIRONMENT:-dev}} deletions
  deletions=$(read_plan "${1:-tfplan}" | jq -er '
    [.resource_changes[]? | select(.mode == "managed" and any(.change.actions[]; . == "delete"))
     | select(.type | IN(
       "azurerm_postgresql_flexible_server", "azurerm_postgresql_flexible_server_database",
       "azurerm_mysql_flexible_server", "azurerm_mysql_flexible_database", "azurerm_mssql_server",
       "azurerm_mssql_database", "azurerm_cosmosdb_account", "azurerm_cosmosdb_mongo_database",
       "azurerm_redis_cache", "azurerm_storage_account", "azurerm_storage_container", "azurerm_key_vault",
       "azurerm_key_vault_secret", "azurerm_servicebus_namespace", "azurerm_servicebus_queue",
       "azurerm_eventhub_namespace", "azurerm_eventhub")) | .address] | unique | join("\n")
  ') || fail 'Cannot inspect the saved plan for data loss.'
  [[ -n $deletions ]] || return 0
  printf 'Data stores deleted or replaced by the saved plan:\n%s\n' "$deletions"
  [[ ${CONFIRM_DATA_LOSS:-} == "$environment" ]] || fail "Data loss requires confirmation matching $environment."
}

drift_report() {
  local plan report
  plan=$(read_plan "${1:-tfplan}") || fail 'Cannot read the refresh-only plan.'
  report=$(jq -ce --slurpfile inventory "${2:-inventory.json}" '
    def changed_keys($before; $after):
      (($before | keys) + ($after | keys) | unique)
      | map(. as $key | select(($before | has($key)) != ($after | has($key))
                              or $before[$key] != $after[$key]));
    if ($inventory | length) != 1 or ($inventory[0] | type) != "array" then
      error("Expected one Azure inventory array")
    else
      {drift_check: 1, tool: "terraform", cloud: "azure", pipeline: [],
       state: {
         resource_drift: [(.resource_drift // [] | arrays | .[])
           | (.change.before // {}) as $before | (.change.after // {}) as $after
           | {address, mode, type, module_address,
              change: {actions: .change.actions, before: {id: $before.id},
                       changed: changed_keys($before; $after)}}],
         prior_state: {values: {root_module: {resources: [
           .prior_state.values.root_module | objects | recurse(.child_modules[]?)
           | .resources[]? | select(.mode == "managed") | {mode, values: {id: .values.id}}
         ]}}}
       },
       inventory: [$inventory[0][] | {id, name, type, location, resourceGroup, createdBy, lastModifiedBy}]}
    end
  ' <<< "$plan") || fail 'Cannot render the sanitized drift report.'
  printf '%s\n' "$report" > "${3:-drift.json}"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  command=${1:-}
  if (($# > 0)); then shift; fi
  case "$command" in
    init|init-backend) init_backend "$@" ;;
    fingerprint) fingerprint "$@" ;;
    plan-changes|plan-report) plan_changes "$@" ;;
    drift-report) drift_report "$@" ;;
    freeze) freeze "$@" ;;
    approved-plan) approved_plan "$@" ;;
    policies) policies "$@" ;;
    data-loss) data_loss "$@" ;;
    *) fail 'Usage: terraform-ci.sh {init|fingerprint|plan-changes|drift-report|freeze|approved-plan|policies|data-loss}' ;;
  esac
fi
