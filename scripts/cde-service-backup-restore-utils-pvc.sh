#!/bin/bash

# Private Cloud (PvC) variant of cde-service-backup-restore-utils.sh.
#
# It augments native CDE Backup & Restore (BnR) with Airflow connections & variables,
# exactly like the Public Cloud script, but drives the DEX control plane with signed
# `cdpcurl` REST calls instead of the CDP CLI (`cdp de ...`), which is not available
# on Private Cloud.
#
# Requirements on the host running this script:
#   - cdpcurl  (pip install cdpcurl) with a CDP profile configured in ~/.cdp/credentials
#   - cde      (CDE CLI) configured for access-key auth against the PvC control plane
#   - kubectl  authenticated against the service's Kubernetes cluster
#   - jq
#
# The control-plane endpoint must be provided via --cdp-endpoint, the CDP_ENDPOINT_URL
# environment variable, or the properties file. cdpcurl signs each request with the
# Ed25519 key pair stored in ~/.cdp/credentials.

set -e # Any subsequent(*) commands which fail will cause the shell script to exit immediately

export CDE_UTIL_HOME_DIR=${PWD}
export CDE_BR_UTIL_PROP_FILE_PATH="${CDE_UTIL_HOME_DIR}/cde-service-backup-restore-utils-pvc.properties"

CDE_CLUSTER_ID_OLD=""
CDE_CLUSTER_ID_NEW=""
BACKUP_BASE_DIR=""

#### common parts begin ####
# The run_cmd() function has a bug which is also present in cde-utils.sh. It first forms the `cmd`
# variable which has `bash -c {command_to_execute}` then it again calls the `cmd` wrapped in another
# shell as `bash -c ${cmd}`. This leads to problem when yq's syntax for nested special characters is used
# Refer: https://mikefarah.gitbook.io/yq/operators/traverse-read#nested-special-characters
#
# The run_cmd() function gets called in multiple places so for now to fix the bug (and minimise the impact)
# where username has dot(.) [DEX-12768] or any special characters, the v2 functions has been added.
# We'll address the original bug later which has quite wide testing scope.
cmd_v2() {
    cmd="bash -c \"$1\""
    log_info "Running command: ${cmd}"
    bash -c "$1"
    exit_code="$?"
    return "$exit_code"
}

# used with commands that are intermediate steps, which should only be logged verbosely, and should not be affected by dry-run feature in the future. 
cmd_mid() {
    cmd="bash -c \"$1\""
    log_debug "Running command: ${cmd}"
    bash -c "$1"
    exit_code="$?"
    return "$exit_code"
}

log_info() {
  now="$(date +'%Y-%m-%d %T,%3N')"
  echo "${now} [INFO] ${1}" 1>&2
}

log_error() {
  error="$1"
  now="$(date +'%Y-%m-%d %T,%3N')"
  echo "${now} [ERROR] ${error}" 1>&2
}

log_debug() {
  if [[ -n "$CDE_DEBUG" ]]; then 
    now="$(date +'%Y-%m-%d %T,%3N')"
    echo "${now} [DEBUG] ${1}" 1>&2
  fi
}

# run command and process the result with jq
# input: data_name, cmd, data_key
# output: data
cmd_return_data() {
  local data_name="$1"
  local cmd="$2"
  local data_key="$3"

  if [[ -n "$data_name" ]]; then
    log_debug "Getting $data_name with command: $cmd"
  fi

  set +e
  data=$(eval "$cmd")
  rc=$?
  set -e
  if [ $rc -gt 0 ]; then
    log_error "The following command failed with exit code $rc:\n  $cmd"
    exit $rc
  fi
  # it is too verbose to log the command output, in case it is needed, uncomment the following line
  # log_debug "Got command output: $data"

  if [[ -n "$data_key" ]]; then
    set +e
    data=$(echo "$data" | jq -r "$data_key")
    rc=$?
    set -e
    if [ $rc -gt 0 ]; then
      log_debug "Output of the command $cmd:\n $data"
      log_error "Failed to extract $data_key from output of command:\n $cmd"
      exit $rc
    fi
    log_debug "Extracted $data_key from output: $data"
  fi

  echo "$data"
}

#### common parts end ####

#### cdpcurl REST helpers begin ####
# All control-plane interactions go through these two helpers, which sign the request
# using the CDP credentials via cdpcurl. `-f string` makes cdpcurl print the raw
# response body (instead of a bytes literal) so that it can be piped to jq.

# input: path (e.g. /cluster/xxx), output: response body on stdout
dex_api_get() {
  local path="$1"
  local url="${CDP_ENDPOINT_URL}/dex/api/v1${path}"
  log_debug "cdpcurl GET ${url}"
  # shellcheck disable=SC2086
  cdpcurl $CDP_CURL_OPTIONS -f string -X GET "$url"
}

# input: path, body(JSON string). output: response body on stdout
dex_api_post() {
  local path="$1"
  local body="$2"
  local url="${CDP_ENDPOINT_URL}/dex/api/v1${path}"
  local tmp
  tmp=$(mktemp)
  printf '%s' "$body" > "$tmp"
  log_debug "cdpcurl POST ${url} body=${body}"
  set +e
  # shellcheck disable=SC2086
  cdpcurl $CDP_CURL_OPTIONS -f string -X POST -d "@${tmp}" "$url"
  local rc=$?
  set -e
  rm -f "$tmp"
  return $rc
}

# fetch a single backup record by ID via POST /cluster/backup/list.
# input: backup_id, output: the raw BackupListResponse JSON on stdout
get_backup_record() {
  local backup_id="$1"
  local body resp rc
  body=$(jq -n --arg f "id[eq]${backup_id}" '{filter:[$f], include_deleted:true}')
  set +e
  resp=$(dex_api_post "/cluster/backup/list" "$body")
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    log_error "Failed to list backup $backup_id (exit $rc): $resp"
    exit $rc
  fi
  echo "$resp"
}
#### cdpcurl REST helpers end ####

