# Platform Deployment Guide (Fully Automated)

This document provides step-by-step instructions for deploying a new platform instance.
**Zero user input required** - the deployer agent decides and generates everything.

## Overview

```
User says: "Deploy this app: github.com/org/webapp, github.com/org/k8s, github.com/org/agent"
    │
    ▼
Agent reads platform-config.env (fixed values from platform owner)
    │
    ▼
Agent generates unique DEPLOYMENT_ID and all resource names
    │
    ▼
Agent creates all AWS resources
    │
    ▼
Agent returns: "✅ Your platform is ready at https://platform-a1b2c3d4.sapay.me"
```

## Prerequisites

### Required Tools
```bash
# Verify all tools are installed
aws --version          # AWS CLI v2
eksctl version         # eksctl
kubectl version        # kubectl
helm version           # Helm 3
docker --version       # Docker
envsubst --version     # Part of gettext
jq --version           # JSON processor
```

### Platform Configuration
The deployer agent must have access to `platform-config.env` with the platform owner's fixed values.

---

## Step 1: Load Platform Configuration

```bash
# Load platform owner's fixed configuration
source platform-config.env

# Verify required platform config is set
REQUIRED_PLATFORM_VARS=(
  "MASTER_DOMAIN"
  "MASTER_HOSTED_ZONE_ID"
  "PLATFORM_ADMIN_EMAIL"
  "DEFAULT_AWS_REGION"
  "DEPLOYER_AWS_ACCESS_KEY_ID"
  "DEPLOYER_AWS_SECRET_ACCESS_KEY"
  "ANTHROPIC_API_KEY"
  "RESOURCE_PREFIX"
)

for VAR in "${REQUIRED_PLATFORM_VARS[@]}"; do
  if [ -z "${!VAR}" ]; then
    echo "ERROR: Missing platform config: ${VAR}"
    exit 1
  fi
done

echo "✅ Platform configuration loaded"
```

---

## Step 2: Configure AWS Credentials

```bash
export AWS_ACCESS_KEY_ID="${DEPLOYER_AWS_ACCESS_KEY_ID}"
export AWS_SECRET_ACCESS_KEY="${DEPLOYER_AWS_SECRET_ACCESS_KEY}"
export AWS_REGION="${DEFAULT_AWS_REGION}"

# Verify credentials and get account ID
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

if [ -z "${AWS_ACCOUNT_ID}" ]; then
  echo "ERROR: Failed to authenticate with AWS"
  exit 1
fi

echo "✅ AWS authenticated. Account: ${AWS_ACCOUNT_ID}"
```

---

## Step 3: Generate Unique Deployment ID and Resource Names

```bash
# Generate unique deployment ID (8 hex characters)
export DEPLOYMENT_ID="${RESOURCE_PREFIX}-$(openssl rand -hex 4)"
echo "Generated DEPLOYMENT_ID: ${DEPLOYMENT_ID}"

# Derive all resource names from DEPLOYMENT_ID
export CLUSTER_NAME="${DEPLOYMENT_ID}-cluster"
export S3_BUCKET="${DEPLOYMENT_ID}-storage-${AWS_ACCOUNT_ID}"
export DB_IDENTIFIER="${DEPLOYMENT_ID}-db"
export EFS_NAME="${DEPLOYMENT_ID}-efs"
export DB_SUBNET_GROUP="${DEPLOYMENT_ID}-db-subnet"
export DB_SECURITY_GROUP="${DEPLOYMENT_ID}-db-sg"
export EFS_SECURITY_GROUP="${DEPLOYMENT_ID}-efs-sg"

# Domain configuration (flat structure under master domain)
export DEPLOYMENT_DOMAIN="${DEPLOYMENT_ID}.${MASTER_DOMAIN}"
export BASE_DOMAIN="${MASTER_DOMAIN}"

# Database configuration
export DB_NAME="platform"
export DB_USER="admin"
export DB_PORT="3306"

# Generate secrets
export DB_PASSWORD=$(openssl rand -base64 32 | tr -d '=+/' | head -c 32)
export BROKER_TOKEN=$(openssl rand -base64 32)
export LARAVEL_APP_KEY="base64:$(openssl rand -base64 32)"

# Image tags
export BROKER_IMAGE_TAG="latest"
export AGENT_IMAGE_TAG="latest"

# TLS (uses platform-wide wildcard cert)
export TLS_SECRET_NAME="${WILDCARD_TLS_SECRET_NAME}"

echo "✅ All resource names generated"
echo "   Cluster:    ${CLUSTER_NAME}"
echo "   S3 Bucket:  ${S3_BUCKET}"
echo "   Domain:     ${DEPLOYMENT_DOMAIN}"
```

