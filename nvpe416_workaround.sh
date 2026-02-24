#!/usr/bin/env bash
# nvpe416_workaround.sh
#
# Workaround for NVPE-416: NIM ConfigMap exceeds Kubernetes 1MB etcd limit
#
# PREREQUISITES:
#   1. NIM integration must be enabled via the RHOAI Dashboard
#   2. You must observe that API key VALIDATION SUCCEEDED
#   3. You must observe that ConfigMap creation FAILED (the oversized error)
#   4. You must use the SAME API key that was used for enablement
#   5. Only PERSONAL API keys (nvapi-*) are supported - NOT legacy keys
#
# This script:
#   1. Fetches NIM model metadata (takes ~1 minute, done first to minimize downtime)
#   2. Sets OLM subscription to Manual (prevents operator reconciliation)
#   3. Scales down rhods-operator and odh-model-controller
#   4. Deletes the validating webhook (needed to patch Account while controller is down)
#   5. Creates trimmed ConfigMap and patches Account status/spec
#   6. Scales everything back up (controller recreates webhook automatically)
#   7. Restores OLM subscription to original state
#
# Usage:
#   ./nvpe416_workaround.sh <api_key>
#   ./nvpe416_workaround.sh --namespace <ns> --account <name> <api_key>
#   ./nvpe416_workaround.sh --dry-run <api_key>

set -euo pipefail

# --- Defaults ---
NAMESPACE="${NAMESPACE:-redhat-ods-applications}"
ACCOUNT_NAME="${ACCOUNT_NAME:-odh-nim-account}"
THROTTLE_DURATION="${THROTTLE_DURATION:-720h}"

# --- Controller/Operator Config ---
CONTROLLER_NAMESPACE="redhat-ods-applications"
CONTROLLER_DEPLOYMENT="odh-model-controller"
OPERATOR_NAMESPACE="redhat-ods-operator"
OPERATOR_DEPLOYMENT="rhods-operator"
SUBSCRIPTION_NAME="rhods-operator"
WEBHOOK_NAME="validating.odh-model-controller.opendatahub.io"

# --- API Endpoints ---
CATALOG_URL="https://api.ngc.nvidia.com/v2/search/catalog/resources/CONTAINER"
VALIDATE_URL="https://api.ngc.nvidia.com/v3/keys/get-caller-info"
MODEL_DATA_URL="https://api.ngc.nvidia.com/v2/org/%s/team/%s/repos/%s"

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "${CYAN}[STEP]${NC} $*" >&2; }

usage() {
    cat >&2 <<EOF
Usage: $0 [options] <api_key>

Workaround for NVPE-416: Creates trimmed ConfigMap and patches Account status.

PREREQUISITES:
  1. NIM integration enabled via Dashboard
  2. API key validation SUCCEEDED
  3. ConfigMap creation FAILED (oversized error observed)
  4. Use the SAME API key as enablement
  5. Only personal keys (nvapi-*) supported

Options:
  --namespace <ns>    Account namespace (default: redhat-ods-applications)
  --account <name>    Account name (default: odh-nim-account)
  --throttle <dur>    Refresh throttle duration (default: 720h = 30 days)
  --dry-run           Print resources without applying

Arguments:
  <api_key>           Your NVIDIA personal API key (must start with nvapi-)

Example:
  $0 nvapi-xxxxxxxxxxxxxxxxxxxx
  $0 --dry-run nvapi-xxxxxxxxxxxxxxxxxxxx
EOF
    exit 1
}

cleanup() {
    log_warn "Cleaning up..."

    # Scale up controller first (it will recreate webhook)
    if [[ "${CONTROLLER_SCALED_DOWN:-false}" == "true" ]]; then
        log_info "Scaling up controller..."
        kubectl scale deployment "${CONTROLLER_DEPLOYMENT}" -n "${CONTROLLER_NAMESPACE}" \
            --replicas="${CONTROLLER_REPLICAS:-1}" 2>/dev/null || true
        sleep 5
    fi

    # Scale up operator
    if [[ "${OPERATOR_SCALED_DOWN:-false}" == "true" ]]; then
        log_info "Scaling up operator..."
        kubectl scale deployment "${OPERATOR_DEPLOYMENT}" -n "${OPERATOR_NAMESPACE}" \
            --replicas="${OPERATOR_REPLICAS:-3}" 2>/dev/null || true
    fi

    # Restore subscription approval mode
    if [[ "${SUBSCRIPTION_CHANGED:-false}" == "true" && -n "${ORIGINAL_APPROVAL:-}" ]]; then
        log_info "Restoring subscription to ${ORIGINAL_APPROVAL}..."
        kubectl patch subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -n "${OPERATOR_NAMESPACE}" \
            --type=merge -p "{\"spec\":{\"installPlanApproval\":\"${ORIGINAL_APPROVAL}\"}}" 2>/dev/null || true
    fi

    rm -f /tmp/nvpe416_model.json /tmp/nvpe416_webhook_backup.yaml 2>/dev/null || true
}
trap cleanup EXIT