# parse $base_dir/vcs-$cluster_id.json to get the vc ids, names and API endpoints into
# lists VC_IDS, VC_NAMES and VC_ENDPOINTS.
# input: cluster_id, base_dir
# output: VC_IDS, VC_NAMES, VC_ENDPOINTS
parse_vcs() {
  local cluster_id="$1"
  local base_dir="$2"

  if [ ! -d "$base_dir" ]; then
    cmd_mid "mkdir -p $base_dir"
  fi
  local vc_file="${base_dir}/vcs-${cluster_id}.json"

  # try to list app instances via the control-plane REST API and refresh the cache.
  # if the cluster is not reachable or returns no installed VCs, fall back to the cached file.
  set +e
  local result
  result=$(dex_api_get "/cluster/${cluster_id}/instance" 2>/dev/null)
  local rc=$?
  set -e

  if [ $rc -eq 0 ] && echo "$result" | jq -e 'type=="array"' >/dev/null 2>&1; then
    local installed
    # Match the backend backup logic, which backs up both AppInstalled and AppPaused VCs.
    installed=$(echo "$result" | jq '[.[] | select(.status == "AppInstalled" or .status == "AppPaused")] | sort_by(.name)')
    if [[ "$(echo "$installed" | jq 'length')" -gt 0 ]]; then
      echo "$installed" > "$vc_file"
      log_debug "Successfully wrote VCs to $vc_file"
    else
      log_info "Could not get any backup-eligible (AppInstalled/AppPaused) VCs for cluster $cluster_id, will try the cached file $vc_file."
    fi
  else
    log_info "Could not query VCs for cluster $cluster_id, will try the cached file $vc_file."
  fi

  if [ ! -f "$vc_file" ]; then
    log_error "Could not get VCs info for cluster $cluster_id, and no cached file exists at $vc_file."
    exit 1
  fi

  # Extract vcId, vcName and API endpoint, already filtered to AppInstalled/AppPaused and sorted by name.
  # shellcheck disable=SC2207
  VC_IDS=($(jq -r '.[].id' "$vc_file"))
  if [[ ${#VC_IDS[@]} -eq 0 ]]; then
    log_error "No backup-eligible (AppInstalled/AppPaused) VCs found for cluster $cluster_id."
    exit 1
  fi
  # shellcheck disable=SC2207
  VC_NAMES=($(jq -r '.[].name' "$vc_file"))
  # a VC API URL on PvC comes directly from appInfo.dexApiUrl, e.g.
  # "https://8vqvpnpb.cde-z5kgzqpg.apps.example.com/dex/api/v1"
  # shellcheck disable=SC2207
  VC_ENDPOINTS=($(jq -r '.[].appInfo.dexApiUrl // "" | sub("^http://"; "https://")' "$vc_file"))
}

# input: backup_id
# CP backup status is one of: pending, completed, partial, failed, cancelled, deleted, timed-out.
# Waits at most CDE_BACKUP_WAIT_TIMEOUT_SECS (default 3600s) before giving up on a stuck pending backup.
wait_for_backup_completion() {
  local backup_id=$1
  local timeout_secs="${CDE_BACKUP_WAIT_TIMEOUT_SECS:-3600}"
  local start_time
  start_time=$(date +%s)
  while true; do
    local record backup_status error_msg
    record=$(get_backup_record "$backup_id")
    backup_status=$(echo "$record" | jq -r '.BackupInfo[0].status // empty')
    error_msg=$(echo "$record" | jq -r '.BackupInfo[0].errorMsg // empty')

    case "$backup_status" in
      completed)
        log_info "Backup $backup_id completed successfully"
        break
        ;;
      pending)
        local elapsed=$(( $(date +%s) - start_time ))
        if [ "$elapsed" -ge "$timeout_secs" ]; then
          log_error "Timed out after ${elapsed}s waiting for backup $backup_id to complete (still 'pending'). Increase CDE_BACKUP_WAIT_TIMEOUT_SECS to wait longer."
          exit 1
        fi
        log_info "Backup $backup_id status: $backup_status. Waiting... (${elapsed}s/${timeout_secs}s)"
        sleep 6
        ;;
      partial)
        log_error "Backup $backup_id completed with status 'partial': some items failed to be backed up.${error_msg:+ Error: $error_msg}"
        exit 1
        ;;
      failed)
        log_error "Backup $backup_id failed.${error_msg:+ Error: $error_msg}"
        exit 1
        ;;
      cancelled | deleted | timed-out)
        log_error "Backup $backup_id ended with status '$backup_status'.${error_msg:+ Error: $error_msg}"
        exit 1
        ;;
      "")
        log_error "Could not determine status for backup $backup_id (no record returned)."
        exit 1
        ;;
      *)
        log_error "Backup $backup_id returned unexpected status '$backup_status'.${error_msg:+ Error: $error_msg}"
        exit 1
        ;;
    esac
  done
}

# input: cluster_id
wait_for_cluster_restore() {
  local cluster_id="$1"
  last_log_time=$(date +%s) # Track the last time we logged information
  
  while true; do
    cmd="dex_api_get /cluster/${cluster_id}/initialization-status"
    init_status=$(cmd_return_data "initialization status" "$cmd" '.status')

    current_time=$(date +%s)                 #compute the current time in each iteration
    log_time_diff=$((current_time - last_log_time)) # Time since the last log

    if [ "$init_status" == "Initialized" ]; then
      log_info "Service and virtual clusters creation for $cluster_id completed successfully"
      break
    elif [ "$init_status" == "Provisioning" ] || [ "$init_status" == "Initializing" ]; then
      # Log less frequently (e.g., every 5 minutes) to avoid overwhelming logs
      if [ $log_time_diff -ge 300 ]; then
        log_info "Service and virtual clusters creation status: $init_status. Waiting..."
        last_log_time=$current_time
      fi
      sleep 120
    else
      log_error "Service and virtual clusters creation for $cluster_id failed: $init_status"
      exit 1
    fi
  done
}

