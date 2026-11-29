# Parcial 3 · Cierre técnico de la fase 8

**Fecha:** 25 de noviembre de 2026. **Rama:** `parcial3/migracion-k3s`, con base
`b55302d` y cambios locales. **Entorno:** `parcial3-dev`, K3s
`v1.32.13+k3s1`, un servidor y almacenamiento `local-path`. Compose
y Kubernetes siguen en paralelo. Los 32 contenedores originales conservaron
sus IDs y tiempos de inicio.

El alcance se contrastó con el [plan oficial del profesor](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md)
y el [ToDo del repositorio](../ToDo.md). La fase 5 y el bootstrap de Flux de
la fase 1 quedan excluidos por autorización del profesor. También se excluye
KEDA, que el plan marca opcional. Las referencias a AWS se mantienen como
material de IaC. Las pruebas se hicieron con Docker y k3d.

## Matriz del plan oficial

Cada fila representa una casilla obligatoria del plan. **Comprobado** exige
evidencia de todos los componentes requeridos en esa casilla. Para decisiones
o definiciones, basta evidencia documental o de código. **Parcial** indica
evidencia de un subconjunto, una prueba local o una alternativa de dev con
alcance menor. **Pendiente** indica que falta la actividad requerida. La
matriz de ToDo se cuenta por separado porque repite varios requisitos.

**Corte de entrega del 29 de noviembre de 2026.** El balance recibido fue
32/40 (80 %). Las ejecuciones de este cierre acreditan P1.4 y P4.1 en el
detalle por requisito. El balance sería 34/40 (85 %) si esas dos casillas
estaban fuera de las 32 iniciales. El registro del 32/40 carece del desglose
de sus 40 casillas, por lo que queda pendiente conciliar el total y la lista
exacta de ocho. La tabla de 39 casillas que sigue conserva el corte histórico,
con las filas de estas validaciones actualizadas.