---

## Step 4: Check for Name Collisions

```bash
echo "Checking for resource name collisions..."

# Check EKS cluster doesn't exist
if aws eks describe-cluster --name "${CLUSTER_NAME}" 2>/dev/null; then
  echo "ERROR: EKS cluster ${CLUSTER_NAME} already exists"
  exit 1
fi

# Check S3 bucket doesn't exist
if aws s3api head-bucket --bucket "${S3_BUCKET}" 2>/dev/null; then
  echo "ERROR: S3 bucket ${S3_BUCKET} already exists"
  exit 1
fi

# Check RDS instance doesn't exist
if aws rds describe-db-instances --db-instance-identifier "${DB_IDENTIFIER}" 2>/dev/null; then
  echo "ERROR: RDS instance ${DB_IDENTIFIER} already exists"
  exit 1
fi

# Check DNS record doesn't exist
EXISTING_RECORD=$(aws route53 list-resource-record-sets \
  --hosted-zone-id "${MASTER_HOSTED_ZONE_ID}" \
  --query "ResourceRecordSets[?Name=='${DEPLOYMENT_DOMAIN}.']" \
  --output text)

if [ -n "${EXISTING_RECORD}" ]; then
  echo "ERROR: DNS record for ${DEPLOYMENT_DOMAIN} already exists"
  exit 1
fi

echo "✅ No collisions detected"
```

---

## Step 5: Create S3 Bucket

```bash
echo "Creating S3 bucket: ${S3_BUCKET}..."

aws s3 mb "s3://${S3_BUCKET}" --region "${AWS_REGION}"

# Enable versioning
aws s3api put-bucket-versioning \
  --bucket "${S3_BUCKET}" \
  --versioning-configuration Status=Enabled

# Block public access
aws s3api put-public-access-block \
  --bucket "${S3_BUCKET}" \
  --public-access-block-configuration \
  "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

# Tag the bucket
aws s3api put-bucket-tagging \
  --bucket "${S3_BUCKET}" \
  --tagging "TagSet=[{Key=DeploymentId,Value=${DEPLOYMENT_ID}},{Key=ManagedBy,Value=ai-deployer}]"

echo "✅ S3 bucket created"
```

**Verification:**
```bash
aws s3 ls | grep "${S3_BUCKET}"
```

---

## Step 6: Create EKS Cluster

```bash
echo "Creating EKS cluster: ${CLUSTER_NAME}..."
echo "This will take 15-20 minutes..."

eksctl create cluster \
  --name "${CLUSTER_NAME}" \
  --region "${AWS_REGION}" \
  --nodegroup-name "${DEPLOYMENT_ID}-workers" \
  --node-type "${DEFAULT_EKS_NODE_TYPE:-t3.large}" \
  --nodes "${DEFAULT_EKS_NODE_COUNT:-3}" \
  --nodes-min "${DEFAULT_EKS_NODE_MIN:-1}" \
  --nodes-max "${DEFAULT_EKS_NODE_MAX:-10}" \
  --with-oidc \
  --managed \
  --tags "DeploymentId=${DEPLOYMENT_ID},ManagedBy=ai-deployer"

echo "✅ EKS cluster created"
```

