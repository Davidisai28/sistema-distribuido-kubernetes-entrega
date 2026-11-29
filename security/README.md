# Fase 7 · Controles de seguridad

Los overlays de aplicación aplican Pod Security Admission `restricted` y
deniegan ingress y egress por defecto. Traefik solo alcanza Nginx. Las políticas
permiten conexiones por identidad de pod, namespace, puerto y protocolo.
La regla de descubrimiento de RabbitMQ usa `10.43.0.1/32`, la IP de servicio
habitual de la API K3s. Verifica esa ruta y cómo aplica DNAT el CNI de tu
entorno antes de probar quorum. Comprueba también los selectores de Traefik y DNS.

Las cargas del catálogo usan una ServiceAccount sin permisos y sin token
montado. El operador RabbitMQ conserva su identidad para descubrimiento.
Galera conserva escritura en su raíz mientras la imagen inicializa su
configuración. El agente Collector y los componentes de Wazuh que necesitan
leer archivos del nodo están confinados a namespaces dedicados con
auditoría y advertencias `restricted`; sus montajes de host son de lectura.
Usa el [Job kube-bench](kube-bench-job.yaml) en un servidor aislado con la
versión de K3s correspondiente a su benchmark.

## P7.4 · Excepciones de UID y raíz

| Carga | Excepción y alcance |
| --- | --- |
| Galera | UID 1001. La imagen Bitnami escribe configuración durante el arranque. Se conserva la raíz escribible con capacidades eliminadas y sin escalada. Los datos se guardan en PVC. |
| RabbitMQ | Broker e init del operador con UID/GID 999. Se deja la raíz escribible como excepción de compatibilidad del arranque y herramientas del operador hasta verificar las rutas de escritura con un perfil inmutable. Seccomp, capacidades eliminadas y escalada deshabilitada cubren ambos contenedores. El token del broker se usa para descubrimiento de pares. |
| Collector de nodo | UID 0 para leer los logs CRI del montaje del nodo. Raíz y montaje de logs de solo lectura, sin capacidades ni escalada. Gateway y backends con UID distinto de cero. |
| Agente y sidecar Wazuh | UID 0 para supervisar archivos del nodo y leer alertas con permisos restringidos. El agente escribe configuración y credenciales de enrolamiento en `/var/ossec/etc` durante el arranque. El sidecar usa raíz de solo lectura. Los montajes del nodo son de lectura. |
| kube-bench | UID 0, `hostPID` y `DAC_OVERRIDE` para inspeccionar procesos y archivos protegidos de K3s. Job temporal con raíz y montajes de host de solo lectura, sin escalada ni token. |

El escenario `cis` del [workflow de laboratorio](../.github/workflows/k3s-ha-lab.yml)
ejecuta el Job con kube-bench v0.16.0 y `k3s-cis-1.9` en un servidor
K3s v1.29.15 de un clúster k3d desechable. Conserva el nodo auditado,
el JSON de controles y el recuento por estado. El éxito del ensayo exige
resultados evaluados. La conformidad se determina con los hallazgos del
informe, cuyo alcance es un servidor del laboratorio.

La ejecución 46223339458 produjo 42 PASS, 25 FAIL, 49 WARN y 14 INFO.
Pasaron los controles de permisos y propiedad del CNI y los permisos de
los certificados de la PKI. La evidencia complementaria confirma cifrado
de Secrets y auditoría activa en los tres servidores. Los argumentos
efectivos de K3s confirman el uso de Node y RBAC, NodeRestriction,
autenticación anónima y profiling deshabilitados, y puerto de lectura del
kubelet en 0.

P7.4 sigue parcial. En k3d, kube-bench carece de acceso a journald y
el Job corre sin credenciales del API. Los archivos de argumentos y los
inventarios de identidades aportan evidencia complementaria. Queda
validar los controles restantes de plano de control y RBAC con fuentes
accesibles al escáner y revisar los controles manuales aplicables.
[Ejecución](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46223339458) ·
[Artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46223339458/artifacts/15294438682)

La [clasificación de los 74 hallazgos](CIS-HALLAZGOS.md) separa los controles
corroborados por evidencia auxiliar, las excepciones y las verificaciones abiertas.

## Credenciales y certificados

Antes de aplicar dev o prod en un contexto aislado, instala cert-manager
y espera sus CRD, comprueba las CRD de Traefik y RabbitMQ y crea los siguientes
Secrets en el namespace de la aplicación.

