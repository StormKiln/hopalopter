# Private origin bucket for audio, artwork and catalog.json. Only CloudFront (via OAC, granted by
# the audio-cdn module's bucket policy) can read it.

resource "random_id" "suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "audio" {
  bucket = "mwp-audio-${random_id.suffix.hex}"
}

resource "aws_s3_bucket_ownership_controls" "audio" {
  bucket = aws_s3_bucket.audio.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "audio" {
  bucket = aws_s3_bucket.audio.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audio" {
  bucket = aws_s3_bucket.audio.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Kept for direct S3 access only. Through CloudFront the Origin header is not forwarded, so these
# rules never fire there; the audio-cdn module's mwp-cast-cors response headers policy adds
# the CORS headers Cast receivers need (its function answers OPTIONS preflights).
resource "aws_s3_bucket_cors_configuration" "audio" {
  bucket = aws_s3_bucket.audio.id

  cors_rule {
    allowed_methods = ["GET", "HEAD"]
    allowed_origins = ["*"]
    allowed_headers = ["Range"]
    expose_headers  = ["Accept-Ranges", "Content-Length", "Content-Range", "ETag"]
    max_age_seconds = 3600
  }
}