**Verification:**
```bash
kubectl get nodes
# Should show nodes in Ready state
```

---

## Step 7: Get VPC and Subnet Information

```bash
echo "Getting VPC information..."

export VPC_ID=$(aws eks describe-cluster \
  --name "${CLUSTER_NAME}" \
  --query 'cluster.resourcesVpcConfig.vpcId' \
  --output text)

export SUBNET_IDS=$(aws eks describe-cluster \
  --name "${CLUSTER_NAME}" \
  --query 'cluster.resourcesVpcConfig.subnetIds' \
  --output text)

export NODE_SG_ID=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:aws:eks:cluster-name,Values=${CLUSTER_NAME}" \
  --query 'SecurityGroups[?contains(GroupName, `node`)].GroupId | [0]' \
  --output text)

echo "✅ VPC Info retrieved"
echo "   VPC: ${VPC_ID}"
echo "   Node SG: ${NODE_SG_ID}"
```

---

## Step 8: Create RDS Database

```bash
echo "Creating RDS database: ${DB_IDENTIFIER}..."

# Create DB subnet group
aws rds create-db-subnet-group \
  --db-subnet-group-name "${DB_SUBNET_GROUP}" \
  --db-subnet-group-description "Subnet group for ${DEPLOYMENT_ID}" \
  --subnet-ids ${SUBNET_IDS} \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer

# Create security group for RDS
export DB_SG_ID=$(aws ec2 create-security-group \
  --group-name "${DB_SECURITY_GROUP}" \
  --description "Security group for RDS ${DEPLOYMENT_ID}" \
  --vpc-id "${VPC_ID}" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=DeploymentId,Value=${DEPLOYMENT_ID}},{Key=ManagedBy,Value=ai-deployer}]" \
  --query 'GroupId' --output text)

# Allow MySQL access from EKS nodes
aws ec2 authorize-security-group-ingress \
  --group-id "${DB_SG_ID}" \
  --protocol tcp \
  --port 3306 \
  --source-group "${NODE_SG_ID}"

# Create RDS instance
aws rds create-db-instance \
  --db-instance-identifier "${DB_IDENTIFIER}" \
  --db-instance-class "${DEFAULT_RDS_INSTANCE_CLASS:-db.t3.medium}" \
  --engine mysql \
  --engine-version "8.0" \
  --master-username "${DB_USER}" \
  --master-user-password "${DB_PASSWORD}" \
  --allocated-storage "${DEFAULT_RDS_STORAGE_GB:-20}" \
  --storage-type gp3 \
  --vpc-security-group-ids "${DB_SG_ID}" \
  --db-subnet-group-name "${DB_SUBNET_GROUP}" \
  --db-name "${DB_NAME}" \
  --backup-retention-period 7 \
  --no-publicly-accessible \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer

echo "Waiting for RDS to be available (5-10 minutes)..."
aws rds wait db-instance-available --db-instance-identifier "${DB_IDENTIFIER}"

# Get endpoint
export DB_HOST=$(aws rds describe-db-instances \
  --db-instance-identifier "${DB_IDENTIFIER}" \
  --query 'DBInstances[0].Endpoint.Address' --output text)

echo "✅ RDS database created"
echo "   Endpoint: ${DB_HOST}"
```

---

## Step 9: Create EFS Filesystem

