# Fase 8 · Integración real de RabbitMQ y el worker

Prueba ejecutada el 25 de noviembre de 2026 sobre el clúster k3d existente
`parcial3-dev`, con K3s `v1.32.13+k3s1` y un solo nodo. La rama local
`parcial3/migracion-k3s` partía de `b55302d` con las correcciones de la primera
integración. Galera, MongoDB, Redis, API y web ya estaban listos. El host
tenía 5,7 GiB de RAM disponibles y 26 GB de disco libres.

## Despliegue y comprobaciones

Se instaló el [Cluster Operator v2.19.0](https://github.com/rabbitmq/cluster-operator/releases/tag/v2.19.0)
y se esperó el establecimiento del CRD. Del overlay `clusters/dev` se
aplicaron por etapas los objetos `RabbitmqCluster/rabbitmq`,
`Job/rabbitmq-init`, `Deployment/worker` y `Deployment/api`. Se conservaron
las NetworkPolicies existentes y se omitió la exportación de telemetría en
la API y el worker durante la prueba. Las imágenes locales de ambos usaron la
etiqueta `:fase8`. El Job usó la identidad administrativa del operador
para habilitar el usuario de aplicación, con contraseña aleatoria en un
Secret del clúster. RabbitMQ 4.2.4 quedó en una réplica, con límite de 768 MiB
y un PVC `local-path` de 2 GiB. El worker quedó en una réplica, con límite de
256 MiB.

```bash
export PATH="$HOME/.local/bin:$PATH"
state="$HOME/.local/state/parcial3-dev"
export KUBECONFIG="$state/kubeconfig"
kubectl config current-context
kubectl get nodes,pods,pvc -A
free -h
df -h /var/lib/docker

curl -fsSL https://github.com/rabbitmq/cluster-operator/releases/download/v2.19.0/cluster-operator.yml \
  -o "$state/rabbitmq-operator-v2.19.0.yaml"
kubectl apply -f "$state/rabbitmq-operator-v2.19.0.yaml"
kubectl wait --for=condition=Established crd/rabbitmqclusters.rabbitmq.com
kubectl -n rabbitmq-system rollout status deployment/rabbitmq-cluster-operator
kubectl kustomize clusters/dev > "$state/queue-dev-rendered.yaml"
docker build --target worker -t parcial3-catalog-worker:fase8 application
k3d image import -c parcial3-dev parcial3-catalog-worker:fase8

kubectl apply --dry-run=server -f "$state/broker.yaml"
kubectl apply -f "$state/broker.yaml"
kubectl -n parcial3-dev wait --for=condition=AllReplicasReady rabbitmqcluster/rabbitmq
kubectl apply -f "$state/broker-init.yaml"
kubectl -n parcial3-dev wait --for=condition=Complete job/rabbitmq-init
kubectl apply -f "$state/broker-worker.yaml"
kubectl -n parcial3-dev rollout status deployment/worker
kubectl apply -f "$state/broker-api.yaml"
kubectl -n parcial3-dev rollout status deployment/api
kubectl -n parcial3-dev exec rabbitmq-server-0 -c rabbitmq -- rabbitmq-diagnostics -q check_running
kubectl -n parcial3-dev exec rabbitmq-server-0 -c rabbitmq -- \
  rabbitmqctl --formatter table list_queues name type durable consumers arguments
```

Los cuatro YAML `broker*.yaml` son los objetos seleccionados del render del
overlay con los ajustes descritos arriba. Antes de aplicar el Job se creó
`Secret/catalog-broker-identity` en `parcial3-dev`.

El broker reportó que estaba operativo. Su API de administración confirmó 13 colas
quorum durables, un consumidor de `reviews.created` y uno de `catalog.events`,
los tres bindings de `parcial3.events`, consumidor activo único para catálogo
y TTL de 5, 30 y 120 segundos para cada familia de reintentos.

## Evidencia de integración

Las solicitudes HTTP pasaron por `svc/web`. Los puertos de la web y de
administración se asignaron temporalmente con
`kubectl -n parcial3-dev port-forward --address 127.0.0.1 svc/web :8080`
y `kubectl -n parcial3-dev port-forward --address 127.0.0.1 svc/rabbitmq :15672`.
Las credenciales se leyeron en memoria y se excluyeron de la salida.

Los contadores `publish` y `ack` se consultaron en
`GET /api/queues/%2F/<cola>`, y los bindings en
`GET /api/exchanges/%2F/parcial3.events/bindings/source`. Para comprobar
persistencia, `mongosh` ejecutó `countDocuments` sobre
`catalog.product_reviews` usando el identificador y, por separado, el
marcador de prueba del comentario. Redis se consultó con el mismo usuario ACL
que la API.

```bash
kubectl -n parcial3-dev exec redis-0 -- sh -ec \
  'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli --user catalog --raw EXISTS store:products:cheapest'
```

| Flujo | Comandos o consultas | Resultado observado |
| --- | --- | --- |
| Reseña y seguimiento | Dos `POST /api/products/ST-003/reviews` con el mismo `Idempotency-Key` y cuerpo. `GET` al `Location`. | Dos HTTP 202 con el mismo ID y el mismo `Location`. La cola registró dos publicaciones y dos `ack`. El seguimiento devolvió HTTP 200 `processed`. MongoDB contó un documento por ID y un documento por marcador. |
| Invalidación | `POST /api/cache/clear` y `EXISTS store:products:cheapest` en Redis. | HTTP 202 y la clave pasó de presente a ausente. |
| Reconstrucción | `GET /api/products/cheapest`, consulta a Redis y repetición del GET. | HTTP 503 `warming` con `Retry-After: 1`. Redis volvió a tener la clave y el GET devolvió HTTP 200 con 10 productos. La cola de catálogo registró al menos dos `ack` durante invalidación y reconstrucción. |
| Reintento recuperado | Temporalmente `kubectl -n parcial3-dev set env deployment/worker MONGO_HOSTS=127.0.0.1:1`. Envío de una reseña sintética y consulta de la cola `reviews.created.retry.1`. | HTTP 202 al publicar y HTTP 404 `not_found` mientras fallaba la escritura. La cola de reintento registró la publicación. Tras restaurar el worker, el seguimiento devolvió HTTP 200 `processed` y MongoDB contó un único documento. |
| Mensaje inválido | Publicación confirmada de un JSON sintético sin sobre válido al exchange `parcial3.events` con routing key `reviews.created`. Consulta de `reviews.dlq` con `ack_requeue_true`. | RabbitMQ devolvió el mismo identificador de prueba y `x-death` con razón `rejected` desde `reviews.created`. |
| Reintentos agotados | Se mantuvo el fallo temporal del worker para una segunda reseña sintética. Se consultaron los contadores de los tres escalones, la DLQ, el seguimiento y MongoDB. | Las tres colas de reintento registraron una publicación adicional. La DLQ devolvió `retry-attempt=3`, expiración en `reviews.created.retry.3` y rechazo desde `reviews.created`. Seguimiento HTTP 404 `not_found` y cero documentos por ID o marcador. |

Para repetir la comprobación HTTP de idempotencia, asigna a `web` la URL
de loopback impresa por el port-forward y reutiliza el mismo marcador en ambos POST.

```bash
marker="fase8-review-$(openssl rand -hex 16)"
body=$(printf '{"reviewer":"Integracion fase 8","rating":4,"comment":"%s"}' "$marker")
for attempt in 1 2; do
  curl -si -H 'Content-Type: application/json' -H "Idempotency-Key: $marker" \
    --data "$body" "$web/api/products/ST-003/reviews"
done
curl -si "$web$location"
```

`location` es la ruta devuelta en el encabezado `Location`.

La reseña duplicada usó el ID
`144bb5f8868b1e29f27ddca6a7fb3aec5cedc555f0bea3ab4305b4bc8e3a8807`.
La reseña recuperada usó el ID
`a94b9e26eae6eb0206267fd7994e2ace4c915d1ffe8ee2881adfe2da8be06951`.
El mensaje inválido conservado en la DLQ fue
`fase8-dlq-7e9336bf5c01483aa03d206443ab0089`.

La reseña que agotó los reintentos usó el ID
`9937e9c361b231532e45b71c121b5dd15dd6d3a4063c09cc18158a919764229d`.
Los contadores de publicación de los tres escalones se observaron a los
5,5, 10,4 y 45,3 segundos del HTTP 202. Una consulta intermedia de
`rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers`
mostró un mensaje listo en `reviews.created.retry.3` antes de su expiración.
Una aserción inicial esperaba que `x-death` acumulara los tres TTL. El worker
republica el evento con un nuevo encabezado `retry-attempt` en cada escalón,
por lo que el mensaje final conserva la última expiración y el rechazo.
La evidencia de los escalones anteriores son los contadores registrados
durante la prueba.

Para restaurar el acceso del worker, el parche elimina explícitamente el
valor literal antes de recuperar la referencia al ConfigMap. Un `apply` sobre
la definición anterior fue rechazado porque dejó simultáneamente `value` y
`valueFrom`.

```bash
kubectl -n parcial3-dev patch deployment worker --type=strategic -p \
  '{"spec":{"template":{"spec":{"containers":[{"name":"worker","env":[{"name":"MONGO_HOSTS","value":null,"valueFrom":{"configMapKeyRef":{"name":"catalog-config","key":"MONGO_HOSTS"}}}]}]}}}}'
kubectl -n parcial3-dev rollout status deployment/worker
```

## Estado final

- El operador, RabbitMQ, el worker, la API y la web quedaron `Ready`.
  `/api/health` devolvió HTTP 200 con Redis en estado `ok`.
- Las dos colas de trabajo quedaron con un consumidor cada una tras
  estabilizarse el rollout. Las nueve colas de reintento quedaron vacías
  y `reviews.dlq` conservó los dos mensajes sintéticos.
- Los cuatro PVC quedaron `Bound`. Al cierre había 5,4 GiB de RAM disponibles
  y 25 GB de disco libres. El nodo k3d usaba 1,663 GiB de su límite de
  3,418 GiB. `kubectl top pods` registró 113 MiB para RabbitMQ y 53 MiB
  para el worker.
- Los 32 contenedores anteriores conservaban sus IDs y tiempos de inicio.
  La verificación comparó `docker inspect --format '{{.Id}} {{.State.StartedAt}}'`
  con el inventario previo a k3d.

Esta prueba corresponde al broker de dev. El ensayo posterior con tres
brokers verificó colas quorum, publicaciones confirmadas y recuperación de
mensajes durante la pérdida de un nodo. Las pruebas de HTTPS, autenticación,
permisos y restauración de definiciones se registraron por separado.
[Laboratorio de tres brokers](../clusters/QUEUES.md#p31--laboratorio-automatizado-de-tres-brokers) · [Seguridad y restauración](FASE-8-SEGURIDAD-RECUPERACION.md)
