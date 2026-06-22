# AWS EKS + Terraform Multi-Cloud Infrastructure POC

## Project Overview / プロジェクト概要 / 项目简介

**English**  
Infrastructure-as-Code (IaC) POC for deploying AWS EKS using Terraform, with full automation of VPC, Subnet, NAT Gateway, IRSA, and aws-auth configuration.  
Includes comparative validation against AKS (Azure) and GKE (Google Cloud).

**日本語**  
Terraform を使用して AWS EKS を IaC で構築する POC。  
VPC・Subnet・NAT Gateway・IRSA・aws-auth まで完全自動化。  
AKS (Azure)・GKE (Google) との比較検証も含む。

**中文**  
使用 Terraform 以 IaC 方式部署 AWS EKS 的 POC 项目。  
全自动化配置 VPC、子网、NAT Gateway、IRSA 及 aws-auth。  
同时包含与 AKS（Azure）和 GKE（Google Cloud）的对比验证。

## Tech Stack / 技術スタック / 技术栈

- **IaC**: Terraform 1.x + terraform-aws-modules
- **Cloud / クラウド / 云平台**: AWS (EKS, VPC, IAM) / Azure AKS / GCP GKE
- **Kubernetes**: EKS 1.26 / Managed Node Group (t2.medium)
- **Networking / ネットワーク / 网络**: VPC + NAT Gateway + Public/Private Subnet
- **Auth / 認証 / 认证**: IRSA (IAM Roles for Service Accounts)
- **Ingress**: AWS ALB Controller / NGINX Ingress Controller
- **Helm**: aws-load-balancer-controller

## Architecture / アーキテクチャ / 架构

```
VPC (10.0.0.0/16)
├── Public Subnet (us-east-1a/b)  ← NAT Gateway, ALB
└── Private Subnet (us-east-1a/b) ← EKS Worker Nodes

EKS Cluster
├── Managed Node Group (min:1, max:5, desired:2, t2.medium)
├── IRSA (IAM Roles for Service Accounts)
├── aws-auth ConfigMap (eks-admin role mapping)
└── AWS Load Balancer Controller (Helm)
```

## Responsibilities / 担当内容 / 负责内容

- Terraform module design (vpc / eks / iam / helm)
- Least-privilege IAM role design with IRSA pattern
- Automated aws-auth ConfigMap permission mapping
- ALB Controller Helm chart integration
- Kubernetes Deployment / Ingress manifest creation

## Source Files / 保留コードファイル一覧 / 源码文件

| File | Description |
|---|---|
| `eks.tf` | EKS cluster and managed node group definition |
| `vpc.tf` | VPC, subnets, NAT Gateway definition |
| `iam.tf` | EKS admin IAM roles, groups, policies |
| `k8s/deployment.yaml` | Kubernetes Deployment manifest |
| `k8s/ingress.yaml` | NGINX Ingress manifest |
