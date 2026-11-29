# Fase 8 · Runbooks de operación y cutover

Usar el contexto, namespace y CA del entorno objetivo. Registrar UTC, SHA
entregado, versión K3s y operador responsable. Guardar kubeconfigs,
credenciales, salidas crudas y respaldos fuera de Git. Para dev, las
comprobaciones permitidas durante una auditoría son de solo lectura.

## 1. Despliegue controlado

1. Confirmar contexto y namespace con `kubectl config get-contexts`;
   escribir el contexto explícito en cada comando. Registrar réplicas,
   revisiones de controllers y el UID, PV, clase y estado de cada PVC.
   Confirmar capacidad, copia recuperable, imágenes y versión de CRD.
2. Renderizar el overlay con Kustomize y pasar kubeconform. En una ventana
   de despliegue autorizada, inspeccionar el diff del servidor y detenerse
   ante cambios de clase o reemplazo de PVC, pérdida de labels PSA,
   Secrets en el diff o una réplica que no pueda ubicarse por topología.
3. En el destino autorizado, preparar namespace y Secrets externos, CSI e
   Ingress, CRD/controladores y datos. Esperar PVC y readiness de datos.
   Confirmar los Jobs idempotentes de inicialización y las colas antes
   del worker y la API. Después comprobar web, certificado y rutas.
4. Antes de promover, ejecutar el preflight de cinco lecturas y contrastar
   los PVC con la línea base. Verificar conteos/índices mediante lectura,
   consumidor por cola y ausencia de crecimiento sostenido de backlog.
   Registrar el RTO observado y criterios de aborto. Un 503 o pérdida de
   un consumidor detiene la promoción. [Guía Kubernetes](../clusters/README.md)

## 2. Rollback de aplicación o tráfico

- Si el fallo solo afecta al rollout, congelar promoción, identificar el
  último digest y configuración compatibles, y revisar si hubo cambio
  de esquema. En ventana autorizada restaurar la versión exacta de los
  manifiestos. Verificar disponibilidad, consumidores y vínculo de PVC.
  Los PVC y datos quedan fuera del rollback de imágenes.
- Si falla un canario de lectura, llevar a cero su peso después de
  confirmar que la ruta original está sana. Comprobar la ruta desde
  clientes y resolvers distintos, esperar cachés DNS y retener la entrada
  nueva mientras sigan llegando clientes.
- Si ya hubo escrituras en el destino, congelar productores y cambios
  de DNS. Registrar mensajes pendientes y escrituras aceptadas.
  Conciliar o replicar al origen y verificar conteos y marcadores antes
  de devolverle la escritura. Mantener un único escritor autorizado.
  Registrar quién aprobó el cambio y cuándo se recuperó el servicio.
- Reproducir la decisión de retorno sin tocar orígenes reales con
  `python3 docs/phase8-traffic-rehearsal.py --simulate-failure`.

## 3. Pérdida de nodo o disco

1. Distinguir fallo del API server, nodo `NotReady` y volumen sin acceso.
   Consultar nodos, eventos, pods, EndpointSlices y PVC/PV. Registrar la
   hora del último dato confirmado y conservar discos, PV y copias.
2. En dev, `local-path` liga todos los datos al único nodo. Si vuelve con
   su disco intacto, validar vinculación, identidad del volumen y datos
   antes de servir tráfico. Si falta el disco, recuperar en un destino
   aislado con PVC nuevos y restaurar desde una copia verificada.
3. En un laboratorio multinodo, comprobar primero quorum real de etcd
   y de cada motor. Mantener aislado el nodo perdido si existe riesgo
   de dos escritores. Verificar la reanexión CSI antes de promover.
   Si se perdió quorum, identificar el estado válido y seguir el
   procedimiento del operador o restaurar en un conjunto nuevo.
4. Cerrar con readiness, integridad SQL/MongoDB, topología RabbitMQ,
   estado de mensajes, caché reconstruida y RTO/RPO medidos. El RPO es
   la diferencia con la última escritura confirmada, no la antigüedad
   del contenedor. [Procedimiento de restauración de muestras](phase8-backup-restore.sh)

## 4. Backlog o DLQ

1. Capturar `messages_ready`, `messages_unacknowledged`, consumidores
   y dos muestras de ACK/tasa; separar trabajo, reintentos y DLQ.
   Consultar logs del worker por ID de evento y disponibilidad de
   MongoDB, Redis y SQL. Un contador acumulado por sí solo no da tasa.
2. Si falta un consumidor o los ACK se estancan, detener la promoción y
   coordinar la reparación de la dependencia. Mantener la DLQ intacta
   y revisar idempotencia, orden y compatibilidad del evento.
