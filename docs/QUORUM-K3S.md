# Validación multinodo de K3s y etcd

## Capacidad y elección del entorno

La VM que ejecuta Compose y `parcial3-dev` tiene 4 vCPU, 8,7 GiB de RAM,
4,8 GiB disponibles en la última muestra, 4 GiB de swap y 27 GiB libres
en el filesystem de Docker. La VM carece de `/dev/kvm`. Tres servidores
ya superan su CPU disponible si se reservan los 2 vCPU mínimos por
servidor. Tampoco hay margen para tres servidores etcd y las cargas
actuales. El límite de 4 GiB por servidor del perfil k3d es un techo de
contenedor. El swap queda fuera del presupuesto.
[Requisitos K3s](https://docs.k3s.io/installation/requirements)

1. **Quorum lógico.** Usar un equipo prestado con Docker, 8 vCPU,
   16–24 GiB de RAM y al menos 50 GiB libres en SSD como presupuesto de
   ensayo. Ejecutar primero solo el plano de control. k3d arranca tres
   servidores con etcd embebido y permite detener un miembro. Los tres
   comparten host y almacenamiento.
   [k3d multiserver](https://k3d.io/stable/usage/multiserver/)
2. **HA física.** Cuando haya tres equipos de laboratorio o tres VMs
   distribuidas entre hosts físicos, usar K3s directo, red privada,
   endpoint de registro estable, TLS SAN y discos independientes. Para
   ensayar almacenamiento replicado, reservar SSD dedicados y capacidad
   para Longhorn. Evitar la nube y el uso de la VM actual como laboratorio.
   [K3s con etcd embebido](https://docs.k3s.io/installation/ha-embedded/)

## Render local, sin crear recursos

Ejecutar desde la raíz. El helper usa solo el módulo sin proveedores,
valida que el plan tenga cero recursos y escribe solo el YAML en stdout.
`TERRAFORM_BIN=tofu` selecciona OpenTofu. El perfil `dev` reserva el
nombre `parcial3-ha-dev`, API local en 19443 y HTTPS en 19083.
El perfil `prod` usa `parcial3-ha-prod` en 19445/19085. Comprobar puertos
con `ss -lnt` antes del ensayo.

```bash
umask 077
lab_dir=$(mktemp -d)
bash .github/scripts/terraform-local.sh render dev > "$lab_dir/k3d.yaml"
```

## Ensayo futuro en el host de laboratorio

Requisitos del host prestado: Docker Linux de socket Unix local,
k3d, kubectl, Python 3 con PyYAML y Terraform u OpenTofu. Revisar la
versión K3s fijada y preparar etcdctl compatible con su etcd, con checksum
verificado. Los comandos son para un laboratorio nuevo. El preflight
comprueba los recursos y que el nombre y los puertos estén libres.

```bash
set -euo pipefail
umask 077
# Socket del Docker Linux del laboratorio. Ajustar si el host usa rootless.
unset DOCKER_CONTEXT
export DOCKER_HOST=unix:///var/run/docker.sock
lab_dir=$(mktemp -d)
bash .github/scripts/terraform-local.sh render dev > "$lab_dir/k3d.yaml"
python3 docs/phase-ha-lab.py preflight --config "$lab_dir/k3d.yaml"
k3d cluster create --config "$lab_dir/k3d.yaml"
k3d kubeconfig get parcial3-ha-dev > "$lab_dir/kubeconfig"
k() { kubectl --kubeconfig "$lab_dir/kubeconfig" --context k3d-parcial3-ha-dev --request-timeout=8s "$@"; }
k wait --timeout=180s --for=condition=Ready node --all
k create namespace parcial3-ha-smoke
k label namespace parcial3-ha-smoke parcial3.lab/quorum=isolated
lab_etcdctl=/ruta/al/etcdctl-verificado
python3 docs/phase-ha-lab.py quorum --kubeconfig "$lab_dir/kubeconfig" --etcdctl "$lab_etcdctl"
```

La línea base exige tres nodos exactos con rol etcd, un solo líder,
tres miembros votantes y endpoints saludables. El script copia etcdctl
a un archivo temporal exclusivamente en los tres contenedores del
laboratorio y utiliza sus certificados internamente. Guarda un snapshot
con `k3s etcd-snapshot save`, comprueba su inventario y conserva
el snapshot y su token fuera del nodo y de Git con permisos privados.
La restauración tras pérdida de quorum se demuestra aparte.
[Certificados para etcdctl](https://docs.k3s.io/advanced#using-etcdctl) ·
[Snapshots K3s](https://docs.k3s.io/cli/etcd-snapshot)

### Pérdida de un servidor y retorno

Con el snapshot custodiado y los tres miembros sanos, autorizar el fallo
de un servidor del laboratorio y ejecutar:

```bash
python3 docs/phase-ha-lab.py quorum --kubeconfig "$lab_dir/kubeconfig"   --etcdctl "$lab_etcdctl" --inject-failure
```

El script detecta el líder por su ID etcd, detiene solo su contenedor,
exige una elección entre los dos supervivientes y lee y escribe un
ConfigMap por el endpoint HTTPS estable. Reinicia el mismo nodo incluso
si la comprobación falla y verifica tres miembros con identidad intacta.
Mide el tiempo hasta escritura y hasta retorno. La evidencia queda en un
ConfigMap de nombre único en `parcial3-ha-smoke`. Tras una interrupción
forzada del proceso o Docker, comprobar los tres nodos y arrancar el
mismo contenedor del laboratorio antes de otro ensayo.

## Motores de datos, después de etcd

Cargar fixtures sintéticos y ensayar un motor a la vez. Medir CPU, memoria
y disco antes de avanzar. Retirar cada falla y confirmar salud completa
antes de la siguiente. Para CSI, usar un PVC descartable y comprobar PV,
reanexión en otro nodo e integridad. Un Redis restaurado o una topología de
RabbitMQ importada necesitan pruebas adicionales de replicación y mensajes.

| Motor | Prueba y evidencia |
| --- | --- |
| 1. RabbitMQ | En `parcial3-prod` del laboratorio, comprobar `rabbitmq-queues quorum_status --vhost / reviews.created` y una cola de catálogo. Publicar un evento sintético confirmado antes y después de perder un broker. Exigir ACK, una sola persistencia por ID, tres miembros recuperados y backlog drenado. |
| 2. Galera + ProxySQL | En `parcial3-data-lab`, registrar `wsrep_cluster_size`, `wsrep_cluster_status`, `wsrep_local_state_comment` y `wsrep_ready`. Exigir 3 miembros, `Primary`, `Synced` y `ON`. Perder un miembro, escribir la fila sintética con una cuenta dedicada y leerla por ProxySQL con la cuenta lectora. Verificar el retorno y probar la pérdida de un proxy por separado. |
| 3. MongoDB | Con la identidad de diagnóstico del laboratorio, consultar `rs.status()` y la primaria. Perder la primaria; esperar una distinta y verificar un marcador con write concern `majority` y lectura mayoritaria. Exigir tres miembros sanos tras el retorno. |
| 4. Redis Sentinel | Ejecutar `SENTINEL CKQUORUM <master>` y registrar `SENTINEL GET-MASTER-ADDR-BY-NAME <master>`. Perder el primario; verificar el cambio de dirección y una clave sintética a través del cliente Sentinel. Confirmar la reincorporación como réplica, el AOF y los efectos de la replicación asíncrona. |

Para cada etapa guardar UTC, identificadores de miembros, pérdida
observada, tiempo hasta éxito y verificación posterior. Abortar al perder
un segundo miembro, si falla la escritura confirmada o si falta capacidad.
Usar identidades del laboratorio con credenciales por Secret local.
La VM actual permite validar el YAML, el preflight y el protocolo etcd
en loopback; las pruebas de workloads con fallo se reservan al host prestado.

[Perfiles de operadores y recuperación](../clusters/platform/data-operators/README.md)

## Evidencia nueva · 26 de noviembre de 2026

```bash
python3 docs/test-phase-ha-lab.py
PHASE8_ETCD_BIN=/ruta/etcd PHASE8_ETCDCTL_BIN=/ruta/etcdctl \
  python3 docs/test-phase-ha-lab.py
```

- El preflight real reconoció el render y rechazó la VM: 4 vCPU,
  8,7 GiB de RAM total, 4,7–4,8 GiB disponibles y 26 GiB libres en
  el filesystem Docker. k3d seguía mostrando solo `parcial3-dev`.
- Pasaron los siete casos con los binarios oficiales etcd 3.5.21.
  La prueba real en loopback conservó los mismos tres miembros
  `3 → 2 → 3`, reeligió líder y confirmó una escritura en 1,7 s
  tras detener el primero. El miembro recuperado leyó el marcador
  escrito durante el fallo. Este ensayo comprobó etcd directamente en
  loopback. El laboratorio posterior utilizó un clúster k3d y verificó el
  plano de control al perder un servidor. [Ejecución de quórum](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46221302827).
- El bundle privado de `2caf483` quedó en
  `$HOME/.local/state/parcial3-backups/2caf483.bundle` con modo
  `0600`. Pasaron SHA-256, `git bundle verify` y la recuperación del
  commit exacto desde un Git temporal. Contiene el historial original
  y se custodia como material privado.

## Ensayo con tres máquinas virtuales emuladas

El laboratorio de GitHub Actions aprovisionó tres máquinas QEMU y registró
sus identidades. Una corrida documentó tres miembros votantes y la
interrupción del líder. La escritura de prueba se detuvo por un error en
el escape del JSON enviado por SSH. Tras corregir el escape, la nueva
corrida registró indisponibilidad de la API y terminó antes de completar
la verificación del quórum. Los registros permiten distinguir el resultado
en k3d del comportamiento observado en VM emuladas.

[Artefacto de los miembros y la interrupción](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46287268027/artifacts/15321102108) · [Corrida con el escape corregido](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46291314919)
