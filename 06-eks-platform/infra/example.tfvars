# Copy to terraform.tfvars (gitignored) and fill in.
state_bucket_name = "bernard-tfstate-40b007"

# Lock the public API endpoint to your own IP (curl -s https://checkip.amazonaws.com)
api_allowed_cidrs = ["203.0.113.10/32"]