```bash
echo "Creating EFS filesystem: ${EFS_NAME}..."

# Create EFS
export EFS_ID=$(aws efs create-file-system \
  --creation-token "${DEPLOYMENT_ID}" \
  --performance-mode generalPurpose \
  --throughput-mode bursting \
  --encrypted \
  --tags Key=Name,Value=${EFS_NAME} Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer \
  --query 'FileSystemId' --output text)

echo "Created EFS: ${EFS_ID}"
sleep 10

# Create security group for EFS
export EFS_SG_ID=$(aws ec2 create-security-group \
  --group-name "${EFS_SECURITY_GROUP}" \
  --description "Security group for EFS ${DEPLOYMENT_ID}" \
  --vpc-id "${VPC_ID}" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=DeploymentId,Value=${DEPLOYMENT_ID}},{Key=ManagedBy,Value=ai-deployer}]" \
  --query 'GroupId' --output text)

# Allow NFS access from EKS nodes
aws ec2 authorize-security-group-ingress \
  --group-id "${EFS_SG_ID}" \
  --protocol tcp \
  --port 2049 \
  --source-group "${NODE_SG_ID}"

# Create mount targets in each subnet
for SUBNET_ID in ${SUBNET_IDS}; do
  echo "Creating mount target in subnet ${SUBNET_ID}..."
  aws efs create-mount-target \
    --file-system-id "${EFS_ID}" \
    --subnet-id "${SUBNET_ID}" \
    --security-groups "${EFS_SG_ID}" 2>/dev/null || true
done

echo "Waiting for mount targets..."
sleep 30

echo "✅ EFS created"
echo "   EFS ID: ${EFS_ID}"
```

---

## Step 10: Create ECR Repositories

```bash
echo "Creating ECR repositories..."

# Create broker repository
aws ecr create-repository \
  --repository-name "${DEPLOYMENT_ID}/broker" \
  --image-scanning-configuration scanOnPush=true \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer \
  --region "${AWS_REGION}" || true

# Create agent repository
aws ecr create-repository \
  --repository-name "${DEPLOYMENT_ID}/agent" \
  --image-scanning-configuration scanOnPush=true \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer \
  --region "${AWS_REGION}" || true

export ECR_BROKER_REPO="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${DEPLOYMENT_ID}/broker"
export ECR_AGENT_REPO="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${DEPLOYMENT_ID}/agent"

echo "✅ ECR repositories created"
echo "   Broker: ${ECR_BROKER_REPO}"
echo "   Agent:  ${ECR_AGENT_REPO}"
```

---

## Step 11: Create IAM Policies

```bash
echo "Creating IAM policies..."

cd aws/iam-policies

# Process templates with current environment variables
envsubst < agent-s3-policy.json.template > agent-s3-policy.json
envsubst < s3-broker-policy.json.template > s3-broker-policy.json

# Create policies
aws iam create-policy \
  --policy-name "${DEPLOYMENT_ID}-agent-s3-policy" \
  --policy-document file://agent-s3-policy.json \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer

aws iam create-policy \
  --policy-name "${DEPLOYMENT_ID}-broker-s3-policy" \
  --policy-document file://s3-broker-policy.json \
  --tags Key=DeploymentId,Value=${DEPLOYMENT_ID} Key=ManagedBy,Value=ai-deployer

# Use existing platform-wide policies for cert-manager and EFS CSI
# (These are created once for the platform, not per deployment)

echo "✅ IAM policies created"
```

---

## Step 12: Create IRSA Service Accounts

```bash
echo "Creating IRSA service accounts..."

# Agent S3 access
eksctl create iamserviceaccount \
  --cluster "${CLUSTER_NAME}" \
  --namespace default \
  --name agent-s3-sa \
  --attach-policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${DEPLOYMENT_ID}-agent-s3-policy" \
  --approve \
  --override-existing-serviceaccounts

# Broker S3 access
eksctl create iamserviceaccount \
  --cluster "${CLUSTER_NAME}" \
  --namespace default \
  --name broker \
  --attach-policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${DEPLOYMENT_ID}-broker-s3-policy" \
  --approve \
  --override-existing-serviceaccounts

# EFS CSI Driver (uses platform-wide policy)
eksctl create iamserviceaccount \
  --cluster "${CLUSTER_NAME}" \
  --namespace kube-system \
  --name efs-csi-controller-sa \
  --attach-policy-arn "arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy" \
  --approve \
  --override-existing-serviceaccounts

# Cert-manager (uses platform-wide policy)
eksctl create iamserviceaccount \
  --cluster "${CLUSTER_NAME}" \
  --namespace cert-manager \
  --name cert-manager \
  --attach-policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${RESOURCE_PREFIX}-cert-manager-policy" \
  --approve \
  --override-existing-serviceaccounts

echo "✅ IRSA service accounts created"
```

