# Kubernetes rollout and rollback demo

Everything below is a transcript from my machine: Ubuntu 24.04 on WSL2,
minikube v1.34.0 with Kubernetes 1.34. kind or k3d behave the same way, only the
image load command changes (`kind load docker-image`). No cloud account needed.

## 1. Cluster and images

    minikube start
    docker build --build-arg APP_VERSION=1.0.0 -t ghcr.io/sheakimran/devops-task:1.0.0 ./app
    docker build --build-arg APP_VERSION=1.1.0 -t ghcr.io/sheakimran/devops-task:1.1.0 ./app
    minikube image load ghcr.io/sheakimran/devops-task:1.0.0
    minikube image load ghcr.io/sheakimran/devops-task:1.1.0

The tags match what the release workflow pushes, so the manifests apply without
editing. `imagePullPolicy: IfNotPresent` means the loaded image wins over a pull.

## 2. Manifests

    kubectl apply -f k8s/configmap.yaml -f k8s/deployment.yaml -f k8s/service.yaml -f k8s/hpa.yaml
    kubectl rollout status deployment/app --timeout=120s

    configmap/app-config created
    deployment.apps/app created
    service/app created
    horizontalpodautoscaler.autoscaling/app created
    Waiting for deployment "app" rollout to finish: 0 of 2 updated replicas are available...
    Waiting for deployment "app" rollout to finish: 1 of 2 updated replicas are available...
    deployment "app" successfully rolled out

    $ kubectl get pods -l app=app
    NAME                   READY   STATUS    RESTARTS   AGE   IP            NODE
    app-84dfdf5498-fdgff   1/1     Running   0          15s   10.244.0.35   minikube
    app-84dfdf5498-ffqz4   1/1     Running   0          15s   10.244.0.34   minikube

Without an ingress controller, reach the service through a port forward:

    kubectl port-forward service/app 8081:80

## 3. Rolling update

    $ kubectl port-forward service/app 8081:80 &
    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.0.0","env":"k8s-local"}

    $ kubectl set image deployment/app app=ghcr.io/sheakimran/devops-task:1.1.0
    deployment.apps/app image updated

    $ kubectl rollout status deployment/app --timeout=120s
    Waiting for deployment "app" rollout to finish: 1 out of 2 new replicas have been updated...
    Waiting for deployment "app" rollout to finish: 1 old replicas are pending termination...
    deployment "app" successfully rolled out

    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.1.0","env":"k8s-local"}

The version comes from the image, not from an env var in the manifest, so the
health endpoint cannot lie about what is running. `maxSurge: 1` and
`maxUnavailable: 0` mean a third pod appears during the update; the old one is
only terminated after the new one passes its readiness probe.

## 4. Rollback

    $ kubectl rollout undo deployment/app
    deployment.apps/app rolled back

    $ kubectl rollout status deployment/app --timeout=120s
    Waiting for deployment "app" rollout to finish: 1 out of 2 new replicas have been updated...
    Waiting for deployment "app" rollout to finish: 1 old replicas are pending termination...
    deployment "app" successfully rolled out

    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.0.0","env":"k8s-local"}

    $ kubectl rollout history deployment/app
    deployment.apps/app
    REVISION  CHANGE-CAUSE
    2         <none>
    3         <none>

`CHANGE-CAUSE` is empty because the rollouts were not annotated. On a real
deployment I would use `kubectl annotate deployment/app kubernetes.io/change-cause="1.1.0"`
or let the release workflow write it.

## 5. HPA on minikube

    $ kubectl get hpa
    NAME   REFERENCE        TARGETS           MINPODS   MAXPODS   REPLICAS   AGE
    app    Deployment/app   cpu: <unknown>/70%   2         6         2          93s

`<unknown>` because minikube does not ship metrics-server. To see it work:

    minikube addons enable metrics-server
    kubectl run -it --rm load --image=busybox --restart=Never -- \
      sh -c 'while true; do wget -q -O- http://app.default.svc/ >/dev/null; done'
    kubectl get hpa -w

## 6. Cleanup

    kubectl delete -f k8s/service.yaml -f k8s/deployment.yaml -f k8s/configmap.yaml -f k8s/hpa.yaml
    minikube stop
