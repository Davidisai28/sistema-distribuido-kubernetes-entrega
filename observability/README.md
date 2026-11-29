# Fase 6 · Observabilidad del sistema distribuido

El chart Helm de este directorio instala un Collector por nodo y un Collector
gateway. Los agentes aceptan OTLP, recogen logs CRI de los namespaces del
parcial y consultan las métricas de Kubelet. El gateway recibe la telemetría
de los agentes, descubre los endpoints Prometheus de RabbitMQ y exporta
trazas a Tempo, métricas a Mimir y logs a Loki. Grafana provisiona fuentes,
dashboards y acceso a Alertmanager. Los backends usan PVC locales y una réplica
por componente. Es un perfil de integración en una VM.

El navegador envía sus spans por `POST /otlp/v1/traces` en el mismo origen.
Nginx limita ese endpoint y continúa `traceparent` hacia la API. La API y el
worker usan OpenTelemetry, incluidos los reintentos de RabbitMQ, y escriben
logs JSON con IDs de traza cuando hay contexto activo. La cabecera histórica
`X-Request-Trace` sigue disponible para el Observatorio 995 de Compose.

## Validación local

```bash
npm --prefix application ci
npm --prefix application run lint
npm --prefix application test
npm --prefix web ci
npm --prefix web run build
bash observability/validate.sh
promtool check rules observability/chart/config/*.rules.yaml
promtool test rules observability/alerts.test.yaml
```

Con `otelcol-contrib` 0.140.1, el agente puede validarse fuera de Kubernetes
sobrescribiendo la autenticación de Kubelet solo para la prueba offline.

```bash
K8S_NODE_NAME=localhost K8S_NODE_IP=127.0.0.1 \
  KUBELET_CA_FILE=/etc/ssl/certs/ca-certificates.crt otelcol-contrib validate \
  --config observability/chart/config/agent.yaml --set=receivers.kubeletstats.auth_type=none
otelcol-contrib validate --config observability/chart/config/gateway.yaml
```

## Despliegue manual cuando haya capacidad

Antes de crear recursos, revisa RAM, disco, contenedores, montajes y puertos.
Usa el contexto explícito del clúster de prueba descrito en
[clusters/README.md](../clusters/README.md), una StorageClass local y el
namespace `observability`. Crea allí un Secret `grafana-admin` con la clave
`password` mediante un archivo local protegido. El chart deja los servicios
en ClusterIP. El despliegue es directo con Helm y Kustomize.

```bash
kubectl --context k3d-parcial3-k8s-dev apply -f observability/namespace.yaml
helm upgrade --install parcial3-observability observability/chart \
  --namespace observability --kube-context k3d-parcial3-k8s-dev
kubectl --context k3d-parcial3-k8s-dev -n observability port-forward svc/grafana 13000:3000
```

Para una prueba gradual, Helm permite desactivar componentes con
`--set components.<nombre>.enabled=false`. Los exportadores correspondientes
reintentarán mientras el backend quede desactivado. Los límites del chart
totalizan cerca de 2.5 GiB en un nodo, más el plano de control y las cargas de
aplicación y datos. Los PVC solicitados suman 7 GiB. Usa primero validación
estática y pruebas aisladas si la actividad de la VM limita esos recursos.

## Indicadores y alertas

La API mide tasa, errores y duración por ruta normalizada. Los dashboards
incluyen resultados de caché, outcomes y duración del worker, miembros y
estado de Galera, colas RabbitMQ y uso de CPU y memoria. Alertmanager conserva
los avisos localmente para consultarlos en Grafana. El receptor por defecto
queda sin destino externo.

El Worker registra la antigüedad de las entregas válidas en
`catalog_worker_message_age`, por cola. Incluye las esperas de
reintento porque se mide desde la creación del evento. Para colas sin
entregas, consulta también profundidad y número de consumidores.

```promql
histogram_quantile(0.95, sum by (queue, le) (rate(catalog_worker_message_age_bucket[5m])))
```

| SLO en 30 días | Indicador | Presupuesto |
| --- | --- | --- |
| Disponibilidad del 99 % | Proporción de solicitudes de la API sin respuesta 5xx | 1 % |
| Latencia inferior o igual a 250 ms en el 95 % de solicitudes | Bucket acumulado de 250 ms del histograma HTTP | 5 % |

Los probes se excluyen. Los 503 de caché fría cuentan en disponibilidad.
Las reglas comparan ventanas simultáneas de 5 min y 1 h, y de 30 min y 6 h,
con tasas de consumo del presupuesto de 14.4× y 6×. La ausencia de tráfico
se muestra como ausencia de datos. Nagios conserva los chequeos externos
de indisponibilidad total.

El [ejemplo de Nagios](../nagios/kubernetes-external.cfg.example) incluye la
web, la disponibilidad de la API de catálogo, el puerto del API server y
una comprobación de vigencia TLS para habilitar cuando exista el Ingress TLS.
Adapta la IP, el nombre DNS y los puertos desde el monitor externo.

Para cerrar la verificación real, prueba una reseña y verifica su traza
del navegador al worker, correlación Loki–Tempo, series y reglas en Mimir,
scrape de RabbitMQ, acceso del agente a Kubelet y alertas con carga o error
inducido en el entorno de prueba. El chart no configura notificaciones externas.

### RED de Web y saturación

