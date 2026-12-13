# CloudFront in front of the private audio bucket. Every request must carry `?k=<audio key>`;
# a viewer-request function checks it against the KeyValueStore. `k` is left out of the cache
# key, so all devices share cached objects.

resource "aws_cloudfront_key_value_store" "audio" {
  name    = "mwp-audio-keys"
  comment = "Shared audio key checked by the mwp-audio-auth function"
}

# The shared (legacy) key. Per-family entries (`k-<sha256 hex of the key>` -> `1`) will also live
# in this store; the admin CLI writes them, not Terraform.
#
# Do NOT manage this store's keys with aws_cloudfrontkeyvaluestore_keys_exclusive: it makes the
# listed keys the only keys the store may hold, so the next apply would delete every per-family
# entry the admin CLI wrote. Single aws_cloudfrontkeyvaluestore_key resources, like this one, leave
# other entries alone.
resource "aws_cloudfrontkeyvaluestore_key" "audio_key" {
  key_value_store_arn = aws_cloudfront_key_value_store.audio.arn
  key                 = "audio-key"
  value               = var.audio_key
}

locals {
  # One source for the live function and the candidate; only the store id differs.
  function_source = file("${path.module}/function.js")

  # Dummy values only: committed, not secret, and never to be used anywhere but the test store.
  # test_infra_parity.py fails if any key resource that reads this points at the serving store.
  fixture = jsondecode(file("${path.module}/../../../docs/sync-wire-fixtures/audio-key-id.json"))
}

resource "aws_cloudfront_function" "auth" {
  name    = "mwp-audio-auth"
  runtime = "cloudfront-js-2.0"
  comment = "Allow only requests whose k query parameter is a known audio key"
  publish = true
  # cf.kvs() takes the store id, the last segment of its ARN. Only that call is rewritten, so the
  # id appears once in the deployed code (and in plan diffs), not in comments.
  code = replace(
    local.function_source,
    "cf.kvs('__KVS_ID__')",
    "cf.kvs('${element(split("/", aws_cloudfront_key_value_store.audio.arn), 1)}')",
  )
  key_value_store_associations = [aws_cloudfront_key_value_store.audio.arn]
}

# --- Candidate function and its test store -------------------------------------------------------
# A function may have only one KeyValueStore, so testing function.js without touching real keys
# takes a second store, filled with the dummy fixture. The candidate is the same code, associated
# with that store and attached to no distribution: `make cdn-function-test` runs TestFunction
# events against it, and the distribution never sees it. The serving path still has one store.

resource "aws_cloudfront_key_value_store" "test" {
  name    = "mwp-audio-keys-test"
  comment = "Dummy keys from the committed fixture, for the candidate function only"
}

# The dummy legacy key, which exercises the `audio-key` path.
resource "aws_cloudfrontkeyvaluestore_key" "test_legacy" {
  key_value_store_arn = aws_cloudfront_key_value_store.test.arn
  key                 = "audio-key"
  value               = local.fixture.legacyKey
}

# The hashed name of the dummy family key, which exercises the `k-<sha256>` path.
resource "aws_cloudfrontkeyvaluestore_key" "test_family" {
  key_value_store_arn = aws_cloudfront_key_value_store.test.arn
  key                 = local.fixture.kvsName
  value               = "1"

  # Writes to one store are serialized by its ETag; creating both keys at once can lose a race.
  depends_on = [aws_cloudfrontkeyvaluestore_key.test_legacy]
}

resource "aws_cloudfront_function" "candidate" {
  name    = "mwp-audio-auth-candidate"
  runtime = "cloudfront-js-2.0"
  comment = "function.js against the test store; not attached to any distribution"
  publish = true
  code = replace(
    local.function_source,
    "cf.kvs('__KVS_ID__')",
    "cf.kvs('${element(split("/", aws_cloudfront_key_value_store.test.arn), 1)}')",
  )
  key_value_store_associations = [aws_cloudfront_key_value_store.test.arn]

  # The test events need both keys present before the function runs.
  depends_on = [
    aws_cloudfrontkeyvaluestore_key.test_legacy,
    aws_cloudfrontkeyvaluestore_key.test_family,
  ]
}

resource "aws_cloudfront_origin_access_control" "audio" {
  name                              = "mwp-audio"
  description                       = "CloudFront access to the mwp audio bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# Audio and artwork: long-lived, no query string (so not `k`), headers or cookies in the key.
resource "aws_cloudfront_cache_policy" "audio" {
  name        = "mwp-audio"
  min_ttl     = 0
  default_ttl = 86400
  max_ttl     = 31536000

  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
  }
}

# catalog.json changes when content is synced; cap staleness at 60 s.
resource "aws_cloudfront_cache_policy" "catalog" {
  name        = "mwp-catalog"
  min_ttl     = 0
  default_ttl = 60
  max_ttl     = 60

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_gzip   = true
    enable_accept_encoding_brotli = true

    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
  }
}

# The Origin header is not forwarded (it is not in the cache key), so S3 never sees it; this
# policy adds the CORS headers Cast receivers need to GET/HEAD responses. OPTIONS preflights are
# answered by the viewer-request function (function.js), not by this policy.
# Allow-Origin is `*` without credentials: access is gated by the `k` query key, not cookies.
resource "aws_cloudfront_response_headers_policy" "cast_cors" {
  name    = "mwp-cast-cors"
  comment = "CORS for Google Cast receivers (Range requests on audio and catalog)"

  cors_config {
    access_control_allow_credentials = false
    access_control_max_age_sec       = 86400
    origin_override                  = true

    access_control_allow_headers {
      items = ["Range"]
    }
    access_control_allow_methods {
      items = ["GET", "HEAD", "OPTIONS"]
    }
    access_control_allow_origins {
      items = ["*"]
    }
    access_control_expose_headers {
      items = ["Content-Range", "Content-Length", "Accept-Ranges"]
    }
  }
}

locals {
  origin_id = "mwp-audio-s3"
}

resource "aws_cloudfront_distribution" "audio" {
  enabled         = true
  is_ipv6_enabled = true
  http_version    = "http2and3"
  price_class     = "PriceClass_100"
  comment         = "mwp audio"

  origin {
    origin_id                = local.origin_id
    domain_name              = var.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.audio.id
  }

  default_cache_behavior {
    target_origin_id           = local.origin_id
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = false
    cache_policy_id            = aws_cloudfront_cache_policy.audio.id
    response_headers_policy_id = aws_cloudfront_response_headers_policy.cast_cors.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.auth.arn
    }
  }

  ordered_cache_behavior {
    path_pattern               = "catalog.json"
    target_origin_id           = local.origin_id
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = aws_cloudfront_cache_policy.catalog.id
    response_headers_policy_id = aws_cloudfront_response_headers_policy.cast_cors.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.auth.arn
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

data "aws_iam_policy_document" "bucket" {
  statement {
    sid       = "CloudFrontRead"
    actions   = ["s3:GetObject"]
    resources = ["${var.bucket_arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.audio.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "audio" {
  bucket = var.bucket_name
  policy = data.aws_iam_policy_document.bucket.json
}
