# Infraestructura como código · Terraform y FluxCD

La infraestructura del proyecto se organizó mediante **Terraform**, utilizando configuraciones separadas para desarrollo y producción. Se desarrollaron módulos de red, servidores K3s y almacenamiento, además de herramientas para generar configuraciones locales de k3d y validar el comportamiento del estado remoto.

Como parte de esta integración también se incorporó **FluxCD**. Su proceso de bootstrap se comprobó mediante Terraform en un laboratorio aislado de GitHub Actions, incluyendo la reconciliación de recursos con una revisión de Git.

## Organización

| Ruta | Función |
| --- | --- |
| [`modules/network/`](modules/network/) | Definición de VPC, subredes, rutas y conectividad de la infraestructura AWS. |
| [`modules/k3s-nodes/`](modules/k3s-nodes/) | Definición de servidores K3s, configuración de red, permisos y proceso de incorporación al clúster. |
| [`modules/storage/`](modules/storage/) | Configuración de volúmenes raíz gp3 cifrados. |
| [`local/`](local/) | Generación de perfiles k3d con tres servidores, sin aprovisionar infraestructura. |
| [`flux/`](flux/) y [`modules/flux-bootstrap/`](modules/flux-bootstrap/) | Configuración y módulo de bootstrap de FluxCD. |
| [`envs/dev/`](envs/dev/) y [`envs/prod/`](envs/prod/) | Ejemplos de variables para los distintos entornos. |

## Perfiles locales de K3s

El trabajo de desarrollo y validación se realizó sobre una VM Ubuntu con Docker y k3d. El perfil local de Terraform permite generar configuraciones independientes de K3s para `dev` y `prod`, definiendo tres servidores, la imagen de K3s y puertos diferenciados para cada entorno.

Desde la raíz del repositorio se pueden revisar estos perfiles:

```bash
bash .github/scripts/terraform-local.sh plan dev
bash .github/scripts/terraform-local.sh plan prod
```

Para obtener el manifiesto de configuración de k3d sin crear el clúster:

```bash
bash .github/scripts/terraform-local.sh render dev
```

El script utiliza un directorio temporal y un módulo local que solo genera la salida `k3d_config`. El plan verifica cero cambios de recursos. Ambos perfiles declaran tres servidores y cero agentes, con API y HTTPS en loopback. `dev` usa los puertos 19443 y 19083, y `prod`, 19445 y 19085. Una precondición exige que el perfil coincida con el workspace. El despliegue de la aplicación y el orden de instalación de sus servicios se describen en la [guía de Kubernetes](../../clusters/README.md).

## Infraestructura modular en AWS

También se desarrolló una configuración de infraestructura AWS mediante módulos Terraform. Su arquitectura contempla una VPC distribuida en tres zonas de disponibilidad, con tres servidores privados K3s y etcd integrado, subredes, NAT Gateways y registros de tráfico de red.

Los servidores utilizan volúmenes raíz gp3 cifrados y una configuración de permisos para **AWS Systems Manager**. El diseño utiliza un parámetro `SecureString` para el token de incorporación de K3s y contempla acceso administrativo a través de Session Manager, sin exponer directamente los servidores privados.

La configuración de AWS declara un backend **S3** con cifrado y bloqueo mediante un archivo de bloqueo. Los workspaces permiten separar el estado de los entornos. El ensayo de estado remoto utilizó PostgreSQL, descrito más adelante. Los ejemplos de configuración se encuentran en [`backend.hcl.example`](backend.hcl.example) y en los directorios `envs/dev/` y `envs/prod/`.

### Preparación y revisión del plan en AWS

La configuración requiere dos buckets S3. El bucket de estado debe tener
cifrado, versionado y bloqueo de acceso público. La identidad que ejecuta
Terraform necesita leer y escribir el estado, y leer, escribir y eliminar
el objeto de bloqueo `.tflock` en la ruta de cada workspace utilizado.
El bucket de VPC Flow Logs debe contar con la política de entrega de
registros de AWS. El parámetro SSM indicado en el tfvars se prepara como
`SecureString`, con la clave administrada de SSM y un token de
incorporación aleatorio y largo. Se selecciona una AMI Ubuntu 22.04 con
SSM Agent habilitado.

