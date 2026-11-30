# Sistema distribuido de tres capas en Kubernetes

**Proyecto de Sistemas Distribuidos · Parcial 3**

Este proyecto desarrolla la migración de una aplicación de catálogo y reseñas desde una arquitectura basada en Docker Compose hacia una plataforma orquestada con **Kubernetes (K3s)**. Conserva la separación entre presentación, aplicación y datos, e incorpora mensajería asíncrona, replicación, automatización de infraestructura, seguridad, observabilidad y pruebas de recuperación ante fallos.

La implementación toma como referencia el [plan de migración de Sistemas Distribuidos](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md) y reúne tanto los servicios desplegados en la VM de trabajo como las configuraciones y los laboratorios reproducibles utilizados para evaluar escenarios distribuidos.

## Arquitectura general

```mermaid
flowchart LR
    gh["Repositorio GitHub"] -->|Push / Pull Request| gha["GitHub Actions<br/>Pruebas, compilación y análisis"]
    gha -->|Verificación por digest| reg[("GHCR<br/>Registro de contenedores")]
    gh --> gitops["Manifiestos declarativos<br/>Kustomize / GitOps"]
    tf["Terraform<br/>Infraestructura como código"] -->|Bootstrap probado| flux["FluxCD"]
    tf -.->|Definiciones de infraestructura| k3s
    gitops -.->|Reconciliación| flux
    flux -.-> k3s

    cliente["Cliente / navegador"] --> entrada["Entrada HTTPS<br/>VM de entrega"]
    entrada --> ing

    subgraph k3s["Plataforma K3s · servicios, perfiles y laboratorios"]
        ing["Traefik<br/>Ingress + TLS"] --> web["Nginx<br/>Catálogo web"]
        web --> api["API Node.js"]
        api --> proxy["ProxySQL"]
        proxy --> galera[("MariaDB Galera")]
        api --> redis[("Redis / Sentinel")]
        api -->|Publicación de eventos| mq[["RabbitMQ<br/>Colas quorum"]]
        mq --> worker["Worker"]
        worker --> mongo[("MongoDB<br/>Replica set")]
        worker --> redis

        web -.->|Telemetría| otel["OpenTelemetry Collector"]
        api -->|OTLP| otel
        worker -->|OTLP| otel
        otel --> lgtm["Grafana · Loki<br/>Tempo · Mimir"]

        wazuhagent["Wazuh<br/>Agentes / DaemonSet"] -.-> wazuh["Wazuh<br/>Manager · Indexer · Dashboard"]
    end

    nagios["Nagios<br/>Supervisión externa"] -.->|HTTP / TLS / disponibilidad| ing
```

El diagrama presenta la **arquitectura integral del proyecto** y las relaciones entre sus componentes. La VM, los perfiles declarados y los laboratorios reproducibles representan distintos entornos de despliegue y validación.

## Arquitectura de tres capas

| Capa | Componentes | Función |
| --- | --- | --- |
| **Presentación** | Nginx, Traefik, Services e Ingress | Entrega de la interfaz, enrutamiento y acceso HTTPS al catálogo. |
| **Aplicación** | API Node.js, RabbitMQ y worker | Consultas, publicación de eventos y procesamiento asíncrono de reseñas. |
| **Datos** | MariaDB Galera, ProxySQL, MongoDB y Redis | Catálogo de productos, persistencia de reseñas y almacenamiento en caché. |

La API utiliza la información del catálogo SQL y la caché de Redis para responder consultas. Las reseñas se publican como eventos en RabbitMQ y un worker se encarga de su persistencia en MongoDB. Este diseño separa las solicitudes HTTP del procesamiento de tareas y permite aplicar mecanismos de confirmación, reintento e idempotencia.

## Tecnologías y herramientas

| Área | Tecnologías |
| --- | --- |
| Contenedores y orquestación | Docker, K3s, Kubernetes, Kustomize y Helm |
| Infraestructura declarativa | Terraform y FluxCD |
| Entrada y certificados | Traefik, Ingress y cert-manager |
| Datos y mensajería | MariaDB Galera, ProxySQL, MongoDB, Redis Sentinel y RabbitMQ |
| Integración continua y cadena de suministro | GitHub Actions, GHCR, Trivy, Cosign y SBOM CycloneDX |
| Seguridad | NetworkPolicies, RBAC, SOPS, age, Kyverno, controles CIS y recursos de Wazuh |
| Observabilidad | OpenTelemetry, Grafana, Loki, Tempo, Mimir y Nagios |
| Validación y resiliencia | GitHub Actions, JMeter, escenarios de caos y pruebas de recuperación |

## Organización del repositorio

