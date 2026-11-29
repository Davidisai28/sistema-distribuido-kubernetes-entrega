# Fase 1 · Referencia histórica de AWS

El proyecto se ejecuta localmente con Docker y k3d, sin servicios de pago.
Esta configuración de AWS se conserva como referencia y queda fuera del
despliegue. Consulta la [guía local](../../clusters/README.md).

AWS EC2, tres zonas y tres servidores privados K3s con etcd integrado. Cada zona
tiene un NAT Gateway. Usa AWS Systems Manager para copiar de forma segura
`/etc/rancher/k3s/k3s.yaml` y reenviar el puerto 6443 del primer nodo a localhost
con `AWS-StartPortForwardingSession`. Los discos raíz gp3 están cifrados. El
almacenamiento local de K3s queda ligado al nodo.

Prepara dos buckets S3. El de estado requiere cifrado, versionado, bloqueo de
acceso público y permisos para el objeto `.tflock`. El de VPC Flow Logs necesita
la política de entrega de logs de AWS. Crea el parámetro SSM SecureString indicado
en el tfvars con la clave administrada de SSM y un token aleatorio largo.
Selecciona un AMI Ubuntu 22.04 con SSM Agent habilitado.

Desde este directorio, copia los ejemplos correspondientes y revisa el plan:

```sh
terraform init -backend-config=backend.hcl
terraform workspace select -or-create dev
terraform plan -var-file=envs/dev/cluster.tfvars
```

La referencia separa `prod` y `dev` por workspace y tfvars. La fase 5 se
omite por la aclaración del profesor. El bootstrap de Flux de fase 1 se
trata como exento bajo el mismo alcance. Los archivos de `flux/` quedan
como referencia histórica sin ejecución.

Las imágenes se destinarán a `ghcr.io/<owner>/parcial3-catalog-api` y
`ghcr.io/<owner>/parcial3-catalog-web`, con etiquetas `sha-<commit>` y semver
para releases. Para reproducir los sitios 2 y 3, usa `--build-arg SITE=site2`
o `SITE=site3` y un nombre de imagen distinto para cada sitio.

## Laboratorio de estado remoto con PostgreSQL

Desde la raíz, `bash .github/scripts/terraform-state-lab.sh` verifica el
backend `pg` con Terraform, Docker y jq. Crea un PostgreSQL temporal
limitado a 256 MiB con puerto de loopback y credencial efímera. Dos
directorios de Terraform comparten el backend y comprueban por separado
los estados `dev` y `prod`. El ensayo toma un bloqueo consultivo en
PostgreSQL, comprueba que Terraform rechaza la contención en `dev`, que
`prod` puede planificar y que `dev` se recupera cuando termina la sesión.

La creación de cada workspace inicializa su estado remoto vacío. Un segundo
cliente comprueba linajes independientes y valida los outputs previstos
de cada plan. El ensayo omite `apply` y elimina el contenedor temporal y
los directorios de prueba al salir.