3. Solo en ventana autorizada, reinyectar un caso sintético o un mensaje
   aprobado con su identificador original. Confirmar publish y ACK,
   comprobar una sola persistencia y observar el drenaje antes de
   aumentar el ritmo. Conservar registros de fallos y escalamiento.
   [Contrato y alertas de colas](../clusters/QUEUES.md)

## 5. Incidente de seguridad

1. Registrar UTC, identidad y recurso afectado. Recopilar metadatos de
   eventos, logs y cambios Git en un directorio privado. Evitar cuerpos
   de Secrets, datos personales y comandos que los impriman.
2. Confirmar el alcance mediante `kubectl auth can-i` para las
   identidades implicadas, vigencia TLS y NetworkPolicies. Correlacionar
   con auditoría y Wazuh en entornos que los tengan activos.
3. Solicitar autorización antes de aislar identidades, rotar claves o
   revocar acceso. Preservar evidencia y mantener una ruta de recuperación.
   Restaurar el acceso mínimo y comprobar tanto el resultado permitido
   como el denegado. Registrar acciones, impacto y criterios de cierre.
   [Estado actual de seguridad](../security/README.md)

## DNS, sincronización y retiro de Compose

- Antes de aprobar un corte, confirmar DNS ponderado sin costo, TTL,
  A/AAAA, SNI, CA aceptada y alcance desde clientes fuera de la VM.
  Reducir TTL con antelación y medir expiración real por resolver.
  Ambos destinos deben soportar el mismo hostname y las mismas rutas.
  Los pesos observados dependen de las cachés de los resolvers.
- Definir origen de verdad para SQL y MongoDB. Comparar filas por clave
  estable y huella canónica, reseñas, índices y últimas escrituras.
  Designar un solo destino de escritura y un punto de reconciliación al
  congelar cambios. Redis se reconstruye. En RabbitMQ, migrar definiciones
  y verificar aparte el drenaje o el replay de mensajes pendientes.
- Tras el visto bueno, ejecutar 0 → 25 → 50 → 100 % en una ventana
  autorizada. Avanzar solo con gates de HTTPS, error/latencia, consumidores
  e integridad. Registrar transiciones y revocar la promoción si falla
  alguno. Mantener el origen apto para rollback durante la ventana
  acordada y al menos hasta confirmar la expiración de los TTL anteriores.
- Retirar HAProxy/Keepalived solo tras cero tráfico legado observado
  desde varios clientes, datos conciliados, backups retenidos y cierre
  del rollback. Desmontar por capa en un cambio aparte autorizado.

### Verificación previa al corte y autorización de retiro

La consulta de solo lectura del 29 de noviembre de 2026 encontró los
32 contenedores del proyecto Compose detenidos. Los contenedores de
`presentation-entry`, los balanceadores HAProxy y los pares Keepalived
seguían registrados. En la VM, `ss` mostró la entrada HTTPS de k3d solo
en `127.0.0.1:18083`. Traefik publicaba una dirección del puente Docker.
La observación corresponde a la captura anterior a la habilitación de la
entrada persistente. En una verificación posterior, Windows alcanzó la
entrada HTTPS mediante la red del laboratorio. HAProxy y Keepalived
seguían detenidos. [Verificación de la entrada](evidencias/P8.5-RETIRO-BALANCEADORES.md)

1. Desde clientes fuera de la VM, consultar los registros A/AAAA y los
   TTL desde los resolvers efectivamente usados. Confirmar a qué
   hostname, destino y puerto llega cada respuesta y verificar SNI,
   certificado y `/api/readyz`. Registrar propietario de DNS y acceso
   para revertir. Si el destino nuevo solo llega por loopback o por un
   puente Docker, detener el corte.
2. Comparar ambos destinos por separado con HTTPS, salud y lecturas
   canónicas. Verificar backups restaurables, identificar al escritor
   habilitado y registrar profundidad, confirmaciones y DLQ. Guardar los
   pesos iniciales y los destinos del DNS.
3. Tras autorización, mover los pesos por etapas y validar en cada una
   el porcentaje observado, disponibilidad, latencia, datos y colas.
   Ante pérdida de salud, incoherencia o ausencia de evidencias, detener
   la promoción y revertir los pesos. Si hubo escrituras, congelarlas y
   conciliar antes de devolver la escritura al origen.
4. Retener el camino legado durante la ventana de observación y hasta
   que expiren los TTL anteriores. Documentar cero tráfico a HAProxy y
   Keepalived para el catálogo, consumidores y dependencias por capa,
   copias disponibles y el último instante de posible reversión.
   Solicitar aprobación separada para retirar los servicios. No incluir
   bases de datos, PVC ni otros proyectos en el retiro.