Desde `infra/terraform/`, se preparan `backend.hcl` y el archivo de
variables a partir de los ejemplos correspondientes. Para inicializar el
backend, seleccionar el workspace y revisar el plan de desarrollo:

```sh
terraform init -backend-config=backend.hcl
terraform workspace select -or-create dev
terraform plan -var-file=envs/dev/cluster.tfvars
```

Para `prod` se selecciona el workspace homónimo y su propio
`envs/prod/cluster.tfvars`. Si la infraestructura se aprovisiona en un
entorno autorizado, el acceso al primer servidor K3s se realiza mediante
Session Manager. Se utiliza una sesión autorizada para copiar de manera
segura `/etc/rancher/k3s/k3s.yaml` y el documento
`AWS-StartPortForwardingSession` para reenviar el puerto remoto 6443 a
`localhost`. El kubeconfig se conserva fuera de Git con permisos
restringidos. Los datos del almacenamiento local de K3s quedan ligados al
nodo que aloja el volumen.

Esta configuración forma parte del diseño de infraestructura del proyecto.
Las ejecuciones académicas se realizaron en entornos locales y laboratorios
temporales, sin aprovisionar recursos de pago de AWS.

## Bootstrap de FluxCD

Se incorporó el módulo [`flux-bootstrap`](modules/flux-bootstrap/main.tf) y su configuración de proveedor en [`flux/main.tf`](flux/main.tf), utilizando un repositorio Git como origen declarativo de los recursos.

El bootstrap se verificó en un laboratorio aislado mediante **Terraform 1.11.4**. Durante la prueba se prepararon un clúster k3d y un servidor Git HTTPS temporal, se comprobó que el plan incluyera únicamente la creación de `flux_bootstrap_git` y se aplicó sobre el clúster desechable. Se utilizó el workspace `dev`, estado local temporal y una CA efímera para el Git HTTPS.

FluxCD generó los manifiestos de instalación y sincronización. Los recursos `GitRepository/flux-system` y `Kustomization/flux-system` alcanzaron el estado `Ready`, y se comprobó que la revisión reconciliada coincidiera con la registrada en Git.

[Consultar evidencia técnica del bootstrap](../../docs/EVIDENCIA-RECONCILIACION.md#bootstrap-de-flux-mediante-terraform) · [Ejecución en GitHub Actions](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46291099936)

## Estado remoto y bloqueo con PostgreSQL

Se desarrolló un laboratorio reproducible para comprobar el funcionamiento del backend `pg` de Terraform, utilizando PostgreSQL en un contenedor temporal con acceso limitado a `localhost` y una credencial generada para la prueba.

El ensayo utiliza dos clientes de Terraform para verificar la separación del estado de `dev` y `prod`, sus linajes independientes y los resultados de los planes. También se simula la contención de un bloqueo consultivo: mientras el estado de `dev` está bloqueado, Terraform rechaza otra operación sobre ese entorno, permite planificar `prod` y recupera el acceso a `dev` al finalizar la sesión.

Desde la raíz del repositorio:

```bash
bash .github/scripts/terraform-state-lab.sh
```

El script elimina el contenedor y sus archivos temporales al terminar. La prueba utiliza estados de laboratorio y no realiza cambios sobre la infraestructura desplegada. [Ejecución del ensayo de bloqueo](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46283655619)

## Validaciones automatizadas

El workflow [`terraform.yml`](../../.github/workflows/terraform.yml) reúne las comprobaciones de infraestructura ejecutadas mediante GitHub Actions:

- Formato y validación de los módulos Terraform.
- Validación del módulo de FluxCD.
- Generación y revisión de planes locales de `dev` y `prod`.
- Prueba del estado remoto y su mecanismo de bloqueo.
- Análisis de configuración mediante **TFLint** y **Checkov**.

Estas comprobaciones permiten revisar la consistencia de la infraestructura declarativa antes de integrar cambios al repositorio.

## Documentación relacionada

- [Despliegue y recursos de Kubernetes](../../clusters/README.md)
- [Configuración de integración continua](../../.github/CI.md)
- [Evidencia de reconciliación y pruebas](../../docs/EVIDENCIA-RECONCILIACION.md)
- [Laboratorios aislados de K3s](../../.github/workflows/k3s-ha-lab.yml)
