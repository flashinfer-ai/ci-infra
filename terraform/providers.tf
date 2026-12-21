provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

# Secondary regions for capacity-block runners, used when the home region has no
# active Capacity Block. Terraform cannot for_each provider configurations, so
# each region in var.cb_secondary_regions needs an alias declared here; the
# matching substrate lives in cb-secondary-regions.tf.
provider "aws" {
  alias  = "use1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

provider "aws" {
  alias  = "usw1"
  region = "us-west-1"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

provider "aws" {
  alias  = "eun1"
  region = "eu-north-1"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

provider "aws" {
  alias  = "apne1"
  region = "ap-northeast-1"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

provider "aws" {
  alias  = "euw2"
  region = "eu-west-2"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}

# On-demand RTX PRO 6000 (g7e) runners, see g7e-runners.tf. us-west-2 has gone
# days without g7e capacity; us-east-2 has had plenty.
provider "aws" {
  alias  = "use2"
  region = "us-east-2"

  default_tags {
    tags = {
      Project   = "FlashInfer-CI"
      ManagedBy = "Terraform"
    }
  }
}