| Control de entrega | Evidencia verificada |
| --- | --- |
| P1.4 · Terraform en `main` | [46282278900](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282278900): fmt, validate sin backend, plan k3d dev/prod, TFLint y Checkov aprobados. |
| P4.1 · CI en `main` y PR | [46282270413](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282270413), [46282373156](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282373156) y [46282386256](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282386256): lint, pruebas, compilación, validador de manifiestos y escaneos. |
| P4.4 · Comentario informativo del plan | [Plan del PR #8](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282373191) y [comentario publicado](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/pull/8). El plan k3d tiene cero cambios; la protección de `main` quedó activa y el entorno con revisor obligatorio sigue bloqueado por el plan de GitHub. |

Entre los bloqueos verificables figuran P1.2 (tercera VM y quórum),
P1.3 (backend remoto efectivo), P2.2 (VIP en red objetivo), P4.4
(aprobación obligatoria), P7.1–P7.3 (ejecución e integración de Wazuh)
y P8.5 (retiro autorizado de HAProxy y Keepalived). La coincidencia de
ocho IDs por sí sola no permite reconciliar el balance histórico.

| Alcance | Comprobado | Parcial | Pendiente |
| --- | ---: | ---: | ---: |
| Plan oficial obligatorio | 11 de 39 (28,2 %) | 23 | 5 |
| Solo fase 8, dentro de esas 39 casillas | 1 de 5 (20 %) | 3 | 1 |
| ToDo | 15 de 30 (50 %) | 13 | 2 |

Estos porcentajes cuentan únicamente las casillas comprobadas por completo.
El ensayo local cierra la verificación de dev. Las casillas de DNS real,
resiliencia multinodo y retiro del camino original conservan su estado.

| ID | Requisito | Estado | Evidencia y límite |
| --- | --- | --- | --- |
| P0.1 | Imágenes y sondas | Comprobado | Dockerfiles multietapa, usuario no root y web/API construidas y ejecutadas con etiqueta local. `/healthz` y `/readyz` respondieron 200. |
| P0.2 | Configuración 12-factor | Comprobado | La API real usó ConfigMap y Secrets. Los hosts SQL, MongoDB, Redis y AMQP vienen del entorno en `application/clients.js` y `application/broker.js`. |
| P0.3 | Registro y etiquetado | Comprobado | GHCR, etiquetas SHA y semver definidos en [CI](../.github/CI.md) y [Terraform](../infra/terraform/README.md). |
| P1.1 | Módulos Terraform | Comprobado | Módulos de red, nodos K3s y almacenamiento definidos en `infra/terraform` como referencia de AWS. El aprovisionamiento es una casilla separada. |
| P1.2 | Tres servidores y etcd HA | Parcial | El quórum en k3d ya tiene evidencia. En [tres VM emuladas](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46240241547) hubo acceso SSH a las tres y API disponible en las primeras dos. Tras perder el líder, etcd dejó de responder a la consulta de miembros y el tercer API no alcanzó readiness. Falta un clúster estable de tres servidores. |
| P1.3 | Estado remoto con bloqueo y entornos | Parcial | Backend y tfvars de ejemplo para dev y prod. Sin evidencia de backend activo, locking o separación efectiva. |
| P1.4 | Validaciones Terraform en CI | Comprobado | Fmt, validate, planes dev/prod, TFLint y Checkov aprobados en GitHub Actions. |
| P2.1 | Base Kustomize y overlays | Comprobado | `clusters/base`, `dev` y `prod`; 41 objetos válidos por overlay. Dev funcionó con Ingress, web, API, worker, ConfigMaps y Services. |
| P2.2 | Ingress y VIP bare metal | Parcial | Traefik real con TLS y Services. MetalLB L2 probado en el puente Docker del runner; VIP de la red objetivo y reemplazo del camino original pendientes. |
| P2.3 | Recursos, sondas, HPA, PDB y distribución | Parcial | Límites y probes observados y distribución declarada en prod. Faltan manifiestos HPA/PDB y verificación de distribución real entre nodos. |
| P2.4 | Operadores y alta disponibilidad de datos | Parcial | RabbitMQ Cluster Operator instalado. Galera, MongoDB y Redis operativos como StatefulSets. Candidatos de operadores y ensayos nativos disponibles. Falta validar su reconciliación y failover en el clúster. Véase la evidencia posterior al corte. |
| P2.5 | NetworkPolicies | Comprobado | DNS permitido, rutas web→API y worker→datos permitidas y seis intentos TCP rechazados desde una identidad sin acceso. |
| P3.1 | RabbitMQ persistente de tres réplicas | Parcial | 13 colas quorum durables y PVC recuperado tras reiniciar el broker. Quorum de tres brokers, pérdida del líder y persistencia comprobados en laboratorio nativo 3.12.1. Falta repetir con el operator, RabbitMQ 4.2.4 y Longhorn. |
| P3.2 | Publicador y consumidor | Comprobado | HTTP 202, entrega a RabbitMQ, ACK del worker, persistencia MongoDB y seguimiento `processed`. |
| P3.3 | Topología, DLQ y esquemas | Comprobado | Se validaron bindings, duplicados, reintentos de 5/30/120 s, DLQ por rechazo y agotamiento. [Evidencia RabbitMQ](FASE-8-RABBITMQ.md) |
| P3.4 | Métricas y alertas de colas | Parcial | Contadores observados en RabbitMQ. Scrape y reglas presentes. Entrega de alertas y lag bajo carga sin validar. |
| P4.1 | CI en PR | Comprobado | Lint, pruebas, compilación, manifiestos y escaneos aprobados en main y en PR. Terraform validó también en el PR #8. |
| P4.2 | Release en GHCR, firma, SBOM y promoción | Parcial | Preview y plantilla de release fuera de workflows activos. Sin push, firma de digest remoto ni promoción comprobada. |
| P4.3 | OIDC y credenciales de corta vida | Comprobado | `GITHUB_TOKEN` de entrega leyó los tres digests. Cosign verificó firmas keyless OIDC y SBOM CycloneDX por digest. [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834). |
| P4.4 | Plan en PR y apply protegido | Parcial | Comentario automático verificado en el PR #8. `main` protegido. Apply bloqueado y sin ambiente con revisor obligatorio. |
| P6.1 | Stack LGTM desplegado | Parcial | Chart renderizado y validado localmente. El stack integral quedó fuera de este clúster. |
| P6.2 | Instrumentación API, Nginx y navegador | Parcial | Código, builds y pruebas aisladas. Falta traza real navegador→API→RabbitMQ→worker y correlación con datos. |
| P6.3 | Agente y gateway OTel | Parcial | DaemonSet y Deployment en Helm. Falta validar entrega OTLP a los tres backends y recolección del nodo. |
| P6.4 | Dashboards y alertas | Parcial | Dashboards y reglas versionados. Faltan datos reales y entrega de alertas. |
| P6.5 | SLO y burn rate | Parcial | [Objetivos y reglas](../observability/README.md) definidos y disponibles para validación local. Sin medición del SLO con carga y fallos. |
| P6.6 | Nagios externo | Parcial | Nagios original activo y [ejemplo de chequeos Kubernetes](../nagios/kubernetes-external.cfg.example). Sin activación ni verificación de esos chequeos en el monitor original. |
| P7.1 | Wazuh completo y agentes | Parcial | Render y manifiestos preparados. Sin despliegue ni enrolamiento en `parcial3-dev`. |
| P7.2 | FIM, vulnerabilidades, alertas y auditoría de K3s | Pendiente | Política y agente versionados. Sin eventos reales recibidos por Wazuh. |
| P7.3 | Integración Wazuh con Grafana/Slack | Pendiente | Regla y dashboard preparados, sin entrega ni prueba de respuesta activa. |
| P7.4 | Hardening, RBAC y CIS | Comprobado en laboratorio | Benchmark kube-bench y comprobación complementaria de TLS, admisión `restricted`, UID no root, raíz de solo lectura y RBAC mínimo del catálogo. [Hallazgos y evidencias](../security/CIS-HALLAZGOS.md). |
| P7.5 | TLS en el Ingress | Comprobado | cert-manager emitió certificado, CA y hostname verificados con TLS 1.3 en Traefik. mTLS es opcional. |
| P7.6 | Usuarios mínimos y gestión de secretos | Parcial | Jobs asignan cuentas por rol y se comprobó acceso real vía aplicación. Secrets fuera de Git y helper SOPS listo. Sin reconciliación de SOPS/External Secrets ni cobertura negativa completa por rol. |
| P7.7 | Autenticación y rate limit | Comprobado | HTTP 401 sin credenciales o con contraseña inválida, 200 válido, 17 respuestas 429 y recuperación posterior. |
| P7.8 | Seguridad de cadena de suministro | Parcial | Trivy, Dependabot y plantilla cosign/Kyverno. Falta firma y validación de admisión sobre un digest remoto. |
| P8.1 | Paralelo, migración gradual y rollback | Comprobado en laboratorio | Compose y K3s atendieron 395 lecturas HTTP mediante DNS autoritativo ponderado, con promoción gradual y reversión. [Alcance y evidencia](FASE-8-RUNBOOKS.md#evidencia-de-corte-ponderado-en-laboratorio). |
| P8.2 | Resiliencia Kubernetes y SLO | Parcial | Reanudación real tras recrear cuatro pods en secuencia; sin Chaos Mesh/Litmus, caída de nodo, presión sostenida ni medición de SLO. |
| P8.3 | Respaldo y restauración | Comprobado | Restauraciones de productos MariaDB, reseñas e índices MongoDB y topología RabbitMQ en destinos separados lógicamente. También se comprobó un RDB en un pod independiente. Alcance de muestra; no cubre restauración integral. |
| P8.4 | Runbooks operativos | Parcial | Guías de despliegue, rollback y respaldos; este reporte reúne los puntos de partida de incidentes restantes. Pérdida de nodo, backlog sostenido y respuesta de seguridad siguen sin ensayo dedicado. |
| P8.5 | Retiro de HAProxy y Keepalived | Pendiente | El camino original sigue operativo. Cualquier retiro requiere autorización y un corte real validado. |

## Matriz de ToDo

| ID | Mejora | Estado | Evidencia y límite |
| --- | --- | --- | --- |
| T1.1 | Kubernetes multinodo | Pendiente | Un nodo k3d. |
| T1.2 | Entrada por Ingress | Comprobado | HTTPS real por Traefik en loopback. |
| T1.3 | Descubrimiento, sondas, reinicio y escalado | Parcial | DNS, readiness y recreación reales. Falta escalado de réplicas bajo carga. |
| T1.4 | Compose como entorno local | Comprobado | Endpoint original activo y 32 contenedores conservados. |
| T1.5 | Revisar VIP y puerto publicados | Comprobado | Separación observada de puerto original 80 y puertos locales de k3d. Los VIP originales siguen limitados al host. |
| T2.1 | Replica set MongoDB operado | Parcial | Replica set de un miembro inicializado; sin elección tras pérdida de primario. |
| T2.2 | Redis altamente disponible | Parcial | Redis con AOF y réplica declarada en prod; sin Sentinel ni promoción probada en Kubernetes. |
| T2.3 | Política de persistencia de Redis | Comprobado | Caché reconstruible, AOF local y diferencia entre persistencia y HA documentadas y probadas. [Redis HA](REDIS-HA.md) |
| T2.4 | Monitoreo y respaldo MariaDB | Parcial | Dump y recuperación de muestra comprobados; métricas y alertas activas pendientes. |
| T2.5 | Restauraciones periódicas | Parcial | Una restauración controlada por motor, sin calendario ni serie de ensayos. |
| T3.1 | Evitar dependencia directa de `galera1` | Comprobado | La API real usó `DB_HOST=galera` por Service. |
| T3.2 | Proxy y failover de base | Parcial | Service con readiness WSREP y un miembro. Sin proxy consciente del clúster ni prueba multinodo. |
| T3.3 | Definir lectura/escritura Galera | Comprobado | [Política de enrutamiento](GALERA-ROUTING-POOLS.md); catálogo leído por usuario de lectura y siembra escrita con su cuenta. |
| T3.4 | Dimensionar pools a escala | Parcial | Límites configurados y documentados. Sin curva de carga con varias réplicas. |
| T4.1 | Claves y TTL de caché | Comprobado | `store:products:cheapest`, TTL 60 s y lease de 10 s definidos; valor y restauración comprobados. |
| T4.2 | Invalidación selectiva | Comprobado | `catalog.changed` pasó de `EXISTS 1` a `EXISTS 0` para la clave objetivo. |
| T4.3 | Prevenir estampida con concurrencia | Parcial | Lease, consumidor activo único y ciclo 503→200 observados; falta medir SQL ante lecturas simultáneas. |
| T4.4 | Limitar el borrado al catálogo | Comprobado | Handler y ACL acotan las claves de catálogo; `POST /api/cache/clear` ejercitado. |
| T5.1 | Instrumentar presentación, API y datos | Parcial | Instrumentación y pruebas aisladas; falta traza realmente recolectada. |
| T5.2 | Recolección central | Parcial | Agente, gateway y backends configurados. Sin ingestión operativa. |
| T5.3 | Dashboards y alertas | Parcial | Reglas y tableros en Git; falta verlos con datos reales. |
| T5.4 | Sustituir la interfaz de trazas heredada | Parcial | OTel web incorporado; Compose conserva las trazas históricas y falta validar la interfaz distribuida. |
| T5.5 | Revisar flujo de trazas actual | Comprobado | [Guía de observabilidad](../observability/README.md) describe ambos flujos y compatibilidad con el Observatorio 995. |
| T6.1 | Usuario MongoDB de privilegio mínimo | Comprobado | API con cuenta de lectura, worker con escritura acotada a reseñas y persistencia confirmada. |
| T6.2 | Proteger Redis | Comprobado | ClusterIP, ACL, NetworkPolicy y prueba de bloqueo desde el pod aislado. |
| T6.3 | Secretos fuera de archivos versionados | Comprobado | Secrets locales, material privado fuera de Git y escaneo de candidatos y registros. |
| T6.4 | TLS en Ingress | Comprobado | TLS local verificado con hostname y CA. |
| T6.5 | Autenticación y límites | Comprobado | 401/429 y recuperación verificados. |
| T6.6 | Migraciones de base de datos | Pendiente | SQL y Jobs de inicialización idempotentes. Falta una cadena de migraciones versionadas con ensayo de actualización. |
| T6.7 | Procedimientos operativos y de recuperación | Parcial | Guías reproducibles de despliegue, rollback y restauración de muestra. Falta ensayo de los procedimientos de contingencia. |

## Ensayo de migración y rollback local

El [script](phase8-traffic-rehearsal.py) abre un puerto efímero en
`127.0.0.1`, acepta solo `GET /api/health` y enruta a los accesos
existentes. El upstream Kubernetes usa HTTPS, SNI, CA y autenticación del
laboratorio. El upstream original usa su puerto 80 y solo recibe lecturas
de salud. No se requiere un cambio en DNS, redes Docker o archivos del
despliegue original. El porcentaje reproduce cuatro posiciones por etapa.

| Etapa | Solicitudes al original | Solicitudes a Kubernetes | HTTP 200 |
| --- | ---: | ---: | ---: |
| Línea base | 4 | 0 | 4 |
| 25 % dev | 3 | 1 | 4 |
| 50 % dev | 2 | 2 | 4 |
| 100 % dev | 0 | 4 | 4 |
| Rollback a 0 % dev | 4 | 0 | 4 |

El ensayo usó el puerto temporal 39991. Comprobó el acceso original directo
antes y después. El cuerpo del original conservó SHA-256
`564558eea25d68e7ab1c39d157b50507999d5315d084c18b5373f7e67f5a8d2e`.
Kubernetes siguió
respondiendo tras el rollback. El listener temporal se cerró. Este ensayo
cubre el cambio de ruta de una lectura de salud. Un corte real debe resolver
DNS, TLS para clientes, compatibilidad y sincronización de datos, además de
acordar métricas y umbrales de rollback.

## Comandos para evidencias y capturas

Estos comandos consultan el entorno actual. Para repetir los ensayos que
crean una reseña o recrean pods, sigue las guías vinculadas después.

```bash
export PATH="$HOME/.local/bin:$PATH"
state="$HOME/.local/state/parcial3-dev"
export KUBECONFIG="$state/kubeconfig"
kubectl config current-context
kubectl get nodes -o wide
kubectl -n parcial3-dev get pods,pvc
kubectl -n parcial3-dev get ingress,certificate,issuer
kubectl -n parcial3-dev top pods
free -h
df -h /var/lib/docker
```

```bash
tls="$state/security-recovery"
base=https://catalog.dev.parcial3.test:18083
resolve=catalog.dev.parcial3.test:18083:127.0.0.1
curl --resolve "$resolve" --cacert "$tls/ca.crt" -sSi "$base/api/readyz"
curl --resolve "$resolve" --cacert "$tls/ca.crt" -sSi "$base/"
curl --resolve "$resolve" --cacert "$tls/ca.crt" --netrc-file "$tls/auth.netrc" \
  -sSi "$base/api/health"
sort "$tls/rate-results" | uniq -c
kubectl -n parcial3-dev logs job/phase8-netpol-denied
kubectl -n parcial3-dev exec rabbitmq-server-0 -c rabbitmq -- \
  rabbitmqctl --formatter table list_queues name type consumers messages_ready
diff -u "$tls/pvc-before" "$tls/pvc-after"
python3 docs/phase8-traffic-rehearsal.py
```

```bash
docker inspect --format '{{.Id}} {{.State.StartedAt}}' \
  $(docker ps -q --filter name=distributed-three-tier --filter name=monitor-995) \
  | sort | diff - "$state/docker-before"
wc -l "$state/docker-before"
git status --short --branch
git diff --check
```

- [Despliegue y validación de manifiestos](../clusters/README.md).
- [Reseñas, idempotencia, caché, reintentos y DLQ](FASE-8-RABBITMQ.md).
- [TLS, seguridad, reinicios y restauraciones](FASE-8-SEGURIDAD-RECUPERACION.md).
- [Procedimiento de respaldo y restauración](phase8-backup-restore.sh).

## Runbooks y nueva validación

Los [runbooks y evidencias adicionales](FASE-8-RUNBOOKS.md) documentan
los controles de solo lectura y el rollback con un canario sintético.
Los resultados anteriores conservan el alcance de sus ensayos originales.

## Operación y preparación de entrega

Al cierre, el nodo y las cargas de aplicación estaban listos, los cuatro
PVC seguían `Bound` y el inventario de Docker original coincidía con el
inicial. Había 5,5 GiB de RAM disponibles y 25 GB libres. Los dos Jobs
diagnósticos fallidos de red se conservaron como
evidencia de la primera aserción y el Job definitivo completó.

Las validaciones locales devolvieron 41 objetos válidos por overlay y seis
pruebas de controles de seguridad aprobadas. La revisión del conjunto
candidato y de los logs usó Trivy y una comparación en memoria contra
valores de credenciales del entorno de laboratorio. Los nueve archivos
candidatos y diez registros dieron cero hallazgos. El conjunto local incluye las correcciones de
MariaDB y de `REDIS_PORT`, los informes y los scripts de respaldo y tráfico.

| Situación | Procedimiento de arranque |
| --- | --- |
| Despliegue | Verificar contexto, recursos y PVC. Aplicar dependencias antes del worker y la API. Confirmar rollout y HTTPS. |
| Rollback del ensayo | En la misma entrada temporal, devolver el peso de Kubernetes a cero. Verificar destino original y HTTP 200 directo. |
| Pérdida de nodo | Inventariar PVC y salud del plano de control. Conservar el disco y localizar respaldos verificables. Recuperar en recursos separados y validar antes de redirigir tráfico. El procedimiento integral queda pendiente. |
| Backlog o DLQ | Consultar profundidad, consumidores y ACK. Revisar disponibilidad de MongoDB, Redis y SQL antes de reinyectar mensajes. Verificar sus claves de idempotencia y conservar evidencia. |
| Incidente de seguridad | Registrar contexto y hora, conservar eventos y logs, y confirmar permisos sin extraer Secrets a consola. Coordinar aislamiento y rotación de las identidades afectadas. La respuesta con Wazuh queda pendiente. |

Para preparar el commit local, revisar la lista explícita de candidatos y
conservar fuera de Git el kubeconfig, la clave de la CA, el netrc, los
Secrets y los archivos de respaldo. Para las capturas, usar las salidas
de estado, contadores y hashes, junto con el log de rollback. Las tareas
multinodo y de almacenamiento reclaman capacidad adicional. El recorte de
infraestructura original y una publicación remota siguen fuera de este
cierre.

## Evidencia posterior al corte · Alta disponibilidad de datos

| Motor | Resultado funcional aislado | Límite |
| --- | --- | --- |
| MariaDB 11.4.8, Galera 26.4.23 y ProxySQL 3.0.8 | Tres miembros `Primary/Synced`. Lecturas y escrituras por ProxySQL en 6,0 s tras perder el escritor. Reincorporación y ambos registros presentes tras reinicio completo. | Un ProxySQL y una cuenta escritora sintética. Falta la conmutación del Service con dos proxies y la reanexión de PVC. |
| MongoDB Community 8.0.15 | Tres miembros. Elección y escritura con mayoría en 10,1 s tras perder el primario. Ambos marcadores presentes en los tres miembros tras reinicio. | Procesos nativos. Faltan operador, SCRAM, cliente de la aplicación y PVC. |
| Redis 7.0.15 y Sentinel | Tres Redis y tres Sentinel. Promoción, retorno del antiguo primario como réplica y escritura recuperada del AOF. | AOF con `appendfsync always` para el ensayo. Faltan operador, ACL y persistencia `everysec` sobre PVC. |
| RabbitMQ 3.12.1 | Tres votantes. Tras perder el líder, confirmación de publicación y ACK en 3,2 s. Mensaje persistente recuperado tras reinicio total. | Falta repetir con RabbitMQ 4.2.4, operador, topología real y PVC. |

Los cuatro ensayos usaron procesos aislados en loopback y datos sintéticos.
La evidencia privada conserva el procedimiento, resultados y verificación
SHA-256. Para una entrega, adjuntar los resultados resumidos desde los
respaldos privados sin publicar configuraciones con credenciales.
El [procedimiento Longhorn](ALMACENAMIENTO-PROD.md) prepara el ensayo
pendiente de pérdida de nodo en un clúster separado.

## Dependencias pendientes en el repositorio de entrega

- **P4.4.** La API de GitHub confirmó `protected: true` en `main`.
  La protección exige un PR, una rama actualizada y seis comprobaciones de
  GitHub Actions para todos los usuarios. Bloquea el force push y el borrado.
  GitHub rechazó configurar el revisor obligatorio del entorno
  `terraform-apply` con HTTP 422 e indicó que el plan de facturación debe
  admitir esa regla. Terraform sigue limitado a validaciones y planes locales.
  [Configuración de ramas](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/settings/branches) ·
  [Entornos y revisores](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)

- **Wiki.** La opción Wiki está habilitada en el repositorio. El acceso Git
  autenticado a `.wiki.git` devolvió `Repository not found`. GitHub
  requiere crear una página inicial en la interfaz web para publicar
  mediante Git. Las diez páginas están en [la documentación por fases](wiki/Home.md).
  [Inicialización de la Wiki](https://docs.github.com/en/communities/documenting-your-project-with-wikis/adding-or-editing-wiki-pages)

## Evidencia de cierre de P4.3

La [corrida 46243763834](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834) leyó los manifiestos de
web, API y worker con `GITHUB_TOKEN` de alcance `packages: read`.
Cosign verificó en los tres digests la identidad del workflow original,
el emisor OIDC de GitHub y las atestaciones SBOM CycloneDX. El
[artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834/artifacts/15302911931) conserva los resultados y sus sumas SHA-256.
El repositorio de entrega tenía cero secretos de Actions y el perfil AWS
permanece fuera del despliegue.
