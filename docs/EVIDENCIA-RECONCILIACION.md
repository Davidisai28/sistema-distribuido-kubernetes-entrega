# Evidencia técnica de reconciliación

## Observabilidad de la VM

La consulta de solo lectura del 29 de noviembre confirmó Grafana, Loki, Mimir
y Tempo con un pod Ready por servicio, el agente con 1/1 nodos listos y
el gateway con una réplica disponible. Las consultas por port-forward
de loopback devolvieron estos resultados:

| Backend | Consulta | Respuesta observada |
| --- | --- | --- |
| Loki | `/loki/api/v1/labels` | `k8s_container_name`, `k8s_deployment_name`, `k8s_namespace_name`, `k8s_pod_name`, `service_name`. |
| Mimir | `/prometheus/api/v1/label/__name__/values` | Series `k8s_node_cpu_usage`, `k8s_node_filesystem_usage` y `k8s_node_memory_usage`, entre otras. |
| Mimir | `/prometheus/api/v1/alerts` | `RabbitMQDeadLetterQueueNotEmpty` en estado `firing`. |
| Tempo | `/api/search?limit=5` | El resultado incluyó trazas con raíz `parcial3-api`. |

Los registros del 28 de noviembre incluyen tres trazas de navegador. La
lectura de reseñas HTTP 200 encadenó navegador, Nginx, API y consulta
MongoDB. La lectura de catálogo con caché fría HTTP 503 encadenó
navegador, Nginx, API, Redis, publicación RabbitMQ, consumo en el worker y
SQL. El span de consumo tiene como padre el span de publicación. La
lectura posterior HTTP 200 incluyó la consulta a Redis.

Se comprobaron las consultas de los paneles en Mimir con este rango de
series. Los paneles adicionales de caché, Galera y RabbitMQ se contrastaron
con [los indicadores del chart](../observability/README.md#indicadores-y-alertas)
y [el scrape del broker en dev](../observability/README.md#verificación-ligera-con-rabbitmq-real).

| Panel | Series finitas | Puntos finitos |
| --- | ---: | ---: |
| Web and browser requests / second | 2 | 25 |
| Web and browser error ratio | 2 | 25 |
| Web and browser p95 (seconds) | 2 | 14 |
| Worker unsuccessful delivery ratio | 1 | 10 |
| Node CPU (cores) | 1 | 21 |
| Node memory utilization | 1 | 21 |
| Pod CPU share of node capacity | 9 | 168 |
| Pod memory share of node capacity | 9 | 168 |

Huellas de los resúmenes locales verificados:

| Archivo | SHA-256 |
| --- | --- |
| `tempo-summary.json` | `98e7d9344e7b7910f7449bdb153c291ab3da3ca329a5e031eed7254e77e55531` |
| `mimir-panels-range.json` | `7ac41183003300d5af42fb39f325fc39f21e1eeb8bd0d1be404c605dd9daa73c` |
| `mimir-metrics.json` | `b7ad7573f4d807e9102cdea3756c358120d0cb351c80b21d24eff2312e733768` |
| `mimir-alerts.json` | `f6213f10ea9fc3761f4f5d5136669db3c439e9516f002efbb215394adb4692ad` |

## Nagios externo

El contenedor existente `parcial3-nagios-external` ejecutaba Nagios Core
fuera de Kubernetes. El archivo `/tmp/nagios-status.dat` del contenedor
mostró estados 0 y chequeos programados con marcas de tiempo distintas
de cero. Los tres resultados observados fueron:

| Servicio | Resultado |
| --- | --- |
| HTTPS del catálogo | HTTP 200, latencia del chequeo 0,060 s. |
| Vigencia del certificado | Certificado vigente, expiración 23 de febrero de 2027. |
| Alcance del API Kubernetes | TCP OK en el puerto 18443. |

[Configuración de los chequeos](../nagios/kubernetes-external-core-objects.cfg).

## Resiliencia en el runner de entrega

El artefacto registró la recuperación del pod y del nodo, mensajes
confirmados y datos conservados. Los umbrales durante cada ventana se
verificaron con JMeter. [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46229907484) · [artefacto 15296624591](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46229907484/artifacts/15296624591).

| Ventana | Muestras | Disponibilidad | p95 |
| --- | ---: | ---: | ---: |
| baseline | 984 | 100.00 % | 3 ms |
| pod | 875 | 99.77 % | 4 ms |
| pod_recovery | 752 | 100.00 % | 2 ms |
| node | 5041 | 99.96 % | 3 ms |
| node_recovery | 810 | 100.00 % | 2 ms |

El porcentaje de solicitudes de hasta 250 ms fue 100 % en cada ventana.
SHA-256 de `slo.json`: `bc146bcf7b18d414a310facda2060f5cc934f56e28bc257e75ac91315a32760b`.

## Credenciales de datos y permisos mínimos

El 29 de noviembre de 2026, tres runners efímeros usaron configuraciones de
operadores del repositorio. La prueba cifró las credenciales efectivas con
SOPS y claves age generadas por corrida, comprobó que los campos quedaran
cifrados y descifró el manifiesto para crear los Secrets de Kubernetes.
Cada artefacto conserva la huella SHA-256 del documento cifrado y el
resultado de las consultas. Los archivos de credenciales y las claves
privadas quedaron fuera de los artefactos.

| Motor | Pruebas positivas y negativas | Evidencia |
| --- | --- | --- |
| MariaDB | El lector hizo `SELECT` y recibió el error 1142 al intentar `INSERT`. | [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285225473) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285225473/artifacts/15319108834) |
| MongoDB | El lector consultó reseñas y el escritor insertó. Se denegaron la escritura del lector, el borrado por el escritor y su escritura fuera de la colección autorizada. | [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285228144) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285228144/artifacts/15320037744) |
| Redis | La cuenta de catálogo leyó y escribió en la clave autorizada. Las operaciones sobre una clave fuera del alcance y sobre la configuración devolvieron `NOPERM`. | [Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285231149) · [Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46285231149/artifacts/15319613579) |

## Bootstrap de Flux mediante Terraform

La corrida 46291099936 ejecutó el módulo `flux-bootstrap` existente con
Terraform 1.11.4 y el proveedor fijado en el lockfile. Usó el workspace
`dev`, estado local temporal, un host Git HTTPS de prueba y un servidor
k3d en un runner de GitHub. El plan se verificó antes de ejecutarlo y
contenía exclusivamente la creación de un recurso `flux_bootstrap_git`.

El proveedor escribió `gotk-components.yaml` y `gotk-sync.yaml` en el
Git temporal. `GitRepository/flux-system` y `Kustomization/flux-system`
alcanzaron Ready. La revisión `ccb85f5b92714b169f26c8cecba6558820aed971`
del artefacto coincidió con la cabeza de Git. Los registros verifican la
eliminación de los contenedores, la red y el volumen del clúster de prueba.

[Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46291099936) ·
[Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46291099936/artifacts/15322515297)

## Referencias de operación

El [procedimiento de corte y reversión](FASE-8-RUNBOOKS.md#dns-sincronización-y-retiro-de-compose)
reúne las comprobaciones previas al cambio de tráfico. El [registro de acceso
desde Windows](evidencias/P8.5-RETIRO-BALANCEADORES.md) corresponde a la
entrada HTTPS de la VM. Los [ensayos de quórum](QUORUM-K3S.md) distinguen
el clúster k3d de las máquinas virtuales emuladas.