| Ruta | Contenido |
| --- | --- |
| [`web/`](web/) | Interfaz del catálogo, Nginx y recursos de presentación. |
| [`application/`](application/) | API Node.js, worker, publicación de mensajes y pruebas. |
| [`clusters/`](clusters/) | Base Kustomize, overlays `dev` y `prod`, operadores, políticas y servicios. |
| [`infra/terraform/`](infra/terraform/) | Módulos, perfiles y validaciones de infraestructura como código. |
| [`observability/`](observability/) | Instrumentación, recolectores, paneles y reglas de monitoreo. |
| [`security/`](security/) | Controles de acceso, secretos, políticas y procedimientos de seguridad. |
| [`.github/workflows/`](.github/workflows/) | Automatizaciones de integración continua y laboratorios. |
| [`docs/`](docs/) | Guías de operación, arquitectura y registros de pruebas. |
| [`evidencias/`](evidencias/) | Evidencias técnicas de los escenarios desarrollados. |

## Despliegue y acceso al sistema

El entorno de entrega se ejecuta en una VM Ubuntu con un clúster K3s administrado mediante k3d. Su configuración de desarrollo agrupa el catálogo web, la API, el worker, los motores de datos y los servicios de observabilidad. Los recursos Kubernetes se organizan por namespaces y se gestionan mediante manifiestos versionados.

El acceso HTTPS utiliza **Traefik e Ingress**, con un certificado gestionado por cert-manager, autenticación básica y limitación de solicitudes. En la VM se configuró una entrada persistente administrada por systemd para permitir el acceso desde Windows a través de la red del laboratorio.

```text
Cliente Windows → VM Ubuntu → entrada HTTPS → Traefik → Nginx → API
```

