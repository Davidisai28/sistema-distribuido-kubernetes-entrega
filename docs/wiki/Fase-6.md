# Fase 6 · OpenTelemetry, LGTM y SLO

El navegador envía OTLP por el mismo origen. Nginx continúa `traceparent`; la API propaga contexto al worker en encabezados AMQP. El chart Helm declara un Collector por nodo para OTLP, logs CRI y métricas de Kubelet, y un gateway para enviar señales a los backends.

```mermaid
flowchart LR
    A[Navegador, API y worker] --> O[Collector agente]
    K[Kubelet y logs CRI] --> O
    O --> G[Collector gateway]
    G --> T[Tempo · trazas]
    G --> M[Mimir · métricas]
    G --> L[Loki · logs]
    T --> F[Grafana]
    M --> F
    L --> F
```

Los dashboards cubren tasas, errores y duración, caché, Galera, RabbitMQ y saturación. Los objetivos a 30 días son disponibilidad del 99 % y latencia de hasta 250 ms para el 95 % de solicitudes. Alertmanager conserva avisos locales. Nagios mantiene el rol externo y dispone de ejemplos para los chequeos Kubernetes.

Valida con `bash observability/validate.sh` y `promtool test rules observability/alerts.test.yaml`. El chart describe un perfil de integración con una réplica por backend y PVC locales. Los resultados de reglas y pruebas controladas no establecen un SLO medido durante 30 días en la VM. [Chart, PromQL y procedimiento](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/observability/README.md) · [Evidencias de observabilidad](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/tree/main/evidencias/observabilidad)