### Evidencia de corte ponderado en laboratorio

La [ejecución 46237918105](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46237918105)
sirvió en paralelo la página del catálogo desde Compose y un Service de K3s.
Un CoreDNS autoritativo respondió consultas DNS nuevas para cada solicitud.
Con pesos de K3s de 0, 25, 50 y 100 %, más reversión, se observaron
0, 22,50, 48,12, 100 y 0 %. Las 395 lecturas devolvieron HTTP 200 y la
misma huella de contenido. El
[artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46237918105/artifacts/15300283319)
incluye las zonas, pesos, destinos DNS y resultados HTTP. Alcance de lectura
en un dominio privado del runner. El corte de usuarios y las escrituras del
entorno objetivo requieren su propia ventana.

## Evidencia exigida según el entorno

| Fase | Demostrable con la VM actual | Requiere entorno separado |
| --- | --- | --- |
| 1 | Terraform/OpenTofu, planes de salida locales y K3s operativo de un servidor. | Tres servidores, quorum etcd y pérdida controlada. Backend remoto con bloqueo requiere además un destino independiente. |
| 2 | Ingress/TLS, Services, NetworkPolicies, cuatro PVC y recuperación histórica con el mismo PV. Validación estática de HPA, PDB y overlays. | MetalLB con VIP externa, distribución, escalado/evicción, CSI replicado y operadores de datos. |
| 8 | Recuperación de pod y restores de muestra históricos, preflight actual, pruebas PromQL controladas y simulación reproducible de canario y rollback. | Chaos Mesh o Litmus, pérdida de nodo, reanexión CSI, restauración integral independiente, SLO sobre tráfico representativo y corte DNS. |

### Ensayos de resiliencia para el laboratorio

Antes de cada ensayo, fijar una copia externa, tres nodos operativos,
sincronización de reloj, prueba HTTP no mutante y colector con ventanas SLO.
Usar un único fallo por vez, capturar UTC, métricas y estado antes y
después. Finalizar si falta quorum o una segunda réplica queda degradada.

| Ensayo | Inyección en laboratorio autorizado | Aserciones y evidencia |
| --- | --- | --- |
| Pod web/API | Seleccionar una única réplica Ready en el namespace del laboratorio, con al menos otra réplica Ready. Inyectar pérdida de pod con Chaos Mesh o Litmus durante una ventana acotada. | Continuidad HTTP, latencia p95, eventos, nueva réplica y tiempo de recuperación. |
| Nodo con datos | Seleccionar un nodo sin otros fallos, con quorum y CSI comprobados; simular pérdida de ese nodo, de forma reversible. | API server disponible, reanexión o quorum de cada motor, clasificación de errores y RTO/RPO. Comparar PVC y registros canónicos. |
| Cola persistente | Seleccionar un único broker cuando la cola tenga tres miembros sincronizados. | Confirmación de publicación y ACK de un mensaje sintético, idempotencia, retorno del miembro y profundidad/drenaje. |

