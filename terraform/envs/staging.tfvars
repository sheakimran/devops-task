environment        = "staging"
instance_type      = "t3.micro"
allowed_cidr       = "0.0.0.0/0" # demo only: narrow this to your address
log_retention_days = 7
app_version        = "1.0.0"
image              = "ghcr.io/sheakimran/devops-task:1.0.0"
