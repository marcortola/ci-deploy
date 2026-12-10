# The backend and state encryption every root carries: S3 state with native locking, encrypted on
# the client with a KMS key. Example values; tofu-check never reaches AWS.
terraform {
  required_version = ">= 1.10.0"

  backend "s3" {
    bucket       = "example-tfstate-123456789012"
    key          = "formatting.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "alias/example-tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id = "alias/example-tfstate"
      region     = "eu-central-1"
      key_spec   = "AES_256"
    }

    method "aes_gcm" "state" {
      keys = key_provider.aws_kms.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}