La [plantilla PodChaos](phase8-podchaos.yaml.example) selecciona una sola
réplica web del namespace exclusivo de laboratorio con una etiqueta de
participación explícita. Antes de aplicarla, validar el contexto aislado,
la CRD y el conjunto seleccionado y comprobar que queden al menos dos
réplicas web Ready. Registrar UID y T0; observar la nueva réplica y
retirar el experimento al terminar la observación.
[Documentación PodChaos](https://chaos-mesh.org/docs/simulate-pod-chaos-on-kubernetes/)

Para medir bajo carga, preparar la variante acotada del plan JMeter ya
existente:

```bash
python3 docs/phase8-resilience-slo.py prepare "$RUNNER_TEMP/resilience.jmx"
jmeter -n -t "$RUNNER_TEMP/resilience.jmx" -Jport=18084 \
  -Jjmeter.save.saveservice.output_format=csv \
  -Jjmeter.save.saveservice.timestamp_format=ms \
  -Jjmeter.save.saveservice.print_field_names=true -l "$RUNNER_TEMP/resilience.jtl"
```

El puerto debe apuntar a una entrada estable del laboratorio que siga
accesible al perder el nodo elegido. Registrar en UTC (epoch en ms) tres
ventanas sin solapamiento: baseline, PodChaos y caída de nodo. Ejecutar un
solo fallo a la vez, conservar evidencia del mecanismo de inyección y
confirmar la recuperación antes de empezar el siguiente ensayo.

```bash
python3 docs/phase8-resilience-slo.py report "$RUNNER_TEMP/resilience.jtl" \
  --baseline "$BASE_START_MS" "$BASE_END_MS" \
  --pod "$POD_START_MS" "$POD_END_MS" \
  --node "$NODE_START_MS" "$NODE_END_MS"
```

El informe exige 100 muestras como mínimo en cada ventana, cuenta los
errores de transporte como indisponibilidad desde el cliente y compara
los resultados con los umbrales de disponibilidad y latencia. Conservar
el CSV, el informe y los eventos del ensayo junto con el SHA de la corrida.

#### Ejecución automatizada de P8.2

El [workflow K3s](../.github/workflows/k3s-ha-lab.yml) ofrece el escenario
manual `resilience`. Usa el endpoint real `/api/products/cheapest` y
el esquema de catálogo de MariaDB. La entrada NodePort y el SQL se
mantienen en un nodo sano. RabbitMQ usa tres brokers con PVC
`local-path`, con una cola quorum para verificar mensajes confirmados.

JMeter carga continuamente las cinco ventanas: línea base, fallo de
Pod, después del Pod, fallo y recuperación del nodo, y después del nodo.
PodChaos elimina una réplica concreta de la API. Chaosd envía SIGKILL a
K3s dentro del namespace de PID de un único nodo k3d. El ensayo requiere
verificar que el contenedor del nodo se detuvo y que Kubernetes perdió
su condición Ready. Luego comprueba el retorno del nodo y el quorum.
Tras medir carga, reinicia MariaDB en su mismo PVC y compara la respuesta
canónica. El artefacto `k3s-ha-<run>-<intento>` guarda el JTL, el informe
SLO, pruebas de inyección y recuperación, datos comparados, mensajes
confirmados y vínculos PVC/PV.

Este escenario cubre el catálogo SQL y un broker que pierde su nodo.
La clase local conserva los datos en el mismo nodo. MongoDB, Redis,
el worker y la reanexión CSI entre nodos quedan fuera de esta corrida.

Los objetivos vigentes son **99 % de disponibilidad** y **95 % de
solicitudes de API en 250 ms o menos**, en 30 días. Evaluar los
numeradores y denominadores por ventana con las reglas del proyecto.
La sonda `/api/readyz` queda excluida de ese SLO y los 503 de caché
fría sí cuentan. Registrar resultados del ensayo con su duración y
volumen. El cumplimiento mensual requiere observación de treinta días.

## Evidencia nueva · 25 de noviembre de 2026

```bash
python3 docs/phase8-preflight.py --context k3d-parcial3-dev   --kubeconfig "$kubeconfig_dev" --ca "$catalog_dev_ca"
python3 docs/phase8-traffic-rehearsal.py --simulate-failure
(cd observability && promtool test rules alerts.test.yaml)
```

- **Despliegue, lectura real.** Cinco respuestas HTTPS 200, p95 de
  55,8 ms para readiness, siete controladores con todas las réplicas
  esperadas y cuatro PVC `Bound` con los mismos UID y PV antes/después.
  El p95 de cinco sondas describe la muestra, con un alcance distinto
  de las métricas de aplicación del SLO.
- **Rollback simulado.** Al 50 % Kubernetes devolvió dos 503 sintéticos.
  Tras volver a 0 %, las cuatro respuestas fueron 200 del origen
  simulado. La variante usa exclusivamente un listener local y
  respuestas sintéticas; el ensayo paralelo anterior conserva su
  propia evidencia histórica.
- **Pérdida de nodo, validación de insumos.** Los cuatro respaldos de
  muestra fuera de Git coincidieron con su SHA-256 histórico y
  conservaban permisos privados. Se comprobó integridad gzip/cabecera
  MongoDB, cabecera RDB y topología JSON RabbitMQ de 13 colas, dos
  exchanges y cinco bindings. Se mantienen como evidencia previa las
  restauraciones realizadas. El ensayo posterior en un runner verificó la
  pérdida y recuperación de un nodo bajo carga.
  [Resultados del ensayo](EVIDENCIA-RECONCILIACION.md#resiliencia-en-el-runner-de-entrega)
- **Backlog e incidente, lectura real.** `reviews.created` y
  `catalog.events` tenían un consumidor cada una, cero listos y cero
  sin ACK. `reviews.dlq` conservaba dos mensajes. La identidad del
  catálogo recibió denegación al leer Secrets y abrir `pods/exec`.
- **SLO, datos controlados.** `promtool` detectó quema por latencia
  con respuestas 2xx, confirmó recuperación y comprobó que las
  métricas ausentes no generan una proporción de SLO.
