# AWS EKS + Terraform マルチクラウド構成 — 技術詳細設計ドキュメント

## 1. プロジェクト背景と技術選定

### 1.1 背景

複数のWebサービスを EC2 + 手動デプロイで運用していた環境を
Kubernetes ベースのコンテナプラットフォームに移行する要件が発生した。
インフラの再現性・変更追跡・コスト最適化を実現するため、
IaC (Infrastructure as Code) として Terraform を採用し、
AWS EKS をターゲットクラスターとして構築した。

あわせて Azure AKS・GCP GKE も検証環境として構築し、
マルチクラウド運用スキルの習得と各クラウドの差異を実践的に理解することを目的とした。

### 1.2 Terraform 採用理由

| 比較対象 | 選択理由 |
|---|---|
| AWS CloudFormation | HCL が JSON/YAML より読みやすい。プロバイダーが AWS 以外にも対応。|
| Pulumi | HCL の宣言型は変更差分が明確でレビューしやすい。|
| eksctl | EKS 専用ツールであり汎用性が低い。|
| CDK | Python/TypeScript で書けるが、Terraform のエコシステム (modules) が充実。|

---

## 2. ネットワークアーキテクチャ

### 2.1 VPC 設計

```
VPC: 10.0.0.0/16
│
├── Public Subnet (AZ: ap-northeast-1a): 10.0.1.0/24
│    ├── Internet Gateway 接続
│    ├── NAT Gateway (Elastic IP)
│    └── Application Load Balancer (ALB) エンドポイント
│
├── Public Subnet (AZ: ap-northeast-1c): 10.0.2.0/24
│    └── 上記と同様 (Multi-AZ HA)
│
├── Private Subnet (AZ: ap-northeast-1a): 10.0.3.0/24
│    └── EKS Worker Nodes (インターネット直接アクセスなし)
│
└── Private Subnet (AZ: ap-northeast-1c): 10.0.4.0/24
     └── EKS Worker Nodes (Multi-AZ HA)
```

### 2.2 NAT Gateway の役割

Worker Node はプライベートサブネットに配置されているため、
インターネットへの送信トラフィック (ECR イメージプル・AWS API コール・外部API) は
NAT Gateway を経由する。これにより Worker Node はインターネットから直接到達不能となり
セキュリティを向上させる。

```hcl
# vpc.tf の NAT Gateway 設定
resource "aws_eip" "nat" {
    vpc = true
}

resource "aws_nat_gateway" "main" {
    allocation_id = aws_eip.nat.id
    subnet_id     = aws_subnet.public[0].id   # NAT は Public Subnet に配置
    depends_on    = [aws_internet_gateway.main]
}

# Private Subnet のルートテーブル: デフォルトルート → NAT Gateway
resource "aws_route_table" "private" {
    vpc_id = aws_vpc.main.id

    route {
        cidr_block     = "0.0.0.0/0"
        nat_gateway_id = aws_nat_gateway.main.id
    }
}
```

---

## 3. EKS クラスター設計

### 3.1 クラスター構成

```hcl
# eks.tf (概要)
module "eks" {
    source  = "terraform-aws-modules/eks/aws"
    version = "~> 19.0"

    cluster_name    = var.cluster_name
    cluster_version = "1.28"

    vpc_id     = module.vpc.vpc_id
    subnet_ids = module.vpc.private_subnets   # Worker は Private Subnet

    # クラスターエンドポイントはプライベートのみ公開
    cluster_endpoint_private_access = true
    cluster_endpoint_public_access  = true   # 踏み台なしの管理用

    eks_managed_node_groups = {
        general = {
            instance_types = ["t3.medium"]
            min_size       = 1
            max_size       = 5
            desired_size   = 2

            # Node へのアクセスはSSH不可 (SSM Session Manager 経由)
            create_iam_role = true
        }
    }
}
```

### 3.2 マネージドノードグループの利点

EKS マネージドノードグループを採用した理由:

