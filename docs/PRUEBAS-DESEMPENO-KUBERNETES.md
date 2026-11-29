# Pruebas de desempeño en parcial3-dev

Estado al 26 de noviembre de 2026. Ejecución en Kubernetes pendiente.
Referencia del entregable en el [plan oficial](https://github.com/tuxtter/distributedsystems/blob/main/PLATFORM-MIGRATION-PLAN.md).

## Metodología

Se reutiliza el [JMX de carga del Parcial 2](../evidencias/jmeter/load/P2-LOAD-JMETER-01.jmx)
para medir `GET /api/products/cheapest` con HTTP 200, conexiones persistentes
y 1 s de pausa por petición e hilo. El cliente usa un túnel local a `svc/web:8080`,
que reenvía a un pod Web. La ruta medida incluye Web y API y deja fuera el
Ingress, TLS y autenticación. La consulta ejercita el catálogo según el estado
de la caché en ese momento.

| Etapa | Hilos | Rampa | Duración total |
| --- | ---: | ---: | ---: |
| Inicial | 1 | 1 s | 20 s |
| Intermedia | 3 | 5 s | 30 s |
| Máxima | 5 | 5 s | 60 s |

Se deja una pausa de 15 s entre etapas y se incluyen las rampas en las
estadísticas. p50, p95 y p99 representan el tiempo total por solicitud
(`elapsed`), calculado por rango más cercano. El throughput divide las
muestras por el intervalo desde el primer inicio hasta el último fin. La tasa
de errores usa las muestras fallidas o con código distinto de 200. Con pocas
muestras, p99 puede corresponder al máximo observado.

El ejecutor verifica `/api/readyz` antes de iniciar. JMeter detiene la etapa ante
el primer fallo y aplica timeouts de conexión y lectura de 3 s. Se comprueba
carga de la VM, memoria disponible y `kubectl top` antes y después de las etapas
y durante cada etapa, con esperas de 5 s entre comprobaciones. Se detiene la
corrida si la carga media de 1 min alcanza 0,8 por CPU, quedan menos de 1 GiB
disponible, un nodo alcanza 80 % de CPU o memoria, o falla la recolección de
métricas. Los umbrales son operativos para la VM compartida. Ctrl+C detiene el
generador y cierra el túnel local.

## Ejecución cuando la VM esté estable

Desde la raíz del repositorio, con JMeter 5.6.3, Java, Python 3, kubectl,
acceso al contexto `k3d-parcial3-dev` y Metrics API disponible:

```bash
python3 docs/k8s-performance.py --run
```

La ruta impresa en el arranque contiene, por etapa, el JMX efectivo, el JTL,
los logs y `summary.json`. `resources.log` conserva muestras con marca de
tiempo, CPU y memoria por nodo y contenedor. Tras la corrida, copia las
evidencias seleccionadas a `evidencias/rendimiento/kubernetes/` y registra los
máximos observados. Conserva las etapas interrumpidas identificadas como
parciales. Puedes recalcular un JTL local sin generar tráfico:

```bash
python3 docs/k8s-performance.py --summarize-jtl evidencias/jmeter/load/resultados.jtl
```

## Resultados

- Fecha UTC, commit e imágenes desplegadas: pendiente.
- Nodos, réplicas, recursos de la VM y procesos concurrentes: pendiente.
- Ubicación del generador, versión JMeter y estado de datos/caché: pendiente.
- Ruta de evidencias, interrupciones y causa: pendiente.

| Hilos | Muestras | p50 ms | p95 ms | p99 ms | req/s | Error % | Pico CPU/memoria nodo | Pico CPU/memoria por contenedor |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| 1 | — | — | — | — | — | — | — | — |
| 3 | — | — | — | — | — | — | — | — |
| 5 | — | — | — | — | — | — | — | — |

## Comparación con el Parcial 2

El [JTL histórico de carga](../evidencias/jmeter/load/resultados.jtl) corresponde
a 5 hilos, 5 s de rampa y 600 s a través de la entrada del Parcial 2. La etapa
actual de 5 hilos dura 60 s y usa port-forward, por lo que queda pendiente una
corrida equivalente antes de calcular deltas. El recálculo local del JTL
histórico produjo 2965 muestras, 0 % de errores, 4,95 req/s y p50/p95/p99 de
6/12/18 ms. Las series de
[umbral y spike](../evidencias/rendimiento/) sirven como antecedentes sobre
saturación y recuperación. Usan ApacheBench con otros perfiles de concurrencia.

Para publicar deltas, documenta equivalencia de endpoint y aserciones,
herramienta y versión, hilos, rampa, duración, pausa, ruta de entrada,
timeouts y redirecciones, datos, caché, recursos y ubicación del generador.
Recalcula ambos JTL con el mismo método. Para CPU y memoria, registra también
el alcance y la cadencia de la medición antes de comparar.
