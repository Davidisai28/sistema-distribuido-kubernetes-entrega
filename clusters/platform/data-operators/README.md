# Fase 2 · Operadores de datos para laboratorio multinodo

Este overlay crea candidatos nuevos en `parcial3-data-lab`. Los overlays
`clusters/dev` y `clusters/prod` conservan sus bases de datos y endpoints
actuales. RabbitMQ se ensaya con el CR existente de prod. La promoción de
clientes se hace por motor y después de restaurar y probar los candidatos.
Los procedimientos de esta guía corresponden a un clúster de laboratorio
separado. Allí también se verificaron permisos mínimos de MariaDB, MongoDB
y Redis con credenciales cifradas mediante SOPS y age. [Resultados por rol](../../../docs/EVIDENCIA-RECONCILIACION.md#credenciales-de-datos-y-permisos-mínimos)

| Componente | Versión de referencia y recursos |
| --- | --- |
| MariaDB Operator | 26.10.2, con CRD instalados antes del controlador. Galera MariaDB 11.4.8 con tres PVC de 2 GiB y ProxySQL 3.0.8 con dos réplicas sin volumen persistente. |
| MongoDB Controllers for Kubernetes | 1.16.0, sucesor del Community Operator, con `MongoDBCommunity` y MongoDB 8.0.15. Tres miembros SCRAM con PVC de datos de 2 GiB y logs de 1 GiB por miembro. |
| OT-CONTAINER-KIT Redis Operator | 0.27.0. Tres miembros Redis y tres Sentinels, ambos 7.2.16, distribuidos entre los mismos tres hosts, con quorum 2. Los tres PVC Redis solicitan 1 GiB cada uno. |
| RabbitMQ Cluster Operator | 2.19.0, con RabbitMQ 4.2.4 declarado en base. Prod configura tres brokers y tres PVC de 4 GiB, antiafinidad y membresía inicial de cola quorum de tres. |

Usar un clúster separado con tres nodos y confirmar las matrices de soporte de
Kubernetes de las versiones elegidas antes de instalar los charts. Preparar
`parcial3-replicated` con Longhorn y probar reanexión RWO. Con RabbitMQ, las
cargas nuevas solicitan 30 GiB lógicos, hasta 90 GiB con tres copias, antes de
snapshots y otros PVC. Los contenedores principales y el agente MongoDB
declaran en conjunto 5,5 GiB de requests de RAM. Reservar margen adicional
para los demás agentes, operadores, controladores y restauraciones. En la
VM actual se conserva un solo servidor.
[MariaDB Helm](https://github.com/mariadb-operator/mariadb-operator/blob/main/docs/helm.md) ·
[MongoDB Helm](https://www.mongodb.com/docs/kubernetes/current/tutorial/install-k8s-operator/) ·
[Redis Operator](https://github.com/OT-CONTAINER-KIT/redis-operator/releases/tag/v0.27.0) ·
[RabbitMQ Cluster Operator](https://github.com/rabbitmq/cluster-operator/releases/tag/v2.19.0)

## Instalación escalonada

1. En el laboratorio autorizado, seleccionar un contexto distinto de
   `k3d-parcial3-dev`. Crear el namespace con `namespace.yaml`. Instalar
   los CRD y esperar a `Established` antes de iniciar sus controladores.
2. Instalar MariaDB Operator en `mariadb-operator`, con `WATCH_NAMESPACE`
   configurado para `parcial3-data-lab`. Instalar MongoDB Controllers en
   `mongodb-operator`, con `operator.watchNamespace=parcial3-data-lab`
   y el RBAC para ese namespace. Instalar Redis Operator en
   `redis-operator` con `redisOperator.watchNamespace=parcial3-data-lab`.
   En MongoDB seleccionar el recurso
   `mongodbcommunity` en `operator.watchedResources`. Confirmar que los
   tres controladores estén disponibles y que el ServiceAccount de los pods
   MongoDB exista en el namespace de datos.
   [Alcance y RBAC de MongoDB](https://www.mongodb.com/docs/kubernetes/current/tutorial/set-scope-k8s-operator/)
3. Crear los Secrets de la tabla siguiente usando archivos fuera de Git.
   Preparar un cliente de prueba dentro de `parcial3-data-lab` con la
   etiqueta `app.kubernetes.io/name=data-lab-client`. El candidato deniega
   ingreso por defecto y permite los puertos de los motores desde sus pares,
   controladores o cliente de prueba. El egreso del laboratorio se conserva
   abierto para dependencias de los operadores. Antes de promover a prod,
   definir y probar los permisos de egress y los permisos cruzados de API y
   worker, conservando el default-deny de los overlays existentes.
4. Ejecutar `kubectl --context "$lab_context" apply --dry-run=server -k clusters/platform/data-operators`
   tras instalar los CRD y el namespace. Aplicar `network-policy.yaml`
   en el namespace y luego un motor por etapa usando `-n parcial3-data-lab
   -f clusters/platform/data-operators/<motor>.yaml`. Para Galera, aplicar
   también `proxysql.yaml` después de comprobar usuarios, grants y nodos.
   Confirmar los selectores reales generados por los operadores y los PVC
   `Bound` antes de cargar datos.

Los tres charts se renderizaron localmente con `--kube-version 1.34.0` y
el alcance indicado abajo. El chart MongoDB generó los ServiceAccounts y
RoleBindings del namespace de datos. Para preparar dependencias en el
laboratorio autorizado, usar el contexto explícito en cada comando.

```bash
(
set -euo pipefail
: "${lab_context:?Configura el contexto del laboratorio multinodo}"
test "$lab_context" != k3d-parcial3-dev
test "$(kubectl --context "$lab_context" get nodes -o name | wc -l)" -ge 3
kubectl --context "$lab_context" apply -f clusters/platform/data-operators/namespace.yaml
# MariaDB
helm --kube-context "$lab_context" upgrade --install mariadb-operator-crds \
  oci://ghcr.io/mariadb-operator/charts/mariadb-operator-crds --version 26.10.2 \
  --namespace mariadb-operator --create-namespace
kubectl --context "$lab_context" wait --for=condition=Established --timeout=120s \
  crd/mariadbs.k8s.mariadb.com crd/databases.k8s.mariadb.com \
  crd/users.k8s.mariadb.com crd/grants.k8s.mariadb.com
helm --kube-context "$lab_context" upgrade --install mariadb-operator \
  oci://ghcr.io/mariadb-operator/charts/mariadb-operator --version 26.10.2 \
  --namespace mariadb-operator --set 'extraEnv[0].name=WATCH_NAMESPACE' \
  --set 'extraEnv[0].value=parcial3-data-lab' --wait
# MongoDB Community
kubectl --context "$lab_context" apply --server-side \
  -f https://raw.githubusercontent.com/mongodb/mongodb-kubernetes/1.16.0/public/crds.yaml
kubectl --context "$lab_context" wait --for=condition=Established --timeout=120s \
  crd/mongodbcommunity.mongodbcommunity.mongodb.com
helm --kube-context "$lab_context" upgrade --install mongodb-kubernetes-operator \
  oci://quay.io/mongodb/helm-charts/mongodb-kubernetes --version 1.16.0 \
  --namespace mongodb-operator --create-namespace \
  --set operator.watchNamespace=parcial3-data-lab \
  --set 'operator.watchedResources={mongodbcommunity}' --wait
# Redis y Sentinel
kubectl --context "$lab_context" apply --server-side \
  -f https://raw.githubusercontent.com/OT-CONTAINER-KIT/redis-operator/v0.27.0/charts/redis-operator/crds/crds.yaml
kubectl --context "$lab_context" wait --for=condition=Established --timeout=120s \
  crd/redisreplications.redis.redis.opstreelabs.in
helm --kube-context "$lab_context" upgrade --install redis-operator redis-operator \
  --repo https://ot-container-kit.github.io/helm-charts/ --version 0.27.0 \
  --namespace redis-operator --create-namespace --skip-crds \
  --set redisOperator.watchNamespace=parcial3-data-lab --wait
)
```

| Secret externo en `parcial3-data-lab` | Claves y uso |
| --- | --- |
| `catalog-galera-credentials` | `root-password`, `reader-password`, `monitor-password`. Distintas entre sí. |
| `catalog-proxysql-config` | `proxysql.cnf` generado desde [la plantilla](proxysql.cnf.template). Sustituir solo sus tres variables por contraseñas hexadecimales aleatorias. Las de monitor y lector deben corresponder a Galera. La administración queda en loopback. |
| `catalog-mongo-reader`, `catalog-mongo-writer`, `catalog-mongo-restore` | `password` individual para cada usuario SCRAM. El usuario de restauración se usa solo durante la carga y validación. |
| `catalog-redis-password`, `catalog-redis-sentinel-password` | `password` independiente para el usuario interno Redis y para Sentinel. |
| `catalog-redis-acl` | `user.acl` generado desde [la plantilla ACL](redis-user.acl.template). Sustituir cada variable por el SHA-256 hexadecimal de la contraseña exacta, sin salto de línea. La de `default` corresponde a `catalog-redis-password`; la de `catalog` es una contraseña distinta para API/worker. |

## Ensayos automáticos de un miembro

El workflow manual `k3s-ha-lab.yml` dispone de los escenarios
`datos-galera`, `datos-mongo` y `datos-redis`. Cada escenario instala los
operadores de un solo motor en un runner GitHub alojado con tres nodos K3s.
La prueba guarda eventos, estado del operador, resultados nativos y
capturas JSON de Pods y PVC antes, durante y después de la pérdida.

El ensayo reemplaza un Pod mientras su nodo está acordonado. Comprueba
lectura y escritura con dos miembros, reincorporación del miembro y
conservación de datos y vínculos PVC/PV. Galera comprueba el grupo
`Primary` y el cambio de backend en ProxySQL. MongoDB confirma la elección
y escrituras con mayoría. Redis consulta el quórum Sentinel, redescubre
el primario y comprueba el retorno del miembro como réplica y su estado AOF.

El runner usa `local-path` para el reemplazo en el mismo nodo. Los motores
replican sus datos entre nodos. Los volúmenes siguen ligados al nodo
original. La reanexión con CSI requiere un ensayo separado en el entorno
que use `parcial3-replicated`.

### Evidencia de P2.4

| Motor | Resultado observado | Evidencia de entrega |
| --- | --- | --- |
| MariaDB Galera y ProxySQL | El grupo Galera permaneció `Primary` con dos miembros. ProxySQL pasó de `catalog-galera-2` a `catalog-galera-1` y conservó las lecturas con TLS verificado. Una escritura en Galera durante la pérdida apareció por ProxySQL y en el miembro recuperado. Se conservaron seis vínculos PVC/PV. | [Ejecución 46234472522](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46234472522) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46234472522/artifacts/15299705464) |
| MongoDB | `catalog-mongo-1` asumió como primaria al perder `catalog-mongo-0`. Leyó el documento original, confirmó otra escritura con mayoría y conservó ambos documentos al recuperar tres miembros. Se conservaron seis vínculos PVC/PV. | [Ejecución 46233991812](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46233991812) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46233991812/artifacts/15299243297) |
| Redis con Sentinel | Sentinel promovió `catalog-redis-2` tras perder `catalog-redis-0`. El usuario del catálogo leyó y escribió durante la pérdida. El antiguo primario volvió como réplica con ambos valores, AOF activo y tres vínculos PVC/PV conservados. | [Ejecución 46232749817](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46232749817) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46232749817/artifacts/15298272945) |
| RabbitMQ Cluster Operator | Tres brokers, cola quorum, publicación confirmada y mensajes recuperados durante el ensayo de pérdida y recuperación de nodo. | [Ejecución 46229907484](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46229907484) |

Los cuatro componentes de P2.4 se desplegaron y se probaron en K3s aislado.
El catálogo del entorno objetivo conserva sus endpoints. La promoción de
API y worker y la reanexión de volúmenes CSI ante pérdida de nodo quedan
fuera de esta evidencia.

## Prueba, promoción y recuperación

- **Galera y ProxySQL.** Restaurar el dump lógico en el esquema `catalog`
  por el endpoint administrativo de Galera. Comprobar tres miembros
  `Synced`, componente `Primary` y `SELECT` por `catalog-proxysql:3306`.
  Verificar los hostgroups de ProxySQL y repetir la lectura al perder un
  miembro y luego un proxy. Para pérdida de quorum, consultar el estado
  de recuperación del operador y restaurar en un conjunto nuevo si hace
  falta; conservar los PVC originales y evitar un bootstrap a ciegas.
  Se eligió ProxySQL por la restricción de costo del laboratorio.
  [Hostgroups Galera](https://proxysql.com/documentation/galera-configuration) ·
  [Licencia MaxScale](https://mariadb.com/docs/platform/mariadb-faqs/database-proxies-and-routers/mariadb-maxscale)
- **MongoDB.** Restaurar el respaldo lógico al set nuevo con el usuario
  de restauración. Comparar índices y conteos, probar el rol lector y el
  de escritura de reseñas, y comprobar la elección tras perder la primaria.
  Extraer únicamente los hosts y el nombre de replica set de la URI que
  genera el operador, sin imprimir su usuario ni contraseña. Configurarlos
  en `MONGO_HOSTS` y `MONGO_REPLICA_SET` con `authSource=admin`. Conservar
  los PVC y el respaldo lógico del entorno anterior.
- **Redis.** Obtener los tres nombres o direcciones de Sentinel y el nombre
  de grupo de `status.connectionInfo` y de la membresía real antes de
  configurar `REDIS_SENTINELS` y `REDIS_SENTINEL_NAME`. Inyectar
  `REDIS_USERNAME=catalog`, `REDIS_PASSWORD` y `REDIS_SENTINEL_PASSWORD`
  por separado. Confirmar `SENTINEL CKQUORUM` y aislar el host del primario
  en una ventana autorizada. Verificar que los otros dos Sentinels elijan
  un primario de forma automática y que ambos clientes lo redescubran y
  puedan leer y escribir la clave de caché. El antiguo primario debe
  reincorporarse como réplica. Para recuperar la caché desde cero,
  repoblarla desde Galera a través de la ruta normal. Confirmar
  `appendonly=yes` y que el AOF se escriba en el PVC. La replicación Redis
  es asíncrona y `appendfsync everysec` admite pérdida de escrituras recientes.
- **RabbitMQ.** Validar que los tres brokers se reconcilien, que el Job
  `rabbitmq-init` termine y que `rabbitmq-queues quorum_status` muestre
  tres miembros por cola representativa. Perder un broker en una ventana
  de prueba y verificar publicación con confirmación y consumo idempotente.
  Las definiciones permiten reconstruir la topología; comprobar por separado
  la recuperación de mensajes desde el quorum o un mecanismo de replay.

Para promover API y worker, cambiar un motor a la vez y comprobar sus rutas
antes de avanzar. Si falla, restaurar las referencias de configuración y
Secrets anteriores. Si el candidato recibió escrituras, conciliar esas
escrituras antes de volver al endpoint anterior. Conservar los dos juegos
de PVC durante el ensayo y la recuperación.

### Evidencia de Kubernetes durante la pérdida de un miembro

En el clúster de laboratorio, capturar los objetos antes, durante la pérdida
observada y después de recuperar un miembro. Usar `parcial3-prod` solo para
RabbitMQ en ese mismo clúster aislado. La captura es de solo lectura.

```bash
kubectl --kubeconfig "$lab_kubeconfig" --context "$lab_context" \
  --request-timeout=10s -n "$lab_namespace" get pods,pvc -o json > "$phase.json"
python3 clusters/platform/data-operators/check-recovery.py \
  "$engine" "$failed_pod" before.json during.json after.json
```

Usar `before`, `during` y `after` en `phase` y el nombre exacto del miembro
interrumpido en `failed_pod`. El comprobador exige dos supervivientes con la
misma identidad, un pod reemplazado, tres nodos distintos en los extremos y
los mismos PVC y PV vinculados. Guardar junto a este resultado las pruebas
nativas descritas arriba, con marcas UTC. La comprobación de Kubernetes se
complementa con las lecturas, escrituras, elecciones y confirmaciones de
cada motor para demostrar integridad y continuidad.

Para una rotación de ProxySQL, el Deployment mantiene sus dos réplicas
disponibles hasta que el reemplazo lleva diez segundos Ready. La
antiafinidad requiere un tercer nodo libre para esa rotación.

### Ensayo ligero de Redis Sentinel

Con `redis-server` y `redis-cli` disponibles, ejecutar desde la raíz:

```bash
python3 clusters/platform/data-operators/smoke-redis-sentinel.py \
  --server "$(command -v redis-server)" --cli "$(command -v redis-cli)"
```

El ensayo abre seis procesos en loopback, detiene el primario, comprueba
la promoción y reinicia la instancia promovida desde su AOF temporal.
Usa `appendfsync always` para comprobar persistencia de forma determinista.
El operador, sus credenciales, la configuración `everysec` y el PVC se
comprueban en el ensayo multinodo.
