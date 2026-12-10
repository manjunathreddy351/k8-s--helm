#!/bin/bash

set -euo pipefail

# Usage:
# ./install-aws-load-balancer-controller.sh <EKS_CLUSTER_NAME> <AWS_REGION>

CLUSTER_NAME="${1:?Please provide the EKS cluster name}"
AWS_REGION="${2:?Please provide the AWS region}"

LBC_VERSION="v2.17.0"
CERT_MANAGER_VERSION="v1.13.5"
POLICY_NAME="AWSLoadBalancerControllerIAMPolicy"
ROLE_NAME="AmazonEKSLoadBalancerControllerRole-${CLUSTER_NAME}"

for cmd in aws kubectl eksctl curl perl; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: $cmd is not installed."
    exit 1
  }
done

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

echo "Updating kubeconfig..."
aws eks update-kubeconfig \
  --name "$CLUSTER_NAME" \
  --region "$AWS_REGION"

echo "Associating IAM OIDC provider..."
eksctl utils associate-iam-oidc-provider \
  --cluster "$CLUSTER_NAME" \
  --region "$AWS_REGION" \
  --approve

echo "Checking IAM policy..."

if ! aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  curl -fsSL \
    https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json \
    -o "$TEMP_DIR/iam-policy.json"

  aws iam create-policy \
    --policy-name "$POLICY_NAME" \
    --policy-document "file://$TEMP_DIR/iam-policy.json"
else
  echo "IAM policy already exists. Reusing it."
fi

echo "Creating IAM role and Kubernetes service account..."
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
  "https://github.com/jetstack/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"

echo "Downloading AWS Load Balancer Controller manifest..."
curl -fsSL \
  "https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases/download/${LBC_VERSION}/v2_17_0_full.yaml" \
  -o "$TEMP_DIR/controller.yaml"

echo "Setting EKS cluster name..."
perl -pi -e "s/your-cluster-name/${CLUSTER_NAME}/g" \
  "$TEMP_DIR/controller.yaml"

echo "Installing AWS Load Balancer Controller..."
kubectl apply -f "$TEMP_DIR/controller.yaml"

echo "Applying IAM role annotation..."
kubectl annotate serviceaccount \
  aws-load-balancer-controller \
  -n kube-system \
  "eks.amazonaws.com/role-arn=${ROLE_ARN}" \
  --overwrite

echo "Restarting controller..."
kubectl rollout restart deployment/aws-load-balancer-controller \
  -n kube-system

echo "Installing ALB IngressClass..."
curl -fsSL \
  "https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases/download/${LBC_VERSION}/v2_17_0_ingclass.yaml" \
  -o "$TEMP_DIR/ingclass.yaml"

kubectl apply -f "$TEMP_DIR/ingclass.yaml"

echo "Waiting for controller..."
kubectl rollout status deployment/aws-load-balancer-controller \
  -n kube-system \
  --timeout=180s

echo "Installation completed!"
kubectl get pods -n kube-system | grep aws-load-balancer-controller