- **自動AMIアップデート**: AWS がノードの OS パッチ適用を管理する
- **ローリングアップデート**: ノードの置き換えが自動的にローリングで行われる
- **スケールアウト**: Cluster Autoscaler と組み合わせてノード数を自動調整
- **aws-auth 自動更新**: マネージドノードグループはノードロールを
  自動的に `aws-auth` ConfigMap に登録する

---

## 4. IRSA (IAM Roles for Service Accounts) 設計

### 4.1 IRSA の必要性

Kubernetes Pod が AWS API を呼び出す場合、認証情報の管理方法は以下の選択肢がある。

| 方法 | リスク |
|---|---|
| Node IAM ロールに権限付与 | そのノードの全 Pod が同じ権限を持つ → 最小権限原則違反 |
| 環境変数に AWS アクセスキーを設定 | キーローテーション管理・漏洩リスク |
| **IRSA** | **Service Account 単位で IAM ロールをバインド → 最小権限** |

### 4.2 IRSA の仕組み

```
Pod が AWS API を呼び出す際の認証フロー:

1. EKS が OIDC プロバイダーを提供 (クラスター固有の Issuer URL)
2. Pod に紐付いた Service Account の JWT トークンをボリュームマウント
3. AWS SDK が JWT を使って STS AssumeRoleWithWebIdentity を呼び出す
4. STS が OIDC プロバイダーでトークンを検証
5. IAM ロールの Conditions で以下を確認:
   - iss: EKS OIDC Issuer URL と一致するか
   - sub: system:serviceaccount:{namespace}:{sa-name} と一致するか
6. 一致した場合のみ一時認証情報を発行
```

### 4.3 Cluster Autoscaler IRSA 設定 (autoscaler_iam.tf)

```hcl
# Cluster Autoscaler 専用の IAM ロール
module "cluster_autoscaler_irsa_role" {
    source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
    version = "~> 5.0"

    role_name = "cluster-autoscaler"

    # Cluster Autoscaler が必要とする最小権限
    cluster_autoscaler_cluster_ids = [module.eks.cluster_name]
    attach_cluster_autoscaler_policy = true

    oidc_providers = {
        main = {
            provider_arn               = module.eks.oidc_provider_arn
            namespace_service_accounts = ["kube-system:cluster-autoscaler"]
        }
    }
}
```

### 4.4 ALB Controller IRSA 設定 (helm_load_balancer.tf)

```hcl
# AWS Load Balancer Controller 専用の IAM ロール
module "load_balancer_controller_irsa_role" {
    source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"

    role_name = "load-balancer-controller"
    attach_load_balancer_controller_policy = true

    oidc_providers = {
        main = {
            provider_arn               = module.eks.oidc_provider_arn
            namespace_service_accounts = ["kube-system:aws-load-balancer-controller"]
        }
    }
}

# Helm で AWS Load Balancer Controller をデプロイ
resource "helm_release" "aws_load_balancer_controller" {
    name       = "aws-load-balancer-controller"
    repository = "https://aws.github.io/eks-charts"
    chart      = "aws-load-balancer-controller"
    namespace  = "kube-system"
    version    = "1.6.1"

    set {
        name  = "clusterName"
        value = var.cluster_name
    }
    set {
        name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
        value = module.load_balancer_controller_irsa_role.iam_role_arn
    }
}
```

---

## 5. Cluster Autoscaler 設定 (autoscaler_manifest.tf)

### 5.1 RBAC 設計

Cluster Autoscaler は Kubernetes API を通じてノードを追加・削除するため、
適切な RBAC 権限が必要である。

