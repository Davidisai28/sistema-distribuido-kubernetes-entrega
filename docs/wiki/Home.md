# Parcial 3 · Migración a Kubernetes

El catálogo de productos y reseñas migra de Docker Compose a K3s. El trabajo documenta el flujo HTTP, el procesamiento asíncrono y la recuperación de los datos frente a fallos. La [arquitectura de tres capas](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/README.md#arquitectura-de-tres-capas) reúne presentación Nginx/Traefik, aplicación Node.js/RabbitMQ y almacenamiento Galera, MongoDB y Redis.

La VM conserva Compose en paralelo con `parcial3-dev`, un K3s de un nodo y PVC locales. Los manifiestos de producción son el diseño objetivo. Los jobs de GitHub Actions crean laboratorios temporales para ensayar el comportamiento multinodo y se identifican por sus enlaces de ejecución.

| Fase | Documentación |
| --- | --- |
| 0 | [Imágenes y configuración](Fase-0.md) |
| 1 | [Terraform, K3s y etcd](Fase-1.md) |
| 2 | [Cargas, red y persistencia](Fase-2.md) |
| 3 | [RabbitMQ y procesamiento asíncrono](Fase-3.md) |
| 4 | [CI, Terraform y cadena de suministro](Fase-4.md) |
| 5 | [Alcance de la exención de FluxCD](Fase-5.md) |
| 6 | [OpenTelemetry, LGTM y SLO](Fase-6.md) |
| 7 | [Seguridad y Wazuh](Fase-7.md) |
| 8 | [Migración, resiliencia y recuperación](Fase-8.md) |

[Plan oficial](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md) · [Matriz y evidencias](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/docs/FASE-8-REPORTE-FINAL.md) · [GitHub Actions](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions)