# --- Validate API Key ---
validate_api_key() {
    local api_key="$1"

    if [[ ! "${api_key}" =~ ^nvapi- ]]; then
        log_error "Only PERSONAL API keys (starting with 'nvapi-') are supported."
        log_error "Legacy keys are NOT supported."
        exit 1
    fi

    log_info "Validating API key..."
    local status
    status=$(curl -s -o /dev/null -w "%{http_code}" \
        -X POST "${VALIDATE_URL}" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        -H "Authorization: Bearer ${api_key}" \
        -d "credentials=${api_key}")

    if [[ "${status}" != "200" ]]; then
        log_error "API key validation failed (HTTP ${status})."
        exit 1
    fi
    log_info "API key validated."
}

# --- Verify Account Exists and Validation Succeeded ---
verify_account() {
    log_info "Verifying Account ${NAMESPACE}/${ACCOUNT_NAME}..."

    if ! kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" &>/dev/null; then
        log_error "Account ${NAMESPACE}/${ACCOUNT_NAME} not found."
        log_error "Enable NIM via the Dashboard first."
        exit 1
    fi

    # Check validation condition
    local validation_status
    validation_status=$(kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.conditions[?(@.type=="APIKeyValidation")].status}')

    if [[ "${validation_status}" != "True" ]]; then
        log_error "API key validation has not succeeded yet."
        log_error "Wait for validation to complete before running this script."
        exit 1
    fi

    # Get Account UID for owner reference
    ACCOUNT_UID=$(kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" -o jsonpath='{.metadata.uid}')
    log_info "Account found (UID: ${ACCOUNT_UID}), validation succeeded."
}

# --- Set Subscription to Manual ---
set_subscription_manual() {
    log_step "Setting OLM subscription to Manual..."

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "--- Would set subscription ${SUBSCRIPTION_NAME} to Manual ---"
        return
    fi

    # Get current approval mode
    ORIGINAL_APPROVAL=$(kubectl get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -n "${OPERATOR_NAMESPACE}" \
        -o jsonpath='{.spec.installPlanApproval}' 2>/dev/null || echo "Automatic")

    if [[ "${ORIGINAL_APPROVAL}" == "Manual" ]]; then
        log_info "Subscription already set to Manual."
        return
    fi

    kubectl patch subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -n "${OPERATOR_NAMESPACE}" \
        --type=merge -p '{"spec":{"installPlanApproval":"Manual"}}'
    SUBSCRIPTION_CHANGED="true"
    log_info "Subscription set to Manual (was: ${ORIGINAL_APPROVAL})."
}

# --- Scale Deployment ---
scale_deployment() {
    local name="$1"
    local namespace="$2"
    local replicas="$3"
    local action="$4"

    log_step "${action} ${name}..."

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "--- Would scale ${name} to ${replicas} replicas ---"
        return
    fi

    kubectl scale deployment "${name}" -n "${namespace}" --replicas="${replicas}"

    if [[ "${replicas}" == "0" ]]; then
        # Wait for pods to terminate
        local timeout=60
        local elapsed=0
        while [[ $(kubectl get pods -n "${namespace}" -l app="${name}" -o name 2>/dev/null | wc -l) -gt 0 ]]; do
            sleep 2
            elapsed=$((elapsed + 2))
            if (( elapsed >= timeout )); then
                log_warn "Timeout waiting for ${name} pods to terminate"
                break
            fi
        done
    else
        kubectl rollout status deployment "${name}" -n "${namespace}" --timeout=120s || true
    fi

    log_info "${name} ${action,,}."
}

# --- Delete Webhook ---
delete_webhook() {
    log_step "Removing validating webhook (will be recreated)..."

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "--- Would delete ValidatingWebhookConfiguration ${WEBHOOK_NAME} ---"
        return
    fi

    # Backup just in case (though controller will recreate it)
    kubectl get validatingwebhookconfiguration "${WEBHOOK_NAME}" -o yaml > /tmp/nvpe416_webhook_backup.yaml 2>/dev/null || true

    kubectl delete validatingwebhookconfiguration "${WEBHOOK_NAME}" --ignore-not-found
    log_info "Webhook deleted."
}

# --- Discover Models ---
discover_models() {
    log_info "Discovering NIM models from catalog..."

    local page=0
    local page_size=1000
    local all_models="[]"

    while true; do
        local query
        query=$(printf '{"query":"orgName:nim","page":%d,"pageSize":%d}' "${page}" "${page_size}")
        local response
        response=$(curl -s -G "${CATALOG_URL}" --data-urlencode "q=${query}")

        local page_models
        page_models=$(echo "${response}" | jq -r '
            [.results[]
                | select(.groupValue == "CONTAINER")
                | .resources[]
                | {
                    name: .name,
                    org: (.resourceId | split("/")[0]),
                    team: (.resourceId | split("/")[1]),
                    image: (.resourceId | split("/")[2]),
                    latestTag: ([.attributes[] | select(.key == "latestTag") | .value][0] // "")
                }
                | select(.latestTag != "")
            ]')

        all_models=$(echo "${all_models}" "${page_models}" | jq -s '.[0] + .[1]')

        local result_page_total
        result_page_total=$(echo "${response}" | jq -r '.resultPageTotal // 1')
        local current_page
        current_page=$(echo "${response}" | jq -r '.params.page // 0')

        if (( current_page >= result_page_total - 1 )); then
            break
        fi
        page=$((page + 1))
    done

    local count
    count=$(echo "${all_models}" | jq 'length')
    log_info "Discovered ${count} models with tags."

    echo "${all_models}"
}

# --- Fetch Model Data and Build ConfigMap ---
build_configmap_data() {
    local api_key="$1"
    local models="$2"
    local model_count
    model_count=$(echo "${models}" | jq 'length')

    log_info "Fetching metadata for ${model_count} models (this takes ~1 minute)..."

    local cm_data="{}"
    local processed=0 skipped=0 failed=0

    for row in $(echo "${models}" | jq -r '.[] | @base64'); do
        _jq() { echo "${row}" | base64 --decode | jq -r "${1}"; }

        local org team image
        org=$(_jq '.org')
        team=$(_jq '.team')
        image=$(_jq '.image')

        local url http_code
        url=$(printf "${MODEL_DATA_URL}?resolve-labels=true" "${org}" "${team}" "${image}")
        http_code=$(curl -s -o /tmp/nvpe416_model.json -w "%{http_code}" \
            -H "Authorization: Bearer ${api_key}" \
            "${url}")

        if [[ "${http_code}" == "451" ]]; then
            skipped=$((skipped + 1))
            continue
        fi

        if [[ "${http_code}" != "200" ]]; then
            failed=$((failed + 1))
            continue
        fi

        # Extract only required fields (matches PR #692 fix)
        local model_json
        model_json=$(cat /tmp/nvpe416_model.json | jq -c '{
            name: .name,
            displayName: .displayName,
            shortDescription: .shortDescription,
            namespace: .namespace,
            tags: .tags,
            latestTag: .latestTag,
            updatedDate: .updatedDate
        }')

        local cm_key
        cm_key=$(echo "${model_json}" | jq -r '.name')
        cm_data=$(echo "${cm_data}" | jq --arg key "${cm_key}" --arg val "${model_json}" '. + {($key): $val}')

        processed=$((processed + 1))
        if (( processed % 20 == 0 )); then
            log_info "Progress: ${processed}/${model_count}..."
        fi
    done

    rm -f /tmp/nvpe416_model.json

    log_info "Processed: ${processed}, Skipped (EU): ${skipped}, Failed: ${failed}"

    echo "${cm_data}"
}

# --- Generate ConfigMap YAML ---
generate_configmap_yaml() {
    local cm_data="$1"
    local cm_name="${ACCOUNT_NAME}-cm"

    cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${cm_name}
  namespace: ${NAMESPACE}
  labels:
    opendatahub.io/managed: "true"
  ownerReferences:
    - apiVersion: nim.opendatahub.io/v1
      kind: Account
      name: ${ACCOUNT_NAME}
      uid: ${ACCOUNT_UID}
      controller: true
      blockOwnerDeletion: true
data:
$(echo "${cm_data}" | jq -r 'to_entries | .[] | "  \(.key): |\n    \(.value)"')
EOF
}

# --- Apply ConfigMap ---
apply_configmap() {
    local cm_yaml="$1"
    local cm_name="${ACCOUNT_NAME}-cm"

    log_step "Creating ConfigMap ${NAMESPACE}/${cm_name}..."

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "--- ConfigMap ---"
        echo "${cm_yaml}"
        return
    fi

    echo "${cm_yaml}" | kubectl apply -f -
    log_info "ConfigMap created."
}

# --- Patch Account ---
patch_account() {
    local cm_name="${ACCOUNT_NAME}-cm"
    local now
    now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    log_step "Patching Account spec and status..."

    # Get ConfigMap UID
    local cm_uid=""
    if [[ "${DRY_RUN}" != "true" ]]; then
        cm_uid=$(kubectl get configmap "${cm_name}" -n "${NAMESPACE}" -o jsonpath='{.metadata.uid}')
    fi

    # Patch spec (throttle and validation refresh rate)
    local spec_patch="{\"spec\": {\"nimConfigRefreshRate\": \"${THROTTLE_DURATION}\", \"validationRefreshRate\": \"${THROTTLE_DURATION}\"}}"

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "--- Account Spec Patch ---"
        echo "${spec_patch}" | jq .
        echo "--- Would read existing conditions and merge ---"
        return
    fi

    kubectl patch account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" \
        --type=merge -p "${spec_patch}"
    log_info "Spec patched (throttle: ${THROTTLE_DURATION})."

    # Read existing conditions and merge our update
    log_info "Reading existing conditions..."
    local existing_conditions
    existing_conditions=$(kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.conditions}')

    # Build new ConfigMapUpdate condition
    local new_condition
    new_condition=$(cat <<EOF
{
  "type": "ConfigMapUpdate",
  "status": "True",
  "reason": "ConfigMapUpdated",
  "message": "ConfigMap created via NVPE-416 workaround script",
  "lastTransitionTime": "${now}",
  "observedGeneration": $(kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" -o jsonpath='{.metadata.generation}')
}
EOF
)

    # Merge: remove existing ConfigMapUpdate and add new one
    local merged_conditions
    merged_conditions=$(echo "${existing_conditions}" | jq --argjson new "${new_condition}" '
        [.[] | select(.type != "ConfigMapUpdate")] + [$new]
    ')

    # Get existing lastSuccessfulValidation to set configRefresh after it
    local last_validation
    last_validation=$(kubectl get account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.lastSuccessfulValidation}')

    # Set configRefresh to 1 minute after validation (or now if no validation)
    local config_refresh_time="${now}"
    if [[ -n "${last_validation}" ]]; then
        local val_epoch
        val_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "${last_validation}" +%s 2>/dev/null || \
                   date -d "${last_validation}" +%s 2>/dev/null || echo "")
        if [[ -n "${val_epoch}" ]]; then
            local new_epoch=$((val_epoch + 60))
            config_refresh_time=$(date -u -j -f "%s" "${new_epoch}" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || \
                                 date -u -d "@${new_epoch}" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || \
                                 echo "${now}")
        fi
    fi

    # Build complete status patch
    local status_patch
    status_patch=$(jq -n \
        --argjson conditions "${merged_conditions}" \
        --arg cm_name "${cm_name}" \
        --arg cm_ns "${NAMESPACE}" \
        --arg cm_uid "${cm_uid}" \
        --arg refresh "${config_refresh_time}" \
        '{
            status: {
                nimConfig: {
                    apiVersion: "v1",
                    kind: "ConfigMap",
                    name: $cm_name,
                    namespace: $cm_ns,
                    uid: $cm_uid
                },
                lastSuccessfulConfigRefresh: $refresh,
                conditions: $conditions
            }
        }')

    log_info "Patching status with merged conditions (configRefresh: ${config_refresh_time})..."
    echo "${status_patch}" | kubectl patch account.nim.opendatahub.io "${ACCOUNT_NAME}" -n "${NAMESPACE}" \
        --type=merge --subresource=status -p "$(cat -)"
    log_info "Status patched."
}

# --- Main ---
DRY_RUN="false"
API_KEY=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        --account)
            ACCOUNT_NAME="$2"
            shift 2
            ;;
        --throttle)
            THROTTLE_DURATION="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN="true"
            shift
            ;;
        -h|--help)
            usage
            ;;
        -*)
            log_error "Unknown option: $1"
            usage
            ;;
        *)
            API_KEY="$1"
            shift
            ;;
    esac