```hcl
# autoscaler_manifest.tf — kubectl_manifest を使った RBAC 管理

# ClusterRole: ノード・Pod・ReplicaSet への read/write 権限
resource "kubectl_manifest" "cluster_autoscaler_cluster_role" {
    yaml_body = yamlencode({
        apiVersion = "rbac.authorization.k8s.io/v1"
        kind       = "ClusterRole"
        metadata = {
            name = "cluster-autoscaler"
            labels = {
                "k8s-addon" = "cluster-autoscaler.addons.k8s.io"
            }
        }
        rules = [
            {
                apiGroups = [""]
                resources = ["events", "endpoints"]
                verbs     = ["create", "patch"]
            },
            {
                apiGroups = [""]
                resources = ["pods", "services", "replicationcontrollers",
                             "persistentvolumeclaims", "persistentvolumes"]
                verbs     = ["watch", "list", "get"]
            },
            {
                apiGroups = ["apps"]
                resources = ["replicasets", "statefulsets", "daemonsets",
                             "deployments"]
                verbs     = ["watch", "list", "get"]
            },
            # ... (省略: Deployment スケール変更など)
        ]
    })
}

# ClusterRoleBinding: 上記 ClusterRole を cluster-autoscaler SA にバインド
resource "kubectl_manifest" "cluster_autoscaler_cluster_role_binding" {
    yaml_body = yamlencode({
        apiVersion = "rbac.authorization.k8s.io/v1"
        kind       = "ClusterRoleBinding"
        metadata = { name = "cluster-autoscaler" }
        subjects = [{
            kind      = "ServiceAccount"
            name      = "cluster-autoscaler"
            namespace = "kube-system"
        }]
        roleRef = {
            apiGroup = "rbac.authorization.k8s.io"
            kind     = "ClusterRole"
            name     = "cluster-autoscaler"
        }
    })
}
```

### 5.2 Cluster Autoscaler Deployment 設定

```hcl
resource "kubectl_manifest" "cluster_autoscaler_deployment" {
    yaml_body = yamlencode({
        apiVersion = "apps/v1"
        kind       = "Deployment"
        metadata = {
            name      = "cluster-autoscaler"
            namespace = "kube-system"
        }
        spec = {
            replicas = 1
            selector = { matchLabels = { app = "cluster-autoscaler" } }
            template = {
                metadata = {
                    labels = { app = "cluster-autoscaler" }
                    annotations = {
                        # Prometheus メトリクス収集設定
                        "prometheus.io/scrape" = "true"
                        "prometheus.io/port"   = "8085"
                    }
                }
                spec = {
                    serviceAccountName = "cluster-autoscaler"
                    containers = [{
                        name  = "cluster-autoscaler"
                        image = "registry.k8s.io/autoscaling/cluster-autoscaler:v1.28.0"
                        command = [
                            "./cluster-autoscaler",
                            "--v=4",
                            "--stderrthreshold=info",
                            "--cloud-provider=aws",
                            "--skip-nodes-with-local-storage=false",
                            "--expander=least-waste",
                            "--node-group-auto-discovery=asg:tag=k8s.io/cluster-autoscaler/enabled,k8s.io/cluster-autoscaler/${var.cluster_name}",
                        ]
                        env = [{
                            name  = "AWS_REGION"
                            value = var.aws_region
                        }]
                    }]
                }
            }
        }
    })
}
```

---

## 6. AWS Load Balancer Controller と Ingress 設計

### 6.1 ALB Controller の役割

ALB Controller は Kubernetes の Ingress リソースを監視し、
対応する AWS ALB を自動的に作成・設定する。

```
Kubernetes Ingress リソース (ingress.yaml)
    │
    ▼ ALB Controller (Helm)
AWS ALB (Application Load Balancer)
    ├── Target Group: Pod IP ダイレクト転送 (IP ターゲットモード)
    ├── Listener: HTTP:80 → HTTPS:443 リダイレクト
    └── Listener: HTTPS:443 → Target Group 転送
```

### 6.2 Ingress アノテーション設計

