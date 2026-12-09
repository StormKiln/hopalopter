output "api_url" {
  value = module.sync_api.api_url
}

output "cdn_domain" {
  value = module.audio_cdn.domain_name
}

output "distribution_id" {
  value = module.audio_cdn.distribution_id
}

output "bucket_name" {
  value = module.audio_bucket.bucket_name
}

output "table_name" {
  value = module.sync_api.table_name
}
