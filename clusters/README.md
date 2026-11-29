# Fase 2 · Despliegue de Kubernetes

El entorno de desarrollo se desplegó mediante Docker y k3d. Los manifiestos Kustomize definen una base común y dos overlays de aplicación. La configuración modular para AWS se describe en la [guía de Terraform](../infra/terraform/README.md).

Los overlays incluyen RabbitMQ y el worker. Instala primero el Cluster Operator y
espera su CRD antes de ejecutar el dry run o aplicar el overlay. Consulta los
requisitos y pruebas de [fase 3](QUEUES.md).

| Entorno | Web / API | Galera | MongoDB | Redis |
| --- | ---: | ---: | ---: | --- |
| `parcial3-dev` | 1 / 1 | 1 | Replica set de 1 miembro | 1 primario |
| `parcial3-prod` | 2 / 2 | 3 miembros | Replica set de 3 miembros | 1 primario y 1 réplica |

El overlay `dev` está dimensionado para un servidor k3d, que concentra el
plano de control, las cargas y los discos. La clase `local-path` liga el
almacenamiento al nodo. El overlay `prod` define un perfil de integración
para varios nodos. Galera, MongoDB, Redis y RabbitMQ requieren una ubicación
distribuida por hostname y solicitan `parcial3-replicated`. Web, API y
worker aplican distribución preferente. Para evaluar el comportamiento
ante la pérdida de un nodo se verifican por separado el quórum del plano
de control, la colocación de las cargas y la recuperación del almacenamiento.
[Diseño de almacenamiento](../docs/ALMACENAMIENTO-PROD.md) · [Ensayos multinodo](../docs/FASES-1-2-MULTINODO.md)

Traefik envía el tráfico del catálogo a Nginx, que reenvía `/api` a la API.
En la VM, la entrada persistente administrada por systemd permite acceder
desde Windows a través de la red del laboratorio. Las instrucciones
posteriores preparan un clúster aparte con acceso local por loopback.
[Evidencia de acceso desde Windows](../docs/evidencias/P8.5-RETIRO-BALANCEADORES.md)
Consulta la [guía de observabilidad](../observability/README.md) para habilitar
el backend de telemetría. Los hosts de prueba son `catalog.dev.parcial3.test`
y `catalog.parcial3.test`. La [guía de seguridad](../security/README.md)
describe los certificados y las credenciales requeridos para HTTPS.
Los servicios de datos son internos. Galera atiende por un Service que selecciona
miembros sincronizados. MongoDB anuncia sus miembros por DNS y el Job `mongo-init`
configura el replica set y crea el usuario de la aplicación. Redis conserva AOF,
replica de forma asíncrona y el Service de escritura apunta a `redis-0`. La
promoción de la réplica es manual y requiere cambiar el destino de escritura.

El Job `catalog-init` monta el SQL existente y carga el catálogo y las reseñas de
ejemplo. Usa PVC independientes de Docker Compose. La migración de datos reales
queda pendiente de un proceso de exportación y restauración autorizado.

## Validación de manifiestos

Con Kustomize y kubeconform en PATH, ejecuta desde la raíz del repositorio. kubeconform
descarga los esquemas de Kubernetes 1.32 de forma predeterminada.

```bash
bash clusters/validate.sh
```

## Prueba local de dev

Repite la comprobación del host justo antes de crear recursos. Comprueba que
`parcial3-k8s-dev` y los recursos Docker con prefijo `k3d-parcial3-k8s-dev` estén
libres y que ningún listener use los puertos 18443 o 18083. Si hay competencia por
RAM, disco o CPU con el parcial anterior, limítate a la validación de manifiestos.

```bash
free -h
df -h . /var/lib/docker
docker ps -a --format '{{.Names}} {{.Ports}}'
docker network ls
docker volume ls
docker image ls
ss -lntu
k3d cluster list
```

