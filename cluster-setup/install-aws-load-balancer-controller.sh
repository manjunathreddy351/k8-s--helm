
#!/bin/bash
set -euo pipefail

# Usage: ./cluster-setup/install-aws-load-balancer-controller.sh CLUSTER_NAME REGION

CLUSTER_NAME="${1:?Provide EKS cluster name}"
AWS_REGION="${2:?Provide AWS region}"

VERSION="v2.14.1"
CERT_VERSION="v1.13.5"
POLICY_NAME="AWSLoadBalancerControllerIAMPolicy"
ROLE_NAME="AmazonEKSLoadBalancerControllerRole-${CLUSTER_NAME}"

for cmd in aws kubectl eksctl curl awk sed; do
  command -v "$cmd" >/dev/null || {
    echo "Missing required command: $cmd"
    exit 1
  }
done

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

echo "Updating kubeconfig..."
aws eks update-kubeconfig \
  --name "$CLUSTER_NAME" \
  --region "$AWS_REGION"

echo "Detecting VPC ID automatically..."

VPC_ID=$(aws eks describe-cluster \
  --name "$CLUSTER_NAME" \
  --region "$AWS_REGION" \
  --query "cluster.resourcesVpcConfig.vpcId" \
  --output text)

if [[ -z "$VPC_ID" || "$VPC_ID" == "None" ]]; then
  echo "ERROR: Could not detect VPC ID"
  exit 1
fi

echo "Detected VPC ID: $VPC_ID"

echo "Associating OIDC..."
eksctl utils associate-iam-oidc-provider \
  --cluster "$CLUSTER_NAME" \
  --region "$AWS_REGION" \
  --approve

echo "Checking IAM policy..."

if ! aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  curl --retry 5 --retry-all-errors --retry-delay 3 \
    -fsSL \
    "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${VERSION}/docs/install/iam_policy.json" \
    -o "$TEMP_DIR/iam-policy.json"

  aws iam create-policy \
    --policy-name "$POLICY_NAME" \
    --policy-document "file://$TEMP_DIR/iam-policy.json"
else
  echo "Reusing existing IAM policy."
fi

echo "Creating controller IAM role and service account..."

eksctl create iamserviceaccount \
  --cluster "$CLUSTER_NAME" \
  --region "$AWS_REGION" \
  --namespace kube-system \
  --name aws-load-balancer-controller \
  --role-name "$ROLE_NAME" \
  --attach-policy-arn "$POLICY_ARN" \
  --override-existing-serviceaccounts \
  --approve

echo "Installing cert-manager..."

kubectl apply --validate=false -f \
  "https://github.com/jetstack/cert-manager/releases/download/${CERT_VERSION}/cert-manager.yaml"

kubectl rollout status deployment/cert-manager \
  -n cert-manager --timeout=180s

kubectl rollout status deployment/cert-manager-webhook \
  -n cert-manager --timeout=180s

echo "Downloading controller manifest..."

curl --retry 5 --retry-all-errors --retry-delay 3 \
  --connect-timeout 20 -fsSL \
  "https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases/download/${VERSION}/v2_14_1_full.yaml" \
  -o "$TEMP_DIR/controller.yaml"

# Preserve the IAM-annotated service account created by eksctl.
awk 'BEGIN { RS="---"; ORS="---" }
  !($0 ~ /kind: ServiceAccount/ &&
    $0 ~ /name: aws-load-balancer-controller/) { print }' \
  "$TEMP_DIR/controller.yaml" > "$TEMP_DIR/controller-clean.yaml"

sed "s|your-cluster-name|${CLUSTER_NAME}|g" \
  "$TEMP_DIR/controller-clean.yaml" > "$TEMP_DIR/controller-final.yaml"

echo "Installing AWS Load Balancer Controller..."

kubectl apply -f "$TEMP_DIR/controller-final.yaml"

echo "Configuring controller with automatic VPC ID..."

kubectl patch deployment aws-load-balancer-controller \
  -n kube-system \
  --type=json \
  -p="[
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":[
      \"--cluster-name=${CLUSTER_NAME}\",
      \"--ingress-class=alb\",
      \"--aws-region=${AWS_REGION}\",
      \"--aws-vpc-id=${VPC_ID}\"
    ]}
  ]"

echo "Installing ALB IngressClass..."

curl --retry 5 --retry-all-errors --retry-delay 3 \
  --connect-timeout 20 -fsSL \
  "https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases/download/${VERSION}/v2_14_1_ingclass.yaml" \
  -o "$TEMP_DIR/ingclass.yaml"

kubectl apply -f "$TEMP_DIR/ingclass.yaml"

echo "Waiting for controller..."

kubectl rollout status deployment/aws-load-balancer-controller \
  -n kube-system --timeout=300s

echo "Controller installation completed!"

kubectl get deployment aws-load-balancer-controller -n kube-system

kubectl get serviceaccount aws-load-balancer-controller -n kube-system

kubectl get ingressclass
