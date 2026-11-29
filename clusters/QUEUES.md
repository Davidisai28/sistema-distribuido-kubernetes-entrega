# Fase 3 · RabbitMQ y worker

El [Cluster Operator v2.19.0](https://github.com/rabbitmq/cluster-operator/releases/tag/v2.19.0)
debe estar instalado en el clúster de prueba y su CRD `rabbitmqclusters.rabbitmq.com`
debe estar establecida antes de aplicar los overlays. RabbitMQ usa un Service
interno y un PVC por nodo. El Job `rabbitmq-init` usa el Secret administrativo
generado `rabbitmq-default-user` para crear la identidad de aplicación
`catalog-workload`, cuyas credenciales se entregan en `catalog-broker-identity`.
La API
y el worker usan imágenes locales independientes. El worker ejecuta
`node worker/index.js` en un Deployment independiente con sus propios probes.

`dev` usa un nodo RabbitMQ y un worker. `prod` configura tres nodos RabbitMQ en
hosts distintos, dos workers y reconciliación de membresía de quorum hacia tres
nodos. Antes de probar tolerancia a fallos, verifica tres miembros en cada cola.
El perfil de un nodo sirve para verificar el flujo y la persistencia local.
Para el entorno de integración se usa el usuario generado por el operador.

## Contrato de eventos

El exchange `parcial3.events` enruta por tipo. Cada mensaje JSON lleva
`version: 1`, `id`, `type`, `createdAt` (ISO 8601) y `data`. El validador
del worker vive en `application/events.js`.

| Tipo | Campos en `data` | Cola | Resultado |
| --- | --- | --- | --- |
| `reviews.created` | `sku`, `reviewer`, `rating`, `comment` | `reviews.created` | Escribe en MongoDB con confirmación de mayoría |
| `catalog.changed` | `scope: products.cheapest` | `catalog.events` | Invalida las claves de catálogo afectadas en Redis |
| `catalog.refresh` | `scope: products.cheapest` | `catalog.events` | Solo el consumidor activo consulta MariaDB si aún falta la caché |

Las colas de trabajo, reintentos y DLQ son durables y de tipo quorum.
La API espera confirmación de mensajes persistentes con enrutamiento obligatorio.
El worker confirma el consumo después de guardar o de recibir confirmación de la
publicación al siguiente escalón. Los reintentos usan TTL de 5, 30 y 120 segundos.
Los mensajes inválidos o agotados pasan a `reviews.dlq` o `catalog.dlq` mediante
`parcial3.dead`. RabbitMQ también limita las redeliveries repetidas. Se permiten
entregas duplicadas, por ejemplo si se pierde la conexión después de confirmar
una escritura y antes del ack.

## API e interfaz

- `POST /api/products/{sku}/reviews` exige `Idempotency-Key` en modo RabbitMQ.
  Tras el confirm devuelve `202`, un ID estable por SKU y clave, y `Location`.
  Reutiliza la misma clave con el mismo cuerpo al reintentar. Si se reutiliza con
  otro contenido, se conserva la primera escritura que llegue a MongoDB.
  El GET de `Location` devuelve `200 processed` cuando la reseña es visible y
  `404 not_found` si aún no aparece. Una reseña en DLQ requiere intervención.
- `POST /api/cache/clear` devuelve `202` en modo RabbitMQ. La carga inicial
  del catálogo también publica `catalog.changed`. Los importadores externos
  deben solicitar la invalidación después de confirmar sus cambios en SQL.
- En un fallo de caché con Redis disponible, una concesión distribuida por clave
  agrupa solicitudes y la API responde `503 warming` con `Retry-After: 1`.
  La interfaz reintenta y, para reseñas, muestra el estado de procesamiento.
  Durante una caída de Redis la API conserva la lectura SQL y agrupa consultas
  simultáneas dentro de cada instancia.
- Fuera de Kubernetes, `AMQP_URL` o `AMQP_HOST` con `AMQP_USER` y
  `AMQP_PASSWORD` activan el flujo asíncrono. El Compose anterior puede seguir
  usando escrituras síncronas si se ejecuta sin estas variables.

## Validación y métricas

`npm --prefix application ci` instala las dependencias y
`npm --prefix application test` ejecuta las pruebas aisladas sin servicios
externos. Ejecuta `bash clusters/validate.sh` para validar los manifiestos.

Las configuraciones en `monitoring/` se incorporan a Prometheus como un
`scrape_config` y un archivo de reglas. El scrape usa el endpoint detallado de
cada nodo RabbitMQ, y las reglas alertan por profundidad, tiempo estimado de
drenaje y mensajes en DLQ. En dev se comprobó el scrape del broker y
Alertmanager recibió la alerta de DLQ. Las reglas de profundidad y lag se
verificaron con series controladas. [Prueba de integración](../observability/README.md#verificación-ligera-con-rabbitmq-real)

En un entorno aislado, comprueba un POST con MongoDB temporalmente inaccesible,
el guardado de una única reseña tras reenviar la misma clave, el redrive de
reintentos, un mensaje inválido en DLQ y lecturas concurrentes con caché fría.
Comprueba también los PVC, la membresía y una pérdida de nodo RabbitMQ en
`prod` antes de atribuirle tolerancia a fallos.

### Evidencia reproducible de calentamiento y alertas

`npm test --prefix application` ejecuta el entry point HTTP en loopback
con ocho solicitudes simultáneas y dependencias en memoria. Deben
responder 503 con `Retry-After: 1` y publicar un único evento. El handler
real del worker procesa el evento y su duplicado con una sola llamada
al adaptador SQL; la siguiente lectura HTTP devuelve 200. El diagnóstico
imprime el tiempo de recuperación de la prueba. La integración anterior
demostró 503 → 200 con el broker real; esta prueba acota llamadas SQL
y concurrencia en un entorno controlado.
[Integración en dev](../docs/FASE-8-RABBITMQ.md)

El 25 de noviembre el endpoint detallado del broker real devolvió HTTP
200. En el vhost `/`, las dos colas de trabajo tenían cero mensajes
listos y sin ACK pendiente, el contador acumulado de ACK de
`catalog.events` era 2 y `reviews.dlq` conservaba dos mensajes.
Un contador acumulado en una sola muestra no proporciona una tasa.
`promtool test rules alerts.test.yaml` desde `observability/` comprueba
agregación, backlog, caudal suficiente, ACK ausente, DLQ y recuperación
con series controladas. En el ensayo con el broker real, Alertmanager
recibió `RabbitMQDeadLetterQueueNotEmpty`.

El catálogo tiene siembra SQL durante inicialización. La API no tiene
un flujo transaccional de edición de productos. `POST /api/cache/clear`
es el punto explícito de invalidación. Cuando exista un escritor de
catálogo, registrar el evento en un outbox dentro de su transacción y
publicarlo con confirmación tras el commit. La siembra y el arranque
del catálogo conservan su comportamiento actual.

En el laboratorio de tres brokers, comprobar la membresía de las colas
quorum antes del fallo. En una ventana autorizada, perder un miembro y
verificar publicación confirmada, consumo idempotente, retorno del
miembro y métricas de backlog. Los ensayos documentados de reintento
y recuperación del worker en dev cubren una réplica.

### P3.1 · Laboratorio automatizado de tres brokers

El escenario `rabbitmq` del [workflow K3s](../.github/workflows/k3s-ha-lab.yml)
instala el operador v2.19.0 y aplica el RabbitmqCluster renderizado de prod
en un clúster desechable de tres nodos. Usa tres PV `local-path` ligados
a sus nodos. La cola durable de prueba usa AMQP y el motor RabbitMQ real.

La prueba exige tres votantes en línea, confirma un mensaje persistente,
cordona el nodo del líder y borra su Pod. Con dos brokers verifica la
elección, recupera el cuerpo original y confirma un segundo mensaje.
Al quitar el cordón exige tres miembros en línea, consume el segundo
mensaje y verifica el UID nuevo del Pod con los mismos PVC y PV. Los
artefactos incluyen snapshots de Kubernetes, estado de quorum y resultados
de publicación y consumo.

En la ejecución 46222266727, la cola quorum pasó de tres miembros en
línea a dos y volvió a tres. El broker 1 tomó el liderazgo del broker 0.
El ensayo recuperó ambos mensajes confirmados y conservó los tres vínculos
PVC/PV tras reemplazar el Pod del broker 0. El alcance es pérdida de un
broker y reemplazo sobre su PV `local-path`. La reanexión entre nodos con
Longhorn corresponde a la prueba de almacenamiento replicado.
[Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46222266727) ·
[Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46222266727/artifacts/15294468276)
