# Fase 3 · RabbitMQ y procesamiento asíncrono

La API valida la reseña, acepta con HTTP 202 y publica el evento. El worker procesa con idempotencia, persiste en MongoDB y confirma la entrega. La topología versionada declara intercambios, colas quorum durables, reintentos de 5, 30 y 120 segundos y DLQ. [Configuración y contratos](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/clusters/QUEUES.md)

En dev se comprobó el flujo HTTP 202 → ACK → persistencia y el manejo de duplicados y DLQ. La recuperación del PVC se verificó tras reiniciar el broker. El quórum de tres brokers y la continuidad tras perder un líder corresponden a ensayos aislados; consulta versiones y almacenamiento antes de extrapolar esos resultados. [Evidencia de reseñas y colas](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/docs/FASE-8-RABBITMQ.md)

Para un backlog, revisa profundidad, antigüedad, consumidores y errores del worker. Confirma salud de los destinos de datos antes de reinyectar y usa claves de idempotencia. Las alertas versionadas cubren profundidad, lag y DLQ. [Runbook de colas](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/docs/FASE-8-RUNBOOKS.md#4-backlog-o-dlq) · [Reglas de observabilidad](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/observability/README.md)
