#!/bin/bash
# ============================================
# process-templates.sh
# ============================================
# Processes all .template files and generates the actual config files.
#
# Usage:
#   1. Source platform-config.env and set deployment variables
#   2. Run: ./process-templates.sh
#
# Or for a new deployment:
#   ./process-templates.sh --new
# ============================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

echo "============================================"
echo "Processing templates..."
echo "============================================"

# Load platform config if not already loaded
if [ -z "${MASTER_DOMAIN}" ]; then
  if [ -f "${SCRIPT_DIR}/platform-config.env" ]; then
    echo "Loading platform-config.env..."
    source "${SCRIPT_DIR}/platform-config.env"
  else
    echo -e "${RED}ERROR: platform-config.env not found and MASTER_DOMAIN not set${NC}"
    exit 1
  fi
fi

# If --new flag, generate new deployment ID
if [ "$1" == "--new" ]; then
  echo ""
  echo -e "${YELLOW}Generating new deployment...${NC}"
  
  # Generate deployment ID
  export DEPLOYMENT_ID="${RESOURCE_PREFIX:-aiplatform}-$(openssl rand -hex 4)"
  echo "DEPLOYMENT_ID: ${DEPLOYMENT_ID}"
  
  # Derive other values
  export CLUSTER_NAME="${DEPLOYMENT_ID}-cluster"
  export AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo 'UNKNOWN')}"
  export S3_BUCKET="${DEPLOYMENT_ID}-storage-${AWS_ACCOUNT_ID}"
  export DB_IDENTIFIER="${DEPLOYMENT_ID}-db"
  export DB_NAME="${DB_NAME:-platform}"
  export DB_USER="${DB_USER:-admin}"
  export DB_PORT="${DB_PORT:-3306}"
  
  # Generate secrets
  export DB_PASSWORD=$(openssl rand -base64 32 | tr -d '=+/' | head -c 32)
  export BROKER_TOKEN=$(openssl rand -base64 32)
  export LARAVEL_APP_KEY="base64:$(openssl rand -base64 32)"
  
  # Defaults
  export BROKER_IMAGE_TAG="${BROKER_IMAGE_TAG:-latest}"
  export AGENT_IMAGE_TAG="${AGENT_IMAGE_TAG:-latest}"
  export TLS_SECRET_NAME="${WILDCARD_TLS_SECRET_NAME:-wildcard-tls-cert}"
  export AWS_REGION="${DEFAULT_AWS_REGION:-ap-southeast-2}"
  export ADMIN_EMAIL="${PLATFORM_ADMIN_EMAIL}"
  export DOMAIN="${MASTER_DOMAIN}"
  export HOSTED_ZONE_ID="${MASTER_HOSTED_ZONE_ID}"
  
  echo ""
  echo "Generated values:"
  echo "  DEPLOYMENT_ID:  ${DEPLOYMENT_ID}"
  echo "  CLUSTER_NAME:   ${CLUSTER_NAME}"
  echo "  S3_BUCKET:      ${S3_BUCKET}"
  echo "  DOMAIN:         ${DEPLOYMENT_ID}.${MASTER_DOMAIN}"
  echo ""
  
  # Save to file for reference
  cat > "${SCRIPT_DIR}/deployment-${DEPLOYMENT_ID}.env" <<EOF
# Deployment: ${DEPLOYMENT_ID}
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")

export DEPLOYMENT_ID="${DEPLOYMENT_ID}"
export CLUSTER_NAME="${CLUSTER_NAME}"
export S3_BUCKET="${S3_BUCKET}"
export DB_IDENTIFIER="${DB_IDENTIFIER}"
export AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID}"
export AWS_REGION="${AWS_REGION}"
export MASTER_DOMAIN="${MASTER_DOMAIN}"

# Secrets (store securely!)
export DB_PASSWORD="${DB_PASSWORD}"
export BROKER_TOKEN="${BROKER_TOKEN}"
export LARAVEL_APP_KEY="${LARAVEL_APP_KEY}"

# These will be populated after resources are created:
export DB_HOST=""
export EFS_ID=""
EOF
  
  echo -e "${GREEN}Deployment config saved to: deployment-${DEPLOYMENT_ID}.env${NC}"
  echo ""
fi