```yaml
# ingress.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
    name: app-ingress
    namespace: default
    annotations:
        kubernetes.io/ingress.class:                    "alb"
        alb.ingress.kubernetes.io/scheme:               "internet-facing"
        alb.ingress.kubernetes.io/target-type:          "ip"      # Pod IPへの直接転送
        alb.ingress.kubernetes.io/certificate-arn:      "${ACM_CERT_ARN}"
        alb.ingress.kubernetes.io/ssl-redirect:         "443"
        alb.ingress.kubernetes.io/healthcheck-path:     "/health"
        alb.ingress.kubernetes.io/load-balancer-attrs:  "idle_timeout.timeout_seconds=60"
spec:
    rules:
      - host: app.example.com
        http:
            paths:
              - path: /
                pathType: Prefix
                backend:
                    service:
                        name: app-service
                        port:
                            number: 80
```

---

## 7. Terraform リモートステート設計 (backend.tf)

### 7.1 S3 バックエンドの設定

```hcl
# backend.tf
terraform {
    backend "s3" {
        bucket         = "tf-eks-s3-backend"      # 脱感済み
        key            = "eks/terraform.tfstate"
        region         = "ap-northeast-1"
        encrypt        = true                     # AES-256 暗号化
        dynamodb_table = "terraform-state-lock"   # 排他ロック
    }
}
```

### 7.2 DynamoDB ロックテーブルの役割

Terraform は複数人が同時に `terraform apply` した場合に
状態ファイルが破損するリスクがある。DynamoDB の条件付き書き込みを
排他ロックに使用することで、同時実行を防ぐ。

```
apply 開始 → DynamoDB に LockID でアイテム挿入
    成功: ロック取得 → tfstate を S3 から読み込み → 変更適用 → S3 に書き込み → ロック解放
    失敗: 別プロセスがロック中 → エラーメッセージ表示 → 待機
```

### 7.3 Terraform Workspace による環境分離

```bash
# 環境別の tfstate を分離する Workspace 構成
terraform workspace new production
terraform workspace new staging
terraform workspace select production

# workspace 名を変数に反映
variable "env" {
    default = "production"
}
# workspace 対応の resource 命名
resource "aws_eks_cluster" "main" {
    name = "${terraform.workspace}-${var.cluster_name}"
}
```

---

## 8. Terraform Provider 設計 (provider.tf)

### 8.1 マルチプロバイダー構成

```hcl
# provider.tf
terraform {
    required_providers {
        aws        = { source = "hashicorp/aws",        version = "~> 5.0" }
        kubernetes = { source = "hashicorp/kubernetes",  version = "~> 2.0" }
        helm       = { source = "hashicorp/helm",        version = "~> 2.0" }
        kubectl    = { source = "gavinbunney/kubectl",   version = "~> 1.14" }
    }
}

provider "aws" {
    region = var.aws_region
}

# EKS クラスター作成後に K8s/Helm プロバイダーを初期化
# exec プラグインで aws eks get-token を呼び出して認証トークンを取得
data "aws_eks_cluster_auth" "main" {
    name = module.eks.cluster_name
}

provider "kubernetes" {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    token                  = data.aws_eks_cluster_auth.main.token
}

provider "helm" {
    kubernetes {
        host                   = module.eks.cluster_endpoint
        cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
        token                  = data.aws_eks_cluster_auth.main.token
    }
}
```

### 8.2 プロバイダー初期化順序の制御

EKS クラスターが存在しないと K8s/Helm プロバイダーが認証できないため、
`depends_on` による依存関係の明示が重要である。

```hcl
resource "helm_release" "aws_load_balancer_controller" {
    depends_on = [module.eks]   # EKS が完全に起動してからHelmデプロイ
    # ...
}
```

---

## 9. Azure AKS との比較実装 (aks_main.tf)

### 9.1 AKS の Terraform 設定

```hcl
# aks_main.tf
resource "azurerm_kubernetes_cluster" "main" {
    name                = var.cluster_name
    location            = azurerm_resource_group.main.location
    resource_group_name = azurerm_resource_group.main.name
    dns_prefix          = var.cluster_name

    default_node_pool {
        name       = "default"
        node_count = 2
        vm_size    = "Standard_D2_v2"
    }

    identity {
        type = "SystemAssigned"   # AKS マネージド ID
    }

    network_profile {
        network_plugin = "azure"   # Azure CNI (EKSのVPC CNIに相当)
        load_balancer_sku = "standard"
    }
}
```