Desde Windows se comprobó la conectividad, la respuesta HTTP 200 del catálogo con autenticación y la respuesta HTTP 401 de la ruta protegida sin credenciales. Durante la prueba, los servicios anteriores de HAProxy y Keepalived estaban detenidos. La conectividad se comprobó con `-k`. Otro ensayo verificó el nombre del host y la confianza de la CA. [Prueba de confianza TLS](docs/FASE-8-SEGURIDAD-RECUPERACION.md#https-y-autenticación)

[Ver evidencia de acceso HTTPS y sustitución de balanceadores](docs/evidencias/P8.5-RETIRO-BALANCEADORES.md)

La [guía de despliegue](clusters/README.md) reúne el orden de preparación de namespaces, Secrets, operadores, manifiestos y comprobaciones de los servicios.

## Persistencia, replicación y mensajería

La plataforma utiliza varios motores especializados para distribuir responsabilidades:

- **MariaDB Galera y ProxySQL:** almacenamiento del catálogo, replicación SQL y selección de backend.
- **MongoDB:** almacenamiento de reseñas con escenarios de réplica y elección de primario.
- **Redis Sentinel:** caché, supervisión del primario y persistencia mediante AOF.
- **RabbitMQ:** publicación y consumo de eventos, colas quorum y confirmación de mensajes.

Las pruebas multinodo realizadas en laboratorios aislados evaluaron recuperación de miembros, elecciones de primario, conservación de escrituras y vínculos de almacenamiento. También se desarrollaron mecanismos de reintento, cola de mensajes no procesados (DLQ), invalidación y calentamiento de caché.

La documentación incluye procedimientos de respaldo y restauración de datos y definiciones de los servicios. Los [runbooks](docs/FASE-8-RUNBOOKS.md) reúnen las acciones de operación y recuperación.

## Infraestructura como código e integración continua

**Terraform** organiza la infraestructura mediante módulos y perfiles diferenciados para desarrollo y producción. Las validaciones incluyen formato, validación de configuración, análisis estático, planes por entorno y pruebas de estado remoto con bloqueo. También se realizó un bootstrap de **FluxCD** mediante Terraform en un laboratorio aislado y se comprobó su reconciliación con una revisión de Git.

**GitHub Actions** automatiza pruebas de la aplicación, comprobaciones de configuración, construcción y análisis de imágenes, además de laboratorios reproducibles. El repositorio utiliza Pull Requests y verificaciones obligatorias para incorporar cambios a `main`.

La CI construye y escanea las imágenes. Un workflow separado verifica por digest las imágenes ya publicadas en GHCR, incluidas las firmas OIDC con Cosign y las atestaciones SBOM CycloneDX. La publicación automática permanece deshabilitada en este repositorio.

### Comandos de validación

```bash
# Validar manifiestos Kubernetes
bash clusters/validate.sh

# Validar configuración de observabilidad
bash observability/validate.sh

# Generar planes locales de Terraform
bash .github/scripts/terraform-local.sh plan dev
bash .github/scripts/terraform-local.sh plan prod
```

Estos comandos permiten revisar configuraciones y generar planes locales; la preparación completa del entorno está detallada en las guías de cada componente.

## Seguridad

Se integraron controles de seguridad en el acceso a la aplicación, las cargas Kubernetes y la cadena de suministro:

- HTTPS con Traefik y gestión de certificados.
- Autenticación básica y limitación de solicitudes en el Ingress.
- NetworkPolicies, RBAC y políticas de admisión.
- Ejecución de contenedores con permisos restringidos y pruebas de endurecimiento CIS.
- Gestión de secretos con **SOPS y age**.
- Verificación de permisos mínimos y operaciones permitidas y rechazadas en MariaDB, MongoDB y Redis.
- Escaneo de imágenes, firmas Cosign, SBOM y políticas de verificación con Kyverno.
- Configuraciones y laboratorios de Wazuh para agentes, reglas de auditoría y componentes de análisis de seguridad.

Las verificaciones de gestión de secretos utilizaron credenciales efímeras y entornos aislados, sin almacenar claves privadas en el repositorio. Los mecanismos están descritos en la [documentación de seguridad](security/README.md).

## Observabilidad y monitoreo

La aplicación incorpora instrumentación con OpenTelemetry y una plataforma de observabilidad organizada alrededor de **Grafana, Loki, Tempo y Mimir**. Los recolectores procesan señales de los servicios y permiten relacionar eventos de aplicación con registros, métricas y trazas distribuidas.

Se implementaron configuraciones de paneles, alertas, indicadores RED y objetivos de nivel de servicio (SLO). Los laboratorios comprobaron la recepción de telemetría y las consultas a los componentes de observabilidad. **Nagios** complementa la supervisión con comprobaciones externas de disponibilidad, HTTP y TLS.

[Consultar observabilidad y SLO](observability/README.md)

## Pruebas y resultados

El sistema se evaluó mediante comprobaciones funcionales y escenarios de recuperación, tanto en el despliegue de la VM como en laboratorios automatizados.

| Área | Pruebas realizadas |
| --- | --- |
| Aplicación | Consultas al catálogo, procesamiento de reseñas y rutas de salud. |
| Datos | Replicación, elección de primario, escrituras y recuperación de información. |
| RabbitMQ | Publicación confirmada, colas quorum y recuperación de mensajes. |
| Resiliencia | Fallos controlados de Pod y nodo, y medición de disponibilidad y latencia. |
| Tráfico | Ensayos de distribución DNS ponderada y reversión. |
| Entrada HTTPS | Acceso desde Windows, autenticación y enrutamiento por Traefik. |
| Seguridad | Control de acceso, permisos mínimos, cifrado de secretos y análisis de imágenes. |
| Observabilidad | Recepción de telemetría, consultas y comprobaciones externas. |
| Automatización | CI, validación de Terraform y bootstrap de FluxCD. |

El laboratorio de resiliencia cumplió los objetivos de disponibilidad y latencia en las cinco ventanas de medición, con una **disponibilidad mínima del 99,77 %** y una **latencia p95 máxima de 4 ms** en ese escenario. También se comprobó la recuperación de mensajes RabbitMQ y se verificó la persistencia del catálogo tras la recuperación de MariaDB. [Mediciones y alcance del ensayo](docs/EVIDENCIA-RECONCILIACION.md#resiliencia-en-el-runner-de-entrega)

### Evidencias seleccionadas

- [Integración continua y construcción de imágenes](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282875748)
- [Validaciones de Terraform](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46282706012)
- [Bootstrap de FluxCD mediante Terraform](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46291099936)
- [Resiliencia y conservación de datos](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46229907484)
- [Verificación de imágenes, firmas y SBOM](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834)
- [Laboratorio de MetalLB L2](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46230834386)
- [Acceso HTTPS y sustitución de balanceadores](docs/evidencias/P8.5-RETIRO-BALANCEADORES.md)

Los resultados de cada laboratorio corresponden al escenario y la topología utilizados en su ejecución.

## Guías y documentación

- [Despliegue de Kubernetes](clusters/README.md)
- [Infraestructura con Terraform](infra/terraform/README.md)
- [Integración continua](.github/CI.md)
- [Mensajería y colas](clusters/QUEUES.md)
- [Seguridad](security/README.md)
- [Observabilidad](observability/README.md)
- [Operación y recuperación](docs/FASE-8-RUNBOOKS.md)
- [Evidencia de la entrada HTTPS](docs/evidencias/P8.5-RETIRO-BALANCEADORES.md)


## Documentación completa

La documentación completa del proyecto se encuentra disponible en la [Wiki de GitHub](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/wiki), donde se explica el desarrollo de cada fase, la arquitectura implementada, las configuraciones, las pruebas realizadas y sus respectivas evidencias.

**[Consultar la Wiki del proyecto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/wiki)**

---

Proyecto desarrollado para la asignatura **Sistemas Distribuidos**, con énfasis en orquestación, comunicación entre servicios, disponibilidad, persistencia, automatización, seguridad y observabilidad.