# Verify required variables
REQUIRED_VARS=(
  "AWS_ACCOUNT_ID"
  "AWS_REGION"
  "MASTER_DOMAIN"
  "DEPLOYMENT_ID"
  "CLUSTER_NAME"
  "S3_BUCKET"
  "TLS_SECRET_NAME"
  "BROKER_IMAGE_TAG"
  "AGENT_IMAGE_TAG"
)

# Variables needed for secrets (may not be set until later)
SECRET_VARS=(
  "DB_HOST"
  "DB_PORT"
  "DB_USER"
  "DB_PASSWORD"
  "DB_NAME"
  "BROKER_TOKEN"
  "LARAVEL_APP_KEY"
  "ANTHROPIC_API_KEY"
)

echo "Checking required variables..."
MISSING=""
for VAR in "${REQUIRED_VARS[@]}"; do
  if [ -z "${!VAR}" ]; then
    MISSING="${MISSING} ${VAR}"
  fi
done

if [ -n "${MISSING}" ]; then
  echo -e "${RED}ERROR: Missing required variables:${MISSING}${NC}"
  echo ""
  echo "Make sure you have either:"
  echo "  1. Sourced platform-config.env and set deployment variables"
  echo "  2. Run with --new flag to generate new deployment"
  exit 1
fi

echo -e "${GREEN}Required variables are set.${NC}"
echo ""

# Check for secret variables (warn if missing)
MISSING_SECRETS=""
for VAR in "${SECRET_VARS[@]}"; do
  if [ -z "${!VAR}" ]; then
    MISSING_SECRETS="${MISSING_SECRETS} ${VAR}"
  fi
done

if [ -n "${MISSING_SECRETS}" ]; then
  echo -e "${YELLOW}WARNING: Some secret variables not set:${MISSING_SECRETS}${NC}"
  echo "secrets.yaml.template will have empty values - fill in before applying"
  echo ""
fi

# Set derived variables for templates
export DOMAIN="${MASTER_DOMAIN}"
export HOSTED_ZONE_ID="${MASTER_HOSTED_ZONE_ID}"
export ADMIN_EMAIL="${PLATFORM_ADMIN_EMAIL}"

# Process IAM policy templates
echo "Processing IAM policies..."
cd "${SCRIPT_DIR}/aws/iam-policies"
for template in *.template; do
  if [ -f "$template" ]; then
    output="${template%.template}"
    echo "  ${template} -> ${output}"
    envsubst < "$template" > "$output"
  fi
done

# Process Kubernetes templates
echo "Processing Kubernetes templates..."

# Production environment
if [ -d "${SCRIPT_DIR}/k8s/environments/production" ]; then
  cd "${SCRIPT_DIR}/k8s/environments/production"
  for template in *.template; do
    if [ -f "$template" ]; then
      output="${template%.template}"
      echo "  environments/production/${template} -> ${output}"
      envsubst < "$template" > "$output"
    fi
  done
fi

# Broker base
if [ -d "${SCRIPT_DIR}/k8s/services/broker/base" ]; then
  cd "${SCRIPT_DIR}/k8s/services/broker/base"
  for template in *.template; do
    if [ -f "$template" ]; then
      output="${template%.template}"
      echo "  services/broker/base/${template} -> ${output}"
      envsubst < "$template" > "$output"
    fi
  done
fi

# Broker production overlay
if [ -d "${SCRIPT_DIR}/k8s/services/broker/overlays/production" ]; then
  cd "${SCRIPT_DIR}/k8s/services/broker/overlays/production"
  for template in *.template; do
    if [ -f "$template" ]; then
      output="${template%.template}"
      echo "  services/broker/overlays/production/${template} -> ${output}"
      envsubst < "$template" > "$output"
    fi
  done
fi

echo ""
echo "============================================"
echo -e "${GREEN}Template processing complete!${NC}"
echo "============================================"
echo ""
echo "Generated files:"
find "${SCRIPT_DIR}" -name "*.yaml" -o -name "*.json" 2>/dev/null | grep -v ".template" | grep -v "node_modules" | sort
echo ""
echo "Next steps:"
if [ "$1" == "--new" ]; then
  echo "  1. Create AWS resources (EKS, RDS, EFS, etc.)"
  echo "  2. Update deployment-${DEPLOYMENT_ID}.env with DB_HOST and EFS_ID"
  echo "  3. Source the env file and re-run: ./process-templates.sh"
  echo "  4. Run: kubectl apply -k k8s/environments/production"
else
  echo "  1. Review generated files"
  echo "  2. Run: kubectl apply -k k8s/environments/production"
fi