| Secret | Datos requeridos |
| --- | --- |
| `catalog-secrets` | Claves de [catalog-secrets.env.example](../clusters/catalog-secrets.env.example). Genera `DB_READ_PASSWORD`, `REDIS_PASSWORD` y `REDIS_REPLICATION_PASSWORD` con `openssl rand -hex 32` |
| `catalog-broker-identity` | `username=catalog-workload` y `password` aleatorio independiente |
| `catalog-auth` | Clave `users` con un archivo bcrypt creado con `htpasswd -nB catalog`. Traefik quita `Authorization` antes de reenviar |
| `catalog-ingress-ca` | `tls.crt` y `tls.key` de una CA privada de laboratorio. Conserva la clave fuera de Git y distribuye solo el certificado público a los clientes |

Las cuentas de ejecución se limitan a lectura en MariaDB, lectura de reseñas
en la API y escritura sobre `product_reviews` en el worker. La cuenta de
inicialización de MongoDB conserva los permisos para crear índices y sembrar
datos. Redis separa los comandos del catálogo y los de replicación. Las cargas
RabbitMQ comparten una identidad sin permisos administrativos, limitada a las
colas y exchanges del catálogo. Para PVC preexistentes, verifica y migra cuentas
y ACL antes de cambiar las credenciales del deployment.

SOPS con age se puede usar para transportar Secrets de forma cifrada, sin
controlador GitOps. Guarda los archivos en claro en un directorio local
protegido. El helper [encrypt-secret.sh](encrypt-secret.sh) recibe namespace,
nombre, archivo de variables y clave pública age. La clave privada queda
fuera del repositorio. Para aplicar, descifra hacia `kubectl` con el contexto
explícito y verifica primero el destino. El [ejemplo de configuración K3s](k3s-audit.config.yaml.example)
activa el cifrado de Secrets en reposo para un servidor de pruebas nuevo.

Ejecuta `bash security/smoke-sops.sh` para comprobar el ciclo local.
Con un namespace desechable preexistente, usa
`bash security/smoke-sops.sh CONTEXTO sops-smoke-NOMBRE` para comprobar el
consumo en Kubernetes. Requiere SOPS, age-keygen y kubectl. La prueba crea
un Secret sintético y un Job temporal. La salida registra el hash del
artefacto cifrado y el resultado del Job.

El certificado de Ingress rota su clave al renovar. La ruta exacta
`/api/readyz` conserva un chequeo mínimo sin autenticación, con TLS y límite
de solicitudes. El resto del catálogo requiere autenticación. Guarda el
certificado público de la CA y úsalo en curl, navegador y Nagios. El tráfico
interno conserva los protocolos de cada servicio.

## Wazuh en un entorno separado

[render.py](wazuh/render.py) renderiza el stack oficial Wazuh **4.14.10** en el
namespace `security-monitoring`. Usa servicios internos, un indexer, un manager,
un dashboard y un agente por nodo Linux. Excluye los Secrets y hashes de ejemplo,
el almacenamiento EKS y los init containers que cambian parámetros del kernel.
El indexer necesita un anfitrión aislado con los requisitos de OpenSearch ya
configurados. El perfil permanece fuera de los overlays de aplicación.