Con recursos suficientes, crea un clúster separado con API e Ingress ligados a
loopback. k3d crea su propia red y el kubeconfig se guarda aparte. [Referencia de comandos de k3d](https://k3d.io/v5.8.3/usage/commands/)

```bash
k3d cluster create parcial3-k8s-dev --servers 1 --agents 0 --servers-memory 3500m \
  --api-port 127.0.0.1:18443 -p '127.0.0.1:18083:443@loadbalancer' \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false --wait

export KUBECONFIG="$(mktemp -t parcial3-k8s-dev.XXXXXXXX)"
k3d kubeconfig get parcial3-k8s-dev > "$KUBECONFIG"
kubectl --context k3d-parcial3-k8s-dev get nodes

docker build -t parcial3-catalog-api:local application
docker build --target worker -t parcial3-catalog-worker:local application
docker build -t parcial3-catalog-web:local web
k3d image import -c parcial3-k8s-dev parcial3-catalog-api:local parcial3-catalog-worker:local parcial3-catalog-web:local
```

Instala las CRD de cert-manager antes del dry run y espera que estén establecidas.
Copia `clusters/catalog-secrets.env.example` a `clusters/catalog-secrets.env` y
rellena contraseñas independientes. Genera `MONGO_REPLICA_KEY` con
`openssl rand -base64 48`. Usa el mismo Secret para todos los miembros de
MongoDB de ese entorno y credenciales distintas entre entornos. Protege el archivo
local con `chmod 600`.

Usa `openssl rand -hex 16` para `MARIADB_ROOT_PASSWORD`, `DB_PASSWORD` y
`MARIADB_BACKUP_PASSWORD`. La imagen de Galera valida la longitud de las
contraseñas de arranque y rechaza una contraseña de root de más de 32 caracteres.

```bash
kubectl --context k3d-parcial3-k8s-dev apply -f clusters/dev/namespace.yaml
kubectl --context k3d-parcial3-k8s-dev -n parcial3-dev create secret generic catalog-secrets \
  --from-env-file=clusters/catalog-secrets.env
# Crea catalog-broker-identity, catalog-auth y catalog-ingress-ca según security/README.md.
kubectl --context k3d-parcial3-k8s-dev apply --dry-run=server -k clusters/dev
kubectl --context k3d-parcial3-k8s-dev apply -k clusters/dev
kubectl --context k3d-parcial3-k8s-dev -n parcial3-dev wait \
  --for=condition=complete job/mongo-init job/rabbitmq-init job/catalog-init --timeout=15m
kubectl --context k3d-parcial3-k8s-dev -n parcial3-dev rollout status deployment/api --timeout=5m
kubectl --context k3d-parcial3-k8s-dev -n parcial3-dev rollout status deployment/web --timeout=5m
kubectl --context k3d-parcial3-k8s-dev -n parcial3-dev get pods,pvc
curl --resolve catalog.dev.parcial3.test:18083:127.0.0.1 --cacert "$catalog_ca" \
  -fsS https://catalog.dev.parcial3.test:18083/api/readyz
curl --resolve catalog.dev.parcial3.test:18083:127.0.0.1 --cacert "$catalog_ca" \
  --user catalog --retry 10 --retry-delay 1 -fsS https://catalog.dev.parcial3.test:18083/api/products/cheapest
```

## Integración y comprobaciones por perfil

El overlay `prod` usa los StatefulSets existentes de Galera, MongoDB y
Redis, y el Cluster Operator de RabbitMQ. El [perfil de operadores de
datos](platform/data-operators/README.md) se instala en un namespace
separado y se promueve por motor, después de restaurar y verificar datos,
usuarios, endpoints y permisos cruzados de red.

Para un despliegue nuevo, seguir la secuencia y las guardas del
[procedimiento de almacenamiento y despliegue](../docs/ALMACENAMIENTO-PROD.md).
La primera creación de Galera requiere que el indicador de bootstrap
esté en el manifiesto **antes** de arrancar los pods. El overlay base
mantiene el indicador desactivado para despliegues sucesivos.

- En `dev`, comprobar que los PVC de MariaDB, MongoDB, Redis y RabbitMQ quedan vinculados y que conservan los datos
  tras recrear los pods del clúster de prueba. Comprobar escritura y lectura de
  reseñas, catálogo SQL y la respuesta de la API cuando Redis deja de estar disponible.
- En un clúster multinodo separado, comprobar tres miembros `Synced` en Galera,
  tres miembros en MongoDB y el enlace de réplica activo en Redis. Verificar una
  elección de primario en MongoDB, pérdida de un miembro de Galera y el efecto de
  perder el primario fijo de Redis.
- Ante una parada completa de Galera en `prod` o pérdida del PVC de `galera-0`,
  inspeccionar los PVC y el estado del clúster antes de reponer el miembro. La
  recuperación requiere elegir el nodo con el estado más avanzado antes del
  bootstrap. [Procedimiento de recuperación de Galera](https://github.com/mariadb-corporation/mariadb-docs/blob/main/galera-cluster/galera-management/installation-and-deployment/getting-started-with-mariadb-galera-cluster.md)
