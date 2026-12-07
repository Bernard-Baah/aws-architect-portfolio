# Copy to terraform.tfvars (gitignored) and fill in.
state_bucket_name = "bernard-tfstate-40b007"

# Who can reach the public Kubernetes API (IAM auth and an access entry are
# still required). Lock it to your IP as "x.x.x.x/32" if your network has a
# stable IPv4 address. Networks that reach IPv4 sites through NAT64 (an IPv6
# address like 2607:... in kubectl errors) leave from a changing IPv4 pool,
# so a /32 times out there; use 0.0.0.0/0 instead.
api_allowed_cidrs = ["0.0.0.0/0"]
