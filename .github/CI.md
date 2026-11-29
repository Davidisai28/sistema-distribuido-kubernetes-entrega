# Fase 4 · CI/CD sin despliegue

`ci.yml` ejecuta ESLint y pruebas Node.js 22, valida los workflows con
actionlint y renderiza `dev` y `prod` con Kustomize y kubeconform. El workflow
reutilizable `images.yml` construye web, API y worker para `linux/amd64`.
`terraform.yml` valida la referencia histórica con fmt, init sin backend,
validate, TFLint recursivo y Checkov. Estas tareas usan permisos de lectura
y no requieren credenciales de AWS ni un clúster.

El escaneo Trivy guarda un SBOM CycloneDX, el informe de vulnerabilidades y los
metadatos de imagen. El gate bloquea vulnerabilidades altas y críticas con
corrección disponible. El informe JSON también conserva las demás detecciones.
Los workflows activos guardan informes como artefactos de retención corta.

## Validación local

```bash
npm ci --prefix application --no-audit --no-fund
npm run lint --prefix application
npm test --prefix application
actionlint .github/workflows/*.yml
bash clusters/validate.sh
```

Con Docker, Trivy y jq disponibles, ejecuta las construcciones de forma
secuencial para limitar el consumo local. Usa un propietario de prueba si las
etiquetas calculadas coinciden con imágenes locales existentes.

```bash
for component in web api worker; do
  CI_IMAGE_OWNER=parcial3-local bash .github/scripts/image.sh "$component" "/tmp/parcial3-ci/$component"
done
```

## Plan en PR y aprobación de apply local

`terraform.yml` valida los módulos de referencia sin backend y genera
planes para dev y prod desde el root local, sin depender de tfvars
ignorados. `terraform-local.sh` copia solo el `main.tf` de ese root a un
directorio temporal y comprueba que el plan sea de salida, sin cambios
de recursos. El apply de ese plan solo guarda la salida k3d en un estado
temporal.

`terraform-plan-comment.yml` comenta el resultado y enlaza al registro de
los dos planes tras una corrida exitosa del mismo repositorio. Verifica
el PR abierto y su SHA actual. El job con permiso de comentar usa solo
metadatos de GitHub, sin checkout ni artefactos del PR. Los forks tienen
validación de lectura y consultan el plan en la corrida.

Para verificar la aprobación en GitHub, configurar la protección de
`main` y el entorno `terraform-local-apply` con rama permitida
`main`, revisores requeridos, revisión propia deshabilitada y variable
`TERRAFORM_LOCAL_APPLY_ENABLED=true`. Despachar el workflow manualmente
desde `main` y capturar el job esperando aprobación y el resultado tras
aprobar. El job se limita al root local, sin credenciales de nube,
proveedores ni aprovisionamiento. La disponibilidad de las reglas de
revisión depende del repositorio y plan de GitHub.

## Publicación y verificación en GHCR

Al integrar el cambio en `main`, la corrida de CI del push ejecuta
`release.yml` cuando pasan los checks de Node, configuración, secretos e
imágenes del mismo commit. `release-preview.yml` sigue disponible para
generar artefactos manualmente. Terraform conserva su workflow independiente.

La publicación vuelve a construir y escanear las tres imágenes con el script
existente antes de autenticarse con el `GITHUB_TOKEN` efímero. Publica
`ghcr.io/<owner>/parcial3-catalog-<componente>:sha-<commit-completo>`. Cosign
usa OIDC para firmar y atestiguar el SBOM CycloneDX de cada digest y luego
verifica ambos. Fulcio toma la identidad del workflow reutilizable desde
`job_workflow_ref`. [Identidad OIDC de Fulcio](https://github.com/sigstore/fulcio/blob/main/docs/oidc.md)

En GitHub, abre **Actions → CI** para el commit, comprueba que el job de
publicación pase y descarga `release-<commit>`. En **Packages**, confirma la
etiqueta y el digest de Web, API y Worker. Si el paquete ya existe, el
repositorio debe tener acceso de escritura en **Manage Actions access**. Para
verificación externa de paquetes privados se necesita acceso de lectura a GHCR.
[Permisos de GitHub Packages](https://docs.github.com/en/packages/managing-github-packages-using-github-actions-workflows/publishing-and-installing-a-package-with-github-actions)

Desde el directorio del artefacto extraído, con Cosign 3.0.5 y jq, sustituye
`OWNER/REPO` por el nombre exacto del repositorio en GitHub:

```bash
set -euo pipefail
repository=OWNER/REPO
flags=(
  --certificate-identity "https://github.com/$repository/.github/workflows/release.yml@refs/heads/main"
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
)
for component in web api worker; do
  image=$(jq -er .reference "$component/release.json")
  cosign verify "${flags[@]}" "$image"
  cosign verify-attestation --type cyclonedx "${flags[@]}" "$image" |
    jq -cs '[.[] | .payload | @base64d | fromjson | .predicate]' |
    jq -e --slurpfile sbom "$component/sbom.cdx.json" 'any(.[]; . == $sbom[0])'
done
```

La referencia por digest de cada `release.json` identifica la imagen
verificada. El job publica paquetes y sus evidencias de firma. El job de promoción prepara un commit con los tres digests verificados
en una rama `promotion/catalog-<SHA>`. Revisa su diff y abre el PR de
promoción desde esa rama. El job conserva el nombre de la rama en el
resumen de Actions.

Para comprobar la aprobación sin ejecutar Terraform apply, selecciona
`verify-gate` al lanzar el workflow de infraestructura. El job comparte
la condición de rama protegida y el environment de `apply`. La operación
por defecto es `validate`.