# downloads the kubeconfig file for cluster and set it as KUBECONFIG
# input: cluster_id, base_dir
set_kubeconfig() {
  # skip
  if [[ -n "$CDE_SKIP_KUBECONFIG" ]]; then
    log_info "Skipping KUBECONFIG setting. Current KUBECONFIG: $KUBECONFIG"
    return 
  fi
  
  local cluster_id="$1"
  local base_dir="$2"

  if [ ! -d "$base_dir" ]; then
    cmd_mid "mkdir -p $base_dir"
  fi
    
  cmd_mid "cdpcurl $CDP_CURL_OPTIONS -f string ${CDP_ENDPOINT_URL}/dex/api/v1/cluster/${cluster_id}/kubeconfig > $base_dir/kubeconfig-$cluster_id 2> /dev/null"
  
  export KUBECONFIG="$base_dir/kubeconfig-$cluster_id"
  log_info "Setting KUBECONFIG to $KUBECONFIG"
}

# input: backup_id
# output: ENV_CRN
step_get_env_crn() {
  local backup_id="$1"
  ENV_CRN=$(get_backup_record "$backup_id" | jq -r '.BackupInfo[0].environmentCrn // empty')
  if [[ -z "$ENV_CRN" ]]; then
    log_error "Could not resolve environment CRN for backup $backup_id"
    exit 1
  fi
}

# input: backup_id
# output: RELATIVE_PATH
get_relative_path() {
  local backup_id="$1"
  RELATIVE_PATH=$(get_backup_record "$backup_id" | jq -r '.BackupInfo[0].archiveLocation // empty')
}

# input: cluster_id, base_dir
# Note: CDE_BACKUP_NO_CONTENTS_BODY can be specified to control the request body.
step_backup_no_contents() {
  local cluster_id="$1"
  local base_dir="$2"
  local dir="$base_dir/$cluster_id"

  local body="${CDE_BACKUP_NO_CONTENTS_BODY}"
  if [[ -z "$body" ]]; then
    body='{"export_content_options":{"export_jobs":false,"export_job_resources":false,"export_resources":false,"export_resource_credentials":false,"export_credentials":false,"export_credential_secrets":false,"export_runs":false,"validate_archive":false,"job_filter":["created[lt]1970-01-01"]}}'
  fi

  log_info "Backing up service metadata for service $cluster_id"
  local resp
  resp=$(dex_api_post "/cluster/${cluster_id}/export-remote" "$body")
  BACKUP_NO_CONTENTS_ID=$(echo "$resp" | jq -r '.backup_id // empty')
  if [[ -z "$BACKUP_NO_CONTENTS_ID" ]]; then
    log_error "Failed to create metadata backup for service $cluster_id: $resp"
    exit 1
  fi

  cmd_mid "echo $BACKUP_NO_CONTENTS_ID > $dir/.backup-no-contents.id"
  log_info "Taken backup $BACKUP_NO_CONTENTS_ID of metadata for service $cluster_id, checking..."
  wait_for_backup_completion "$BACKUP_NO_CONTENTS_ID"
}

# input: cluster_id, base_dir
# Note: CDE_FULL_BACKUP_BODY can be specified to control the request body (defaults to a full backup).
step_backup_full() {
  local cluster_id="$1"
  local base_dir="$2"
  local dir="$base_dir/$cluster_id"

  local body="${CDE_FULL_BACKUP_BODY:-{}}"

  log_info "Backing up full service $cluster_id"
  local resp
  resp=$(dex_api_post "/cluster/${cluster_id}/export-remote" "$body")
  BACKUP_FULL_ID=$(echo "$resp" | jq -r '.backup_id // empty')
  if [[ -z "$BACKUP_FULL_ID" ]]; then
    log_error "Failed to create full backup for service $cluster_id: $resp"
    exit 1
  fi

  cmd_mid "echo $BACKUP_FULL_ID >$dir/.backup-full.id"
  log_info "Taken full backup $BACKUP_FULL_ID for service $cluster_id, checking..."
  wait_for_backup_completion "$BACKUP_FULL_ID"
}

# input: backup_id, env_crn, service_id, service_name
# output: CDE_CLUSTER_ID_NEW
# Note: CDE_RESTORE_EXTRA_BODY (a JSON object) is deep-merged into the restore request body if set.
step_restore_cluster() {
  local backup_id=$1
  local env_crn=$2
  local service_id=$3
  local service_name=$4

  local body
  body=$(jq -n --arg id "$backup_id" --arg crn "$env_crn" '{backup_id: ($id|tonumber), environment_crn: $crn}')
  if [[ -n "$service_id" ]]; then
    body=$(echo "$body" | jq --arg v "$service_id" '. + {cluster_id: $v}')
  fi
  if [[ -n "$service_name" ]]; then
    body=$(echo "$body" | jq --arg v "$service_name" '. + {cluster_name: $v}')
  fi
  if [[ -n "$CDE_RESTORE_EXTRA_BODY" ]]; then
    body=$(echo "$body" | jq --argjson extra "$CDE_RESTORE_EXTRA_BODY" '. * $extra')
  fi

  log_info "Restoring service from backup $backup_id"
  local resp
  resp=$(dex_api_post "/cluster/backup/restore" "$body")
  CDE_CLUSTER_ID_NEW=$(echo "$resp" | jq -r '.cluster_id // empty')

  if [[ -z "$CDE_CLUSTER_ID_NEW" ]]; then
    log_error "Error when restoring from backup $backup_id: $resp"
    exit 1
  fi
  log_info "Started service restoration $CDE_CLUSTER_ID_NEW from backup $backup_id. Waiting for it to be completed..."
  wait_for_cluster_restore "$CDE_CLUSTER_ID_NEW"
}

