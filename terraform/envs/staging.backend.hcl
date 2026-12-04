bucket         = "REPLACE-WITH-YOUR-STATE-BUCKET"
key            = "devops-task/staging/app.tfstate"
region         = "us-east-1"
dynamodb_table = "devops-task-tfstate-lock"
encrypt        = true
