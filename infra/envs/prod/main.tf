# Production stack: audio bucket + CDN, and the sync API.

# One key shared by every device (returned by /pair/redeem) and checked by CloudFront.
resource "random_password" "audio_key" {
  length  = 32
  special = false
}

resource "aws_ssm_parameter" "audio_key" {
  name        = "/mwp/audio-key"
  description = "Shared audio key: CloudFront ?k= value, returned to devices on pairing"
  type        = "SecureString"
  value       = random_password.audio_key.result
}

module "audio_bucket" {
  source = "../../modules/audio-bucket"
}

module "audio_cdn" {
  source = "../../modules/audio-cdn"

  bucket_name                 = module.audio_bucket.bucket_name
  bucket_arn                  = module.audio_bucket.bucket_arn
  bucket_regional_domain_name = module.audio_bucket.bucket_regional_domain_name
  audio_key                   = random_password.audio_key.result
}

module "sync_api" {
  source = "../../modules/sync-api"

  package_dir          = "${path.root}/../../../backend/dist/lambda"
  audio_key_param_name = aws_ssm_parameter.audio_key.name
  audio_key_param_arn  = aws_ssm_parameter.audio_key.arn
  cdn_base             = "https://${module.audio_cdn.domain_name}"
}