# input: cluster_id, base_dir
# output: file $base_dir/$cluster_id/dex-app-xxx.zip
# NOTE: CDE_BACKUP_OPTIONS can be specified to control the behavior of backup command. e.g. --include-active-airflow-pyenv=true
step_backup_vc_contents() {
  local cluster_id="$1"
  local base_dir="$2"
  local dir="$base_dir/$cluster_id"
  
  if [[ -z "$CDE_BACKUP_OPTIONS" ]]; then
    CDE_BACKUP_OPTIONS="--include-jobs=true --include-resources=true --include-credentials=true --include-credential-secrets=true"
    
    cmd_version="cde --version | cut -d' ' -f3"
    log_debug "Getting CDE CLI version with command: $cmd_version"
    cde_version=$(eval "$cmd_version")
    log_debug "Got CDE CLI version $cde_version"
    if ! [[ "$cde_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log_error "Invalid CDE version number: $cde_version"
        exit 1
    fi
    
    if [[ "$(printf '%s\n' "1.21.0" "$cde_version" | sort -V | head -n1)" != "$cde_version" ]]; then
        # Version is greater than 1.21.0
        CDE_BACKUP_OPTIONS="$CDE_BACKUP_OPTIONS --include-active-airflow-pyenv=true"
    fi
    if [[ "$(printf '%s\n' "1.22.0" "$cde_version" | sort -V | head -n1)" != "$cde_version" ]]; then
        # Version is greater than 1.22.0
        CDE_BACKUP_OPTIONS="$CDE_BACKUP_OPTIONS --include-runs=true"
    fi
  fi

  parse_vcs "$cluster_id" "$base_dir"
  local vc_ids=("${VC_IDS[@]}")
  local vc_endpoints=("${VC_ENDPOINTS[@]}")
  for i in "${!vc_ids[@]}"; do
    local vc_id="${vc_ids[$i]}"
    local endpoint="${vc_endpoints[$i]}"
    cmd="$CDE_COMMAND --vcluster-endpoint $endpoint \
               backup create --local-path $dir/$vc_id.zip $CDE_BACKUP_OPTIONS"
    log_info "Backing up contents for VC: $vc_id"
    cmd_v2 "$cmd"
  done
}

# input: cluster_id, cluster_id_old, base_dir
# NOTE: CDE_RESTORE_OPTIONS can be specified to control the behavior of restore command. 
step_restore_vc_contents_from_separate() {
  local cluster_id="$1"
  local cluster_id_old="$2"
  local base_dir="$3"
  # reading from the old cluster dir
  local dir="$base_dir/$cluster_id_old"

  parse_vcs "$cluster_id" "$base_dir"
  local vc_ids=("${VC_IDS[@]}")
  local vc_names=("${VC_NAMES[@]}")
  local vc_endpoints=("${VC_ENDPOINTS[@]}")
  parse_vcs "$cluster_id_old" "$base_dir"
  local vc_ids_old=("${VC_IDS[@]}")
  local vc_names_old=("${VC_NAMES[@]}")
  for i in "${!vc_ids[@]}"; do
    local vc_id="${vc_ids[$i]}"
    local vc_name="${vc_names[$i]}"
    local endpoint="${vc_endpoints[$i]}"
    local old_index=-1
    for j in "${!vc_names_old[@]}"; do
      if [[ "${vc_names_old[$j]}" == "$vc_name" ]]; then
        old_index=$j
        break
      fi
    done
    if [[ "$old_index" -lt 0 ]]; then
      log_error "Cannot restore VC $vc_id: no backup found for VC name '$vc_name'"
      exit 1
    fi
    local vc_id_old="${vc_ids_old[$old_index]}"
    
    local zip_file="$dir/${vc_id_old}.zip"

    # if the content file "$dir/${vc_id_old}.zip" does not exist or is less than 1 byte, skip it
    if [[ ! -s "$zip_file" ]]; then
      log_info "Skipping VC $vc_id_old: backup file not found or empty"
      continue
    fi

    # unzip archive file and modify pause status
    if [[ -n "$CDE_PAUSE_JOBS" ]]; then
      log_info "Modifying the local backup to pause job schedules"
      cmd_mid "rm -rf ./v1"
      cmd_mid "unzip -q $zip_file"
      step_mod_pause_spark_jobs "./v1"
      step_mod_pause_airflow_jobs "./v1"
      # write a new file
      zip_file="$dir/${vc_id_old}-mod.zip"
      cmd_mid "zip -q -r $zip_file './v1'"
      cmd_mid "rm -rf ./v1"
      log_info "Done"
    fi

    # do restore
    local cmd="$CDE_COMMAND --vcluster-endpoint $endpoint \
                   backup restore --local-path $zip_file $CDE_RESTORE_OPTIONS"
    log_info "Restoring contents to VC: $vc_id"
    cmd_v2 "$cmd"
    
    # clean mod file
    if [ -n "$CDE_PAUSE_JOBS" ] && [[ "$zip_file" == *-mod.zip ]]; then
      cmd_mid "rm -rf $zip_file"
    fi
  done
}

# Notice: the archive file should be manually transferred from cluster-backups to user-backups
# when restoring from a full backup. Refer to the CDE documentation for the storage layout.
# input: cluster_id, cluster_id_old, base_dir
# NOTE: CDE_RESTORE_OPTIONS can be specified to control the behavior of restore command. 
step_restore_vc_contents_from_full() {
  local cluster_id="$1"
  local cluster_id_old="$2"
  local base_dir="$3"
  # reading from the old cluster dir
  local dir="$base_dir/$cluster_id_old"

  parse_vcs "$cluster_id" "$base_dir"
  local vc_ids=("${VC_IDS[@]}")
  local vc_names=("${VC_NAMES[@]}")
  local vc_endpoints=("${VC_ENDPOINTS[@]}")
  parse_vcs "$cluster_id_old" "$base_dir"
  local vc_ids_old=("${VC_IDS[@]}")
  local vc_names_old=("${VC_NAMES[@]}")

  local full_id
  full_id=$(cat "$dir/.backup-full.id")
  if [[ -z "$full_id" ]]; then
    log_error "Backup up ID should not be null when restoring."
    exit 1
  fi
  get_relative_path "$full_id"
  local relative_path="$RELATIVE_PATH"

  for i in "${!vc_ids[@]}"; do
    local vc_id="${vc_ids[$i]}"
    local vc_name="${vc_names[$i]}"
    local endpoint="${vc_endpoints[$i]}"
    local old_index=-1
    for j in "${!vc_names_old[@]}"; do
      if [[ "${vc_names_old[$j]}" == "$vc_name" ]]; then
        old_index=$j
        break
      fi
    done
    if [[ "$old_index" -lt 0 ]]; then
      log_error "Cannot restore VC $vc_id: no backup found for VC name '$vc_name'"
      exit 1
    fi
    local vc_id_old="${vc_ids_old[$old_index]}"
    local cmd="$CDE_COMMAND --vcluster-endpoint $endpoint \
                   backup restore --remote-path $relative_path --backup-set-filter app_id[eq]$vc_id_old $CDE_RESTORE_OPTIONS"

    log_info "restoring contents to VC: $vc_id"
    cmd_v2 "$cmd"
  done
}

# store airflow into $base_dir/$cluster_id/$vc_id/airflow
# input: cluster_id, base_dir
step_backup_airflows() {
  local cluster_id="$1"
  local base_dir="$2"
  local dir="$base_dir/$cluster_id"

  parse_vcs "$cluster_id" "$base_dir"
  local vc_ids=("${VC_IDS[@]}")

  set_kubeconfig "$cluster_id" "$base_dir"

  for vc_id in "${vc_ids[@]}"; do
    cmd="kubectl get pod -n $vc_id -l app=airflow,component=scheduler --field-selector=status.phase=Running -o jsonpath=\"{.items[0].metadata.name}\""
    log_debug "Getting airflow pod with: $cmd"
    local airflow_pod
    airflow_pod=$(eval "$cmd")
    if [[ -z "$airflow_pod" ]]; then
      log_error "Failed to get airflow pod with command: \"$cmd\""
      exit 1
    fi

    log_info "Backing up airflow for VC: $vc_id, Airflow Pod: $airflow_pod"
    cmd_v2 "kubectl -n $vc_id exec $airflow_pod -- mkdir -p /tmp/export"
    cmd_v2 "kubectl -n $vc_id exec $airflow_pod -- airflow variables export /tmp/export/vars.json > /dev/null"
    cmd_v2 "kubectl -n $vc_id exec $airflow_pod -- airflow connections export --file-format json /tmp/export/cons.json > /dev/null"
    cmd_v2 "kubectl -n $vc_id cp $airflow_pod:/tmp/export $dir/$vc_id/airflow"
    
    # file cons.json contains connections as json objects, delete any connection that is named "cde_runtime" or any that matches $VC_NAMES
    local file_prefix="$dir/$vc_id/airflow"
    cmd_mid "cp $file_prefix/cons.json $file_prefix/cons-mod.json"
    cmd_mid "jq 'del(.cde_runtime_api)' $file_prefix/cons-mod.json > $file_prefix/cons.json.tmp && mv $file_prefix/cons.json.tmp $file_prefix/cons-mod.json"
    for j in "${!VC_NAMES[@]}"; do
      vc_name=${VC_NAMES[$j]}
      cmd_mid "jq 'del(.\"${vc_name}\")' $file_prefix/cons-mod.json > $file_prefix/cons.json.tmp && mv $file_prefix/cons.json.tmp $file_prefix/cons-mod.json"
    done
  done
}

step_restore_airflows() {
  local cluster_id="$1"
  local cluster_id_old="$2"
  local base_dir="$3"
  # reading from the old cluster dir
  local dir="$base_dir/$cluster_id_old"

  parse_vcs "$cluster_id" "$base_dir"
  local vc_ids=("${VC_IDS[@]}")
  parse_vcs "$cluster_id_old" "$base_dir"
  local vc_ids_old=("${VC_IDS[@]}")

  set_kubeconfig "$cluster_id" "$base_dir"

  for i in "${!vc_ids[@]}"; do
    local vc_id=${vc_ids[$i]}
    local vc_id_old=${vc_ids_old[$i]}
    cmd="kubectl get pod -n $vc_id -l app=airflow,component=scheduler --field-selector=status.phase=Running -o jsonpath=\"{.items[0].metadata.name}\""
    log_debug "Getting airflow pod with: $cmd"
    local airflow_pod
    airflow_pod=$(eval "$cmd")
    if [[ -z "$airflow_pod" ]]; then
      log_error "Failed to get airflow pod with command: \"$cmd\""
      exit 1
    fi

    log_info "Restoring airflow for VC: $vc_id, Airflow Pod: $airflow_pod"
    local file_prefix="$dir/$vc_id_old/airflow"
    # copy individual file instead of the whole dir, to avoid dir copy issue
    cmd_v2 "kubectl exec $airflow_pod -n $vc_id -- mkdir -p /tmp/export"
    cmd_v2 "kubectl -n $vc_id cp $file_prefix/vars.json $airflow_pod:/tmp/export/vars.json"
    cmd_v2 "kubectl -n $vc_id cp $file_prefix/cons-mod.json $airflow_pod:/tmp/export/cons-mod.json"
    cmd_v2 "kubectl exec $airflow_pod -n $vc_id -- airflow variables import /tmp/export/vars.json > /dev/null"
    cmd_v2 "kubectl exec $airflow_pod -n $vc_id -- airflow connections import /tmp/export/cons-mod.json > /dev/null"
  done
}

# search in the unzipped archive file, modify spark job meta to pause them
step_mod_pause_spark_jobs() {
  local dir=$1
  # Traverse each file in $dir and check for all three patterns
  local files=""
  while IFS= read -r -d '' file; do
    if grep -q 'type: spark' "$file" && grep -q 'enabled: true' "$file" && grep -q 'paused: false' "$file"; then
      files+="$file"$'\n'
    fi
  done < <(find "$dir" -type f -print0)

  # Loop through files and replace the pattern
  for file in $files; do
    cmd_mid "sed -i 's/paused: false/paused: true/g' $file"
  done
}

# search in the unzipped archive file, modify airflow DAG to pause them
step_mod_pause_airflow_jobs() {
  local dir=$1
  # Recursively find files with pattern "is_paused_upon_creation=False"
  local files
  files=$(grep -r -l "is_paused_upon_creation=False" "$dir") || true

  # Loop through files and replace the pattern with "is_paused_upon_creation=True"
  for file in $files; do
    cmd_mid "sed -i 's/is_paused_upon_creation=False/is_paused_upon_creation=True/g' $file"
  done
  
  # Recursively find files with pattern "catchup=True"
  files=$(grep -r -l "catchup=True" "$dir") || true

  # Loop through files and replace the pattern with "catchup=False"
  for file in $files; do
    cmd_mid "sed -i 's/catchup=True/catchup=False/g' $file"
  done
}

# input: cluster_id, backup_base_dir
backup_service() {
  local cluster_id="$1"
  local base_dir="$2"
  local dir="$base_dir/$cluster_id"
  prepare_data_dir "$dir"

  if [[ -z "$SKIP_SERVICE" ]]; then
    # backup service and VCs metadata, store the ID in $dir/.backup-no-contents.id
    step_backup_no_contents "$cluster_id" "$base_dir"
  else
    log_info "Skipping service metadata backup"
  fi

  # full backup normally not in the routine. Only executed when specified
  if [[ -n "$ENABLE_BACKUP_FULL" ]]; then
    # backup full cluster, store the ID in $dir/.backup-full.id
    step_backup_full "$cluster_id" "$base_dir"
  fi

  if [[ -z "$SKIP_CONTENTS" ]]; then
    # backup vc contents, store them in $dir/dex-app-xxx.zip
    step_backup_vc_contents "$cluster_id" "$base_dir"
  else
    log_info "Skipping jobs and resources backup"
  fi

  if [[ -z "$SKIP_AIRFLOW" ]]; then
    # backup airflow, store them in $dir/dex-app-xxx/airflow
    step_backup_airflows "$cluster_id" "$base_dir"
  else
    log_info "Skipping airflow connections and variables backup"
  fi
  
  log_info "Backup finished successfully"
}

# input: cluster_id, cluster_name, cluster_id_old, backup_base_dir
# uses: SKIP_SERVICE, SKIP_AIRFLOW, SKIP_CONTENTS
restore_service() {
  local cluster_id="$1"
  local cluster_name="$2"
  local cluster_id_old="$3"
  local base_dir="$4"
  local dir="$base_dir/$cluster_id_old"

  # restore service, only when SKIP_SERVICE is not set
  if [[ -z "$SKIP_SERVICE" ]]; then
    BACKUP_ID=$(cat "$dir/.backup-no-contents.id")
    if [[ -z "$BACKUP_ID" ]]; then
      log_error "Backup up ID should not be null when restoring. Check $dir/.backup-no-contents.id"
      exit 1
    fi
    step_get_env_crn "$BACKUP_ID"
    log_info "Got env crn $ENV_CRN"
    
    step_restore_cluster "$BACKUP_ID" "$ENV_CRN" "$cluster_id" "$cluster_name"
    cluster_id="$CDE_CLUSTER_ID_NEW"
  else
    log_info "Skipping service provision"
  fi

  # restore airflow
  if [[ -z "$SKIP_AIRFLOW" ]]; then
    step_restore_airflows "$cluster_id" "$cluster_id_old" "$base_dir"
  else
    log_info "Skipping airflow restore"
  fi

  # restore vc contents
  if [[ -z "$SKIP_CONTENTS" ]]; then
    if [[ -z "$RESTORE_FROM_FULL" ]]; then
      step_restore_vc_contents_from_separate "$cluster_id" "$cluster_id_old" "$base_dir"
    else
      step_restore_vc_contents_from_full "$cluster_id" "$cluster_id_old" "$base_dir"
    fi
  else
    log_info "Skipping jobs and resources restore."
  fi
  
  log_info "Restore finished successfully"
}

prepare_data_dir() {
  local dir_path=${1}

  # Check and create the program data directory
  if [[ ! -e ${dir_path} ]]; then
    cmd_mid "mkdir -p ${dir_path}"
  elif [[ ! -d ${dir_path} ]]; then
    log_error "${dir_path} already exists, but is not a directory" 1>&2
    exit 1
  else
    log_debug "${dir_path} already exists"
  fi
}

# check that all the tools are well configured
check_cmds() {
  if [[ -z "$CDE_PRE_CHECK" ]] && [[ -z "$CDE_PRE_CHECK_INTERACTIVE" ]]; then
    return 
  fi
  
  local cluster_id="$1"
  local base_dir="$2"
  prepare_data_dir "$base_dir/$cluster_id"

  # Check CDP curl service info
  check_cmd "dex_api_get /cluster/${cluster_id}" "jq '.name'" "Does it show the service name"

  if [[ -z "$SKIP_CONTENTS" ]]; then
    parse_vcs "$cluster_id" "$base_dir"
    local endpoint="${VC_ENDPOINTS[0]}"
    check_prompt_cmd "$CDE_COMMAND --vcluster-endpoint $endpoint job list --filter 'created[lt]1970-01-01'"
  fi

  if [[ -z "$SKIP_AIRFLOW" ]]; then 
    set_kubeconfig "$cluster_id" "$base_dir"
    # Check kubectl namespace access
    check_cmd "kubectl get namespace" "grep dex-base" "Does it show dex-base-<cluster-short-id>"
  fi
}

check_prompt_cmd() {
  local cmd="$1"
  log_info "Checking tool configuration: $cmd"
  eval "$cmd"
  log_info "Result: OK"
}

# checks if a command produces the expected output, by default execute the command and log result. 
# If PRE_CHECK_INTERACTIVE is set, continue/exit interactively, allows fast fail.
check_cmd() {
  local cmd="$1"
  local filter_cmd="$2"
  local msg="$3"
  log_info "Checking tool configuration: $cmd"
  set +e
  RESULT=$(eval "$cmd")
  rc=$?
  set -e
  if [ $rc -gt 0 ]; then
    log_error "Command failed with exit code $rc. Please check configuration of the corresponding command"
    exit $rc
  else 
    # Process result if filter_cmd is provided
    if [[ -n "$filter_cmd" ]]; then
      RESULT=$(echo "$RESULT" | eval "$filter_cmd")
    fi
    log_info "Result: $RESULT"
  fi
  
  if [[ -n "$CDE_PRE_CHECK_INTERACTIVE" ]]; then
    read -r -p "$msg? (Y/n): " response
    response=${response:-Y}
    
    case $response in
      [Yy]* )
        ;;
      [Nn]* )
        log_info "Exiting the script."
        exit 1
        ;;
      * )
        log_info "Invalid response. Treating as 'N'. Exiting the script."
        exit 1
        ;;
    esac
  fi
}

