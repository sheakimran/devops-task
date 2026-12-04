# Kubernetes demo runbook

Commands I ran for the zero-downtime and rollback demo. The cluster is kind, so
nothing here needs cloud credentials.

## 1. Cluster and image

    kind create cluster --name devops-task
    docker build -t devops-task/app:1.0.0 ./app
    kind load docker-image devops-task/app:1.0.0 --name devops-task

## 2. Manifests

    kubectl apply -f k8s/configmap.yaml
    kubectl apply -f k8s/deployment.yaml
    kubectl apply -f k8s/service.yaml
    kubectl apply -f k8s/hpa.yaml
    kubectl apply -f k8s/ingress.yaml      # optional, needs ingress-nginx
    kubectl rollout status deployment/app --timeout=120s
    kubectl get pods -o wide

Without an ingress controller, port-forward instead:

    kubectl port-forward service/app 8080:80

## 3. Zero-downtime update

Two shells. One keeps hammering the service, the other does the rollout:

    # shell 1
    while true; do curl -s -o /dev/null -w "%{http_code} " localhost:8080/health; sleep 0.2; done

    # shell 2
    docker build -t devops-task/app:1.1.0 ./app
    kind load docker-image devops-task/app:1.1.0 --name devops-task
    kubectl set image deployment/app app=devops-task/app:1.1.0
    kubectl rollout status deployment/app

Expected: only 200s in shell 1, and `kubectl get pods` shows new pods
starting while the old ones are still Ready.

## 4. Rollback

    kubectl rollout undo deployment/app
    kubectl rollout status deployment/app
    curl -s localhost:8080/ | jq .version     # back to 1.0.0

    kubectl rollout history deployment/app
