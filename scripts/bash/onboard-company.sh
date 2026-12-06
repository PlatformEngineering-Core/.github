#!/usr/bin/env bash

set -Eeuo pipefail

PLATFORM_REPO="PlatformEngineering-Core/platform-enablement"
COLLECTOR_REPO="PlatformEngineering-Core/OTel-Collector"
DEFAULT_APPS_ORG="PlatformEngineering-Apps"
DRY_RUN=false
COMPANY=""
APPS_ORG=""
AREAS=""
CONFIGURE_COLLECTOR=false

usage() {
  cat <<'EOF'
Uso:
  bash scripts/bash/onboard-company.sh [opcoes]

Cria ou reutiliza os GitHub Environments de uma company e cadastra as
variaveis e secrets usadas pela plataforma.

Opcoes:
  --company <nome>       Nome exato do Environment
  --apps-org <org>       Organizacao onde os repositorios serao criados
  --areas <lista>        Areas separadas por virgula
  --dry-run              Faz preflight e resumo sem gravar no GitHub
  -h, --help             Exibe esta ajuda

Valores secretos sao solicitados com entrada mascarada ou lidos de um JSON
AZURE_CREDENTIALS existente. Eles nunca aparecem no resumo ou no log.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --company)
      [[ $# -ge 2 ]] || { echo "Faltou valor para --company" >&2; exit 2; }
      COMPANY="$2"
      shift 2
      ;;
    --apps-org)
      [[ $# -ge 2 ]] || { echo "Faltou valor para --apps-org" >&2; exit 2; }
      APPS_ORG="$2"
      shift 2
      ;;
    --areas)
      [[ $# -ge 2 ]] || { echo "Faltou valor para --areas" >&2; exit 2; }
      AREAS="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Opcao desconhecida: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

banner() {
  printf '\033[2J\033[H'
  cat <<'EOF'
================================================================
     PLATFORM ENGINEERING - COMPANY ONBOARDING
     GitHub Environments | Tokens | Azure access | Collector
================================================================
Nenhum secret sera exibido. Nenhuma escrita ocorre antes da confirmacao.
EOF
  printf '\n'
}

fail() {
  printf '\nERRO: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf '  [OK] %s\n' "$*"
}

warn() {
  printf '  [AVISO] %s\n' "$*"
}

ask_text() {
  local variable="$1" label="$2" default_value="${3:-}" answer
  if [[ -n "$default_value" ]]; then
    read -r -p "$label [$default_value]: " answer
    answer="${answer:-$default_value}"
  else
    read -r -p "$label: " answer
  fi
  printf -v "$variable" '%s' "$answer"
}

ask_secret() {
  local variable="$1" label="$2" value
  printf '%s: ' "$label"
  IFS= read -r -s value
  printf '\n'
  [[ -n "$value" ]] || fail "Valor obrigatorio ausente: $label"
  printf -v "$variable" '%s' "$value"
}

ask_yes_no() {
  local prompt="$1" default_value="${2:-n}" answer regex
  if [[ "$default_value" == "y" ]]; then
    regex='^(s|sim|n|nao|yes|y|no)?$'
    while true; do
      read -r -p "$prompt [S/n]: " answer
      answer="${answer,,}"
      [[ "$answer" =~ $regex ]] || continue
      [[ -z "$answer" || "$answer" == "s" || "$answer" == "sim" || "$answer" == "y" || "$answer" == "yes" ]] && return 0
      return 1
    done
  fi

  regex='^(s|sim|n|nao|yes|y|no)?$'
  while true; do
    read -r -p "$prompt [s/N]: " answer
    answer="${answer,,}"
    [[ "$answer" =~ $regex ]] || continue
    [[ "$answer" == "s" || "$answer" == "sim" || "$answer" == "y" || "$answer" == "yes" ]]
    return
  done
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Comando obrigatorio ausente: $1"
}

environment_exists() {
  local repo="$1" env="$2"
  gh api --paginate "repos/$repo/environments?per_page=100" \
    --jq '.environments[].name' 2>/dev/null | grep -Fqx "$env"
}

secret_exists() {
  local repo="$1" env="$2" name="$3"
  gh secret list --repo "$repo" --env "$env" --json name \
    --jq '.[].name' 2>/dev/null | grep -Fqx "$name"
}

variable_get() {
  local repo="$1" env="$2" name="$3"
  gh variable get "$name" --repo "$repo" --env "$env" --json value \
    --jq '.value' 2>/dev/null || true
}

repo_variable_get() {
  local repo="$1" name="$2"
  gh variable get "$name" --repo "$repo" --json value \
    --jq '.value' 2>/dev/null || true
}

encode_environment() {
  jq -rn --arg value "$1" '$value | @uri'
}

check_repo_admin() {
  local repo="$1" permission
  permission="$(gh api "repos/$repo" --jq '.permissions.admin' 2>/dev/null || true)"
  [[ "$permission" == "true" ]] || fail "A conta atual nao tem Administration em $repo."
  pass "GitHub administration: $repo"
}

check_pat_scopes() {
  local token="$1" output scopes normalized_scopes scope missing=0
  output="$(GH_TOKEN="$token" gh api -i user 2>/dev/null)" ||
    fail "PE-CROSS-TERRAFORM invalido ou expirado."
  scopes="$(sed -n 's/^[Xx]-[Oo]auth-[Ss]copes: *//p' <<< "$output" | tr -d '\r')"
  [[ -n "$scopes" ]] || fail "PE-CROSS-TERRAFORM deve ser PAT Classic com X-OAuth-Scopes visiveis."
  normalized_scopes="$(tr ',' '\n' <<< "$scopes" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

  for scope in repo workflow admin:org delete_repo; do
    if ! grep -Fqx "$scope" <<< "$normalized_scopes"; then
      printf '  [FALHA] Escopo ausente no PE-CROSS-TERRAFORM: %s\n' "$scope" >&2
      missing=1
    fi
  done
  [[ "$missing" -eq 0 ]] || fail "Regere o PAT Classic com repo, workflow, admin:org e delete_repo."
  pass "PE-CROSS-TERRAFORM valido com os escopos obrigatorios"
}

validate_company() {
  [[ "$COMPANY" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] ||
    fail "Company deve comecar/terminar com letra ou numero e usar apenas letras, numeros e hifens."
  [[ ${#COMPANY} -le 32 ]] || fail "Company deve ter no maximo 32 caracteres."
  [[ "$COMPANY" != *"--"* ]] || fail "Company nao pode conter hifens consecutivos."
  COMPANY_SLUG="${COMPANY,,}"
}

normalize_areas() {
  AREAS="$(awk -F',' '{
    for (i = 1; i <= NF; i++) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
      if ($i != "" && !seen[$i]++) {
        result = result (result == "" ? "" : ",") $i
      }
    }
  } END { print result }' <<< "$AREAS")"
  [[ -n "$AREAS" ]] || fail "Informe ao menos uma area."
}

validate_azure_credentials_file() {
  local path="$1" missing=0 key
  [[ -f "$path" ]] || fail "Arquivo AZURE_CREDENTIALS nao encontrado: $path"
  jq -e . "$path" >/dev/null 2>&1 || fail "AZURE_CREDENTIALS nao contem JSON valido."
  for key in clientId clientSecret subscriptionId tenantId; do
    if ! jq -e --arg key "$key" '.[$key] | type == "string" and length > 0' "$path" >/dev/null; then
      printf '  [FALHA] AZURE_CREDENTIALS sem %s\n' "$key" >&2
      missing=1
    fi
  done
  [[ "$missing" -eq 0 ]] || fail "AZURE_CREDENTIALS incompleto."
  AZURE_CREDENTIALS="$(jq -c . "$path")"
}

check_azure_permissions() {
  local client_id="$1" subscription_id="$2" roles
  command -v az >/dev/null 2>&1 || fail "Azure CLI (az) e obrigatoria para verificar o Service Principal."
  az account show --output none >/dev/null 2>&1 ||
    fail "Azure CLI nao autenticada. Rode az login."
  az ad sp show --id "$client_id" --output none >/dev/null 2>&1 ||
    fail "Service Principal da company nao foi encontrado."

  roles="$(az role assignment list \
    --assignee "$client_id" \
    --scope "/subscriptions/$subscription_id" \
    --query '[].roleDefinitionName' -o tsv 2>/dev/null | sort -u)" ||
    fail "Nao foi possivel ler as role assignments do Service Principal."

  for role in Contributor "User Access Administrator"; do
    if ! grep -Fqx "$role" <<< "$roles"; then
      fail "Service Principal sem a role '$role' no escopo da subscription."
    fi
  done
  pass "Azure RBAC: Contributor e User Access Administrator na subscription"

  if ! ask_yes_no "Application.ReadWrite.OwnedBy ja recebeu admin consent no Microsoft Graph?" "n"; then
    fail "Conceda Application.ReadWrite.OwnedBy antes de iniciar o onboarding."
  fi
}

declare -a CHANGE_REPOS=()
declare -a CHANGE_ENVS=()
declare -a CHANGE_TYPES=()
declare -a CHANGE_NAMES=()
declare -a CHANGE_VALUES=()

queue_variable() {
  if [[ -z "$4" ]]; then
    warn "Pulando variable opcional vazia: $3"
    return
  fi
  CHANGE_REPOS+=("$1")
  CHANGE_ENVS+=("$2")
  CHANGE_TYPES+=("variable")
  CHANGE_NAMES+=("$3")
  CHANGE_VALUES+=("$4")
}

queue_secret() {
  CHANGE_REPOS+=("$1")
  CHANGE_ENVS+=("$2")
  CHANGE_TYPES+=("secret")
  CHANGE_NAMES+=("$3")
  CHANGE_VALUES+=("$4")
}

queue_secret_preserving_existing() {
  local repo="$1" env="$2" name="$3" value="$4"
  if secret_exists "$repo" "$env" "$name"; then
    if ! ask_yes_no "$name ja existe. Substituir?" "n"; then
      warn "Mantendo secret existente: $name"
      return
    fi
  fi
  queue_secret "$repo" "$env" "$name" "$value"
}

collect_repo_variable() {
  local variable="$1" repo="$2" name="$3" label="$4" default_value="$5" existing value
  existing="$(repo_variable_get "$repo" "$name")"
  if [[ -n "$existing" ]] && ! ask_yes_no "$name ja esta definido como '$existing'. Alterar?" "n"; then
    warn "Mantendo variable de repositorio existente: $name"
    printf -v "$variable" '%s' "$existing"
    return
  fi
  ask_text value "$label" "${existing:-$default_value}"
  printf -v "$variable" '%s' "$value"
  queue_variable "$repo" "" "$name" "$value"
}

collect_optional_secret() {
  local repo="$1" env="$2" name="$3" label="$4" value
  if secret_exists "$repo" "$env" "$name"; then
    if ! ask_yes_no "$name ja existe. Substituir?" "n"; then
      warn "Mantendo secret existente: $name"
      return
    fi
  elif ! ask_yes_no "$label esta disponivel para cadastro agora?" "n"; then
    warn "Pulando secret opcional: $name"
    return
  fi
  ask_secret value "$label"
  queue_secret "$repo" "$env" "$name" "$value"
  unset value
}

apply_changes() {
  local encoded index repo env type name value
  for repo in "$PLATFORM_REPO" "$COLLECTOR_REPO"; do
    if [[ "$repo" == "$COLLECTOR_REPO" && "$CONFIGURE_COLLECTOR" != true ]]; then
      continue
    fi
    encoded="$(encode_environment "$COMPANY")"
    if environment_exists "$repo" "$COMPANY"; then
      pass "Reutilizando Environment: $repo [$COMPANY]"
    elif [[ "$DRY_RUN" == true ]]; then
      printf '  [DRY-RUN] Criaria Environment: %s [%s]\n' "$repo" "$COMPANY"
    else
      gh api --method PUT "repos/$repo/environments/$encoded" --silent
      pass "Environment criado: $repo [$COMPANY]"
    fi
  done

  for index in "${!CHANGE_TYPES[@]}"; do
    repo="${CHANGE_REPOS[$index]}"
    env="${CHANGE_ENVS[$index]}"
    type="${CHANGE_TYPES[$index]}"
    name="${CHANGE_NAMES[$index]}"
    value="${CHANGE_VALUES[$index]}"

    if [[ "$DRY_RUN" == true ]]; then
      printf '  [DRY-RUN] %s %s em %s [%s]\n' "$type" "$name" "$repo" "$env"
      continue
    fi

    if [[ "$type" == "variable" ]]; then
      if [[ -n "$env" ]]; then
        gh variable set "$name" --repo "$repo" --env "$env" --body "$value" >/dev/null
      else
        gh variable set "$name" --repo "$repo" --body "$value" >/dev/null
      fi
    else
      printf '%s' "$value" | gh secret set "$name" --repo "$repo" --env "$env" >/dev/null
    fi
    pass "$type $name em $repo [$env]"
  done
}

cleanup() {
  unset AZURE_CREDENTIALS CROSS_PAT
  unset CHANGE_VALUES 2>/dev/null || true
}
trap cleanup EXIT

banner
require_command gh
require_command jq

gh api user --silent >/dev/null 2>&1 || fail "GitHub CLI nao autenticada. Rode gh auth login."
GH_USER="$(gh api user --jq '.login')"
pass "GitHub autenticado: $GH_USER"

printf '\n=== Preflight: credenciais preparadas ===\n'
if ! ask_yes_no "Os tokens/credenciais obrigatorios da company ja foram gerados?" "n"; then
  cat <<'EOF'

Nada foi criado. Antes de reexecutar, prepare:
  - PE-CROSS-TERRAFORM (PAT Classic: repo, workflow, admin:org, delete_repo)
  - AZURE_CREDENTIALS JSON do Service Principal da company
  - acesso administrativo aos repos platform-enablement e OTel-Collector
  - GitHub App do iDPw-backend instalado na org de apps
EOF
  exit 0
fi

check_repo_admin "$PLATFORM_REPO"

while [[ -z "$COMPANY" ]]; do
  ask_text COMPANY "Nome da company / GitHub Environment"
done
validate_company

[[ -n "$APPS_ORG" ]] || ask_text APPS_ORG "Organizacao destino dos app repos" "$DEFAULT_APPS_ORG"
gh api "orgs/$APPS_ORG" --silent >/dev/null 2>&1 ||
  fail "A organizacao GitHub '$APPS_ORG' nao existe ou nao esta acessivel."
pass "Organizacao de apps acessivel: $APPS_ORG"

if ! ask_yes_no "O GitHub App iDPw-backend ja esta instalado na org $APPS_ORG?" "n"; then
  fail "Instale o GitHub App iDPw-backend antes de continuar."
fi

[[ -n "$AREAS" ]] || ask_text AREAS "Areas separadas por virgula"
normalize_areas

printf '\n=== Token de automacao GitHub ===\n'
ask_secret CROSS_PAT "Cole PE-CROSS-TERRAFORM (PAT Classic)"
check_pat_scopes "$CROSS_PAT"
GH_TOKEN="$CROSS_PAT" gh api "orgs/$APPS_ORG" --silent >/dev/null 2>&1 ||
  fail "PE-CROSS-TERRAFORM nao acessa a org $APPS_ORG."
pass "PE-CROSS-TERRAFORM acessa a org $APPS_ORG"

printf '\n=== Credencial Azure da company ===\n'
ask_text AZURE_CREDENTIALS_PATH "Caminho do arquivo JSON AZURE_CREDENTIALS"
validate_azure_credentials_file "$AZURE_CREDENTIALS_PATH"
AZURE_CLIENT_ID_VALUE="$(jq -r '.clientId' "$AZURE_CREDENTIALS_PATH")"
AZURE_SUBSCRIPTION_ID_VALUE="$(jq -r '.subscriptionId' "$AZURE_CREDENTIALS_PATH")"
pass "AZURE_CREDENTIALS valido"
check_azure_permissions "$AZURE_CLIENT_ID_VALUE" "$AZURE_SUBSCRIPTION_ID_VALUE"

printf '\n=== Configuracao do platform-enablement ===\n'
collect_repo_variable STORAGE_ACCOUNT "$PLATFORM_REPO" AZURE_STORAGE_ACCOUNT_NAME \
  "Storage Account dos states" "stplatformengineering3"
collect_repo_variable STORAGE_CONTAINER "$PLATFORM_REPO" AZURE_STORAGE_CONTAINER_NAME \
  "Container dos states" "projects-states"
ask_text IDPW_BACKEND_PRINCIPAL_ID "Object ID da MI do iDPw-backend (Enter para pular)"
ask_secret STORAGE_SAS "AZURE_STORAGE_ACCOUNT_SAS_TOKEN"

queue_variable "$PLATFORM_REPO" "$COMPANY" GH_TARGET_APPS "$APPS_ORG"
queue_variable "$PLATFORM_REPO" "$COMPANY" GH_AREAS "$AREAS"
queue_variable "$PLATFORM_REPO" "$COMPANY" IDPW_BACKEND_PRINCIPAL_ID "$IDPW_BACKEND_PRINCIPAL_ID"
queue_secret_preserving_existing "$PLATFORM_REPO" "$COMPANY" AZURE_CREDENTIALS "$AZURE_CREDENTIALS"
queue_secret_preserving_existing "$PLATFORM_REPO" "$COMPANY" AZURE_STORAGE_ACCOUNT_SAS_TOKEN "$STORAGE_SAS"
queue_secret_preserving_existing "$PLATFORM_REPO" "$COMPANY" GH_PE_CROSS_TERRAFORM "$CROSS_PAT"

for secret_spec in \
  "INFRACOST_API_KEY|Infracost API key" \
  "TF_VAR_SONAR_TOKEN|Sonar token" \
  "TF_VAR_SNYK_API_KEY|Snyk API key" \
  "TF_VAR_SAFETY_API_KEY|Safety API key" \
  "TF_VAR_GITLEAKS_LICENSE|Gitleaks license" \
  "TF_VAR_OTLP_GRAFANA_ENDPOINT|Grafana OTLP endpoint secret" \
  "TF_VAR_OTLP_GRAFANA_HEADERS|Grafana OTLP headers secret" \
  "TF_VAR_OTLP_HONEYCOMB_HEADERS|Honeycomb OTLP headers secret" \
  "TF_VAR_OTLP_NEWRELIC_HEADERS|New Relic OTLP headers secret"; do
  IFS='|' read -r secret_name secret_label <<< "$secret_spec"
  collect_optional_secret "$PLATFORM_REPO" "$COMPANY" "$secret_name" "$secret_label"
done

printf '\n=== OTel Collector (opcional neste onboarding) ===\n'
if ask_yes_no "Configurar tambem o GitHub Environment do OTel Collector?" "y"; then
  CONFIGURE_COLLECTOR=true
  check_repo_admin "$COLLECTOR_REPO"

  if ! ask_yes_no "A identidade OIDC, os roles Azure e o state do Collector ja foram preparados?" "n"; then
    warn "O Environment sera criado, mas os IDs OIDC/vars nao serao cadastrados."
  else
    ask_secret COLLECTOR_CLIENT_ID "AZURE_CLIENT_ID do Collector"
    ask_secret COLLECTOR_TENANT_ID "AZURE_TENANT_ID do Collector"
    ask_secret COLLECTOR_SUBSCRIPTION_ID "AZURE_SUBSCRIPTION_ID do Collector"
    ask_text COLLECTOR_RESOURCE_GROUP "Resource Group existente do Collector"
    ask_text COLLECTOR_ACAE "Container Apps Environment existente"
    ask_text COLLECTOR_LOG_ANALYTICS "Log Analytics Workspace existente"
    ask_text COLLECTOR_STATE_ACCOUNT "Storage Account do state do Collector"
    ask_text COLLECTOR_STATE_CONTAINER "Container do state do Collector"

    queue_secret_preserving_existing "$COLLECTOR_REPO" "$COMPANY" AZURE_CLIENT_ID "$COLLECTOR_CLIENT_ID"
    queue_secret_preserving_existing "$COLLECTOR_REPO" "$COMPANY" AZURE_TENANT_ID "$COLLECTOR_TENANT_ID"
    queue_secret_preserving_existing "$COLLECTOR_REPO" "$COMPANY" AZURE_SUBSCRIPTION_ID "$COLLECTOR_SUBSCRIPTION_ID"
    queue_variable "$COLLECTOR_REPO" "$COMPANY" OTEL_COLLECTOR_RESOURCE_GROUP_NAME "$COLLECTOR_RESOURCE_GROUP"
    queue_variable "$COLLECTOR_REPO" "$COMPANY" OTEL_CONTAINER_APP_ENVIRONMENT_NAME "$COLLECTOR_ACAE"
    queue_variable "$COLLECTOR_REPO" "$COMPANY" OTEL_LOG_ANALYTICS_WORKSPACE_NAME "$COLLECTOR_LOG_ANALYTICS"
    queue_variable "$COLLECTOR_REPO" "$COMPANY" TF_STATE_STORAGE_ACCOUNT "$COLLECTOR_STATE_ACCOUNT"
    queue_variable "$COLLECTOR_REPO" "$COMPANY" TF_STATE_CONTAINER "$COLLECTOR_STATE_CONTAINER"
  fi

  ask_text GRAFANA_ENDPOINT "Grafana OTLP endpoint HTTPS terminando em /otlp"
  [[ "$GRAFANA_ENDPOINT" =~ ^https://[^[:space:]]+/otlp/?$ ]] ||
    fail "Endpoint Grafana invalido; use HTTPS e termine em /otlp."
  queue_variable "$COLLECTOR_REPO" "$COMPANY" GRAFANA_CLOUD_OTLP_ENDPOINT "${GRAFANA_ENDPOINT%/}"
  ask_secret GRAFANA_INSTANCE_ID "Grafana Cloud Instance ID"
  ask_secret GRAFANA_API_KEY "Grafana Cloud API Token"
  queue_secret_preserving_existing "$COLLECTOR_REPO" "$COMPANY" GRAFANA_CLOUD_INSTANCE_ID "$GRAFANA_INSTANCE_ID"
  queue_secret_preserving_existing "$COLLECTOR_REPO" "$COMPANY" GRAFANA_CLOUD_API_KEY "$GRAFANA_API_KEY"

  if secret_exists "$COLLECTOR_REPO" "$COMPANY" OTEL_COLLECTOR_BEARER_TOKEN; then
    if ask_yes_no "Bearer existente do Collector sera rotacionado agora?" "n"; then
      ask_secret COLLECTOR_BEARER "Novo Collector Bearer Token"
      queue_secret "$COLLECTOR_REPO" "$COMPANY" OTEL_COLLECTOR_BEARER_TOKEN "$COLLECTOR_BEARER"
      queue_secret "$PLATFORM_REPO" "$COMPANY" OTEL_COLLECTOR_HEADERS "Authorization=Bearer $COLLECTOR_BEARER"
    else
      warn "Mantendo bearer existente; OTEL_COLLECTOR_HEADERS nao sera alterado."
    fi
  else
    require_command openssl
    COLLECTOR_BEARER="$(openssl rand -base64 32 | tr -d '=\n' | tr '+/' '-_')"
    queue_secret "$COLLECTOR_REPO" "$COMPANY" OTEL_COLLECTOR_BEARER_TOKEN "$COLLECTOR_BEARER"
    queue_secret "$PLATFORM_REPO" "$COMPANY" OTEL_COLLECTOR_HEADERS "Authorization=Bearer $COLLECTOR_BEARER"
    pass "Bearer do Collector sera gerado localmente e cadastrado nos dois Environments"
  fi

  ask_text COLLECTOR_ENDPOINT "Collector endpoint HTTPS (Enter se ainda nao publicado)"
  if [[ -n "$COLLECTOR_ENDPOINT" ]]; then
    [[ "$COLLECTOR_ENDPOINT" =~ ^https://[^[:space:]]+$ ]] ||
      fail "Collector endpoint invalido."
    queue_variable "$PLATFORM_REPO" "$COMPANY" OTEL_COLLECTOR_ENDPOINT "${COLLECTOR_ENDPOINT%/}"
  fi
fi

printf '\n=== Resumo da execucao ===\n'
printf '  Company: %s (slug: %s)\n' "$COMPANY" "$COMPANY_SLUG"
printf '  Apps org: %s\n' "$APPS_ORG"
printf '  Areas: %s\n' "$AREAS"
printf '  Platform Environment: %s [%s]\n' "$PLATFORM_REPO" "$COMPANY"
if [[ "$CONFIGURE_COLLECTOR" == true ]]; then
  printf '  Collector Environment: %s [%s]\n' "$COLLECTOR_REPO" "$COMPANY"
fi
printf '  Alteracoes pendentes: %s\n' "${#CHANGE_TYPES[@]}"
printf '  Modo: %s\n' "$(if [[ "$DRY_RUN" == true ]]; then printf 'dry-run'; else printf 'write'; fi)"

printf '\nNomes que serao gravados (sem valores):\n'
for index in "${!CHANGE_TYPES[@]}"; do
  printf '  - %s: %s em %s [%s]\n' \
    "${CHANGE_TYPES[$index]}" \
    "${CHANGE_NAMES[$index]}" \
    "${CHANGE_REPOS[$index]}" \
    "${CHANGE_ENVS[$index]:-(repo)}"
done

if ! ask_yes_no "Confirmar este onboarding?" "n"; then
  printf '\nCancelado. Nenhuma alteracao foi gravada.\n'
  exit 0
fi

apply_changes

printf '\n=== Concluido ===\n'
if [[ "$DRY_RUN" == true ]]; then
  printf 'Preflight e plano concluidos em dry-run. Nenhum dado foi gravado.\n'
else
  printf 'Environments e configuracoes cadastrados para %s.\n' "$COMPANY"
  printf 'Apos este script, valide o company no portal e execute o deploy do Collector quando aplicavel.\n'
fi