done

if [[ -z "${API_KEY}" ]]; then
    log_error "API key is required as an argument."
    usage
fi

echo ""
log_info "=== NVPE-416 Workaround Script ==="
log_info "Account: ${NAMESPACE}/${ACCOUNT_NAME}"
log_info "Throttle: ${THROTTLE_DURATION}"
[[ "${DRY_RUN}" == "true" ]] && log_warn "DRY RUN MODE - no changes will be made"
echo ""

# --- Phase 1: Validation and Data Gathering (no downtime yet) ---
log_info "--- Phase 1: Validation and Data Gathering ---"
validate_api_key "${API_KEY}"
verify_account

MODELS=$(discover_models)
CM_DATA=$(build_configmap_data "${API_KEY}" "${MODELS}")

# Check size
CM_SIZE=$(echo "${CM_DATA}" | wc -c | tr -d ' ')
log_info "ConfigMap data size: ${CM_SIZE} bytes (~$(( CM_SIZE / 1024 )) KB)"

if (( CM_SIZE > 900000 )); then
    log_warn "ConfigMap still large (${CM_SIZE} bytes). This might still fail."
fi

# Pre-generate ConfigMap YAML
CM_YAML=$(generate_configmap_yaml "${CM_DATA}")

log_info "Data gathered. Ready to apply changes."
echo ""

