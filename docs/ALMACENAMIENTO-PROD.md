# Almacenamiento y despliegue de producción en un clúster de prueba

Ejecutar en un clúster dedicado y autorizado, con tres nodos Linux
separados y acceso a su consola para apagar y recuperar cada nodo.
Usar SSD montados, `open-iscsi`, `iscsid` activo y propagación de
montajes. Para el presupuesto del candidato, reservar 60 GiB dedicados
por nodo más espacio de sistema. Tres copias de los 30 GiB lógicos del
perfil de operadores y RabbitMQ consumen hasta 90 GiB entre los tres
hosts, antes de snapshots. Ensayar un perfil por vez o sumar ambos
presupuestos si comparten el mismo almacenamiento.

En los nodos de almacenamiento registrar la ruta local del SSD con
`node.longhorn.io/create-default-disk=config` y la anotación
`node.longhorn.io/default-disks-config`, por ejemplo
`[{"path":"/mnt/catalog-ssd","allowScheduling":true,"tags":["catalog-ssd"]}]`.
Verificar que la ruta corresponda al SSD montado en cada host antes de
etiquetar. Usar un kubeconfig explícito del laboratorio en todos los pasos.

```bash
k() { kubectl --kubeconfig "${lab_kubeconfig:?}" --context "${lab_context:?}" "$@"; }
k get nodes -o wide
k create namespace longhorn-system
k label namespace longhorn-system pod-security.kubernetes.io/enforce=privileged
helm --kubeconfig "$lab_kubeconfig" --kube-context "$lab_context" \
  upgrade --install longhorn longhorn --repo https://charts.longhorn.io \
  --version 1.12.0 -n longhorn-system \
  -f clusters/platform/longhorn/values-ha.yaml --wait --timeout 12m
k -n longhorn-system get nodes.longhorn.io
k apply -f clusters/platform/longhorn/storage-class.yaml
```

Confirmar tres discos `catalog-ssd` listos y programables, y el
aprovisionador `driver.longhorn.io`. La clase `parcial3-replicated`
usa tres réplicas, `WaitForFirstConsumer` y `Retain`. Verificar el
consumidor y eventos antes de diagnosticar un PVC pendiente.

## Primera instalación de prod