check_install() {
  local target="$1"
  log_info "Checking if $target is installed"
  set +e
  RESULT=$(command -v "$target" 2>&1)
  rc=$?
  set -e
  if [ $rc -gt 0 ]; then
    log_error "Tool $target not installed. Please check."
    exit $rc
  else 
    log_info "Result: $RESULT"
  fi
}

check_installs() {
  check_install "cdpcurl"
  check_install "cde"
  check_install "jq"
  check_install "kubectl"
}

subcommand_usage() {
  echo "Usage: ${0} <sub-command>.
    Sub-commands:
                      help              Prints this message.
                      backup-service    Take backup of CDE service. 
                                            backup-service -s <service-id> [-b <directory>] [options]
                                        Options:
                                            --service-only          only backup service and VC metadata. 
                                            --contents-only         only backup the contents, namely airflow connections, variables, and the jobs and resources.
                                            --pre-check             checks whether tools are configured before backing up. Recommended on the first run.
                                         
                      restore-service   Restore a service and all its contents from backup.
                                            restore-service -s <original-service-id> [-t <new-service-id>] [-n <new-service-name>] [-b <backup-base-directory>] [options] 
                                        Options:
                                            -t|--new-service-id     the ID of the restored service. It should be an 8 character-long unique alphanumeric string that does not contain vowels. 
                                            -n|--new-service-name   the name of the restored service. 
                                            --service-only          only provision service and VC.
                                            --contents-only         only restore the contents, namely airflow connections, variables, and the jobs and resources.
                                            --pause-jobs            specify this to force pausing jobs when restoring. For airflow jobs, the underlying DAG will be modified to stop catch up.
    Global Options: 
        -b|--backup-base-dir  the base directory to store backup contents. Data will be collected in a sub directory with it's service-id as the directory name. If not specified, default value \$HOME/.cde/service-backups will be used.
        --cdp-endpoint        the DEX control-plane (CDP) endpoint URL, e.g. https://console.apps.example.com. Required unless set via the CDP_ENDPOINT_URL env var or the properties file.
        --cdp-profile         the CDP profile to use with cdpcurl (from ~/.cdp/credentials). Overrides the properties file.
        --credentials-file    path to the CDP credentials file for the CDE CLI. Defaults to \$HOME/.cdp/credentials.
        --insecure            skip TLS certificate verification for cdpcurl and the CDE CLI (useful for self-signed certificates).
        --skip-kubeconfig     if not set, the script will download kubeconfig for the service and set KUBECONFIG environment variable. Specify this to skip the process and handle it on your own. 
        --verbose             verbose logging.
    
    Before running the script, make sure that cdpcurl and the CDE CLI are well configured against the Private Cloud control plane, and kubectl is authenticated to access the specified service. 
    "
}