# --- Phase 2: Scale Down and Apply (minimal downtime) ---
log_info "--- Phase 2: Scale Down and Apply ---"

# Store original replica counts
OPERATOR_REPLICAS=$(kubectl get deployment "${OPERATOR_DEPLOYMENT}" -n "${OPERATOR_NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "3")
CONTROLLER_REPLICAS=$(kubectl get deployment "${CONTROLLER_DEPLOYMENT}" -n "${CONTROLLER_NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "1")

if [[ "${DRY_RUN}" != "true" ]]; then
    # Set subscription to Manual (prevents OLM from reconciling)
    set_subscription_manual

    # Scale down operator first (to prevent it from scaling controller back up)
    scale_deployment "${OPERATOR_DEPLOYMENT}" "${OPERATOR_NAMESPACE}" 0 "Scaling down"
    OPERATOR_SCALED_DOWN="true"

    # Delete webhook (so we can patch Account while controller is down)
    delete_webhook

    # Scale down controller
    scale_deployment "${CONTROLLER_DEPLOYMENT}" "${CONTROLLER_NAMESPACE}" 0 "Scaling down"
    CONTROLLER_SCALED_DOWN="true"
fi

# Apply changes (quick operations)
apply_configmap "${CM_YAML}"
patch_account

echo ""

# --- Phase 3: Scale Up and Restore ---
log_info "--- Phase 3: Scale Up and Restore ---"

if [[ "${DRY_RUN}" != "true" ]]; then
    # Scale controller back up (it will recreate webhook)
    scale_deployment "${CONTROLLER_DEPLOYMENT}" "${CONTROLLER_NAMESPACE}" "${CONTROLLER_REPLICAS}" "Scaling up"
    CONTROLLER_SCALED_DOWN="false"

    # Wait for webhook to be recreated
    log_info "Waiting for webhook to be recreated..."
    timeout=60
    elapsed=0
    while ! kubectl get validatingwebhookconfiguration "${WEBHOOK_NAME}" &>/dev/null; do
        sleep 2
        elapsed=$((elapsed + 2))
        if (( elapsed >= timeout )); then
            log_warn "Timeout waiting for webhook - controller may need more time"
            break
        fi
    done

    # Scale operator back up
    scale_deployment "${OPERATOR_DEPLOYMENT}" "${OPERATOR_NAMESPACE}" "${OPERATOR_REPLICAS}" "Scaling up"
    OPERATOR_SCALED_DOWN="false"

    # Restore subscription approval mode
    if [[ "${SUBSCRIPTION_CHANGED:-false}" == "true" && -n "${ORIGINAL_APPROVAL:-}" ]]; then
        log_info "Restoring subscription to ${ORIGINAL_APPROVAL}..."
        kubectl patch subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -n "${OPERATOR_NAMESPACE}" \
            --type=merge -p "{\"spec\":{\"installPlanApproval\":\"${ORIGINAL_APPROVAL}\"}}"
        SUBSCRIPTION_CHANGED="false"
    fi
fi

echo ""
log_info "=== Workaround Applied ==="
log_info "The controller will now proceed to Template and PullSecret steps."
log_info "Monitor with:"
log_info "  kubectl get account.nim.opendatahub.io ${ACCOUNT_NAME} -n ${NAMESPACE} -o yaml"