Instalar y verificar los controladores y CRD de RabbitMQ Cluster
Operator, cert-manager y Traefik antes del overlay. Para una VIP física,
preparar MetalLB y Traefik con una dirección L2 reservada, según
[el perfil multinodo](FASES-1-2-MULTINODO.md#plataforma-bare-metal).
Crear el namespace con `clusters/prod/namespace.yaml` y provisionar las
credenciales de aplicación, CA y autenticación de Ingress y
`catalog-ghcr` con lectura de los tres paquetes. El overlay usa digests
verificados en [GHCR](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/45916978611).

Usar el procedimiento de arranque solo en una instalación vacía con
tres nodos Ready. Requiere Bash, kubectl, jq y PyYAML en el cliente.
Mantener el namespace reservado para esta operación, sin reconciliadores
ni otros despliegues concurrentes. Cuando hay datos previos, usar el
overlay normal y seguir la recuperación de Galera si se perdió el
componente primario.

```bash
lab_kubeconfig="$lab_kubeconfig" lab_context="$lab_context" \
  bash clusters/lab/bootstrap-prod-galera.sh
```

El script comprueba el UID del namespace y la ausencia de StatefulSets,
PVC y PV retenidos antes de aplicar. Genera el manifiesto de arranque en
un directorio privado temporal y usa `create` para rechazar un
`catalog-config` existente. Tras crearlo, restaura el valor `no` al
salir. Si se interrumpe la conectividad o el proceso termina por SIGKILL,
comprobar el ConfigMap manualmente antes de volver a operar.

Confirmar que `GALERA_BOOTSTRAP_FRESH=no` quedó guardado, incluso si
la espera falló. Un proceso ya arrancado conserva su variable de
entorno original. Usar `clusters/prod` en las siguientes aplicaciones.
Comprobar tres Galera Synced, tres MongoDB, el enlace Redis y tres
miembros de colas representativas de RabbitMQ. Redis del overlay tiene
un primario fijo, por lo que su réplica requiere una promoción
explícita. Para promoción a los operadores, instalar primero el
[perfil candidato](../clusters/platform/data-operators/README.md);
verificar usuarios, datos y políticas antes de cambiar cada endpoint.

## Reanexión RWO tras perder un nodo

Aplicar [el canario](../clusters/lab/longhorn-reattach.yaml) solo en un
namespace de laboratorio nuevo. Usa un StatefulSet de una réplica y
un PVC sintético de 1 GiB. Los comandos requieren `jq`.

```bash
k apply -f clusters/lab/longhorn-reattach.yaml
s() { k -n parcial3-storage-lab "$@"; }
s rollout status statefulset/reattach --timeout=5m
pod=reattach-0
uid=$(s get pod "$pod" -o jsonpath='{.metadata.uid}')
node=$(s get pod "$pod" -o jsonpath='{.spec.nodeName}')
pv=$(s get pvc reattach-data -o jsonpath='{.spec.volumeName}')
claim_uid=$(s get pvc reattach-data -o jsonpath='{.metadata.uid}')
volume=$(k get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}')
test -n "$volume"
marker="reattach-$(date -u +%s)"
s exec "$pod" -- sh -ec 'printf "%s\n" "$1" > /data/marker; sync' -- "$marker"
hash=$(s exec "$pod" -- sha256sum /data/marker)
k -n longhorn-system get "volumes.longhorn.io/$volume" -o yaml
k -n longhorn-system get replicas.longhorn.io -o json |
  jq --arg volume "$volume" '[.items[] | select(.spec.volumeName == $volume) |
      {node: .spec.nodeID, state: .status.currentState}]'
```

Registrar tres réplicas sanas en nodos distintos y el volumen Healthy.
Apagar el host del canario desde su consola y confirmar que el host
perdió alimentación y que los otros dos siguen sanos. Solo cuando el
host esté cercado y apagado, aplicar
`k taint node "$node" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`.
Registrar hora UTC. La política Longhorn `do-nothing` conserva la
decisión de cercado en esta operación explícita. Un nodo inaccesible
por red puede seguir escribiendo. Si no se puede confirmar el apagado,
detenerse y conservar los datos.

Esperar como máximo diez minutos y verificar todas las condiciones:

- `s get pod "$pod" -o wide` muestra `Ready`, UID distinto de `$uid`
  y nodo distinto de `$node`.
- `s get pvc reattach-data -o yaml` conserva UID `$claim_uid`,
  PV `$pv` y fase `Bound`. En `k get volumeattachments -o json`
  el único attachment activo de ese PV corresponde al nodo nuevo.
- `s exec "$pod" -- sha256sum /data/marker` coincide con `$hash`.
  Escribir y leer un segundo marcador. Registrar duración y estado
  del volumen. Con dos nodos el volumen puede quedar degradado.
- Encender el host, verificar que vuelve Ready y retirar la taint
  con `k taint node "$node" node.kubernetes.io/out-of-service:NoExecute-`.
  Esperar a que Longhorn vuelva a Healthy con tres réplicas en nodos
  distintos. Releer los dos marcadores. Conservar el PVC y las
  evidencias hasta autorizar la limpieza del laboratorio.

Con anti-afinidad estricta o `minDomains: 3`, el tercer pod de datos
puede quedar pendiente en dos nodos aunque el volumen se pueda
reanexar. Medir por separado el quórum de cada motor con los dos
supervivientes y la recuperación al volver el tercer nodo. La PDB
controla evicciones voluntarias. Repetir solo con un motor y datos
sintéticos a la vez.

## Dos réplicas de ProxySQL

El candidato usa un Service ClusterIP, dos pods separados por hostname,
PDB con mínimo uno y un rollout con `maxUnavailable: 0`. Para un rollout
con `maxSurge: 1` hace falta un tercer nodo programable. Al iniciar,
`--initial` aplica el archivo montado y recrea la SQLite en `emptyDir`.
Los ajustes administrativos hechos solo en SQLite son descartables.

La sonda TCP controla la disponibilidad del listener. En el laboratorio,
confirmar dos endpoints Ready en el EndpointSlice del Service
`catalog-proxysql`. Desde el cliente de prueba autorizado, guardar
lecturas SQL mediante el Service antes y después de retirar un solo
pod ProxySQL. Usar nuevas conexiones para medir recuperación y registrar
el retorno a dos endpoints. Una conexión TCP al pod retirado se pierde.
Ensayar aparte la pérdida del escritor Galera con una identidad sintética
de escritura, porque el candidato versionado declara la cuenta lectora.

Referencias: [pérdida de nodo en Longhorn 1.12](https://longhorn.io/docs/1.12.0/high-availability/node-failure/),
[apagado de nodo en Kubernetes](https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/#non-graceful-node-shutdown)
y [carga de configuración de ProxySQL](https://proxysql.com/documentation/configuring-proxysql).

Los laboratorios de operadores también comprobaron persistencia y
recuperación de procesos con PVC `local-path`. Esa evidencia corresponde
a volúmenes ligados al nodo. Para evaluar reanexión entre nodos se necesita
el perfil de almacenamiento replicado y el procedimiento RWO de esta guía.
[Resultados de los motores de datos](../clusters/platform/data-operators/README.md#evidencia-de-p24)
