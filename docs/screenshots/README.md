# Screenshots

The README embeds three files from this folder:

- application.png - Application overview dashboard with a Loki panel
- host.png - Host overview dashboard (Node Exporter)
- containers.png - Containers dashboard (cAdvisor)

Take them from Grafana (Share -> Snapshot is not enough, use the browser
screenshot) after `docker compose --profile monitoring up -d` and a few
minutes of traffic:

    for i in $(seq 1 200); do curl -s -o /dev/null localhost:8080/; done
    for i in $(seq 1 20); do curl -s -o /dev/null localhost:8080/nope; done

The two loops give the error rate and latency panels something to draw.