---

## Step 13: Install AWS EFS CSI Driver

```bash
echo "Installing EFS CSI driver..."

helm repo add aws-efs-csi-driver https://kubernetes-sigs.github.io/aws-efs-csi-driver/
helm repo update

helm upgrade --install aws-efs-csi-driver aws-efs-csi-driver/aws-efs-csi-driver \
  --namespace kube-system \
  --set controller.serviceAccount.create=false \
  --set controller.serviceAccount.name=efs-csi-controller-sa

echo "✅ EFS CSI driver installed"
```

**Verification:**
```bash
kubectl get pods -n kube-system -l app=efs-csi-controller
```

---

## Step 14: Install cert-manager

```bash
echo "Installing cert-manager..."

helm repo add jetstack https://charts.jetstack.io
helm repo update

helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --set installCRDs=true \
  --set serviceAccount.create=false \
  --set serviceAccount.name=cert-manager

# Wait for cert-manager to be ready
kubectl wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=300s

echo "✅ cert-manager installed"
```

---

## Step 15: Install NGINX Ingress Controller

```bash
echo "Installing NGINX Ingress Controller..."

helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update

helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx \
  --create-namespace \
  --set controller.service.type=LoadBalancer

echo "Waiting for load balancer (60 seconds)..."
sleep 60

# Get load balancer hostname
export LB_HOSTNAME=$(kubectl get svc ingress-nginx-controller \
  -n ingress-nginx \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

echo "✅ Ingress controller installed"
echo "   Load Balancer: ${LB_HOSTNAME}"
```

---

## Step 16: Create ClusterIssuer and Wildcard Certificate

```bash
echo "Creating ClusterIssuer and wildcard certificate..."

# Create ClusterIssuer
cat <<EOF | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ${CLUSTER_ISSUER_NAME}
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${PLATFORM_ADMIN_EMAIL}
    privateKeySecretRef:
      name: letsencrypt-dns-key
    solvers:
    - dns01:
        route53:
          region: ${AWS_REGION}
          hostedZoneID: ${MASTER_HOSTED_ZONE_ID}
      selector:
        dnsZones:
        - '${MASTER_DOMAIN}'
EOF

# Create wildcard certificate (if not already exists for the platform)
cat <<EOF | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${TLS_SECRET_NAME}
  namespace: default
spec:
  secretName: ${TLS_SECRET_NAME}
  issuerRef:
    name: ${CLUSTER_ISSUER_NAME}
    kind: ClusterIssuer
  dnsNames:
  - "*.${MASTER_DOMAIN}"
  - "${MASTER_DOMAIN}"
EOF

echo "Waiting for certificate to be ready (2-5 minutes)..."
kubectl wait --for=condition=Ready certificate/${TLS_SECRET_NAME} -n default --timeout=300s

echo "✅ TLS certificate ready"
```

---

## Step 17: Configure DNS

```bash
echo "Configuring DNS for ${DEPLOYMENT_DOMAIN}..."

# Create DNS record for this deployment
aws route53 change-resource-record-sets \
  --hosted-zone-id "${MASTER_HOSTED_ZONE_ID}" \
  --change-batch "{
    \"Changes\": [{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${DEPLOYMENT_DOMAIN}\",
        \"Type\": \"CNAME\",
        \"TTL\": 300,
        \"ResourceRecords\": [{\"Value\": \"${LB_HOSTNAME}\"}]
      }
    }]
  }"

# Note: Individual session DNS records will be created by the broker
# using format: ${DEPLOYMENT_ID}-{session_id}.${MASTER_DOMAIN}

echo "✅ DNS configured"
echo "   ${DEPLOYMENT_DOMAIN} → ${LB_HOSTNAME}"
```

