variable "bucket_name" {
  type        = string
  description = "Name of the private audio bucket (from audio-bucket)."
}

variable "bucket_arn" {
  type        = string
  description = "ARN of the private audio bucket."
}

variable "bucket_regional_domain_name" {
  type        = string
  description = "Regional domain name of the audio bucket, used as the CloudFront origin."
}

variable "audio_key" {
  type        = string
  sensitive   = true
  description = "Shared audio key; requests must pass it as the `k` query parameter."
}