### 9.2 EKS vs AKS vs GKE 比較

| 比較項目 | AWS EKS | Azure AKS | GCP GKE |
|---|---|---|---|
| コントロールプレーン費用 | $0.10/hr | 無料 (Standard) | $0.10/hr |
| IRSA相当機能 | IRSA | AAD Pod Identity / Workload Identity | Workload Identity |
| マネージドノード | Managed Node Group | Node Pool | Node Pool |
| Ingress 統合 | ALB Controller | AGIC (App GW Ingress) | GKE Ingress |
| アドオン管理 | Helm/Terraform | Helm/Terraform | GKE Autopilot |
| 習得コスト | 高 (IAM複雑) | 中 | 低 (Autopilot) |

実際の運用経験として、EKS はIAM・VPC の知識が必要であり習得コストが高いが、
既存AWSインフラとのシームレスな統合という観点では最も優れていた。
AKSはコントロールプレーンが無料で小規模スタートに向いている。

---

## 10. 変数設計 (variables.tf)

### 10.1 変数の分類と管理方針

```hcl
# variables.tf の主要変数

# ネットワーク設定
variable "vpc_cidr" {
    description = "VPC の CIDR ブロック"
    type        = string
    default     = "10.0.0.0/16"
}

variable "private_subnet_cidrs" {
    description = "プライベートサブネット CIDR のリスト"
    type        = list(string)
    default     = ["10.0.3.0/24", "10.0.4.0/24"]
}

# クラスター設定
variable "cluster_name" {
    description = "EKS クラスター名"
    type        = string
    # default なし: 必須変数 (環境ごとに異なる)
}

# ノードグループ設定
variable "node_instance_type" {
    description = "Worker Node のインスタンスタイプ"
    type        = string
    default     = "t3.medium"
}

variable "node_min_size"     { type = number; default = 1 }
variable "node_max_size"     { type = number; default = 5 }
variable "node_desired_size" { type = number; default = 2 }
```

### 10.2 tfvars ファイルによる環境別設定

```hcl
# terraform.tfvars (production)
cluster_name       = "prod-eks"
node_instance_type = "t3.large"
node_min_size      = 2
node_max_size      = 10
node_desired_size  = 3

# terraform.tfvars (staging)
cluster_name       = "staging-eks"
node_instance_type = "t3.medium"
node_min_size      = 1
node_max_size      = 3
node_desired_size  = 1
```

---

## 11. Kubernetes マニフェスト設計

### 11.1 Deployment 設計方針

```yaml
# deployment.yaml の主要設定
spec:
    replicas: 2
    strategy:
        type: RollingUpdate
        rollingUpdate:
            maxSurge:       1    # 追加できる Pod 数
            maxUnavailable: 0    # 同時に削除される Pod 数 (ゼロダウンタイム)
    template:
        spec:
            containers:
              - name: app
                image: "xxx.dkr.ecr.ap-northeast-1.amazonaws.com/app:latest"
                resources:
                    requests:
                        memory: "128Mi"
                        cpu:    "100m"
                    limits:
                        memory: "256Mi"
                        cpu:    "500m"
                readinessProbe:
                    httpGet:
                        path: /health
                        port: 8080
                    initialDelaySeconds: 10
                    periodSeconds:       5
                livenessProbe:
                    httpGet:
                        path: /health
                        port: 8080
                    initialDelaySeconds: 30
                    periodSeconds:       10
```

### 11.2 Resource Requests/Limits の重要性

`resources.requests` はスケジューリングに使用される。
Cluster Autoscaler はノードの残余リクエストを確認し、
新しい Pod がスケジュールできない場合にノードを追加する。

`limits` はノード上での実際のリソース制限であり、
Pod が limits を超えると OOMKiller (メモリ) または CPU スロットリング (CPU) が発生する。

---