# load properties file $CDE_BR_UTIL_PROP_FILE_PATH if it exists
# make sure it does not override existing ENV Vars.
load_properties() {
 if [ -f "$CDE_BR_UTIL_PROP_FILE_PATH" ]; then
     # Save current environment variables if it is in the property file
     saved_vars=""
     while IFS='=' read -r key value; do
         # Skip comments and empty lines
         [[ $key =~ ^[[:space:]]*# ]] && continue
         [[ -z $key ]] && continue
         # Remove any leading/trailing whitespace
         key=$(echo "$key" | xargs)
         # Only save if the variable exists in current environment
         if [ -n "${!key+x}" ]; then
             saved_vars="$saved_vars$key=${!key};"
         fi
     done < "$CDE_BR_UTIL_PROP_FILE_PATH"
 
     # Source the file
     # shellcheck disable=SC1090
     source "$CDE_BR_UTIL_PROP_FILE_PATH"
 
     # Restore saved variables
     IFS=';' read -ra var_pairs <<< "$saved_vars"
     for pair in "${var_pairs[@]}"; do
         if [ -n "$pair" ]; then
             IFS='=' read -r key value <<< "$pair"
             declare -g "$key"="$value"
         fi
     done
 fi 
}

parse_commandline() {
  ## arguments priority.
    #Environment Variables
    #Optional Properties File (lowest priority)
  
  load_properties
  
  # Iterate over command-line arguments
  while [[ "$#" -gt 0 ]]; do
    _key="$1"
    case "$_key" in
    -s | --original-service-id)
      CDE_CLUSTER_ID_OLD="$2"
      shift
      ;;
    -t | --new-service-id)
      CDE_CLUSTER_ID_NEW="$2"
      shift
      ;;
    -n | --new-service-name)
      CDE_CLUSTER_NAME_NEW="$2"
      shift
      ;;
    -b | --backup-base-dir)
      BACKUP_BASE_DIR="$2"
      shift
      ;;
    --pause-jobs)
      CDE_PAUSE_JOBS=1
      ;;
    --contents-only)
      SKIP_SERVICE=1
      ;;
    --service-only)
      SKIP_AIRFLOW=1
      SKIP_CONTENTS=1
      ;;
    --full-service-backup)
      ENABLE_BACKUP_FULL=1
      ;;
    --restore-from-full)
      RESTORE_FROM_FULL=1
      ;;
    --cdp-endpoint)
      CDP_ENDPOINT_URL="$2"
      shift
      ;;
    --cdp-profile)
      CDP_PROFILE="$2"
      shift
      ;;
    --credentials-file)
      CDP_CREDENTIALS_FILE="$2"
      shift
      ;;
    --insecure)
      CDE_TLS_INSECURE=1
      ;;
    --verbose)
      CDE_DEBUG=1
      ;;
    --pre-check)
      CDE_PRE_CHECK=1
      ;;
    --pre-check-interactive)
      CDE_PRE_CHECK_INTERACTIVE=1
      ;;
    --skip-kubeconfig)
      CDE_SKIP_KUBECONFIG=1
      ;;
    --service-property-override)
      # a JSON object deep-merged into the restore request body (PvC uses REST, not CLI flags).
      CDE_RESTORE_EXTRA_BODY="$2"
      shift
      ;;
    *) # Handle unknown arguments
      echo "Unknown argument: $_key"
      return 1
      ;;
    esac
    shift
  done

  # cdpcurl options
  if [[ -n "$CDP_PROFILE" ]]; then
    CDP_CURL_OPTIONS="$CDP_CURL_OPTIONS --profile $CDP_PROFILE"
  fi
  if [[ -n "$CDE_TLS_INSECURE" ]]; then
    # cdpcurl's -k/--insecure disables TLS server certificate verification.
    CDP_CURL_OPTIONS="$CDP_CURL_OPTIONS -k"
  fi

  # the CDP credentials file for the CDE CLI access-key auth.
  if [[ -z "$CDP_CREDENTIALS_FILE" ]]; then
    CDP_CREDENTIALS_FILE="$HOME/.cdp/credentials"
  fi

  # CDP_ENDPOINT_URL is required on Private Cloud; there is no default control-plane URL.
  # priority: env vars / --cdp-endpoint > properties file
  CDP_ENDPOINT_URL=$(echo "$CDP_ENDPOINT_URL" | xargs)
  # if CDP_ENDPOINT_URL ends with /, remove that /
  CDP_ENDPOINT_URL=${CDP_ENDPOINT_URL%/}
  if [[ -z "$CDP_ENDPOINT_URL" ]]; then
    log_error "CDP endpoint URL is required. Set it via --cdp-endpoint, the CDP_ENDPOINT_URL env var, or the properties file."
    exit 1
  fi

  # CDE CLI wiring for Private Cloud access-key auth. The form-factor is auto-detected
  # as private from the cdp-endpoint, and the altus-endpoint is derived from it.
  CDE_CLI_OPTIONS="--cdp-endpoint $CDP_ENDPOINT_URL --credentials-file $CDP_CREDENTIALS_FILE"
  if [[ -n "$CDE_TLS_INSECURE" ]]; then
    CDE_CLI_OPTIONS="$CDE_CLI_OPTIONS --tls-insecure"
  fi
  CDE_COMMAND="cde $CDE_CLI_OPTIONS"

  if [ -z "${BACKUP_BASE_DIR}" ]; then
    BACKUP_BASE_DIR="$HOME/.cde/service-backups"
    log_info "No local backup base directory is specified. Using the default dir $BACKUP_BASE_DIR"
  fi 

  log_info "CDP_PROFILE: $CDP_PROFILE, CDP_ENDPOINT_URL: $CDP_ENDPOINT_URL, CDE command: $CDE_COMMAND"
}

