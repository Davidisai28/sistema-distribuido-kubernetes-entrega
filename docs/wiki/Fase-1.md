# Fase 1 · Terraform, K3s y etcd

Los módulos `network`, `k3s-nodes` y `storage` describen la referencia AWS. El backend remoto con locking y los valores de dev/prod son ejemplos. El perfil local genera configuraciones k3d para ambos ambientes con cero recursos planificados. [Perfiles y comandos](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/infra/terraform/README.md)

Para reproducir el plan local ejecuta `bash .github/scripts/terraform-local.sh plan dev` y repite con `prod`. Comprueba la salida antes de considerar aprovisionamiento. Para el clúster existente, limita la comprobación a contexto, roles y estado con `kubectl get nodes -o wide`.

Tres servidores k3d permitieron comprobar elección de líder y escritura durante el fallo. En tres VM emuladas hubo SSH en todas, dos API disponibles y un tercer servidor sin readiness; la consulta de miembros etcd falló tras perder al líder. Para repetir ese criterio hace falta capacidad de virtualización y verificar tres miembros saludables antes de inyectar el fallo. [Procedimiento y evidencias de quórum](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/docs/QUORUM-K3S.md) · [Ejecución de las VM](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/actions/runs/46240241547)
