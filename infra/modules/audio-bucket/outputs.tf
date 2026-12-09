output "bucket_name" {
  value = aws_s3_bucket.audio.id
}

output "bucket_arn" {
  value = aws_s3_bucket.audio.arn
}

output "bucket_regional_domain_name" {
  value = aws_s3_bucket.audio.bucket_regional_domain_name
}
