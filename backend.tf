# Remote state backend — S3 bucket stores Terraform state so the team
# can run plan/apply from any machine without local state conflicts.
# State locking is handled by the S3 backend's built-in lock mechanism.
terraform {
  backend "s3" {
    bucket = "tf-eks-s3-backend"
    key    = "eks-cluster/terraform.tfstate"
    region = "us-east-1"
  }
}