main() {
  subcommand="$1"
  if [ x"${subcommand}"x == "xx" ]; then
    subcommand="help"
  else
    shift # past sub-command
  fi

  # read the options if not help subcommand
  if [[ "${subcommand}" = "backup-service" ]] || [[ "${subcommand}" = "restore-service" ]]; then
    parse_commandline "$@"
  elif [[ "${subcommand}" != "help" ]]; then
    log_error "Unknown subcommand: ${subcommand}"
    subcommand_usage
    exit 1
  fi

  case $subcommand in
  help)
    subcommand_usage
    ;;
  backup-service)
    if [ -z "${CDE_CLUSTER_ID_OLD}" ]; then
      log_error "Missing service ID. Use -s to specify the CDE service ID, ex. -s cluster-pp6kb229"
      exit 1
    fi
    check_installs
    check_cmds "${CDE_CLUSTER_ID_OLD}" "${BACKUP_BASE_DIR}"
    backup_service "${CDE_CLUSTER_ID_OLD}" "${BACKUP_BASE_DIR}"
    ;;
  restore-service)
    if [ -z "${CDE_CLUSTER_ID_OLD}" ]; then
      log_error "Missing original service ID. Use -s to specify the CDE service ID, ex. -s cluster-pp6kb229"
      exit 1
    fi
    if [ -n "$SKIP_SERVICE" ] && [ -z "$CDE_CLUSTER_ID_NEW" ]; then
      log_error "When restoring only contents, the ID of the target service must be specified. ex. -t cluster-pp6kb229"
      exit 1
    fi
    check_installs
    restore_service "$CDE_CLUSTER_ID_NEW" "$CDE_CLUSTER_NAME_NEW" "$CDE_CLUSTER_ID_OLD" "$BACKUP_BASE_DIR"
    ;;
  *)
    log_error "unknown option "
    subcommand_usage
    exit 1
    ;;
  esac
  exit 0
}

main "$@"
exit 0
