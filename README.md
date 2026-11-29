# Parcial 3 de Sistemas Distribuidos

Migración a Kubernetes de un catálogo web con reseñas. El proyecto comprueba qué ocurre con las solicitudes, las escrituras asíncronas y los datos persistentes cuando fallan componentes de un sistema distribuido. La implementación sigue el [plan oficial del profesor](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md).

## Arquitectura de tres capas

| Capa | Componentes | Función |
| --- | --- | --- |
| Presentación | Traefik, Services y Nginx | Entrada HTTPS y entrega de la interfaz del catálogo. |
| Aplicación | API Node.js, RabbitMQ y worker | Consulta del catálogo, publicación y procesamiento asíncrono de reseñas. |
| Datos | MariaDB Galera y ProxySQL, MongoDB y Redis Sentinel | Catálogo SQL, persistencia de reseñas y caché, respectivamente. |

```mermaid
flowchart LR
    C[Navegador] --> T[Traefik · HTTPS]
    T --> W[Nginx]
    T --> A[API Node.js]
    W --> A
    A --> P[ProxySQL / Galera]
    A --> R[Redis]
    A --> Q[RabbitMQ]
    Q --> B[Worker]
    B --> M[MongoDB]
    B --> R
```

El diagrama representa el flujo lógico. Las réplicas y los operadores disponibles dependen del perfil desplegado.

## Entornos y alcance

| Entorno | Estado |
| --- | --- |
| VM con `parcial3-dev` | K3s de un servidor con Traefik, PVC `local-path` y Compose en paralelo. Un único nodo concentra el riesgo físico. |
| Configuración objetivo | Overlays `dev` y `prod`, distribución de pods, HPA/PDB, almacenamiento replicado y componentes de observabilidad versionados. |
| Laboratorios temporales | GitHub Actions ejecutó ensayos de quórum etcd, datos replicados, MetalLB L2, controles CIS, resiliencia y DNS ponderado. |

## Estructura

| Directorio | Contenido |
| --- | --- |
| [web/](web/) y [application/](application/) | Interfaz Nginx, API y worker, pruebas y Dockerfiles. |
| [clusters/](clusters/) | Base Kustomize, overlays, operadores, colas, políticas y monitoreo. |
| [infra/terraform/](infra/terraform/) | Módulos de referencia, perfiles locales k3d y configuración de backend de ejemplo. |
| [observability/](observability/) y [security/](security/) | OpenTelemetry, Helm, reglas de alerta, controles y resultados CIS. |
| [.github/](.github/) | Workflows y scripts de validación. |
| [docs/](docs/) y [evidencias/](evidencias/) | Procedimientos, matriz, documentación por fases y registros históricos. |

## Despliegue y operación

Para un entorno de desarrollo aislado, sigue el [orden de instalación](clusters/README.md). Valida ambos overlays, prepara los Secrets fuera de Git e instala los operadores antes de sus recursos. Comprueba el Ingress, los endpoints de salud, el worker y los PVC antes de generar tráfico. Docker Compose conserva el entorno anterior. [Documentación de la arquitectura Compose](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/6bc30444dfd745d4b2d9e71a7142231708c0f020/README.md)

```bash
bash clusters/validate.sh
bash observability/validate.sh
bash .github/scripts/terraform-local.sh plan dev
bash .github/scripts/terraform-local.sh plan prod
```

Los planes k3d generan configuraciones sin aprovisionar recursos. La [guía de CI](.github/CI.md) detalla los controles automáticos. La publicación de imágenes, los despliegues y `terraform apply` permanecen fuera de la ejecución automática.

## Disponibilidad y recuperación

Galera mantiene el catálogo replicado en el perfil HA y ProxySQL enruta SQL. MongoDB conserva reseñas mediante un replica set; Redis Sentinel supervisa la elección del primario y RabbitMQ usa colas quorum. Las pruebas de failover multinodo se ejecutaron en laboratorios aislados. Los PVC de `parcial3-dev` usan almacenamiento ligado al nodo. El overlay de producción referencia `parcial3-replicated`; su disponibilidad depende de instalar y probar la clase en el entorno objetivo.

Los [runbooks](docs/FASE-8-RUNBOOKS.md) cubren despliegue, rollback, pérdida de nodo, backlog y seguridad. Se verificaron restauraciones de muestra para MariaDB, MongoDB, RabbitMQ y Redis. La recuperación integral tras perder el host sigue abierta. [Persistencia](docs/ALMACENAMIENTO-PROD.md) · [Evidencia de restauración](docs/FASE-8-SEGURIDAD-RECUPERACION.md)

## Seguridad y observabilidad

Los manifiestos incluyen NetworkPolicies, permisos mínimos, sondas y TLS de Ingress. En dev se verificaron autenticación y límites de solicitudes. Un laboratorio complementó el benchmark CIS con pruebas de admisión y permisos. La verificación de GHCR leyó tres digests y comprobó sus firmas OIDC y SBOM. [Controles CIS](security/CIS-HALLAZGOS.md) · [Verificación GHCR](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834)

OpenTelemetry instrumenta el navegador, la API y el worker. El chart declara agentes y gateway para enviar trazas a Tempo, métricas a Mimir y logs a Loki, con Grafana para visualización. La guía identifica los ensayos y el alcance del perfil; Nagios cubre los chequeos externos. [Observabilidad y SLO](observability/README.md)

## Resultados y documentación

El balance previo registrado es **32/40 (80 %)** con la fase 5 exenta. Se verificaron **P1.4 y P4.1** en este cierre. El total de **34/40 (85 %)** queda sujeto a conciliar el desglose del balance previo. [CI en PR](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282373156) · [Terraform en main](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282278900)

La [matriz de cumplimiento](docs/FASE-8-REPORTE-FINAL.md) conserva la trazabilidad y distingue el corte histórico, los resultados de entrega y los límites. MetalLB validó el acceso por VIP en el puente Docker de un runner. El canario DNS ponderado completó 395 lecturas en laboratorio. El ensayo de tres VM emuladas no estabilizó la tercera API ni acreditó quórum tras perder al líder. [MetalLB](docs/FASES-1-2-MULTINODO.md) · [Canario DNS](docs/FASE-8-RUNBOOKS.md#evidencia-de-corte-ponderado-en-laboratorio) · [Ensayo de tres VM](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46240241547)

[GitHub Actions](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions) · [Evidencias versionadas](evidencias/) · [Wiki de GitHub](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/wiki) · [Páginas de la Wiki por fases](docs/wiki/Home.md)
