# Laboratorio de resiliencia de Docker Compose

El laboratorio de Docker Compose reúne pruebas de rendimiento y
resiliencia para `distributed-three-tier`. El panel permite iniciar cada
prueba, indicar sus parámetros y consultar los resultados. El ensayo
posterior en Kubernetes utilizó Chaos Mesh, Chaosd y JMeter en un runner.
[Procedimiento en Kubernetes](../docs/FASE-8-RUNBOOKS.md#ejecución-automatizada-de-p82) · [Resultados](../docs/EVIDENCIA-RECONCILIACION.md#resiliencia-en-el-runner-de-entrega)

## Ejecución

```sh
docker compose up -d --build            # Desde la raíz del repositorio
cd resilience-lab && docker compose up -d --build
open http://localhost:8090
```

El laboratorio se conecta a la red `distributed-three-tier_edge` y utiliza
`http://presentation-entry` como destino. Los valores se pueden ajustar
mediante `DEFAULT_TARGET`, `TARGET_PROJECT` y `DASHBOARD_PORT`.

| Herramienta | Contenedor | Función |
|------|-----------|---------|
| ApacheBench | `lab-ab` | Línea base rápida con un número fijo de solicitudes a una URL |
| Siege | `lab-siege` | Carga de duración definida sobre varias URL con usuarios simulados |
| JMeter | `lab-jmeter` | Aumento progresivo de hilos, percentiles e informe HTML |
| Chaos Monkey | `lab-chaosmonkey` | Detención, terminación o pausa de contenedores mientras se comprueba la disponibilidad |

Cada contenedor incluye un script de operación (`<tool>/run.sh` o
`chaosmonkey/chaosmonkey.py`). El panel lo ejecuta mediante `docker exec`,
guarda la salida y los artefactos en el volumen `results` y presenta los
resultados y pasos de cada herramienta.

## Secuencia de pruebas

1. **Línea base.** Ejecutar ab o JMeter *Smoke* y luego *Load*. Registrar solicitudes por segundo y p95.
2. **Capacidad.** Ejecutar los perfiles *Stress* hasta observar errores o un aumento de latencia.
3. **Resiliencia.** Ejecutar Chaos Monkey en modo *Dry run* y luego con los grupos `web`, `app`, `presentation-lb` (conmutación VRRP) y `galera`.
4. **Prueba combinada.** Ejecutar Siege o JMeter *Load* y activar Chaos Monkey en paralelo. Medir disponibilidad y tasa de errores.

## Alcance y operación

- Chaos Monkey actúa sobre los contenedores del proyecto Compose indicado
  en `TARGET_PROJECT`. Se excluyen `presentation-entry`, `nagios` y
  `catalog-init`. Al finalizar o pulsar *Stop*, se recuperan los
  contenedores afectados. Cuando vuelve un balanceador, se reinicia su
  contenedor auxiliar Keepalived, que comparte el namespace de red.
- El panel y Chaos Monkey montan `/var/run/docker.sock`. La ejecución se
  limita a una máquina local de confianza.
- `docker compose down -v` elimina el volumen `results`.
