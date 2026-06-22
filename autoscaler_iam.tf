# IAM Role for Cluster Autoscaler via IRSA (IAM Roles for Service Accounts)
#
# IRSA avoids embedding AWS credentials in pods. The EKS OIDC provider
# issues a JWT that AWS STS trusts, so the pod's service account
# automatically receives scoped IAM permissions.
module "cluster_autoscaler_irsa_role" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "5.3.1"

  role_name                        = "cluster-autoscaler"
  attach_cluster_autoscaler_policy = true
  cluster_autoscaler_cluster_ids   = [module.eks.cluster_id]

  oidc_providers = {
    ex = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:cluster-autoscaler"]
    }
  }
}