Descarga el [tarball etiquetado](https://codeload.github.com/wazuh/wazuh-kubernetes/tar.gz/refs/tags/v4.14.10)
y comprueba SHA-256 `f6d31fa21b893d930f37e1e810a551e652129e61913dcdb5cb1e9be5917f1ea0`.
Desde la raíz de este repositorio, renderiza con Python, PyYAML y Kustomize.

```bash
python3 security/wazuh/render.py /ruta/wazuh-kubernetes-4.14.10 > /tmp/parcial3-wazuh.yaml
kubeconform -strict -kubernetes-version 1.32.0 -summary /tmp/parcial3-wazuh.yaml
```

Para una prueba real, prepara fuera de Git los Secrets de credenciales
`indexer-cred`, `dashboard-cred` y `wazuh-api-cred` con `username` y
`password`, `wazuh-cluster-key` con `key` y `wazuh-authd-pass` con
`authd.pass`. Genera los certificados de `indexer-certs` y `dashboard-certs`
con los nombres de archivo que usan los scripts del proveedor. Crea
`indexer-internal-users` con un `internal_users.yml` de usuarios y hashes
bcrypt propios, conservando los roles que requieren Filebeat y el dashboard.
El manager recibe `wazuh-enrollment-tls` con `tls.crt` y `tls.key`.
El agente recibe `wazuh-agent-enrollment` con `ca.pem` y el mismo
`authd.pass` del manager.

El agente usa la imagen local del [Dockerfile](wazuh/Dockerfile), que exige
el SHA-256 del paquete Debian oficial fijado desde el índice firmado de
Wazuh. El agente recoge los eventos de auditoría K3s y los logs CRI del
parcial y configura FIM, rootcheck e inventario. Prepara en cada nodo
aislado los archivos `/etc/rancher/k3s/config.yaml` y
`/etc/rancher/k3s/audit-policy.yaml`, además del directorio
`/var/log/k3s`. FIM vigila esos dos archivos sin registrar diferencias
de contenido. Para consultar el dashboard, usa un port-forward autorizado.
Las políticas permiten tráfico hacia el manager y el indexer por
identidad y puerto dentro del namespace. La inspección del nodo
depende de los directorios montados y de si el nodo es un contenedor k3d.
El manager analiza vulnerabilidades y tiene respuesta activa deshabilitada.
Las reglas locales detectan respuestas 403 y cambios exitosos sobre
Secrets, roles o bindings en `ResponseComplete`. La política K3s registra
metadatos de auditoría. Un sidecar de alertas las
envía por stdout al Collector y al dashboard Wazuh de Grafana.
El perfil se renderizó y pasó validaciones estáticas. El arranque de
`analysisd` también se comprobó por separado con la regla 110102 corregida.
El ensayo integral de Actions aporta diagnóstico del manager, sin verificar
el enrolamiento y la entrega de alertas de extremo a extremo. [Ejecución del laboratorio](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46289461299)

## Verificación

```bash
python3 security/test_controls.py -v
bash clusters/validate.sh
bash observability/validate.sh
bash security/scan-secrets.sh
```

CI ejecuta los controles estáticos y Trivy. Los builds conservan sus SBOM
CycloneDX. La política [Kyverno de verificación](policies/verify-catalog-images.yaml.example)
se prepara para el flujo firmado de GHCR. Sustituye el propietario y el
repositorio por los reales antes de usarla. Verifica firma y digest contra
la identidad OIDC exacta del workflow. La segunda política exige a web,
API, worker y sus Jobs una imagen aprobada de GHCR fijada por SHA-256.
Promueve los digests antes de habilitar las políticas. El perfil dev actual
usa etiquetas locales y fallaría esta validación. Solo procede tras
publicar imágenes firmadas y autorizar el despliegue de Kyverno. Dependabot deja definidas las
actualizaciones de dependencias y workflows.

## Evidencia del 25 de noviembre de 2026

- **Pod Security y RBAC reales.** El API server de dev rechazó en
  `--dry-run=server` un pod privilegiado con `hostPID` y aceptó otro
  con el perfil restringido. La ServiceAccount `catalog-workload`
  recibió denegación para leer Secrets, listar Pods, abrir
  `pods/exec` y crear RoleBindings. Web, API y worker usaban esa cuenta
  sin token montado.
- **Controles del nodo.** El destino del enlace al kubeconfig de K3s
  y la clave de la CA estaban en `0600`, propiedad de root. La consulta
  de K3s reportó cifrado de Secrets deshabilitado. Faltaban el archivo
  de política y el log de auditoría. Estos resultados son selectivos.
  El Job kube-bench pasó el esquema y queda para un nodo compatible
  con `k3s-cis-1.9`; el perfil cubre K3s 1.27 a 1.29 y dev usa 1.32.
  [Compatibilidad de kube-bench](https://github.com/aquasecurity/kube-bench/blob/main/docs/platforms.md)
- **Conectividad y TLS.** Los controles de red renderizados para dev y
  prod pasaron. Se observaron transiciones de readiness en dev. En
  la última muestra web, API y worker estaban Ready y
  `/api/readyz` respondió 200 con CA y hostname verificados. Los
  perfiles nuevos de Wazuh y Kyverno se mantuvieron fuera del clúster.
- **Wazuh.** El render fijado produjo 19 recursos válidos, con
  Services internos, sin Secrets incrustados ni tokens de las cargas.
  Los casos sintéticos de auditoría y las rutas positivas y negativas
  por identidad pasaron las pruebas estáticas. El alcance de esta
  verificación fue el render y los controles declarados.
- **Secretos y cadena de suministro.** SOPS con age cifró y recuperó
  un valor sintético. Trivy detectó cero secretos en `security/`.
  Kyverno CLI 1.16.4 pasó siete casos de selección de imagen y digest,
  incluidos init y ephemeral containers en el objeto de prueba.
  Cosign verificó localmente una firma de un manifiesto sintético
  generada con OpenSSL y rechazó sus bytes alterados.

## Verificaciones posteriores

Se utilizaron credenciales de laboratorio cifradas con SOPS y age para
comprobar operaciones permitidas y denegadas en MariaDB, MongoDB y Redis.
En GHCR se verificaron las firmas OIDC y los SBOM por digest. Un ensayo con
Kyverno en modo Enforce admitió el digest firmado y rechazó el control sin
firma en un registro aislado. [Credenciales y roles](../docs/EVIDENCIA-RECONCILIACION.md#credenciales-de-datos-y-permisos-mínimos) · [Firmas y SBOM](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46243763834) · [Admisión con Kyverno](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46202323606)
