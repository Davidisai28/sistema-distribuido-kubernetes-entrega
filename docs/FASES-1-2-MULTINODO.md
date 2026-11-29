# Fases 0 a 2 · Prerrequisitos, IaC y ensayo multinodo

Diseño y validación de las fases 0 a 2 del [plan del profesor](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md).
Se utilizaron consultas de solo lectura en `k3d-parcial3-dev`, validaciones
de manifiestos para `prod` y laboratorios aislados para ensayar topologías
multinodo y pérdida de miembros.

| Componente | Implementación y evidencia |
| --- | --- |
| Imágenes | Dockerfiles multietapa con runtime Alpine. Web se ejecuta con UID 101 y API/worker con Node.js 22 y UID 1000. En imágenes previas de CI se observaron 29,6 MB para web y 236,4 MB para API y worker. |
| Sondas y configuración | La API obtiene hosts y credenciales del entorno. El `localhost` del parser sirve como base de URL interna. `/healthz` comprueba el proceso y `/readyz` sus dependencias requeridas. |
| GHCR | El workflow de publicación define etiquetas `sha-<commit-completo>`. La plantilla de publicación con versión contempla además un alias SemVer estable. La ejecución de verificación consultó imágenes ya publicadas por digest y comprobó las firmas OIDC y las atestaciones SBOM de web, API y worker. [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834) |
| Módulos Terraform | `network` define red y subredes en tres zonas, `k3s-nodes` define tres servidores privados y `storage` define discos raíz gp3 cifrados. Se verificaron el formato recursivo y `validate` con el proveedor AWS en caché. El aprovisionamiento de AWS queda como configuración declarada. |
| Tres servidores y etcd | El [perfil local](../infra/terraform/local/main.tf) pasó `validate` y `plan` para dev y prod con Terraform 1.11.4 y OpenTofu 1.11.1. Genera perfiles k3d con tres servidores y cero agentes, sin recursos ni proveedores. El ensayo k3d verificó quórum y escritura durante la pérdida de un servidor. [Ensayos de etcd y tres VM](QUORUM-K3S.md) |
| Estado y entornos | Los planes `dev` y `prod` pasaron y la precondición rechazó la combinación de un workspace con los valores de otro perfil. En PostgreSQL temporal se verificó la persistencia de estados independientes y la contención del bloqueo. [Ensayo de estado remoto](../infra/terraform/README.md#estado-remoto-y-bloqueo-con-postgresql) |
| Bootstrap de FluxCD | El proveedor de Terraform creó el recurso de bootstrap en k3d. Flux alcanzó `Ready` y reconcilió la revisión exacta del Git HTTPS temporal. [Evidencia del bootstrap](EVIDENCIA-RECONCILIACION.md#bootstrap-de-flux-mediante-terraform) |
| Controles de IaC en CI | GitHub Actions ejecutó `fmt`, `validate`, TFLint, Checkov y los planes locales. [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282706012) |
| Cargas, ConfigMaps y Services | El corte de validación registró 40 objetos en base, 41 en dev y 50 en prod. Se comprobaron selectores, Services de los StatefulSets y backends de Ingress. En dev, web, API y worker tenían una réplica disponible cada uno. |
| Ingress y VIP | Un cliente en el runner recibió tráfico por Traefik mediante una VIP anunciada por MetalLB en modo L2 sobre el puente Docker. La entrada HTTPS de la VM se verificó por separado desde Windows. [Prueba de acceso desde Windows](evidencias/P8.5-RETIRO-BALANCEADORES.md) |
| Recursos y sondas | Se verificaron solicitudes, límites, liveness y readiness en seis Deployments y StatefulSets. La sonda de MongoDB de 20 s está aplicada en dev y registró un timeout aislado durante la observación. |
| HPA, PDB y distribución | Prod declara dos HPA de CPU, de dos a cuatro réplicas con objetivo del 70 %, siete PDB y restricciones por hostname. Se observó la API de métricas en dev. Un laboratorio independiente verificó escalado y protección frente a la evicción. [Ejecución HPA/PDB](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46217947401) |
| Operadores y alta disponibilidad | RabbitMQ Cluster Operator reconcilió un broker `Ready` en dev. Se probaron perfiles multinodo de Galera, MongoDB, Redis y RabbitMQ en laboratorios separados. [Resultados por motor](../clusters/platform/data-operators/README.md#evidencia-de-p24) |
| NetworkPolicies | El corte de validación renderizó 13 políticas por overlay, con denegación por defecto y permisos explícitos. En dev se verificaron flujos autorizados y rechazos desde una identidad ajena. [Pruebas de red](FASE-8-SEGURIDAD-RECUPERACION.md#rbac-y-networkpolicies) |
| Persistencia | En dev se observaron cuatro PVC `Bound` con `local-path`, ligados al nodo y con política de borrado `Delete`. Prod solicita `parcial3-replicated` para los cuatro motores. [Diseño y prueba de reanexión](ALMACENAMIENTO-PROD.md#reanexión-rwo-tras-perder-un-nodo) |

En prod, Galera y MongoDB exigen tres dominios hostname para sus tres
miembros y Redis exige dos para sus dos réplicas. RabbitMQ conserva
antiafinidad obligatoria. API, web y worker prefieren repartirse y pueden
compartir un nodo cuando falte capacidad. Los PDB limitan evicciones
voluntarias por Eviction API. El PDB del primario fijo de Redis bloquea su
drain voluntario hasta acordar un procedimiento de promoción. Las políticas
de colocación y los PDB se deben revisar cuando el operador tome control de
las cargas de datos.

La ejecución [46230834386](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46230834386)
usó K3s de tres nodos, Traefik y MetalLB nativo en modo L2. El cliente en el
anfitrión del runner obtuvo la respuesta esperada por `172.29.240.240`,
resolvió la VIP por ARP y registró el evento de anuncio en
`k3d-parcial3-ha-dev-server-2`. El
[artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46230834386/artifacts/15298100602)
incluye la ruta del cliente, el vecino L2, el Service y el
`ServiceL2Status`. El escenario manual `metallb` reproduce esta prueba.

## Plataforma bare metal

- **Almacenamiento.** Se eligió Longhorn V1 para RWO sobre discos ext4/XFS
  dedicados. Rook/Ceph ofrece bloque replicado con MON, MGR y OSD y requisitos
  adicionales de dispositivos o volúmenes de bloque. `local-path` se usa en
  dev y liga cada volumen al disco de un nodo.
  [Longhorn](https://longhorn.io/docs/1.12.0/deploy/install/) · [Rook](https://rook.io/docs/rook/latest/Getting-Started/Prerequisites/prerequisites/)
- **Perfil Longhorn.** Elegir una revisión mantenida compatible con el clúster.
  La serie 1.12 documenta Kubernetes 1.25+ y la 1.13 requiere 1.34+.
  Preparar tres hosts con SSD dedicados, `open-iscsi`, `iscsid` activo,
  propagación de montajes y un namespace propio para componentes privilegiados.
  Usar [values-ha.yaml](../clusters/platform/longhorn/values-ha.yaml)
  con el chart Longhorn 1.12.0. Etiquetar los tres nodos previstos con
  `node.longhorn.io/create-default-disk=config` y configurar la anotación
  `node.longhorn.io/default-disks-config` con la ruta del SSD montado y
  el tag `catalog-ssd`. Confirmar los tres discos listos antes de registrar la
  [StorageClass](../clusters/platform/longhorn/storage-class.yaml).
  La clase configura tres copias por volumen en nodos distintos, expansión
  y `Retain`. Los 26 GiB lógicos representan hasta 78 GiB de réplicas sin
  contar snapshots ni margen. Presupuestar 60 GiB SSD dedicados por nodo,
  aparte del disco de sistema, y copias fuera del clúster.
  [Parámetros Longhorn](https://longhorn.io/docs/1.12.0/references/storage-class-parameters/)
- **VIP.** Desactivar ServiceLB en todos los servidores del laboratorio.
  Con los CRD de MetalLB disponibles, sustituir `${CATALOG_VIP_CIDR}` por
  una IPv4 reservada con `/32` del segmento L2 y fuera de DHCP en la
  [plantilla](../clusters/platform/metallb/catalog-l2.yaml.template).
  El [HelmChartConfig](../clusters/platform/metallb/traefik.yaml) configura dos
  réplicas y asigna el pool al Service Traefik. Publicar el DNS del catálogo
  a esa VIP y verificar HTTPS con la CA del emisor. Desde otro host, medir
  continuidad HTTP/TLS y la reubicación del anuncio ARP al perder al anunciante.
  El endpoint de registro de K3s tiene su propia dirección.
  [MetalLB](https://metallb.io/configuration/) · [Traefik en K3s](https://docs.k3s.io/networking/networking-services)

Orden del ensayo autorizado: servidores y endpoint estable; CSI y prueba de
reanexión con un PVC descartable; MetalLB, Traefik y cert-manager; CRD de
RabbitMQ y operadores de datos; namespace y Secrets externos; cargas y
pruebas. Si falta la clase, los PVC nuevos quedan pendientes. Los datos
existentes requieren restauración a PVC nuevos para cambiar de clase.

## Operadores

Los candidatos MariaDB Galera con ProxySQL, MongoDB Community y Redis
Sentinel están preparados en un overlay de laboratorio independiente.
El [procedimiento de instalación y recuperación](../clusters/platform/data-operators/README.md)
describe versiones, Secrets y pruebas de pérdida de miembros. El CR de
RabbitMQ se mantiene en los overlays de aplicación.

| Motor | Implementación verificada | Trabajo requerido |
| --- | --- | --- |
| MariaDB Galera | StatefulSet Bitnami con un miembro `Synced`, `Primary` y `wsrep_ready=ON` en dev. | El candidato incluye un CR de tres miembros y dos ProxySQL. Ensayar cuentas, restauración, routing y continuidad. [MariaDB Operator](https://github.com/mariadb-operator/mariadb-operator) |
| MongoDB | StatefulSet y Job propio. En dev, `mongo-0` usa la sonda de 20 s, quedó 1/1 Ready con cero reinicios y la API devolvió una reseña de `ST-001` con HTTP 200. | El candidato `MongoDBCommunity` declara tres miembros SCRAM y usuarios separados. Validar restore y reelección. [MongoDB](https://github.com/mongodb/mongodb-kubernetes) |
| Redis | StatefulSet con AOF, primario fijo `redis-0` y réplica declarada en prod. Dev respondió `PONG` con la ACL del catálogo. | El candidato define tres Redis y tres Sentinels con quorum 2. El cliente admite credenciales Redis y Sentinel separadas. Queda probar promoción y redescubrimiento. [Redis Sentinel](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/) |
| RabbitMQ | Cluster Operator v2.19.0 y CRD `rabbitmqclusters.rabbitmq.com` instalados. Dev se probó con un broker, PVC y colas quorum. | Confirmar tres miembros por cola en prod y continuidad al perder uno. |

### Readiness de MongoDB en dev

En `parcial3-dev`, el StatefulSet `mongo` usa `mongo-0` y el PVC local
`data-mongo-0`. En la revisión hubo más de 222 timeouts de 5 s y un
reinicio histórico. El PVC seguía `Bound`, `mongo-init` completó y los
logs muestreados mostraron conexiones y checkpoints. El Service headless
publica la dirección aunque el EndpointSlice indique `serving=false`.

Dentro del pod, `mongosh --nodb` tardó 5,9 s. Dos consultas directas
tardaron 12,6 y 10,2 s de extremo a extremo, con 576 y 288 ms en
`db.hello()`. Ambas identificaron el primario de `catalog` sin credenciales.
Durante otra serie de consultas, cgroup registró 146 períodos con
throttling de 564 y cero eventos OOM. El coste está principalmente en la
ejecución del cliente y su conexión, con limitación de CPU observada.
La muestra no cuantifica qué parte de la demora corresponde a esa limitación.

La sonda ejecuta `mongosh --norc` directamente, selecciona el miembro
local en hasta 3 s y exige primaria o secundaria de `catalog`. El
presupuesto total de 20 s cubre la muestra de 12,6 s con margen de 7,4 s.
El período de 30 s reduce los arranques del cliente y se requieren dos
fallos consecutivos. Startup, liveness, autenticación y PVC se conservan.

#### Seguimiento del 25 de noviembre de 2026

La plantilla del StatefulSet activo y el render de dev coinciden en los
campos declarados de las tres sondas y en los recursos de MongoDB. El UID
del pod actual registró un timeout de readiness a las 20:50:35 UTC y un
timeout TCP de liveness a las 21:16:15 UTC. La condición Ready conservó su
última transición a las 15:24:05 UTC y el contenedor tenía cero reinicios
al consultar. Los 372 timeouts de 5 s pertenecían al pod anterior.

Tres ejecuciones manuales del mismo comando tardaron 1,848, 1,789 y
1,786 s dentro del contenedor. Las llamadas a `db.hello()` tardaron
27, 56 y 54 ms. El cgroup registró throttling en 37 de 68 períodos
durante la muestra, con 1,24 s de tiempo acumulado de throttling.
El límite es 750m de CPU y 768 MiB. Las dos muestras de uso de memoria
marcaron 208 MiB y los contadores OOM estaban en cero. El throttling
medido corresponde al muestreo y no permite atribuirle el timeout de
las 20:50 UTC. Los eventos retenidos muestran un timeout de readiness
con la sonda nueva y un fallo de liveness distinto. La auditoría
conservó las sondas y deja pendiente observar si los fallos se repiten.

#### Activación controlada en dev

En una ventana autorizada, comprobar que hay un respaldo utilizable y
guardar los parches con la configuración actual y la propuesta del
repositorio. La estrategia `RollingUpdate` reemplazará la única réplica
y MongoDB quedará temporalmente indisponible. El controlador reutiliza
`data-mongo-0`.

```bash
k() {
  kubectl --kubeconfig /tmp/parcial3-kubeconfig.yaml \
    --context k3d-parcial3-dev -n parcial3-dev "$@"
}
work=$(mktemp -d)
k get statefulset mongo -o json > "$work/live.json"
kubectl kustomize clusters/dev > "$work/dev.yaml"
python3 - "$work" <<'PY'
import json
import sys
from pathlib import Path

import yaml

work = Path(sys.argv[1])
live = json.loads((work / 'live.json').read_text())
desired = next(obj for obj in yaml.safe_load_all((work / 'dev.yaml').read_text())
               if obj['kind'] == 'StatefulSet' and obj['metadata']['name'] == 'mongo')
for name, obj in [('previous', live), ('new', desired)]:
    containers = obj['spec']['template']['spec']['containers']
    probe = next(c['readinessProbe'] for c in containers if c['name'] == 'mongo')
    patch = {'spec': {'template': {'spec': {'containers': [
        {'name': 'mongo', 'readinessProbe': probe},
    ]}}}}
    (work / f'{name}.json').write_text(json.dumps(patch))
PY
k patch statefulset mongo --type=strategic --patch-file "$work/new.json"
k rollout status statefulset/mongo --timeout=5m
k get pod mongo-0
k get pvc data-mongo-0
```

Durante 30 minutos, verificar Ready, ausencia de nuevos timeouts y una
lectura normal de reseñas por la API. Si falla el rollout, diagnosticar el
pod y restaurar solo la sonda con
`k patch statefulset mongo --type=strategic --patch-file "$work/previous.json"`.
Si el controlador queda esperando al pod fallido tras revertir la
plantilla, detenerse y pedir autorización para reemplazar ese pod
específico. Preservar el PVC y confirmar que siga vinculado al mismo PV.
[Recuperación de StatefulSets](https://v1-32.docs.kubernetes.io/docs/concepts/workloads/controllers/statefulset/#forced-rollback)

En un despliegue inicial de Galera con los tres PVC vacíos, habilitar
`GALERA_BOOTSTRAP_FRESH=yes` en el ConfigMap del laboratorio antes del
primer arranque. Tras verificar tres miembros `Synced` y componente
`Primary`, volver a `no` y verificar que el nuevo valor llegue a los
pods mediante una rotación de uno en uno. Si se pierde todo el clúster,
elegir el miembro de recuperación a partir del estado WSREP y los
respaldos antes de iniciar un nuevo componente primario.

Los operadores se ensayarán con CR, Secrets, Services y PVC nuevos. Cada
motor debe restaurar muestras y pasar sus pruebas de lectura y escritura
antes de cambiar la configuración de los clientes. El rollback devuelve los
clientes al endpoint anterior de ese entorno, conservando ambos conjuntos
de PVC.

## Plan gratuito de demostración

La VM actual tiene 4 vCPU, 8,7 GiB de RAM, 4,8 GiB disponibles, 4 GiB de swap, 27 GiB libres
y carece de `/dev/kvm`. K3s indica 2 vCPU y 2 GB por servidor como mínimo
y orienta a 4 GB para servidores con embedded etcd. Tres mínimos ya
requieren unos 6 GB de presupuesto antes de cargas adicionales. El overlay prod solicita
aproximadamente 3,53 GiB de memoria para los contenedores principales en su
mínimo de réplicas y 26 GiB de PVC, excluyendo control plane, Jobs, operadores,
imágenes y copias. Conservar Compose y `parcial3-dev` en esta VM deja margen
insuficiente para una demostración completa. [Requisitos K3s](https://docs.k3s.io/installation/requirements)

1. Para un ensayo del plano de control y cargas acotadas, conseguir un
   host prestado con 8 vCPU, 16–24 GiB de RAM y al menos 50 GiB libres
   en SSD. Para el laboratorio físico con Longhorn, partir de tres hosts
   con 4 vCPU y 8 GiB de RAM por host como presupuesto de ensayo y los discos
   dedicados de la sección anterior. El perfil
   k3d configura un límite de 4 GiB por servidor. Verificar margen real
   antes de iniciar cada etapa. Para perder físicamente un host, usar
   tres equipos o tres VMs distribuidas entre hosts físicos independientes,
   con discos SSD y red privada. Tres contenedores o VMs en un solo host
   permiten probar la pérdida de un miembro de etcd.
2. Preparar nombres nuevos, red de laboratorio, puertos libres y kubeconfig
   separado. En K3s directo, fijar IP o DNS de registro para la API,
   permitir TCP 6443 y TCP 2379–2380 entre servidores y los puertos del CNI
   elegido. Añadir el DNS o IP estable a `tls-san` en los tres servidores.
   Usar `cluster-init: true` solo en el primer servidor nuevo. Incorporar
   los otros dos por la URL de registro y un `token-file` con permisos 0600,
   manteniendo iguales los parámetros críticos. Para MetalLB L2, reservar
   un rango libre fuera de DHCP y usar `IPAddressPool` y
   `L2Advertisement`, con ServiceLB desactivado en ese clúster.
   [K3s embedded etcd](https://docs.k3s.io/installation/ha-embedded/) · [MetalLB](https://metallb.io/configuration/)
3. Tras autorización, crear solo el plano de control nuevo. Verificar tres
   nodos con rol etcd, tres miembros saludables y snapshot de etcd
   recuperable. Interrumpir un miembro del laboratorio y comprobar que los
   dos restantes conservan quorum (2 de 3) y permiten leer y escribir un ConfigMap
   de prueba a través del endpoint estable. Reincorporar el miembro antes
   de desplegar cargas. En k3d revisar la asignación IP si se va a reiniciar
   todo el clúster, pues los contenedores comparten Docker y disco.
4. Desplegar primero API/web y un backend a la vez, importando imágenes
   locales. Probar HPA con carga acotada y comprobar el conteo de réplicas,
   PDB con evicciones controladas, separación por hostname, failover de
   Galera/MongoDB/Redis y quorum RabbitMQ. Antes de añadir el siguiente
   motor, registrar RAM, disco, latencia y salud; comparar lecturas,
   escrituras y mensajes con el estado previo al fallo. Usar copias
   fuera del nodo para validar recuperación con pérdida de disco.
5. Para demostrar HA física, repetir desde cliente externo y cortar un
   único host del laboratorio, conservando dos dominios de fallo. Medir
   continuidad de API, VIP, datos y colas. El ensayo k3d por sí solo
   no cubre este criterio.

Conservar un snapshot de etcd y su token original en respaldos protegidos
y separados, fuera de los nodos y de Git. Con un solo miembro caído, los
otros dos mantienen quorum. Para pérdida de quorum, practicar en el
laboratorio la restauración documentada por K3s en un miembro, volver a
incorporar los otros dos y verificar una escritura por el endpoint estable.
Respaldar los datos de los motores por separado.
[Restauración etcd de K3s](https://docs.k3s.io/cli/etcd-snapshot)

## Generar los planes sin aprovisionar

El [procedimiento de quorum](QUORUM-K3S.md) genera el YAML de k3d a partir
del plan local, sin depender de tfvars privados ni crear recursos. Incluye
la comparación antes, durante y después de perder un servidor en un
laboratorio separado.

Para estado remoto gratuito, en una copia de trabajo activar
`backend.pg.tf.example` como `backend.tf` y usar un PostgreSQL separado, con
conexión protegida mediante `PG_CONN_STR` fuera del repositorio. Validar
entornos aislados, una contención del bloqueo desde dos sesiones y el
respaldo del propio estado. El backend debe quedar accesible incluso si se
pierde todo el clúster que describe.

### Verificación mínima de la VIP en la red objetivo

Reservar una IPv4 libre fuera del rango DHCP en la VLAN de los nodos que
anunciarán la VIP. Confirmar desde esa VLAN que la red admite ARP y el
anuncio de la IP por esos nodos. Si los nodos son contenedores en un puente
privado, confirmar primero que existe un dominio L2 compartido con el
cliente objetivo. Una VIP del puente privado solo acredita alcance dentro
de ese puente.

Con autorización de cambio, conservar la configuración previa de Traefik,
comprobar que MetalLB y sus CRD estén listos y que no haya otro controlador
reclamando el Service, y aplicar la plantilla de pool y anuncio con la VIP
como `/32`. Vincular el Service de Traefik al pool existente. Conservar la
entrada actual durante la prueba y evitar cambios de DNS o PVC.

Desde un cliente independiente en la VLAN, usar el hostname vigente y la
CA del catálogo para probar la VIP. Guardar el estado del Service y el
anuncio, la entrada ARP, la respuesta HTTPS y el nodo anunciante.

```bash
kubectl --context "$contexto_objetivo" -n kube-system get service traefik -o yaml
kubectl --context "$contexto_objetivo" -n metallb-system get servicel2status -o yaml
curl --fail --show-error --max-time 8 --cacert "$ca_catalogo" \
  --resolve "$host_catalogo:443:$vip" "https://$host_catalogo/api/readyz"
ip neigh show to "$vip"
```

El criterio es obtener respuesta HTTPS desde esa VLAN a la VIP anunciada.
Si el ensayo falla, restaurar la configuración previa del Service y retirar
el pool o anuncio creado para la prueba según el procedimiento de la ventana.
