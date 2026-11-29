# Fase 8 · Seguridad, persistencia y recuperación

Pruebas reales ejecutadas el 25 de noviembre de 2026 en el clúster existente
`parcial3-dev`, K3s `v1.32.13+k3s1`, con un servidor y sin agentes. Los cuatro
PVC ya estaban vinculados. Al comenzar había 5,4 GiB de RAM disponibles y
25 GB libres. El reinicio de cada componente fue secuencial.

## HTTPS y autenticación

Se aplicó cert-manager `v1.20.5` y se esperaron sus tres Deployments y los CRD.
Del render de `clusters/dev` se aplicaron los objetos `Issuer`, `Certificate`,
dos `Middleware` y dos `Ingress` después de crear los Secrets
`catalog-ingress-ca` y `catalog-auth`. El emisor y el certificado quedaron
`Ready`. La CA, el archivo de autenticación y los respaldos se guardaron
en un directorio local privado fuera de Git. [Rollout oficial de cert-manager](https://cert-manager.io/docs/installation/kubectl/)

```bash
export PATH="$HOME/.local/bin:$PATH"
root="$HOME/.local/state/parcial3-dev"
export KUBECONFIG="$root/kubeconfig"
state="$root/security-recovery"
kubectl config current-context
kubectl -n parcial3-dev get issuer,certificate,ingress,middleware
base=https://catalog.dev.parcial3.test:18083
resolve=catalog.dev.parcial3.test:18083:127.0.0.1
curl --resolve "$resolve" --cacert "$state/ca.crt" -sSi "$base/api/readyz"
curl --resolve "$resolve" --cacert "$state/ca.crt" -sSi "$base/"
curl --resolve "$resolve" --cacert "$state/ca.crt" --netrc-file "$state/auth.netrc" -sSi "$base/"
openssl s_client -connect 127.0.0.1:18083 -servername catalog.dev.parcial3.test \
  -verify_hostname catalog.dev.parcial3.test -verify_return_error \
  -CAfile "$state/ca.crt" </dev/null
seq 96 | xargs -P 16 -I TICK curl -sS --max-time 10 --resolve "$resolve" \
  --cacert "$state/ca.crt" -H 'X-Lab-Request: TICK' -o /dev/null -w '%{http_code}\n' \
  "$base/api/readyz" | sort | uniq -c
```

| Comprobación | Resultado |
| --- | --- |
| Protocolo, CA y nombre DNS | TLS 1.3 y `Verify return code: 0 (ok)`. |
| Ruta pública exacta | `/api/readyz` devolvió HTTP 200 sin credenciales. |
| Rutas protegidas | `/`, `/api/health` y `/api/readyz/` devolvieron HTTP 401 sin credenciales. Con una contraseña inválida, `/` también devolvió HTTP 401. `/` y `/api/health` devolvieron HTTP 200 con credenciales válidas. |
| Rate limit | 79 respuestas HTTP 200 y 17 HTTP 429 en 96 solicitudes. El chequeo aislado volvió a HTTP 200 después de dos segundos. |

El primer intento recibió el certificado predeterminado de Traefik mientras
el controlador cargaba el Secret recién emitido. La repetición con la CA
correcta pasó sin desactivar la verificación. En el primer registro de la
ráfaga, el marcador de `xargs` coincidía con el carácter de formato de
`curl`. Se usó un marcador distinto para obtener los códigos HTTP reales.

## RBAC y NetworkPolicies

```bash
kubectl -n parcial3-dev get endpoints rabbitmq-nodes \
  --as=system:serviceaccount:parcial3-dev:rabbitmq-server -o name
for sa in catalog-workload rabbitmq-server; do
  kubectl -n parcial3-dev get secrets \
    --as="system:serviceaccount:parcial3-dev:$sa" -o name
done
kubectl -n parcial3-dev exec deploy/api -- node -e \
  'process.exit(Number(require("node:fs").existsSync("/var/run/secrets/kubernetes.io/serviceaccount/token")))'
kubectl -n parcial3-dev exec deploy/web -- wget -qO- http://api:8080/healthz
kubectl -n parcial3-dev logs job/phase8-netpol-denied
```

La identidad de RabbitMQ pudo leer `endpoints/rabbitmq-nodes`. Ambas
identidades recibieron `Forbidden` al listar Secrets y la API carecía de
token montado. La web pudo llegar a la API y el worker abrió conexiones TCP
a Galera, MongoDB, Redis y RabbitMQ en sus puertos declarados.

El Job restringido `phase8-netpol-denied` usó la imagen Node de la API, la
ServiceAccount del catálogo sin token y una etiqueta de aplicación propia.
El script resolvió DNS y probó `node:net.connect(puerto, ip)` contra las IP
obtenidas de `kubectl -n parcial3-dev get pods -o wide` para API/Web
(8080), Galera (3306), MongoDB (27017), Redis (6379) y RabbitMQ (5672).
Los seis intentos devolvieron `ECONNREFUSED` con los destinos listos. El
Job inicial esperaba solo un timeout y falló ante ese rechazo; la repetición
aceptó ambos resultados como bloqueo, pero falla si se establece la
conexión o falla DNS. El manifiesto ejecutado está en
`$state/netpol-denied.yaml` y debe actualizar las IP si cambian los pods.

## Persistencia y recuperación

Se registró `metadata.uid` de cada pod, se ejecutó `kubectl -n parcial3-dev
delete pod <pod> --wait=true` sobre un pod cada vez y se esperó el nuevo UID y
`kubectl -n parcial3-dev wait --for=condition=Ready pod/<pod>` antes de
continuar. Se compararon el UID, PV y estado de cada PVC antes y después
con el siguiente inventario. Se revisaron RAM y disco en cada paso.

```bash
kubectl -n parcial3-dev get pvc \
  -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,PV:.spec.volumeName,STATUS:.status.phase \
  --no-headers | sort
free -h
df -h /var/lib/docker
```

| Pod recreado | Verificación posterior |
| --- | --- |
| `galera-0` | `SELECT COUNT(*), MIN(sku), MAX(sku) FROM catalog.products` devolvió 12 filas en el catálogo, entre ST-001 y ST-012. `SHOW GLOBAL STATUS` devolvió `Synced` y `wsrep_ready=ON`. La sonda de disponibilidad de la API devolvió 503 durante el arranque de Galera. |
| `mongo-0` | `countDocuments({_id: ...})` sobre `catalog.product_reviews` devolvió uno para la reseña de idempotencia `144bb5f8868b1e29f27ddca6a7fb3aec5cedc555f0bea3ab4305b4bc8e3a8807`. |
| `redis-0` | Se calentó `store:products:cheapest` y se amplió temporalmente su TTL a 600 s sin cambiar el valor. El SHA-256 del valor fue `203bf45127875c7746a6e7d5fbc9717fdc21fd793009c9de77556b02cafb9197` antes y después. Luego se restableció un TTL de 60 s. |
| `rabbitmq-server-0` | `rabbitmq-diagnostics -q check_running` pasó y `rabbitmqctl list_queues name messages_ready` volvió a mostrar dos mensajes sintéticos listos en `reviews.dlq`. El worker volvió a `Ready`. |

Los cuatro UID de los pods cambiaron y los cuatro PVC conservaron UID, PV y
estado `Bound`. El flujo final por HTTPS devolvió `200` en `/api/health`
con Redis `ok`, `202` al publicar una reseña y `processed` al consultar
el seguimiento del ID
`8dc89e710623b510c6af050f2a514eb5c45d1500f078cd9abffe9edea353b297`.

## Respaldo y restauración

[phase8-backup-restore.sh](phase8-backup-restore.sh) valida el destino y
respalda las muestras del catálogo fuera del repositorio con permisos privados.
Crea destinos nuevos con un sufijo de ejecución. Se ejecutó por etapas y
se retomó desde Redis tras corregir el método de copia.

```bash
bash -n docs/phase8-backup-restore.sh
bash docs/phase8-backup-restore.sh
```

| Respaldo | Destino y evidencia |
| --- | --- |
| Galera, dump SQL de `catalog.products` | Esquema nuevo `phase8_restore_20261125012457` en el mismo motor. Las 12 filas ordenadas por ID coincidieron byte a byte. |
| MongoDB, archivo comprimido de `catalog.product_reviews` | Base nueva `phase8_restore_20261125012457` en el mismo motor. Se restauraron 5 documentos sin fallos y coincidieron los documentos y 3 índices. |
| Redis, RDB por replicación | Pod independiente `phase8-redis-restore-20261125012457` con `emptyDir` y escucha solo en loopback. `redis-check-rdb` pasó y el hash de la entrada restaurada coincidió con el original. |
| RabbitMQ, definiciones del vhost `/` | Vhost nuevo `phase8_restore_20261125012457`. Coincidieron las 13 colas, 2 exchanges y 5 bindings. Los mensajes se comprobaron en el reinicio del broker, aparte de la restauración de definiciones. |

`redis-cli --rdb` intentó el comando legado `SYNC` y recibió `NOPERM`.
El procedimiento usa `PSYNC` con la identidad de réplica existente.
La primera comparación de RabbitMQ incluyó el campo de vhost en los
objetos. El procedimiento compara las definiciones consultadas desde el
endpoint del vhost nuevo y normaliza ese campo de ámbito.

## Estado final y alcance de la recuperación

El nodo, los servicios, cert-manager y el pod Redis de restauración quedaron
`Ready`. El worker registró cuatro reinicios durante la interrupción de
RabbitMQ y volvió a consumir tras recuperarse el broker. Se conservaron
los Jobs diagnósticos, incluidos los dos intentos de red fallidos. Los cuatro
PVC continuaron `Bound`. El host cerró con 5,5 GiB de RAM disponibles y
25 GB libres. El contenedor del nodo usaba 2,048 GiB de su límite de 3,418 GiB.
Los IDs y tiempos de inicio de los 32 contenedores del parcial anterior
coincidieron con el inventario inicial.

Los registros locales `tls.log`, `access.log`, `persistence.log`,
`backup.log` y `final.log` quedaron en `$state`. La última verificación
registró SHA-256 de los cuatro respaldos.

El ensayo verificó reinicios de pods, recuperación de la aplicación y
restauraciones de alcance acotado. El clúster de un nodo concentra cómputo y
almacenamiento. La recuperación ante pérdida de disco, la restauración
completa en instancias independientes de Galera y MongoDB y el respaldo de
mensajes RabbitMQ requieren procedimientos separados. El ensayo de pérdida
de nodo en el runner registró disponibilidad, mensajes confirmados y
persistencia del catálogo. [Resultados del ensayo multinodo](EVIDENCIA-RECONCILIACION.md#resiliencia-en-el-runner-de-entrega)
La prueba de Redis conserva el TTL de los datos restaurados y el pod
de destino usa almacenamiento temporal.
