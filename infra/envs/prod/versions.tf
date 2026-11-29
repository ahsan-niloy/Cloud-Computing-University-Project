terraform {
  # 1.10+ is required for native S3 state locking (use_lockfile)
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }

    # Zips the Phase 7 audit Lambda package (build/audit_report) for deployment
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}
