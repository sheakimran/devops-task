# Screenshots

The README embeds two files from this folder:

- application.png - Application overview: request rate, 5xx ratio, latency, errors from Loki
- host.png - Host overview: CPU, memory, disk, network, load (Node Exporter)

Both were taken from the running stack with `docker compose --profile monitoring up -d`
and a few minutes of traffic:

    for i in $(seq 1 300); do curl -s -o /dev/null localhost:8080/; done
    for i in $(seq 1 40); do curl -s -o /dev/null localhost:8080/boom; done
    for i in $(seq 1 25); do curl -s -o /dev/null localhost:8080/missing-$i; done

The `/boom` calls are what make the error ratio panel and the Loki panel show
something real. Containers (cAdvisor) has no screenshot because the dashboard is empty
under Docker Engine 29's containerd image store; see the note in the README.