---

## Step 18: Process Kubernetes Templates

```bash
echo "Processing Kubernetes templates..."

# Set all variables needed for templates
export ADMIN_EMAIL="${PLATFORM_ADMIN_EMAIL}"
export DOMAIN="${MASTER_DOMAIN}"
export HOSTED_ZONE_ID="${MASTER_HOSTED_ZONE_ID}"

# Process all templates
cd k8s/environments/production
envsubst < certificates.yaml.template > certificates.yaml
envsubst < storage.yaml.template > storage.yaml
envsubst < cluster-autoscaler.yaml.template > cluster-autoscaler.yaml

cd ../../services/broker/base
envsubst < serviceaccounts.yaml.template > serviceaccounts.yaml

cd ../overlays/production
envsubst < kustomization.yaml.template > kustomization.yaml
envsubst < secrets.yaml.template > secrets.yaml

echo "✅ Templates processed"
```

---

## Step 19: Build and Push Docker Images

```bash
echo "Building and pushing Docker images..."

# Login to ECR
aws ecr get-login-password --region "${AWS_REGION}" | \
  docker login --username AWS --password-stdin "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

# Build and push broker
cd /path/to/broker-repo
docker build -t "${ECR_BROKER_REPO}:${BROKER_IMAGE_TAG}" .
docker push "${ECR_BROKER_REPO}:${BROKER_IMAGE_TAG}"

# Build and push agent
cd /path/to/agent-repo
docker build -t "${ECR_AGENT_REPO}:${AGENT_IMAGE_TAG}" .
docker push "${ECR_AGENT_REPO}:${AGENT_IMAGE_TAG}"

echo "✅ Docker images pushed"
```

---

## Step 20: Deploy Kubernetes Resources

```bash
echo "Deploying Kubernetes resources..."

cd k8s/environments/production
kubectl apply -k .

# Wait for deployments
kubectl wait --for=condition=available deployment/broker --timeout=300s

echo "✅ Kubernetes resources deployed"
```

**Verification:**
```bash
kubectl get pods
kubectl get svc
kubectl get ingress
```

---

## Step 21: Final Verification

```bash
echo "Running final verification..."

# Test broker health endpoint
sleep 10
HEALTH_CHECK=$(curl -s -o /dev/null -w "%{http_code}" "https://${DEPLOYMENT_DOMAIN}/health" || echo "000")

if [ "${HEALTH_CHECK}" == "200" ]; then
  echo "✅ Health check passed"
else
  echo "⚠️  Health check returned ${HEALTH_CHECK} - may need more time for SSL propagation"
fi
```

---

## Step 22: Output Deployment Summary

