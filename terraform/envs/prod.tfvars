environment        = "prod"
instance_type      = "t3.small"
allowed_cidr       = "198.51.100.0/24" # placeholder: front end subnet of an ALB
ssh_cidr           = null
log_retention_days = 30
root_volume_size   = 20
app_version        = "1.0.0"
image              = "ghcr.io/sheakimran/devops-task:1.0.0"