El gateway deriva tasa, errores y duración de spans de servidor de
Nginx y spans cliente del navegador. El conector agrupa por servicio;
omite el nombre del span para evitar una serie por URL. El navegador
usa el SDK web existente y propaga W3C trace context a Nginx. La sonda
`/healthz` de Nginx queda fuera de las trazas.

Kubeletstats usa `/stats/summary` y obtiene capacidad por la API de
Kubernetes con la cuenta existente. El panel de pods mide su fracción de
la capacidad del nodo. La alerta evalúa presión de memoria del nodo.
El agente conserva `nodes/stats` y no recibe `nodes/proxy`.

Mimir recibe estas señales por OTLP y conserva los nombres sin sufijos
de unidad ni `_total`. Los buckets de los histogramas mantienen
`_bucket`. Las reglas usan esa misma convención.

## Verificación ligera con RabbitMQ real

En `parcial3-dev`, ejecutar el smoke desde la máquina que tiene acceso al
contexto. Requiere PyYAML, kubectl y binarios locales de Prometheus y
Alertmanager. Con las dependencias Node ya instaladas, el argumento
`--collector` añade el envío real OTLP mediante el SDK del proyecto.

```bash
python3 observability/smoke-rabbitmq.py \
  --context k3d-parcial3-dev --kubeconfig "$kubeconfig_dev" \
  --prometheus /ruta/prometheus --alertmanager /ruta/alertmanager \
  --collector /ruta/otelcol-contrib
```

El smoke abre un port-forward de loopback para consultar únicamente las
métricas del broker. Prometheus y Alertmanager usan puertos de loopback y
estado temporal. Reutiliza el endpoint, las familias de métricas y las
reglas del chart. Si la DLQ está vacía, informa el resultado del scrape y
termina sin publicar mensajes. Con Collector, usa el gateway real con
destinos debug, y un servidor HTTP efímero emite spans de publicación y
consumo con una entrega simulada. Los IDs de traza en los logs de ambas
operaciones deben coincidir.

El 25 de noviembre, Prometheus 2.45.3 leyó dos mensajes listos en
`reviews.dlq` y Alertmanager 0.28.1 recibió la alerta activa
`RabbitMQDeadLetterQueueNotEmpty`. Las cuatro consultas de RabbitMQ del
dashboard devolvieron datos reales: ocho series de profundidad, 26 sin
ACK, una de tasa de ACK y cuatro de DLQ. Se mantuvo el vhost en las
leyendas para distinguir el broker de trabajo del vhost de restauración.

El Collector 0.140.1 recibió la misma traza HTTP y de
publicación/consumo, métricas de API y worker por OTLP y el scrape real
de RabbitMQ. Los logs JSON HTTP y del worker coincidieron en el ID de
traza. El agente y el gateway del chart pasaron `otelcol-contrib
validate`. Este ensayo inicial utilizó un exportador de depuración.
La verificación posterior en la VM consultó Loki, Tempo y Mimir, comprobó
paneles de Grafana y registró una traza que enlazó navegador, Nginx, API,
RabbitMQ y worker. [Evidencia de observabilidad en la VM](../docs/EVIDENCIA-RECONCILIACION.md#observabilidad-de-la-vm)

Desde el host de la VM, los plugins de Nagios confirmaron HTTP 401
para la web protegida, HTTP 200 para `/api/readyz`, TCP 18443 accesible
y certificado vigente, con expiración el 23 de febrero de 2027. Curl
confirmó también la CA y el hostname. El ejemplo incluye los cuatro
chequeos. Una verificación posterior confirmó la programación de los
chequeos HTTPS, vigencia TLS y alcance TCP del API server en Nagios Core.
[Resultados del monitor externo](../docs/EVIDENCIA-RECONCILIACION.md#nagios-externo)

## Nagios externo para k3d

El monitor `parcial3-nagios-external` corre Nagios Core en Docker fuera de
Kubernetes, con red del host y sin interfaz web. Usa los puertos de loopback
que ya publica k3d. Los chequeos cubren HTTPS del catálogo, vigencia del
certificado del Ingress y conectividad TCP al API server. Los objetos están
en `nagios/kubernetes-external-core-objects.cfg`. Desde la raíz del repo:

```bash
image=$(docker image inspect jasonrivers/nagios:latest --format '{{.Id}}')
docker run -d --name parcial3-nagios-external --restart unless-stopped \
  --pull=never --network host --read-only --cap-drop ALL \
  --security-opt no-new-privileges --memory 64m --cpus 0.15 --pids-limit 32 \
  --tmpfs /tmp:rw,nosuid,nodev,size=8m,mode=1777 --user nagios \
  --mount "type=bind,source=$PWD/nagios/kubernetes-external-core.cfg,target=/config/nagios.cfg,readonly" \
  --mount "type=bind,source=$PWD/nagios/kubernetes-external-core-objects.cfg,target=/config/objects.cfg,readonly" \
  --entrypoint /opt/nagios/bin/nagios "$image" /config/nagios.cfg
docker logs parcial3-nagios-external
```

Nagios guarda el estado en `/tmp/nagios-status.dat` dentro del contenedor.
Un servicio comprobado tiene `last_check` distinto de cero, salida del
plugin y `current_state=0` cuando está OK. Los chequeos tienen un intervalo
de dos minutos.
