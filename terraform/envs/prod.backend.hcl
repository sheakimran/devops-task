bucket         = "REPLACE-WITH-YOUR-STATE-BUCKET"
key            = "devops-task/prod/app.tfstate"
region         = "us-east-1"
dynamodb_table = "devops-task-tfstate-lock"
encrypt        = true