```bash
echo ""
echo "============================================"
echo "    DEPLOYMENT COMPLETE"
echo "============================================"
echo ""
echo "DEPLOYMENT ID: ${DEPLOYMENT_ID}"
echo ""
echo "URLS:"
echo "  Platform:    https://${DEPLOYMENT_DOMAIN}"
echo "  Health:      https://${DEPLOYMENT_DOMAIN}/health"
echo "  API Docs:    https://${DEPLOYMENT_DOMAIN}/docs"
echo ""
echo "SESSION URL FORMAT:"
echo "  Sessions will be accessible at:"
echo "  https://${DEPLOYMENT_ID}-{session-id}.${MASTER_DOMAIN}"
echo ""
echo "AWS RESOURCES CREATED:"
echo "  EKS Cluster: ${CLUSTER_NAME}"
echo "  RDS:         ${DB_IDENTIFIER}"
echo "  EFS:         ${EFS_ID}"
echo "  S3 Bucket:   ${S3_BUCKET}"
echo "  ECR Broker:  ${ECR_BROKER_REPO}"
echo "  ECR Agent:   ${ECR_AGENT_REPO}"
echo ""
echo "SECRETS (store securely):"
echo "  DB_HOST:        ${DB_HOST}"
echo "  DB_PASSWORD:    ${DB_PASSWORD}"
echo "  BROKER_TOKEN:   ${BROKER_TOKEN}"
echo "  LARAVEL_APP_KEY: ${LARAVEL_APP_KEY}"
echo ""
echo "============================================"

# Output JSON summary for programmatic use
cat <<EOF > deployment-output.json
{
  "deployment_id": "${DEPLOYMENT_ID}",
  "platform_url": "https://${DEPLOYMENT_DOMAIN}",
  "session_url_format": "https://${DEPLOYMENT_ID}-{session_id}.${MASTER_DOMAIN}",
  "aws_region": "${AWS_REGION}",
  "cluster_name": "${CLUSTER_NAME}",
  "s3_bucket": "${S3_BUCKET}",
  "db_host": "${DB_HOST}",
  "efs_id": "${EFS_ID}",
  "ecr_broker": "${ECR_BROKER_REPO}",
  "ecr_agent": "${ECR_AGENT_REPO}"
}
EOF

echo "Deployment details saved to: deployment-output.json"
```

---

## Cleanup (if needed)

To tear down the entire deployment:

```bash
# Load deployment ID
export DEPLOYMENT_ID="<deployment-id-to-delete>"

# Delete Kubernetes resources
kubectl delete -k k8s/environments/production

# Delete DNS record
aws route53 change-resource-record-sets \
  --hosted-zone-id "${MASTER_HOSTED_ZONE_ID}" \
  --change-batch "{
    \"Changes\": [{
      \"Action\": \"DELETE\",
      \"ResourceRecordSet\": {
        \"Name\": \"${DEPLOYMENT_ID}.${MASTER_DOMAIN}\",
        \"Type\": \"CNAME\",
        \"TTL\": 300,
        \"ResourceRecords\": [{\"Value\": \"${LB_HOSTNAME}\"}]
      }
    }]
  }"

# Delete EKS cluster
eksctl delete cluster --name "${DEPLOYMENT_ID}-cluster" --region "${AWS_REGION}"

# Delete RDS
aws rds delete-db-instance \
  --db-instance-identifier "${DEPLOYMENT_ID}-db" \
  --skip-final-snapshot

# Delete EFS mount targets first
for MT_ID in $(aws efs describe-mount-targets --file-system-id "${EFS_ID}" --query 'MountTargets[].MountTargetId' --output text); do
  aws efs delete-mount-target --mount-target-id "${MT_ID}"
done
sleep 60  # Wait for mount targets to delete

# Delete EFS
aws efs delete-file-system --file-system-id "${EFS_ID}"

# Delete S3 bucket
aws s3 rb "s3://${DEPLOYMENT_ID}-storage-${AWS_ACCOUNT_ID}" --force

# Delete ECR repositories
aws ecr delete-repository --repository-name "${DEPLOYMENT_ID}/broker" --force
aws ecr delete-repository --repository-name "${DEPLOYMENT_ID}/agent" --force

# Delete IAM policies (must detach first)
aws iam delete-policy --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${DEPLOYMENT_ID}-agent-s3-policy"
aws iam delete-policy --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${DEPLOYMENT_ID}-broker-s3-policy"

# Delete security groups
aws ec2 delete-security-group --group-id "${DB_SG_ID}"
aws ec2 delete-security-group --group-id "${EFS_SG_ID}"

# Delete DB subnet group
aws rds delete-db-subnet-group --db-subnet-group-name "${DEPLOYMENT_ID}-db-subnet"

echo "✅ Cleanup complete"
```
