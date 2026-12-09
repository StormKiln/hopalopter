variable "package_dir" {
  type        = string
  description = "Directory built by `make backend-package` (backend/dist/lambda)."
}

variable "audio_key_param_name" {
  type        = string
  description = "SSM SecureString parameter holding the audio key (passed to the Lambda)."
}

variable "audio_key_param_arn" {
  type        = string
  description = "ARN of the audio key parameter; the Lambda may read only this one."
}

variable "cdn_base" {
  type        = string
  description = "https:// origin of the audio CDN; returned to devices as cdnBase on pairing."
}

variable "log_retention_days" {
  type        = number
  default     = 30
  description = "CloudWatch retention for the Lambda and API access logs."
}
