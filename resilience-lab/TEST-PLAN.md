# Plan de pruebas de resiliencia, alta disponibilidad y rendimiento

El plan describe escenarios de prueba para el entorno original de Docker
Compose `distributed-three-tier` y herramientas aplicables a cada caso.
El laboratorio incluye ab, Siege, JMeter y fallos de contenedores con
Chaos Monkey. Las tablas describen criterios de prueba y resultados
esperados. Los resultados del ensayo posterior en Kubernetes se registran
por separado. [Evidencia de resiliencia en Kubernetes](../docs/EVIDENCIA-RECONCILIACION.md#resiliencia-en-el-runner-de-entrega)

## 1. Línea base y comprobaciones funcionales antes de inyectar fallos

- Comprobar las tres capas: backends HAProxy en estado UP, `/api/health` con respuesta correcta, Galera con `wsrep_cluster_size=3` y VIP en sus primarios.
- Comprobar rotación round-robin mediante las cabeceras `X-Web-Node` y `X-Presentation-LB` entre web1, web2 y web3.
- Comprobar que una escritura en un nodo Galera se lee en los demás y que los aciertos y fallos de caché producen el resultado previsto.

## 2. Pruebas de rendimiento

| Prueba | Objetivo | Herramienta |
|---|---|---|
| Smoke | Comprobar el recorrido con uno a cinco usuarios | ab, JMeter |
| Load | Mantener el tráfico previsto durante 10 a 30 minutos | JMeter, Siege |
| Stress | Aumentar la carga hasta detectar errores o latencia e identificar el primer cuello de botella | ab, JMeter |
| Spike | Pasar de 5 a 300 usuarios en segundos y observar la recuperación | JMeter |
| Soak | Mantener carga moderada durante horas para detectar fugas o agotamiento de conexiones | JMeter |
| Efecto de la caché | Comparar la latencia con caché fría y caliente. `POST /api/cache/clear` invalida la caché del catálogo y permite iniciar la primera medición con caché fría. | JMeter |
| Capacidad por capa | Probar directamente web, API y base de datos para localizar el cuello de botella | ab |

Registrar p50, p95, p99, caudal, tasa de errores, CPU y memoria por
contenedor mediante `docker stats` o cAdvisor. El plan propone objetivos
de referencia como p95 < 200 ms y disponibilidad de al menos 99,9 %.

### Ensayo de rendimiento en `parcial3-dev`

El [ejecutor de rendimiento](../docs/k8s-performance.py) adapta el
[JMX de carga del Parcial 2](../evidencias/jmeter/load/P2-LOAD-JMETER-01.jmx)
para medir `GET /api/products/cheapest`. La aserción exige HTTP 200. Se
utilizan conexiones persistentes y una pausa de 1 s por petición e hilo.
Un túnel local hacia `svc/web:8080` dirige las solicitudes a un pod web.
La ruta incluye web y API, con acceso directo al Service que evita el
Ingress, TLS y la autenticación. El estado de la caché influye en el
recorrido interno de la consulta.

| Etapa | Hilos | Rampa | Duración total |
| --- | ---: | ---: | ---: |
| Inicial | 1 | 1 s | 20 s |
| Intermedia | 3 | 5 s | 30 s |
| Máxima | 5 | 5 s | 60 s |

Se dejan 15 s entre etapas y se incluyen las rampas en las estadísticas.
El ejecutor comprueba `/api/readyz` antes de generar tráfico. JMeter
detiene la etapa ante el primer fallo, sin seguir redirecciones y con
tiempos máximos de 3 s para conexión y lectura. Se controlan la carga de
la VM, la memoria disponible y las métricas de `kubectl top` antes y
después de las etapas, y cada 5 s durante cada una. La ejecución se
interrumpe si la carga media de un minuto alcanza 0,8 por CPU, queda
menos de 1 GiB de memoria disponible, algún nodo alcanza 80 % de CPU o
memoria, o falla la recolección de métricas. Estos umbrales protegen la
VM compartida. Ctrl+C detiene el generador y cierra el túnel local.

Para ejecutar el ensayo desde la raíz del repositorio se requiere una VM
Linux estable, Java, JMeter 5.6.3, Python 3, `kubectl`, acceso al contexto
`k3d-parcial3-dev` y la Metrics API disponible.

```bash
python3 docs/k8s-performance.py --run
```

El ejecutor imprime la ruta de evidencias. En cada etapa se guardan el
JMX efectivo, el JTL, los logs y `summary.json`. El archivo
`resources.log` registra muestras con marca de tiempo y métricas de CPU
y memoria de nodos y contenedores. Para conservar evidencias se pueden
copiar los archivos seleccionados a `evidencias/rendimiento/kubernetes/`.
Se registran fecha UTC, commit, imágenes, nodos, réplicas, recursos y
procesos concurrentes, ubicación del generador, versión de JMeter, estado
de los datos y de la caché, picos observados y ruta de evidencias. Las
etapas interrumpidas se identifican como parciales y se anota su causa.

Los percentiles p50, p95 y p99 utilizan el tiempo total `elapsed` por
solicitud y se calculan por rango más cercano. Con pocas muestras, p99
puede coincidir con el máximo. El caudal se calcula dividiendo las
muestras por el tiempo entre el primer inicio y el último fin. La tasa
de errores incluye las muestras fallidas y las respuestas distintas de
HTTP 200. Se descarta un registro final incompleto al procesar un JTL
interrumpido. El recálculo local se realiza sobre el archivo existente,
sin generar tráfico.

```bash
python3 docs/k8s-performance.py --summarize-jtl evidencias/jmeter/load/resultados.jtl
```

#### Comparabilidad con el Parcial 2

El [JTL histórico](../evidencias/jmeter/load/resultados.jtl) corresponde
a una prueba de 5 hilos, 5 s de rampa y 600 s a través de la entrada del
Parcial 2. Su recálculo produjo 2965 muestras, 0 % de errores, 4,95 req/s
y valores p50, p95 y p99 de 6, 12 y 18 ms, respectivamente. La etapa
máxima de `parcial3-dev` está definida para 60 s mediante port-forward.
Las series de [umbral y spike](../evidencias/rendimiento/) documentan
saturación y recuperación con ApacheBench y otros perfiles de concurrencia.

Para calcular diferencias se requiere una ejecución equivalente en el
endpoint, las aserciones, la herramienta y su versión, los hilos, la
rampa, la duración, las pausas, la ruta de entrada, los tiempos máximos,
las redirecciones, los datos, la caché, los recursos y la ubicación del
generador. Ambos JTL se recalculan con el mismo método. En CPU y memoria se
registra también el alcance y la frecuencia de medición. Los datos del
Parcial 2 se mantienen como referencia histórica.

## 3. Pruebas de alta disponibilidad y conmutación

Ejecutar cada caso con carga constante y registrar el tiempo de
interrupción y las solicitudes fallidas.

| Componente | Fallo | Resultado esperado |
|---|---|---|
| Balanceador primario de presentación | Detener, terminar o pausar | La VIP pasa al respaldo en unos 3 a 4 s |
| Balanceador primario de presentación | HAProxy se bloquea con el contenedor activo | Falla el chequeo Keepalived, la prioridad baja en 20 y el respaldo toma el control |
| Balanceador primario de presentación | Recuperación | Retorno al primario sin oscilaciones |
| Balanceador primario de aplicación | Repetir sobre su propia VIP los escenarios de presentación: detención, terminación o pausa, bloqueo de HAProxy y recuperación | Comprobar la conmutación al respaldo y el retorno al primario en `172.31.0.250` |
| Ambos balanceadores de una capa | Detener ambos | Interrupción total y recuperación al reiniciar (prueba negativa) |
| Un nodo web o API de tres | Detenerlo | HAProxy retira el nodo mediante la sonda; errores nulos o cercanos a cero |
| Dos nodos web o API de tres | Detenerlos | Capacidad reducida con continuidad del servicio |
| Nodo Galera | Detener `galera2` o `galera3` | El grupo conserva quórum |
| Nodo Galera | Detener `galera1` | **Fallo esperado en el perfil original**: `DB_HOST=galera1` constituye un punto único de fallo |
| Redis | Detener | Degradación controlada, con lecturas más lentas desde la base de datos y sin HTTP 500 |
| MongoDB | Detener | Degradación controlada de las reseñas |
| Proxy de entrada | Detener | Interrupción total, considerada en el escenario Docker Desktop |

## 4. Pruebas de fallos controlados

Definir una hipótesis para cada ensayo, por ejemplo disponibilidad de al
menos 99 % y p95 < 500 ms. Inyectar el fallo, comparar el resultado,
recuperar el entorno y registrar los hallazgos.

- **Contenedores.** Detención, terminación o pausa aleatoria, incluso de varios contenedores a la vez. El laboratorio incluye este escenario.
- **Red.** Latencia, fluctuación, pérdida de paquetes, límites de ancho de banda y particiones entre aplicación y base de datos o entre miembros Galera (split-brain). El plan propone Pumba o Toxiproxy para este escenario.
- **Recursos.** Saturación de CPU, presión de memoria, disco lleno o lento y agotamiento de descriptores (`stress-ng` o Pumba stress).
- **Tiempo.** Desfase de relojes con impacto en Keepalived y Galera.
- **Dependencias.** Lentitud de la base de datos para estudiar los tiempos de espera y las ráfagas de reintentos.
- **Fallos combinados.** Carga, caída de nodo y vaciado de caché simultáneos.
- **Recuperación.** Reiniciar el conjunto y comprobar el orden de inicio, la caché fría y el bootstrap de Galera tras perder todos sus nodos.

## 5. Comprobaciones de observabilidad y alertas

- Confirmar que Nagios alerta dentro de su intervalo de chequeo y registrar alertas omitidas o falsas.
- Comprobar que los registros permiten reconstruir la cronología.
- Registrar el tiempo medio de detección y recuperación y el consumo del presupuesto de error.

## Condiciones del perfil original que se evaluaban

- En el perfil original, `DB_HOST=galera1` en la aplicación constituía un punto único de fallo.
- Redis y MongoDB se planteaban como instancias únicas en ese escenario.
- `presentation-entry` concentraba el ingreso del escenario original.
- Compose aplica `restart: unless-stopped` al reinicio automático de contenedores y excluye los detenidos deliberadamente.

## Herramientas por área

| Área | Herramientas |
|---|---|
| Carga HTTP | k6 (scripts JS, aptos para CI), Locust (Python), Gatling, wrk/wrk2 (tasa constante y latencia precisa), vegeta, hey, bombardier, Artillery |
| Carga empresarial o distribuida | BlazeMeter, Tsung, NBomber, Taurus (interfaz YAML para JMeter, Gatling y otras herramientas) |
| Caos en contenedores Docker | Pumba (terminación, pausa, emulación de red y estrés), Chaos Toolkit (experimentos declarativos), Gremlin (SaaS) |
| Caos en Kubernetes | Chaos Mesh, LitmusChaos, Netflix Chaos Monkey / Simian Army (nube, Spinnaker) |
| Caos en la nube | AWS Fault Injection Service, Azure Chaos Studio |
| Fallos de red | Toxiproxy, tc/netem, Comcast, iptables |
| Estrés de host y recursos | stress-ng, fio, iperf3 |
| Bases de datos | sysbench, HammerDB, mysqlslap, pgbench, YCSB, mongoperf, redis-benchmark |
| Consistencia distribuida | Jepsen (para bases de datos como Galera y MongoDB) |
| Observabilidad | Prometheus + Grafana, cAdvisor, node_exporter, Loki, Jaeger/OpenTelemetry, estadísticas y exportador de HAProxy, mysqld_exporter, Nagios/Zabbix |
| Validación en CI | GitHub Actions con umbrales k6, Taurus |
| Simulacros | Runbooks y análisis posteriores centrados en el incidente |

## Extensiones del plan de pruebas

1. Incorporar Prometheus y Grafana, con exportador de HAProxy y cAdvisor, para graficar las métricas de cada experimento.
2. Incorporar Pumba o Toxiproxy a los experimentos de latencia, pérdida y particiones.
3. Considerar k6 o Locust para pruebas con umbrales ejecutables en CI.
4. Repetir la prueba de conmutación SQL mediante un proxy consciente del estado de la base de datos o un endpoint administrado. [Enrutamiento y pools de Galera](../docs/GALERA-ROUTING-POOLS.md)
